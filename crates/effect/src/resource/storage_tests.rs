//! Lexical production resource composition over caller-selected storage.
use super::*;
use crate::memory::{Bytes, FramePool, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
use crate::{
    EffectConstruction, PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits,
    PreparedScopedExecution,
};
use std::alloc::Layout;
use std::cell::Cell;
use std::pin::pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context as PollContext, Poll, Waker};

#[derive(Debug)]
/// Move-only domain error for checking that cleanup does not require shared error payloads.
struct Error(
    /** Distinct marker for a capacity refusal, primary error, or release error. */ Cell<u8>,
); // Deliberately neither Clone nor Sync.
/// Tags an ordinary storage admission refusal in the fixture.
fn capacity(_: MemoryError) -> Error {
    Error(Cell::new(90))
}
/// Polls the resource program with caller-provided run frames and a bounded progress loop.
fn drive<R: Send + Sync + 'static>(
    program: Effect<usize, Error, R>,
    frames: &RunFrames,
    environment: &Arc<R>,
) -> Exit<usize, Error> {
    let mut future =
        pin!(program.run_with_frames(Arc::clone(environment), frames.try_clone().unwrap()));
    for _ in 0..4096 {
        if let Poll::Ready(outcome) = future
            .as_mut()
            .poll(&mut PollContext::from_waker(Waker::noop()))
        {
            return outcome;
        }
    }
    panic!("resource fixture exceeded cooperative poll bound")
}
/// Builds a resource body and release that record the primary outcome visible to finalization.
fn program<R: Send + Sync + 'static>(
    mode: u8,
    fail_release: bool,
    signal: Option<crate::Cancellation>,
    storage: &EffectConstruction<R, Error>,
    execution: &PreparedScopedExecution<Error>,
    acquired: Arc<AtomicUsize>,
    released: Arc<AtomicUsize>,
    observed: Arc<AtomicUsize>,
) -> Effect<usize, Error, R> {
    let callback_storage = storage.try_clone().unwrap();
    let acquire = crate::effect_sync! {storage:storage,body:move||{acquired.fetch_add(1,Ordering::Relaxed);7usize},};
    let binding = crate::effect_resource! {binding_future;storage:storage,acquire:acquire,
    release:move|value,primary,_,_| {
        released.fetch_add(value,Ordering::Relaxed);
        observed.store(match primary {
            PrimaryOutcomeRef::Succeeded=>1,
            PrimaryOutcomeRef::Failed(error)=>10+usize::from(error.0.get()),
            PrimaryOutcomeRef::Defected(_)=>20,
            PrimaryOutcomeRef::WasInterrupted=>30,
        },Ordering::Relaxed);
        if let Some(signal)=&signal {let _=signal.request();}
        std::future::ready(if fail_release {Exit::Fail(Error(Cell::new(2)))} else {Exit::Success(())})
    },};
    crate::effect_resource! {use;storage:storage,execution:execution,binding:binding,body:move|_resource| {
        if mode==2 {panic!("intentional lexical resource body factory panic");}
        if mode==3 {return crate::effect!{from_exit_once;storage:&callback_storage,exit:Exit::Interrupted,};}
        crate::effect_try_sync!{once;storage:&callback_storage,body:move|| {
            if mode==1 {Err(Error(Cell::new(1)))} else {Ok(42usize)}
        },on_error:std::convert::identity,}
    },}
}

