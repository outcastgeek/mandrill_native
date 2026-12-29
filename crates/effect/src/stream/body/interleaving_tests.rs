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
async fn release(mut handle: Handle) -> Exit<(), Error> {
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
) -> Result<Stream<Item, Error, Environment>, MemoryError> {
    let reads = storage.try_clone()?;
    Ok(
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
        },
    )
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
) -> Result<(), Box<dyn std::error::Error>> {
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
            return Ok(());
        }
    }
    Err("physical interleaving barrier was not reached".into())
}
/// Polls until the interleaving settles, with a finite progress bound.
fn finish<A: Send + 'static>(
    mut future: Pin<&mut impl Future<Output = Exit<A, Error>>>,
    waker: &Waker,
) -> Result<Exit<A, Error>, Box<dyn std::error::Error>> {
    for _ in 0..16384 {
        if let Poll::Ready(outcome) = future.as_mut().poll(&mut Context::from_waker(waker)) {
            return Ok(outcome);
        }
    }
    Err("interleaving did not settle".into())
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
type OpenedReaderEffect =
    Effect<(StreamReader<Item, Error, Environment>, Closing), Error, Environment>;

/// Opens a source and returns both its reader and a preadmitted scope-close operation.
fn open(
    source: &Stream<Item, Error, Environment>,
    owner: PreparedScopeOwner<Error>,
    storage: &EffectConstruction<Environment, Error>,
) -> Result<OpenedReaderEffect, MemoryError>
{
    let owner = MetadataLock::new(Some(owner));
    let source = source.try_clone()?;
    let selected = storage.try_clone()?;
    Ok(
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
        }, },
    )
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
            let _local = pin!(Local { probe: context.slot.try_clone().map_err(|error| Exit::Fail(capacity(error)))?, event: 0, _pin: PhantomPinned });
            context.append(child).await?;
            if let Some(after) = after { Wait(after).await; }
            Ok(())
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
            let _local = pin!(Local { probe: context.slot.try_clone().map_err(|error| Exit::Fail(capacity(error)))?, event, _pin: PhantomPinned });
            let binding = binding.map_err(|error| Exit::Fail(capacity(error)))?;
            let _resource = context.bind(binding).await?;
            context.emit(Item(Cell::new(id))).await?;
            Ok(())
        }
    }, }
}
type TwoReadersWithClose = (
    StreamReader<Item, Error, Environment>,
    StreamReader<Item, Error, Environment>,
    Closing,
);
/// Opens two readers in one scope whose reserved close operation is returned separately.
fn open_two(
    first: &Stream<Item, Error, Environment>,
    second: &Stream<Item, Error, Environment>,
    owner: PreparedScopeOwner<Error>,
    storage: &EffectConstruction<Environment, Error>,
) -> Result<Effect<TwoReadersWithClose, Error, Environment>, MemoryError> {
    let owner = MetadataLock::new(Some(owner));
    let first = first.try_clone()?;
    let second = second.try_clone()?;
    let selected = storage.try_clone()?;
    Ok(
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
        }, },
    )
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
pub(super) struct InterleavingFixture<'a> {
    pub(super) storage: &'a EffectConstruction<Environment, Error>,
    pub(super) bodies: &'a StreamBodyMemory<Item, Error>,
    pub(super) one_child: &'a StreamBodyMemory<Item, Error>,
    pub(super) two_bodies: &'a StreamBodyMemory<Item, Error>,
    pub(super) scopes: &'a crate::PreparedScopePool<Error>,
    pub(super) execution: &'a PreparedScopedExecution<Error>,
    pub(super) output: &'a crate::PreparedChunkPool<Item>,
    pub(super) environment: &'a Arc<Environment>,
    pub(super) frames: &'a RunFrames,
}

