//! Explicit storage for these finite stream-consumer fixtures. These are test
//! bounds, supplied independently of any production configuration or defaults.
use effect::memory::{
    Bytes, FramePool, Memory, MemoryError, MemoryPlan, Partition, RegionId, RunFrames,
};
use effect::{
    EffectConstruction, PreparedChunkPool, PreparedCleanupConfig, PreparedCleanupPool,
    PreparedScopeLimits, PreparedScopedExecution,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;

/// Prepared scope, execution, and output-chunk storage for finite stream fixtures.
pub struct StreamMemory<A: Send + 'static, E: Send + 'static> {
    recipes: FramePool<'static>,
    /// Execution and cleanup frames used while consuming the stream.
    pub frames: RunFrames,
    /// Prepared scoped execution authority for source and sink cleanup.
    pub execution: PreparedScopedExecution<E>,
    /// Scope pool retained for the lifetime of stream fixture operations.
    pub _scopes: effect::PreparedScopePool<E>,
    /// Prepared output chunk quota shared by stream consumers.
    pub output: PreparedChunkPool<A>,
    _memory: Memory<'static>,
}
impl<A: Send + 'static, E: Send + 'static> StreamMemory<A, E> {
    /// Provision one stream scope and its selected finite output capacity.
    pub fn prepare(items: NonZeroUsize, limits: PreparedScopeLimits) -> Result<Self, MemoryError> {
        Self::prepare_scopes(items, limits, 1)
    }
    /// Provision the requested stream scope count and finite output chunk capacity.
    pub fn prepare_scopes(
        items: NonZeroUsize,
        limits: PreparedScopeLimits,
        count: usize,
    ) -> Result<Self, MemoryError> {
        let region = RegionId::named("stream-consumer-fixture");
        let bytes = Bytes::new(16 * 1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = Layout::from_size_align(32768, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 64, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 192, layout)?,
            memory.frames(region, 48, layout)?,
        )?
        .with_cancellation(&memory, region, 16, 16)?;
        let cleanup = PreparedCleanupConfig::new(
            PreparedCleanupPool::<E>::prepare(&memory, region, 32, 32)?,
            memory.frames(region, 32, PreparedCleanupPool::<E>::frame_layout())?,
        );
        let scopes = effect::effect_scope! { prepare_pool; memory: &memory, metadata: region, scopes: count,
        limits: limits, callbacks: memory.frames(region, 32, layout)?, cleanup: cleanup, }?;
        let execution =
            effect::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
        let output = PreparedChunkPool::prepare(&memory, region, NonZeroUsize::MIN, items)?;
        Ok(Self {
            recipes,
            frames,
            execution,
            _scopes: scopes,
            output,
            _memory: memory.seal(),
        })
    }
    /// Admit stream recipe construction against the retained fixture pool.
    pub fn construction<R: Send + Sync + 'static>(
        &self,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<EffectConstruction<R, E>, MemoryError> {
        effect::effect! { construction; pool: &self.recipes, on_capacity: on_capacity, }
    }
}
