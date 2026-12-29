use super::*;
use crate::memory::{Bytes, MemoryPlan, Partition, RunFrames};
use crate::{PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits};
use std::future::Future;
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context, Poll, Waker};
/// Poll the supplied effect against the fixture's prepared frame set.
fn drive<A: Send + 'static, E: Send + 'static>(
    program: &Effect<A, E, ()>,
    frames: &RunFrames,
    environment: &Arc<()>,
) -> Result<Exit<A, E>, Box<dyn std::error::Error>> {
    let mut future = pin!(program.run_with_frames(Arc::clone(environment), frames.try_clone()?));
    for _ in 0..4096 {
        if let Poll::Ready(outcome) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Ok(outcome);
        }
    }
    Err("synchronized reference exceeded cooperative poll bound".into())
}
/// Extract a successful result and surface unexpected exits as test failures.
fn success<A: std::fmt::Debug, E: std::fmt::Debug>(
    outcome: Exit<A, E>,
) -> Result<A, Box<dyn std::error::Error>> {
    match outcome {
        Exit::Success(value) => Ok(value),
        other @ (Exit::Fail(_)
        | Exit::Die(_)
        | Exit::Interrupted
        | Exit::FinalizationFailed(_)) => {
            Err(format!("expected successful reference operation: {other:?}").into())
        }
    }
}
struct SyncRefFixture {
    memory: crate::memory::PreparedMemory<'static>,
    _recipes: crate::memory::FramePool<'static>,
    work: crate::memory::FramePool<'static>,
    cleanup_work: crate::memory::FramePool<'static>,
    frames: RunFrames,
    scopes: crate::PreparedScopePool<MemoryError>,
    execution: crate::PreparedScopedExecution<MemoryError>,
    gates: SemaphoreMemory,
    values: SynchronizedRefMemory<u64>,
    storage: EffectConstruction<(), MemoryError>,
    reference: SynchronizedRef<u64>,
}

fn prepare_sync_ref_fixture() -> Result<SyncRefFixture, Box<dyn std::error::Error>> {
    /// Region identifier used to isolate synchronized-reference allocations in this test.
    const REGION: RegionId = RegionId(183);
    let bytes = Bytes::new(16 * 1024 * 1024);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: REGION,
            capacity: bytes,
        }],
    )?
    .metadata(REGION)?
    .alignment(64)?
    .prepare()?;
    let layout = Layout::from_size_align(32768, 64)?;
    let recipes = memory.frames(REGION, 64, layout)?;
    let work = memory.frames(REGION, 128, layout)?;
    let cleanup_work = memory.frames(REGION, 32, layout)?;
    let frames = RunFrames::new(work.try_clone()?, cleanup_work.try_clone()?)?
        .with_cancellation(&memory, REGION, 8, 8)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<MemoryError>::prepare(&memory, REGION, 16, 4)?,
        memory.frames(
            REGION,
            16,
            PreparedCleanupPool::<MemoryError>::frame_layout(),
        )?,
    );
    let scopes = crate::effect_scope! {prepare_pool;memory:&memory,metadata:REGION,scopes:1,
    limits:PreparedScopeLimits{finalizers:1,segments:0},callbacks:memory.frames(REGION,8,layout)?,cleanup:cleanup,}?;
    let execution = crate::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
    let gates = SemaphoreMemory::prepare(&memory, REGION, NonZeroUsize::MIN, 2, 1, &recipes)?;
    let values = SynchronizedRefMemory::<u64>::prepare(&memory, REGION, 1, 2, &gates)?;
    let storage = crate::effect! {construction;pool:&recipes,on_capacity:std::convert::identity,}?;
    let reference = SynchronizedRef::new(1, &values)?;
    Ok(SyncRefFixture {
        memory,
        _recipes: recipes,
        work,
        cleanup_work,
        frames,
        scopes,
        execution,
        gates,
        values,
        storage,
        reference,
    })
}
#[test]
/// Check that snapshots fence version reuse and a refused update never invokes user code.
fn snapshots_fence_version_reuse_and_refusal_precedes_user_update()
-> Result<(), Box<dyn std::error::Error>> {
    let SyncRefFixture {
        memory,
        _recipes,
        work,
        cleanup_work,
        frames,
        scopes,
        execution,
        gates,
        values,
        storage,
        reference,
    } = prepare_sync_ref_fixture()?;
    let memory = memory.seal();
    let environment = Arc::new(());
    let first = success(drive(
        &crate::effect_ref! {synchronized_read;reference:&reference,storage:&storage,},
        &frames,
        &environment,
    )?)?;
    let calls = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&calls);
    let mapper_calls = Arc::new(AtomicUsize::new(0));
    let mapper = Arc::clone(&mapper_calls);
    let updates = storage.try_clone()?;
    // The capturing mapper remains supported and its owner is regional.
    let (update, allocations) = crate::telemetry::counted_test_allocations(|| {
        crate::effect_ref! {synchronized;reference:&reference,storage:&storage,execution:&execution,
        modify:move|snapshot:PubSubValue<u64>| {
            observed.fetch_add(1,Ordering::Relaxed);
            let next=*snapshot+1;
            crate::effect_sync!{storage:&updates,body:move||(next,next),}
        },on_error:move|error| {
            mapper.fetch_add(1,Ordering::Relaxed);
            match error {
                SemaphoreError::Memory(error) => error,
                SemaphoreError::InvalidInitialPermits
                | SemaphoreError::CapacityExceeded
                | SemaphoreError::RequestExceedsCapacity
                | SemaphoreError::WaiterIdExhausted
                | SemaphoreError::PermitAccountingViolation
                | SemaphoreError::PartitionKeyConsumed
                | SemaphoreError::Closed => MemoryError::Closed,
            }
        },}
    });
    assert_eq!(
        allocations, 0,
        "mutation description allocated a mapper/control owner"
    );
    let (second, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&update, &frames, &environment));
    assert_eq!(allocations, 0);
    assert_eq!(success(second?)?, 2);
    assert_eq!(*first, 1);
    assert_eq!(calls.load(Ordering::Relaxed), 1);
    let (refused, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&update, &frames, &environment));
    assert_eq!(allocations, 0);
    assert!(matches!(refused?, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(
        calls.load(Ordering::Relaxed),
        1,
        "update ran without replacement capacity"
    );
    assert_eq!(
        success(drive(
            &reference.inner.value().admission.available(),
            &frames,
            &environment,
        )?)?,
        1
    );
    drop(first);
    let (third, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&update, &frames, &environment));
    assert_eq!(allocations, 0);
    assert_eq!(success(third?)?, 3);
    assert_eq!(calls.load(Ordering::Relaxed), 2);
    assert_eq!(mapper_calls.load(Ordering::Relaxed), 0);
    let last = success(drive(
        &crate::effect_ref! {synchronized_read;reference:&reference,storage:&storage,},
        &frames,
        &environment,
    )?)?;
    drop(reference);
    drop(values);
    drop(gates);
    drop(memory);
    assert_eq!(*last, 3);
    assert_eq!(scopes.active(), 0);
    assert_eq!(work.active(), 0);
    assert_eq!(cleanup_work.active(), 0);
    Ok(())
}
