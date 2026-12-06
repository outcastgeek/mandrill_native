use fx::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
use std::alloc::Layout;
use std::num::NonZeroUsize;

/// Prepare the explicit work, cleanup, and cancellation quotas used by owned-run fixtures.
pub fn frames() -> RunFrames {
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
    .expect("owned-run fixture backing");
    let layout = Layout::from_size_align(64 * 1024, 64).unwrap();
    let work = memory
        .frames(region, 128, layout)
        .expect("owned-run work frames");
    let cleanup = memory
        .frames(region, 64, layout)
        .expect("owned-run cleanup frames");
    let frames = RunFrames::new(work, cleanup)
        .and_then(|frames| frames.with_cancellation(&memory, region, 32, 16))
        .and_then(|frames| {
            frames.with_child_cancellation_groups(
                &memory,
                region,
                64,
                16,
                NonZeroUsize::new(16).unwrap(),
                NonZeroUsize::new(8).unwrap(),
            )
        })
        .expect("owned-run fixture cancellation backing");
    drop(memory.seal());
    frames
}

/// Fail the fixture when execution refuses its deliberately funded capacity.
pub fn unexpected_capacity<E>(error: MemoryError) -> E {
    panic!("owned-run fixture exhausted its storage: {error:?}")
}
