#![cfg(test)]
use super::*;
use crate::internal::runtime::PreparedNestedReservation;
use crate::{
    NativeContext, PreparedScopeClose, PreparedScopeOwner, PreparedScopedExecution,
    ResourceBinding, StreamReader,
};
use futures_util::task::AtomicWaker;
use std::sync::atomic::{AtomicBool, Ordering};
use std::task::Wake;

/// Bitset of resource IDs acquired by the fixture.
static ACQUIRED: AtomicUsize = AtomicUsize::new(0);
/// Bitset of resource IDs whose asynchronous release started.
static RELEASE_ENTERED: AtomicUsize = AtomicUsize::new(0);
/// Bitset of resource IDs whose release passed its barrier.
static RELEASED: AtomicUsize = AtomicUsize::new(0);
/// Number of acquired handles destroyed.
static HANDLES: AtomicUsize = AtomicUsize::new(0);
/// Manual barrier for enforcing a specific pull or cleanup interleaving.
struct Gate {
    /// Whether a pending poll may complete.
    ready: AtomicBool,
    /// Whether a fixture future has reached this barrier.
    entered: AtomicBool,
    /// Pending poll to notify when the barrier opens.
    waker: AtomicWaker,
}
impl Gate {
    /// Creates the barrier in the requested state, before any poll reaches it.
    fn new(ready: bool) -> Self {
        Self {
            ready: AtomicBool::new(ready),
            entered: AtomicBool::new(false),
            waker: AtomicWaker::new(),
        }
    }
    /// Marks the barrier ready before waking its waiter.
    fn open(&self) {
        self.ready.store(true, Ordering::Release);
        self.waker.wake();
    }
}
/// Future that marks a barrier entered and waits for permission to proceed.
struct Wait(/** Regional owner of the barrier observed by this future. */ SharedFrameValue<Gate>);
impl Future for Wait {
    /// Completes once the barrier opens.
    type Output = ();
    /// Registers the waiter and rechecks readiness to catch an open racing with registration.
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<()> {
        let gate = self.0.value();
        gate.entered.store(true, Ordering::Release);
        if gate.ready.load(Ordering::Acquire) {
            return Poll::Ready(());
        }
        gate.waker.register(context.waker());
        if gate.ready.load(Ordering::Acquire) {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    }
}
/// Records one resource's identity and its controlled finalization behavior.
struct Handle {
    /// Resource ID used in bitsets and destruction order assertions.
    id: usize,
    /// Optional barrier that delays release after entry.
    release: Option<SharedFrameValue<Gate>>,
    /// Whether release should publish the fixture's user error.
    fail: bool,
}
impl Drop for Handle {
    /// Records physical destruction of the handle.
    fn drop(&mut self) {
        HANDLES.fetch_add(1, Ordering::Relaxed);
    }
}
/// Retains the release barrier before setting the acquired-ID bit.
fn acquisition(
    storage: &EffectConstruction<Environment, Error>,
    id: usize,
    release: Option<SharedFrameValue<Gate>>,
    fail: bool,
) -> Effect<Handle, Error, Environment> {
    crate::effect_try_sync! { storage: storage, body: move || {
        let release = release.as_ref().map(SharedFrameValue::try_clone).transpose()?;
        ACQUIRED.fetch_or(1 << id, Ordering::Relaxed);
        Ok::<_, MemoryError>(Handle { id, release, fail })
    }, on_error: capacity, }
}
/// Records release entry, waits for permission, and records retirement before returning the configured result.
fn release(mut handle: Handle) -> impl Future<Output = Exit<(), Error>> + Send + 'static {
    async move {
        RELEASE_ENTERED.fetch_or(1 << handle.id, Ordering::Relaxed);
        if let Some(gate) = handle.release.take() {
            Wait(gate).await;
        }
        RELEASED.fetch_or(1 << handle.id, Ordering::Relaxed);
        note(handle.id);
        let fail = handle.fail;
        drop(handle);
        if fail {
            Exit::Fail(Error::User(Cell::new(7)))
        } else {
            Exit::Success(())
        }
    }
}
/// Pairs the controlled acquisition and asynchronous release.
fn handle(
    storage: &EffectConstruction<Environment, Error>,
    id: usize,
    gate: Option<SharedFrameValue<Gate>>,
    fail: bool,
) -> ResourceBinding<Handle, Error, Environment> {
    crate::effect_resource! { binding_future; storage: storage, acquire: acquisition(storage, id, gate, fail),
    release: |handle, _, _, _| release(handle), }
}
/// Builds a source whose pull waits at the end barrier while its resource release follows a separate barrier.
fn leaf(
    storage: &EffectConstruction<Environment, Error>,
    cleanup: &PreparedCleanupConfig<Error>,
    id: usize,
    end: SharedFrameValue<Gate>,
    gate: Option<SharedFrameValue<Gate>>,
    fail: bool,
) -> Stream<Item, Error, Environment> {
    let reads = storage.try_clone().unwrap();
    crate::stream! { pull_future; storage: storage, cleanup: cleanup, pull: acquisition(storage, id, gate, fail),
        read: move |resource| {
            let end = match end.try_clone() { Ok(end) => end, Err(error) => return Effect::construction_refused(&reads, error) };
            crate::effect_future! { exit_with_context; storage: &reads, body: move |_, _| {
                let live = resource.with(|_| ()); let end = end.try_clone();
                async move {
                    if let Err(defect) = live { return Exit::Die(defect); }
                    match end { Ok(end) => { Wait(end).await; Exit::Success(Chunk::End) }, Err(error) => Exit::Fail(capacity(error)) }
                }
            }, }
        },
        release: |handle, _, _, _| release(handle),
    }
}
/// Counts wake notifications to the fixture's explicit poll driver.
struct Wakes(/** Counter for owned and borrowed wake calls. */ AtomicUsize);
impl Wake for Wakes {
    /// Records a wake consuming the waker's shared reference.
    fn wake(self: Arc<Self>) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }
    /// Records a wake through a borrowed reference.
    fn wake_by_ref(self: &Arc<Self>) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }
}
/// Polls to a selected barrier and fails if the operation completes prematurely.
fn poll_to<A: Send + 'static>(
    future: Pin<&mut impl Future<Output = Exit<A, Error>>>,
    waker: &Waker,
    mut condition: impl FnMut() -> bool,
) {
    let mut future = future;
    for _ in 0..16384 {
        assert!(
            future
                .as_mut()
                .poll(&mut Context::from_waker(waker))
                .is_pending(),
            "operation completed before physical barrier"
        );
        if condition() {
            return;
        }
    }
    panic!("physical interleaving barrier was not reached")
}
/// Polls until the interleaving settles, with a finite progress bound.
fn finish<A: Send + 'static>(
    mut future: Pin<&mut impl Future<Output = Exit<A, Error>>>,
    waker: &Waker,
) -> Exit<A, Error> {
    for _ in 0..16384 {
        if let Poll::Ready(outcome) = future.as_mut().poll(&mut Context::from_waker(waker)) {
            return outcome;
        }
    }
    panic!("interleaving did not settle")
}
/// Owns reserved scope closure after the fixture returns an open reader.
struct Closing {
    /// Prepared operation taking responsibility for scope release.
    close: PreparedScopeClose<(), Error, ()>,
    /// Result slot used when driving closure as a nested operation.
    terminal: PreparedNestedReservation<(), Error>,
    /// Protected context retained for evaluating the close.
    context: runtime::Context,
}
impl Closing {
    /// Drives protected closure through the reserved completion slot.
    async fn run(self) -> Exit<(), Error> {
        runtime::evaluate_raw_reserved(&self.context, self.terminal, |finish| {
            self.close
                .dispatch(
                    Exit::Success(()),
                    runtime::prepared_graph::Continuation(finish),
                )
                .0
        })
        .await
    }
    /// Transfers closure exactly once into an ordinary effect.
    fn program(
        self,
        storage: &EffectConstruction<Environment, Error>,
    ) -> Effect<(), Error, Environment> {
        let closing = MetadataLock::new(Some(self));
        crate::effect_future! { exit_with_context; storage: storage, body: move |_, _| {
            let closing = closing.lock().take();
            async move { match closing { Some(closing) => closing.run().await, None => Exit::Die(crate::LibraryDefect::FutureFactoryConsumed.into()) } }
        }, }
    }
}
/// Opens a source and returns both its reader and a preadmitted scope-close operation.
fn open(
    source: &Stream<Item, Error, Environment>,
    owner: PreparedScopeOwner<Error>,
    storage: &EffectConstruction<Environment, Error>,
) -> Effect<(StreamReader<Item, Error, Environment>, Closing), Error, Environment> {
    let owner = MetadataLock::new(Some(owner));
    let source = source.try_clone().unwrap();
    let selected = storage.try_clone().unwrap();
    crate::effect_future! { exit_with_context; storage: storage, body: move |environment, native: NativeContext| {
        let owner = owner.lock().take(); let source = source.try_clone(); let selected = selected.try_clone();
        async move {
            let prepare = (|| {
                let owner = owner.ok_or(MemoryError::Closed)?; let source = source?; let selected = selected?;
                let scope = crate::effect_scope! { from_prepared; scope: owner.handle()?, storage: &selected, }?;
                let frames = native.admitted()?.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
                let context = native.admitted()?.try_protected()?;
                let terminal = PreparedNestedReservation::reserve(frames)?;
                let close = owner.reserve_close_ordinary(frames, &context)?;
                Ok::<_, MemoryError>((source, scope, Closing { close, terminal, context }))
            })();
            let (source, scope, closing) = match prepare { Ok(prepared) => prepared, Err(error) => return Exit::Fail(capacity(error)) };
            let opened = crate::stream! { open_in; stream: source, scope: scope, };
            match native.run(opened, environment).await.into_failure() {
                Ok(reader) => Exit::Success((reader, closing)), Err(failure) => failure,
            }
        }
    }, }
}
/// Publishes an observation of the emission slot, appends the child, and optionally waits after append.
fn pending_body(
    storage: &EffectConstruction<Environment, Error>,
    bodies: &StreamBodyMemory<Item, Error>,
    child: Stream<Item, Error, Environment>,
    publisher: SharedFrameValue<MetadataLock<Option<Emission<Item>>>>,
    after: Option<SharedFrameValue<Gate>>,
) -> Stream<Item, Error, Environment> {
    crate::stream! { body; storage: storage, memory: bodies, factory: move |context: StreamContext<Item, Error, Environment>| {
        let admitted = (|| Ok::<_, MemoryError>((child.try_clone()?, publisher.try_clone()?, after.as_ref().map(SharedFrameValue::try_clone).transpose()?)))();
        async move {
            let (child, publisher, after) = admitted.map_err(|error| Exit::Fail(capacity(error)))?;
            let emission = context.slot.try_clone().map_err(|error| Exit::Fail(capacity(error)))?;
            let previous = publisher.value().lock().replace(emission); drop(previous);
            let local = pin!(Local { probe: context.slot.try_clone().map_err(|error| Exit::Fail(capacity(error)))?, event: 0, _pin: PhantomPinned });
            context.append(child).await?;
            if let Some(after) = after { Wait(after).await; }
            drop(local); Ok(())
        }
    }, }
}
/// Acquires the fixture handle and emits its ID while retaining a pinned destructor probe.
fn resource_body(
    storage: &EffectConstruction<Environment, Error>,
    bodies: &StreamBodyMemory<Item, Error>,
    id: usize,
    event: usize,
) -> Stream<Item, Error, Environment> {
    let binding = handle(storage, id, None, false);
    crate::stream! { body; storage: storage, memory: bodies, factory: move |context: StreamContext<Item, Error, Environment>| {
        let binding = binding.try_clone();
        async move {
            let local = pin!(Local { probe: context.slot.try_clone().map_err(|error| Exit::Fail(capacity(error)))?, event: event, _pin: PhantomPinned });
            let binding = binding.map_err(|error| Exit::Fail(capacity(error)))?;
            let _resource = context.bind(binding).await?;
            context.emit(Item(Cell::new(id))).await?;
            drop(local);
            Ok(())
        }
    }, }
}
/// Opens two readers in one scope whose reserved close operation is returned separately.
fn open_two(
    first: &Stream<Item, Error, Environment>,
    second: &Stream<Item, Error, Environment>,
    owner: PreparedScopeOwner<Error>,
    storage: &EffectConstruction<Environment, Error>,
) -> Effect<
    (
        StreamReader<Item, Error, Environment>,
        StreamReader<Item, Error, Environment>,
        Closing,
    ),
    Error,
    Environment,
