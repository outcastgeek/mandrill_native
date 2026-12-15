//! Private Effect runtime coordination.

use super::runtime_storage::{Consume, Once, Pending, TaggedStep};
/// Prepared execution and context admission on the shared runtime.
///
mod prepared;
use crate::LibraryDefect;
use crate::memory::{
    FramePool, FrameReservation, MemoryError, RegionalOwner, RunFrames, SharedRuntimeFrame,
};
use crate::{Cancellation, Defect, Effect, Exit};
#[doc(hidden)]
pub use prepared::graph as prepared_graph;
pub use prepared::{
    ConstructionShape, ConstructionSite, ConstructionVacancy, DynamicRunContract, LeasedRunFuture,
    LeasedRunResult, PreparedCancellation, PreparedCancellationObservation,
    PreparedCancellationSignalWait, PreparedCancellationWait, PreparedConstructionPool,
    PreparedDriver, PreparedInvocation, PreparedNativeAdmission, PreparedNativeFuture,
    PreparedNativeReservation, PreparedOutput, PreparedOutputOwnerReservation,
    PreparedOutputOwnerView, PreparedOwnedDriver, PreparedPollHook, PreparedPollInstrumentation,
    PreparedRun, PreparedRunContext, PreparedRunDemand, PreparedRunPlan, ReservedOutputOrigins,
    construction_site, join_prepared_native,
};
pub use prepared::{NativeGraphOrigins, panic_defect};
use std::alloc::Global;
use std::cell::UnsafeCell;
use std::future::Future;
use std::mem::MaybeUninit;
use std::ops::Deref;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::task::Poll;

/// Type alias for finish in internal runtime.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
pub type Finish<A, E> = Once<Exit<A, E>, Step>;

/// Convert admission refusal into the caller-selected typed capacity outcome.
pub fn capacity_failure<A, E>(mapper: fn(MemoryError) -> E, error: MemoryError) -> Exit<A, E> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| Exit::Fail(mapper(error))))
        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)))
}

/// Variants of step used by internal runtime.
pub enum Step {
    /// Terminal trampoline state with no further work to drive.
    Done,
    /// Next one-shot operation to run through the trampoline.
    More(#[doc = "Continuation consumed by the next trampoline step."] Once<(), Self>),
    /// Pending future to poll before the trampoline can continue.
    Suspended(#[doc = "Future retaining the suspended operation."] Pending),
    /// Nested asynchronous evaluation using the common runtime driver.
    Composed(#[doc = "Future driving the nested evaluation."] Pending),
    /// Select native context for the next transition without wrapping its callback.
    Contextual(
        /// Next executable transition; consumed iteratively before polling it.
        TaggedStep,
        /// Native context to select for that transition and its current wait.
        PollContext,
    ),
}

impl Step {
    /// Wrap a boxed future as an ordinary suspended transition.
    pub(crate) fn suspended(pending: Pin<Box<dyn Future<Output = Self> + Send>>) -> Self {
        Self::Suspended(Pending::System(pending))
    }
    /// Wrap an ordinary boxed future as nested asynchronous evaluation.
    pub(crate) fn composed(pending: Pin<Box<dyn Future<Output = Self> + Send>>) -> Self {
        Self::Composed(Pending::System(pending))
    }
}

/// Owned native mode or a caller-admitted concrete hook; context copies retain
/// the same frame and require no physical storage admission.
#[derive(Clone)]
pub enum OwnedPollInstrumentation {
    /// Ordinary native execution context representation.
    Native(
        #[doc = "Shared instrumentation selected for ordinary execution."]
        Arc<dyn crate::PollInstrumentation>,
    ),
    /// Representation backed by explicitly prepared storage.
    Prepared(
        #[doc = "Concrete instrumentation retained in prepared backing."]
        PreparedPollInstrumentation,
    ),
}
impl OwnedPollInstrumentation {
    /// Retain the instrumentation selected for the current poll.
    pub(crate) fn try_capture(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Native(hook) => Ok(Self::Native(Arc::clone(hook))),
            Self::Prepared(hook) => hook.try_clone().map(Self::Prepared),
        }
    }
    /// Run the callback under the selected scope or instrumentation.
    pub(crate) fn with_scope<T>(
        &self,
        trace: &crate::TraceContext,
        run: impl FnOnce() -> T,
    ) -> Result<T, Defect> {
        match self {
            Self::Native(hook) => {
                let mut run = Some(run);
                let mut result = None;
                let mut repeated = false;
                hook.with_scope(trace, &mut || {
                    if let Some(run) = run.take() {
                        result = Some(run());
                    } else {
                        repeated = true;
                    }
                })?;
                if repeated {
                    // Discard a produced value exactly once; never rerun work.
                    return Err(Defect::static_message(
                        "poll hook invoked its callback more than once",
                    ));
                }
                result
                    .ok_or_else(|| Defect::static_message("poll hook did not invoke its callback"))
            }
            Self::Prepared(hook) => hook.with_ordinary_scope(trace, run),
        }
    }
}

/// Native state of the current trampoline transition, independent of its owner.
/// Replaced at context tags; it never accumulates prior transition callbacks.
pub struct PollContext {
    /// The trace snapshot belonging to this transition or native wait.
    trace: crate::telemetry::TraceSnapshot,
    /// Environment-selected native hook, absent for ordinary core execution.
    instrumentation: Option<OwnedPollInstrumentation>,
}

/// Typed context used by internal runtime.
pub struct Context {
    /// Cancellation source or link selected for this operation.
    pub(crate) cancellation: Cancellation,
    /// Failure origin retained for publication and diagnostics.
    origin: FailureOriginOwner,
    /// Trace context selected for this operation.
    pub(crate) trace: crate::TraceContext,
    /// Optional native poll context chosen through the application environment.
    pub(crate) instrumentation: Option<OwnedPollInstrumentation>,
    /// Clock observation retained as the current frontier.
    clock_frontier: ClockFrontier,
    /// Memory policy selected by this context in place of the enclosing policy.
    storage_override: Option<FailureOriginOwner>,
    /// Cleanup authority retained through completion or abandonment.
    cleanup: bool,
}

/// Failure publication state and owned clock frontier for an execution origin.
struct FailureOrigin {
    /// Whether the current failure arose in a protected region.
    protected: AtomicBool,
    /// Whether this origin belongs to a fiber.
    fiber: bool,
    /// Frontier retained while relating clock or context observations.
    frontier: crate::clock::Frontier,
    /// Frame storage owned by or inherited through this origin.
    storage: Option<RunStorage>,
}
/// Backing selected for execution and retirement.
enum RunStorage {
    /// Retain the frame backing on this origin.
    Frames(#[doc = "Frame pool configuration owned by this origin."] RunFrames),
    /// Use the backing retained by the enclosing origin.
    Inherited(#[doc = "Enclosing origin retained for its frame storage."] FailureOriginOwner),
}

/// Ownership backing for the selected failure origin.
enum FailureOriginOwner {
    /// Own the origin in ordinary system storage.
    Ordinary(
        #[doc = "Counted system owner of the failure origin."] RegionalOwner<FailureOrigin, Global>,
    ),
    /// Retain the origin in admitted frame storage.
    Prepared(#[doc = "Shared frame holding the exact failure-origin payload."] SharedRuntimeFrame),
}

impl FailureOriginOwner {
    /// Allocate a counted failure origin in ordinary storage.
    fn try_ordinary(origin: FailureOrigin) -> Result<Self, MemoryError> {
        RegionalOwner::try_new_in(origin, Global)
            .map(Self::Ordinary)
            .map_err(|_| MemoryError::BackingAllocationFailed)
    }
}

impl FailureOriginOwner {
    /// Retain another owner, returning an error if ownership cannot be acquired.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(origin) => origin.try_clone().map(Self::Ordinary),
            Self::Prepared(origin) => origin.try_clone().map(Self::Prepared),
        }
    }
}

impl Deref for FailureOriginOwner {
    /// Value reached through the retained owner.
    type Target = FailureOrigin;

    /// Borrow the value through this retained owner.
    fn deref(&self) -> &FailureOrigin {
        match self {
            Self::Ordinary(origin) => origin,
            Self::Prepared(origin) => {
                // SAFETY: ParallelContextReservation and evaluate_region_frames
                // construct this variant from the exact initialized FailureOrigin.
                unsafe { &*origin.pointer().cast::<FailureOrigin>().as_ptr() }
            }
        }
    }
}

/// Reserved context ownership needed before parallel child execution can start.
pub struct ParallelContextReservation(
    /// Uninitialized backing for a parallel child's failure origin.
    FrameReservation<'static, FailureOrigin>,
);

impl ParallelContextReservation {
    /// Compute the layout required by the retained concrete state.
    pub(crate) const fn layout() -> std::alloc::Layout {
        std::alloc::Layout::new::<FailureOrigin>()
    }

    /// Admit the concrete backing required by this operation.
    pub(crate) fn reserve(frames: &FramePool<'static>) -> Result<Self, MemoryError> {
        frames.reserve().map(Self)
    }
}

impl FailureOrigin {
    ///
    /// # Returns
    /// Type: `Self`.
    const fn root() -> Self {
        Self {
            protected: AtomicBool::new(false),
            fiber: false,
            frontier: crate::clock::Frontier::new(),
            storage: None,
        }
    }
}

/// Selects the origin that owns this context's clock frontier.
enum ClockFrontier {
    /// Use the frontier on this context's own failure origin.
    Own,
    /// Inherit clock observations from the selected parent origin.
    Parent(#[doc = "Parent failure origin retained for clock lookup."] FailureOriginOwner),
}

impl ClockFrontier {
    /// Retain another owner, returning an error if ownership cannot be acquired.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Own => Ok(Self::Own),
            Self::Parent(origin) => origin.try_clone().map(Self::Parent),
        }
    }
}

impl Context {
    /// Retain every authority before publishing a new owning context. A refused
    /// capture exposes no partial context and cannot select ordinary storage.
    pub(crate) fn try_capture(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            cancellation: self.cancellation.try_clone()?,
            origin: self.origin.try_clone()?,
            trace: self.trace.try_clone()?,
            instrumentation: self
                .instrumentation
                .as_ref()
                .map(OwnedPollInstrumentation::try_capture)
                .transpose()?,
            clock_frontier: self.clock_frontier.try_clone()?,
            storage_override: self
                .storage_override
                .as_ref()
                .map(FailureOriginOwner::try_clone)
                .transpose()?,
            cleanup: self.cleanup,
        })
    }
    /// Admit a cancellation child linked to this execution context.
    pub(crate) fn reserve_linked_cancellation(&self) -> Result<Cancellation, MemoryError> {
        match self
            .storage_origin()
            .and_then(|origin| origin.storage.as_ref())
        {
            Some(RunStorage::Frames(frames)) => {
                frames.reserve_linked_cancellation(&self.cancellation)
            }
            Some(RunStorage::Inherited(_)) | None => Err(MemoryError::MissingRuntimeStorage),
        }
    }
    /// Admit the cancellation owner used by this context's loader.
    pub(crate) fn reserve_loader_cancellation(
        &self,
    ) -> Result<crate::cancellation::LoaderCancellation, MemoryError> {
        match self
            .storage_origin()
            .and_then(|origin| origin.storage.as_ref())
        {
            Some(RunStorage::Frames(frames)) => {
                frames.reserve_loader_cancellation(&self.cancellation)
            }
            Some(RunStorage::Inherited(_)) | None => Err(MemoryError::MissingRuntimeStorage),
        }
    }

