//! Concrete native futures under the existing Step/Pending evaluator.
//! All pending, callback, terminal, context and listener storage is reserved
//! recursively before the graph factory is invoked.
use super::super::{DriveContext, ListenerId};
use super::{
    AssertUnwindSafe, Consume, Continuation, Demand, Description, Environment, Exit, Finish,
    FramePool, FrameReservation, MemoryError, Once, PhantomData, PreparedMemory,
    PreparedRunContext, PreparedTraceContext, RegionId, Spec, Step, TraceContext, Transition,
    catch_unwind, output_origin_reserve, output_origin_shape,
};
use crate::internal::runtime_storage::Pending;
use crate::memory::{RuntimeFrame, SharedRuntimeFrame};
use std::future::Future;
use std::pin::Pin;
use std::task::{Context as TaskContext, Poll};

/// Retained execution context metadata and permissions.
struct ContextState<V: Send + 'static, E: Send + 'static> {
    /// Cancellation listener retained until notification or removal.
    listener: Option<ListenerId>,
    /// Execution context retained across this operation.
    context: SharedRuntimeFrame,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> (V, E)>,
}
impl<V: Send + 'static, E: Send + 'static> Drop for ContextState<V, E> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if let Some(listener) = self.listener.take() {
            typed_context::<V, E>(&self.context)
                .root
                .contexts
                .unlink(listener);
        }
    }
}
/// Owned native cancellation authority with an already reserved listener.
///
/// This is not an ordinary System-backed Cancellation/NativeContext. No type
/// erasure loses the actual originating node or permits a late allocation.
/// The owner is deliberately not Clone: native code can move it into its future.
pub struct FutureContext<E: Send + 'static> {
    /// Current runtime state protected by this owner.
    state: RuntimeFrame,
    /// Whether the request has been recorded.
    requested: fn(&RuntimeFrame) -> bool,
    /// Callback or flag used to register a request on the retained state.
    request: fn(&RuntimeFrame) -> bool,
    /// Trace context selected for this operation.
    trace: fn(&RuntimeFrame) -> &TraceContext,
    /// Prepared trace context retained by this execution owner.
    prepared_trace: fn(&RuntimeFrame) -> Option<&PreparedTraceContext>,
    /// State held while waiting for readiness or settlement.
    wait: fn(
        &mut RuntimeFrame,
        &mut TaskContext<'_>,
    ) -> Poll<super::super::PreparedCancellationObservation>,
    /// Callback used to inspect the retained state without consuming it.
    probe: fn(&RuntimeFrame) -> Result<PreparedCancellationProbe, MemoryError>,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> E>,
}
/// Immutable, independently retained observation of the originating node.
pub struct PreparedCancellationProbe {
    /// Execution context retained across this operation.
    context: SharedRuntimeFrame,
    /// Whether the request has been recorded.
    requested: fn(&SharedRuntimeFrame) -> bool,
}
impl PreparedCancellationProbe {
    /// Check whether the selected request has been recorded.
    pub(crate) fn is_requested(&self) -> bool {
        (self.requested)(&self.context)
    }
}
/// The already-admitted affine cancellation listener, independent of E.
pub struct PreparedCancellationControl {
    /// Current runtime state protected by this owner.
    state: RuntimeFrame,
    /// Whether the request has been recorded.
    requested: fn(&RuntimeFrame) -> bool,
    /// State held while waiting for readiness or settlement.
    wait: fn(
        &mut RuntimeFrame,
        &mut TaskContext<'_>,
    ) -> Poll<super::super::PreparedCancellationObservation>,
}
impl PreparedCancellationControl {
    /// Check whether the selected request has been recorded.
    pub(crate) fn is_requested(&self) -> bool {
        (self.requested)(&self.state)
    }
    /// Poll this context's prepared cancellation listener.
    pub(crate) fn poll_cancelled(
        &mut self,
        cx: &mut TaskContext<'_>,
    ) -> Poll<super::super::PreparedCancellationObservation> {
        (self.wait)(&mut self.state, cx)
    }
}
impl<E: Send + 'static> FutureContext<E> {
    /// Retain the prepared context needed to observe cancellation.
    pub(crate) fn try_probe(&self) -> Result<PreparedCancellationProbe, MemoryError> {
        (self.probe)(&self.state)
    }
    /// Transfer the retained cancellation context into the control handle.
    pub(crate) fn into_cancellation_control(self) -> PreparedCancellationControl {
        PreparedCancellationControl {
            state: self.state,
            requested: self.requested,
            wait: self.wait,
        }
    }
    /// Observe whether the retained cancellation signal has been requested.
    #[must_use]
    pub fn is_requested(&self) -> bool {
        (self.requested)(&self.state)
    }
    /// Request cancellation through the retained prepared cancellation authority.
    #[must_use]
    pub fn request(&self) -> bool {
        (self.request)(&self.state)
    }
    /// Borrow the trace context retained by this execution owner.
    #[must_use]
    pub fn trace(&self) -> &TraceContext {
        (self.trace)(&self.state)
    }
    /// Borrow the actual prepared trace retained by this callback's context.
    #[must_use]
    pub fn prepared_trace(&self) -> Option<&PreparedTraceContext> {
        (self.prepared_trace)(&self.state)
    }
    /// Poll this operation's one pre-admitted cancellation notification registration directly.
    pub fn poll_cancelled(
        &mut self,
        cx: &mut TaskContext<'_>,
    ) -> Poll<super::super::PreparedCancellationObservation> {
        (self.wait)(&mut self.state, cx)
    }
    /// Reuses this operation's one pre-admitted notification registration.
    pub async fn cancelled(&mut self) -> super::super::PreparedCancellationObservation {
        std::future::poll_fn(|cx| (self.wait)(&mut self.state, cx)).await
    }
}
/// Project the retained frame as the exact prepared future context.
fn typed_context<V: Send + 'static, E: Send + 'static>(
    frame: &SharedRuntimeFrame,
) -> &PreparedRunContext<V, E> {
    // SAFETY: this projection is paired only with the exact typed share below;
    // the shared frame retains the immutable context for the returned borrow.
    unsafe { frame.pointer().cast::<PreparedRunContext<V, E>>().as_ref() }
}
/// Query the cancellation state through the retained typed context.
fn probe_requested<V: Send + 'static, E: Send + 'static>(frame: &SharedRuntimeFrame) -> bool {
    typed_context::<V, E>(frame).is_cancelled()
}
/// Construct a retained probe for the prepared cancellation state.
fn probe<V: Send + 'static, E: Send + 'static>(
    frame: &RuntimeFrame,
) -> Result<PreparedCancellationProbe, MemoryError> {
    // SAFETY: frame and vtable use the same exact ContextState<V,E> constructor.
    let state = unsafe { frame.pointer().cast::<ContextState<V, E>>().as_ref() };
    Ok(PreparedCancellationProbe {
        context: state.context.try_clone()?,
        requested: probe_requested::<V, E>,
    })
}
/// Check whether this prepared cancellation control has been requested.
fn requested<V: Send + 'static, E: Send + 'static>(frame: &RuntimeFrame) -> bool {
    // SAFETY: paired only with the exact ContextState<V,E> reservation below;
    // state is initialized and the immutable reference cannot escape this call.
    let state = unsafe { frame.pointer().cast::<ContextState<V, E>>().as_ref() };
    typed_context::<V, E>(&state.context).is_cancelled()
}
/// Publish a cancellation request through the selected authority.
fn request<V: Send + 'static, E: Send + 'static>(frame: &RuntimeFrame) -> bool {
    // SAFETY: same exact private frame/vtable pairing, retained node ownership.
    let state = unsafe { frame.pointer().cast::<ContextState<V, E>>().as_ref() };
    typed_context::<V, E>(&state.context).request_cancellation()
}
/// Borrow the current native trace from the retained future context.
fn trace<V: Send + 'static, E: Send + 'static>(frame: &RuntimeFrame) -> &TraceContext {
    // SAFETY: exact ContextState constructor/vtable pairing, immutable borrow
    // tied to the retained native context; never an unowned trace pointer.
    let state = unsafe { frame.pointer().cast::<ContextState<V, E>>().as_ref() };
    typed_context::<V, E>(&state.context).trace()
}
/// Borrow the trace retained by the exact prepared future context.
fn prepared_trace<V: Send + 'static, E: Send + 'static>(
    frame: &RuntimeFrame,
) -> Option<&PreparedTraceContext> {
    // SAFETY: this projection is paired with the initialized ContextState<V,E>
    // below. The returned borrow is tied to the frame that retains the context.
    let state = unsafe { frame.pointer().cast::<ContextState<V, E>>().as_ref() };
    typed_context::<V, E>(&state.context).prepared_trace()
}
/// Obtain an admitted cancellation waiter for this future context.
fn wait<V: Send + 'static, E: Send + 'static>(
    frame: &mut RuntimeFrame,
    cx: &mut TaskContext<'_>,
) -> Poll<super::super::PreparedCancellationObservation> {
    // SAFETY: unique FutureContext owns this initialized, never-pinned control
    // record. No reference to its mutable listener escapes this synchronous call.
    let state = unsafe { frame.pointer().cast::<ContextState<V, E>>().as_mut() };
    let Some(listener) = state.listener else {
        return Poll::Pending;
    };
    let context = typed_context::<V, E>(&state.context);
    context
        .root
        .contexts
        .observe(context.id, listener, cx.waker())
        .map_or(Poll::Pending, Poll::Ready)
}

