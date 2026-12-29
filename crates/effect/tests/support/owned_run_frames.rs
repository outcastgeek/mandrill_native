use fx::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
use std::alloc::Layout;
use std::num::NonZeroUsize;

/// Prepare the explicit work, cleanup, and cancellation quotas used by owned-run fixtures.
///
/// # Errors
///
/// Returns an error if the fixture memory plan, frame layout, frame pools, or cancellation
/// backing cannot be prepared.
pub fn frames() -> Result<RunFrames, String> {
    let region = RegionId::named("owned-run-fixture");
    let capacity = Bytes::new(16 * 1024 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )
    .and_then(|plan| plan.metadata(region))
    .and_then(|plan| plan.alignment(64))
    .and_then(MemoryPlan::prepare)
    .map_err(|error| format!("owned-run fixture backing: {error}"))?;
    let layout =
        Layout::from_size_align(64 * 1024, 64).map_err(|error| format!("owned-run layout: {error}"))?;
    let work = memory
        .frames(region, 128, layout)
        .map_err(|error| format!("owned-run work frames: {error}"))?;
    let cleanup = memory
        .frames(region, 64, layout)
        .map_err(|error| format!("owned-run cleanup frames: {error}"))?;
    let frames = RunFrames::new(work, cleanup)
        .and_then(|frames| frames.with_cancellation(&memory, region, 32, 16))
        .and_then(|frames| {
            frames.with_child_cancellation_groups(
                &memory,
                region,
                64,
                16,
                NonZeroUsize::MIN.saturating_add(15),
                NonZeroUsize::MIN.saturating_add(7),
            )
        })
        .map_err(|error| format!("owned-run fixture cancellation backing: {error}"))?;
    drop(memory.seal());
    Ok(frames)
}

/// Fail the fixture when execution refuses its deliberately funded capacity.
pub fn unexpected_capacity<E>(error: MemoryError) -> E {
    std::panic::resume_unwind(Box::new(format!(
        "owned-run fixture exhausted its storage: {error:?}"
    )))
}
