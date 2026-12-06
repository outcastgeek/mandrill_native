//! Lexical resources over the existing prepared Scope phase/registered engine.
//! Empty guarded cells and actual finalizer/drain working sets are committed
//! BEFORE the root factory/acquisition. Unacquired entries never invoke release.
/// Checked resource access through retained publication ownership.
///
mod access;
/// Admitted closure controls for lexical resources.
///
mod closing;
/// Storage planning and dispatch for prepared resource bindings.
///
mod spec;
use super::environment::Publisher;
use super::{
    AssertUnwindSafe, Bindable, Bytes, Consume, Continuation, Defect, Demand, Description,
    Environment, Exit, Finish, FramePool, FrameReservation, Invoke, Layout, Leaf, LeafAdmission,
    MemoryError, Once, PhantomData, PreparedMemory, PreparedRunContext, ReadyTypes, RegionId, Spec,
    Step, Transition, binding_sealed, catch_unwind, leaf_dispatch, leaf_reserve, leaf_shape,
    output_origin_reserve, output_origin_shape, ready,
};
use crate::internal::runtime_storage::Settlement;
use crate::scope::Registered;
use crate::{PreparedScopeClose, PreparedScopeLimits, PreparedScopePool, PrimaryOutcomeRef};
pub use access::Access;
pub(super) use closing::Closing;
use std::sync::Mutex;

/// Retained handle allowing checked shared access to an acquired resource value.
pub struct ResourceValue<T: Send + Sync + 'static> {
    /// View retaining the backing while exposing shared access.
    pub(super) view: Environment<T>,
}
impl<T: Send + Sync + 'static> ResourceValue<T> {
    /// Acquire another checked ownership reference, returning a memory error if retention fails.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            view: self.view.try_clone()?,
        })
    }
    /// Borrow the retained resource value for the supplied callback.
    pub fn with<A>(&self, access: impl FnOnce(&T) -> A) -> Result<A, Defect> {
        self.view
            .with(access)
            .map_err(|_| Defect::from(crate::LibraryDefect::ResourceScopeEnded))
    }
}
/// Exclusive publication owner that retires an installed value on drop.
pub(super) struct ValueOwner<T: Send + Sync + 'static> {
    /// Owned value or retained view used by this state.
    pub(super) value: Publisher<T>,
}
impl<T: Send + Sync + 'static> Drop for ValueOwner<T> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        drop(self.value.take());
    }
}
/// Owns the publication authority needed to retire an abandoned value.
pub(super) struct Abandon<T: Send + Sync + 'static> {
    /// Owned value or retained view used by this state.
    pub(super) value: Publisher<T>,
}
impl<T: Send + Sync + 'static> Consume<(), ()> for Abandon<T> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) {
        drop(self.value.take());
    }
}
/// Admitted checked cell for transferring an owned value.
pub(super) struct Slot<T: Send + 'static> {
    /// Owned value or retained view used by this state.
    value: Environment<Mutex<Option<T>>>,
}
impl<T: Send + 'static> Slot<T> {
    /// Prepare the backing needed by this operation before it starts.
    pub(super) fn prepare<V: Send + 'static, E: Send + 'static>(
        frames: &FramePool<'static>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self, MemoryError> {
        let (publisher, value) = Environment::reserve(frames, context)?;
        publisher.install(Mutex::new(None));
        Ok(Self { value })
    }
    /// Retain another owner, returning an error if ownership cannot be acquired.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            value: self.value.try_clone()?,
        })
    }
    /// Replace the current slot value and retire the previous value after unlocking.
    pub(super) fn put(&self, value: T) -> Result<(), Defect> {
        let old = self.value.with(|cell| {
            cell.lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .replace(value)
        })?;
        drop(old);
        Ok(())
    }
    /// Transfer the stored value out of its owner.
    pub(super) fn take(&self) -> Result<Option<T>, Defect> {
        self.value.with(|cell| {
            cell.lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take()
        })
    }
}
/// Description combining typed acquisition, resource use and release ownership.
pub struct Resource<A, F, C> {
    /// Acquisition description or backing used before publication.
    acquire: A,
    /// Release callback or reserved release state for the acquired value.
    release: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> C>,
}
/// Construct acquisition, body and release descriptions without running application work.
pub fn resource<A, F, C>(acquire: A, release: F) -> Resource<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
    Resource {
        acquire,
        release,
        marker: PhantomData,
    }
}
impl<A, F, C> binding_sealed::Sealed for Resource<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
}
impl<A, F, C> Bindable for Resource<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
    /// Success value produced by this description.
    type Value = ResourceValue<A::Value>;
    /// Expected failure type carried by this description.
    type Error = A::Error;
    /// Environment required by this description.
    type Env = A::Env;
    /// Concrete description combining the source and its continuation.
    type Bound<B, N>
        = Using<A, F, C, B, N>
    where
        N: Description<Error = A::Error, Env = A::Env>,
        B: FnOnce(Self::Value) -> N + Send + 'static;
    /// Connect this operation to the supplied continuation.
    fn bind<B, N>(self, body: B) -> Self::Bound<B, N>
    where
        N: Description<Error = A::Error, Env = A::Env>,
        B: FnOnce(Self::Value) -> N + Send + 'static,
    {
        Using {
            resource: self,
            body,
            marker: PhantomData,
        }
    }
}
/// Description retaining Drop-backed resource ownership while its body executes.
pub struct Using<A, F, C, B, N> {
    /// Resource description or acquired owner retained by this phase.
    resource: Resource<A, F, C>,
    /// Operation or admitted storage for the body phase.
    body: B,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> N>,
}
/// Reusable provisioned backing for resource execution.
pub struct Storage<AS, NS, CS, E: Send + 'static> {
    /// Acquisition description or backing used before publication.
    acquire: AS,
    /// Operation or admitted storage for the body phase.
    body: NS,
    /// Cleanup authority retained through completion or abandonment.
    cleanup: CS,
    /// Provisioned backing for scopes opened by this operation.
    scopes: PreparedScopePool<E>,
}