fn verify_parallel_append_and_close(
    f: &InterleavingFixture<'_>,
    poll_waker: &Waker,
) -> Result<(), Box<dyn std::error::Error>> {
    reset();
    let left_end = f.storage.capture(Gate::new(false))?;
    let right_end = f.storage.capture(Gate::new(false))?;
    let left = leaf(
        f.storage,
        &f.bodies.cleanup,
        1,
        left_end.try_clone()?,
        None,
        false,
    )?;
    let right = leaf(
        f.storage,
        &f.bodies.cleanup,
        2,
        right_end.try_clone()?,
        None,
        false,
    )?;
    let source = crate::stream! { body; storage: f.storage, memory: f.bodies, factory: move |context: StreamContext<Item, Error, Environment>| {
        let admitted = (|| Ok::<_, MemoryError>((left.try_clone()?, right.try_clone()?)))();
        async move {
            let (left, right) = admitted.map_err(|error| Exit::Fail(capacity(error)))?;
            let mut left_fut = pin!(context.append(left));
            let mut right_fut = pin!(context.append(right));
            let mut first_done = None;
            let mut second_done = None;
            let (left, right) = futures_util::future::poll_fn(|cx| {
                if first_done.is_none()
                    && let Poll::Ready(res) = left_fut.as_mut().poll(cx)
                {
                    first_done = Some(res);
                }
                if second_done.is_none()
                    && let Poll::Ready(res) = right_fut.as_mut().poll(cx)
                {
                    second_done = Some(res);
                }
                match (first_done.is_some(), second_done.is_some()) {
                    (true, true) => {
                        let Some(l) = first_done.take() else {
                            return Poll::Pending;
                        };
                        let Some(r) = second_done.take() else {
                            return Poll::Pending;
                        };
                        Poll::Ready((l, r))
                    }
                    _ => Poll::Pending,
                }
            })
            .await;
            left?; right?; Ok(())
        }
    }, };
    let program = crate::stream! { collect; stream: &source, storage: f.storage, execution: f.execution, output: f.output, limit: None, };
    let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
        let mut future = pin!(
            program.run_cancellable_with_frames(Arc::clone(f.environment), f.frames.try_clone()?)
        );
        poll_to(future.as_mut(), poll_waker, || {
            ACQUIRED.load(Ordering::Relaxed) == 6
                && left_end.value().entered.load(Ordering::Acquire)
                && right_end.value().entered.load(Ordering::Acquire)
        })?;
        assert_eq!(f.bodies.children.active(), 2);
        left_end.value().open();
        poll_to(future.as_mut(), poll_waker, || {
            RELEASED.load(Ordering::Relaxed) == 2 && f.bodies.children.active() == 1
        })?;
        assert_eq!(HANDLES.load(Ordering::Relaxed), 1);
        assert_eq!(RELEASED.load(Ordering::Relaxed), 2);
        right_end.value().open();
        finish(future.as_mut(), poll_waker)
    });
    assert_eq!(allocations, 0);
    assert_eq!(success(outcome?)?.len(), 0);
    assert_eq!(RELEASED.load(Ordering::Relaxed), 6);
    assert_eq!(HANDLES.load(Ordering::Relaxed), 2);
    assert_eq!(f.bodies.children.active(), 0);
    drop(program);
    drop(source);
    drop(left_end);
    drop(right_end);
    Ok(())
}

