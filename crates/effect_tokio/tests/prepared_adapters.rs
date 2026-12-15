//! Actual Tokio reactor, physical wait ownership, and fixed-worker task settlement.

#[path = "../../effect/tests/fixtures/shared/prepared_provider.rs"]
/// Shared prepared-memory and worker-budget fixtures used by these integration tests.
mod fixture;

use effect::memory::{MemoryError, RunFrames};
use effect::prepared_provider::{ProviderRefusal, ProviderSettlement};
use effect::{Clock, ClockError, Effect, Exit, HasClock, PreparedCancellationPool};
use effect_tokio::{PreparedTokioClockError, RuntimeOwner, TokioBlocking, TokioClock, TokioTasks};
use fixture::{Diagnostics, NATIVE, REGION, ScalarWork};
use std::alloc::Layout;
use std::future::{Future, poll_fn};
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::task::Poll;
use std::time::Duration;

/// Fallible integration-test outcome carrying a diagnostic message.
type TestResult = Result<(), String>;

/// Build the multithreaded, time-enabled Tokio runtime used by the adapter tests.
fn runtime() -> Result<Arc<tokio::runtime::Runtime>, String> {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_time()
        .build()
        .map(Arc::new)
        .map_err(|err| err.to_string())
}

#[test]
/// Verify that native sleep frame refuses and reuses after pending drop.
fn native_sleep_frame_refuses_and_reuses_after_pending_drop() -> TestResult {
    let runtime = runtime()?;
    let memory = fixture::memory().map_err(|error| format!("{error:?}"))?;
    let clock = TokioClock::prepare(runtime.clone(), &memory, REGION, NonZeroUsize::MIN)
        .map_err(|error| format!("{error:?}"))?;
    let _memory = memory.seal();

    let mut pending = clock
        .reserve_sleep(Duration::from_secs(30))
        .map_err(|error| format!("{error:?}"))?;
    let saturation = clock.reserve_sleep(Duration::ZERO);
    assert!(matches!(
        saturation,
        Err(PreparedTokioClockError::Memory(MemoryError::NoSlot))
    ));
    runtime.block_on(poll_fn(|context| {
        use std::future::Future;
        let observed = std::pin::Pin::new(&mut pending).poll(context);
        assert!(observed.is_pending());
        Poll::Ready(())
    }));
    drop(pending);
    let recovered = clock
        .reserve_sleep(Duration::ZERO)
        .map_err(|error| format!("{error:?}"))?;
    runtime
        .block_on(recovered)
        .map_err(|error| format!("{error:?}"))?;
    assert!(clock.reserve_sleep(Duration::ZERO).is_ok());
    Ok(())
}

#[test]
/// Verify that ordinary tokio clock admits before registration and reuses after cancellation.
fn ordinary_tokio_clock_admits_before_registration_and_reuses_after_cancellation() -> TestResult {
    /// Test environment exposing the capability exercised by this scenario.
    struct Environment(
        #[doc = "Native clock capability exposed to the integration-test Effect."] TokioClock,
    );
    impl HasClock for Environment {
        /// Clock capability exposed to the integration-test program.
        type Clock = dyn Clock;
        /// Borrow the test environment’s Tokio clock capability.
        fn clock(&self) -> &Self::Clock {
            &self.0
        }
    }
    let runtime = runtime()?;
    let memory = fixture::memory().map_err(|error| format!("{error:?}"))?;
    let layout = Layout::from_size_align(4096, 8).map_err(|error| error.to_string())?;
    let timer_frames = memory
        .frames(REGION, 1, layout)
        .map_err(|error| format!("{error:?}"))?;
    let recipes = memory
        .frames(REGION, 4, layout)
        .map_err(|error| format!("{error:?}"))?;
    let frames = (|| {
        RunFrames::new(
            memory.frames(REGION, 16, layout)?,
            memory.frames(REGION, 8, layout)?,
        )?
        .with_cancellation(&memory, REGION, 4, 4)
    })()
    .map_err(|error| format!("{error:?}"))?;
    let cancellation = PreparedCancellationPool::prepare(&memory, REGION, 1, 2)
        .and_then(|pool| pool.reserve())
        .map_err(|error| format!("{error:?}"))?;
    let environment = Arc::new(Environment(TokioClock::new(runtime.clone())));
    let clock = environment.clock();
    let _sealed = memory.seal();

    let mut pending = clock
        .sleep(
            Duration::from_secs(30),
            cancellation
                .try_clone()
                .map_err(|error| format!("{error:?}"))?,
            Some(&timer_frames),
        )
        .map_err(|error| format!("{error:?}"))?;
    assert_eq!(timer_frames.active(), 1);
    assert!(matches!(
        clock.sleep(
            Duration::ZERO,
            cancellation
                .try_clone()
                .map_err(|error| format!("{error:?}"))?,
            Some(&timer_frames)
        ),
        Err(MemoryError::NoSlot)
    ));
    runtime.block_on(poll_fn(|context| {
        assert!(std::pin::Pin::new(&mut pending).poll(context).is_pending());
        Poll::Ready(())
    }));
    assert!(cancellation.request());
    assert!(matches!(
        runtime.block_on(pending),
        Err(ClockError::Interrupted)
    ));
    assert_eq!(timer_frames.active(), 0);
    drop(cancellation);

    let storage =
        effect::effect! { construction; pool: &recipes, on_capacity: std::convert::identity, }
            .map_err(|error| format!("{error:?}"))?;
    let program: Effect<(), MemoryError, Environment> =
        effect::effect! { sleep; storage: &storage, duration: Duration::ZERO, };
    assert!(matches!(
        runtime.block_on(program.run_with_frames(environment, frames)),
        Exit::Success(())
    ));
    Ok(())
}