/// Owns the release operation and any finalizer backing it still needs.
struct Release<
    A: Description,
    F: Send + 'static,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    N: Description<Error = A::Error, Env = A::Env>,
    V: Send + 'static,
> where
    A::Value: Sync,
{
    /// Owned value or retained view used by this state.
    value: Publisher<A::Value>,
    /// Callback that constructs the next concrete operation.
    factory: Slot<F>,
    /// Primary outcome retained while cleanup takes place.
    primary: Slot<Exit<N::Value, N::Error>>,
    /// Concrete reservations retained until execution or abandonment.
    admission: C::Admission<V>,
    /// Whether completion has already been observed.
    completed: FrameReservation<'static, ReleaseFinish<N, V>>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Invoke<(), N::Error>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: crate::CleanupFailures<N::Error>,
}
/// Retains the outcome and cleanup authority until release completes.
struct ReleaseFinish<N: Description, V: Send + 'static> {
    /// Primary outcome retained while cleanup takes place.
    primary: Exit<N::Value, N::Error>,
    /// Slot retaining the backing for this operation.
    slot: Slot<Exit<N::Value, N::Error>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<(), N::Error>,
    /// Execution context kept alive until this payload retires.
    _context: PreparedRunContext<V, N::Error>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: crate::CleanupFailures<N::Error>,
}
impl<N: Description, V: Send + 'static> Consume<Exit<(), N::Error>, Step> for ReleaseFinish<N, V> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, cleanup: Exit<(), N::Error>) -> Step {
        let cleanup = match self.slot.put(self.primary) {
            Ok(()) => cleanup,
            Err(defect) => {
                let mut accumulator =
                    crate::PreparedCleanupAccumulator::from_reserved(cleanup, self.cleanup_buffer);
                accumulator.append_cleanup(Exit::Die(defect));
                accumulator.finish()
            }
        };
        self.finish.call(cleanup).unwrap_or(Step::Done)
    }
}
impl<A, F, C, N, V> Consume<Finish<(), N::Error>, Step> for Release<A, F, C, N, V>
where
    A: Description,
    A::Value: Sync,
    N: Description<Error = A::Error, Env = A::Env>,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, finish: Finish<(), N::Error>) -> Step {
        let Some(value) = self.value.take() else {
            // No acquisition committed a value; canonical empty-entry cleanup is
            // a no-op, not ResourceReleasedTwice and never a release invocation.
            return Step::More(Once::prepared(
                self.failed,
                Invoke {
                    outcome: Exit::Success(()),
                    finish,
                },
            ));
        };
        let primary = match self.primary.take() {
            Ok(Some(primary)) => primary,
            Ok(None) => {
                return Step::More(Once::prepared(
                    self.failed,
                    Invoke {
                        outcome: Exit::Die(Defect::from(
                            crate::LibraryDefect::MissingInterpreterOutcome,
                        )),
                        finish,
                    },
                ));
            }
            Err(defect) => {
                return Step::More(Once::prepared(
                    self.failed,
                    Invoke {
                        outcome: Exit::Die(defect),
                        finish,
                    },
                ));
            }
        };
        let factory = self.factory.take();
        let produced = match factory {
            Ok(Some(factory)) => {
                catch_unwind(AssertUnwindSafe(|| factory(value, primary.primary())))
                    .map_err(|panic| super::super::panic_defect(self.panic, panic))
            }
            Ok(None) => Err(Defect::from(crate::LibraryDefect::FutureFactoryConsumed)),
            Err(defect) => Err(defect),
        };
        let completed = Once::prepared(
            self.completed,
            ReleaseFinish {
                primary,
                slot: self.primary,
                finish,
                _context: self.context,
                cleanup_buffer: self.cleanup_buffer,
            },
        );
        match produced {
            Ok(cleanup) => cleanup.dispatch(self.admission, Continuation(completed)).0,
            Err(defect) => Step::More(Once::prepared(
                self.failed,
                Invoke {
                    outcome: Exit::Die(defect),
                    finish: completed,
                },
            )),
        }
    }
}
// Retain the actual context NODE, not only a root-row/output owner, through
// queued outcome/callback destruction. Transfer the pre-held owner, never clone.
/// Retains the completed outcome until the terminal continuation consumes it.
struct Terminal<N: Description, V: Send + 'static> {
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<N::Value, N::Error>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Execution context kept alive until this payload retires.
    _context: PreparedRunContext<V, N::Error>,
}
impl<N: Description, V: Send + 'static> Consume<(), Step> for Terminal<N, V> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        self.finish.call(self.outcome).unwrap_or(Step::Done)
    }
}
/// Retains the controls that close the body phase and publish its result.
struct FinishBody<N: Description, V: Send + 'static> {
    /// Slot retaining the backing for this operation.
    slot: Slot<Exit<N::Value, N::Error>>,
    /// Closure operation or its retained controls.
    close: PreparedScopeClose<(), N::Error, V>,
    /// Transition or retained state reached after this phase.
    after: FrameReservation<'static, AfterClose<N, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Terminal<N, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: crate::CleanupFailures<N::Error>,
    /// Ownership retained while publishing this result.
    publication: Option<PublicationGuards>,
}
/// Owners retained across terminal outcome transfer.
struct PublicationGuards {
    /// Operation or state used before advancing this phase.
    before: Option<crate::PreparedPanicReservation>,
    /// Transition or retained state reached after this phase.
    after: AfterPublication,
}
/// Finalizes the transition after result publication.
struct AfterPublication {
    /// Callback that transfers the ready result to its consumer.
    publish: Option<crate::PreparedPanicReservation>,
    /// Cleanup authority retained through completion or abandonment.
    cleanup: Option<crate::PreparedPanicReservation>,
}
/// Retains the continuation and state needed after scope closure.
struct AfterClose<N: Description, V: Send + 'static> {
    /// Slot retaining the backing for this operation.
    slot: Slot<Exit<N::Value, N::Error>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Terminal<N, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: crate::CleanupFailures<N::Error>,
    /// Ownership retained while publishing this result.
    publication: Option<AfterPublication>,
}
/// Publish the acquired resource under the scope phase and retirement guards.
fn guarded_publish<T, V: Send + 'static, E: Send + 'static>(
    context: &PreparedRunContext<V, E>,
    outcome: Exit<T, E>,
    panic: Option<crate::PreparedPanicReservation>,
) -> Exit<T, E> {
    match catch_unwind(AssertUnwindSafe(|| context.publish(outcome))) {
        Ok(outcome) => outcome,
        Err(payload) => Exit::Die(super::super::panic_defect(panic, payload)),
    }
}
impl<N: Description, V: Send + 'static> Consume<Exit<N::Value, N::Error>, Step>
    for FinishBody<N, V>
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, result: Exit<N::Value, N::Error>) -> Step {
        // Publication follows guarded raw success, before cleanup; the body exit
        // remains owned (not cloned) so release may inspect borrowed primary.
        let (result, publication) = match self.publication {
            Some(guards) => (
                guarded_publish(&self.context, result, guards.before),
                Some(guards.after),
            ),
            None => (self.context.publish(result), None),
        };
        if let Err(defect) = self.slot.put(result) {
            return Step::More(Once::prepared(
                self.terminal,
                Terminal {
                    outcome: Exit::Die(defect),
                    finish: self.finish,
                    _context: self.context,
                },
            ));
        }
        let after = Once::prepared(
            self.after,
            AfterClose {
                slot: self.slot,
                terminal: self.terminal,
                finish: self.finish,
                context: self.context,
                cleanup_buffer: self.cleanup_buffer,
                publication,
            },
        );
        self.close
            .dispatch(Exit::Success(()), Continuation(after))
            .0
    }
}
impl<N: Description, V: Send + 'static> Consume<Exit<(), N::Error>, Step> for AfterClose<N, V> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, cleanup: Exit<(), N::Error>) -> Step {
        let primary = match self.slot.take() {
            Ok(Some(primary)) => primary,
            Ok(None) => Exit::Die(Defect::from(
                crate::LibraryDefect::MissingInterpreterOutcome,
            )),
            Err(defect) => Exit::Die(defect),
        };
        let (primary, cleanup_guard) = match self.publication {
            Some(guards) => (
                guarded_publish(&self.context, primary, guards.publish),
                Some(guards.cleanup),
            ),
            None => (self.context.publish(primary), None),
        };
        let mut accumulator =
            crate::PreparedCleanupAccumulator::from_reserved(primary, self.cleanup_buffer);
        if let Some(panic) = cleanup_guard {
            if let Err(payload) =
                catch_unwind(AssertUnwindSafe(|| accumulator.append_cleanup(cleanup)))
            {
                accumulator.append_cleanup(Exit::Die(super::super::panic_defect(panic, payload)));
            }
        } else {
            accumulator.append_cleanup(cleanup);
        }
        let outcome = accumulator.finish();
        Step::More(Once::prepared(
            self.terminal,
            Terminal {
                outcome,
                finish: self.finish,
                _context: self.context,
            },
        ))
    }
}
/// Carries ownership produced by a successful acquisition into publication.
struct Acquired<
    A: Description,
    B: Send + 'static,
    N: Description<Error = A::Error, Env = A::Env>,
    V: Send + 'static,