    /// Reserve a local tree for children of the selected cancellation origin.
    pub(crate) fn cancellation_children(
        &self,
    ) -> Result<Option<crate::PreparedCancellationTree>, MemoryError> {
        match self
            .storage_origin()
            .and_then(|origin| origin.storage.as_ref())
        {
            Some(RunStorage::Frames(frames)) => frames.cancellation_children(&self.cancellation),
            Some(RunStorage::Inherited(_)) | None => Ok(None),
        }
    }
    /// Follow inherited storage links to the origin that supplies frames.
    fn storage_origin(&self) -> Option<&FailureOriginOwner> {
        let mut origin = self.storage_override.as_ref().unwrap_or(&self.origin);
        loop {
            match &origin.storage {
                Some(RunStorage::Frames(_)) => return Some(origin),
                Some(RunStorage::Inherited(parent)) => origin = parent,
                None => return None,
            }
        }
    }
    /// Retain the supplied run frames as this context's selected storage.
    pub(crate) fn with_run_frames(&self, frames: RunFrames) -> Result<Self, MemoryError> {
        let origin = ParallelContextReservation::reserve(&frames.work)?;
        let mut context = self.try_capture()?;
        context.storage_override = Some(FailureOriginOwner::Prepared(origin.0.share(
            FailureOrigin {
                storage: Some(RunStorage::Frames(frames)),
                ..FailureOrigin::root()
            },
        )));
        Ok(context)
    }
    /// Retain the current storage origin for an enclosing derived context.
    fn inherit_storage(&self) -> Result<Option<RunStorage>, MemoryError> {
        self.storage_origin()
            .map(|origin| origin.try_clone().map(RunStorage::Inherited))
            .transpose()
    }
    /// Borrow the frame pool selected for this operation.
    pub(crate) fn frames(&self) -> Option<&FramePool<'static>> {
        self.storage_origin()
            .and_then(|origin| match &origin.storage {
                Some(RunStorage::Frames(pools)) => Some(if self.cleanup {
                    &pools.cleanup
                } else {
                    &pools.work
                }),
                Some(RunStorage::Inherited(_)) | None => None,
            })
    }

    /// Borrow the cleanup frame pool selected by the storage origin.
    pub(crate) fn cleanup_frames(&self) -> Option<&FramePool<'static>> {
        match &self.storage_origin()?.storage {
            Some(RunStorage::Frames(pools)) => Some(&pools.cleanup),
            Some(RunStorage::Inherited(_)) | None => None,
        }
    }
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub(crate) fn cancelled(&self) -> bool {
        self.cancellation.is_requested()
    }

    /// Check whether the context masks cancellation during cleanup.
    pub(crate) const fn cancellation_is_masked(&self) -> bool {
        self.cleanup
    }

    /// # Returns
    /// Type: `()`.
    pub(crate) fn begin_operation(&self) {
        self.origin.protected.store(false, Ordering::Relaxed);
    }

    /// Admit a protected context inheriting the current clock origin.
    pub(crate) fn try_protected(&self) -> Result<Self, MemoryError> {
        self.reserve_protected(
            false,
            ClockFrontier::Parent(self.clock_origin().try_clone()?),
        )
    }

    /// Admit a protected fiber context with its own clock frontier.
    pub(crate) fn try_protected_fork(&self) -> Result<Self, MemoryError> {
        self.reserve_protected(true, ClockFrontier::Own)
    }

    /// Admit a cancellation-masked context with the supplied fiber and clock policy.
    fn reserve_protected(
        &self,
        fiber: bool,
        clock_frontier: ClockFrontier,
    ) -> Result<Self, MemoryError> {
        let storage = self
            .storage_origin()
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        let frames = match &storage.storage {
            Some(RunStorage::Frames(frames)) => frames,
            Some(RunStorage::Inherited(_)) | None => {
                return Err(MemoryError::MissingRuntimeStorage);
            }
        };
        let cancellation = frames.reserve_cancellation()?;
        let reservation = ParallelContextReservation::reserve(&frames.work)?;
        Ok(Self {
            cancellation,
            cleanup: true,
            trace: self.trace.try_clone()?,
            instrumentation: self
                .instrumentation
                .as_ref()
                .map(OwnedPollInstrumentation::try_capture)
                .transpose()?,
            origin: FailureOriginOwner::Prepared(reservation.0.share(FailureOrigin {
                fiber,
                storage: self.inherit_storage()?,
                ..FailureOrigin::root()
            })),
            storage_override: None,
            clock_frontier,
        })
    }
    /// Select prepared or ordinary backing for a protected context.
    pub(crate) fn try_protected_context(&self) -> Result<Self, MemoryError> {
        if self.frames().is_some() {
            return self.try_protected();
        }
        let cancellation = Cancellation::try_new()?;
        let origin = FailureOriginOwner::try_ordinary(FailureOrigin {
            storage: self.inherit_storage()?,
            ..FailureOrigin::root()
        })?;
        Ok(Self {
            cancellation,
            cleanup: true,
            trace: self.trace.try_clone()?,
            instrumentation: self
                .instrumentation
                .as_ref()
                .map(OwnedPollInstrumentation::try_capture)
                .transpose()?,
            origin,
            storage_override: None,
            clock_frontier: ClockFrontier::Parent(self.clock_origin().try_clone()?),
        })
    }

    /// Rebase a preadmitted cleanup owner onto its disposer caller's trace and
    /// clock, retaining the original cancellation, origin and storage authority.
    pub(crate) fn update_cleanup_trace_pair_from(
        first: &mut Self,
        second: &mut Self,
        source: &Self,
    ) -> Result<(), MemoryError> {
        // Prepare the complete pair before changing either preadmitted context.
        let first_clock = ClockFrontier::Parent(source.clock_origin().try_clone()?);
        let second_clock = ClockFrontier::Parent(source.clock_origin().try_clone()?);
        let first_trace = source.trace.try_clone()?;
        let second_trace = source.trace.try_clone()?;
        let first_hook = source
            .instrumentation
            .as_ref()
            .map(OwnedPollInstrumentation::try_capture)
            .transpose()?;
        let second_hook = source
            .instrumentation
            .as_ref()
            .map(OwnedPollInstrumentation::try_capture)
            .transpose()?;
        first.trace = first_trace;
        first.instrumentation = first_hook;
        first.clock_frontier = first_clock;
        second.trace = second_trace;
        second.instrumentation = second_hook;
        second.clock_frontier = second_clock;
        Ok(())
    }
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn try_child(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            cancellation: self.cancellation.try_child()?,
            cleanup: self.cleanup,
            trace: self.trace.try_clone()?,
            instrumentation: self
                .instrumentation
                .as_ref()
                .map(OwnedPollInstrumentation::try_capture)
                .transpose()?,
            origin: FailureOriginOwner::try_ordinary(FailureOrigin {
                protected: AtomicBool::new(false),
                fiber: true,
                frontier: const { crate::clock::Frontier::new() },
                storage: self.inherit_storage()?,
            })?,
            storage_override: None,
            clock_frontier: ClockFrontier::Own,
        })
    }

    /// Admit a child using the frame pool selected by the current context.
    pub(crate) fn child_with_selected_storage(&self) -> Result<Self, MemoryError> {
        let frames = self.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
        let origin = ParallelContextReservation::reserve(frames)?;
        self.child_prepared(self.reserve_linked_cancellation()?, origin)
    }

    /// Reserve backing and derive both child contexts before either branch starts.
    pub(crate) fn race_children(&self) -> Result<(Self, Self), MemoryError> {
        let frames = self.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
        let left = ParallelContextReservation::reserve(frames)?;
        let right = ParallelContextReservation::reserve(frames)?;
        Ok((
            self.parallel_prepared(self.reserve_linked_cancellation()?, left)?,
            self.parallel_prepared(self.reserve_linked_cancellation()?, right)?,
        ))
    }

    /// Parallel branches inherit whether their caller is itself a fiber; unlike
    /// a scoped fork they do not create a new fiber failure-publication boundary.
    ///
    /// # Parameters
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn parallel(&self, cancellation: Cancellation) -> Result<Self, MemoryError> {
        self.parallel_with(
            cancellation,
            FailureOriginOwner::try_ordinary(self.parallel_origin(self.origin.fiber)?)?,
        )
    }

    /// Build a parallel context in reserved failure-origin backing.
    pub(crate) fn parallel_prepared(
        &self,
        cancellation: Cancellation,
        reservation: ParallelContextReservation,
    ) -> Result<Self, MemoryError> {
        self.parallel_with(
            cancellation,
            FailureOriginOwner::Prepared(
                reservation
                    .0
                    .share(self.parallel_origin(self.origin.fiber)?),
            ),
        )
    }

    /// Initialize a child's context in its reserved failure-origin frame.
    pub(crate) fn child_prepared(
        &self,
        cancellation: Cancellation,
        reservation: ParallelContextReservation,
    ) -> Result<Self, MemoryError> {
        self.parallel_with(
            cancellation,
            FailureOriginOwner::Prepared(reservation.0.share(self.parallel_origin(true)?)),
        )
    }

    /// Create a new failure origin that retains the selected storage ancestry.
    fn parallel_origin(&self, fiber: bool) -> Result<FailureOrigin, MemoryError> {
        Ok(FailureOrigin {
            protected: AtomicBool::new(false),
            fiber,
            frontier: const { crate::clock::Frontier::new() },
            storage: self.inherit_storage()?,
        })
    }

    /// Derive a parallel context with the supplied cancellation and failure origin.
    fn parallel_with(
        &self,
        cancellation: Cancellation,
        origin: FailureOriginOwner,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            cancellation,
            cleanup: self.cleanup,
            trace: self.trace.try_clone()?,
            instrumentation: self
                .instrumentation
                .as_ref()
                .map(OwnedPollInstrumentation::try_capture)
                .transpose()?,
            origin,
            storage_override: None,
            clock_frontier: ClockFrontier::Own,
        })
    }

    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub(crate) fn was_protected(&self) -> bool {
        self.origin.protected.load(Ordering::Relaxed)
    }

    ///
    /// # Returns
    /// Type: `&FailureOriginOwner`.
    const fn clock_origin(&self) -> &FailureOriginOwner {
        match &self.clock_frontier {
            ClockFrontier::Own => &self.origin,
            ClockFrontier::Parent(origin) => origin,
        }
    }
    ///
    /// # Returns
    /// Type: `()`.
    fn acknowledge_clock(&self) {
        self.clock_origin().frontier.acknowledge();
    }
    /// # Parameters
    /// - `tick` (`crate::ClockTick`): The tick supplied to this operation.
    ///
    /// # Returns
    /// Type: `()`.
    pub(crate) fn clock_tick(&self, tick: crate::ClockTick) {
        self.clock_origin().frontier.retain(tick);
    }

    /// # Parameters
    /// - `protected` (`bool`): The protected supplied to this operation.
    ///
    /// # Returns
    /// Type: `()`.
    pub(crate) fn inherit_protection(&self, protected: bool) {
        self.origin.protected.store(protected, Ordering::Relaxed);
    }

    /// # Type parameters
    /// - `A`: Application value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`&Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `()`.
    pub(crate) fn record_protected_failure<A, E>(&self, outcome: &Exit<A, E>) {
        self.origin
            .protected
            .store(matches!(outcome, Exit::Fail(_)), Ordering::Relaxed);
    }
}

