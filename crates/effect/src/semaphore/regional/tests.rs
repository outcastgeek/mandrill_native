#![cfg(test)]

use super::*;
use crate::memory::{MemoryPlan, Partition, RunFrames};
use crate::telemetry::counted_test_allocations;
use std::alloc::Layout;
use std::future::Future;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::task::{Context, Poll, Wake, Waker};
/// Region supplying all physical state for this fixture.
const REGION: RegionId = RegionId(0);
/// Prepare the region used to store semaphore instances and their run frames.
fn backing() -> Result<PreparedMemory<'static>, MemoryError> {
    let total = Bytes::new(4 * 1024 * 1024);
    MemoryPlan::new(
        total,
        &[Partition {
            id: REGION,
            capacity: total,
        }],
    )?
    .metadata(REGION)?
    .alignment(64)?
    .prepare()
}
/// Build a prepared frame set for driving one test operation.
fn frames(
    memory: &PreparedMemory<'static>,
) -> Result<(FramePool<'static>, RunFrames), MemoryError> {
    let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
    Ok((
        memory.frames(REGION, 64, layout)?,
        RunFrames::new(
            memory.frames(REGION, 128, layout)?,
            memory.frames(REGION, 64, layout)?,
        )?
        .with_cancellation(memory, REGION, 8, 8)?,
    ))
}
/// Drive a semaphore operation and fail if it remains pending.
fn ready<A: Send + 'static, R: Send + Sync + 'static>(
    program: &Effect<A, SemaphoreError, R>,
    frames: &RunFrames,
    env: &Arc<R>,
) -> Result<A, SemaphoreError> {
    let future = program.run_with_frames(
        Arc::clone(env),
        frames.try_clone().map_err(SemaphoreError::Memory)?,
    );
    let mut future = pin!(future);
    for _ in 0..128 {
        match future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            Poll::Ready(Exit::Success(value)) => return Ok(value),
            Poll::Ready(Exit::Fail(error)) => return Err(error),
            Poll::Ready(Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
                return Err(SemaphoreError::PermitAccountingViolation);
            }
            Poll::Pending => {}
        }
    }
    Err(SemaphoreError::Memory(MemoryError::Busy))
}
#[test]
/// Check that provisioning and recycling the descriptor, handle, and permit needs no global allocation.
fn cold_descriptor_handle_permit_release_and_reuse_allocate_nothing()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let env = Arc::new(());
    let (descriptor, allocations) = counted_test_allocations(|| {
        SemaphoreMemory::prepare(
            &memory,
            REGION,
            NonZeroUsize::MIN.saturating_add(1),
            2,
            1,
            &recipes,
        )
    });
    let descriptor = descriptor?;
    assert_eq!(allocations, 0);
    let _sealed = memory.seal();
    let (result, allocations) = counted_test_allocations(|| {
        let semaphore = Semaphore::new_with_memory(2, &descriptor)?;
        let alias = semaphore.try_clone().map_err(SemaphoreError::Memory)?;
        let mut permit = ready(
            &semaphore.try_acquire(NonZeroUsize::MIN.saturating_add(1)),
            &frames,
            &env,
        )?
        .ok_or(SemaphoreError::PermitAccountingViolation)?;
        drop((semaphore, alias));
        assert!(matches!(
            Semaphore::new_with_memory(0, &descriptor),
            Err(SemaphoreError::Memory(MemoryError::NoSlot))
        ));
        assert!(permit.release_now()?);
        assert!(!permit.release_now()?);
        drop(permit);
        let fresh = Semaphore::new_with_memory(0, &descriptor)?;
        assert_eq!(ready(&fresh.available(), &frames, &env)?, 0);
        ready(
            &fresh.add_permits(NonZeroUsize::MIN.saturating_add(1)),
            &frames,
            &env,
        )?;
        assert_eq!(
            ready(&fresh.add_permits(NonZeroUsize::MIN), &frames, &env),
            Err(SemaphoreError::CapacityExceeded)
        );
        assert_eq!(ready(&fresh.available(), &frames, &env)?, 2);
        drop(fresh);
        Ok::<_, SemaphoreError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}
/// Test environment exposing the cancellation token for a semaphore acquisition.
struct Environment {
    /// Token requested by the test waker during a grant race.
    cancellation: crate::Cancellation,
}
impl crate::HasCancellation for Environment {
    /// Expose the token used to interrupt the current operation.
    fn cancellation(&self) -> &crate::Cancellation {
        &self.cancellation
    }
}
/// Waker that can request cancellation when a grant is delivered.
struct CancelOnWake {
    /// Gate that enables a request when the test reaches the intended interleaving.
    armed: AtomicBool,
    /// Cancellation source requested when armed.
    cancellation: crate::Cancellation,
}
impl Wake for CancelOnWake {
    /// Forward an owned wake through the same armed-request path.
    fn wake(self: Arc<Self>) {
        self.wake_by_ref();
    }
    /// Request cancellation when the test has armed this waker.
    fn wake_by_ref(self: &Arc<Self>) {
        if self.armed.load(Ordering::Acquire) {
            let _ = self.cancellation.request();
        }
    }
}
/// Capture the stage and observation that prevented a grant-race check from completing.
enum RaceStage {
    /// Unexpected semaphore operation failure.
    Failure(
        /** Stage that produced the failure. */ &'static str,
        /** Typed failure returned by the semaphore. */ SemaphoreError,
    ),
    /// Acquisition settled with a terminal outcome different from the expected one.
    UnexpectedExit(
        /** Stage at which acquisition settled. */ &'static str,
        /** Actual terminal outcome, including any returned permit. */
        Box<Exit<SemaphorePermit, SemaphoreError>>,
    ),
    /// Follower remained pending after the refund should have made permits available.
    FollowerPending,
    /// First acquisition did not settle after its grant and cancellation were delivered.
    FirstPending,
    /// Available permit count differed from the expected refunded state.
    Available(/** Observed available permit count. */ usize),
}
impl std::fmt::Debug for RaceStage {
    /// Render the failed stage and preserve the unexpected result in diagnostics.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Failure(stage, error) => formatter.debug_tuple(stage).field(error).finish(),
            Self::UnexpectedExit(stage, exit) => match exit.as_ref() {
                Exit::Success(permit) => formatter
                    .debug_tuple(stage)
                    .field(&"Success")
                    .field(&permit.count)
                    .finish(),
                Exit::Fail(error) => formatter.debug_tuple(stage).field(error).finish(),
                Exit::Die(defect) => formatter.debug_tuple(stage).field(defect).finish(),
                Exit::Interrupted => formatter.debug_tuple(stage).field(&"Interrupted").finish(),
                Exit::FinalizationFailed(failure) => {
                    formatter.debug_tuple(stage).field(failure).finish()
                }
            },
            Self::FollowerPending => {
                formatter.write_str("follower still pending after cancellation refund")
            }
            Self::FirstPending => {
                formatter.write_str("first run did not settle after cancellation")
            }
            Self::Available(value) => formatter
                .debug_tuple("available after follower release")
                .field(value)
                .finish(),
        }
    }
}
fn exercise_fifo_grant_cancellation(
    program: &Effect<SemaphorePermit, SemaphoreError, Environment>,
    handle: &RegionalHandle,
    held: PreparedSemaphorePermit,
    wake: &CancelOnWake,
    waker: &Waker,
    environment: &Arc<Environment>,
    frames: &RunFrames,
) -> Result<(), RaceStage> {
    let future = program.run_cancellable_with_frames(
        Arc::clone(environment),
        frames
            .try_clone()
            .map_err(|error| RaceStage::Failure("run frame aliases", SemaphoreError::Memory(error)))?,
    );
    let mut future = pin!(future);
    for _ in 0..32 {
        if let Poll::Ready(exit) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Err(RaceStage::UnexpectedExit("before release", Box::new(exit)));
        }
    }
    let follower = handle
        .owner
        .acquire(NonZeroUsize::MIN)
        .map_err(|failure| RaceStage::Failure("follower admission", error(&failure)))?;
    let mut follower = pin!(follower);
    assert!(
        follower
            .as_mut()
            .poll(&mut Context::from_waker(waker))
            .is_pending()
    );
    drop(held);
    assert!(
        follower
            .as_mut()
            .poll(&mut Context::from_waker(waker))
            .is_pending(),
        "follower bypassed the earlier FIFO request"
    );
    wake.armed.store(true, Ordering::Release);
    let mut interrupted = false;
    for _ in 0..128 {
        match future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            Poll::Ready(Exit::Interrupted) => {
                interrupted = true;
                break;
            }
            Poll::Ready(exit) => {
                return Err(RaceStage::UnexpectedExit(
                    "after grant notification",
                    Box::new(exit),
                ));
            }
            Poll::Pending => {}
        }
    }
    if !interrupted {
        return Err(RaceStage::FirstPending);
    }
    let follower = match follower
        .as_mut()
        .poll(&mut Context::from_waker(Waker::noop()))
    {
        Poll::Ready(Ok(permit)) => permit,
        Poll::Ready(Err(error)) => return Err(RaceStage::Failure("follower poll", error)),
        Poll::Pending => return Err(RaceStage::FollowerPending),
    };
    drop(follower);
    let available = handle.owner.available_now();
    if available != 1 {
        return Err(RaceStage::Available(available));
    }
    Ok(())
}

