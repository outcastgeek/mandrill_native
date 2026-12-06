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
) -> Exit<A, MemoryError> {
    let mut future = pin!(
        program.run_cancellable_with_frames(Arc::clone(environment), frames.try_clone().unwrap())
    );
    for _ in 0..4096 {
        if let Poll::Ready(outcome) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return outcome;
        }
    }
    panic!("consumer fixture exceeded cooperative poll bound")
}
#[test]
/// Check storage refusal before open, ownership of results, and cancellation settlement.
fn explicit_consumers_refuse_before_open_retain_owned_output_and_settle_cancellation()
-> Result<(), MemoryError> {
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
    let _memory = memory.seal();
    reset();
    let ((stream, program), allocations) = crate::telemetry::counted_test_allocations(|| {
        let stream = source(&storage, &cleanup, 2, false, false).unwrap();
        let program = crate::stream! { collect; stream: &stream, storage: &storage, execution: &execution, output: &output, limit: Some(2), };
        (stream, program)
    });
    assert_eq!(allocations, 0);
    assert_eq!(ACQUIRED.load(Ordering::Relaxed), 0);
    let held = output.try_checkout()?;
    let (refused, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, &frames, &environment));
    assert_eq!(allocations, 0);
    assert!(matches!(refused, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(ACQUIRED.load(Ordering::Relaxed), 0);
    drop(held);
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, &frames, &environment));
    assert_eq!(allocations, 0);
    let Exit::Success(values) = outcome else {
        panic!("collection did not succeed");
    };
    assert_eq!(
        values.iter().map(|item| item.0.get()).collect::<Vec<_>>(),
        vec![1, 2]
    );
    assert_eq!(RELEASED.load(Ordering::Relaxed), 1);
    assert_eq!(DROPPED.load(Ordering::Relaxed), 0);
    assert!(matches!(output.try_checkout(), Err(MemoryError::NoSlot)));
    drop(stream);
    drop(program);
    let mut values = values.into_iter();
    let first = values.next().unwrap();
    assert_eq!(first.0.get(), 1);
    drop(first);
    drop(values);
    assert_eq!(DROPPED.load(Ordering::Relaxed), 2);
    drop(output.try_checkout()?);
    for (count, limit, succeeds) in [(0, 0, true), (1, 0, false), (1, 1, true), (2, 1, false)] {
        reset();
        let stream = source(&storage, &cleanup, count, false, false)?;
        let program = crate::stream! { collect; stream: &stream, storage: &storage, execution: &execution, output: &output, limit: Some(limit), };
        let (outcome, allocations) =
            crate::telemetry::counted_test_allocations(|| drive(&program, &frames, &environment));
        assert_eq!(allocations, 0);
        if succeeds {
            let Exit::Success(values) = outcome else {
                panic!("bounded collection did not succeed");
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
    reset();
    let stream = source(&storage, &cleanup, 3, false, false)?;
    let program = crate::stream! { collect; stream: &stream, storage: &storage, execution: &execution, output: &output, limit: None, };
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, &frames, &environment));
    assert_eq!(allocations, 0);
    assert!(matches!(outcome, Exit::Fail(MemoryError::NoSlot)));
    assert_eq!(DROPPED.load(Ordering::Relaxed), 3);
    assert_eq!(RELEASED.load(Ordering::Relaxed), 1);
    drop(output.try_checkout()?);
    reset();
    let stream = source(&storage, &cleanup, 2, false, true)?;
    let program = crate::stream! { collect; stream: &stream, storage: &storage, execution: &execution, output: &output, limit: None, };
    let outcome = drive(&program, &frames, &environment);
    assert!(
        matches!(outcome, Exit::FinalizationFailed(details) if matches!(details.primary, crate::PrimaryOutcome::Succeeded) && matches!(&details.first, crate::CleanupFailure::ReleaseFailure(MemoryError::Closed)))
    );
    assert_eq!(DROPPED.load(Ordering::Relaxed), 2);
    drop(output.try_checkout()?);
    reset();
    let stream = source(&storage, &cleanup, 3, false, false)?;
    let selected = storage.try_clone()?;
    let program = crate::effect_stream_for_each! { stream: &stream, storage: &storage, execution: &execution, body: move |item: Item| {
        crate::effect_try_sync! { once; storage: &selected, body: move || {
            let value = item.0.get(); ORDER.store(ORDER.load(Ordering::Relaxed) * 10 + value, Ordering::Relaxed); drop(item);
            if value == 2 { Err(MemoryError::Closed) } else { Ok(()) }
        }, on_error: std::convert::identity, }
    }, };
    let (outcome, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(&program, &frames, &environment));
    assert_eq!(allocations, 0);
    assert!(matches!(outcome, Exit::Fail(MemoryError::Closed)));
    assert_eq!(ORDER.load(Ordering::Relaxed), 12);
    assert_eq!(DROPPED.load(Ordering::Relaxed), 2);
    assert_eq!(RELEASED.load(Ordering::Relaxed), 1);
    reset();
    let stream = source(&storage, &cleanup, 1, true, false)?;
    let program = crate::stream! { collect; stream: &stream, storage: &storage, execution: &execution, output: &output, limit: None, };
    let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
        let mut future = pin!(
            program
                .run_cancellable_with_frames(Arc::clone(&environment), frames.try_clone().unwrap())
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
        assert!(environment.cancellation.request());
        for _ in 0..4096 {
            if let Poll::Ready(outcome) = future
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
            {
                return outcome;
            }
        }
        panic!("cancelled collection did not settle")
    });
    assert_eq!(allocations, 0);
    assert!(matches!(outcome, Exit::Interrupted));
    assert_eq!(DROPPED.load(Ordering::Relaxed), 1);
    assert_eq!(RELEASED.load(Ordering::Relaxed), 1);
    drop(output.try_checkout()?);
    assert_eq!(scopes.active(), 0);
    assert_eq!(work.active(), 0);
    assert_eq!(cleanup_work.active(), 0);
    Ok(())
}