/// # Parameters
/// - `next` (`impl FnOnce() -> Step + Send + 'static`): Next value or state produced by the transition.
///
/// # Returns
/// Type: `Step`.
pub fn more(next: impl FnOnce() -> Step + Send + 'static) -> Step {
    Step::More(Once::system(move |()| next()))
}

/// Tag the next transition with its native context. A more specific tag already
/// returned by a nested execution wins; no closure calls another tagged closure.
/// The interpreter consumes tags iteratively and keeps only its current context.
pub fn instrument_step(step: Step, context: Context) -> Step {
    let tagged = match step {
        Step::Done | Step::Contextual(_, _) => return step,
        Step::More(next) => TaggedStep::More(next),
        Step::Suspended(pending) => TaggedStep::Suspended(pending),
        Step::Composed(pending) => TaggedStep::Composed(pending),
    };
    Step::Contextual(
        tagged,
        PollContext {
            trace: crate::telemetry::TraceSnapshot::new(context.trace),
            instrumentation: context.instrumentation,
        },
    )
}

/// Enter an operation with the ordinary cancellation, clock and native
/// instrumentation boundaries. The selected owner supplies the operation.
pub fn operation_entry<A, E>(
    context: Context,
    finish: Finish<A, E>,
    operation: impl FnOnce(Context, Finish<A, E>) -> Step + Send + 'static,
) -> Step
where
    A: Send + 'static,
    E: Send + 'static,
{
    operation_entry_with_mapper(context, finish, None, operation)
}