#[test]
/// Race a FIFO grant against cancellation and check exactly one refund while the future retains its instance.
fn fifo_grant_cancellation_refunds_once_and_future_retains_instance()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let descriptor = SemaphoreMemory::prepare(&memory, REGION, NonZeroUsize::MIN, 2, 1, &recipes)?;
    let cancellation =
        crate::PreparedCancellationPool::prepare(&memory, REGION, 1, 8)?.reserve()?;
    let wake = Arc::new(CancelOnWake {
        armed: AtomicBool::new(false),
        cancellation: cancellation.try_clone()?,
    });
    let waker = Waker::from(Arc::clone(&wake));
    let environment = Arc::new(Environment { cancellation });
    let semaphore = Semaphore::new_with_memory(1, &descriptor)?;
    let handle = match &semaphore.backend {
        Backend::Regional(handle) => handle.try_clone()?,
        Backend::Ordinary(_) => {
            return Err("regional constructor selected ordinary controls".into());
        }
    };
    let held = handle
        .owner
        .try_acquire_now(NonZeroUsize::MIN)
        .map_err(|failure| error(&failure))?
        .ok_or(SemaphoreError::PermitAccountingViolation)?;
    let program: Effect<SemaphorePermit, SemaphoreError, Environment> =
        crate::effect_permit! { acquire; semaphore: &semaphore, count: NonZeroUsize::MIN, };
    let _sealed = memory.seal();
    let (result, allocations) = counted_test_allocations(|| {
        exercise_fifo_grant_cancellation(
            &program,
            &handle,
            held,
            &wake,
            &waker,
            &environment,
            &frames,
        )
    });
    result.map_err(|stage| format!("FIFO race stage: {stage:?}"))?;
    assert_eq!(allocations, 0);
    // A never-polled concrete future retains its recipe's instance too.
    let pending =
        program.run_cancellable_with_frames(Arc::clone(&environment), frames.try_clone()?);
    drop((semaphore, handle, program));
    assert!(matches!(
        Semaphore::new_with_memory(0, &descriptor),
        Err(SemaphoreError::Memory(MemoryError::NoSlot))
    ));
    drop(pending);
    let fresh = Semaphore::new_with_memory(0, &descriptor)?;
    assert_eq!(
        ready(&fresh.available(), &frames, &Arc::new(()))
            .map_err(|error| format!("fresh instance read: {error:?}"))?,
        0
    );
    Ok(())
}
#[test]
/// Check that additions cannot exceed the issued maximum and a permit refunds once.
fn maximum_issued_count_rejects_add_and_release_returns_once()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let capacity = NonZeroUsize::new(usize::MAX).ok_or(MemoryError::InvalidLayout)?;
    let descriptor = SemaphoreMemory::prepare(&memory, REGION, capacity, 1, 1, &recipes)?;
    let semaphore = Semaphore::new_with_memory(usize::MAX, &descriptor)?;
    let env = Arc::new(());
    let _sealed = memory.seal();
    let mut permit = ready(&semaphore.try_acquire(NonZeroUsize::MIN), &frames, &env)?
        .ok_or(SemaphoreError::PermitAccountingViolation)?;
    assert_eq!(
        ready(&semaphore.add_permits(NonZeroUsize::MIN), &frames, &env),
        Err(SemaphoreError::CapacityExceeded)
    );
    assert!(permit.release_now()?);
    assert!(!permit.release_now()?);
    assert_eq!(ready(&semaphore.available(), &frames, &env)?, usize::MAX);
    Ok(())
}

