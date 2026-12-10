//! Typed lowering target for the existing computation grammar. Descriptions stay
//! lazy; their concrete capture/continuation cells are admitted before invocation.
//! All transitions are the existing Step/Once evaluator, never a second runtime.
#![doc = include_str!("graph/README.md")]
/// Concrete deferred descriptions, branches, and selected invocation controls.
///
mod control;
/// Graph environment backing and late publication.
///
mod environment;
/// Prepared native future admission and typed context access.
///
mod future;
/// Concrete loop admission and reusable iteration controls.
///
mod looping;
/// Graph descriptions that map or capture complete exits.
///
mod outcome;
pub use future::{FutureContext, NativeFuture, native_future};
pub(crate) use future::{PreparedCancellationControl, PreparedCancellationProbe};
pub use outcome::{
    CaptureTransform, EitherTransform, ErrorTransform, Outcome, capture, either, map_error,
};
/// Prepared descriptors for importing native work into a typed graph.
///
mod import;
/// Prepared layer construction, composition and scoped finalization.
pub mod layer;
pub use import::{Import, ImportEnvironment, import, import_with_environment};
/// Admitted provider submission and prepared origin transfer.
///
mod scheduled;
pub(crate) use scheduled::scheduled_retiring;
pub use scheduled::{Scheduled, scheduled};
/// Prepared scope binding, execution, and closure.
///
mod scoped;
pub use scoped::{Scoped, ScopedProgram, scope, scope_construct};
/// Prepared child dispatch, observation, and settlement.
///
mod fork;
pub use fork::{
    Fork, Join, PreparedFiber, PreparedTraversalPool, Race, Traverse, race, race_on, traverse_on,
};
/// Typed provider outcomes admitted before dispatch.
///
mod provider_result;
pub use provider_result::{ProviderResultDescription, provider_result};
/// Prepared resource acquisition, lexical use, and release.
///
mod resource;
/// Linear scope permits and finite construction recipes.
///
pub mod scope_binding;
pub use environment::{Environment, PreparedEnvironmentPublisher, Provided, provide_some};
pub use resource::{Access, Resource, ResourceValue, Using, resource};
/// One-shot graph input publication in admitted backing.
///
mod late_input;
/// Prepared graph plans, root admission, and invocation.
///
mod run;
use super::{
    Domain, DynamicRunContract, Kind, Loss, PreparedInvocation, PreparedOutput,
    PreparedOutputOwnerReservation, PreparedPollInstrumentation, PreparedRunContext, Root, Store,
};
use crate::internal::runtime::{Finish, Step};
use crate::internal::runtime_storage::{Consume, Once};
use crate::memory::{
    Bytes, FramePool, FrameReservation, MemoryError, MemoryPolicy, PreparedMemory, RegionId,
    SharedSlot, SlotPool,
};
use crate::{Defect, Exit, PreparedTraceContext, TraceContext};
pub use control::{Branch, Defer, branch_left, branch_right, defer};
pub use late_input::{InputPublisher, InputRecipe, RootRecipe};
pub use looping::{WhileLoop, while_loop, while_loop_check_before_rearm};
pub use run::{
    ConstructedGraph, ConstructedGraphPlan, DeferredGraphAdmission, InputConstructor,
    OwnedConstructor, OwnedGraphAdmission, OwnedGraphInvocation, PendingGraphInvocation,
    PendingInputSharedGraph, PendingOwnedInputGraph, PendingOwnedInputSharedGraph,
    PendingOwnedSharedGraph, PendingSharedGraphInvocation, PreparedGraph, PreparedGraphPlan,
};
use std::alloc::Layout;
use std::marker::PhantomData;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

