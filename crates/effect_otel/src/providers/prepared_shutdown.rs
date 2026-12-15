//! Independently reserved shutdown commands and failures on the fixed blocking provider.

use super::{BorrowedProviders, LifecyclePhase, ShutdownPolicy, Signal, TERMINAL_SIGNALS};
use crate::NativeError;
use crate::demand::{
    PartitionDemand, fixed_vector_demand, frame_pool_demand, slot_pool_demand,
    word_aligned_slabs_demand,
};
use effect::memory::{
    Bytes, FixedVector, FramePool, FrameReservation, MemoryError, PreparedMemory, RegionId,
    SharedSlot, SlotLease, SlotPool,
};
use effect::prepared_provider::{
    PreparedExecutionLease, PreparedProvider, PreparedSubmission, PreparedSubmitError,
    ProviderBudget, ProviderNativeEnvelope, ProviderRefusal, ProviderStartupError,
    ProviderWorkerPanics, ProviderWorkingSet,
};
use effect::{
    Exit, LibraryDefect, PreparedDeferred, PreparedPanicPool, PreparedPanicReservation,
    PreparedProviderDrain,
};
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use std::{
    alloc::Layout,
    fmt,
    future::Future,
    num::NonZeroUsize,
    panic::{AssertUnwindSafe, catch_unwind},
    pin::Pin,
    sync::Mutex,
    task::{Context, Poll},
    time::Instant,
};

// Three flush failures, and at most one deadline + one SDK failure for each
// shutdown. Startup rollback is strictly narrower (one acquisition + two closes).
/// Maximum ordered native lifecycle failures retained by one prepared report.
const FAILURE_RECORDS: usize = 9;
/// Number of panic records reserved before invoking native cleanup callbacks.
const NATIVE_PANICS: usize = 6;
/// Panic reservations retained across the complete prepared shutdown command.
const PARKED_SHUTDOWN_PANICS: usize = NATIVE_PANICS + 1;
/// Bounded ordered storage of native provider lifecycle failures.
type Failures = FixedVector<'static, PreparedLifecycleFailure>;
/// Terminal result of prepared native provider shutdown.
type ShutdownExit = Exit<(), PreparedLifecycleError>;
/// Mutex-protected state shared between shutdown command and completion publication.
type Staging = Mutex<Stage>;
/// Fixed-worker provider executing the admitted native shutdown job.
type Worker<D> = PreparedProvider<ShutdownJob, (), WorkingSet<D>>;
/// Uncommitted physical reservation for one native shutdown job.
type Submission<D> = PreparedSubmission<ShutdownJob, (), WorkingSet<D>>;
/// Mutex-protected slot retaining the native provider working set through report retirement.
type WorkingSetSlot<D> = Mutex<Option<D>>;

/// Shared working-set lease whose last owner releases the admitted native allocation domain.
struct WorkingSet<D: ProviderWorkingSet>(
    #[doc = "Optional shared slot retaining the admitted native working-set domain."]
    Option<SharedSlot<'static, WorkingSetSlot<D>>>,
);

impl<D: ProviderWorkingSet> WorkingSet<D> {
    /// Retain another handle to the same backing, propagating refusal before publishing an alias.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(
            self.0.as_ref().map(SharedSlot::try_clone).transpose()?,
        ))
    }
}

impl<D: ProviderWorkingSet> Drop for WorkingSet<D> {
    /// Retire this owner’s resources, releasing retained payloads when their last owner leaves.
    fn drop(&mut self) {
        if let Some(mut slot) = self.0.take().and_then(SharedSlot::into_last) {
            let working_set = slot
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            drop(working_set);
        }
    }
}

// SAFETY: Both the worker and the escaped report hold counted aliases to the
// original admitted D, with no additional transitive working allocation. Only
// the final owner drops D, after its actual native report payload has retired.
unsafe impl<D: ProviderWorkingSet> ProviderWorkingSet for WorkingSet<D> {
    /// Native allocation-domain contract inherited or declared for this provider working set.
    const CONTRACT: &'static str = D::CONTRACT;
}

