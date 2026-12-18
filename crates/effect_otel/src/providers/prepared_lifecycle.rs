//! Joined, independently reserved SDK cleanup for the selected owned providers.

use super::prepared_shutdown::{PreparedLifecycleError, PreparedShutdown};
use super::{
    BorrowedProviders, LifecycleError, ProviderAccess, ProviderFactories, ShutdownPolicy,
    build_providers,
};
use crate::demand::{PartitionDemand, frame_pool_demand, word_aligned_slabs_demand};
use crate::{effect_future, effect_scope_acquire, effect_try_blocking, effect_uninterruptible};
use effect::memory::{
    Bytes, FramePool, FrameReservation, MemoryError, MetadataLock, PreparedMemory, RegionId,
    SharedFrameValue,
};
use effect::prepared_provider::ProviderWorkingSet;
use effect::{
    AdmissionCapacity, Defect, Effect, EffectConstruction, Exit, HasBlockingExecutor,
    LibraryDefect, PreparedCleanupConfig, PreparedDeferred, PreparedDeferredError,
    PreparedDeferredWait, PreparedProviderAdmission, PreparedProviderDrain, ResourceValue, Scope,
};
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::{alloc::Layout, fmt};

/// Selected SDK acquisition, cleanup, or observation failure.
#[derive(Debug)]
pub enum PreparedProviderLifecycleError {
    /// The original acquisition and partial rollback error.
    Acquire(#[doc = "Original typed cause retained for this failure."] LifecycleError),
    /// The canonical receipt of the dedicated shutdown worker.
    Close(#[doc = "Original typed cause retained for this failure."] PreparedLifecycleError),
    /// Refusal to add another observer of the already-admitted cleanup.
    Observe(#[doc = "Original typed cause retained for this failure."] MemoryError),
}

impl fmt::Display for PreparedProviderLifecycleError {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Acquire(error) => error.fmt(formatter),
            Self::Close(error) => error.fmt(formatter),
            Self::Observe(error) => error.fmt(formatter),
        }
    }
}

impl std::error::Error for PreparedProviderLifecycleError {}

/// Shared prepared completion holding the final provider shutdown result.
type Completion = PreparedDeferred<(), PreparedLifecycleError>;
/// Admitted observer waiting for the prepared provider shutdown result.
type CloseWait = PreparedDeferredWait<(), PreparedLifecycleError>;

/// One-shot prepared shutdown command and its separately admitted completion observer.
struct CloseStart<D: ProviderWorkingSet> {
    /// One-shot prepared shutdown command retained until close is requested.
    shutdown: PreparedShutdown<D>,
    /// Completion publication capability retained until the native command settles.
    publish: Completion,
    /// Admitted observer waiting for native completion or provider drain.
    wait: CloseWait,
    /// Accepted-work drain retained until native shutdown can proceed.
    drain: PreparedProviderDrain,
}

/// One selected provider installation. All close controls are held before
/// SDK acquisition, including a dedicated first-closer observer.
pub struct PreparedProviderLifecycle<D: ProviderWorkingSet> {
    /// Native provider constructors used during ordered lifecycle acquisition.
    factories: ProviderFactories,
    /// Admission control retained until accepted work settles.
    admission: PreparedProviderAdmission,
    /// Admission capability shared with borrowers while the lifecycle owner remains open.
    borrowed_admission: PreparedProviderAdmission,
    /// Independent admission reserved for native shutdown work.
    shutdown_admission: PreparedProviderAdmission,
    /// Retained owner keeping the native resource alive through current use.
    owner: FrameReservation<'static, Lifecycle<D>>,
    /// Shared terminal result observed after native work settles.
    completion: Completion,
    /// One-shot native startup or close command retained before handoff.
    start: CloseStart<D>,
}

impl<D: ProviderWorkingSet> PreparedProviderLifecycle<D> {
    /// Regional access/drain and canonical completion controls. The independent
    /// worker, its diagnostics, and allocator overhead are provisioned separately.
    ///
    /// # Errors
    /// Returns an arithmetic or layout error if observer and lifecycle backing
    /// cannot be represented.
    pub fn storage_bytes(additional_observers: usize) -> Result<Bytes, MemoryError> {
        PreparedProviderAdmission::storage_bytes(1)?
            .checked_add(Completion::storage_bytes(
                additional_observers
                    .checked_add(1)
                    .ok_or(MemoryError::ArithmeticOverflow)?,
            )?)?
            .checked_add(FramePool::storage_bytes(1, Layout::new::<Lifecycle<D>>())?)
    }

