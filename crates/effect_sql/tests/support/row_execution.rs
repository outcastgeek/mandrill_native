//! Finite caller-owned per-row execution storage for SQL integration contracts.
use effect::memory::{FramePool, MemoryError, PreparedMemory, RegionId, RunFrames};
use effect::{
    PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits, PreparedScopedExecution,
};
use effect_sql::RowError;
use std::alloc::Layout;

/// Prepare bounded execution backing for one row-step test program.
pub fn prepare(
    memory: &PreparedMemory<'static>,
    finalizers: usize,
    callbacks: FramePool<'static>,
) -> Result<PreparedScopedExecution<RowError>, MemoryError> {
    let region = RegionId(0);
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::prepare(memory, region, 12, 1)?,
        memory.frames(region, 16, PreparedCleanupPool::<RowError>::frame_layout())?,
    );
    let scopes = effect::effect_scope! {
        prepare_pool; memory: memory, metadata: region, scopes: 1,
        limits: PreparedScopeLimits { finalizers, segments: 0 },
        callbacks: callbacks, cleanup: cleanup,
    }?;
    let layout = Layout::from_size_align(4096, std::mem::align_of::<usize>())
        .map_err(|_| MemoryError::InvalidLayout)?;
    let frames = RunFrames::new(
        memory.frames(region, 64, layout)?,
        memory.frames(region, 32, layout)?,
    )?
    .with_cancellation(memory, region, 4, 0)?;
    effect::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }
}

/// Prepare a row execution fixture with no environment capture payload.
pub fn empty(
    memory: &PreparedMemory<'static>,
) -> Result<PreparedScopedExecution<RowError>, MemoryError> {
    prepare(
        memory,
        0,
        memory.frames(RegionId(0), 0, Layout::new::<()>())?,
    )
}

/// Outer work and cleanup cells for ordinary SQL fixture runs.
pub fn client_frames(
    memory: &PreparedMemory<'static>,
    work: usize,
) -> Result<RunFrames, MemoryError> {
    // The ordinary atomic-query transition currently needs 9,936 payload
    // bytes; retain explicit alignment and fund its concrete 10 KiB cell.
    let layout = Layout::from_size_align(10 * 1024, std::mem::align_of::<u128>())
        .map_err(|_| MemoryError::InvalidLayout)?;
    RunFrames::new(
        memory.frames(RegionId(0), work, layout)?,
        memory.frames(RegionId(0), 8, layout)?,
    )?
    .with_cancellation(memory, RegionId(0), 4, 4)
}