/// Retained failure records and execution lease kept alive until all report owners retire.
struct ReportStorage {
    /// Ordered bounded native lifecycle failure records.
    failures: Failures,
    /// Native allocation-domain lease retained through payload and report retirement.
    working_set: Mutex<Option<PreparedExecutionLease>>,
}

impl ReportStorage {
    /// Clear retained payloads before releasing their native execution or ownership lease.
    fn retire(&mut self) {
        self.failures.clear();
        drop(
            self.working_set
                .get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take(),
        );
    }
}

/// A native cleanup cause retained in the selected report's actual backing.
#[derive(Debug)]
pub enum PreparedLifecycleCause {
    /// The SDK error stays in its original typed representation.
    Sdk(#[doc = "Original typed cause retained for this failure."] OTelSdkError),
    /// A native acquisition failure or a panic captured in prepared diagnostics.
    Native(#[doc = "Original typed cause retained for this failure."] NativeError),
    /// The shared shutdown budget expired before this operation.
    BudgetExpired,
}

/// One provider failure in the established lifecycle order.
#[derive(Debug)]
pub struct PreparedLifecycleFailure {
    /// Provider whose acknowledgment failed.
    pub signal: Signal,
    /// Operation that failed.
    pub phase: LifecyclePhase,
    /// Original typed cause.
    pub cause: PreparedLifecycleCause,
}

/// The actual bounded report retained across all prepared close observers.
pub struct PreparedLifecycleError {
    /// Prepared record pool or retained ordered lifecycle report.
    records: Option<SharedSlot<'static, ReportStorage>>,
    /// Number of failures beyond the retained report’s bounded capacity.
    discarded: usize,
    /// Physical command-admission refusal retained when native work could not start.
    refusal: Option<ProviderRefusal>,
}

impl PreparedLifecycleError {
    /// Borrow the primary and ordered subsequent failures.
    #[must_use]
    pub fn failures(&self) -> &[PreparedLifecycleFailure] {
        self.records
            .as_ref()
            .map_or(&[], |records| records.failures.as_slice())
    }

    /// Number of later causes beyond the retained report, saturating on overflow.
    #[must_use]
    pub const fn discarded(&self) -> usize {
        self.discarded
    }

    /// A failure to hand off the admitted worker command.
    #[must_use]
    pub const fn provider_refusal(&self) -> Option<ProviderRefusal> {
        self.refusal
    }

    /// Construct a shutdown report containing physical command-admission refusal.
    pub(super) const fn refusal(refusal: ProviderRefusal) -> Self {
        Self {
            records: None,
            discarded: 0,
            refusal: Some(refusal),
        }
    }

    /// Retain the same batch without cloning native errors or their payloads.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the retained report cannot be shared.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            records: self
                .records
                .as_ref()
                .map(SharedSlot::try_clone)
                .transpose()?,
            discarded: self.discarded,
            refusal: self.refusal,
        })
    }
}

impl Drop for PreparedLifecycleError {
    /// Retire this owner’s resources, releasing retained payloads when their last owner leaves.
    fn drop(&mut self) {
        if let Some(mut owner) = self.records.take().and_then(SharedSlot::into_last) {
            owner.retire();
        }
    }
}

impl fmt::Debug for PreparedLifecycleError {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("PreparedLifecycleError")
            .field("failures", &self.failures())
            .field("discarded", &self.discarded)
            .field("refusal", &self.refusal)
            .finish_non_exhaustive()
    }
}

impl fmt::Display for PreparedLifecycleError {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        if let Some(first) = self.failures().first() {
            write!(
                formatter,
                "telemetry lifecycle failed at {:?}/{:?} with {} retained and {} discarded failures",
                first.signal,
                first.phase,
                self.failures().len(),
                self.discarded,
            )
        } else if let Some(refusal) = self.refusal {
            write!(
                formatter,
                "telemetry shutdown worker refused the command: {refusal:?}"
            )
        } else {
            formatter.write_str("telemetry lifecycle report is empty")
        }
    }
}