/// Compiler-derived storage, not callback pointer sizes or a transitive native
/// dependency promise. Every cell in this shape has an actual typed reservation.
#[derive(Clone, Copy, Debug)]
pub struct Demand {
    /// Layout large enough for every concrete frame cell required by the admitted description.
    pub frame_layout: Layout,
    /// Number of concrete frame reservations required by one admitted invocation.
    pub frames_per_run: usize,
    /// Number of continuation cells included in the per-run shape.
    pub continuations: usize,
    /// Number of description cells included in the per-run shape.
    pub descriptions: usize,
    /// Output-origin frames that may have to survive an iteration.
    pub origin_frames: usize,
    /// Origin-frame subset for environment handles selected at admission.
    pub environment_origin_frames: usize,
    /// Bytes required for the per-run record payload accounted by the plan.
    pub record_payload: Bytes,
    /// Simultaneously reserved independent cleanup accumulators per run.
    pub cleanup_sites: usize,
    /// Simultaneously admitted panic diagnostics per run.
    pub panic_sites: usize,
}
impl Demand {
    /// Add one concrete reserved callback cell per admitted run.
    #[doc(hidden)]
    pub fn with_reserved_callback_layout(self, layout: Layout) -> Result<Self, MemoryError> {
        let mut callback = Self::cell::<()>(false);
        callback.frame_layout = layout;
        callback.descriptions = 0;
        self.add(callback)
    }
    /// Access the backing cell selected by the retained handle.
    fn cell<T>(continuation: bool) -> Self {
        Self {
            frame_layout: Layout::new::<T>(),
            frames_per_run: 1,
            continuations: usize::from(continuation),
            descriptions: usize::from(!continuation),
            origin_frames: 0,
            environment_origin_frames: 0,
            record_payload: Bytes::new(0),
            cleanup_sites: 0,
            panic_sites: 0,
        }
    }
    /// Include the prepared cleanup requirements in this graph demand.
    const fn cleanup(sites: usize) -> Self {
        Self {
            frame_layout: Layout::new::<()>(),
            frames_per_run: 0,
            continuations: 0,
            descriptions: 0,
            origin_frames: 0,
            environment_origin_frames: 0,
            record_payload: Bytes::new(0),
            cleanup_sites: sites,
            panic_sites: 0,
        }
    }
    /// Include the selected number of panic diagnostic sites in the demand.
    const fn panic_sites(sites: usize) -> Self {
        Self {
            frame_layout: Layout::new::<()>(),
            frames_per_run: 0,
            continuations: 0,
            descriptions: 0,
            origin_frames: 0,
            environment_origin_frames: 0,
            record_payload: Bytes::new(0),
            cleanup_sites: 0,
            panic_sites: sites,
        }
    }
    /// Combine the two graph demands with checked size and count arithmetic.
    fn add(self, other: Self) -> Result<Self, MemoryError> {
        let layout = Layout::from_size_align(
            self.frame_layout.size().max(other.frame_layout.size()),
            self.frame_layout.align().max(other.frame_layout.align()),
        )
        .map_err(|_| MemoryError::InvalidLayout)?
        .pad_to_align();
        Ok(Self {
            frame_layout: layout,
            frames_per_run: self
                .frames_per_run
                .checked_add(other.frames_per_run)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            continuations: self
                .continuations
                .checked_add(other.continuations)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            descriptions: self
                .descriptions
                .checked_add(other.descriptions)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            origin_frames: self
                .origin_frames
                .checked_add(other.origin_frames)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            environment_origin_frames: self
                .environment_origin_frames
                .checked_add(other.environment_origin_frames)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            record_payload: self.record_payload.checked_add(other.record_payload)?,
            cleanup_sites: self
                .cleanup_sites
                .checked_add(other.cleanup_sites)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            panic_sites: self
                .panic_sites
                .checked_add(other.panic_sites)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        })
    }
}
/// Compute the frame demand for storing the graph's native origin records.
fn native_origins_shape<D: Send + 'static, V: Send + 'static, E: Send + 'static>()
-> Result<Demand, MemoryError> {
    use super::{NativeGraphOrigins, OriginSnapshot, OriginSnapshotReservation};
    Demand {
        frame_layout: OriginSnapshotReservation::<V, E>::layout(),
        frames_per_run: 1,
        continuations: 0,
        descriptions: 0,
        origin_frames: 1,
        environment_origin_frames: 0,
        record_payload: Bytes::new(0),
        cleanup_sites: 0,
        panic_sites: 0,
    }
    .add(Demand {
        frame_layout: NativeGraphOrigins::<D>::layout(),
        frames_per_run: 1,
        continuations: 0,
        descriptions: 0,
        origin_frames: 1,
        environment_origin_frames: 0,
        record_payload: Bytes::new(0),
        cleanup_sites: 0,
        panic_sites: 0,
    })?
    .add(output_owner_shape::<OriginSnapshot, V, E>())
}
/// Compute the backing demand for preserving the output's environment origin.
const fn output_origin_shape<R: Send + Sync + 'static, V: Send + 'static, E: Send + 'static>()
-> Demand {
    let mut demand = output_owner_shape::<Environment<R>, V, E>();
    demand.environment_origin_frames = 1;
    demand
}
/// Compute the concrete reservation demand for the selected output owner.
const fn output_owner_shape<T: Send + 'static, V: Send + 'static, E: Send + 'static>() -> Demand {
    Demand {
        frame_layout: PreparedOutputOwnerReservation::<T, V, E>::layout(),
        frames_per_run: 1,
        continuations: 0,
        descriptions: 0,
        origin_frames: 1,
        environment_origin_frames: 0,
        record_payload: Bytes::new(0),
        cleanup_sites: 0,
        panic_sites: 0,
    }
}
/// Reserve the owner needed to retain a selected environment with its output.
fn output_origin_reserve<R: Send + Sync + 'static, V: Send + 'static, E: Send + 'static>(
    frames: &FramePool<'static>,
    environment: &Environment<R>,
    context: &PreparedRunContext<V, E>,
) -> Result<PreparedOutputOwnerReservation<Environment<R>, V, E>, MemoryError> {
    context.reserve_environment_owner(frames, environment.origin_key())
}

