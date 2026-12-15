//! Caller-funded ownership for the normal suspended Stream body protocol.
use super::{Chunk, Stream};
use crate::internal::destruction::MetadataLock;
use crate::internal::macro_future::{AsyncBindable, MacroContext};
use crate::internal::runtime;
use crate::memory::{Bytes, FramePool, MemoryError, PreparedMemory, RegionId, SharedFrameValue};
use crate::{
    Defect, EffectConstruction, Exit, LibraryDefect, PreparedCleanupConfig, PreparedPanicPool,
    PreparedScopePool, PreparedTransportFuture, ResourceValue, Scope, TransportFuture,
};
use std::alloc::Layout;
use std::future::Future;
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::Pin;
use std::task::{Context, Poll};

/// Physical suspended bodies and emission cells. Independent append children
/// use the caller's existing scope pool, including its own configured limits.
pub struct StreamBodyMemory<A: Send + 'static, E: Send + 'static> {
    /// Frames for the pinned producer futures.
    bodies: FramePool<'static>,
    /// Frames for the item slot and reader restoration notification.
    emissions: FramePool<'static>,
    /// Regional configuration for retaining and releasing the producer machine.
    cleanup: PreparedCleanupConfig<E>,
    /// Scope reservations for independently opened append children.
    children: PreparedScopePool<E>,
    /// Reservations for capturing producer and destruction panics.
    panics: PreparedPanicPool,
    /// Carries the emitted item type without owning an item.
    item: std::marker::PhantomData<fn() -> A>,
}
impl<A: Send + 'static, E: Send + 'static> StreamBodyMemory<A, E> {
    /// Exact frame layout reserved in `StreamBodyMemory` for one suspended producer `(M, F)`.
    #[must_use]
    pub const fn body_layout<M, F, R>() -> Layout
    where
        R: Send + Sync + 'static,
        M: Fn(StreamContext<A, E, R>) -> F + Send + Sync + 'static,
        F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
    {
        PreparedTransportFuture::<
            BodyInput<M, A, E, R>,
            StartBodyFn<M, F, A, E, R>,
            PreparedStreamBodyFuture<M, F, A, E, R>,
            (),
            BodyError<E>,
        >::layout()
    }
    /// Checked regional storage demand for `instances` suspended stream bodies and emission cells,
    /// excluding allocator headers and alignment padding. Caller-supplied cleanup, child-scope,
    /// and panic pools are accounted for separately.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the body or emission pools cannot be sized.
    pub fn storage_bytes(
        instances: NonZeroUsize,
        body_layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        FramePool::storage_bytes(instances.get(), body_layout)?.checked_add(
            FramePool::storage_bytes(instances.get(), Layout::new::<EmissionState<A>>())?,
        )
    }
    ///
    /// # Errors
    ///
    /// Propagates selected-region body/emission frame allocation and retained
    /// cleanup, child-scope or panic-storage ownership refusal.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        instances: NonZeroUsize,
        body_layout: Layout,
        cleanup: &PreparedCleanupConfig<E>,
        children: &PreparedScopePool<E>,
        panics: &PreparedPanicPool,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            bodies: memory.frames(region, instances.get(), body_layout)?,
            emissions: memory.frames(region, instances.get(), Layout::new::<EmissionState<A>>())?,
            cleanup: cleanup.try_clone()?,
            children: children
                .try_clone()?
                .with_panic_diagnostics(panics.try_clone()?)?,
            panics: panics.try_clone()?,
            item: std::marker::PhantomData,
        })
    }
    ///
    /// # Errors
    ///
    /// Returns the selected regional ownership refusal. The original handle
    /// and its stored recipe or value remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            bodies: self.bodies.try_clone()?,
            emissions: self.emissions.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
            children: self.children.try_clone()?,
            panics: self.panics.try_clone()?,
            item: std::marker::PhantomData,
        })
    }
}
/// Carries a non-success stream-body exit through the prepared transport.
struct BodyError<E>(/** The producer's failure exit. */ Exit<(), E>);
impl<E> From<Defect> for BodyError<E> {
    /// Converts an interpreter defect into a terminal stream-body exit.
    fn from(defect: Defect) -> Self {
        Self(Exit::Die(defect))
    }
}
/// Pinned transport for the suspended producer.
type Body<E> = TransportFuture<(), BodyError<E>>;
/// Shareable handoff state for an item and an active pull.
struct EmissionState<A> {
    /// Single item offered by the producer and taken by the reader.
    slot: MetadataLock<Option<A>>,
    /// Wakes an inline closer after the active pull restores its ownership.
    restored: futures_util::task::AtomicWaker,
}
/// Regional shared owner of the producer-to-reader handoff.
type Emission<A> = SharedFrameValue<EmissionState<A>>;
/// A reserved producer that can be bound to a reader's execution context.
trait Starter<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>: Send + 'static {
    /// Binds the reserved producer to its first pull's context.
    fn bind(self, context: StreamContext<A, E, R>) -> Body<E>;
}
/// Bound input passed into the named stream-body future constructor.
type BodyInput<M, A, E, R> = (
    StreamContext<A, E, R>,
    SharedFrameValue<M>,
    crate::PreparedPanicReservation,
);
/// Concrete function pointer type constructing a named stream-body future.
type StartBodyFn<M, F, A, E, R> =
    fn(BodyInput<M, A, E, R>) -> PreparedStreamBodyFuture<M, F, A, E, R>;