#[test]
/// Verify that dedicated tokio task and blocking workers keep accepted work.
fn dedicated_tokio_task_and_blocking_workers_keep_accepted_work() -> TestResult {
    let runtime = runtime()?;
    let memory = fixture::memory().map_err(|error| format!("{error:?}"))?;
    let diagnostics = Diagnostics::prepare(&memory).map_err(|error| format!("{error:?}"))?;
    let mut tasks =
        TokioTasks::prepare::<_, _, ScalarWork>(runtime.clone(), &memory, REGION, 1, NATIVE)
            .map_err(|error| format!("{error:?}"))?;
    let mut blocking =
        TokioBlocking::prepare::<_, _, ScalarWork>(runtime, &memory, REGION, 1, NATIVE)
            .map_err(|error| format!("{error:?}"))?;
    let _memory = memory.seal();

    let task_submitter = tasks.submitter().map_err(|error| format!("{error:?}"))?;
    let task_slot = task_submitter
        .reserve()
        .map_err(|error| format!("{error:?}"))?;
    assert!(matches!(
        task_submitter.reserve(),
        Err(ProviderRefusal::Memory(MemoryError::NoSlot))
    ));
    tasks.stop();
    let task = task_slot
        .submit(
            || diagnostics.budget(ScalarWork),
            |_, _| async {
                assert!(tokio::runtime::Handle::try_current().is_ok());
                11
            },
        )
        .map_err(|error| format!("{error:?}"))?;
    tasks.join();
    let output = task
        .result()
        .ok_or_else(|| "task completion missing".to_owned())?;
    assert!(matches!(
        output.settlement(),
        Some(ProviderSettlement::Returned(11))
    ));
    drop(output);
    drop(task);
    assert!(matches!(
        task_submitter.reserve(),
        Err(ProviderRefusal::Closed)
    ));

    let blocking_submitter = blocking.submitter().map_err(|error| format!("{error:?}"))?;
    let blocking_slot = blocking_submitter
        .reserve()
        .map_err(|error| format!("{error:?}"))?;
    let operation = blocking_slot
        .submit(
            || diagnostics.budget(ScalarWork),
            |_, cancel| {
                effect::prepared_provider::SynchronousJob::new(
                    |_| {
                        assert!(tokio::runtime::Handle::try_current().is_ok());
                        17
                    },
                    cancel,
                )
            },
        )
        .map_err(|error| format!("{error:?}"))?;
    blocking.join();
    let output = operation
        .result()
        .ok_or_else(|| "blocking completion missing".to_owned())?;
    assert!(matches!(
        output.settlement(),
        Some(ProviderSettlement::Returned(17))
    ));
    drop(output);
    assert!(tasks.worker_panics().payloads().is_empty());
    assert!(blocking.worker_panics().payloads().is_empty());
    assert_eq!(diagnostics.deliveries(), 0);
    Ok(())
}

/// Reserve a caller-owned Tokio runtime directly inside a prepared region frame.
fn regional_runtime(
    memory: &effect::memory::PreparedMemory<'static>,
) -> Result<RuntimeOwner, String> {
    let raw_runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_time()
        .build()
        .map_err(|err| err.to_string())?;
    let runtime_frames = memory
        .frames(REGION, 1, Layout::new::<tokio::runtime::Runtime>())
        .map_err(|error| format!("{error:?}"))?;
    let shared_runtime = runtime_frames
        .reserve::<tokio::runtime::Runtime>()
        .map_err(|error| format!("{error:?}"))?
        .initialize_shared(raw_runtime);
    Ok(RuntimeOwner::from(shared_runtime))
}