/// Compute the typed backing demand for a prepared future's context.
pub(super) fn context_shape<V: Send + 'static, E: Send + 'static>() -> Result<Demand, MemoryError> {
    let mut demand = Demand::cell::<ContextState<V, E>>(false)
        .add(Demand::cell::<PreparedRunContext<V, E>>(false))?;
    demand.origin_frames = 2;
    Ok(demand)
}
/// Reserve the frame and owner needed by a prepared future context.
pub(super) fn reserve_context<V: Send + 'static, E: Send + 'static>(
    frames: &FramePool<'static>,
    context: &PreparedRunContext<V, E>,
) -> Result<FutureContext<E>, MemoryError> {
    let selection = context.persistent_selection()?;
    let (context, frames) = selection
        .as_ref()
        .map_or((context, frames), |(context, frames)| (context, frames));
    let capture = frames.reserve::<PreparedRunContext<V, E>>()?;
    let state = frames.reserve::<ContextState<V, E>>()?;
    let context = context.try_clone()?;
    let listener = context.root.contexts.listener(context.id)?;
    Ok(FutureContext {
        state: state.erase(ContextState {
            listener: Some(listener),
            context: capture.share(context),
            marker: PhantomData,
        }),
        requested: requested::<V, E>,
        request: request::<V, E>,
        trace: trace::<V, E>,
        prepared_trace: prepared_trace::<V, E>,
        wait: wait::<V, E>,
        probe: probe::<V, E>,
        marker: PhantomData,
    })
}
/// Type relationship retained by the native operation descriptor.
type NativeTypes<P, A, E, R> = fn() -> (P, A, E, R);
/// Concrete native-future factory retained as a lazy prepared graph description.
pub struct NativeFuture<F, P, A, E, R> {
    /// Callback that constructs the next concrete operation.
    factory: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<NativeTypes<P, A, E, R>>,
}
/// Construct a lazy native-future graph description from its concrete factory.
pub fn native_future<F, P, A, E, R>(factory: F) -> NativeFuture<F, P, A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
    F: FnOnce(Environment<R>, FutureContext<E>) -> P + Send + 'static,
{
    NativeFuture {
        factory,
        marker: PhantomData,
    }
}
/// Retains the completed outcome until the terminal continuation consumes it.
struct Terminal<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, V: Send + 'static> {
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<A, E>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<A, E>,
    /// Environment retained until this payload retires.
    _environment: Environment<R>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, V: Send + 'static>
    Consume<(), Step> for Terminal<A, E, R, V>
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let outcome = self.context.publish(self.outcome);
        self.finish.call(outcome).unwrap_or(Step::Done)
    }
}
/// Retained operation and controls needed for the next runtime transition.
struct Operation<
    F: Send + 'static,
    P: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    V: Send + 'static,
