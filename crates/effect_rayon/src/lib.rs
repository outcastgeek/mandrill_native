//! Rayon-backed CPU execution for the runtime-neutral Effect core.
//!
//! Pass your `Arc<rayon::ThreadPool>`, admission capacity, and diagnostics to
//! [`RayonCpu::new`]. Expose it from `R` through `effect::HasCpuExecutor` to
//! run `effect::effect_cpu!` operations. The same `R` can provide task,
//! blocking, and clock adapters from `effect_tokio`.
//! After application scopes settle, call [`RayonCpu::stop`] and await its
//! drain before releasing the pool. Use [`RayonCpu::prepare`] to provision
//! a separate fixed-worker backend in caller-selected storage.

use effect::{
    AdmissionCapacity, CpuExecutor, Defect, Diagnostics, ProviderAdmission, ProviderDrain,
    ScheduledJob,
};
use std::sync::Arc;

/// Native Rayon pool construction types accepted by [`RayonCpu`].
pub mod native {
    pub use rayon::{ThreadPool, ThreadPoolBuilder};
}
/// CPU executor backed by a caller-owned Rayon pool with explicit admission.
pub struct RayonCpu {
    /// Caller-selected native pool retained for accepted job execution.
    pool: PoolOwner,
    /// Admission control retained until accepted work settles.
    admission: ProviderAdmission,
    /// Independent sink receiving provider or instrumentation failures.
    diagnostics: Diagnostics,
}

/// Ownership alternatives for the caller-selected Rayon pool.
enum PoolOwner {
    /// Use the ordinary shared ownership or admission route.
    Ordinary(
        #[doc = "Shared owner retaining the selected native resource or ordered failure records."]
        Arc<rayon::ThreadPool>,
    ),
    /// Use ownership retained in a caller-provisioned region frame.
    Regional(
        #[doc = "Shared region frame retaining the initialized native resource."]
        effect::memory::SharedFrameValue<rayon::ThreadPool>,
    ),
}

impl PoolOwner {
    /// Retain the same selected pool owner, returning the regional retention error if another owner cannot be admitted.
    #[inline]
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        match self {
            Self::Ordinary(pool) => Ok(Self::Ordinary(Arc::clone(pool))),
            Self::Regional(pool) => pool.try_clone().map(Self::Regional),
        }
    }
}

impl std::ops::Deref for PoolOwner {
    /// Native resource exposed when dereferencing this ownership wrapper.
    type Target = rayon::ThreadPool;

    /// Borrow the selected native resource without changing its ownership or admission state.
    #[inline]
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(pool) => pool,
            Self::Regional(pool) => pool.value(),
        }
    }
}

impl RayonCpu {
    /// Retain the selected native owner and admission before publishing an adapter.
    ///
    /// # Errors
    /// Returns the selected owner or admission storage's retention error if an
    /// additional handle cannot be admitted. The original adapter is unchanged.
    #[inline]
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            pool: self.pool.try_clone()?,
            admission: self.admission.try_clone()?,
            diagnostics: self.diagnostics.clone(),
        })
    }

    /// Prepare the compatible bounded CPU backend. Rayon `ThreadPool::spawn`
    /// cannot place `HeapJobs` into caller-provided storage, so this explicit
    /// route uses fixed workers/queue instead and never falls back to Rayon or
    /// its global pool. Rayon/dependency calls inside a callback require the
    /// callback's separately budgeted working-set contract.
    ///
    /// # Errors
    /// Returns a startup error if the selected region, capacity, native envelope,
    /// or working-set contract cannot support the fixed-worker provider.
    pub fn prepare<C, T, D>(
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        capacity: usize,
        native: effect::prepared_provider::ProviderNativeEnvelope,
    ) -> Result<
        effect::prepared_provider::PreparedProvider<
            effect::prepared_provider::SynchronousJob<C>,
            T,
            D,
        >,
        effect::prepared_provider::ProviderStartupError,
    >
    where
        C: FnOnce(effect::prepared_provider::PreparedCancellation) -> T + Send + 'static,
        T: Send + 'static,
        D: effect::prepared_provider::ProviderWorkingSet,
    {
        effect::prepared_provider::PreparedProvider::prepare(memory, region, capacity, native)
    }
    #[must_use]
    #[inline]
    /// Attach an existing pool to Effect with explicit job admission and diagnostics.
    /// # Parameters
    /// - `pool` (`Arc<rayon::ThreadPool>`): The pool supplied to this operation.
    /// - `capacity` (`AdmissionCapacity`): The caller-supplied capacity bound.
    /// - `diagnostics` (`Diagnostics`): Separate sink for instrumentation or provider failures.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(
        pool: Arc<rayon::ThreadPool>,
        capacity: AdmissionCapacity,
        diagnostics: Diagnostics,
    ) -> Self {
        Self::with_admission(pool, ProviderAdmission::new(capacity), diagnostics)
    }

    /// Attach a caller-prepared admission owner to the CPU pool.
    #[must_use]
    #[inline]
    pub const fn with_admission(
        pool: Arc<rayon::ThreadPool>,
        admission: ProviderAdmission,
        diagnostics: Diagnostics,
    ) -> Self {
        Self {
            pool: PoolOwner::Ordinary(pool),
            admission,
            diagnostics,
        }
    }

    /// Attach a Rayon pool retained in a caller-owned frame.
    #[must_use]
    #[inline]
    pub const fn with_prepared_pool(
        pool: effect::memory::SharedFrameValue<rayon::ThreadPool>,
        admission: ProviderAdmission,
        diagnostics: Diagnostics,
    ) -> Self {
        Self {
            pool: PoolOwner::Regional(pool),
            admission,
            diagnostics,
        }
    }
    /// Reject future submissions and return a drain that awaits accepted jobs.
    /// # Returns
    /// Type: `Result<ProviderDrain, MemoryError>`.
    ///
    /// # Errors
    /// Returns a retention error if the drain owner cannot be admitted. In that
    /// case the admission state and accepted jobs are unchanged.
    #[inline]
    pub fn stop(&self) -> Result<ProviderDrain, effect::memory::MemoryError> {
        self.admission.stop()
    }
    #[must_use]
    #[inline]
    /// Count jobs currently admitted through this adapter.
    /// # Returns
    /// Type: `usize`.
    pub fn active(&self) -> usize {
        self.admission.active()
    }
    #[must_use]
    #[inline]
    /// Report the worker count configured on the supplied Rayon pool.
    /// # Returns
    /// Type: `usize`.
    pub fn worker_count(&self) -> usize {
        self.pool.current_num_threads()
    }
}
impl CpuExecutor for RayonCpu {
    ///
    /// # Parameters
    /// - `job` (`ScheduledJob`): Owned synchronous callback transferred to a provider.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    #[inline]
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        let permit = self.admission.admit()?;
        let job = permit.job(job, self.diagnostics.clone());
        self.pool.spawn(move || job.run());
        Ok(())
    }
}