> {
    let owner = MetadataLock::new(Some(owner));
    let first = first.try_clone().unwrap();
    let second = second.try_clone().unwrap();
    let selected = storage.try_clone().unwrap();
    crate::effect_future! { exit_with_context; storage: storage, body: move |environment, native: NativeContext| {
        let owner = owner.lock().take(); let first = first.try_clone(); let second = second.try_clone(); let selected = selected.try_clone();
        async move {
            let prepare = (|| {
                let owner = owner.ok_or(MemoryError::Closed)?; let first = first?; let second = second?; let selected = selected?;
                let scope = crate::effect_scope! { from_prepared; scope: owner.handle()?, storage: &selected, }?;
                let frames = native.admitted()?.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
                let context = native.admitted()?.try_protected()?;
                let terminal = PreparedNestedReservation::reserve(frames)?; let close = owner.reserve_close_ordinary(frames, &context)?;
                let first_scope = scope.try_clone()?;
                Ok::<_, MemoryError>((first, second, first_scope, scope, Closing { close, terminal, context }))
            })();
            let (first, second, first_scope, scope, closing) = match prepare { Ok(value) => value, Err(error) => return Exit::Fail(capacity(error)) };
            let first = crate::stream! { open_in; stream: first, scope: first_scope, };
            let first = match native.run(first, Arc::clone(&environment)).await.into_failure() { Ok(reader) => reader, Err(failure) => return failure };
            let second = crate::stream! { open_in; stream: second, scope: scope, };
            match native.run(second, environment).await.into_failure() { Ok(second) => Exit::Success((first, second, closing)), Err(failure) => failure }
        }
    }, }
}
/// Clears acquisition, retirement, and destruction probes between cases.
fn reset() {
    ACQUIRED.store(0, Ordering::Relaxed);
    RELEASE_ENTERED.store(0, Ordering::Relaxed);
    RELEASED.store(0, Ordering::Relaxed);
    HANDLES.store(0, Ordering::Relaxed);
    ORDER.store(0, Ordering::Relaxed);
    LOCALS.store(0, Ordering::Relaxed);
    ITEMS.store(0, Ordering::Relaxed);
    ERROR_DROPS.store(0, Ordering::Relaxed);
}
/// Checks close ownership, pending pull restoration, and successor progress at controlled barriers.
pub(super) fn verify(
    storage: &EffectConstruction<Environment, Error>,
    bodies: &StreamBodyMemory<Item, Error>,
    one_child: &StreamBodyMemory<Item, Error>,
    two_bodies: &StreamBodyMemory<Item, Error>,
    scopes: &crate::PreparedScopePool<Error>,
    execution: &PreparedScopedExecution<Error>,
    output: &crate::PreparedChunkPool<Item>,
    environment: &Arc<Environment>,
    frames: &RunFrames,
) -> Result<(), MemoryError> {
    let wakes = Arc::new(Wakes(AtomicUsize::new(0)));
    let waker = Waker::from(Arc::clone(&wakes));
    reset();
    let left_end = storage.capture(Gate::new(false))?;
    let right_end = storage.capture(Gate::new(false))?;
    let left = leaf(
        storage,
        &bodies.cleanup,
        1,
        left_end.try_clone()?,
        None,
        false,
    );
    let right = leaf(
        storage,
        &bodies.cleanup,
        2,
        right_end.try_clone()?,
        None,
        false,
    );
    let source = crate::stream! { body; storage: storage, memory: bodies, factory: move |context: StreamContext<Item, Error, Environment>| {
        let admitted = (|| Ok::<_, MemoryError>((left.try_clone()?, right.try_clone()?)))();
        async move {
            let (left, right) = admitted.map_err(|error| Exit::Fail(capacity(error)))?;
            let (left, right) = futures_util::future::join(context.append(left), context.append(right)).await;
            left?; right?; Ok(())
        }
    }, };
    let program = crate::stream! { collect; stream: &source, storage: storage, execution: execution, output: output, limit: None, };
    let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
        let mut future = pin!(
            program
                .run_cancellable_with_frames(Arc::clone(environment), frames.try_clone().unwrap())
        );
        poll_to(future.as_mut(), &waker, || {
            ACQUIRED.load(Ordering::Relaxed) == 6
                && left_end.value().entered.load(Ordering::Acquire)
                && right_end.value().entered.load(Ordering::Acquire)
        });
        assert_eq!(bodies.children.active(), 2);
        left_end.value().open();
        poll_to(future.as_mut(), &waker, || {
            RELEASED.load(Ordering::Relaxed) == 2 && bodies.children.active() == 1
        });
        assert_eq!(HANDLES.load(Ordering::Relaxed), 1);
        assert_eq!(RELEASED.load(Ordering::Relaxed), 2);
        right_end.value().open();
        finish(future.as_mut(), &waker)
    });
    assert_eq!(allocations, 0);
    assert_eq!(success(outcome).len(), 0);
    assert_eq!(RELEASED.load(Ordering::Relaxed), 6);
    assert_eq!(HANDLES.load(Ordering::Relaxed), 2);
    assert_eq!(bodies.children.active(), 0);
    drop(program);
    drop(source);
    drop(left_end);
    drop(right_end);
    reset();
    let ready = storage.capture(Gate::new(true))?;
    let first = leaf(
        storage,
        &one_child.cleanup,
        1,
        ready.try_clone()?,
        None,
        false,
    );
    let second = leaf(
        storage,
        &one_child.cleanup,
        2,
        ready.try_clone()?,
        None,
        false,
    );
    let third = leaf(
        storage,
        &one_child.cleanup,
        3,
        ready.try_clone()?,
        None,
        false,
    );
    let source = crate::stream! { body; storage: storage, memory: one_child, factory: move |context: StreamContext<Item, Error, Environment>| {
        let admitted = (|| Ok::<_, MemoryError>((first.try_clone()?, second.try_clone()?, third.try_clone()?)))();
        async move {
            let (first, second, third) = admitted.map_err(|error| Exit::Fail(capacity(error)))?;
            context.append(first).await?; assert_eq!(context.memory.children.active(), 0);
            context.append(second).await?; assert_eq!(context.memory.children.active(), 0);
            context.append(third).await?; assert_eq!(context.memory.children.active(), 0);
            Ok(())
        }
    }, };
    let program = crate::stream! { collect; stream: &source, storage: storage, execution: execution, output: output, limit: None, };
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, environment, frames));
    assert_eq!(allocations, 0);
    assert_eq!(success(outcome).len(), 0);
    assert_eq!(ORDER.load(Ordering::Relaxed), 123);
    assert_eq!(HANDLES.load(Ordering::Relaxed), 3);
    drop(program);
    drop(source);
    drop(ready);
    reset();
    let ready = storage.capture(Gate::new(true))?;
    let child = leaf(
        storage,
        &one_child.cleanup,
        1,
        ready.try_clone()?,
        None,
        true,
    );
    let source = crate::stream! { body; storage: storage, memory: one_child, factory: move |context: StreamContext<Item, Error, Environment>| {
        let child = child.try_clone();
        async move { context.append(child.map_err(|error| Exit::Fail(capacity(error)))?).await?; Ok(()) }
    }, };
    let program = crate::stream! { collect; stream: &source, storage: storage, execution: execution, output: output, limit: None, };
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, environment, frames));
    assert_eq!(allocations, 0);
    assert!(
        matches!(&outcome, Exit::FinalizationFailed(details) if matches!(details.primary, crate::PrimaryOutcome::Succeeded)
        && matches!(&details.first, crate::CleanupFailure::ReleaseFailure(Error::User(value)) if value.get() == 7) && details.rest.is_empty())
    );
    assert_eq!(ERROR_DROPS.load(Ordering::Relaxed), 0);
    assert_eq!(one_child.children.active(), 0);
    drop(outcome);
    assert_eq!(ERROR_DROPS.load(Ordering::Relaxed), 1);
    drop(program);
    drop(source);
    drop(ready);
    reset();
    let first = resource_body(storage, two_bodies, 1, 4);
    let second = resource_body(storage, two_bodies, 2, 3);
    let opening = open_two(&first, &second, scopes.checkout()?, storage);
    let ((first_reader, second_reader, closing), allocations) =
        crate::telemetry::counted_test_allocations(|| {
            success(drive(&opening, environment, frames))
        });
    assert_eq!(allocations, 0);
    assert_eq!(ACQUIRED.load(Ordering::Relaxed), 0);
    let second_pull = crate::stream! { pull; reader: &second_reader, };
    let first_pull = crate::stream! { pull; reader: &first_reader, };
    let ((), allocations) = crate::telemetry::counted_test_allocations(|| {
        let second_value = success(drive(&second_pull, environment, frames));
        let first_value = success(drive(&first_pull, environment, frames));
        assert!(matches!(&second_value, Chunk::One(value) if value.0.get() == 2));
        assert!(matches!(&first_value, Chunk::One(value) if value.0.get() == 1));
        drop((first_value, second_value));
    });
    assert_eq!(allocations, 0);
    assert_eq!(ORDER.load(Ordering::Relaxed), 0);
    let closing = closing.program(storage);
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&closing, environment, frames));
    assert_eq!(allocations, 0);
    success(outcome);
    assert_eq!(
        ORDER.load(Ordering::Relaxed),
        1234,
        "body resources lost original opening-owner global LIFO"
    );
    drop(closing);
    drop(first_pull);
    drop(second_pull);
    drop(first_reader);
    drop(second_reader);
    drop(opening);
    drop(first);
    drop(second);
    assert_eq!(scopes.active(), 0);
    reset();
    let end = storage.capture(Gate::new(true))?;
    let blocked_release = storage.capture(Gate::new(false))?;
    let child = leaf(
        storage,
        &bodies.cleanup,
        1,
        end.try_clone()?,
        Some(blocked_release.try_clone()?),
        false,
    );
    let probe = storage.capture(MetadataLock::new(None::<Emission<Item>>))?;
    let publisher = probe.try_clone()?;
    let source = crate::stream! { body; storage: storage, memory: bodies, factory: move |context: StreamContext<Item, Error, Environment>| {
        let child = child.try_clone(); let publisher = publisher.try_clone();
        async move {
            let child = child.map_err(|error| Exit::Fail(capacity(error)))?; let publisher = publisher.map_err(|error| Exit::Fail(capacity(error)))?;
            let emission = context.slot.try_clone().map_err(|error| Exit::Fail(capacity(error)))?;
            let previous = publisher.value().lock().replace(emission); drop(previous);
            let local = pin!(Local { probe: context.slot.try_clone().map_err(|error| Exit::Fail(capacity(error)))?, event: 0, _pin: PhantomPinned });
            context.append(child).await?;
            drop(local); Ok(())
        }
    }, };
    let opening = open(&source, scopes.checkout()?, storage);
    let (reader, closing) = success(drive(&opening, environment, frames));
    let pulling = crate::stream! { pull; reader: &reader, };
    let closing = closing.program(storage);
    let parent_wakes = Arc::new(Wakes(AtomicUsize::new(0)));
    let parent_waker = Waker::from(Arc::clone(&parent_wakes));
    let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
        let mut parent = pin!(
            closing
                .run_cancellable_with_frames(Arc::clone(environment), frames.try_clone().unwrap())
        );
        let before_drop;
        {
            let mut pull =
                pin!(pulling.run_cancellable_with_frames(
                    Arc::clone(environment),
                    frames.try_clone().unwrap()
                ));
            poll_to(pull.as_mut(), &waker, || {
                RELEASE_ENTERED.load(Ordering::Relaxed) == 2
            });
            let emission = probe.value().lock().as_ref().unwrap().try_clone().unwrap();
            poll_to(parent.as_mut(), &parent_waker, || {
                let registered = emission.value().restored.take();
                if let Some(waker) = registered {
                    emission.value().restored.register(&waker);
                    true
                } else {
                    false
                }
            });
            assert_eq!(
                LOCALS.load(Ordering::Relaxed),
                0,
                "parent close dropped an actively owned pinned body"
            );
            assert_eq!(HANDLES.load(Ordering::Relaxed), 0);
            assert_eq!(bodies.children.active(), 1);
            drop(emission);
            before_drop = parent_wakes.0.load(Ordering::Relaxed);
            // The actual pinned pull future (not just its Pin reference) is
            // dropped on block exit. PullOwner restores and wakes the trigger.
        }
        assert!(
            parent_wakes.0.load(Ordering::Relaxed) > before_drop,
            "returning the active pull did not wake its parent trigger"
        );
        finish(parent.as_mut(), &parent_waker)
    });
    assert_eq!(allocations, 0);
    assert!(
        matches!(&outcome, Exit::FinalizationFailed(details)
        if matches!(details.primary, crate::PrimaryOutcome::Succeeded)
        && matches!(&details.first, crate::CleanupFailure::ReleaseDefect(defect) if defect.kind() == crate::DefectKind::Library(crate::LibraryDefect::ScopeCloseDriverDropped))
        && details.rest.is_empty()),
        "pending inline close lost its actual abandonment outcome"
    );
    assert_eq!(LOCALS.load(Ordering::Relaxed), 1);
    assert_eq!(HANDLES.load(Ordering::Relaxed), 1);
    assert_eq!(RELEASED.load(Ordering::Relaxed), 0);
    assert!(!blocked_release.value().ready.load(Ordering::Acquire));
    drop(outcome);
    drop(closing);
    drop(pulling);
    drop(reader);
    drop(opening);
    drop(source);
    let emission = probe.value().lock().take();
    drop(emission);
    drop(probe);
    drop(end);
    drop(blocked_release);
    assert_eq!(scopes.active(), 0);
    assert_eq!(bodies.children.active(), 0);
    reset();
    let end = storage.capture(Gate::new(true))?;
    let release_gate = storage.capture(Gate::new(false))?;
    let unrelated = storage.capture(Gate::new(false))?;
    let child = leaf(
        storage,
        &bodies.cleanup,
        1,
        end.try_clone()?,
        Some(release_gate.try_clone()?),
        false,
    );
    let probe = storage.capture(MetadataLock::new(None::<Emission<Item>>))?;
    let source = pending_body(
        storage,
        bodies,
        child,
        probe.try_clone()?,
        Some(unrelated.try_clone()?),
    );
    let opening = open(&source, scopes.checkout()?, storage);
    let (reader, closing) = success(drive(&opening, environment, frames));
    let pulling = crate::stream! { pull; reader: &reader, };
    let closing = closing.program(storage);
    let parent_wakes = Arc::new(Wakes(AtomicUsize::new(0)));
    let parent_waker = Waker::from(Arc::clone(&parent_wakes));
    let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
        let mut parent = pin!(
            closing
                .run_cancellable_with_frames(Arc::clone(environment), frames.try_clone().unwrap())
        );
        {
            let mut pull =
                pin!(pulling.run_cancellable_with_frames(
                    Arc::clone(environment),
                    frames.try_clone().unwrap()
                ));
            poll_to(pull.as_mut(), &waker, || {
                RELEASE_ENTERED.load(Ordering::Relaxed) == 2
            });
            let emission = probe.value().lock().as_ref().unwrap().try_clone().unwrap();
            poll_to(parent.as_mut(), &parent_waker, || {
                let registered = emission.value().restored.take();
                if let Some(waker) = registered {
                    emission.value().restored.register(&waker);
                    true
                } else {
                    false
                }
            });
            let before_completion = parent_wakes.0.load(Ordering::Relaxed);
            // This IO gate wakes ONLY the pull's distinct waker. The parent's
            // wake must come from the child ended record, not budget polling.
            release_gate.value().open();
            poll_to(pull.as_mut(), &waker, || {
                unrelated.value().entered.load(Ordering::Acquire)
            });
            assert!(
                parent_wakes.0.load(Ordering::Relaxed) > before_completion,
                "completed inline close did not wake busy parent trigger"
            );
            success(finish(parent.as_mut(), &parent_waker));
            assert_eq!(
                LOCALS.load(Ordering::Relaxed),
                0,
                "normal completed close forcibly dropped an active producer"
            );
            assert!(!unrelated.value().ready.load(Ordering::Acquire));
            assert!(
                pull.as_mut()
                    .poll(&mut Context::from_waker(&waker))
                    .is_pending()
            );
            drop(emission);
        }
        Exit::Success(())
    });
    assert_eq!(allocations, 0);
    success(outcome);
    assert_eq!(LOCALS.load(Ordering::Relaxed), 1);
    assert_eq!(HANDLES.load(Ordering::Relaxed), 1);
    assert_eq!(RELEASED.load(Ordering::Relaxed), 2);
    drop(closing);
    drop(pulling);
    drop(reader);
    drop(opening);
    drop(source);
    let emission = probe.value().lock().take();
    drop(emission);
    drop(probe);
    drop(end);
    drop(release_gate);
    drop(unrelated);
    assert_eq!(scopes.active(), 0);
    assert_eq!(bodies.children.active(), 0);
    assert!(wakes.0.load(Ordering::Relaxed) != 0);
    Ok(())
}