/// State machine driving a suspended stream body while capturing panics into prepared diagnostics.
#[allow(clippy::large_enum_variant)]
enum BodyFutureState<M, F, A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(StreamContext<A, E, R>) -> F + Send + Sync + 'static,
    F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
{
    /// Unstarted producer waiting for its first poll to invoke the factory.
    Init {
        context: StreamContext<A, E, R>,
        factory: SharedFrameValue<M>,
    },
    /// Active pinned producer future; `factory` remains live alongside it.
    Running {
        future: F,
        _factory: SharedFrameValue<M>,
    },
    /// Terminal state after completion or panic capture.
    Done,
}

/// Named future driving a prepared stream producer with exact nameable layout.
struct PreparedStreamBodyFuture<M, F, A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(StreamContext<A, E, R>) -> F + Send + Sync + 'static,
    F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
{
    state: BodyFutureState<M, F, A, E, R>,
    panic: Option<crate::PreparedPanicReservation>,
}

impl<M, F, A, E, R> Future for PreparedStreamBodyFuture<M, F, A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(StreamContext<A, E, R>) -> F + Send + Sync + 'static,
    F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
{
    type Output = Result<(), BodyError<E>>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: `state` is structurally pinned while in `Running`; `Init` and `Done`
        // contain no self-references and `panic` is `Unpin`.
        let this = unsafe { self.get_unchecked_mut() };
        if matches!(this.state, BodyFutureState::Init { .. }) {
            let BodyFutureState::Init { context, factory } =
                std::mem::replace(&mut this.state, BodyFutureState::Done)
            else {
                return Poll::Ready(Err(BodyError(Exit::Die(Defect::from(
                    LibraryDefect::FutureFactoryConsumed,
                )))));
            };
            let future = match catch_unwind(AssertUnwindSafe(|| (factory.value())(context))) {
                Ok(future) => future,
                Err(payload) => {
                    let defect = match this.panic.take() {
                        Some(reservation) => reservation.capture(payload),
                        None => Defect::from_panic(payload),
                    };
                    return Poll::Ready(Err(BodyError(Exit::Die(defect))));
                }
            };
            // SAFETY: `this.state` is currently `Done` (no pinned future live) and is pinned in place.
            unsafe { Pin::new_unchecked(&mut this.state) }.set(BodyFutureState::Running {
                future,
                _factory: factory,
            });
        }
        let outcome = match &mut this.state {
            BodyFutureState::Running { future, .. } => {
                match catch_unwind(AssertUnwindSafe(|| {
                    // SAFETY: `future` lives at this stable address until `Pin::set(Done)` below.
                    unsafe { Pin::new_unchecked(future) }.poll(cx)
                })) {
                    Ok(Poll::Pending) => return Poll::Pending,
                    Ok(Poll::Ready(result)) => result.map_err(BodyError),
                    Err(payload) => {
                        let defect = match this.panic.take() {
                            Some(reservation) => reservation.capture(payload),
                            None => Defect::from_panic(payload),
                        };
                        Err(BodyError(Exit::Die(defect)))
                    }
                }
            }
            BodyFutureState::Init { .. } | BodyFutureState::Done => Err(BodyError(Exit::Die(
                Defect::from(LibraryDefect::FutureFactoryConsumed),
            ))),
        };
        // SAFETY: `Pin::set` drops `Running { future, .. }` in place before setting `Done`.
        unsafe { Pin::new_unchecked(&mut this.state) }.set(BodyFutureState::Done);
        Poll::Ready(outcome)
    }
}