fn verify_sequential_and_failing_child(
    f: &InterleavingFixture<'_>,
) -> Result<(), Box<dyn std::error::Error>> {
    reset();
    let ready = f.storage.capture(Gate::new(true))?;
    let first = leaf(
        f.storage,
        &f.one_child.cleanup,
        1,
        ready.try_clone()?,
        None,
        false,
    )?;
    let second = leaf(
        f.storage,
        &f.one_child.cleanup,
        2,
        ready.try_clone()?,
        None,
        false,
    )?;
    let third = leaf(
        f.storage,
        &f.one_child.cleanup,
        3,
        ready.try_clone()?,
        None,
        false,
    )?;
    let source = crate::stream! { body; storage: f.storage, memory: f.one_child, factory: move |context: StreamContext<Item, Error, Environment>| {
        let admitted = (|| Ok::<_, MemoryError>((first.try_clone()?, second.try_clone()?, third.try_clone()?)))();
        async move {
            let (first, second, third) = admitted.map_err(|error| Exit::Fail(capacity(error)))?;
            context.append(first).await?; assert_eq!(context.memory.children.active(), 0);
            context.append(second).await?; assert_eq!(context.memory.children.active(), 0);
            context.append(third).await?; assert_eq!(context.memory.children.active(), 0);
            Ok(())
        }
    }, };
    let program = crate::stream! { collect; stream: &source, storage: f.storage, execution: f.execution, output: f.output, limit: None, };
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, f.environment, f.frames));
    assert_eq!(allocations, 0);
    assert_eq!(success(outcome?)?.len(), 0);
    assert_eq!(ORDER.load(Ordering::Relaxed), 123);
    assert_eq!(HANDLES.load(Ordering::Relaxed), 3);
    drop(program);
    drop(source);
    drop(ready);
    reset();
    let ready = f.storage.capture(Gate::new(true))?;
    let child = leaf(
        f.storage,
        &f.one_child.cleanup,
        1,
        ready.try_clone()?,
        None,
        true,
    )?;
    let source = crate::stream! { body; storage: f.storage, memory: f.one_child, factory: move |context: StreamContext<Item, Error, Environment>| {
        let child = child.try_clone();
        async move { context.append(child.map_err(|error| Exit::Fail(capacity(error)))?).await?; Ok(()) }
    }, };
    let program = crate::stream! { collect; stream: &source, storage: f.storage, execution: f.execution, output: f.output, limit: None, };
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, f.environment, f.frames));
    let outcome = outcome?;
    assert_eq!(allocations, 0);
    assert!(
        matches!(&outcome, Exit::FinalizationFailed(details) if matches!(details.primary, crate::PrimaryOutcome::Succeeded)
        && matches!(&details.first, crate::CleanupFailure::ReleaseFailure(Error::User(value)) if value.get() == 7) && details.rest.is_empty())
    );
    assert_eq!(ERROR_DROPS.load(Ordering::Relaxed), 0);
    assert_eq!(f.one_child.children.active(), 0);
    drop(outcome);
    assert_eq!(ERROR_DROPS.load(Ordering::Relaxed), 1);
    drop(program);
    drop(source);
    drop(ready);
    Ok(())
}

fn verify_global_lifo(f: &InterleavingFixture<'_>) -> Result<(), Box<dyn std::error::Error>> {
    reset();
    let first = resource_body(f.storage, f.two_bodies, 1, 4);
    let second = resource_body(f.storage, f.two_bodies, 2, 3);
    let opening = open_two(&first, &second, f.scopes.checkout()?, f.storage)?;
    let (open_result, allocations) =
        crate::telemetry::counted_test_allocations(|| {
            success(drive(&opening, f.environment, f.frames)?)
        });
    let (first_reader, second_reader, closing) = open_result?;
    assert_eq!(allocations, 0);
    assert_eq!(ACQUIRED.load(Ordering::Relaxed), 0);
    let second_pull = crate::stream! { pull; reader: &second_reader, };
    let first_pull = crate::stream! { pull; reader: &first_reader, };
    let (res, allocations) = crate::telemetry::counted_test_allocations(|| {
        let second_value = success(drive(&second_pull, f.environment, f.frames)?)?;
        let first_value = success(drive(&first_pull, f.environment, f.frames)?)?;
        assert!(matches!(&second_value, Chunk::One(value) if value.0.get() == 2));
        assert!(matches!(&first_value, Chunk::One(value) if value.0.get() == 1));
        drop((first_value, second_value));
        Ok::<_, Box<dyn std::error::Error>>(())
    });
    res?;
    assert_eq!(allocations, 0);
    assert_eq!(ORDER.load(Ordering::Relaxed), 0);
    let closing = closing.program(f.storage);
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&closing, f.environment, f.frames));
    assert_eq!(allocations, 0);
    success(outcome?)?;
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
    assert_eq!(f.scopes.active(), 0);
    Ok(())
}