impl std::error::Error for PreparedLifecycleError {}

/// Mutable bounded lifecycle report owning failure storage and preadmitted panic slots.
pub(super) struct PreparedShutdownReport {
    /// Prepared record pool or retained ordered lifecycle report.
    records: Option<SlotLease<'static, ReportStorage>>,
    /// Preadmitted panic records consumed when native callbacks unwind.
    panics: [Option<PreparedPanicReservation>; PARKED_SHUTDOWN_PANICS],
    /// Number of failures beyond the retained report’s bounded capacity.
    discarded: usize,
}

impl PreparedShutdownReport {
    /// Take the next reserved panic slot before invoking a native lifecycle callback.
    fn next_panic(&mut self) -> Option<PreparedPanicReservation> {
        self.panics.iter_mut().find_map(Option::take)
    }

    /// Record native tracing fields or lifecycle failure details in the selected retained storage.
    fn record(&mut self, signal: Signal, phase: LifecyclePhase, cause: PreparedLifecycleCause) {
        if let Some(records) = &mut self.records
            && records
                .failures
                .push(PreparedLifecycleFailure {
                    signal,
                    phase,
                    cause,
                })
                .is_ok()
        {
            return;
        }
        self.discarded = self.discarded.saturating_add(1);
    }

    /// Invoke a native callback under panic capture using a preadmitted diagnostic reservation.
    pub(super) fn catch_native<T>(
        &mut self,
        action: impl FnOnce() -> Result<T, NativeError>,
    ) -> Result<T, NativeError> {
        catch_unwind(AssertUnwindSafe(action)).unwrap_or_else(|panic| {
            let defect = self.next_panic().map_or_else(
                || LibraryDefect::ProviderCapacityFull.into(),
                |slot| slot.capture(panic),
            );
            Err(NativeError::Native(defect))
        })
    }

    /// Append a native lifecycle failure to the bounded ordered report.
    pub(super) fn record_native(
        &mut self,
        signal: Signal,
        phase: LifecyclePhase,
        cause: NativeError,
    ) {
        self.record(signal, phase, PreparedLifecycleCause::Native(cause));
    }

    /// Append an SDK lifecycle error while preserving its native typed payload.
    pub(super) fn record_sdk(
        &mut self,
        signal: Signal,
        phase: LifecyclePhase,
        action: impl FnOnce() -> OTelSdkResult,
    ) {
        match self.catch_native(|| Ok(action())) {
            Ok(Ok(())) => {}
            Ok(Err(error)) => self.record(signal, phase, PreparedLifecycleCause::Sdk(error)),
            Err(error) => self.record_native(signal, phase, error),
        }
    }

    /// Record that the shared shutdown deadline expired before the selected signal could finish.
    pub(super) fn budget_expired(&mut self, signal: Signal) {
        self.record(
            signal,
            LifecyclePhase::Shutdown,
            PreparedLifecycleCause::BudgetExpired,
        );
    }

    /// Publish retained failures as the shared lifecycle error, or report successful shutdown.
    pub(super) fn finish(mut self) -> Result<(), PreparedLifecycleError> {
        let Some(mut records) = self.records.take() else {
            return Ok(());
        };
        if records.failures.is_empty() {
            records.retire();
            return Ok(());
        }
        Err(PreparedLifecycleError {
            records: Some(records.share()),
            discarded: self.discarded,
            refusal: None,
        })
    }
}
impl Drop for PreparedShutdownReport {
    /// Retire this owner’s resources, releasing retained payloads when their last owner leaves.
    fn drop(&mut self) {
        if let Some(records) = &mut self.records {
            records.retire();
        }
    }
}