/// Enter the selected operation and map capacity refusal through its explicit error callback.
pub fn operation_entry_with_mapper<A, E>(
    context: Context,
    finish: Finish<A, E>,
    on_capacity: Option<fn(MemoryError) -> E>,
    operation: impl FnOnce(Context, Finish<A, E>) -> Step + Send + 'static,
) -> Step
where
    A: Send + 'static,
    E: Send + 'static,
{
    let captured = (|| Ok::<_, MemoryError>((context.try_capture()?, context.try_capture()?)))();
    let (restore_context, instrumentation_context) = match captured {
        Ok(captured) => captured,
        Err(error) => {
            return finish
                .call(frame_capacity_failure(on_capacity, error))
                .unwrap_or(Step::Done);
        }
    };
    let entry = context
        .frames()
        .map(|pool| {
            Ok::<_, MemoryError>((
                pool.reserve()?,
                super::runtime_storage::InlineRestore::reserve(pool)?,
            ))
        })
        .transpose();
    let (entry_frame, finish) = match entry {
        Ok(Some((entry, restore))) => (Some(entry), restore.finish(finish, restore_context)),
        Ok(None) => (None, instrument_finish(finish, restore_context)),
        Err(error) => {
            return finish
                .call(frame_capacity_failure(on_capacity, error))
                .unwrap_or(Step::Done);
        }
    };
    let enter = move |()| {
        if !begin_operation(&context) {
            return self::finish(finish, Exit::Interrupted);
        }
        operation(context, finish)
    };
    let enter = match entry_frame {
        Some(frame) => Once::prepared(frame, enter),
        None => Once::system(enter),
    };
    instrument_step(Step::More(enter), instrumentation_context)
}

/// Apply operation-entry context bookkeeping before application work begins.
pub fn begin_operation(context: &Context) -> bool {
    context.begin_operation();
    !context.cancelled()
}

/// Same context-tag protocol using a pre-held physical tag; a nested tag still
/// wins exactly as with an inline tag. No allocation or capacity check here.
pub fn instrument_step_reserved(
    step: Step,
    context: Context,
    tag: crate::memory::FrameReservation<'static, Step>,
) -> Step {
    match step {
        Step::Done | Step::Contextual(_, _) => step,
        Step::More(_) | Step::Suspended(_) | Step::Composed(_) => Step::Contextual(
            TaggedStep::prepared(tag, step),
            PollContext {
                trace: crate::telemetry::TraceSnapshot::new(context.trace),
                instrumentation: context.instrumentation,
            },
        ),
    }
}

/// Restore the entry context before invoking an operation's caller continuation.
/// The extra boundary is a trampoline transition, not a recursive callback call.
/// This makes a completed child span restore its parent's context and can clear
/// a locally selected hook when its enclosing caller had no instrumentation.
pub fn instrument_finish<A: Send + 'static, E: Send + 'static>(
    callback: Finish<A, E>,
    context: Context,
) -> Finish<A, E> {
    continuation(move |outcome| instrument_step(finish(callback, outcome), context))
}

/// # Type parameters
/// - `A`: Application value type. Bounds: `Send + 'static`.
/// - `E`: Domain-error type. Bounds: `Send + 'static`.
///
/// # Parameters
/// - `callback` (`Finish<A, E>`): The callback invoked by this operation.
/// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
///
/// # Returns
/// Type: `Step`.
pub fn finish<A: Send + 'static, E: Send + 'static>(
    callback: Finish<A, E>,
    outcome: Exit<A, E>,
) -> Step {
    if callback.yields() {
        return callback.call(outcome).unwrap_or(Step::Done);
    }
    more(move || callback.call(outcome).unwrap_or(Step::Done))
}

/// # Type parameters
/// - `A`: Application value type. Bounds: `Send + 'static`.
/// - `E`: Domain-error type. Bounds: `Send + 'static`.
///
/// # Parameters
/// - `callback` (`impl FnOnce(Exit<A, E>) -> Step + Send + 'static`): The callback invoked by this operation.
///
/// # Returns
/// Type: `Finish<A, E>`.
pub fn continuation<A: Send + 'static, E: Send + 'static>(
    callback: impl FnOnce(Exit<A, E>) -> Step + Send + 'static,
) -> Finish<A, E> {
    Once::system(callback)
}

/// Attach a checked callback reservation to the existing terminal continuation.
/// Payload consumption alone does not return settlement capacity. Captures drop
/// before the retained frame on abandonment; no extra continuation is introduced.
pub fn continuation_retained<A: Send + 'static, E: Send + 'static>(
    callback: impl FnOnce(Exit<A, E>) -> Step + Send + 'static,
    frame: Option<crate::memory::RuntimeFrame>,
) -> Finish<A, E> {
    Once::retained_system(callback, frame)
}

/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
///
/// # Parameters
/// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
/// - `context` (`&Context`): Execution context carrying cancellation, scope, and trace state.
///
/// # Returns
/// Type: `Exit<A, E>`.
pub fn publish<A, E>(outcome: Exit<A, E>, context: &Context) -> Exit<A, E> {
    publish_flags(
        outcome,
        context.cancelled(),
        context.origin.fiber,
        context.origin.protected.load(Ordering::Relaxed),
    )
}
/// Publish the exit according to the selected cancellation and protection flags.
fn publish_flags<A, E>(
    outcome: Exit<A, E>,
    cancelled: bool,
    fiber: bool,
    protected: bool,
) -> Exit<A, E> {
    if !cancelled {
        return outcome;
    }
    match outcome {
        Exit::Fail(error) if fiber && protected => Exit::Fail(error),
        Exit::Success(_) | Exit::Fail(_) | Exit::Interrupted => Exit::Interrupted,
        Exit::Die(defect) => Exit::Die(defect),
        Exit::FinalizationFailed(details) => Exit::FinalizationFailed(details),
    }
}

/// # Type parameters
/// - `A`: Application value type. Additional bound: `Send + 'static`.
/// - `E`: Domain-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type. Additional bound: `Send + Sync + 'static`.
///
/// # Parameters
/// - `program` (`Effect<A, E, R>`): Lazy Effect description executed or transformed here.
/// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
/// - `cancellation` (`Cancellation`): The cancellation token for this operation.
///
/// # Returns
/// Type: `Exit<A, E>`.
pub async fn evaluate<A, E, R>(
    program: Effect<A, E, R>,
    env: Arc<R>,
    cancellation: Cancellation,
) -> Exit<A, E>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let origin = match FailureOriginOwner::try_ordinary(const { FailureOrigin::root() }) {
        Ok(origin) => origin,
        Err(error) => return frame_capacity_failure(None, error),
    };
    let context = Context {
        cancellation,
        trace: crate::TraceContext::default(),
        instrumentation: None,
        origin,
        storage_override: None,
        clock_frontier: ClockFrontier::Own,
        cleanup: false,
    };
    evaluate_context(program, env, &context).await
}