fn verify_parent_close_on_drop(
    f: &InterleavingFixture<'_>,
    poll_waker: &Waker,
) -> Result<(), Box<dyn std::error::Error>> {
    reset();
    let end = f.storage.capture(Gate::new(true))?;
    let blocked_release = f.storage.capture(Gate::new(false))?;
    let child = leaf(
        f.storage,
        &f.bodies.cleanup,
        1,
        end.try_clone()?,
        Some(blocked_release.try_clone()?),
        false,
    )?;
    let probe = f.storage.capture(MetadataLock::new(None::<Emission<Item>>))?;
    let publisher = probe.try_clone()?;
    let source = crate::stream! { body; storage: f.storage, memory: f.bodies, factory: move |context: StreamContext<Item, Error, Environment>| {
        let child = child.try_clone(); let publisher = publisher.try_clone();
        async move {
            let child = child.map_err(|error| Exit::Fail(capacity(error)))?; let publisher = publisher.map_err(|error| Exit::Fail(capacity(error)))?;
            let emission = context.slot.try_clone().map_err(|error| Exit::Fail(capacity(error)))?;
            let previous = publisher.value().lock().replace(emission); drop(previous);
            let _local = pin!(Local { probe: context.slot.try_clone().map_err(|error| Exit::Fail(capacity(error)))?, event: 0, _pin: PhantomPinned });
            context.append(child).await?;
            Ok(())
        }
    }, };
    let opening = open(&source, f.scopes.checkout()?, f.storage)?;
    let (reader, closing) = success(drive(&opening, f.environment, f.frames)?)?;
    let pulling = crate::stream! { pull; reader: &reader, };
    let closing = closing.program(f.storage);
    let wake_counts = Arc::new(Wakes(AtomicUsize::new(0)));
    let trigger_waker = Waker::from(Arc::clone(&wake_counts));
    let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
        let mut parent = pin!(
            closing.run_cancellable_with_frames(Arc::clone(f.environment), f.frames.try_clone()?)
        );
        let before_drop;
        {
            let mut pull = pin!(
                pulling.run_cancellable_with_frames(Arc::clone(f.environment), f.frames.try_clone()?)
            );
            poll_to(pull.as_mut(), poll_waker, || {
                RELEASE_ENTERED.load(Ordering::Relaxed) == 2
            })?;
            let emission = probe
                .value()
                .lock()
                .as_ref()
                .ok_or("missing emission slot")?
                .try_clone()?;
            poll_to(parent.as_mut(), &trigger_waker, || {
                let registered = emission.value().restored.take();
                registered.is_some_and(|registered_waker| {
                    emission.value().restored.register(&registered_waker);
                    true
                })
            })?;
            assert_eq!(
                LOCALS.load(Ordering::Relaxed),
                0,
                "parent close dropped an actively owned pinned body"
            );
            assert_eq!(HANDLES.load(Ordering::Relaxed), 0);
            assert_eq!(f.bodies.children.active(), 1);
            drop(emission);
            before_drop = wake_counts.0.load(Ordering::Relaxed);
        }
        assert!(
            wake_counts.0.load(Ordering::Relaxed) > before_drop,
            "returning the active pull did not wake its parent trigger"
        );
        finish(parent.as_mut(), &trigger_waker)
    });
    let outcome = outcome?;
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
    assert_eq!(f.scopes.active(), 0);
    assert_eq!(f.bodies.children.active(), 0);
    Ok(())
}

