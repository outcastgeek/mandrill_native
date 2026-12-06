//! Caller scope authority for existing native contract fixtures.
use crate::ServerError;
use effect::memory::{
    Bytes, MemoryError, MemoryPlan, Partition, PreparedMemory, RegionId, RunFrames,
};
/// Prepared construction, execution and run-frame authority for native contract fixtures.
pub(super) struct ScopeMemory<R: Send + Sync + 'static> {
    /// Bounded recipe construction authority for fixture request programs.
    pub storage: effect::EffectConstruction<R, ServerError>,
    /// Prepared scope execution and cleanup authority for fixture runs.
    pub execution: effect::PreparedScopedExecution<ServerError>,
    /// Run and result frames retained while fixture invocations execute.
    pub frames: RunFrames,
}
impl<R: Send + Sync + 'static> ScopeMemory<R> {
    /// Prepare and seal a dedicated two-mebibyte fixture region.
    /// Return layout or capacity failures without constructing a partial fixture.
    pub fn prepare() -> Result<Self, MemoryError> {
        let region = RegionId::named("server-scope-contract");
        let bytes = Bytes::new(2 * 1024 * 1024);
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
        let selected = Self::prepare_in(&memory, region)?;
        let _sealed = memory.seal();
        Ok(selected)
    }
    /// Prepare bounded fixture scopes, cleanup and panic storage in the caller region.
    /// The caller retains responsibility for sealing the supplied memory plan.
    pub fn prepare_in(
        memory: &PreparedMemory<'static>,
        region: RegionId,
    ) -> Result<Self, MemoryError> {
        let layout = std::alloc::Layout::from_size_align(8192, 64)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let captures = std::alloc::Layout::from_size_align(4096, 64)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 32, captures)?;
        let frames = RunFrames::new(
            memory.frames(region, 96, layout)?,
            memory.frames(region, 64, layout)?,
        )?
        .with_cancellation(memory, region, 16, 16)?;
        let scopes = effect::effect_scope! { prepare_pool;
            memory: memory, metadata: region, scopes: 2,
            limits: effect::PreparedScopeLimits { finalizers: 8, segments: 0 },
            callbacks: memory.frames(region, 32, captures)?,
            cleanup: effect::PreparedCleanupConfig::new(
                effect::PreparedCleanupPool::prepare(memory, region, 32, 8)?,
                memory.frames(region, 32, effect::PreparedCleanupPool::<ServerError>::frame_layout())?,
            ),
            panic_diagnostics: effect::PreparedPanicPool::prepare(memory, region, effect::PreparedPanicConfig {
                slots: 32, bytes_per_message: Bytes::new(256), overflow: effect::PanicMessageOverflow::Utf8Prefix,
            })?,
        }?;
        let execution =
            effect::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
        let storage =
            effect::effect! { construction; pool: &recipes, on_capacity: ServerError::Memory, }?;
        Ok(Self {
            storage,
            execution,
            frames,
        })
    }
}