/// Construct the capacity-failure transition for a refused runtime frame reservation.
pub fn frame_capacity_failure<A, E>(
    on_capacity: Option<fn(MemoryError) -> E>,
    error: MemoryError,
) -> Exit<A, E> {
    on_capacity.map_or_else(
        || Exit::Die(Defect::from(error)),
        |mapper| capacity_failure(mapper, error),
    )
}

/// Drive evaluation using the explicitly selected runtime frame pool.
pub async fn evaluate_frames<A, E, R>(
    program: Effect<A, E, R>,
    env: Arc<R>,
    frames: RunFrames,
    external_cancellation: Option<Cancellation>,
    on_capacity: Option<fn(MemoryError) -> E>,
) -> Exit<A, E>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let admitted = (|| {
        let origin = ParallelContextReservation::reserve(&frames.work)?;
        let terminal = PreparedNestedReservation::reserve(&frames.work)?;
        let cancellation = match external_cancellation {
            Some(cancellation) => cancellation,
            None => frames.reserve_cancellation()?,
        };
        Ok::<_, MemoryError>((origin, terminal, cancellation))
    })();
    let (origin, terminal, cancellation) = match admitted {
        Ok(admitted) => admitted,
        Err(error) => return frame_capacity_failure(on_capacity, error),
    };
    let context = Context {
        cancellation,
        trace: crate::TraceContext::default(),
        instrumentation: None,
        origin: FailureOriginOwner::Prepared(origin.0.share(FailureOrigin {
            storage: Some(RunStorage::Frames(frames)),
            ..FailureOrigin::root()
        })),
        storage_override: None,
        clock_frontier: ClockFrontier::Own,
        cleanup: false,
    };
    let execution_context = match context.try_capture() {
        Ok(context) => context,
        Err(error) => return frame_capacity_failure(on_capacity, error),
    };
    evaluate_context_reserved(&context, terminal, |finish| {
        program.execute(env, execution_context, finish)
    })
    .await
}

/// # Type parameters
/// - `A`: Application value type. Additional bound: `Send + 'static`.
/// - `E`: Domain-error type. Additional bound: `Send + 'static`.
/// - `R`: Environment type. Additional bound: `Send + Sync + 'static`.
///
/// # Parameters
/// - `program` (`Effect<A, E, R>`): Lazy Effect description executed or transformed here.
/// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
/// - `context` (`&Context`): Execution context carrying cancellation, scope, and trace state.
///
/// # Returns
/// Type: `Exit<A, E>`.
pub fn evaluate_context<A, E, R>(
    program: Effect<A, E, R>,
    env: Arc<R>,
    context: &Context,
) -> impl Future<Output = Exit<A, E>> + Send + '_
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    evaluate_inner(program, env, context, Publication::Publish)
}

/// Retains the nested execution outcome until transfer.
struct NestedOutput<A, E> {
    /// Current runtime state protected by this owner.
    state: AtomicU8,
    /// Owned value or retained view used by this state.
    value: UnsafeCell<MaybeUninit<Exit<A, E>>>,
}
// SAFETY: the affine NestedStore is the sole writer. Release publication makes
// its initialized value visible to the single successful Acquire take. No
// shared reference to the payload is exposed, so A/E require Send, not Sync.
unsafe impl<A: Send, E: Send> Sync for NestedOutput<A, E> {}
impl<A, E> NestedOutput<A, E> {
    /// No nested outcome has been initialized.
    const EMPTY: u8 = 0;
    /// An initialized nested outcome is available to take.
    const READY: u8 = 1;
    /// The initialized nested outcome has already been transferred.
    const TAKEN: u8 = 2;
    /// Initialize an empty instance of the corresponding control state.
    const fn new() -> Self {
        Self {
            state: AtomicU8::new(Self::EMPTY),
            value: UnsafeCell::new(MaybeUninit::uninit()),
        }
    }
    /// Place the result in its retained backing.
    fn store(&self, value: Exit<A, E>) {
        // SAFETY: only the private affine store callback writes, exactly once.
        // Until Release publishes READY, take never accesses these bytes.
        unsafe {
            (*self.value.get()).write(value);
        }
        self.state.store(Self::READY, Ordering::Release);
    }
    /// Transfer the stored value out of its owner.
    fn take(&self) -> Option<Exit<A, E>> {
        self.state
            .compare_exchange(
                Self::READY,
                Self::TAKEN,
                Ordering::Acquire,
                Ordering::Relaxed,
            )
            .ok()?;
        // SAFETY: the successful CAS is the only payload reader and acquires
        // the completed initialization. TAKEN prevents another read or drop.
        Some(unsafe { (*self.value.get()).assume_init_read() })
    }
}
impl<A, E> Drop for NestedOutput<A, E> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if *self.state.get_mut() == Self::READY {
            // SAFETY: final counted-frame destruction is exclusive. READY
            // means publication initialized a value that was never taken.
            unsafe {
                self.value.get_mut().assume_init_drop();
            }
        }
    }
}

/// Backing for the nested execution result and its publication.
struct NestedStore<A: Send + 'static, E: Send + 'static> {
    /// Published result or backing selected for terminal publication.
    output: crate::memory::SharedRuntimeFrame,
    /// Tracks type relationships without storing an additional value.
    marker: std::marker::PhantomData<fn() -> (A, E)>,
}

/// View the initialized output record in a frame reserved for the exact nested result type.
fn nested_output<A: Send + 'static, E: Send + 'static>(
    output: &crate::memory::SharedRuntimeFrame,
) -> &NestedOutput<A, E> {
    // SAFETY: PreparedNestedReservation initializes the frame with this
    // exact NestedOutput type before sharing it with the terminal callback.
    unsafe { &*output.pointer().as_ptr().cast::<NestedOutput<A, E>>() }
}

impl<A: Send + 'static, E: Send + 'static> Consume<Exit<A, E>, Step> for NestedStore<A, E> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, outcome: Exit<A, E>) -> Step {
        nested_output::<A, E>(&self.output).store(outcome);
        Step::Done
    }
}

/// Output, callback and store reservations for one nested prepared evaluation.
pub struct PreparedNestedReservation<A: Send + 'static, E: Send + 'static> {
    /// Published result or backing selected for terminal publication.
    output: crate::memory::SharedRuntimeFrame,
    /// Callback retained until the enclosing operation invokes it.
    callback: crate::memory::SharedRuntimeFrame,
    /// Backing that retains a result until its consumer takes it.
    store: crate::memory::FrameReservation<'static, NestedStore<A, E>>,
}
impl<A: Send + 'static, E: Send + 'static> PreparedNestedReservation<A, E> {
    /// Compute the layouts needed to reserve the concrete backing.
    pub(crate) const fn layouts() -> (std::alloc::Layout, std::alloc::Layout) {
        (
            std::alloc::Layout::new::<NestedOutput<A, E>>(),
            std::alloc::Layout::new::<NestedStore<A, E>>(),
        )
    }
    /// Admit the concrete backing required by this operation.
    pub(crate) fn reserve(pool: &FramePool<'static>) -> Result<Self, crate::memory::MemoryError> {
        let output = pool
            .reserve::<NestedOutput<A, E>>()?
            .share(NestedOutput::new());
        let callback = output.try_clone()?;
        let store = pool.reserve::<NestedStore<A, E>>()?;
        Ok(Self {
            output,
            callback,
            store,
        })
    }
}