> where
    A::Value: Sync,
{
    /// Operation or admitted storage for the body phase.
    body: B,
    /// Owned value or retained view used by this state.
    value: Publisher<A::Value>,
    /// Retained handle used to access the owned operation or value.
    handle: ResourceValue<A::Value>,
    /// Concrete reservations retained until execution or abandonment.
    admission: N::Admission<V>,
    /// Control used to start the admitted operation.
    start: FrameReservation<'static, StartBody<A, B, N, V>>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Invoke<N::Value, N::Error>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Entry control for invoking the body after admission.
struct StartBody<
    A: Description,
    B: Send + 'static,
    N: Description<Error = A::Error, Env = A::Env>,
    V: Send + 'static,
> where
    A::Value: Sync,
{
    /// Operation or admitted storage for the body phase.
    body: B,
    /// Retained handle used to access the owned operation or value.
    handle: ResourceValue<A::Value>,
    /// Concrete reservations retained until execution or abandonment.
    admission: N::Admission<V>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Invoke<N::Value, N::Error>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<A, B, N, V> Consume<Exit<A::Value, A::Error>, Step> for Acquired<A, B, N, V>
where
    A: Description,
    A::Value: Sync,
    N: Description<Error = A::Error, Env = A::Env>,
    B: FnOnce(ResourceValue<A::Value>) -> N + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, acquired: Exit<A::Value, A::Error>) -> Step {
        let failure = match acquired {
            Exit::Success(value) => {
                // Install actual native T into its pre-owned guarded cell BEFORE
                // cancellation, publication or user body construction.
                self.value.install(value);
                return Step::More(Once::prepared(
                    self.start,
                    StartBody::<A, B, N, V> {
                        body: self.body,
                        handle: self.handle,
                        admission: self.admission,
                        failed: self.failed,
                        finish: self.finish,
                        context: self.context,
                        panic: self.panic,
                    },
                ));
            }
            Exit::Fail(error) => Exit::Fail(error),
            Exit::Die(defect) => Exit::Die(defect),
            Exit::Interrupted => Exit::Interrupted,
            Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
        };
        Step::More(Once::prepared(
            self.failed,
            Invoke {
                outcome: failure,
                finish: self.finish,
            },
        ))
    }
}
impl<A, B, N, V> Consume<(), Step> for StartBody<A, B, N, V>
where
    A: Description,
    A::Value: Sync,
    N: Description<Error = A::Error, Env = A::Env>,
    B: FnOnce(ResourceValue<A::Value>) -> N + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let body = if self.context.is_cancelled() {
            Err(Exit::Interrupted)
        } else {
            catch_unwind(AssertUnwindSafe(|| (self.body)(self.handle)))
                .map_err(|panic| Exit::Die(super::super::panic_defect(self.panic, panic)))
        };
        match body {
            Ok(body) => body.dispatch(self.admission, Continuation(self.finish)).0,
            Err(outcome) => Step::More(Once::prepared(
                self.failed,
                Invoke {
                    outcome,
                    finish: self.finish,
                },
            )),
        }
    }
}
/// Concrete per-invocation reservations for resource execution.
pub struct Admission<
    A: Description,
    F: Send + 'static,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    B: Send + 'static,
    N: Description<Error = A::Error, Env = A::Env>,
    V: Send + 'static,