#[test]
/// Verify regional `RuntimeOwner` (no `Arc<Runtime>`) and exact `TokioClock::sleep_frame_layout()`.
fn regional_runtime_owner_and_exact_sleep_frame_layout() -> TestResult {
    let memory = fixture::memory().map_err(|error| format!("{error:?}"))?;
    let regional_owner = regional_runtime(&memory)?;
    let timer_frames = memory
        .frames(REGION, 1, TokioClock::sleep_frame_layout())
        .map_err(|error| format!("{error:?}"))?;
    let cancellation = PreparedCancellationPool::prepare(&memory, REGION, 1, 2)
        .and_then(|pool| pool.reserve())
        .map_err(|error| format!("{error:?}"))?;
    let prepared_clock = TokioClock::prepare(
        regional_owner
            .try_clone()
            .map_err(|error| format!("{error:?}"))?,
        &memory,
        REGION,
        NonZeroUsize::MIN,
    )
    .map_err(|error| format!("{error:?}"))?;
    let ordinary_clock = TokioClock::new(
        regional_owner
            .try_clone()
            .map_err(|error| format!("{error:?}"))?,
    );
    let _sealed = memory.seal();

    let sleep = ordinary_clock
        .sleep(
            Duration::ZERO,
            cancellation
                .try_clone()
                .map_err(|error| format!("{error:?}"))?,
            Some(&timer_frames),
        )
        .map_err(|error| format!("{error:?}"))?;
    assert_eq!(timer_frames.active(), 1);
    regional_owner
        .block_on(sleep)
        .map_err(|error| format!("{error:?}"))?;
    assert_eq!(timer_frames.active(), 0);

    let deadline = prepared_clock
        .deadline_after(Duration::ZERO)
        .map_err(|error| format!("{error:?}"))?;
    let deadline_sleep = prepared_clock
        .reserve_sleep_until(&deadline)
        .map_err(|error| format!("{error:?}"))?;
    regional_owner
        .block_on(deadline_sleep)
        .map_err(|error| format!("{error:?}"))?;
    Ok(())
}

#[test]
/// Verify regional `RuntimeOwner` works with `TokioTasks::prepare` and `TokioBlocking::prepare`.
fn regional_runtime_owner_for_tasks_and_blocking() -> TestResult {
    let memory = fixture::memory().map_err(|error| format!("{error:?}"))?;
    let regional_owner = regional_runtime(&memory)?;
    let diagnostics = Diagnostics::prepare(&memory).map_err(|error| format!("{error:?}"))?;
    let mut tasks = TokioTasks::prepare::<_, _, ScalarWork>(
        regional_owner
            .try_clone()
            .map_err(|error| format!("{error:?}"))?,
        &memory,
        REGION,
        1,
        NATIVE,
    )
    .map_err(|error| format!("{error:?}"))?;
    let mut blocking =
        TokioBlocking::prepare::<_, _, ScalarWork>(regional_owner, &memory, REGION, 1, NATIVE)
            .map_err(|error| format!("{error:?}"))?;
    let _sealed = memory.seal();

    let task_submitter = tasks.submitter().map_err(|error| format!("{error:?}"))?;
    let task_slot = task_submitter
        .reserve()
        .map_err(|error| format!("{error:?}"))?;
    let task = task_slot
        .submit(
            || diagnostics.budget(ScalarWork),
            |_, _| async {
                assert!(tokio::runtime::Handle::try_current().is_ok());
                23
            },
        )
        .map_err(|error| format!("{error:?}"))?;
    tasks.join();
    let task_output = task
        .result()
        .ok_or_else(|| "task completion missing".to_owned())?;
    assert!(matches!(
        task_output.settlement(),
        Some(ProviderSettlement::Returned(23))
    ));
    drop(task_output);

    let blocking_submitter = blocking.submitter().map_err(|error| format!("{error:?}"))?;
    let blocking_slot = blocking_submitter
        .reserve()
        .map_err(|error| format!("{error:?}"))?;
    let job = blocking_slot
        .submit(
            || diagnostics.budget(ScalarWork),
            |_, cancel| {
                effect::prepared_provider::SynchronousJob::new(
                    |_| {
                        assert!(tokio::runtime::Handle::try_current().is_ok());
                        29
                    },
                    cancel,
                )
            },
        )
        .map_err(|error| format!("{error:?}"))?;
    blocking.join();
    let job_output = job
        .result()
        .ok_or_else(|| "blocking completion missing".to_owned())?;
    assert!(matches!(
        job_output.settlement(),
        Some(ProviderSettlement::Returned(29))
    ));
    drop(job_output);
    Ok(())
}