/// State machine driving a pre-reserved nested evaluation without coroutine wrapper overhead.
#[allow(clippy::large_enum_variant)]
enum EvaluateReservedState<'a, A: Send + 'static, E: Send + 'static, F> {
    /// Deferred startup state before the first poll invokes `entry`.
    Init {
        /// Execution context retained across this operation.
        context: &'a Context,
        /// Pre-reserved output and terminal callback storage.
        reservation: PreparedNestedReservation<A, E>,
        /// Deferred entry closure producing the first trampoline step.
        entry: F,
        /// Publication mode selected for the terminal outcome.
        publication: Publication,
    },
    /// Active trampoline state driving the initialized step to completion.
    Driving {
        /// Current trampoline step.
        step: Step,
        /// Execution context retained across this operation.
        context: &'a Context,
        /// Retained output slot read once the trampoline reaches `Step::Done`.
        output: SharedRuntimeFrame,
        /// Native poll context captured on the first poll.
        poll_context: PollContext,
        /// Publication mode selected for the terminal outcome.
        publication: Publication,
    },
    /// Terminal state after completion or panic unwinding.
    Done,
}

/// Direct `Future` for pre-reserved nested evaluations, overlapping startup and driving states.
pub struct EvaluateReserved<'a, A: Send + 'static, E: Send + 'static, F>(
    EvaluateReservedState<'a, A, E, F>,
);

impl<'a, A: Send + 'static, E: Send + 'static, F> EvaluateReserved<'a, A, E, F> {
    /// Construct a lazy pre-reserved evaluation future.
    const fn new(
        context: &'a Context,
        reservation: PreparedNestedReservation<A, E>,
        entry: F,
        publication: Publication,
    ) -> Self {
        Self(EvaluateReservedState::Init {
            context,
            reservation,
            entry,
            publication,
        })
    }
}

impl<A: Send + 'static, E: Send + 'static, F: FnOnce(Finish<A, E>) -> Step> Future
    for EvaluateReserved<'_, A, E, F>
{
    /// Terminal `Exit<A, E>` produced by this nested evaluation.
    type Output = Exit<A, E>;

    /// Lazily invoke `entry` on first poll, then drive the trampoline directly to settlement.
    fn poll(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> Poll<Self::Output> {
        // SAFETY: no field of `EvaluateReservedState` is structurally pinned or self-referential.
        let this = unsafe { self.get_unchecked_mut() };
        if matches!(this.0, EvaluateReservedState::Init { .. }) {
            let EvaluateReservedState::Init {
                context,
                reservation,
                entry,
                publication,
            } = std::mem::replace(&mut this.0, EvaluateReservedState::Done)
            else {
                return Poll::Ready(Exit::Die(Defect::from(
                    LibraryDefect::MissingInterpreterOutcome,
                )));
            };
            let PreparedNestedReservation {
                output,
                callback,
                store,
            } = reservation;
            let step = entry(Once::prepared(
                store,
                NestedStore {
                    output: callback,
                    marker: std::marker::PhantomData,
                },
            ));
            let poll_context = context.poll_context();
            this.0 = EvaluateReservedState::Driving {
                step,
                context,
                output,
                poll_context,
                publication,
            };
        }
        let outcome = match &mut this.0 {
            EvaluateReservedState::Driving {
                step,
                context,
                output,
                poll_context,
                publication,
            } => {
                let current_context = *context;
                let current_publication = *publication;
                let mut finish = || {
                    let outcome = nested_output::<A, E>(output).take().unwrap_or_else(|| {
                        Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome))
                    });
                    match current_publication {
                        Publication::Publish | Publication::Continue => {
                            publish(outcome, current_context)
                        }
                        Publication::Raw => outcome,
                    }
                };
                match poll_drive(
                    step,
                    current_context,
                    poll_context,
                    current_publication,
                    &mut finish,
                    cx,
                ) {
                    Poll::Pending => return Poll::Pending,
                    Poll::Ready(Ok(outcome)) => outcome,
                    Poll::Ready(Err(defect)) => {
                        let outcome = Exit::Die(defect);
                        match current_publication {
                            Publication::Publish | Publication::Continue => {
                                publish(outcome, current_context)
                            }
                            Publication::Raw => outcome,
                        }
                    }
                }
            }
            EvaluateReservedState::Init { .. } | EvaluateReservedState::Done => {
                Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome))
            }
        };
        this.0 = EvaluateReservedState::Done;
        Poll::Ready(outcome)
    }
}

/// State machine for a frame-backed owned run without an opaque coroutine wrapper.
#[allow(clippy::large_enum_variant)]
enum OwnedRunFramesState<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Deferred startup state before the first poll selects cancellation and reserves root frames.
    Init {
        /// Cloned recipe whose construction error and body are checked on the first poll.
        program: Effect<A, E, R>,
        /// Environment shared with the root execution.
        env: Arc<R>,
        /// Caller-owned run frames transferring into the root execution context.
        frames: RunFrames,
        /// Capacity refusal mapper selected by the recipe or caller.
        mapper: fn(MemoryError) -> E,
        /// Deferred cancellation selector invoked on the first poll.
        select_cancellation: fn(&R) -> Result<Option<Cancellation>, MemoryError>,
    },
    /// Active trampoline state driving the root frame-backed execution to completion.
    Driving {
        /// Current trampoline step dropped before the retained context/frames.
        step: Step,
        /// Retained output slot read once the trampoline reaches `Step::Done`.
        output: SharedRuntimeFrame,
        /// Native poll context captured on the first poll.
        poll_context: PollContext,
        /// Owned root execution context keeping `RunFrames` alive until after `step` drops.
        context: Context,
    },
    /// Terminal state after completion or panic unwinding.
    Done,
}

/// Direct `Future` for `Effect::try_owned_run_with_frames` and
/// `Effect::try_owned_run_cancellable_with_frames` with an exact nameable layout.
pub struct OwnedRunFramesFuture<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    OwnedRunFramesState<A, E, R>,
);