#[test]
/// Verify cleanup admission refusal preserves permits before close invalidates escaped aliases.
fn scoped_cleanup_refusal_preserves_permits_then_close_invalidates_aliases_once()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let descriptor = SemaphoreMemory::prepare(&memory, REGION, NonZeroUsize::MIN, 1, 1, &recipes)?;
    let semaphore = Semaphore::new_with_memory(1, &descriptor)?;
    let construction =
        crate::effect! {construction;pool:&recipes,on_capacity:SemaphoreError::Memory,}?;
    let cleanup = crate::PreparedCleanupConfig::new(
        crate::PreparedCleanupPool::<SemaphoreError>::prepare(&memory, REGION, 8, 1)?,
        memory.frames(
            REGION,
            16,
            crate::PreparedCleanupPool::<SemaphoreError>::frame_layout(),
        )?,
    );
    let owner = crate::effect_scope! {prepare;memory:&memory,metadata:REGION,limits:crate::PreparedScopeLimits {
        finalizers: 1,
        segments: 0,
    },callbacks:memory.frames(REGION, 32, Layout::from_size_align(4096, 64)?)?,cleanup:cleanup.try_clone()?,}?;
    let scope = crate::effect_scope! {from_prepared;scope:owner.handle()?,storage:&construction,}?;
    let held = (0..8)
        .map(|_| cleanup.reserve_failures())
        .collect::<Result<Vec<_>, _>>()?;
    let environment = Arc::new(());
    let _sealed = memory.seal();
    let (result, allocations) = counted_test_allocations(|| {
        let refused = ready(
            &semaphore.acquire_scoped(&scope, &construction, &cleanup, NonZeroUsize::MIN),
            &frames,
            &environment,
        );
        assert!(matches!(
            refused,
            Err(SemaphoreError::Memory(MemoryError::NoSlot))
        ));
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 1);
        drop(held);
        let resource = ready(
            &semaphore.acquire_scoped(&scope, &construction, &cleanup, NonZeroUsize::MIN),
            &frames,
            &environment,
        )?;
        let alias = resource.try_clone().map_err(SemaphoreError::Memory)?;
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 0);
        assert!(matches!(
            ready(&scope.close(), &frames, &environment)?,
            crate::ScopeCloseStatus::Clean
        ));
        assert!(resource.with(|_| ()).is_err());
        assert!(alias.with(|_| ()).is_err());
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 1);
        assert!(matches!(
            ready(&scope.close(), &frames, &environment)?,
            crate::ScopeCloseStatus::Clean
        ));
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 1);
        drop((resource, alias));
        Ok::<_, SemaphoreError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