/// Opaque authority wrappers keep private Step/Finish out of expansion APIs.
/// Only the common runtime constructs or consumes their private fields.
pub struct Continuation<A: Send + 'static, E: Send + 'static>(
    /// Continuation receiving the description's complete exit.
    pub(crate) Finish<A, E>,
);
/// Opaque wrapper carrying the next step of the common runtime trampoline.
pub struct Transition(#[doc = "Next transition for the shared runtime driver."] pub(crate) Step);
// Sealed implementation contract: ordinary Effect/Layer objects remain intact.
// Expansion returns inferred descriptors; opaque Arc recipes are not inspected.
/// Sealing traits for the concrete descriptions accepted by this module.
mod sealed {
    use super::{
        Bytes, Continuation, Demand, Environment, FramePool, Layout, MemoryError, PreparedMemory,
        PreparedRunContext, RegionId, Transition,
    };
    /// Sealed execution contract pairing a concrete description with its provisioned storage, admitted cells and runtime transitions.
    pub trait Spec: Send + Sized + 'static {
        /// Successful value produced by this computation.
        type Value: Send + 'static;
        /// Typed expected failure carried by this computation.
        type Error: Send + 'static;
        /// Environment type required by this computation's callbacks.
        type Env: Send + Sync + 'static;
        /// Concrete per-invocation reservations consumed when dispatch starts.
        type Admission<RootValue: Send + 'static>: Send + 'static;
        /// Reusable provisioned storage shared across admitted invocations.
        type Storage: Send + Sync + 'static;
        /// Provision this description's reusable storage for the requested run capacity in the selected memory region.
        fn provision<V: Send + 'static>(
            memory: &PreparedMemory<'static>,
            region: RegionId,
            capacity: usize,
            frames: &FramePool<'static>,
            cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
        ) -> Result<Self::Storage, MemoryError>;
        /// Compute additional reusable-storage bytes for the selected capacity and frame layout, reporting arithmetic overflow.
        fn storage_bytes<V: Send + 'static>(
            _capacity: usize,
            _layout: Layout,
        ) -> Result<Bytes, MemoryError> {
            Ok(Bytes::new(0))
        }
        // Mandatory per-description enclosing-scope demand: no composite may
        // silently inherit a default zero when it contains scoped operations.
        /// Compute this description's enclosing-scope finalizer demand, including nested descriptions.
        fn scope_finalizers() -> Result<usize, MemoryError>;
        /// Reserve this description's concrete invocation cells against the selected enclosing scope and cleanup context.
        fn reserve_scoped<V: Send + 'static>(
            frames: &FramePool<'static>,
            storage: &Self::Storage,
            environment: &Environment<Self::Env>,
            context: &PreparedRunContext<V, Self::Error>,
            enclosing: &crate::PreparedScope<Self::Error>,
            enclosing_cleanup: &PreparedRunContext<V, Self::Error>,
        ) -> Result<Self::Admission<V>, MemoryError>;
        /// Compute the concrete per-run frame and diagnostic demand for this description and root output type.
        fn shape<RootValue: Send + 'static>() -> Result<Demand, MemoryError>;
        /// Reserve the concrete owners required by this operation, returning a memory error when the selected capacity is unavailable.
        fn reserve<RootValue: Send + 'static>(
            frames: &FramePool<'static>,
            storage: &Self::Storage,
            environment: &Environment<Self::Env>,
            context: &PreparedRunContext<RootValue, Self::Error>,
        ) -> Result<Self::Admission<RootValue>, MemoryError>;
        /// Consume the description and its matching admission to produce the next common-runtime transition.
        fn dispatch<RootValue: Send + 'static>(
            self,
            admission: Self::Admission<RootValue>,
            finish: Continuation<Self::Value, Self::Error>,
        ) -> Transition;
    }
}
use sealed::Spec;
/// Sealed concrete descriptor emitted beneath the existing macro grammar.
pub trait Description: Spec {}

/// Retains the owned outcome and callback until invocation.
struct Invoke<A: Send + 'static, E: Send + 'static> {
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<A, E>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<A, E>,
}
impl<A: Send + 'static, E: Send + 'static> Consume<(), Step> for Invoke<A, E> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        self.finish.call(self.outcome).unwrap_or(Step::Done)
    }
}
/// Borrowed synchronous cancellation probe backed by the active prepared run context.
#[derive(Clone, Copy)]
pub struct SyncCancellation<'a> {
    /// Callback observing whether the active run context has been cancelled.
    check: &'a dyn Fn() -> bool,
}
impl SyncCancellation<'_> {
    /// Observe whether cancellation has been requested on the active run context.
    #[must_use]
    pub fn is_requested(self) -> bool {
        (self.check)()
    }
}
/// Concrete description invoked synchronously after checked admission.
trait Leaf: Description {
    /// Whether cancellation is checked before executing the leaf.
    fn check_cancellation() -> bool {
        true
    }
    /// Whether the leaf starts a new operation for protection accounting.
    fn begins_operation() -> bool {
        true
    }
    /// Invoke the concrete callback with the owned state paired with its frame.
    fn invoke(self, environment: &Self::Env) -> Exit<Self::Value, Self::Error>;
    /// Invoke the concrete callback with a borrowed synchronous cancellation probe.
    fn invoke_with_cancellation(
        self,
        environment: &Self::Env,
        _cancellation: SyncCancellation<'_>,
    ) -> Exit<Self::Value, Self::Error> {
        self.invoke(environment)
    }
}
/// Retains the leaf outcome and context until completion is published.
struct LeafTerminal<D: Description, V: Send + 'static> {
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<D::Value, D::Error>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<D::Value, D::Error>,
    /// Execution context kept alive until this payload retires.
    _context: PreparedRunContext<V, D::Error>,
}
impl<D: Description, V: Send + 'static> Consume<(), Step> for LeafTerminal<D, V> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        self.finish.call(self.outcome).unwrap_or(Step::Done)
    }
}
/// Retains the frames, environment, and diagnostics needed to invoke one leaf.
pub struct LeafAdmission<D: Description, RootValue: Send + 'static> {
    /// Concrete operation to execute or retain through settlement.
    operation: FrameReservation<'static, LeafOperation<D, RootValue>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, LeafTerminal<D, RootValue>>,
    /// Environment retained for the duration of this operation.
    environment: Environment<D::Env>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<RootValue, D::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Admitted leaf together with its completion and diagnostic backing.
