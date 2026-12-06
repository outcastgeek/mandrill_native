//! Shared composition-root setup for the registered bounded examples.
use effect::memory::{
    Bytes, MemoryError, ProgramAllocator, ProgramAllocatorError, RegionAllocator, StaticBootstrap,
};

static BOOTSTRAP: StaticBootstrap<{ 256 * 1024 }> = StaticBootstrap::new();

#[cfg_attr(not(test), global_allocator)]
static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);

/// Select one budget before building the example's providers. The process
/// allocator permanently retains the same backing used by the returned handle.
pub(crate) fn initialize(
    total: usize,
) -> Result<&'static RegionAllocator<'static>, ProgramAllocatorError> {
    let _root = GLOBAL.activate_process_root(Bytes::new(total))?;
    GLOBAL
        .active_region_allocator()
        .ok_or(ProgramAllocatorError::Memory(
            MemoryError::MissingRuntimeStorage,
        ))
}

/// Caller-funded execution shared by example programs that open lexical scopes.
#[allow(
    dead_code,
    reason = "examples without an explicit scoped recipe only use the process root"
)]
pub(crate) struct ScopedExecution<R: Send + Sync + 'static, E: Send + 'static> {
    pub storage: effect::EffectConstruction<R, E>,
    pub execution: effect::PreparedScopedExecution<E>,
    pub scopes: effect::PreparedScopePool<E>,
    pub frames: effect::memory::RunFrames,
}

#[allow(
    dead_code,
    reason = "examples without an explicit scoped recipe only use the process root"
)]
pub(crate) fn scoped<R, E>(
    backing: &'static RegionAllocator<'static>,
    name: &'static str,
    on_capacity: fn(MemoryError) -> E,
) -> Result<ScopedExecution<R, E>, MemoryError>
where
    R: Send + Sync + 'static,
    E: Send + 'static,
{
    use effect::memory::{MemoryPlan, Partition, RegionId, RunFrames};
    use effect::{PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits};
    let region = RegionId::named(name);
    let capacity = Bytes::new(12 * 1024 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare_in(backing)?;
    let layout =
        std::alloc::Layout::from_size_align(16384, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let recipes = memory.frames(region, 128, layout)?;
    let frames = RunFrames::new(
        memory.frames(region, 256, layout)?,
        memory.frames(region, 128, layout)?,
    )?
    .with_cancellation(&memory, region, 32, 16)?
    .with_child_cancellation_groups(
        &memory,
        region,
        32,
        16,
        std::num::NonZeroUsize::MIN.saturating_add(7),
        std::num::NonZeroUsize::MIN.saturating_add(7),
    )?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<E>::prepare(&memory, region, 48, 16)?,
        memory.frames(region, 48, PreparedCleanupPool::<E>::frame_layout())?,
    );
    let scopes = effect::effect_scope! {
        prepare_pool; memory: &memory, metadata: region, scopes: 4,
        limits: PreparedScopeLimits { finalizers: 16, segments: 4 },
        callbacks: memory.frames(region, 32, layout)?, cleanup: cleanup,
    }?;
    let execution = effect::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
    let storage = effect::effect! { construction; pool: &recipes, on_capacity: on_capacity, }?;
    let _sealed = memory.seal();
    Ok(ScopedExecution {
        storage,
        execution,
        scopes,
        frames,
    })
}