#[test]
/// Checks preflight refusal, cleanup ordering, and the survival of primary outcomes across release failure.
fn selected_lexical_resources_preserve_primary_cleanup_and_cold_admission()
-> Result<(), MemoryError> {
    /// Region selected for the entire lexical resource fixture.
    const REGION: RegionId = RegionId(181);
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
    let recipes: FramePool<'static> = memory.frames(REGION, 48, layout)?;
    let work = memory.frames(REGION, 160, layout)?;
    let cleanup_work = memory.frames(REGION, 48, layout)?;
    let frames = RunFrames::new(work.try_clone()?, cleanup_work.try_clone()?)?
        .with_cancellation(&memory, REGION, 8, 8)?;
    let cancellations = crate::PreparedCancellationPool::prepare(&memory, REGION, 4, 8)?;
    let cancellation_cases = [cancellations.reserve()?, cancellations.reserve()?];
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<Error>::prepare(&memory, REGION, 16, 8)?,
        memory.frames(REGION, 16, PreparedCleanupPool::<Error>::frame_layout())?,
    );
    let scopes = crate::effect_scope! {prepare_pool;memory:&memory,metadata:REGION,scopes:1,
    limits:PreparedScopeLimits{finalizers:1,segments:0},callbacks:memory.frames(REGION,16,layout)?,cleanup:cleanup,}?;
    let execution = crate::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
    let storage = crate::effect! {construction;pool:&recipes,on_capacity:capacity,}?;
    let acquired = Arc::new(AtomicUsize::new(0));
    let released = Arc::new(AtomicUsize::new(0));
    let observed = Arc::new(AtomicUsize::new(0));
    let environment = Arc::new(());
    let _memory = memory.seal();
    let make = |mode, fail| {
        program(
            mode,
            fail,
            None,
            &storage,
            &execution,
            Arc::clone(&acquired),
            Arc::clone(&released),
            Arc::clone(&observed),
        )
    };
    /// Counts how often the exhaustion path converts a refused reservation.
    static REFUSAL_MAPPINGS: AtomicUsize = AtomicUsize::new(0);
    /// Records the refusal mapping and tags its result distinctly.
    fn refusal_mapper(_: MemoryError) -> Error {
        REFUSAL_MAPPINGS.fetch_add(1, Ordering::Relaxed);
        Error(Cell::new(91))
    }
    let mut occupied_recipes = Vec::with_capacity(recipes.capacity());
    while let Ok(frame) = recipes.reserve::<()>() {
        occupied_recipes.push(frame);
    }
    REFUSAL_MAPPINGS.store(0, Ordering::Relaxed);
    let (refusal, allocations) = crate::telemetry::counted_test_allocations(|| {
        crate::effect_fail! {pool:&recipes,error:MemoryError::NoSlot,on_capacity:refusal_mapper,}
    });
    assert_eq!(allocations, 0);
    assert_eq!(REFUSAL_MAPPINGS.load(Ordering::Relaxed), 0);
    assert_eq!(recipes.active(), recipes.capacity());
    let (refusal, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(refusal, &frames, &environment));
    assert_eq!(allocations, 0);
    assert!(matches!(refusal,Exit::Fail(error) if error.0.get()==91));
    assert_eq!(REFUSAL_MAPPINGS.load(Ordering::Relaxed), 1);
    assert_eq!(recipes.active(), recipes.capacity());
    drop(occupied_recipes);

    let refusal_storage = storage.try_clone()?;
    let refused_binding = ResourceBinding {
        acquire: crate::effect_sync! {storage:&storage,body:||7usize,},
        release: Releaser::Refused(MemoryError::Closed, |_| Error(Cell::new(15))),
    };
    let original_refusal = crate::effect_resource! {use;storage:&storage,execution:&execution,binding:refused_binding,
    body:move|_|crate::effect_sync!{storage:&refusal_storage,body:||42usize,},};
    assert!(
        matches!(drive(original_refusal,&frames,&environment),Exit::Fail(error) if error.0.get()==15)
    );
    let acquire_refusal = crate::effect_fail! {pool:&recipes,error:MemoryError::Closed,on_capacity:|_|Error(Cell::new(15)),};
    let refused_binding = crate::effect_resource! {binding_future;storage:&storage,acquire:acquire_refusal,
    release:|():(),_,_,_|std::future::ready(Exit::Success(())),};
    let body_calls = Arc::new(AtomicUsize::new(0));
    let body_observed = Arc::clone(&body_calls);
    let body_storage = storage.try_clone()?;
    let original_refusal = crate::effect_resource! {use;storage:&storage,execution:&execution,binding:refused_binding,
    body:move|_|{body_observed.fetch_add(1,Ordering::Relaxed);crate::effect_sync!{storage:&body_storage,body:||42usize,}},};
    let (original_refusal, allocations) = crate::telemetry::counted_test_allocations(|| {
        drive(original_refusal, &frames, &environment)
    });
    assert_eq!(allocations, 0);
    assert!(matches!(original_refusal,Exit::Fail(error) if error.0.get()==15));
    assert_eq!(acquired.load(Ordering::Relaxed), 0);
    assert_eq!(body_calls.load(Ordering::Relaxed), 0);

    let occupied = scopes.checkout()?;
    let (refused, allocations) =
        crate::telemetry::counted_test_allocations(|| drive(make(0, false), &frames, &environment));
    assert_eq!(allocations, 0, "scope refusal allocated global controls");
    assert!(matches!(refused, Exit::Fail(Error(_))));
    assert_eq!(acquired.load(Ordering::Relaxed), 0);
    drop(occupied);
    let reusable = make(0, false);
    for _ in 0..2 {
        let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
            drive(reusable.clone(), &frames, &environment)
        });
        assert!(matches!(outcome, Exit::Success(42)));
        assert_eq!(
            allocations, 0,
            "reusable lexical binding allocated controls"
        );
    }
    drop(reusable);
    for (mode, fail, expected_primary) in [
        (0, false, 1),
        (1, false, 11),
        (0, true, 1),
        (1, true, 11),
        (2, false, 20),
        (3, false, 30),
    ] {
        let before = acquired.load(Ordering::Relaxed);
        let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
            drive(make(mode, fail), &frames, &environment)
        });
        if mode != 2 {
            assert_eq!(
                allocations, 0,
                "lexical resource mode {mode} allocated global controls"
            );
        }
        match (mode, fail, &outcome) {
            (0, false, Exit::Success(42)) => (),
            (1, false, Exit::Fail(error)) => assert_eq!(error.0.get(), 1),
            (0, true, Exit::FinalizationFailed(details)) => {
                assert!(matches!(details.primary, crate::PrimaryOutcome::Succeeded))
            }
            (1, true, Exit::FinalizationFailed(details)) => assert!(
                matches!(&details.primary,crate::PrimaryOutcome::Failed(error) if error.0.get()==1)
            ),
            (2, false, Exit::Die(_)) | (3, false, Exit::Interrupted) => (),
            _ => panic!("unexpected lexical resource outcome {outcome:?}"),
        }
        if fail {
            assert!(
                matches!(&outcome,Exit::FinalizationFailed(details) if matches!(&details.first,crate::CleanupFailure::ReleaseFailure(error) if error.0.get()==2))
            );
        }
        assert_eq!(acquired.load(Ordering::Relaxed), before + 1);
        assert_eq!(released.load(Ordering::Relaxed), (before + 1) * 7);
        assert_eq!(observed.load(Ordering::Relaxed), expected_primary);
        assert_eq!(scopes.active(), 0);
        assert_eq!(work.active(), 0);
        assert_eq!(cleanup_work.active(), 0);
    }
    /// Fixture environment that exposes the cancellation signaled by release.
    struct CancelEnvironment {
        /// Token shared by the effect run and the release-side test signal.
        cancellation: crate::Cancellation,
    }
    impl crate::HasCancellation for CancelEnvironment {
        /// Returns the token observed by the run interpreter.
        fn cancellation(&self) -> &crate::Cancellation {
            &self.cancellation
        }
    }
    let cancellation_storage = crate::effect! {construction;pool:&recipes,on_capacity:capacity,}?;
    for (signal, fail_release) in cancellation_cases.into_iter().zip([false, true]) {
        let environment = Arc::new(CancelEnvironment {
            cancellation: signal.try_clone()?,
        });
        let before = acquired.load(Ordering::Relaxed);
        let (outcome, allocations) = crate::telemetry::counted_test_allocations(|| {
            let program = program(
                0,
                fail_release,
                Some(signal),
                &cancellation_storage,
                &execution,
                Arc::clone(&acquired),
                Arc::clone(&released),
                Arc::clone(&observed),
            );
            let mut future = pin!(program.run_cancellable_with_frames(
                Arc::clone(&environment),
                frames.try_clone().unwrap()
            ));
            for _ in 0..4096 {
                if let Poll::Ready(outcome) = future
                    .as_mut()
                    .poll(&mut PollContext::from_waker(Waker::noop()))
                {
                    return outcome;
                }
            }
            panic!("cancellation fixture exceeded cooperative poll bound")
        });
        assert_eq!(
            allocations, 0,
            "release-time cancellation allocated controls"
        );
        if fail_release {
            assert!(
                matches!(&outcome,Exit::FinalizationFailed(details)
                if matches!(details.primary,crate::PrimaryOutcome::WasInterrupted)
                && matches!(&details.first,crate::CleanupFailure::ReleaseFailure(error) if error.0.get()==2)
                && details.rest.is_empty()),
                "unexpected cancellation cleanup: {outcome:?}"
            );
        } else {
            assert!(
                matches!(outcome, Exit::Interrupted),
                "unexpected cancellation outcome: {outcome:?}"
            );
        }
        assert_eq!(acquired.load(Ordering::Relaxed), before + 1);
        assert_eq!(released.load(Ordering::Relaxed), (before + 1) * 7);
        assert_eq!(observed.load(Ordering::Relaxed), 1);
        assert_eq!(scopes.active(), 0);
        assert_eq!(work.active(), 0);
        assert_eq!(cleanup_work.active(), 0);
    }
    Ok(())
}