> where
    A::Value: Sync,
{
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, Entry<A, F, C, B, N, V>>,
    /// Admitted controls carried into the next execution phase.
    controls: Controls<A, F, C, B, N, V>,
}
/// Concrete state retained between admission and continuation.
struct Controls<
    A: Description,
    F: Send + 'static,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    B: Send + 'static,
    N: Description<Error = A::Error, Env = A::Env>,
    V: Send + 'static,
> where
    A::Value: Sync,
{
    /// Acquisition description or backing used before publication.
    acquire: A::Admission<V>,
    /// Operation or admitted storage for the body phase.
    body: N::Admission<V>,
    /// Callback that constructs the next concrete operation.
    factory: Slot<F>,
    /// Primary outcome retained while cleanup takes place.
    primary: Slot<Exit<N::Value, N::Error>>,
    /// Owned value or retained view used by this state.
    value: Publisher<A::Value>,
    /// Retained handle used to access the owned operation or value.
    handle: ResourceValue<A::Value>,
    /// Resource value or retained state after acquisition succeeds.
    acquired: FrameReservation<'static, Acquired<A, B, N, V>>,
    /// Control used to start the admitted operation.
    start: FrameReservation<'static, StartBody<A, B, N, V>>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Invoke<N::Value, N::Error>>,
    /// Whether this operation has completed.
    finished: FrameReservation<'static, FinishBody<N, V>>,
    /// Transition or retained state reached after this phase.
    after: FrameReservation<'static, AfterClose<N, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Terminal<N, V>>,
    /// Closure operation or its retained controls.
    close: PreparedScopeClose<(), N::Error, V>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: crate::CleanupFailures<N::Error>,
    /// Context selected for the acquisition phase.
    acquire_context: PreparedRunContext<V, N::Error>,
    /// Reservation for a diagnostic from the body callback.
    body_panic: Option<crate::PreparedPanicReservation>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> C>,
}
/// Owns the description or value retained at this entry point.
struct Entry<
    A: Description,
    F: Send + 'static,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    B: Send + 'static,
    N: Description<Error = A::Error, Env = A::Env>,
    V: Send + 'static,