// `OwnedRunFramesFuture` holds no self-references and never structurally pins any field.
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Unpin
    for OwnedRunFramesFuture<A, E, R>
{
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> OwnedRunFramesFuture<A, E, R> {
    /// Exact frame layout of this driver future.
    #[must_use]
    pub const fn layout() -> std::alloc::Layout {
        std::alloc::Layout::new::<Self>()
    }

    /// Construct a lazy frame-backed owned-run future.
    pub const fn new(
        program: Effect<A, E, R>,
        env: Arc<R>,
        frames: RunFrames,
        mapper: fn(MemoryError) -> E,
        select_cancellation: fn(&R) -> Result<Option<Cancellation>, MemoryError>,
    ) -> Self {
        Self(OwnedRunFramesState::Init {
            program,
            env,
            frames,
            mapper,
            select_cancellation,
        })
    }
    /// Transition from `Init` to `Driving`, returning an immediate `Exit` on construction or admission refusal.
    fn start_init(&mut self) -> Option<Exit<A, E>> {
        let OwnedRunFramesState::Init {
            program,
            env,
            frames,
            mapper,
            select_cancellation,
        } = std::mem::replace(&mut self.0, OwnedRunFramesState::Done)
        else {
            return Some(Exit::Die(Defect::from(
                LibraryDefect::MissingInterpreterOutcome,
            )));
        };
        if let Some(error) = program.construction_error() {
            return Some(capacity_failure(mapper, error));
        }
        let external_cancellation =
            match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                select_cancellation(&env)
            })) {
                Ok(Ok(cancellation)) => cancellation,
                Ok(Err(error)) => return Some(capacity_failure(mapper, error)),
                Err(panic) => return Some(Exit::Die(Defect::from_panic(panic))),
            };
        let admitted = (|| {
            let origin = ParallelContextReservation::reserve(&frames.work)?;
            let terminal = PreparedNestedReservation::reserve(&frames.work)?;
            let cancellation = match external_cancellation {
                Some(cancellation) => cancellation,
                None => frames.reserve_cancellation()?,
            };
            Ok::<_, MemoryError>((origin, terminal, cancellation))
        })();
        let (origin, terminal, cancellation) = match admitted {
            Ok(admitted) => admitted,
            Err(error) => return Some(capacity_failure(mapper, error)),
        };
        let context = Context {
            cancellation,
            trace: crate::TraceContext::default(),
            instrumentation: None,
            origin: FailureOriginOwner::Prepared(origin.0.share(FailureOrigin {
                storage: Some(RunStorage::Frames(frames)),
                ..FailureOrigin::root()
            })),
            storage_override: None,
            clock_frontier: ClockFrontier::Own,
            cleanup: false,
        };
        let execution_context = match context.try_capture() {
            Ok(context) => context,
            Err(error) => return Some(capacity_failure(mapper, error)),
        };
        let PreparedNestedReservation {
            output,
            callback,
            store,
        } = terminal;
        let step = program.execute(
            env,
            execution_context,
            Once::prepared(
                store,
                NestedStore {
                    output: callback,
                    marker: std::marker::PhantomData,
                },
            ),
        );
        let poll_context = context.poll_context();
        self.0 = OwnedRunFramesState::Driving {
            step,
            output,
            poll_context,
            context,
        };
        None
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Future
    for OwnedRunFramesFuture<A, E, R>
{
    type Output = Exit<A, E>;

    fn poll(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if matches!(this.0, OwnedRunFramesState::Init { .. })
            && let Some(outcome) = this.start_init()
        {
            return Poll::Ready(outcome);
        }
        let outcome = match &mut this.0 {
            OwnedRunFramesState::Driving {
                step,
                output,
                poll_context,
                context,
            } => {
                let mut finish = || {
                    let outcome = nested_output::<A, E>(output).take().unwrap_or_else(|| {
                        Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome))
                    });
                    publish(outcome, context)
                };
                match poll_drive(
                    step,
                    context,
                    poll_context,
                    Publication::Publish,
                    &mut finish,
                    cx,
                ) {
                    Poll::Pending => return Poll::Pending,
                    Poll::Ready(Ok(outcome)) => outcome,
                    Poll::Ready(Err(defect)) => publish(Exit::Die(defect), context),
                }
            }
            OwnedRunFramesState::Init { .. } | OwnedRunFramesState::Done => {
                Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome))
            }
        };
        this.0 = OwnedRunFramesState::Done;
        Poll::Ready(outcome)
    }
}

/// Evaluate a nested computation using its pre-reserved output and contextual callback state.
pub const fn evaluate_context_reserved<A, E, F>(
    context: &Context,
    reservation: PreparedNestedReservation<A, E>,
    entry: F,
) -> EvaluateReserved<'_, A, E, F>
where
    A: Send + 'static,
    E: Send + 'static,
    F: FnOnce(Finish<A, E>) -> Step,
{
    EvaluateReserved::new(context, reservation, entry, Publication::Publish)
}

/// Evaluate a composed nested computation using its admitted callback and output reservations.
pub const fn evaluate_composed_reserved<A: Send + 'static, E: Send + 'static, F>(
    context: &Context,
    reservation: PreparedNestedReservation<A, E>,
    entry: F,
) -> EvaluateReserved<'_, A, E, F>
where
    F: FnOnce(Finish<A, E>) -> Step,
{
    EvaluateReserved::new(context, reservation, entry, Publication::Continue)
}

/// Evaluate a raw nested computation using its admitted callback and output reservations.
pub const fn evaluate_raw_reserved<A: Send + 'static, E: Send + 'static, F>(
    context: &Context,
    reservation: PreparedNestedReservation<A, E>,
    entry: F,
) -> EvaluateReserved<'_, A, E, F>
where
    F: FnOnce(Finish<A, E>) -> Step,
{
    EvaluateReserved::new(context, reservation, entry, Publication::Raw)
}

/// Evaluate a pre-reserved nested computation in either raw or composed publication mode.
pub const fn evaluate_reserved_mode<A: Send + 'static, E: Send + 'static, F>(
    context: &Context,
    reservation: PreparedNestedReservation<A, E>,
    entry: F,
    raw: bool,
) -> EvaluateReserved<'_, A, E, F>
where
    F: FnOnce(Finish<A, E>) -> Step,
{
    let publication = if raw {
        Publication::Raw
    } else {
        Publication::Continue
    };
    EvaluateReserved::new(context, reservation, entry, publication)
}

/// Evaluate a nested operation using its admitted continuation and output backing.
const fn evaluate_reserved<A: Send + 'static, E: Send + 'static, F>(
    context: &Context,
    reservation: PreparedNestedReservation<A, E>,
    entry: F,
    publication: Publication,
) -> EvaluateReserved<'_, A, E, F>
where
    F: FnOnce(Finish<A, E>) -> Step,
{
    EvaluateReserved::new(context, reservation, entry, publication)
}

// A composed workflow owns the continuation after this sub-interpreter's Done.
// Native waits still acknowledge virtual time; a local bind completion does not.
/// # Type parameters
/// - `A`: Application value type. Bounds: `Send + 'static`.
/// - `E`: Domain-error type. Bounds: `Send + 'static`.
/// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
///
/// # Parameters
/// - `program` (`Effect<A, E, R>`): Lazy Effect description executed or transformed here.
/// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
/// - `context` (`&Context`): Execution context carrying cancellation, scope, and trace state.
///
/// # Returns
/// Type: `Exit<A, E>`.
pub fn evaluate_composed<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    program: Effect<A, E, R>,
    env: Arc<R>,
    context: &Context,
) -> impl Future<Output = Exit<A, E>> + Send + '_ {
    evaluate_inner(program, env, context, Publication::Continue)
}
/// Variants of publication used by internal runtime.
#[derive(Clone, Copy)]
enum Publication {
    /// Transfer the ready outcome to its next consumer.
    Publish,
    /// Use the unwrapped value supplied by this operation.
    Raw,
    /// Advance execution with the retained continuation state.
    Continue,
}
///
/// # Type parameters
/// - `A`: Bounds: `Send + 'static`.
/// - `E`: Bounds: `Send + 'static`.
/// - `R`: Bounds: `Send + Sync + 'static`.
///
/// # Parameters
/// - `program` (`Effect<A, E, R>`): Lazy Effect description executed or transformed here.
/// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
/// - `context` (`&Context`): Execution context carrying cancellation, scope, and trace state.
/// - `publication` (`Publication`): The publication supplied to this operation.
///
/// # Returns
/// Type: `Exit<A, E>`.
/// Returns `Exit<A, E>`.
async fn evaluate_inner<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    program: Effect<A, E, R>,
    env: Arc<R>,
    context: &Context,
    publication: Publication,
) -> Exit<A, E> {
    let mapper = program.capacity_mapper();
    if let (Some(mapper), Some(error)) = (mapper, program.construction_error()) {
        return capacity_failure(mapper, error);
    }
    let execution_context = match context.try_capture() {
        Ok(context) => context,
        Err(error) => return frame_capacity_failure(mapper, error),
    };
    evaluate_with(context, publication, mapper, |finish| {
        program.execute(env, execution_context, finish)
    })
    .await
}

/// Evaluate raw computation work with the explicitly selected context and storage.
pub async fn evaluate_raw_with<A: Send + 'static, E: Send + 'static>(
    context: &Context,
    entry: impl FnOnce(Finish<A, E>) -> Step,
) -> Exit<A, E> {
    evaluate_with(context, Publication::Raw, None, entry).await
}

/// Evaluate contextual computation work with the explicitly selected execution context.
pub async fn evaluate_context_with<A: Send + 'static, E: Send + 'static>(
    context: &Context,
    entry: impl FnOnce(Finish<A, E>) -> Step,
) -> Exit<A, E> {
    evaluate_with(context, Publication::Publish, None, entry).await
}

