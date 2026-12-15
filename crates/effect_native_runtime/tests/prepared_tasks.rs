//! Exercise native parent/child authority together with the physical task owner.

#[path = "../../effect/tests/fixtures/shared/prepared_provider.rs"]
/// Shared prepared-memory and worker-budget fixtures used by these integration tests.
mod fixture;

use effect::prepared_provider::ProviderSettlement;
use effect_native_runtime::NativeTasks;
use fixture::{Diagnostics, NATIVE, REGION, ScalarWork};
use native_async_runtime::RuntimeOwner;
use std::future::ready;

#[test]
/// Verify that native parent drains preheld child while result outlives both.
fn native_parent_drains_preheld_child_while_result_outlives_both() -> Result<(), String> {
    let runtime = RuntimeOwner::new(2, 1).map_err(|error| error.to_string())?;
    let service = runtime.controller(1).map_err(|error| error.to_string())?;
    let memory = fixture::memory().map_err(|error| format!("{error:?}"))?;
    let diagnostics = Diagnostics::prepare(&memory).map_err(|error| format!("{error:?}"))?;
    let mut tasks =
        NativeTasks::prepare::<_, _, _, ScalarWork>(service.handle(), &memory, REGION, 1, NATIVE)
            .map_err(|error| format!("{error:?}"))?;
    let _memory = memory.seal();
    let submitter = tasks.submitter().map_err(|error| format!("{error:?}"))?;
    let accepted = submitter.reserve().map_err(|error| format!("{error:?}"))?;
    assert_eq!(runtime.active(), 1);
    assert!(submitter.reserve().is_err());
    let drained = runtime.stop();
    let receipt = accepted
        .submit(|| diagnostics.budget(ScalarWork), |_| move |_| ready(31))
        .map_err(|error| format!("{error:?}"))?;
    tasks.join();
    runtime.block_on_sync(drained.wait());
    assert_eq!(runtime.active(), 0);
    assert_eq!(submitter.active(), 1);
    drop(runtime);
    let completion = receipt
        .result()
        .ok_or_else(|| "native completion missing".to_owned())?;
    assert!(matches!(
        completion.settlement(),
        Some(ProviderSettlement::Returned(31))
    ));
    drop(completion);
    drop(receipt);
    assert_eq!(submitter.active(), 0);
    assert!(tasks.worker_panics().payloads().is_empty());
    assert_eq!(diagnostics.deliveries(), 0);
    Ok(())
}

#[test]
/// Verify that native submission runs funded effects and observes precancellation.
fn native_submission_runs_funded_effects_and_observes_precancellation() -> Result<(), String> {
    use effect::memory::{MemoryError, RunFrames};
    use effect::{Cancellation, Effect, Exit, HasCancellation};
    use native_async_runtime::Cancellation as NativeCancellation;
    use std::alloc::Layout;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
        mpsc,
    };
    use std::time::Duration;

    /// Test environment exposing the capability exercised by this scenario.
    struct Environment(
        #[doc = "Cancellation token exposed by this integration-test environment."] Cancellation,
    );
    impl HasCancellation for Environment {
        /// Borrow the cancellation token supplied to this test environment.
        fn cancellation(&self) -> &Cancellation {
            &self.0
        }
    }

    let runtime = RuntimeOwner::new(2, 3).map_err(|error| error.to_string())?;
    let memory = fixture::memory().map_err(|error| error.to_string())?;
    let layout = Layout::from_size_align(4096, 8).map_err(|error| error.to_string())?;
    let (recipes, frames) = (|| {
        let recipes = memory.frames(REGION, 2, layout)?;
        let frames = RunFrames::new(
            memory.frames(REGION, 16, layout)?,
            memory.frames(REGION, 4, layout)?,
        )?
        .with_cancellation(&memory, REGION, 3, 1)?;
        Ok::<_, MemoryError>((recipes, frames))
    })()
    .map_err(|error| error.to_string())?;
    let _memory = memory.seal();
    let storage =
        effect::effect! { construction; pool: &recipes, on_capacity: std::convert::identity, }
            .map_err(|error| error.to_string())?;
    let calls = Arc::new(AtomicUsize::new(0));
    let observed = Arc::clone(&calls);
    let program: Effect<u32, MemoryError, Environment> = effect::effect_sync! {
        storage: &storage,
        body: move || {
            observed.fetch_add(1, Ordering::SeqCst);
            31
        },
    };
    let (done, outcomes) = mpsc::channel();
    let handle = runtime.handle();
    let mut held_wait = None;
    for (cancelled, saturated) in [(false, false), (true, false), (false, true)] {
        let token = NativeCancellation::new();
        if cancelled {
            assert!(token.request());
        }
        let environment = Arc::new(Environment(
            frames
                .reserve_cancellation()
                .map_err(|error| error.to_string())?,
        ));
        if saturated {
            held_wait = Some(
                environment
                    .0
                    .reserve_prepared_wait_owned()
                    .map_err(|error| error.to_string())?,
            );
        }
        let done = done.clone();
        effect_native_runtime::submit_effect_with_frames(
            &handle,
            token,
            program.clone(),
            environment,
            frames.try_clone().map_err(|error| error.to_string())?,
            std::convert::identity,
            move |outcome| {
                let _sent = done.send((cancelled, saturated, outcome));
            },
        )
        .map_err(|error| format!("{error:?}"))?;
    }
    let drained = runtime.stop();
    runtime.block_on_sync(drained.wait());
    for _ in 0..3 {
        let (cancelled, saturated, outcome) = outcomes
            .recv_timeout(Duration::from_secs(1))
            .map_err(|error| error.to_string())?;
        assert!(matches!(
            (cancelled, saturated, outcome),
            (false, false, Exit::Success(31))
                | (true, false, Exit::Interrupted)
                | (false, true, Exit::Fail(MemoryError::NoSlot))
        ));
    }
    drop(held_wait);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(frames.usage().work.active, 0);
    assert_eq!(runtime.active(), 0);
    Ok(())
}