    /// Exact fresh-partition demand for [`Self::prepare`], including region allocator
    /// headers, block rounding, and worst-case sequential alignment padding for
    /// admission, lifecycle owner frame, and completion observer controls.
    ///
    /// # Errors
    /// Returns an arithmetic or layout error if observer and lifecycle backing
    /// cannot be represented.
    pub fn partition_demand(additional_observers: usize) -> Result<PartitionDemand, MemoryError> {
        // `PreparedProviderAdmission::prepare(..., 1)` allocates 3 word-aligned slabs
        // (`Event` listener + state + admission state).
        const ADMISSION_ALLOCATIONS: usize = 3;
        // `PreparedDeferred::prepare(..., additional)` allocates 4 word-aligned slabs
        // (outcome + `Event` listener + `Event` state + deferred state).
        const COMPLETION_ALLOCATIONS: usize = 4;

        let additional = additional_observers
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let admission = word_aligned_slabs_demand(
            PreparedProviderAdmission::storage_bytes(1)?,
            ADMISSION_ALLOCATIONS,
        )?;
        let owner = frame_pool_demand(1, Layout::new::<Lifecycle<D>>())?;
        let completion = word_aligned_slabs_demand(
            Completion::storage_bytes(additional)?,
            COMPLETION_ALLOCATIONS,
        )?;
        admission.checked_add(owner)?.checked_add(completion)
    }

    /// Exact fresh-partition byte capacity for [`Self::prepare`].
    ///
    /// # Errors
    /// Returns an arithmetic or layout error if observer and lifecycle backing
    /// cannot be represented.
    pub fn partition_bytes(additional_observers: usize) -> Result<Bytes, MemoryError> {
        Ok(Self::partition_demand(additional_observers)?.partition_bytes)
    }

    /// Prepare checked access, retain the exact selected factories, and prehold
    /// all resources needed by the first close.
    ///
    /// If `factories` specifies a bounded admission capacity, it must match
    /// `native_access` exactly; conflicting bounds return
    /// [`MemoryError::UnsupportedRunContract`] instead of silently clamping.
    ///
    /// # Errors
    /// Returns [`MemoryError::UnsupportedRunContract`] if bounded factory admission
    /// conflicts with `native_access`, or the actual arithmetic, regional allocation,
    /// admission, observer, or ownership refusal before native provider startup.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        factories: ProviderFactories,
        native_access: NonZeroUsize,
        additional_observers: usize,
        shutdown: PreparedShutdown<D>,
    ) -> Result<Self, MemoryError> {
        let additional = additional_observers
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        match factories.admission {
            AdmissionCapacity::Unbounded => {}
            AdmissionCapacity::Bounded(selected) if selected == native_access => {}
            AdmissionCapacity::Bounded(_) => return Err(MemoryError::UnsupportedRunContract),
        }
        let admission = PreparedProviderAdmission::prepare(memory, region, native_access, 1)?;
        let borrowed_admission = admission.try_clone()?;
        let shutdown_admission = admission.try_clone()?;
        let drain = admission.admit_drain()?;
        let owners = memory.frames(region, 1, Layout::new::<Lifecycle<D>>())?;
        let owner = owners.reserve::<Lifecycle<D>>()?;
        let completion = Completion::prepare(memory, region, additional)?;
        let publish = completion.try_clone()?;
        let wait = completion.wait()?;
        Ok(Self {
            factories,
            admission,
            borrowed_admission,
            shutdown_admission,
            owner,
            completion,
            start: CloseStart {
                shutdown,
                publish,
                wait,
                drain,
            },
        })
    }
}