#[test]
/// Cancel a scoped waiter and confirm its registration capacity is reusable on retry.
fn cancelling_scoped_wait_returns_registration_capacity_before_retry()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let descriptor = SemaphoreMemory::prepare(&memory, REGION, NonZeroUsize::MIN, 1, 1, &recipes)?;
    let semaphore = Semaphore::new_with_memory(0, &descriptor)?;
    let handle = match &semaphore.backend {
        Backend::Regional(handle) => handle.try_clone()?,
        Backend::Ordinary(_) => {
            return Err("regional constructor selected ordinary controls".into());
        }
    };
    let construction =
        crate::effect! {construction;pool:&recipes,on_capacity:SemaphoreError::Memory,}?;
    let cleanup = crate::PreparedCleanupConfig::new(
        crate::PreparedCleanupPool::<SemaphoreError>::prepare(&memory, REGION, 8, 1)?,
        memory.frames(
            REGION,
            16,
            crate::PreparedCleanupPool::<SemaphoreError>::frame_layout(),
        )?,
    );
    let owner = crate::effect_scope! {prepare;memory:&memory,metadata:REGION,limits:crate::PreparedScopeLimits {
        finalizers: 1,
        segments: 0,
    },callbacks:memory.frames(REGION, 32, Layout::from_size_align(4096, 64)?)?,cleanup:cleanup.try_clone()?,}?;
    let scope = crate::effect_scope! {from_prepared;scope:owner.handle()?,storage:&construction,}?;
    let cancellations = crate::PreparedCancellationPool::prepare(&memory, REGION, 1, 8)?;
    let environment = Arc::new(Environment {
        cancellation: cancellations.reserve()?,
    });
    // Verify the actual sampled token owns prepared listener capacity; no
    // request or event notification is performed before the allocation sample.
    drop(environment.cancellation.reserve_prepared_wait_owned()?);
    let _sealed = memory.seal();
    let (result, allocations) = counted_test_allocations(|| {
        {
            let program =
                semaphore.acquire_scoped(&scope, &construction, &cleanup, NonZeroUsize::MIN);
            let mut pending = pin!(program.run_cancellable_with_frames(
                Arc::clone(&environment),
                frames.try_clone().map_err(SemaphoreError::Memory)?,
            ));
            for _ in 0..32 {
                assert!(
                    pending
                        .as_mut()
                        .poll(&mut Context::from_waker(Waker::noop()))
                        .is_pending()
                );
            }
            // The one real engine waiter is occupied: cancellation is being
            // requested during acquisition, rather than before it starts.
            assert!(matches!(
                handle.owner.acquire(NonZeroUsize::MIN),
                Err(PreparedSemaphoreError::Memory(MemoryError::NoSlot))
            ));
            assert!(environment.cancellation.request());
            let mut interrupted = false;
            for _ in 0..128 {
                if let Poll::Ready(outcome) = pending
                    .as_mut()
                    .poll(&mut Context::from_waker(Waker::noop()))
                {
                    assert!(matches!(outcome, Exit::Interrupted));
                    interrupted = true;
                    break;
                }
            }
            assert!(interrupted);
        }
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 0);
        ready(
            &semaphore.add_permits(NonZeroUsize::MIN),
            &frames,
            &environment,
        )?;
        // This independent run has its own prepared cancellation context. The
        // same one-entry scope proves the cancelled preflight was returned.
        let resource = ready(
            &semaphore.acquire_scoped(&scope, &construction, &cleanup, NonZeroUsize::MIN),
            &frames,
            &environment,
        )?;
        let alias = resource.try_clone().map_err(SemaphoreError::Memory)?;
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 0);
        assert!(matches!(
            ready(&scope.close(), &frames, &environment)?,
            crate::ScopeCloseStatus::Clean
        ));
        assert!(alias.with(|_| ()).is_err());
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 1);
        drop((resource, alias));
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 1);
        Ok::<_, SemaphoreError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