/// Construct a named stream-body future from its bound input.
fn start_body<M, F, A, E, R>(
    (context, factory, panic): BodyInput<M, A, E, R>,
) -> PreparedStreamBodyFuture<M, F, A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(StreamContext<A, E, R>) -> F + Send + Sync + 'static,
    F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
{
    PreparedStreamBodyFuture {
        state: BodyFutureState::Init { context, factory },
        panic: Some(panic),
    }
}

/// Type alias for the concrete transport future reservation of a prepared stream body.
type BodyTransportReservation<M, F, A, E, R> = PreparedTransportFuture<
    BodyInput<M, A, E, R>,
    StartBodyFn<M, F, A, E, R>,
    PreparedStreamBodyFuture<M, F, A, E, R>,
    (),
    BodyError<E>,
>;

/// Holds transport storage before a stream pull constructs the producer.
struct PendingBody<
    M: Fn(StreamContext<A, E, R>) -> F + Send + Sync + 'static,
    F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Pending future reservation specialized for the concrete named body future.
    reservation: BodyTransportReservation<M, F, A, E, R>,
    /// Retained factory moved into the reserved body on first pull.
    factory: SharedFrameValue<M>,
    /// Prepared panic diagnostic reservation moved into the reserved body on first pull.
    panic: crate::PreparedPanicReservation,
}
impl<M, F, A, E, R> Starter<A, E, R> for PendingBody<M, F, A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(StreamContext<A, E, R>) -> F + Send + Sync + 'static,
    F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
{
    /// Installs the execution context into the reserved transport.
    fn bind(self, context: StreamContext<A, E, R>) -> Body<E> {
        self.reservation.bind((context, self.factory, self.panic))
    }
}
/// Reserves the transport before invoking the producer factory and captures polling panics in selected storage.
fn reserve_body<M, F, A, E, R>(
    frames: &FramePool<'static>,
    factory: SharedFrameValue<M>,
    panic: crate::PreparedPanicReservation,
) -> Result<PendingBody<M, F, A, E, R>, MemoryError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(StreamContext<A, E, R>) -> F + Send + Sync + 'static,
    F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
{
    // The existing provider-future owner reserves the exact concrete pending
    // layout before any factory invocation. It pins/destructs F in place.
    let reservation = PreparedTransportFuture::reserve(
        frames,
        start_body::<M, F, A, E, R> as StartBodyFn<M, F, A, E, R>,
    )?;
    Ok(PendingBody {
        reservation,
        factory,
        panic,
    })
}
/// Owns the suspended body between calls to the stream reader.
struct Machine<S: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Reserved producer before the reader starts its first pull.
    start: Option<S>,
    /// Bound producer suspended between emitted items.
    body: Option<Body<E>>,
    /// Shared item slot and notification for restored ownership.
    emission: Emission<A>,
    /// Marks that a pull currently holds the producer outside the machine gate.
    busy: bool,
    /// Records that subsequent pulls should return end of stream.
    finished: bool,
    /// Diagnostic reservation for retiring the entire machine.
    release_panic: Option<crate::PreparedPanicReservation>,
    /// Diagnostic reservation for detaching the producer before an inline child close.
    body_drop_panic: Option<crate::PreparedPanicReservation>,
}
/// Temporarily owns the producer while polling outside the machine gate.
struct PullOwner<S: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Resource cell to which the detached producer will be restored.
    state: ResourceValue<MetadataLock<Machine<S, A, E>>>,
    /// Pending producer detached before the first pull binds it.
    start: Option<S>,
    /// Bound producer detached while its future is polled.
    body: Option<Body<E>>,
    /// Completion state to restore alongside the producer.
    finished: bool,
    /// Handoff control used to notify an inline closer after restoration.
    restore_waker: Emission<A>,
}
impl<S: Send + 'static, A: Send + 'static, E: Send + 'static> Drop for PullOwner<S, A, E> {
    /// Returns the producer to the machine, retires displaced values outside both gates, and wakes the closer.
    fn drop(&mut self) {
        let start = self.start.take();
        let body = self.body.take();
        let finished = self.finished;
        let displaced = self.state.with(move |state| {
            let mut state = state.lock();
            state.busy = false;
            state.finished = finished;
            (
                std::mem::replace(&mut state.start, start),
                std::mem::replace(&mut state.body, body),
            )
        });
        // Arbitrary suspended locals/destructors never run under either the
        // resource's read gate or the machine metadata gate.
        let mut failures = crate::defect::CleanupUnwinds::new();
        match displaced {
            Ok((start, body)) => {
                failures.capture(|| drop(start));
                failures.capture(|| drop(body));
            }
            Err(error) => failures.capture(|| drop(error)),
        }
        failures.capture(|| self.restore_waker.value().restored.wake());
        failures.finish();
    }
}
/// Erased callback for polling producer retirement during inline child closure.
type DropBodyPoll<E> = fn(
    &crate::memory::ErasedSharedFrame,
    Option<&crate::memory::ErasedSharedFrame>,
    &child::Recorded<E>,
    &mut Context<'_>,
) -> (Poll<Exit<(), E>>, bool);