struct LeafOperation<D: Description, RootValue: Send + 'static> {
    /// Concrete executable description selected for this phase.
    description: D,
    /// Environment retained for the duration of this operation.
    environment: Environment<D::Env>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, LeafTerminal<D, RootValue>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<D::Value, D::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<RootValue, D::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<D: Leaf, RootValue: Send + 'static> Consume<(), Step> for LeafOperation<D, RootValue> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        if D::begins_operation() {
            self.context
                .root
                .contexts
                .protected_failure(self.context.id, false);
        }
        let outcome = if D::check_cancellation() && self.context.is_cancelled() {
            Exit::Interrupted
        } else {
            let check = || self.context.is_cancelled();
            let cancellation = SyncCancellation { check: &check };
            // OPEN diagnostic ownership finding, shared with existing prepared
            // future adapter; no bounded-panic/accounting completion is asserted.
            catch_unwind(AssertUnwindSafe(|| {
                self.environment.with(|environment| {
                    self.description
                        .invoke_with_cancellation(environment, cancellation)
                })
            }))
            .unwrap_or_else(|panic| Err(super::panic_defect(self.panic, panic)))
            .unwrap_or_else(Exit::Die)
        };
        Step::More(Once::prepared(
            self.terminal,
            LeafTerminal::<D, RootValue> {
                outcome,
                finish: self.finish,
                _context: self.context,
            },
        ))
    }
}
/// Compute the frame and diagnostic demand for a leaf operation.
fn leaf_shape<D: Leaf, RootValue: Send + 'static>() -> Result<Demand, MemoryError> {
    Demand::cell::<LeafOperation<D, RootValue>>(false)
        .add(Demand::cell::<LeafTerminal<D, RootValue>>(true))?
        .add(Demand::panic_sites(1))
}
/// Reserve the entry, terminal, and diagnostic backing for a leaf.
fn leaf_reserve<D: Leaf, RootValue: Send + 'static>(
    frames: &FramePool<'static>,
    environment: &Environment<D::Env>,
    context: &PreparedRunContext<RootValue, D::Error>,
) -> Result<LeafAdmission<D, RootValue>, MemoryError> {
    Ok(LeafAdmission {
        operation: frames.reserve()?,
        terminal: frames.reserve()?,
        environment: environment.try_clone()?,
        context: context.try_clone()?,
        panic: context.reserve_panic()?,
    })
}
/// Dispatch a concrete leaf using its admitted frames and continuation.
fn leaf_dispatch<D: Leaf, RootValue: Send + 'static>(
    description: D,
    admission: LeafAdmission<D, RootValue>,
    finish: Finish<D::Value, D::Error>,
) -> Step {
    Step::More(Once::prepared(
        admission.operation,
        LeafOperation {
            description,
            environment: admission.environment,
            terminal: admission.terminal,
            finish,
            context: admission.context,
            panic: admission.panic,
        },
    ))
}
/// Owned success, including non-Clone payloads, inside one admitted description.
pub struct Success<A, E, R> {
    /// Owned value or retained view used by this state.
    value: A,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> (E, R)>,
}
/// Construct a prepared description that completes successfully with the supplied value.
pub fn success<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    value: A,
) -> Success<A, E, R> {
    Success {
        value,
        marker: PhantomData,
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Description
    for Success<A, E, R>
{
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Leaf for Success<A, E, R> {
    // Workflow::from_exit carries pure values without a cancellation precheck
    // or beginning a fresh native operation; final publication is unchanged.
    /// Whether cancellation is checked before executing the leaf.
    fn check_cancellation() -> bool {
        false
    }
    /// Whether the leaf starts a new operation for protection accounting.
    fn begins_operation() -> bool {
        false
    }
    /// Invoke the selected callback with its retained state.
    fn invoke(self, _environment: &R) -> Exit<A, E> {
        Exit::Success(self.value)
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Spec for Success<A, E, R> {
    /// Success value produced by this description.
    type Value = A;
    /// Expected failure type carried by this description.
    type Error = E;
    /// Environment required by this description.
    type Env = R;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = LeafAdmission<Self, V>;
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
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = leaf_shape::<Self, V>();
        demand?.add(output_origin_shape::<Self::Env, V, Self::Error>())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
        enclosing: &crate::PreparedScope<Self::Error>,
        enclosing_cleanup: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let _ = (enclosing, enclosing_cleanup);
        Self::reserve(frames, storage, environment, context)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        _storage: &Self::Storage,
        environment: &Environment<R>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = leaf_reserve(frames, environment, context);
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
        Transition(leaf_dispatch(self, admission, finish.0))
    }
}
/// Tracks the value, error, and environment types of a ready leaf.
type ReadyTypes<A, E, R> = fn() -> (A, E, R);
/// Synchronous leaf that computes a complete `Exit` from its environment.
pub struct Ready<F, A, E, R> {
    /// Callback retained until the enclosing operation invokes it.
    callback: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<ReadyTypes<A, E, R>>,
}
/// Construct a prepared description returning the supplied `Exit` outcome.
pub fn ready<F, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    callback: F,
) -> Ready<F, A, E, R>
where
    F: FnOnce(&R) -> Exit<A, E> + Send + 'static,
{
    Ready {
        callback,
        marker: PhantomData,
    }
}
impl<F, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Description
    for Ready<F, A, E, R>
where
    F: FnOnce(&R) -> Exit<A, E> + Send + 'static,
{
}
impl<F, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Leaf for Ready<F, A, E, R>
where
    F: FnOnce(&R) -> Exit<A, E> + Send + 'static,
{
    /// Invoke the selected callback with its retained state.
    fn invoke(self, environment: &R) -> Exit<A, E> {
        (self.callback)(environment)
    }
}
impl<F, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Spec for Ready<F, A, E, R>
where
    F: FnOnce(&R) -> Exit<A, E> + Send + 'static,
{
    /// Success value produced by this description.
    type Value = A;
    /// Expected failure type carried by this description.
    type Error = E;
    /// Environment required by this description.
    type Env = R;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = LeafAdmission<Self, V>;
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
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = leaf_shape::<Self, V>();
        demand?.add(output_origin_shape::<Self::Env, V, Self::Error>())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
        enclosing: &crate::PreparedScope<Self::Error>,
        enclosing_cleanup: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let _ = (enclosing, enclosing_cleanup);
        Self::reserve(frames, storage, environment, context)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        _storage: &Self::Storage,
        environment: &Environment<R>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = leaf_reserve(frames, environment, context);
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
        Transition(leaf_dispatch(self, admission, finish.0))
    }
}
/// Synchronous leaf that computes a complete `Exit` with borrowed cancellation observation.
pub struct ReadyChecked<F, A, E, R> {
    /// Callback retained until the enclosing operation invokes it.
    callback: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<ReadyTypes<A, E, R>>,
}
/// Construct a prepared synchronous description that can observe cancellation before committing.
#[must_use]
pub fn ready_checked<F, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    callback: F,
) -> ReadyChecked<F, A, E, R>
where
    F: FnOnce(&R, SyncCancellation<'_>) -> Exit<A, E> + Send + 'static,
{
    ReadyChecked {
        callback,
        marker: PhantomData,
    }
}
impl<F, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Description
    for ReadyChecked<F, A, E, R>
where
    F: FnOnce(&R, SyncCancellation<'_>) -> Exit<A, E> + Send + 'static,
{
}
impl<F, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Leaf
    for ReadyChecked<F, A, E, R>
where
    F: FnOnce(&R, SyncCancellation<'_>) -> Exit<A, E> + Send + 'static,
{
    /// Invoke the selected callback without an active cancellation probe.
    fn invoke(self, environment: &R) -> Exit<A, E> {
        let check = || false;
        (self.callback)(environment, SyncCancellation { check: &check })
    }
    /// Invoke the selected callback with the active run's synchronous cancellation probe.
    fn invoke_with_cancellation(
        self,
        environment: &R,
        cancellation: SyncCancellation<'_>,
    ) -> Exit<A, E> {
        (self.callback)(environment, cancellation)
    }
}
impl<F, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Spec
    for ReadyChecked<F, A, E, R>
where
    F: FnOnce(&R, SyncCancellation<'_>) -> Exit<A, E> + Send + 'static,
{
    /// Success value produced by this description.
    type Value = A;
    /// Expected failure type carried by this description.
    type Error = E;
    /// Environment required by this description.
    type Env = R;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = LeafAdmission<Self, V>;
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
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = leaf_shape::<Self, V>();
        demand?.add(output_origin_shape::<Self::Env, V, Self::Error>())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
        enclosing: &crate::PreparedScope<Self::Error>,
        enclosing_cleanup: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let _ = (enclosing, enclosing_cleanup);
        Self::reserve(frames, storage, environment, context)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        _storage: &Self::Storage,
        environment: &Environment<R>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = leaf_reserve(frames, environment, context);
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
        Transition(leaf_dispatch(self, admission, finish.0))
    }
}

/// Existing native sync callback grammar lowers here, preserving its owning
/// Rust language and fresh per-invocation values without a Clone requirement.
pub fn sync<F, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    callback: F,
) -> impl Description<Value = A, Error = E, Env = R>
where
    F: FnOnce() -> A + Send + 'static,
{
    Ready {
        callback: move |_: &R| Exit::Success(callback()),
        marker: PhantomData,
    }
}
/// Construct a prepared synchronous callback description with typed expected failure.
pub fn try_sync<F, M, A: Send + 'static, X, E: Send + 'static, R: Send + Sync + 'static>(
    callback: F,
    mapper: M,
) -> impl Description<Value = A, Error = E, Env = R>
where
    F: FnOnce() -> Result<A, X> + Send + 'static,
    M: FnOnce(X) -> E + Send + 'static,
{
    Ready {
        callback: move |_: &R| match callback() {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Fail(mapper(error)),
        },
        marker: PhantomData,
    }
}

/// Existing service env projection, with the environment owner retained by the
/// admitted leaf through the callback and its capture destruction.
pub fn service<F, A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    select: F,
) -> impl Description<Value = A, Error = E, Env = R>
where
    F: FnOnce(&R) -> A + Send + 'static,
{
    Ready {
        callback: move |environment: &R| Exit::Success(select(environment)),
        marker: PhantomData,
    }
}

/// The next description's concrete type is a checked dynamic capture contract:
/// reserve its WHOLE tree before invoking the producer with the previous value.
pub struct Bind<L, F, N> {
    /// Left-hand input, description, or admitted branch.
    left: L,
    /// Continuation or linked record reached after this state.
    next: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> N>,
}
/// Sealing trait for descriptions admitted to the graph binding interface.
mod binding_sealed {
    /// Private implementation boundary preventing external implementations of this contract.
    pub trait Sealed {}
    impl<D: super::Description> Sealed for D {}
}
/// Sealed existing grammar dispatch: computation vs lexical resource binding.
pub trait Bindable: binding_sealed::Sealed + Send + Sized + 'static {
    /// Successful value produced by this computation.
    type Value: Send + 'static;
    /// Typed expected failure carried by this computation.
    type Error: Send + 'static;
    /// Environment type required by this computation's callbacks.
    type Env: Send + Sync + 'static;
    /// Concrete description produced by attaching the continuation callback.
    type Bound<F, N>: Description<Value = N::Value, Error = Self::Error, Env = Self::Env>
    where
        N: Description<Error = Self::Error, Env = Self::Env>,
        F: FnOnce(Self::Value) -> N + Send + 'static;
    /// Attach the selected typed continuation while preserving the current ownership boundary.
    fn bind<F, N>(self, next: F) -> Self::Bound<F, N>
    where
        N: Description<Error = Self::Error, Env = Self::Env>,
        F: FnOnce(Self::Value) -> N + Send + 'static;
}
impl<D: Description> Bindable for D {
    /// Success value produced by this description.
    type Value = D::Value;
    /// Expected failure type carried by this description.
    type Error = D::Error;
    /// Environment required by this description.
    type Env = D::Env;
    /// Concrete description combining the source and its continuation.
    type Bound<F, N>
        = Bind<D, F, N>
    where
        N: Description<Error = D::Error, Env = D::Env>,
        F: FnOnce(D::Value) -> N + Send + 'static;
    /// Connect this operation to the supplied continuation.
    fn bind<F, N>(self, next: F) -> Self::Bound<F, N>
    where
        N: Description<Error = D::Error, Env = D::Env>,
        F: FnOnce(D::Value) -> N + Send + 'static,
    {
        Bind {
            left: self,
            next,
            marker: PhantomData,
        }
    }
}
/// Attach the selected typed continuation while preserving the current ownership boundary.
pub fn bind<P, F, N>(left: P, next: F) -> P::Bound<F, N>
where
    P: Bindable,
    N: Description<Error = P::Error, Env = P::Env>,
    F: FnOnce(P::Value) -> N + Send + 'static,
{
    left.bind(next)
}
/// Function pointer forwarding a lexical resource value to a tail success leaf.
type ResourceTailFinish<T, E, R> = fn(ResourceValue<T>) -> Success<ResourceValue<T>, E, R>;
/// Sealed tail-binding dispatch: concrete descriptions stay direct while lexical resources retain their scope boundary.
pub trait TailBindable: Bindable {
    /// Concrete description produced when this bindable appears in tail position.
    type Tail: Description<Value = Self::Value, Error = Self::Error, Env = Self::Env>;
    /// Convert this bindable into its tail description without adding a redundant bind continuation.
    #[must_use]
    fn into_description(self) -> Self::Tail;
}
impl<D: Description> TailBindable for D {
    /// Tail description preserves concrete descriptions directly.
    type Tail = Self;
    /// Return this description directly without wrapping in a redundant bind.
    fn into_description(self) -> Self::Tail {
        self
    }
}
impl<A, F, C> TailBindable for Resource<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, crate::PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
    /// Tail description preserves lexical resource acquisition and scoped release.
    type Tail = Using<
        A,
        F,
        C,
        ResourceTailFinish<A::Value, A::Error, A::Env>,
        Success<ResourceValue<A::Value>, A::Error, A::Env>,
    >;
    /// Bind the acquired resource directly to a success leaf so release remains lexical.
    fn into_description(self) -> Self::Tail {
        fn tail_success<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
            value: A,
        ) -> Success<A, E, R> {
            Success {
                value,
                marker: PhantomData,
            }
        }
        let finish: ResourceTailFinish<A::Value, A::Error, A::Env> = tail_success;
        self.bind(finish)
    }
}
/// Lower a tail bindable into its concrete description without adding a redundant bind node.
#[must_use]
pub fn tail<P: TailBindable>(source: P) -> P::Tail {
    source.into_description()
}
impl<L, F, N> Description for Bind<L, F, N>
where
    L: Description,
    N: Description<Error = L::Error, Env = L::Env>,
    F: FnOnce(L::Value) -> N + Send + 'static,
{
}
/// Admitted entry frame and continuation controls for a two-stage bind.
pub struct BindAdmission<
    L: Description,
    F,
    N: Description<Error = L::Error, Env = L::Env>,
    V: Send + 'static,