/// Select regional or ordinary nested evaluation using the current context.
async fn evaluate_with<A: Send + 'static, E: Send + 'static>(
    context: &Context,
    publication: Publication,
    on_capacity: Option<fn(MemoryError) -> E>,
    entry: impl FnOnce(Finish<A, E>) -> Step,
) -> Exit<A, E> {
    if let Some(frames) = context.frames() {
        let terminal = match PreparedNestedReservation::reserve(frames) {
            Ok(terminal) => terminal,
            Err(error) => return frame_capacity_failure(on_capacity, error),
        };
        return evaluate_reserved(context, terminal, entry, publication).await;
    }
    let Ok(output) = RegionalOwner::try_new_in(NestedOutput::new(), Global) else {
        return frame_capacity_failure(on_capacity, MemoryError::BackingAllocationFailed);
    };
    let completed = match output.try_clone() {
        Ok(completed) => completed,
        Err(error) => return frame_capacity_failure(on_capacity, error),
    };
    let terminal = match Once::try_system(move |outcome| {
        completed.store(outcome);
        Step::Done
    }) {
        Ok(terminal) => terminal,
        Err(error) => return frame_capacity_failure(on_capacity, error),
    };
    let step = entry(terminal);
    drive(step, context, publication, move || {
        let outcome = output
            .take()
            .unwrap_or_else(|| Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome)));
        match publication {
            Publication::Publish | Publication::Continue => publish(outcome, context),
            Publication::Raw => outcome,
        }
    })
    .await
    .unwrap_or_else(|defect| {
        let outcome = Exit::Die(defect);
        match publication {
            Publication::Publish | Publication::Continue => publish(outcome, context),
            Publication::Raw => outcome,
        }
    })
}

// One evaluator for ordinary and prepared root ownership. Finish remains inside
// the final native hook guard, preserving publication/drop instrumentation order.
/// Context operations needed by the shared trampoline driver.
trait DriveContext {
    /// Select the native trace and instrumentation for the next poll.
    fn poll_context(&self) -> PollContext;
    /// Borrow the prepared instrumentation and trace selected by this context.
    fn prepared_instrumentation(
        &self,
    ) -> Option<(
        &PreparedPollInstrumentation,
        Option<&crate::PreparedTraceContext>,
    )> {
        None
    }
    /// Acknowledge completed clock observations for this drive context.
    fn acknowledge_clock(&self);
}
impl DriveContext for Context {
    /// Get the native context used to poll the transition.
    fn poll_context(&self) -> PollContext {
        PollContext {
            trace: crate::telemetry::TraceSnapshot::capture(&self.trace),
            instrumentation: self.instrumentation.clone(),
        }
    }
    /// Acknowledge the observed clock records and release their backing.
    fn acknowledge_clock(&self) {
        Self::acknowledge_clock(self);
    }
}
/// Direct `Future` driving trampoline transitions without an `async`/`poll_fn` wrapper layer.
struct Drive<'a, C, F> {
    /// Current trampoline step.
    step: Step,
    /// Borrowed drive context supplying poll context and clock acknowledgment.
    context: &'a C,
    /// Native poll context captured lazily on the first poll.
    poll_context: Option<PollContext>,
    /// Publication mode selected for the terminal outcome.
    publication: Publication,
    /// Callback invoked once the trampoline settles to `Step::Done`.
    finish: F,
}

impl<T: Send, C: DriveContext + Sync, F: FnMut() -> T + Send> Future for Drive<'_, C, F> {
    /// Settled output or contract defect from driving the trampoline.
    type Output = Result<T, Defect>;

    /// Poll the current trampoline step directly.
    fn poll(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> Poll<Self::Output> {
        // SAFETY: no field of `Drive` is structurally pinned or self-referential.
        let this = unsafe { self.get_unchecked_mut() };
        let poll_context = this
            .poll_context
            .get_or_insert_with(|| this.context.poll_context());
        poll_drive(
            &mut this.step,
            this.context,
            poll_context,
            this.publication,
            &mut this.finish,
            cx,
        )
    }
}

/// Drive transitions and native waits to completion using the selected poll context.
const fn drive<T: Send, C: DriveContext + Sync, F: FnMut() -> T + Send>(
    step: Step,
    context: &C,
    publication: Publication,
    finish: F,
) -> Drive<'_, C, F> {
    Drive {
        step,
        context,
        poll_context: None,
        publication,
        finish,
    }
}
/// Poll the current trampoline state until it settles or must wait.
fn poll_drive<T>(
    step: &mut Step,
    context: &impl DriveContext,
    poll_context: &mut PollContext,
    publication: Publication,
    finish: &mut impl FnMut() -> T,
    cx: &mut std::task::Context<'_>,
) -> Poll<Result<T, Defect>> {
    // Advance the current typed transition, then return control to the
    // host before executing its successor. No arbitrary batching quantum
    // configures scheduling outside R. A native wait keeps its own waker.
    let mut current = std::mem::replace(step, Step::Done);
    // Context tags are data, consumed iteratively before one real transition.
    // No historical wrapper/guard survives after its transition returns.
    while let Step::Contextual(inner, selected) = current {
        *poll_context = selected;
        current = inner.take();
    }
    if let Some(hook) = poll_context.instrumentation.clone() {
        let captured_trace = poll_context.trace.clone();
        let trace = match captured_trace.borrow() {
            Ok(trace) => trace,
            Err(error) => {
                *step = Step::Done;
                return Poll::Ready(Err(Defect::from(error)));
            }
        };
        let run = || {
            poll_transition(
                current,
                step,
                context,
                poll_context,
                publication,
                finish,
                cx,
            )
        };
        return match hook.with_scope(trace, run) {
            Ok(polled) => polled.map(Ok),
            Err(defect) => {
                // Retire a successor or suspended frame left by the one valid
                // invocation; no later poll may run it after contract failure.
                *step = Step::Done;
                Poll::Ready(Err(defect))
            }
        };
    }
    if let Err(error) = poll_context.trace.borrow() {
        *step = Step::Done;
        return Poll::Ready(Err(Defect::from(error)));
    }
    let run = || {
        poll_transition(
            current,
            step,
            context,
            poll_context,
            publication,
            finish,
            cx,
        )
    };
    if let Some((hook, trace)) = context.prepared_instrumentation() {
        return match hook.with_scope(trace, run) {
            Ok(polled) => polled.map(Ok),
            Err(defect) => {
                *step = Step::Done;
                Poll::Ready(Err(defect))
            }
        };
    }
    run().map(Ok)
}

/// Process the selected transition and update the retained trampoline state.
fn poll_transition<T>(
    current: Step,
    step: &mut Step,
    context: &impl DriveContext,
    poll_context: &mut PollContext,
    publication: Publication,
    finish: &mut impl FnMut() -> T,
    cx: &mut std::task::Context<'_>,
) -> Poll<T> {
    match current {
        Step::Done => {}
        Step::Contextual(inner, selected) => {
            // The loop above consumes every tag; retaining this exhaustive
            // arm also preserves trampoline behavior if tag handling evolves.
            *poll_context = selected;
            *step = inner.take();
        }
        Step::More(next) => {
            *step = next.call(()).unwrap_or(Step::Done);
        }
        Step::Suspended(mut pending) => match pending.poll(cx) {
            Poll::Ready(next) => *step = next,
            Poll::Pending => {
                *step = Step::Suspended(pending);
                context.acknowledge_clock();
                return Poll::Pending;
            }
        },
        Step::Composed(mut pending) => match pending.poll(cx) {
            Poll::Ready(next) => *step = next,
            Poll::Pending => {
                *step = Step::Composed(pending);
                return Poll::Pending;
            }
        },
    }
    if matches!(*step, Step::Done) {
        if !matches!(publication, Publication::Continue) {
            context.acknowledge_clock();
        }
        return Poll::Ready(finish());
    }
    cx.waker().wake_by_ref();
    Poll::Pending
}