/// This projection only detaches the restored suspended body for a pending
/// inline canonical child close. It never takes the machine resource itself.
struct DropBody<E: Send + 'static> {
    /// Erased capture of the typed resource that owns the machine.
    owner: crate::memory::ErasedSharedFrame,
    /// Erased emission control used for the restored-reader notification.
    waiter: Option<crate::memory::ErasedSharedFrame>,
    /// Typed retirement callback recovered through the erased owner.
    poll: DropBodyPoll<E>,
    /// Takes the registered reader restoration waker, when present.
    clear: fn(Option<&crate::memory::ErasedSharedFrame>) -> Option<std::task::Waker>,
}
impl<E: Send + 'static> DropBody<E> {
    /// Captures the machine resource and retains its restoration control while it is live.
    fn new<S: Send + 'static, A: Send + 'static>(
        storage: &EffectConstruction<impl Send + Sync + 'static, E>,
        state: &ResourceValue<MetadataLock<Machine<S, A, E>>>,
    ) -> Result<Self, MemoryError> {
        /// Detaches the producer for a pending inline close, waiting for an active pull without holding either gate.
        fn poll<S: Send + 'static, A: Send + 'static, E: Send + 'static>(
            owner: &crate::memory::ErasedSharedFrame,
            waiter: Option<&crate::memory::ErasedSharedFrame>,
            close: &child::Recorded<E>,
            context: &mut Context<'_>,
        ) -> (Poll<Exit<(), E>>, bool) {
            let Some(state) = owner.downcast_ref::<ResourceValue<MetadataLock<Machine<S, A, E>>>>()
            else {
                return (
                    Poll::Ready(Exit::Die(
                        crate::LibraryDefect::MissingInterpreterOutcome.into(),
                    )),
                    false,
                );
            };
            // A machine already released before reader construction has no
            // emission control and cannot own an inline canonical closer.
            let Some(waiter) = waiter.and_then(|waiter| waiter.downcast_ref::<EmissionState<A>>())
            else {
                return (Poll::Ready(Exit::Success(())), false);
            };
            let mut registered = false;
            loop {
                let taken = state.with(|state| {
                    let mut state = state.lock();
                    if !close.inline_pending() {
                        return Ok(None);
                    }
                    if state.busy {
                        return Err(());
                    }
                    if state.body.is_none() && state.start.is_none() {
                        return Ok(None);
                    }
                    state.finished = true;
                    Ok(Some((
                        state.start.take(),
                        state.body.take(),
                        state.body_drop_panic.take(),
                    )))
                });
                match taken {
                    // Resource invalidation already owns its destruction.
                    Err(_) | Ok(Ok(None)) => return (Poll::Ready(Exit::Success(())), registered),
                    Ok(Err(())) if registered => return (Poll::Pending, true),
                    Ok(Err(())) => {
                        // Register and recheck outside both gates; a restore
                        // between the first check and registration is not lost.
                        waiter.restored.register(context.waker());
                        close.register_trigger_waiter(context.waker());
                        registered = true;
                    }
                    Ok(Ok(Some((start, body, panic)))) => {
                        let Some(panic) = panic else {
                            return (
                                Poll::Ready(Exit::Die(
                                    crate::LibraryDefect::MissingInterpreterOutcome.into(),
                                )),
                                registered,
                            );
                        };
                        let outcome = match std::panic::catch_unwind(AssertUnwindSafe(|| {
                            let mut failures = crate::defect::CleanupUnwinds::new();
                            failures.capture(|| drop(start));
                            failures.capture(|| drop(body));
                            failures.finish();
                        })) {
                            Ok(()) => Exit::Success(()),
                            Err(payload) => Exit::Die(panic.capture(payload)),
                        };
                        return (Poll::Ready(outcome), registered);
                    }
                }
            }
        }
        /// Takes the restoration waker from its typed emission control.
        fn clear<A: Send + 'static>(
            waiter: Option<&crate::memory::ErasedSharedFrame>,
        ) -> Option<std::task::Waker> {
            waiter
                .and_then(|waiter| waiter.downcast_ref::<EmissionState<A>>())
                .and_then(|waiter| waiter.restored.take())
        }
        let waiter = match state.with(|state| state.lock().emission.try_clone()) {
            Ok(waiter) => Some(waiter?.into_erased()),
            Err(_) => None,
        };
        Ok(Self {
            owner: storage.capture(state.try_clone()?)?.into_erased(),
            waiter,
            poll: poll::<S, A, E>,
            clear: clear::<A>,
        })
    }
    /// Retains the erased machine and optional emission control with checked sharing.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            waiter: self
                .waiter
                .as_ref()
                .map(crate::memory::ErasedSharedFrame::try_clone)
                .transpose()?,
            poll: self.poll,
            clear: self.clear,
        })
    }
    /// Pairs retirement with a particular inline child close record.
    const fn into_trigger(self, close: SharedFrameValue<child::Recorded<E>>) -> BodyTrigger<E> {
        BodyTrigger {
            body: self,
            close,
            registered: false,
        }
    }
}
/// Future that retires a suspended producer before acknowledging inline child closure.
struct BodyTrigger<E: Send + 'static> {
    /// Erased producer retirement projection.
    body: DropBody<E>,
    /// Child close record that determines whether the inline path still owns closure.
    close: SharedFrameValue<child::Recorded<E>>,
    /// Tracks whether cancellation or completion needs to clear registered wakers.
    registered: bool,
}
impl<E: Send + 'static> Unpin for BodyTrigger<E> {}
impl<E: Send + 'static> Future for BodyTrigger<E> {
    /// Outcome of retiring the producer, including a captured destructor panic.
    type Output = Exit<(), E>;
    /// Polls retirement and clears both registrations before publishing a terminal result.
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        let value = self.get_mut();
        let (outcome, registered) = (value.body.poll)(
            &value.body.owner,
            value.body.waiter.as_ref(),
            value.close.value(),
            context,
        );
        value.registered |= registered;
        if outcome.is_ready() {
            value.clear_waiters();
        }
        outcome
    }
}
impl<E: Send + 'static> BodyTrigger<E> {
    /// Removes restoration and closure wakers and drops them outside their storage gates.
    fn clear_waiters(&mut self) {
        if self.registered {
            self.registered = false;
            // Clear before Ready, not just destruction: retained callback
            // frames may retire after the next acknowledgement starts.
            let restored = (self.body.clear)(self.body.waiter.as_ref());
            let ended = self.close.value().take_trigger_waiter();
            let mut failures = crate::defect::CleanupUnwinds::new();
            failures.capture(|| drop(restored));
            failures.capture(|| drop(ended));
            failures.finish();
        }
    }
}
impl<E: Send + 'static> Drop for BodyTrigger<E> {
    /// Clears retained wakers when the inline acknowledgement is abandoned.
    fn drop(&mut self) {
        self.clear_waiters();
    }
}