/// Shared provider state retaining live-span drain and the exactly-once close handoff.
struct Lifecycle<D: ProviderWorkingSet> {
    /// Native provider capabilities retained together for ordered shutdown.
    providers: BorrowedProviders,
    /// Admission control retained until accepted work settles.
    admission: PreparedProviderAdmission,
    /// Explicit storage, parsing, or metric policy selected for this adapter.
    policy: ShutdownPolicy,
    /// Shared terminal result observed after native work settles.
    completion: Completion,
    /// One-shot native startup or close command retained before handoff.
    start: MetadataLock<Option<(CloseStart<D>, BorrowedProviders)>>,
}

/// A selected SDK owner with a canonical prepared close. Live admitted operations
/// hold the same access owner that the dedicated shutdown command drains.
pub struct PreparedOwnedProviders<D: ProviderWorkingSet>(
    #[doc = "Shared region frame retaining the initialized native resource."]
    SharedFrameValue<Lifecycle<D>>,
);

impl<D: ProviderWorkingSet> PreparedOwnedProviders<D> {
    /// Retain the same lifecycle without allocating a new owner.
    ///
    /// # Errors
    /// Returns the actual memory refusal if lifecycle ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(self.0.try_clone()?))
    }

    /// Acquire native SDK providers after the independent close is already
    /// admitted, framing the startup Effect in `storage`. The existing blocking
    /// capability runs startup and partial rollback within the same accepted
    /// startup job.
    pub fn start<R>(
        storage: &EffectConstruction<R, PreparedProviderLifecycleError>,
        prepared: PreparedProviderLifecycle<D>,
        policy: ShutdownPolicy,
    ) -> Effect<Self, PreparedProviderLifecycleError, R>
    where
        R: HasBlockingExecutor + Send + Sync + 'static,
    {
        effect_uninterruptible! {
            storage: storage,
            program: effect_try_blocking! {
                once;
                storage: storage,
                body: move |_| {
                    let native = build_providers(&prepared.factories, policy)
                        .map_err(PreparedProviderLifecycleError::Acquire)?;
                    // Both access aliases were admitted before native factories.
                    // SDK handle clones reuse their existing native controls.
                    let shutdown_providers = BorrowedProviders::with_access(
                        native.clone(),
                        ProviderAccess::Prepared(prepared.shutdown_admission),
                    );
                    let providers = BorrowedProviders::with_access(
                        native,
                        ProviderAccess::Prepared(prepared.borrowed_admission),
                    );
                    Ok(Self(prepared.owner.initialize_shared(Lifecycle {
                        providers,
                        admission: prepared.admission,
                        policy,
                        completion: prepared.completion,
                        start: MetadataLock::new(Some((prepared.start, shutdown_providers))),
                    })))
                },
            },
        }
    }

    /// Install the same owned providers with a protected prepared close framed
    /// in `storage` and `cleanup`.
    pub fn acquire<R>(
        storage: &EffectConstruction<R, PreparedProviderLifecycleError>,
        cleanup: &PreparedCleanupConfig<PreparedProviderLifecycleError>,
        scope: Scope<PreparedProviderLifecycleError>,
        prepared: PreparedProviderLifecycle<D>,
        policy: ShutdownPolicy,
    ) -> Effect<ResourceValue<Self>, PreparedProviderLifecycleError, R>
    where
        R: HasBlockingExecutor + Send + Sync + 'static,
    {
        let acquired = effect_scope_acquire! {
            future;
            storage: storage,
            cleanup: cleanup,
            scope: scope,
            acquire: Self::start(storage, prepared, policy),
            release: |providers: Self, _, _, _| async move { providers.0.value().close().await },
        };
        drop(scope);
        acquired
    }

    /// Share handles without transferring provider shutdown authority.
    ///
    /// # Errors
    /// Returns the actual memory refusal if provider admission cannot be retained.
    pub fn borrowed(&self) -> Result<BorrowedProviders, MemoryError> {
        self.0.value().providers.try_clone()
    }

    /// Exact work/cleanup frame layout required by [`Self::close`]'s pinned exit future.
    #[must_use]
    pub fn close_work_frame_layout() -> Layout {
        let probe = |_: Arc<()>, _: effect::NativeContext| {
            let lifecycle: Result<SharedFrameValue<Lifecycle<D>>, MemoryError> =
                Err(MemoryError::Closed);
            drive_close_lifecycle(lifecycle)
        };
        let (pending, completion) =
            Effect::<(), PreparedProviderLifecycleError, ()>::stored_exit_future_with_context_layouts(
                &probe,
            );
        let align = pending.align().max(completion.align());
        let size = pending.size().max(completion.size());
        Layout::from_size_align(size, align).unwrap_or(pending)
    }

    /// Close once, finish already admitted work, and join the same outcome,
    /// framing the close Effect in `storage`.
    /// SDK flush/shutdown work uses the independent preadmitted worker.
    /// End any span this caller still owns before asking its provider to drain.
    pub fn close<R>(
        &self,
        storage: &EffectConstruction<R, PreparedProviderLifecycleError>,
    ) -> Effect<(), PreparedProviderLifecycleError, R>
    where
        R: Send + Sync + 'static,
    {
        let lifecycle = match self.0.try_clone() {
            Ok(lifecycle) => lifecycle,
            Err(error) => {
                return effect::effect_fail! {
                    storage: storage,
                    error: PreparedProviderLifecycleError::Observe(error),
                };
            }
        };
        effect_uninterruptible! {
            storage: storage,
            program: effect_future! {
                exit_with_context;
                storage: storage,
                body: move |_: Arc<R>, _| drive_close_lifecycle(lifecycle.try_clone()),
            },
        }
    }
}

