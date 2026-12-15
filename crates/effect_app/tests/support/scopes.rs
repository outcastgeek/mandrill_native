//! Explicit scope backing for the existing application caller contracts.
use effect::memory::{MemoryError, PreparedMemory, RegionId, RunFrames};
use effect::{EffectConstruction, PreparedScopedExecution, SharedValue};
use effect_app::{AppEnv, AppError};

/// Prepared recipe and execution storage funding application-test scopes.
pub struct ScopeMemory<E: Send + 'static> {
    /// Construction storage funding scope recipes before execution.
    pub storage: EffectConstruction<AppEnv, SharedValue<E>>,
    /// Execution storage funding admitted scope frames and cleanup.
    pub execution: PreparedScopedExecution<SharedValue<E>>,
    /// Runtime frame pools retained through scope settlement.
    pub frames: RunFrames,
}
impl<E: From<AppError> + Send + 'static> ScopeMemory<E> {
    /// Provision the managed storage from the selected allocator, preserving layout and capacity failures.
    pub fn prepare_in(
        memory: &PreparedMemory<'static>,
        region: RegionId,
    ) -> Result<Self, MemoryError> {
        let layout = std::alloc::Layout::from_size_align(8192, 64)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 32, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 256, layout)?,
            memory.frames(region, 128, layout)?,
        )?
        .with_cancellation(memory, region, 32, 32)?
        .with_child_cancellation_groups(
            memory,
            region,
            32,
            32,
            std::num::NonZeroUsize::new(32).ok_or(MemoryError::InvalidLayout)?,
            std::num::NonZeroUsize::new(32).ok_or(MemoryError::InvalidLayout)?,
        )?;
        let scopes = effect::effect_scope! { prepare_pool;
            memory: memory, metadata: region, scopes: 2,
            limits: effect::PreparedScopeLimits { finalizers: 8, segments: 0 },
            callbacks: memory.frames(region, 32, layout)?,
            cleanup: effect::PreparedCleanupConfig::new(
                effect::PreparedCleanupPool::prepare(memory, region, 24, 8)?,
                memory.frames(region, 24, effect::PreparedCleanupPool::<SharedValue<E>>::frame_layout())?,
            ),
            panic_diagnostics: effect::PreparedPanicPool::prepare(memory, region, effect::PreparedPanicConfig {
                slots: 16, bytes_per_message: effect::memory::Bytes::new(256), overflow: effect::PanicMessageOverflow::Utf8Prefix,
            })?,
        }?;
        let execution =
            effect::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
        let storage = effect::effect! { construction; pool: &recipes, on_capacity: |error| SharedValue::new(E::from(AppError::Memory(error))), }?;
        Ok(Self {
            storage,
            execution,
            frames,
        })
    }
}
