use super::*;
use crate::internal::destruction::MetadataLock;
use crate::memory::{Bytes, MemoryPlan, Partition, RegionId, RunFrames};
use crate::{
    Cancellation, HasCancellation, PreparedCancellationPool, PreparedCleanupConfig,
    PreparedCleanupPool, PreparedScopeLimits,
};
use std::alloc::Layout;
use std::cell::Cell;
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context, Poll, Waker};

/// Counts source acquisitions in the current fixture.
static ACQUIRED: AtomicUsize = AtomicUsize::new(0);
/// Counts completed source release callbacks.
static RELEASED: AtomicUsize = AtomicUsize::new(0);
/// Counts input items destroyed by the consumer or its owner.
static DROPPED: AtomicUsize = AtomicUsize::new(0);
/// Counts reads suspended on the selected cancellation source.
static WAITING: AtomicUsize = AtomicUsize::new(0);
/// Records the ordering between release and consumer completion.
static ORDER: AtomicUsize = AtomicUsize::new(0);
/// Owned test payload that can move across a thread boundary without sharing or cloning.
struct Item(/** Original payload stored in an unshareable cell. */ Cell<usize>); // Send, deliberately not Sync or Clone.
impl Drop for Item {
    /// Record disposal of this input value.
    fn drop(&mut self) {
        DROPPED.fetch_add(1, Ordering::Relaxed);
    }
}
/// Fixture environment selecting the consumer's cancellation source.
struct Environment {
    /// Token used to interrupt suspended fixture reads.
    cancellation: Cancellation,
}
impl HasCancellation for Environment {
    /// Expose the token observed by the source and consumer.
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}
/// Reset lifecycle and ordering counters before the next scenario.
fn reset() {
    ACQUIRED.store(0, Ordering::Relaxed);
    RELEASED.store(0, Ordering::Relaxed);
    DROPPED.store(0, Ordering::Relaxed);
    WAITING.store(0, Ordering::Relaxed);
    ORDER.store(0, Ordering::Relaxed);
}
/// Create a bounded test source with optional cancellation wait and release refusal.
fn source(
    storage: &EffectConstruction<Environment, MemoryError>,
    cleanup: &PreparedCleanupConfig<MemoryError>,
    count: usize,
    pending: bool,
    release_failure: bool,
) -> Result<Stream<Item, MemoryError, Environment>, MemoryError> {
    let reads = storage.try_clone()?;
    let acquire = crate::effect_sync! { storage: storage, body: || {
        ACQUIRED.fetch_add(1, Ordering::Relaxed); MetadataLock::new(0usize)
    }, };
    Ok(
        crate::stream! { pull_future; storage: storage, cleanup: cleanup, pull: acquire,
            read: move |resource| {
                crate::effect_future! { exit_with_context; storage: &reads, body: move |_, native: NativeContext| {
                    let next = resource.with(|state| {
                        let mut next = state.lock();
                        if *next < count { *next += 1; Some(*next) } else { None }
                    });
                    async move {
                        match next {
                            Err(defect) => Exit::Die(defect),
                            Ok(Some(value)) => Exit::Success(Chunk::One(Item(Cell::new(value)))),
                            Ok(None) if pending => {
                                let waiting = match native.try_cancelled() {
                                    Ok(waiting) => waiting, Err(error) => return Exit::Fail(error),
                                };
                                WAITING.fetch_add(1, Ordering::Relaxed);
                                waiting.await;
                                Exit::Interrupted
                            }
                            Ok(None) => Exit::Success(Chunk::End),
                        }
                    }
                }, }
            },
            release: move |_, _, _, _| {
                RELEASED.fetch_add(1, Ordering::Relaxed);
                std::future::ready(if release_failure { Exit::Fail(MemoryError::Closed) } else { Exit::Success(()) })
            },
        },
    )
}
/// Drive the consumer with preallocated frames and a bounded cooperative polling loop.
fn drive<A: Send + 'static>(
    program: &Effect<A, MemoryError, Environment>,
    frames: &RunFrames,
    environment: &Arc<Environment>,
) -> Result<Exit<A, MemoryError>, Box<dyn std::error::Error>> {
    let mut future =
        pin!(program.run_cancellable_with_frames(Arc::clone(environment), frames.try_clone()?));
    for _ in 0..4096 {
        if let Poll::Ready(outcome) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Ok(outcome);
        }
    }
    Err("consumer fixture exceeded cooperative poll bound".into())
}
struct ConsumerFixture {
    _memory: crate::memory::Memory<'static>,
    work: crate::memory::FramePool<'static>,
    cleanup_work: crate::memory::FramePool<'static>,
    frames: RunFrames,
    cleanup: PreparedCleanupConfig<MemoryError>,
    scopes: crate::PreparedScopePool<MemoryError>,
    execution: crate::PreparedScopedExecution<MemoryError>,
    output: PreparedChunkPool<Item>,
    storage: EffectConstruction<Environment, MemoryError>,
    environment: Arc<Environment>,
}
fn prepare_consumer_fixture() -> Result<ConsumerFixture, Box<dyn std::error::Error>> {
    /// Region reserved for source, output, and cleanup state in this test.
    const REGION: RegionId = RegionId(186);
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
    let layout = Layout::from_size_align(32768, 64).map_err(|_| MemoryError::InvalidLayout)?;
    let recipes = memory.frames(REGION, 64, layout)?;
    let work = memory.frames(REGION, 192, layout)?;
    let cleanup_work = memory.frames(REGION, 48, layout)?;
    let frames = RunFrames::new(work.try_clone()?, cleanup_work.try_clone()?)?
        .with_cancellation(&memory, REGION, 16, 16)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<MemoryError>::prepare(&memory, REGION, 24, 8)?,
        memory.frames(
            REGION,
            24,
            PreparedCleanupPool::<MemoryError>::frame_layout(),
        )?,
    );
    let scopes = crate::effect_scope! { prepare_pool; memory: &memory, metadata: REGION, scopes: 1,
    limits: PreparedScopeLimits { finalizers: 1, segments: 0 }, callbacks: memory.frames(REGION, 16, layout)?, cleanup: cleanup.try_clone()?, }?;
    let execution = crate::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
    let output = PreparedChunkPool::prepare(
        &memory,
        REGION,
        NonZeroUsize::MIN,
        NonZeroUsize::MIN.saturating_add(1),
    )?;
    let storage =
        crate::effect! { construction; pool: &recipes, on_capacity: std::convert::identity, }?;
    let cancellations = PreparedCancellationPool::prepare(&memory, REGION, 1, 16)?;
    let environment = Arc::new(Environment {
        cancellation: cancellations.reserve()?,
    });
    let sealed = memory.seal();
    Ok(ConsumerFixture {
        _memory: sealed,
        work,
        cleanup_work,
        frames,
        cleanup,
        scopes,
        execution,
        output,
        storage,
        environment,
    })
}
fn check_bounded_collections(f: &ConsumerFixture) -> Result<(), Box<dyn std::error::Error>> {
    for (count, limit, succeeds) in [(0, 0, true), (1, 0, false), (1, 1, true), (2, 1, false)] {
        reset();
        let stream = source(&f.storage, &f.cleanup, count, false, false)?;
        let program = crate::stream! { collect; stream: &stream, storage: &f.storage, execution: &f.execution, output: &f.output, limit: Some(limit), };
        let (outcome, allocations) =
            crate::telemetry::counted_test_allocations(|| drive(&program, &f.frames, &f.environment));
        let outcome = outcome?;
        assert_eq!(allocations, 0);
        if succeeds {
            let Exit::Success(values) = outcome else {
                return Err("bounded collection did not succeed".into());
            };
            assert_eq!(values.len(), count);
            drop(values);
        } else {
            assert!(
                matches!(outcome, Exit::Die(defect) if defect.kind() == crate::DefectKind::Library(LibraryDefect::StreamCollectionLimitExceeded))
            );
        }
        assert_eq!(DROPPED.load(Ordering::Relaxed), count);
        assert_eq!(RELEASED.load(Ordering::Relaxed), 1);
    }
    Ok(())
}
fn check_cancellation_collection(f: &ConsumerFixture) -> Result<(), Box<dyn std::error::Error>> {
    reset();
    let stream = source(&f.storage, &f.cleanup, 1, true, false)?;
    let program = crate::stream! { collect; stream: &stream, storage: &f.storage, execution: &f.execution, output: &f.output, limit: None, };
    let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
        let mut future = pin!(
            program.run_cancellable_with_frames(Arc::clone(&f.environment), f.frames.try_clone()?)
        );
        for _ in 0..4096 {
            assert!(
                future
                    .as_mut()
                    .poll(&mut Context::from_waker(Waker::noop()))
                    .is_pending()
            );
            if WAITING.load(Ordering::Relaxed) != 0 {
                break;
            }
        }
        assert_eq!(WAITING.load(Ordering::Relaxed), 1);
        assert!(f.environment.cancellation.request());
        for _ in 0..4096 {
            if let Poll::Ready(outcome) = future
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
            {
                return Ok::<_, Box<dyn std::error::Error>>(outcome);
            }
        }
        Err("cancelled collection did not settle".into())
    });
    assert_eq!(allocations, 0);
    assert!(matches!(outcome?, Exit::Interrupted));
    assert_eq!(DROPPED.load(Ordering::Relaxed), 1);
    assert_eq!(RELEASED.load(Ordering::Relaxed), 1);
    drop(f.output.try_checkout()?);
    Ok(())
}
fn check_unbounded_and_for_each(f: &ConsumerFixture) -> Result<(), Box<dyn std::error::Error>> {
    reset();
    let stream = source(&f.storage, &f.cleanup, 3, false, false)?;
    let program = crate::stream! { collect; stream: &stream, storage: &f.storage, execution: &f.execution, output: &f.output, limit: None, };
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, &f.frames, &f.environment));
    assert_eq!(allocations, 0);
    assert!(matches!(outcome?, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(DROPPED.load(Ordering::Relaxed), 3);
    assert_eq!(RELEASED.load(Ordering::Relaxed), 1);
    drop(f.output.try_checkout()?);
    reset();
    let stream = source(&f.storage, &f.cleanup, 2, false, true)?;
    let program = crate::stream! { collect; stream: &stream, storage: &f.storage, execution: &f.execution, output: &f.output, limit: None, };
    let outcome = drive(&program, &f.frames, &f.environment)?;
    assert!(
        matches!(outcome, Exit::FinalizationFailed(details) if matches!(details.primary, crate::PrimaryOutcome::Succeeded) && matches!(&details.first, crate::CleanupFailure::ReleaseFailure(MemoryError::Closed)))
    );
    assert_eq!(DROPPED.load(Ordering::Relaxed), 2);
    drop(f.output.try_checkout()?);
    reset();
    let stream = source(&f.storage, &f.cleanup, 3, false, false)?;
    let selected = f.storage.try_clone()?;
    let program = crate::effect_stream_for_each! { stream: &stream, storage: &f.storage, execution: &f.execution, body: move |item: Item| {
        crate::effect_try_sync! { once; storage: &selected, body: move || {
            let value = item.0.get(); ORDER.store(ORDER.load(Ordering::Relaxed) * 10 + value, Ordering::Relaxed); drop(item);
            if value == 2 { Err(MemoryError::Closed) } else { Ok(()) }
        }, on_error: std::convert::identity, }
    }, };
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, &f.frames, &f.environment));
    assert_eq!(allocations, 0);
    assert!(matches!(outcome?, Exit::Fail(MemoryError::Closed)));
    assert_eq!(ORDER.load(Ordering::Relaxed), 12);
    assert_eq!(DROPPED.load(Ordering::Relaxed), 2);
    assert_eq!(RELEASED.load(Ordering::Relaxed), 1);
    Ok(())
}
#[test]
/// Check storage refusal before open, ownership of results, and cancellation settlement.
fn explicit_consumers_refuse_before_open_retain_owned_output_and_settle_cancellation()
-> Result<(), Box<dyn std::error::Error>> {
    let f = prepare_consumer_fixture()?;
    reset();
    let (pair, allocations) = crate::telemetry::counted_test_allocations(|| {
        let stream = source(&f.storage, &f.cleanup, 2, false, false)?;
        let program = crate::stream! { collect; stream: &stream, storage: &f.storage, execution: &f.execution, output: &f.output, limit: Some(2), };
        Ok::<_, MemoryError>((stream, program))
    });
    let (stream, program) = pair?;
    assert_eq!(allocations, 0);
    assert_eq!(ACQUIRED.load(Ordering::Relaxed), 0);
    let held = f.output.try_checkout()?;
    let (refused, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, &f.frames, &f.environment));
    assert_eq!(allocations, 0);
    assert!(matches!(refused?, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(ACQUIRED.load(Ordering::Relaxed), 0);
    drop(held);
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, &f.frames, &f.environment));
    assert_eq!(allocations, 0);
    let Exit::Success(values) = outcome? else {
        return Err("collection did not succeed".into());
    };
    assert_eq!(
        values.iter().map(|item| item.0.get()).collect::<Vec<_>>(),
        vec![1, 2]
    );
    assert_eq!(RELEASED.load(Ordering::Relaxed), 1);
    assert_eq!(DROPPED.load(Ordering::Relaxed), 0);
    assert!(matches!(f.output.try_checkout(), Err(MemoryError::NoSlot)));
    drop(stream);
    drop(program);
    let mut values = values.into_iter();
    let first = values.next().ok_or("missing first collected item")?;
    assert_eq!(first.0.get(), 1);
    drop(first);
    drop(values);
    assert_eq!(DROPPED.load(Ordering::Relaxed), 2);
    drop(f.output.try_checkout()?);
    check_bounded_collections(&f)?;
    check_unbounded_and_for_each(&f)?;
    check_cancellation_collection(&f)?;
    assert_eq!(f.scopes.active(), 0);
    assert_eq!(f.work.active(), 0);
    assert_eq!(f.cleanup_work.active(), 0);
    Ok(())
}