> where
    A::Value: Sync,
{
    /// Concrete executable description selected for this phase.
    description: Using<A, F, C, B, N>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Admitted controls carried into the next execution phase.
    controls: Controls<A, F, C, B, N, V>,
}
impl<A, F, C, B, N, V> Consume<(), Step> for Entry<A, F, C, B, N, V>
where
    A: Description,
    A::Value: Sync,
    N: Description<Error = A::Error, Env = A::Env>,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
    B: FnOnce(ResourceValue<A::Value>) -> N + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let controls = self.controls;
        let finished = Once::prepared(
            controls.finished,
            FinishBody {
                slot: controls.primary,
                close: controls.close,
                after: controls.after,
                terminal: controls.terminal,
                cleanup_buffer: controls.cleanup_buffer,
                finish: self.finish,
                context: controls.context,
                publication: None,
            },
        );
        if let Err(defect) = controls.factory.put(self.description.resource.release) {
            return Step::More(Once::prepared(
                controls.failed,
                Invoke {
                    outcome: Exit::Die(defect),
                    finish: finished,
                },
            ));
        }
        let acquired = Once::prepared(
            controls.acquired,
            Acquired::<A, B, N, V> {
                body: self.description.body,
                value: controls.value,
                handle: controls.handle,
                admission: controls.body,
                start: controls.start,
                failed: controls.failed,
                finish: finished,
                context: controls.acquire_context,
                panic: controls.body_panic,
            },
        );
        self.description
            .resource
            .acquire
            .dispatch(controls.acquire, Continuation(acquired))
            .0
    }
}