> where
    F: FnOnce(L::Value) -> N + Send + 'static,
{
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, BindEntry<L, F, N, V>>,
    /// Admitted controls carried into the next execution phase.
    controls: BindControls<L, F, N, V>,
}
/// Backing and retained state admitted for the two stages of a bind.
struct BindControls<
    L: Description,
    F,
    N: Description<Error = L::Error, Env = L::Env>,
    V: Send + 'static,
> where
    F: FnOnce(L::Value) -> N + Send + 'static,
{
    /// Control that hands the result to the next execution phase.
    continuation: FrameReservation<'static, BindContinuation<L, F, N, V>>,
    /// State retained until execution can resume.
    resume: FrameReservation<'static, BindResume<L, F, N, V>>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Invoke<N::Value, N::Error>>,
    /// Left-hand input, description, or admitted branch.
    left: L::Admission<V>,
    /// Continuation or linked record reached after this state.
    next: N::Admission<V>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Owns a bind description and its admitted controls before dispatch.
struct BindEntry<
    L: Description,
    F,
    N: Description<Error = L::Error, Env = L::Env>,
    V: Send + 'static,
> where
    F: FnOnce(L::Value) -> N + Send + 'static,
{
    /// Concrete executable description selected for this phase.
    description: Bind<L, F, N>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Admitted controls carried into the next execution phase.
    controls: BindControls<L, F, N, V>,
}
/// Resumes a bind after its left-hand description completes.
struct BindContinuation<
    L: Description,
    F,
    N: Description<Error = L::Error, Env = L::Env>,
    V: Send + 'static,
> where
    F: FnOnce(L::Value) -> N + Send + 'static,
{
    /// State retained until execution can resume.
    resume: FrameReservation<'static, BindResume<L, F, N, V>>,
    /// Admitted controls carried into the next execution phase.
    controls: BindNext<L, F, N, V>,
}
/// Control holding the continuation state when a bind resumes.
struct BindResume<
    L: Description,
    F,
    N: Description<Error = L::Error, Env = L::Env>,
    V: Send + 'static,
> where
    F: FnOnce(L::Value) -> N + Send + 'static,
{
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<L::Value, L::Error>,
    /// Admitted controls carried into the next execution phase.
    controls: BindNext<L, F, N, V>,
}
/// Retains the right-hand bind description until dispatch can start.
struct BindNext<
    L: Description,
    F,
    N: Description<Error = L::Error, Env = L::Env>,
    V: Send + 'static,
> where
    F: FnOnce(L::Value) -> N + Send + 'static,
{
    /// Callback retained until the enclosing operation invokes it.
    callback: F,
    /// Continuation or linked record reached after this state.
    next: N::Admission<V>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Invoke<N::Value, N::Error>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, L::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> L>,
}
impl<L, F, N, V> Consume<(), Step> for BindEntry<L, F, N, V>
where
    L: Description,
    N: Description<Error = L::Error, Env = L::Env>,
    F: FnOnce(L::Value) -> N + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let admission = self.controls;
        if admission.context.is_cancelled() {
            return Step::More(Once::prepared(
                admission.failed,
                Invoke {
                    outcome: Exit::Interrupted,
                    finish: self.finish,
                },
            ));
        }
        let finish = Once::prepared(
            admission.continuation,
            BindContinuation::<L, F, N, V> {
                resume: admission.resume,
                controls: BindNext {
                    callback: self.description.next,
                    next: admission.next,
                    failed: admission.failed,
                    finish: self.finish,
                    context: admission.context,
                    panic: admission.panic,
                    marker: PhantomData,
                },
            },
        );
        self.description
            .left
            .dispatch(admission.left, Continuation(finish))
            .0
    }
}
impl<L, F, N, V> Consume<Exit<L::Value, L::Error>, Step> for BindContinuation<L, F, N, V>
where
    L: Description,
    N: Description<Error = L::Error, Env = L::Env>,
    F: FnOnce(L::Value) -> N + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, outcome: Exit<L::Value, L::Error>) -> Step {
        Step::More(Once::prepared(
            self.resume,
            BindResume {
                outcome,
                controls: self.controls,
            },
        ))
    }
}
impl<L, F, N, V> Consume<(), Step> for BindResume<L, F, N, V>
where
    L: Description,
    N: Description<Error = L::Error, Env = L::Env>,
    F: FnOnce(L::Value) -> N + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let controls = self.controls;
        let outcome = self.outcome;
        let next = match outcome {
            Exit::Success(value) => {
                if controls.context.is_cancelled() {
                    Err(Exit::Interrupted)
                } else {
                    catch_unwind(AssertUnwindSafe(|| (controls.callback)(value)))
                        .map_err(|panic| Exit::Die(super::panic_defect(controls.panic, panic)))
                }
            }
            Exit::Fail(error) => Err(Exit::Fail(error)),
            Exit::Die(defect) => Err(Exit::Die(defect)),
            Exit::Interrupted => Err(Exit::Interrupted),
            Exit::FinalizationFailed(failure) => Err(Exit::FinalizationFailed(failure)),
        };
        match next {
            Ok(description) => {
                description
                    .dispatch(controls.next, Continuation(controls.finish))
                    .0
            }
            Err(outcome) => Step::More(Once::prepared(
                controls.failed,
                Invoke {
                    outcome,
                    finish: controls.finish,
                },
            )),
        }
    }
}
impl<L, F, N> Spec for Bind<L, F, N>
where
    L: Description,
    N: Description<Error = L::Error, Env = L::Env>,
    F: FnOnce(L::Value) -> N + Send + 'static,
{
    /// Success value produced by this description.
    type Value = N::Value;
    /// Expected failure type carried by this description.
    type Error = L::Error;
    /// Environment required by this description.
    type Env = L::Env;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = BindAdmission<L, F, N, V>;
    /// Reusable provisioned backing required by this description.
    type Storage = (L::Storage, N::Storage);
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<Self::Storage, MemoryError> {
        let _ = cleanup;
        Ok((
            L::provision::<V>(memory, region, capacity, frames, cleanup)?,
            N::provision::<V>(memory, region, capacity, frames, cleanup)?,
        ))
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        L::storage_bytes::<V>(capacity, layout)?
            .checked_add(N::storage_bytes::<V>(capacity, layout)?)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = (|| {
            L::shape::<V>()?
                .add(N::shape::<V>()?)?
                .add(Demand::cell::<BindEntry<L, F, N, V>>(false))?
                .add(Demand::cell::<BindContinuation<L, F, N, V>>(true))?
                .add(Demand::cell::<BindResume<L, F, N, V>>(true))?
                .add(Demand::cell::<Invoke<N::Value, N::Error>>(true))?
                .add(Demand::panic_sites(1))
        })();
        demand?.add(output_origin_shape::<Self::Env, V, Self::Error>())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        L::scope_finalizers()?
            .checked_add(N::scope_finalizers()?)
            .ok_or(MemoryError::ArithmeticOverflow)
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
        enclosing: &crate::PreparedScope<Self::Error>,
        enclosing_cleanup: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = (|| {
            Ok(BindAdmission {
                entry: frames.reserve()?,
                controls: BindControls {
                    continuation: frames.reserve()?,
                    resume: frames.reserve()?,
                    failed: frames.reserve()?,
                    left: L::reserve_scoped(
                        frames,
                        &storage.0,
                        environment,
                        context,
                        enclosing,
                        enclosing_cleanup,
                    )?,
                    next: N::reserve_scoped(
                        frames,
                        &storage.1,
                        environment,
                        context,
                        enclosing,
                        enclosing_cleanup,
                    )?,
                    context: context.try_clone()?,
                    panic: context.reserve_panic()?,
                },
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
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = (|| {
            Ok(BindAdmission {
                entry: frames.reserve()?,
                controls: BindControls {
                    continuation: frames.reserve()?,
                    resume: frames.reserve()?,
                    failed: frames.reserve()?,
                    left: L::reserve(frames, &storage.0, environment, context)?,
                    next: N::reserve(frames, &storage.1, environment, context)?,
                    context: context.try_clone()?,
                    panic: context.reserve_panic()?,
                },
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
        finish: Continuation<Self::Value, Self::Error>,
    ) -> Transition {
        let BindAdmission { entry, controls } = admission;
        Transition(Step::More(Once::prepared(
            entry,
            BindEntry {
                description: self,
                controls,
                finish: finish.0,
            },
        )))
    }
}