fn verify_parent_close_on_completion(
    f: &InterleavingFixture<'_>,
    poll_waker: &Waker,
) -> Result<(), Box<dyn std::error::Error>> {
    reset();
    let end = f.storage.capture(Gate::new(true))?;
    let release_gate = f.storage.capture(Gate::new(false))?;
    let unrelated = f.storage.capture(Gate::new(false))?;
    let child = leaf(
        f.storage,
        &f.bodies.cleanup,
        1,
        end.try_clone()?,
        Some(release_gate.try_clone()?),
        false,
    )?;
    let probe = f.storage.capture(MetadataLock::new(None::<Emission<Item>>))?;
    let source = pending_body(
        f.storage,
        f.bodies,
        child,
        probe.try_clone()?,
        Some(unrelated.try_clone()?),
    );
    let opening = open(&source, f.scopes.checkout()?, f.storage)?;
    let (reader, closing) = success(drive(&opening, f.environment, f.frames)?)?;
    let pulling = crate::stream! { pull; reader: &reader, };
    let closing = closing.program(f.storage);
    let wake_counts = Arc::new(Wakes(AtomicUsize::new(0)));
    let trigger_waker = Waker::from(Arc::clone(&wake_counts));
    let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
        let mut parent = pin!(
            closing.run_cancellable_with_frames(Arc::clone(f.environment), f.frames.try_clone()?)
        );
        {
            let mut pull = pin!(
                pulling.run_cancellable_with_frames(Arc::clone(f.environment), f.frames.try_clone()?)
            );
            poll_to(pull.as_mut(), poll_waker, || {
                RELEASE_ENTERED.load(Ordering::Relaxed) == 2
            })?;
            let emission = probe
                .value()
                .lock()
                .as_ref()
                .ok_or("missing emission slot")?
                .try_clone()?;
            poll_to(parent.as_mut(), &trigger_waker, || {
                let registered = emission.value().restored.take();
                registered.is_some_and(|registered_waker| {
                    emission.value().restored.register(&registered_waker);
                    true
                })
            })?;
            let before_completion = wake_counts.0.load(Ordering::Relaxed);
            release_gate.value().open();
            poll_to(pull.as_mut(), poll_waker, || {
                unrelated.value().entered.load(Ordering::Acquire)
            })?;
            assert!(
                wake_counts.0.load(Ordering::Relaxed) > before_completion,
                "completed inline close did not wake busy parent trigger"
            );
            success(finish(parent.as_mut(), &trigger_waker)?)?;
            assert_eq!(
                LOCALS.load(Ordering::Relaxed),
                0,
                "normal completed close forcibly dropped an active producer"
            );
            assert!(!unrelated.value().ready.load(Ordering::Acquire));
            assert!(
                pull.as_mut()
                    .poll(&mut Context::from_waker(poll_waker))
                    .is_pending()
            );
            drop(emission);
        }
        Ok::<_, Box<dyn std::error::Error>>(Exit::Success(()))
    });
    assert_eq!(allocations, 0);
    success(outcome?)?;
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
    assert_eq!(f.scopes.active(), 0);
    assert_eq!(f.bodies.children.active(), 0);
    assert!(wake_counts.0.load(Ordering::Relaxed) != 0);
    Ok(())
}

/// Checks close ownership, pending pull restoration, and successor progress at controlled barriers.
pub(super) fn verify(f: &InterleavingFixture<'_>) -> Result<(), Box<dyn std::error::Error>> {
    let wake_counts = Arc::new(Wakes(AtomicUsize::new(0)));
    let poll_waker = Waker::from(Arc::clone(&wake_counts));
    verify_parallel_append_and_close(f, &poll_waker)?;
    verify_sequential_and_failing_child(f)?;
    verify_global_lifo(f)?;
    verify_parent_close_on_drop(f, &poll_waker)?;
    verify_parent_close_on_completion(f, &poll_waker)?;
    Ok(())
}