/// Shared pinned close future used by both [`PreparedOwnedProviders::close`] and
/// [`PreparedOwnedProviders::close_work_frame_layout`] so frame demand is compiler-exact.
async fn drive_close_lifecycle<D: ProviderWorkingSet>(
    lifecycle: Result<SharedFrameValue<Lifecycle<D>>, MemoryError>,
) -> Exit<(), PreparedProviderLifecycleError> {
    match lifecycle {
        Ok(lifecycle) => lifecycle.value().close().await,
        Err(error) => Exit::Fail(PreparedProviderLifecycleError::Observe(error)),
    }
}

impl<D: ProviderWorkingSet> Lifecycle<D> {
    /// Coordinate exactly-once provider closure and observe the retained shared shutdown outcome.
    async fn close(&self) -> Exit<(), PreparedProviderLifecycleError> {
        let start = self.start.with(Option::take);
        if let Some((start, providers)) = start {
            self.admission.stop_now();
            let _ = start
                .shutdown
                .submit(providers, self.policy, start.drain, start.publish);
            start.wait.await;
        } else {
            if let Some(outcome) = self.outcome() {
                return outcome;
            }
            match self.completion.wait() {
                Ok(wait) => wait.await,
                Err(error) => {
                    return self
                        .outcome()
                        .unwrap_or(Exit::Fail(PreparedProviderLifecycleError::Observe(error)));
                }
            }
        }
        self.outcome().unwrap_or_else(missing_outcome)
    }

    /// Read the retained terminal shutdown outcome when it has been published.
    fn outcome(&self) -> Option<Exit<(), PreparedProviderLifecycleError>> {
        let shared = match self.completion.try_share() {
            Ok(Some(shared)) => shared,
            Ok(None) => return None,
            Err(PreparedDeferredError::Memory(error)) => {
                return Some(Exit::Fail(PreparedProviderLifecycleError::Observe(error)));
            }
            Err(PreparedDeferredError::Library(defect)) => {
                return Some(Exit::Die(Defect::from(defect)));
            }
        };
        let Some(borrow) = shared.borrow() else {
            return Some(missing_outcome());
        };
        Some(match borrow.get() {
            Some(Exit::Success(())) => Exit::Success(()),
            Some(Exit::Fail(error)) => Exit::Fail(match error.try_clone() {
                Ok(error) => PreparedProviderLifecycleError::Close(error),
                Err(error) => PreparedProviderLifecycleError::Observe(error),
            }),
            Some(Exit::Die(defect)) => Exit::Die(defect.clone()),
            Some(Exit::Interrupted) => Exit::Interrupted,
            // The dedicated worker publishes lifecycle failures as one ordered report.
            Some(Exit::FinalizationFailed(_)) | None => missing_outcome(),
        })
    }
}

/// Produce a defect exit when a completed close has no available retained outcome.
fn missing_outcome() -> Exit<(), PreparedProviderLifecycleError> {
    Exit::Die(Defect::from(LibraryDefect::DeferredOutcomeConsumed))
}