/// Refusal before selected provider construction or SDK callbacks.
#[derive(Debug)]
pub enum PreparedShutdownRefusal {
    /// The selected report, frame, or diagnostic working set could not be admitted.
    Memory(#[doc = "Original typed cause retained for this failure."] MemoryError),
    /// The pre-started provider refused the physical command reservation.
    Provider(#[doc = "Original typed cause retained for this failure."] ProviderRefusal),
}
impl From<MemoryError> for PreparedShutdownRefusal {
    /// Preserve the source error in the corresponding typed adapter failure.
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}
impl From<ProviderRefusal> for PreparedShutdownRefusal {
    /// Preserve the source error in the corresponding typed adapter failure.
    fn from(error: ProviderRefusal) -> Self {
        Self::Provider(error)
    }
}

/// A startup-prepared blocking worker pool dedicated to managed `OTel` shutdown.
pub struct PreparedShutdownWorkers<D: ProviderWorkingSet> {
    /// Prepared fixed-worker execution capability selected for native cleanup.
    worker: Worker<D>,
    /// Pool of lifecycle report records available before shutdown starts.
    reports: SlotPool<'static, ReportStorage>,
    /// Prepared slots retaining admitted native working-set budgets.
    working_sets: SlotPool<'static, WorkingSetSlot<D>>,
    /// Prepared frames retaining native report execution leases.
    report_guards: FramePool<'static>,
    /// Configured staging path or shared shutdown-publication state.
    staging: SlotPool<'static, Staging>,
    /// Completion publication capability retained until the native command settles.
    publisher: FramePool<'static>,
    /// Preadmitted panic records consumed when native callbacks unwind.
    panics: PreparedPanicPool,
}

impl<D: ProviderWorkingSet> PreparedShutdownWorkers<D> {
    /// Exact parked panic slot count reserved per installation from the supplied
    /// [`PreparedPanicPool`] (`NATIVE_PANICS + 1 = 7`).
    pub const PARKED_SHUTDOWN_PANICS: usize = PARKED_SHUTDOWN_PANICS;

    /// Checked owner layouts, excluding allocator headers and separately budgeted native storage.
    /// Each installation additionally holds up to seven slots from the selected panic pool.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if worker, report, working-set,
    /// staging, or publisher backing cannot be represented.
    pub fn storage_bytes(
        installations: NonZeroUsize,
        workers: usize,
    ) -> Result<Bytes, MemoryError> {
        let installations = installations.get();
        let report = Layout::array::<PreparedLifecycleFailure>(FAILURE_RECORDS)
            .map_err(|_| MemoryError::InvalidLayout)?;
        Worker::<D>::storage_bytes(installations, workers)?
            .checked_add(SlotPool::<ReportStorage>::storage_bytes(installations)?)?
            .checked_add(SlotPool::<WorkingSetSlot<D>>::storage_bytes(installations)?)?
            .checked_add(FramePool::storage_bytes(
                installations,
                Layout::new::<WorkingSet<D>>(),
            )?)?
            .checked_add(Bytes::new(report.size()).checked_mul(installations)?)?
            .checked_add(SlotPool::<Staging>::storage_bytes(installations)?)?
            .checked_add(FramePool::storage_bytes(
                installations,
                Layout::new::<Publish>(),
            )?)
    }

    /// Exact fresh-partition demand for [`Self::prepare`], including region allocator
    /// headers, block rounding, and worst-case sequential alignment padding for
    /// reports, working sets, report guards, staging, publishers, and the dedicated
    /// shutdown worker provider.
    ///
    /// Separately provisioned panic pool slots ([`Self::PARKED_SHUTDOWN_PANICS`] per
    /// installation) and diagnostic sinks are accounted for by their own demand APIs.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if worker, report, working-set,
    /// staging, or publisher backing cannot be represented.
    pub fn partition_demand(
        installations: NonZeroUsize,
        workers: usize,
    ) -> Result<PartitionDemand, MemoryError> {
        // `PreparedProvider::prepare` allocates 5 fixed word-aligned slabs
        // (`cancellations`, `cells`, `controls`, `entries`, `StartupHandshake`),
        // 2 worker vectors (`workers`, `worker_panics`) when `workers > 0`, and
        // 1 `WakeSignal` per installation slot.
        const WORKER_FIXED_SLABS: usize = 5;
        const WORKER_VECTOR_SLABS: usize = 2;

        let count = installations.get();
        let reports = slot_pool_demand::<ReportStorage>(count)?.checked_add(
            fixed_vector_demand::<PreparedLifecycleFailure>(FAILURE_RECORDS)?.checked_mul(count)?,
        )?;
        let working_sets = slot_pool_demand::<WorkingSetSlot<D>>(count)?;
        let report_guards = frame_pool_demand(count, Layout::new::<WorkingSet<D>>())?;
        let staging = slot_pool_demand::<Staging>(count)?;
        let publisher = frame_pool_demand(count, Layout::new::<Publish>())?;
        let worker_allocs = WORKER_FIXED_SLABS
            .checked_add(if workers == 0 { 0 } else { WORKER_VECTOR_SLABS })
            .and_then(|allocs| allocs.checked_add(count))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let worker =
            word_aligned_slabs_demand(Worker::<D>::storage_bytes(count, workers)?, worker_allocs)?;
        reports
            .checked_add(working_sets)?
            .checked_add(report_guards)?
            .checked_add(staging)?
            .checked_add(publisher)?
            .checked_add(worker)
    }

    /// Exact fresh-partition byte capacity for [`Self::prepare`].
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if worker, report, working-set,
    /// staging, or publisher backing cannot be represented.
    pub fn partition_bytes(
        installations: NonZeroUsize,
        workers: usize,
    ) -> Result<Bytes, MemoryError> {
        Ok(Self::partition_demand(installations, workers)?.partition_bytes)
    }

    /// Prepare an independent native blocking lane and its typed report backing.
    /// The supplied native envelope and working-set witness cover the SDK and worker domains.
    ///
    /// # Errors
    /// Returns a regional memory refusal or an error starting the selected
    /// physical shutdown workers.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        installations: NonZeroUsize,
        native: ProviderNativeEnvelope,
        panics: &PreparedPanicPool,
    ) -> Result<Self, ProviderStartupError> {
        Self::storage_bytes(installations, native.workers)?;
        let count = installations.get();
        let reports = memory.slots(region, count, |_| {
            Ok(ReportStorage {
                failures: FixedVector::prepare(memory.allocator(region)?, FAILURE_RECORDS)?,
                working_set: Mutex::new(None),
            })
        })?;
        let working_sets = memory.slots(region, count, |_| Ok(Mutex::new(None)))?;
        let report_guards = memory.frames(region, count, Layout::new::<WorkingSet<D>>())?;
        let staging = memory.slots(region, count, |_| Ok(Mutex::new(Stage::default())))?;
        let publisher = memory.frames(region, count, Layout::new::<Publish>())?;
        let panics = panics.try_clone()?;
        let worker = Worker::prepare(memory, region, count, native)?;
        Ok(Self {
            worker,
            reports,
            working_sets,
            report_guards,
            staging,
            publisher,
            panics,
        })
    }

    /// Reserve a real worker command, report, completion frame, and diagnostics before SDK setup.
    ///
    /// # Errors
    /// Returns the actual worker, report, working-set, staging, publication,
    /// or panic-storage refusal before SDK setup.
    pub fn reserve(
        &self,
        budget: ProviderBudget<D>,
    ) -> Result<PreparedShutdown<D>, PreparedShutdownRefusal> {
        let submission = self.worker.submitter()?.reserve()?;
        let mut records = self.reports.checkout()?;
        let mut working_set = self.working_sets.checkout()?;
        let report_guard = self.report_guards.reserve()?;
        let mut staged = self.staging.checkout()?;
        *staged
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Stage::default();
        let staged = staged.share();
        let publisher_stage = staged.try_clone()?;
        let worker_stage = staged.try_clone()?;
        let publisher_frame = self.publisher.reserve()?;
        let mut panics = self.panics.try_reserve_group::<PARKED_SHUTDOWN_PANICS>()?;
        let unexpected = panics
            .last_mut()
            .and_then(Option::take)
            .ok_or(MemoryError::NoSlot)?;
        let ProviderBudget {
            working_set: native_work,
            notification,
            worker_retirement,
            execution_retirement,
        } = budget;
        *working_set
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(native_work);
        let working_set = WorkingSet(Some(working_set.share()));
        *records
            .working_set
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(
            PreparedExecutionLease::new(report_guard, working_set.try_clone()?),
        );
        Ok(PreparedShutdown {
            submission,
            budget: ProviderBudget {
                working_set,
                notification,
                worker_retirement,
                execution_retirement,
            },
            report: PreparedShutdownReport {
                records: Some(records),
                panics,
                discarded: 0,
            },
            staged,
            publisher_stage,
            worker_stage,
            publisher_frame,
            unexpected,
        })
    }

    /// Join the dedicated native workers after every reserved lifecycle has settled or retired.
    pub fn join(&mut self) {
        self.worker.join();
    }

    /// Inspect any native worker failures after the worker owner joins.
    #[must_use]
    pub const fn worker_panics(&self) -> &ProviderWorkerPanics {
        self.worker.worker_panics()
    }
}

/// One physical close command held independently of all measurement and export admission.
pub struct PreparedShutdown<D: ProviderWorkingSet> {
    /// Uncommitted prepared native worker reservation.
    submission: Submission<D>,
    /// Admitted native working-set budget retained for this operation.
    budget: ProviderBudget<WorkingSet<D>>,
    /// Bounded lifecycle report retaining native cleanup outcomes.
    report: PreparedShutdownReport,
    /// Packed staged metadata not yet committed to its native destination.
    staged: SharedSlot<'static, Staging>,
    /// Shared completion stage retained by the publisher guard.
    publisher_stage: SharedSlot<'static, Staging>,
    /// Shared completion state retained by the worker command.
    worker_stage: SharedSlot<'static, Staging>,
    /// Prepared frame retaining the completion publisher.
    publisher_frame: FrameReservation<'static, Publish>,
    /// Test counter for callbacks that should remain unreachable after refusal.
    unexpected: PreparedPanicReservation,
}

impl<D: ProviderWorkingSet> PreparedShutdown<D> {
    /// Transfer the admitted shutdown command and its execution lease to the prepared worker.
    pub(super) fn submit(
        self,
        providers: BorrowedProviders,
        policy: ShutdownPolicy,
        drain: PreparedProviderDrain,
        completion: PreparedDeferred<(), PreparedLifecycleError>,
    ) -> Result<(), ProviderRefusal> {
        let Self {
            submission,
            budget,
            report,
            staged,
            publisher_stage,
            worker_stage,
            publisher_frame,
            unexpected,
        } = self;
        staged
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .completion = Some(completion);
        let rollback = std::mem::DropGuard::new(&*staged, |stage| {
            update_stage(stage, |state| state.decided = true);
        });
        let publisher = PreparedExecutionLease::new(publisher_frame, Publish(publisher_stage));
        let submitted = submission
            .with_post_retirement_lease(publisher)
            .submit(
                || Ok::<_, !>(budget),
                |_, _| ShutdownJob {
                    drain: Some(drain),
                    job: Some((providers, policy, report, unexpected)),
                    staged: worker_stage,
                },
            )
            .map_err(|error| match error {
                PreparedSubmitError::Refused(refusal) => refusal,
                PreparedSubmitError::WorkingSet(never) => never,
            });
        update_stage(&staged, |state| {
            state.decided = true;
            if let Err(refusal) = &submitted {
                state.result = Some(Exit::Fail(PreparedLifecycleError::refusal(*refusal)));
            }
        });
        std::mem::DropGuard::dismiss(rollback);
        // Committed cleanup completes independently of cancellation requests.
        drop(submitted?);
        Ok(())
    }
}

#[derive(Default)]
/// Shutdown command state retaining its selected providers, report, and eventual terminal outcome.
struct Stage {
    /// Shared terminal result observed after native work settles.
    completion: Option<PreparedDeferred<(), PreparedLifecycleError>>,
    /// Retained operation outcome waiting for completion publication.
    result: Option<ShutdownExit>,
    /// Whether this shared lifecycle state already has a terminal decision.
    decided: bool,
    /// Whether this owner’s native payload has already been retired.
    retired: bool,
}

/// Update shutdown publication state under its mutex, recovering poisoned ownership for cleanup.
fn update_stage(stage: &Staging, update: impl FnOnce(&mut Stage)) {
    let ready = {
        let mut stage = stage
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        update(&mut stage);
        if stage.decided && stage.retired {
            stage.completion.take().map(|completion| {
                let result = stage
                    .result
                    .take()
                    .unwrap_or_else(|| Exit::Die(LibraryDefect::ScheduledJobDropped.into()));
                (completion, result)
            })
        } else {
            None
        }
    };
    if let Some((completion, result)) = ready {
        let _ = completion.publish_now(result);
    }
}

// Core drops this frame only after actual command, result, budget and provider
// entry retirement. The submitter independently commits the handoff decision.
/// Drop guard publishing the shutdown command’s completion even during unwinding.
struct Publish(
    #[doc = "Shared shutdown stage published when this completion guard leaves scope."]
    SharedSlot<'static, Staging>,
);

impl Drop for Publish {
    /// Retire this owner’s resources, releasing retained payloads when their last owner leaves.
    fn drop(&mut self) {
        update_stage(&self.0, |stage| stage.retired = true);
    }
}

/// Prepared future that runs native cleanup and publishes its retained completion result.
struct ShutdownJob {
    /// Accepted-work drain retained until native shutdown can proceed.
    drain: Option<PreparedProviderDrain>,
    /// Admitted native work owned by the prepared shutdown command.
    job: Option<(
        BorrowedProviders,
        ShutdownPolicy,
        PreparedShutdownReport,
        PreparedPanicReservation,
    )>,
    /// Packed staged metadata not yet committed to its native destination.
    staged: SharedSlot<'static, Staging>,
}

impl Future for ShutdownJob {
    /// Terminal value returned when this operation finishes polling.
    type Output = ();
    /// Advance the admitted operation, retaining its owned resources until completion or retirement.
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<()> {
        let this = self.get_mut();
        if let Some(drain) = &mut this.drain
            && Pin::new(drain).poll(context).is_pending()
        {
            return Poll::Pending;
        }
        drop(this.drain.take());
        if let Some((providers, policy, mut report, unexpected)) = this.job.take() {
            let result = catch_unwind(AssertUnwindSafe(|| {
                let started = Instant::now();
                if policy.flush {
                    flush(&providers, &mut report);
                }
                shutdown(&providers, started, policy, &mut report);
                drop(providers);
                report.finish()
            }));
            let result = match result {
                Ok(Ok(())) => Exit::Success(()),
                Ok(Err(error)) => Exit::Fail(error),
                Err(panic) => Exit::Die(unexpected.capture(panic)),
            };
            this.staged
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .result = Some(result);
        }
        Poll::Ready(())
    }
}

/// Flush the selected output or native signal providers and retain any reported failure.
fn flush(providers: &BorrowedProviders, report: &mut PreparedShutdownReport) {
    for signal in TERMINAL_SIGNALS {
        report.record_sdk(signal, LifecyclePhase::Flush, || {
            providers.flush_signal(signal)
        });
    }
}

/// Shut down the acquired providers in the established order within one shared budget.
fn shutdown(
    providers: &BorrowedProviders,
    started: Instant,
    policy: ShutdownPolicy,
    report: &mut PreparedShutdownReport,
) {
    for signal in TERMINAL_SIGNALS {
        let remaining = policy.budget.saturating_sub(started.elapsed());
        if remaining.is_zero() {
            report.budget_expired(signal);
        }
        report.record_sdk(signal, LifecyclePhase::Shutdown, || {
            providers.shutdown_signal(signal, remaining)
        });
    }
}