> {
    /// Concrete executable description selected for this phase.
    description: NativeFuture<F, P, A, E, R>,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Running<P, A, E, R, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Terminal<A, E, R, V>>,
    /// Environment retained for the duration of this operation.
    environment: Environment<R>,
    /// State retained for the current native operation.
    native: FutureContext<E>,
    /// Owner keeping the selected environment alive.
    retained_environment: Environment<R>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<A, E>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// State held while the operation is active and awaiting completion.
struct Running<P, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static, V: Send + 'static>
{
    /// Future retained until the active step can make progress.
    pending: P,
    /// Backing for terminal publication after the operation finishes.
    terminal: Option<FrameReservation<'static, Terminal<A, E, R, V>>>,
    /// Continuation that receives the completed operation outcome.
    finish: Option<Finish<A, E>>,
    /// Environment retained for the duration of this operation.
    environment: Option<Environment<R>>,
    /// Execution context retained across this operation.
    context: Option<PreparedRunContext<V, E>>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<P, A, E, R, V> Future for Running<P, A, E, R, V>
where
    P: Future<Output = Exit<A, E>> + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    V: Send + 'static,
{
    /// Value returned when the operation completes.
    type Output = Step;
    /// Poll the active state, retaining unfinished work for the next wake.
    fn poll(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<Step> {
        // SAFETY: Pending places Running once into stable region storage. Only
        // pending is structurally pinned; the Option control fields are Unpin.
        let this = unsafe { self.get_unchecked_mut() };
        let result = catch_unwind(AssertUnwindSafe(|| {
            // SAFETY: same stable field, exclusive poll; never moved afterwards.
            unsafe { Pin::new_unchecked(&mut this.pending) }.poll(cx)
        }));
        let outcome = match result {
            Ok(Poll::Pending) => {
                if let Some(context) = &this.context {
                    context.acknowledge_clock();
                }
                return Poll::Pending;
            }
            Ok(Poll::Ready(outcome)) => outcome,
            // Existing diagnostic contract, not a W05-18 accounting claim.
            Err(panic) => Exit::Die(super::super::panic_defect(this.panic.take(), panic)),
        };
        match (
            this.terminal.take(),
            this.finish.take(),
            this.context.take(),
            this.environment.take(),
        ) {
            (Some(terminal), Some(finish), Some(context), Some(environment)) => {
                context.acknowledge_clock();
                Poll::Ready(Step::More(Once::prepared(
                    terminal,
                    Terminal {
                        outcome,
                        finish,
                        _environment: environment,
                        context,
                    },
                )))
            }
            _ => Poll::Ready(Step::Done),
        }
    }
}
impl<F, P, A, E, R, V> Consume<(), Step> for Operation<F, P, A, E, R, V>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    V: Send + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
    F: FnOnce(Environment<R>, FutureContext<E>) -> P + Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        self.context
            .root
            .contexts
            .protected_failure(self.context.id, false);
        if self.context.is_cancelled() {
            return Step::More(Once::prepared(
                self.terminal,
                Terminal {
                    outcome: Exit::Interrupted,
                    finish: self.finish,
                    _environment: self.retained_environment,
                    context: self.context,
                },
            ));
        }
        let result = catch_unwind(AssertUnwindSafe(|| {
            (self.description.factory)(self.environment, self.native)
        }));
        match result {
            Ok(pending) => Step::Suspended(Pending::prepared(
                self.pending,
                Running {
                    pending,
                    terminal: Some(self.terminal),
                    finish: Some(self.finish),
                    environment: Some(self.retained_environment),
                    context: Some(self.context),
                    panic: self.panic,
                },
            )),
            Err(panic) => Step::More(Once::prepared(
                self.terminal,
                Terminal {
                    outcome: Exit::Die(super::super::panic_defect(self.panic, panic)),
                    finish: self.finish,
                    _environment: self.retained_environment,
                    context: self.context,
                },
            )),
        }
    }
}

/// Reserved factory, future and completion cells for a native-future invocation.
pub struct FutureAdmission<
    F: Send + 'static,
    P: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    V: Send + 'static,
> {
    /// Concrete operation to execute or retain through settlement.
    operation: FrameReservation<'static, Operation<F, P, A, E, R, V>>,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, Running<P, A, E, R, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Terminal<A, E, R, V>>,
    /// State retained for the current native operation.
    native: FutureContext<E>,
    /// Environment retained for the duration of this operation.
    environment: Environment<R>,
    /// Owner keeping the selected environment alive.
    retained_environment: Environment<R>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, E>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<F, P, A, E, R> Description for NativeFuture<F, P, A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
    F: FnOnce(Environment<R>, FutureContext<E>) -> P + Send + 'static,
{
}
impl<F, P, A, E, R> Spec for NativeFuture<F, P, A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
    F: FnOnce(Environment<R>, FutureContext<E>) -> P + Send + 'static,
{
    /// Success value produced by this description.
    type Value = A;
    /// Expected failure type carried by this description.
    type Error = E;
    /// Environment required by this description.
    type Env = R;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = FutureAdmission<F, P, A, E, R, V>;
    /// Reusable provisioned backing required by this description.
    type Storage = ();
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        _memory: &PreparedMemory<'static>,
        _region: RegionId,
        _capacity: usize,
        _frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<(), MemoryError> {
        let _ = cleanup;
        Ok(())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = (|| {
            Demand::cell::<Operation<F, P, A, E, R, V>>(false)
                .add(Demand::cell::<Running<P, A, E, R, V>>(false))?
                .add(Demand::cell::<Terminal<A, E, R, V>>(true))?
                .add(context_shape::<V, E>()?)
        })();
        demand?
            .add(Demand::panic_sites(1))?
            .add(output_origin_shape::<Self::Env, V, Self::Error>())
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &(),
        environment: &Environment<R>,
        context: &PreparedRunContext<V, E>,
        _enclosing: &crate::PreparedScope<E>,
        _cleanup: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        Self::reserve(frames, storage, environment, context)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        _storage: &(),
        environment: &Environment<R>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = (|| {
            let panic = context.reserve_panic()?;
            let operation = frames.reserve()?;
            let pending = frames.reserve()?;
            let terminal = frames.reserve()?;
            let environment_copy = environment.try_clone()?;
            let retained_environment = environment.try_clone()?;
            let retained_context = context.try_clone()?;
            let native = reserve_context(frames, context)?;
            Ok(FutureAdmission {
                operation,
                pending,
                terminal,
                environment: environment_copy,
                retained_environment,
                context: retained_context,
                panic,
                native,
            })
        })();
        match admitted {
            Ok(admitted) => {
                origin
                    .attach(environment.try_clone()?)
                    .map_err(|(error, _)| error)?;
                Ok(admitted)
            }
            Err(error) => Err(error),
        }
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<A, E>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.operation,
            Operation {
                description: self,
                pending: admission.pending,
                terminal: admission.terminal,
                environment: admission.environment,
                retained_environment: admission.retained_environment,
                native: admission.native,
                finish: finish.0,
                context: admission.context,
                panic: admission.panic,
            },
        )))
    }
}