#[test]
/// Race scope close with acquisition and verify a late permit releases exactly once.
fn scope_close_racing_pending_acquisition_releases_late_permit_once()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let descriptor = SemaphoreMemory::prepare(&memory, REGION, NonZeroUsize::MIN, 1, 1, &recipes)?;
    let semaphore = Semaphore::new_with_memory(0, &descriptor)?;
    let handle = match &semaphore.backend {
        Backend::Regional(handle) => handle.try_clone()?,
        Backend::Ordinary(_) => {
            return Err("regional constructor selected ordinary controls".into());
        }
    };
    let construction =
        crate::effect! {construction;pool:&recipes,on_capacity:SemaphoreError::Memory,}?;
    let cleanup = crate::PreparedCleanupConfig::new(
        crate::PreparedCleanupPool::<SemaphoreError>::prepare(&memory, REGION, 8, 1)?,
        memory.frames(
            REGION,
            16,
            crate::PreparedCleanupPool::<SemaphoreError>::frame_layout(),
        )?,
    );
    let owner = crate::effect_scope! {prepare;memory:&memory,metadata:REGION,limits:crate::PreparedScopeLimits {
        finalizers: 1,
        segments: 0,
    },callbacks:memory.frames(REGION, 32, Layout::from_size_align(4096, 64)?)?,cleanup:cleanup.try_clone()?,}?;
    let scope = crate::effect_scope! {from_prepared;scope:owner.handle()?,storage:&construction,}?;
    let environment = Arc::new(());
    let _sealed = memory.seal();
    let (result, allocations) = counted_test_allocations(|| {
        {
            let program =
                semaphore.acquire_scoped(&scope, &construction, &cleanup, NonZeroUsize::MIN);
            let mut pending = pin!(program.run_with_frames(
                Arc::clone(&environment),
                frames.try_clone().map_err(SemaphoreError::Memory)?,
            ));
            for _ in 0..32 {
                assert!(
                    pending
                        .as_mut()
                        .poll(&mut Context::from_waker(Waker::noop()))
                        .is_pending()
                );
            }
            assert!(matches!(
                handle.owner.acquire(NonZeroUsize::MIN),
                Err(PreparedSemaphoreError::Memory(MemoryError::NoSlot))
            ));
            assert!(matches!(
                ready(&scope.close(), &frames, &environment)?,
                crate::ScopeCloseStatus::Clean
            ));
            ready(
                &semaphore.add_permits(NonZeroUsize::MIN),
                &frames,
                &environment,
            )?;
            let mut rejected = false;
            for _ in 0..128 {
                if let Poll::Ready(outcome) = pending
                    .as_mut()
                    .poll(&mut Context::from_waker(Waker::noop()))
                {
                    assert!(
                        matches!(outcome, Exit::Die(defect) if defect == crate::Defect::from(crate::LibraryDefect::ScopeRegistrationClosed))
                    );
                    rejected = true;
                    break;
                }
            }
            assert!(rejected);
        }
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 1);
        assert!(matches!(
            ready(&scope.close(), &frames, &environment)?,
            crate::ScopeCloseStatus::Clean
        ));
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 1);
        Ok::<_, SemaphoreError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}