/// Macro-generated stream body context retaining emission, execution, and cancellation owners.
#[doc(hidden)]
pub struct StreamContext<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Effect execution context for binding programs and managing checkpoints.
    context: MacroContext<E, R>,
    /// Regional handoff cell used to emit values to the reader.
    slot: Emission<A>,
    /// Selected construction storage and capacity policy for body operations.
    storage: EffectConstruction<R, E>,
    /// Prepared body, closure, and diagnostic storage available to appended streams.
    memory: StreamBodyMemory<A, E>,
    /// Native context retained for running and closing appended sources.
    native: crate::NativeContext,
    /// Projection that can detach this body during inline append cleanup.
    drop_body: DropBody<E>,
}
/// One emission that yields control back to the reader before it completes.
struct Emit<A: Send + 'static> {
    /// Item awaiting its first offer into the handoff slot.
    value: Option<A>,
    /// Regional cell holding the offered item until the reader takes it.
    slot: Emission<A>,
    /// Tracks whether the first poll has transferred the item.
    offered: bool,
}
impl<A: Send + 'static> Unpin for Emit<A> {}
impl<A: Send + 'static> Future for Emit<A> {
    /// Acknowledges the offer after the reader resumes the producer.
    type Output = ();
    /// Offers once and suspends so the reader can take the item before resuming.
    fn poll(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<()> {
        let value = self.get_mut();
        if value.offered {
            return Poll::Ready(());
        }
        let previous = std::mem::replace(&mut *value.slot.value().slot.lock(), value.value.take());
        drop(previous);
        value.offered = true;
        Poll::Pending
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> StreamContext<A, E, R> {
    /// Shares the active scope and maps retention failure through the selected capacity policy.
    pub(super) fn scope(&self) -> Result<Scope<E>, Exit<(), E>> {
        self.context
            .scope_ref()
            .try_clone()
            .map_err(|error| runtime::capacity_failure(self.storage.on_capacity, error))
    }
    ///
    /// # Errors
    ///
    /// Returns the bound program's non-success exit, including interruption or
    /// selected runtime admission refusal. No success value is fabricated.
    pub async fn bind<P: AsyncBindable<E, R>>(&self, program: P) -> Result<P::Value, Exit<(), E>> {
        self.context.bind(program).await
    }
    ///
    /// # Errors
    ///
    /// The returned future reports selected-slot ownership refusal through the
    /// existing capacity channel, or a non-success exit if emission is interrupted.
    pub fn emit(&self, value: A) -> impl Future<Output = Result<(), Exit<(), E>>> + Send + 'static {
        let slot = self.slot.try_clone();
        let on_capacity = self.storage.on_capacity;
        async move {
            let slot = slot.map_err(|error| runtime::capacity_failure(on_capacity, error))?;
            Emit {
                value: Some(value),
                slot,
                offered: false,
            }
            .await;
            Ok(())
        }
    }
    ///
    /// # Errors
    ///
    /// Returns the existing non-success exit for interruption or scope checkpoint
    /// admission refusal.
    pub fn checkpoint(
        &self,
    ) -> Result<crate::internal::macro_future::MacroCheckpoint<E>, Exit<(), E>> {
        self.context.checkpoint()
    }
    ///
    /// # Errors
    ///
    /// Returns the existing non-success exit if closing the checkpointed scope
    /// suffix fails or is interrupted.
    pub async fn release(
        &self,
        checkpoint: crate::internal::macro_future::MacroCheckpoint<E>,
    ) -> Result<(), Exit<(), E>> {
        self.context.release(checkpoint).await
    }
    ///
    /// # Errors
    ///
    /// Returns the existing interruption or runtime cooperation failure exit.
    pub async fn cooperate(&self) -> Result<(), Exit<(), E>> {
        self.context.cooperate().await
    }
}

/// Admits a pull, takes exclusive polling ownership, and returns the next item or terminal outcome.
fn pull<S, A, E, R>(
    state: ResourceValue<MetadataLock<Machine<S, A, E>>>,
    storage: &EffectConstruction<R, E>,
    scope: &Scope<E>,
    memory: &StreamBodyMemory<A, E>,
) -> crate::Effect<Chunk<A>, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    S: Starter<A, E, R>,
{
    let admitted = (|| {
        Ok::<_, MemoryError>((
            storage.try_clone()?,
            scope.try_clone()?,
            memory.try_clone()?,
        ))
    })();
    let (selected, scope, memory) = match admitted {
        Ok(value) => value,
        Err(error) => return crate::Effect::construction_refused(storage, error),
    };
    let drop_body = match DropBody::new(storage, &state) {
        Ok(drop_body) => drop_body,
        Err(error) => return crate::Effect::construction_refused(storage, error),
    };
    let on_capacity = storage.on_capacity;
    crate::effect_future! { exit_with_context; storage: storage, body: move |environment, native: crate::NativeContext| {
        let admitted = (|| Ok::<_, MemoryError>((native.admitted()?.try_capture()?, native.try_clone()?, state.try_clone()?, selected.try_clone()?, scope.try_clone()?, memory.try_clone()?, drop_body.try_clone()?)))();
        async move {
            let (bridge_context, bridge_native, state, selected, scope, memory, drop_body) = match admitted { Ok(value) => value, Err(error) => return runtime::capacity_failure(on_capacity, error) };
            let taken = state.with(|state| {
                let mut state = state.lock();
                if state.busy { return Err(Exit::Die(crate::LibraryDefect::StreamReaderStillOwned.into())); }
                let emission = state.emission.try_clone().map_err(|error| runtime::capacity_failure(on_capacity, error))?;
                let bridge_emission = state.emission.try_clone().map_err(|error| runtime::capacity_failure(on_capacity, error))?;
                state.busy = true;
                Ok((state.start.take(), state.body.take(), state.finished, emission, bridge_emission))
            });
            let (start, body, finished, emission, bridge_emission) = match taken {
                Ok(Ok(taken)) => taken, Ok(Err(failure)) => return failure, Err(defect) => return Exit::Die(defect),
            };
            let mut owner = PullOwner { state, start, body, finished, restore_waker: emission };
            if finished { return Exit::Success(Chunk::End); }
            if owner.body.is_none() {
                let Some(start) = owner.start.take() else { return Exit::Die(crate::LibraryDefect::StreamProducerSlotMissing.into()); };
                let context = StreamContext {
                    context: MacroContext::with_scope(environment, bridge_context, scope),
                    slot: bridge_emission, storage: selected, memory, native: bridge_native, drop_body,
                };
                owner.body = Some(start.bind(context));
            }
            let outcome = std::future::poll_fn(|context| {
                let Some(body) = owner.body.as_mut() else { return Poll::Ready(Exit::Die(crate::LibraryDefect::StreamProducerSlotMissing.into())); };
                let polled = Pin::new(body).poll(context);
                let emitted = owner.restore_waker.value().slot.lock().take();
                if let Some(value) = emitted { return Poll::Ready(Exit::Success(Chunk::One(value))); }
                match polled {
                    Poll::Pending => Poll::Pending,
                    Poll::Ready(result) => {
                        owner.finished = true;
                        let body = owner.body.take();
                        drop(body);
                        Poll::Ready(match result {
                            Ok(()) => Exit::Success(Chunk::End),
                            Err(BodyError(failure)) => match failure.into_failure() { Ok(()) => Exit::Success(Chunk::End), Err(failure) => failure },
                        })
                    }
                }
            }).await;
            drop(owner);
            outcome
        }
    }, }
}

/// Creates a reader backed by the reserved body, emission slot, and panic diagnostics.
pub(super) fn from_body<M, F, A, E, R>(
    storage: &EffectConstruction<R, E>,
    memory: &StreamBodyMemory<A, E>,
    factory: M,
) -> Stream<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(StreamContext<A, E, R>) -> F + Send + Sync + 'static,
    F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
{
    let prepare = (|| {
        let callback = storage.recipes.reserve::<M>()?.initialize_shared(factory);
        Ok::<_, MemoryError>((callback, storage.try_clone()?, memory.try_clone()?))
    })();
    let (callback, selected, memory) = match prepare {
        Ok(value) => value,
        Err(error) => return Stream::capacity_refused(error, storage.on_capacity),
    };
    super::regional::from_open(storage, move |scope| {
        let prepare = (|| {
            Ok::<_, MemoryError>((
                callback.try_clone()?,
                memory.try_clone()?,
                scope.try_clone()?,
                selected.try_clone()?,
                selected.try_clone()?,
            ))
        })();
        let (callback, memory, read_scope, acquire_storage, read_storage) = match prepare {
            Ok(value) => value,
            Err(error) => return crate::Effect::construction_refused(&selected, error),
        };
        let acquisitions = match memory.try_clone() {
            Ok(value) => value,
            Err(error) => return crate::Effect::construction_refused(&selected, error),
        };
        let on_capacity = selected.on_capacity;
        let acquire = crate::effect_future! { exit_with_context; storage: &acquire_storage, body: move |_, _| {
            let prepare = (|| {
                let emission = acquisitions.emissions.reserve::<EmissionState<A>>()?.initialize_shared(EmissionState { slot: MetadataLock::new(None), restored: futures_util::task::AtomicWaker::new() });
                let [Some(factory_panic), Some(release_panic), Some(body_drop_panic)] = acquisitions.panics.try_reserve_group()? else { return Err(MemoryError::UnsupportedRunContract); };
                let start = reserve_body::<M, F, A, E, R>(&acquisitions.bodies, callback.try_clone()?, factory_panic)?;
                Ok::<_, MemoryError>(MetadataLock::new(Machine { start: Some(start), body: None, emission, busy: false, finished: false, release_panic: Some(release_panic), body_drop_panic: Some(body_drop_panic) }))
            })();
            async move { match prepare { Ok(state) => Exit::Success(state), Err(error) => runtime::capacity_failure(on_capacity, error) } }
        }, };
        let cleanup = match memory.cleanup.try_clone() {
            Ok(value) => value,
            Err(error) => return crate::Effect::construction_refused(&selected, error),
        };
        let source = super::regional::from_pull_future(
            &selected,
            &cleanup,
            acquire,
            move |state| pull(state, &read_storage, &read_scope, &memory),
            |state, _, _, _| release_machine(state),
        );
        crate::stream! { open_in; stream: source, scope: scope, }
    })
}

/// Retires the whole machine under its dedicated panic reservation.
fn release_machine<S: Send + 'static, A: Send + 'static, E: Send + 'static>(
    mut state: MetadataLock<Machine<S, A, E>>,
) -> std::future::Ready<Exit<(), E>> {
    let Some(panic) = state.get_mut().release_panic.take() else {
        return std::future::ready(Exit::Die(
            crate::LibraryDefect::MissingInterpreterOutcome.into(),
        ));
    };
    let outcome = match std::panic::catch_unwind(AssertUnwindSafe(|| drop(state))) {
        Ok(()) => Exit::Success(()),
        Err(payload) => Exit::Die(panic.capture(payload)),
    };
    std::future::ready(outcome)
}

/// Coordinates independently opened children and both paths to closing them.
mod child;
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> StreamContext<A, E, R> {
    ///
    /// # Errors
    ///
    /// The returned future reports checked context/slot/storage retention refusal
    /// or a non-success exit from running the appended source.
    pub fn append(
        &self,
        source: Stream<A, E, R>,
    ) -> impl Future<Output = Result<(), Exit<(), E>>> + Send + 'static {
        let prepare = (|| {
            Ok::<_, MemoryError>(Self {
                context: self.context.try_share()?,
                slot: self.slot.try_clone()?,
                storage: self.storage.try_clone()?,
                memory: self.memory.try_clone()?,
                native: self.native.clone(),
                drop_body: self.drop_body.try_clone()?,
            })
        })();
        let on_capacity = self.storage.on_capacity;
        async move {
            let bridge = prepare.map_err(|error| runtime::capacity_failure(on_capacity, error))?;
            child::append(bridge, source).await
        }
    }
}

#[cfg(test)]
/// Checks suspended-body ownership, pull cancellation, and append cleanup interleavings.
mod tests;
