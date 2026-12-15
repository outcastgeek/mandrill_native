//! Caller-selected storage for the existing scope lifecycle fixtures.
use fx::memory::{
    Bytes, FramePool, Memory, MemoryError, MemoryPlan, Partition, RegionId, RunFrames,
};
use fx::{
    EffectConstruction, PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits,
    PreparedScopedExecution,
};
use std::alloc::Layout;
use std::sync::Arc;
/// Shared fixture storage retaining recipe frames, scope controls, and execution backing.
pub struct ScopeMemory<E: Send + 'static> {
    recipes: FramePool<'static>,
    /// Execution and cleanup frames with selected cancellation capacity.
    pub frames: RunFrames,
    /// Frames retaining scope acquisition and release callbacks.
    pub callbacks: FramePool<'static>,
    /// Prepared scoped execution authority sharing this fixture backing.
    pub execution: PreparedScopedExecution<E>,
    /// Prepared scope pool selected for lifecycle operations.
    pub scopes: fx::PreparedScopePool<E>,
    _memory: Memory<'static>,
}
impl<E: Send + 'static> ScopeMemory<E> {
    #[allow(
        dead_code,
        clippy::missing_errors_doc,
        reason = "standalone consumers can select their existing process backing"
    )]
    /// Provision sequential scope fixtures with explicit finalizer and scope counts.
    pub fn prepare(finalizers: usize, scopes: usize) -> Result<Self, MemoryError> {
        Self::prepare_inner(
            PreparedScopeLimits {
                finalizers,
                segments: 0,
            },
            scopes,
            false,
            None,
        )
    }
    #[allow(
        dead_code,
        clippy::missing_errors_doc,
        reason = "scoped control-flow fixtures explicitly fund checkpoint suffixes"
    )]
    /// Provision sequential scope fixtures with explicit finalizer and checkpoint limits.
    pub fn prepare_with_limits(
        limits: PreparedScopeLimits,
        scopes: usize,
    ) -> Result<Self, MemoryError> {
        Self::prepare_inner(limits, scopes, false, None)
    }
    #[allow(dead_code, clippy::missing_errors_doc)]
    /// Provision scope fixtures with child cancellation groups for parallel execution.
    pub fn prepare_parallel(finalizers: usize, scopes: usize) -> Result<Self, MemoryError> {
        Self::prepare_inner(
            PreparedScopeLimits {
                finalizers,
                segments: 0,
            },
            scopes,
            true,
            None,
        )
    }
    #[allow(
        dead_code,
        clippy::missing_errors_doc,
        reason = "only the named standalone consumer fixtures supply process backing"
    )]
    /// Provision scope fixtures in the supplied process region with selected parallel support.
    pub fn prepare_in(
        finalizers: usize,
        scopes: usize,
        parallel: bool,
        backing: &'static fx::memory::RegionAllocator<'static>,
    ) -> Result<Self, MemoryError> {
        Self::prepare_inner(
            PreparedScopeLimits {
                finalizers,
                segments: 0,
            },
            scopes,
            parallel,
            Some(backing),
        )
    }

    #[allow(
        dead_code,
        clippy::missing_errors_doc,
        reason = "the mixed fixture funds a loop checkpoint and a separate scope per fork"
    )]
    /// Provision parallel scope fixtures with explicit limits in the supplied process region.
    pub fn prepare_in_with_limits(
        limits: PreparedScopeLimits,
        scopes: usize,
        backing: &'static fx::memory::RegionAllocator<'static>,
    ) -> Result<Self, MemoryError> {
        Self::prepare_inner(limits, scopes, true, Some(backing))
    }

    fn prepare_inner(
        limits: PreparedScopeLimits,
        scopes: usize,
        parallel: bool,
        backing: Option<&'static fx::memory::RegionAllocator<'static>>,
    ) -> Result<Self, MemoryError> {
        let region = RegionId::named("scope-lifecycle-fixture");
        let bytes = Bytes::new(32 * 1024 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let plan = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .alignment(64)?;
        let memory = match backing {
            Some(backing) => plan.prepare_in(backing)?,
            None => plan.prepare()?,
        };
        let layout = Layout::from_size_align(32768, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 128, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 384, layout)?,
            memory.frames(region, 192, layout)?,
        )?
        .with_cancellation(&memory, region, 64, 64)?;
        let frames = if parallel {
            frames.with_child_cancellation_groups(
                &memory,
                region,
                64,
                64,
                std::num::NonZeroUsize::new(16).ok_or(MemoryError::InvalidLayout)?,
                std::num::NonZeroUsize::new(32).ok_or(MemoryError::InvalidLayout)?,
            )?
        } else {
            frames
        };
        let cleanup = PreparedCleanupConfig::new(
            PreparedCleanupPool::<E>::prepare(&memory, region, 64, 32)?,
            memory.frames(region, 64, PreparedCleanupPool::<E>::frame_layout())?,
        );
        let panics = fx::PreparedPanicPool::prepare(
            &memory,
            region,
            fx::PreparedPanicConfig {
                slots: 64,
                bytes_per_message: Bytes::new(256),
                overflow: fx::PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let callbacks = memory.frames(region, 32, layout)?;
        let scopes = fx::effect_scope! {prepare_pool;memory:&memory,metadata:region,scopes:scopes,limits:limits,callbacks:callbacks.try_clone()?,cleanup:cleanup,panic_diagnostics:panics,}?;
        let execution = fx::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
        Ok(Self {
            recipes,
            frames,
            callbacks,
            execution,
            scopes,
            _memory: memory.seal(),
        })
    }
    /// Admit recipe construction against this fixture pool with the selected capacity mapping.
    #[allow(clippy::missing_errors_doc)]
    pub fn construction<R: Send + Sync + 'static>(
        &self,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<EffectConstruction<R, E>, MemoryError> {
        let _ = (&self.scopes, &self.callbacks);
        fx::effect! {construction;pool:&self.recipes,on_capacity:on_capacity,}
    }
    #[allow(
        dead_code,
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::missing_panics_doc,
        reason = "shared by fixtures that exercise different run entry points"
    )]
    /// Create owned run handles using the fixture execution frames.
    pub fn owned<A: Send + 'static, R: Send + Sync + 'static>(
        &self,
        program: &fx::Effect<A, E, R>,
        environment: Arc<R>,
    ) -> (fx::RunDriver<A, E>, fx::RunObserver<A, E>) {
        program
            .try_owned_run_with_frames(environment, self.frames.try_clone().unwrap(), |error| {
                panic!("scope fixture exhausted owned-run storage: {error:?}")
            })
            .expect("owned-run handles")
    }
    #[allow(
        dead_code,
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::missing_panics_doc,
        reason = "shared by fixtures that exercise different run entry points"
    )]
    /// Create cancellable owned run handles using the fixture execution frames.
    pub fn owned_cancellable<A: Send + 'static, R: fx::HasCancellation + Send + Sync + 'static>(
        &self,
        program: &fx::Effect<A, E, R>,
        environment: Arc<R>,
    ) -> (fx::RunDriver<A, E>, fx::RunObserver<A, E>) {
        program
            .try_owned_run_cancellable_with_frames(
                environment,
                self.frames.try_clone().unwrap(),
                |error| panic!("scope fixture exhausted owned-run storage: {error:?}"),
            )
            .expect("owned-run handles")
    }
}