#[test]
/// Keep ordinary release-accounting failure typed while invalidating escaped scoped aliases.
fn ordinary_scoped_release_accounting_error_remains_typed_and_invalidates_aliases()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let construction =
        crate::effect! {construction;pool:&recipes,on_capacity:SemaphoreError::Memory,}?;
    let cleanup = crate::PreparedCleanupConfig::new(
        crate::PreparedCleanupPool::<SemaphoreError>::prepare(&memory, REGION, 8, 1)?,
        memory.frames(
            REGION,
            16,
            crate::PreparedCleanupPool::<SemaphoreError>::frame_layout(),
        )?,
    );
    let owner = crate::effect_scope! {prepare;memory:&memory,metadata:REGION,limits:crate::PreparedScopeLimits {
        finalizers: 1,
        segments: 0,
    },callbacks:memory.frames(REGION, 32, Layout::from_size_align(4096, 64)?)?,cleanup:cleanup.try_clone()?,}?;
    let prepared = owner.handle()?;
    let scope =
        crate::effect_scope! {from_prepared;scope:prepared.try_clone()?,storage:&construction,}?;
    // Keep the ordinary engine as a behavioral control. The only release_now
    // error is an accounting invariant violation; inject that internal fault
    // after a real public scoped acquisition rather than fabricating an Exit.
    let semaphore = Semaphore::full(NonZeroUsize::MIN);
    let environment = Arc::new(());
    let _sealed = memory.seal();
    let resource = ready(
        &semaphore.acquire_scoped(&scope, &construction, &cleanup, NonZeroUsize::MIN),
        &frames,
        &environment,
    )?;
    let alias = resource.try_clone()?;
    let ordinary = match &semaphore.backend {
        Backend::Ordinary(ordinary) => ordinary,
        Backend::Regional(_) => return Err("ordinary control selected regional engine".into()),
    };
    ordinary
        .inner
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .issued = 0;
    assert!(matches!(
        ready(&scope.close(), &frames, &environment)?,
        crate::ScopeCloseStatus::Failed
    ));
    assert!(resource.with(|_| ()).is_err());
    assert!(alias.with(|_| ()).is_err());
    assert_eq!(Arc::strong_count(&ordinary.inner), 1);
    assert!(matches!(
        ready(&scope.close(), &frames, &environment)?,
        crate::ScopeCloseStatus::Failed
    ));
    let outcome = prepared
        .take_unclaimed_closed_outcome()
        .map_err(|error| format!("closed outcome: {error:?}"))?
        .ok_or("missing canonical release failure")?;
    match outcome {
        Exit::FinalizationFailed(failure) => {
            assert!(matches!(failure.primary, crate::PrimaryOutcome::Succeeded));
            assert!(matches!(
                failure.first,
                crate::CleanupFailure::ReleaseFailure(SemaphoreError::PermitAccountingViolation)
            ));
            assert!(failure.rest.is_empty());
        }
        Exit::Success(()) | Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted => {
            return Err("release_now error did not remain in typed cleanup outcome".into());
        }
    }
    drop((resource, alias));
    assert_eq!(Arc::strong_count(&ordinary.inner), 1);
    Ok(())
}

#[test]
/// Verify mapped acquisition dynamically preserves unknown capacity and admits a bounded source.
fn mapped_public_scoped_acquire_preserves_unknown_source_and_accepts_bounded_source()
-> Result<(), Box<dyn std::error::Error>> {
    let memory = backing()?;
    let (recipes, frames) = frames(&memory)?;
    let descriptor = SemaphoreMemory::prepare(&memory, REGION, NonZeroUsize::MIN, 1, 1, &recipes)?;
    let semaphore = Semaphore::new_with_memory(1, &descriptor)?;
    let construction =
        crate::effect! {construction;pool:&recipes,on_capacity:SemaphoreError::Memory,}?;
    let cleanup = crate::PreparedCleanupConfig::new(
        crate::PreparedCleanupPool::<SemaphoreError>::prepare(&memory, REGION, 8, 1)?,
        memory.frames(
            REGION,
            16,
            crate::PreparedCleanupPool::<SemaphoreError>::frame_layout(),
        )?,
    );
    let owner = crate::effect_scope! {prepare;memory:&memory,metadata:REGION,limits:crate::PreparedScopeLimits {
        finalizers: 1,
        segments: 0,
    },callbacks:memory.frames(REGION, 32, Layout::from_size_align(4096, 64)?)?,cleanup:cleanup.try_clone()?,}?;
    let scope = crate::effect_scope! {from_prepared;scope:owner.handle()?,storage:&construction,}?;
    let acquisition_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let release_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let environment = Arc::new(());
    let _sealed = memory.seal();
    let (result, allocations) = counted_test_allocations(|| {
        let calls = Arc::clone(&acquisition_calls);
        // An arbitrary contextual factory retains its unknown cleanup
        // contract. It is not annotated zero merely because this fixture's
        // current branch happens to return a success value.
        let opaque = crate::effect_future! {exit_with_context;storage:&construction,
            body:move |_,_| {
                let calls = Arc::clone(&calls);
                async move {calls.fetch_add(1,Ordering::SeqCst);Exit::Success(7_u8)}
            },
        };
        let releases = Arc::clone(&release_calls);
        let opaque_scoped = crate::effect_scope_acquire! {future;storage:&construction,cleanup:&cleanup,scope:&scope,
            acquire:opaque,release:move |_,_,_,_| {
                releases.fetch_add(1,Ordering::SeqCst);
                std::future::ready(Exit::Success(()))
            },
        };
        let refused = crate::effect_map_error! {storage:&construction,cleanup:&cleanup,program:opaque_scoped,map:std::convert::identity,};
        assert!(matches!(
            ready(&refused, &frames, &environment),
            Err(SemaphoreError::Memory(MemoryError::UnsupportedRunContract))
        ));
        assert_eq!(acquisition_calls.load(Ordering::SeqCst), 0);
        assert_eq!(release_calls.load(Ordering::SeqCst), 0);
        let mapped = crate::effect_map_error! {storage:&construction,cleanup:&cleanup,
            program:semaphore.acquire_scoped(&scope,&construction,&cleanup,NonZeroUsize::MIN),
            map:std::convert::identity,
        };
        let resource = ready(&mapped, &frames, &environment)?;
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 0);
        assert!(matches!(
            ready(&scope.close(), &frames, &environment)?,
            crate::ScopeCloseStatus::Clean
        ));
        assert!(resource.with(|_| ()).is_err());
        drop(resource);
        assert_eq!(ready(&semaphore.available(), &frames, &environment)?, 1);
        Ok::<_, SemaphoreError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}
