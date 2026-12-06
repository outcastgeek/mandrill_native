extern crate effect as fx;

use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
use std::sync::Arc;

#[path = "../../effect/tests/support/scope_memory.rs"]
/// Prepared fixture scopes and run backing for management lifecycle contracts.
pub mod scope_memory;

#[cfg(feature = "prometheus")]
#[test]
fn prepared_metrics_output_charges_and_retires_its_mapper() -> Result<(), Box<dyn std::error::Error>>
{
    use effect_server_web::management::PreparedMetricsOutput;

    let region = RegionId::named("metrics-output-test");
    let capacity = Bytes::new(64 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .prepare()?;
    let initial = memory.usage(region)?.active_payload;
    let capture = Arc::new(54_u8);
    let weak = Arc::downgrade(&capture);
    let mapper = move |error| (Arc::clone(&capture), error);
    let output_bytes = Bytes::new(256);
    let required = PreparedMetricsOutput::storage_bytes(2, output_bytes, &mapper)?;
    let output = PreparedMetricsOutput::prepare(&memory, region, 2, output_bytes, mapper)?;
    assert_eq!(
        memory.usage(region)?.active_payload,
        initial.checked_add(required)?,
    );
    assert!(weak.upgrade().is_some());
    let memory = memory.seal();
    drop(output);
    assert!(weak.upgrade().is_none());
    assert_eq!(memory.usage(region)?.active_payload, initial);
    Ok(())
}

#[test]
fn prepared_dashboard_outputs_retire_with_the_same_regional_session_owner()
-> Result<(), Box<dyn std::error::Error>> {
    use effect_server_web::dashboard::PreparedDashboardOutput;
    use std::num::NonZeroUsize;

    let region = RegionId::named("dashboard-output-test");
    let capacity = Bytes::new(64 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .prepare()?;
    let initial = memory.usage(region)?.active_payload;
    let page_bytes = Bytes::new(256);
    let frame_bytes = Bytes::new(128);
    let required = PreparedDashboardOutput::storage_bytes(2, page_bytes, 3, frame_bytes)?;
    let output = PreparedDashboardOutput::prepare(
        &memory,
        region,
        2,
        page_bytes,
        3,
        frame_bytes,
        NonZeroUsize::MIN,
    )?;
    assert_eq!(
        memory.usage(region)?.active_payload,
        initial.checked_add(required)?,
    );
    let memory = memory.seal();
    drop(output);
    assert_eq!(memory.usage(region)?.active_payload, initial);
    Ok(())
}

#[tokio::test]
async fn scoped_operation_tracking_holds_the_permit_until_release()
-> Result<(), effect::memory::MemoryError> {
    use effect::memory::MemoryError;
    use effect::{Effect, Exit, effect, effect_scope};
    use effect_server_web::diagnostics::OperationTracker;

    let fixture = scope_memory::ScopeMemory::prepare(1, 1)?;
    let storage = fixture.construction::<()>(std::convert::identity)?;
    let tracker = OperationTracker::new();
    let observed = tracker.clone();
    let program: Effect<usize, MemoryError> = effect_scope! {
        storage: &storage, execution: &fixture.execution,
        body: move |scope| {
            let tracked = observed.scoped(scope, |_| MemoryError::NoSlot);
            let observed = observed.clone();
            effect! {
                bind;
                program: tracked,
                body: move |()| {
                    let observed = observed.clone();
                    effect::effect_sync! { once; body: move || observed.current(), }
                },
            }
        },
    };
    for _ in 0..2 {
        let outcome = program
            .run_with_frames(Arc::new(()), fixture.frames.try_clone()?)
            .await;
        assert!(matches!(outcome, Exit::Success(1)));
        assert_eq!(tracker.current(), 0);
    }
    Ok(())
}

#[test]
fn samplers_refresh_on_the_selected_clock_and_release_readers() -> Result<(), String> {
    use effect::{
        AdmissionCapacity, Effect, Exit, HasClock, HasTaskSpawner, effect, effect_future,
        effect_scope, effect_sync,
    };
    use effect_server_web::diagnostics::{
        DiagnosticsError, Measurement, PreparedDiagnostics, RuntimeSampler, RuntimeSnapshot,
        UnavailableMeasurement,
    };
    use effect_tokio::{TokioClock, TokioTasks};
    use std::num::NonZeroUsize;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::{Duration, SystemTime};

    struct Environment {
        /// Selected Tokio clock used by sampler refresh fixtures.
        clock: TokioClock,
        /// Selected Tokio task spawner owned by the fixture environment.
        tasks: TokioTasks,
    }

    impl HasClock for Environment {
        type Clock = TokioClock;

        fn clock(&self) -> &Self::Clock {
            &self.clock
        }
    }

    impl HasTaskSpawner for Environment {
        type Tasks = TokioTasks;

        fn task_spawner(&self) -> &Self::Tasks {
            &self.tasks
        }
    }

    fn snapshot(process_id: u32) -> Effect<RuntimeSnapshot, (), Environment> {
        use UnavailableMeasurement::NativeProvider;

        effect_sync! {
            body: move || RuntimeSnapshot {
                at: SystemTime::UNIX_EPOCH,
                process_id,
                cpu: Measurement::Unavailable(NativeProvider),
                peak_resident_bytes: Measurement::Unavailable(NativeProvider),
                working_set_bytes: Measurement::Unavailable(NativeProvider),
                active_operations: 0,
                gc_collections: Measurement::Unavailable(NativeProvider),
                managed_thread_pool: Measurement::Unavailable(NativeProvider),
            },
        }
    }

    let memory_error = |error| format!("{error:?}");
    let region = RegionId::named("sampler-reader-test");
    let capacity = Bytes::new(128 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )
    .and_then(|plan| plan.metadata(region))
    .and_then(MemoryPlan::prepare)
    .map_err(memory_error)?;
    let initial = memory.usage(region).map_err(memory_error)?.active_payload;
    let subscribers = NonZeroUsize::MIN;
    let versions = subscribers.saturating_add(2);
    let required =
        PreparedDiagnostics::<()>::storage_bytes(subscribers, versions).map_err(memory_error)?;
    let output = Arc::new(
        PreparedDiagnostics::prepare(&memory, region, subscribers, versions)
            .map_err(memory_error)?,
    );
    assert_eq!(
        memory.usage(region).map_err(memory_error)?.active_payload,
        initial.checked_add(required).map_err(memory_error)?,
    );
    let scope = scope_memory::ScopeMemory::prepare(2, 1).map_err(memory_error)?;
    let frames = scope
        .frames
        .try_clone()
        .and_then(|frames| frames.with_child_cancellation(&memory, region, 2, 4))
        .map_err(memory_error)?;
    let execution = effect_scope! { prepare_execution; scopes: &scope.scopes, frames: &frames, }
        .map_err(memory_error)?;
    let _memory = memory.seal();

    let runtime = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .map_err(|error| error.to_string())?,
    );
    let env = Arc::new(Environment {
        clock: TokioClock::new(Arc::clone(&runtime)),
        tasks: TokioTasks::new(
            Arc::clone(&runtime),
            AdmissionCapacity::Bounded(subscribers),
        )
        .map_err(|error| error.message().to_owned())?,
    });

    let storage = scope
        .construction::<Environment>(DiagnosticsError::Memory)
        .map_err(memory_error)?;
    let body_storage = storage.try_clone().map_err(memory_error)?;
    let calls = Arc::new(AtomicUsize::new(0));
    let runs = Arc::new(AtomicUsize::new(0));
    let program = effect_scope! {
        storage: &storage, execution: &execution,
        body: move |scope| {
            let next_sample = calls.load(Ordering::SeqCst) + 2;
            let source_calls = Arc::clone(&calls);
            let observe_calls = Arc::clone(&calls);
            let source = move || {
                let next = source_calls.fetch_add(1, Ordering::SeqCst);
                snapshot(47 + u32::try_from(next).unwrap())
            };
            let interval = Duration::from_millis(5);
            let sampler = if runs.fetch_add(1, Ordering::SeqCst) < 2 {
                RuntimeSampler::scoped_prepared(
                    &body_storage, scope, interval, Arc::clone(&output), source,
                )
            } else {
                RuntimeSampler::scoped(&body_storage, scope, interval, subscribers, source)
            };
            effect! {
                bind; storage: &body_storage,
                program: sampler,
                body: move |sampler| {
                    let calls = Arc::clone(&observe_calls);
                    effect_future! {
                        exit_with_context;
                        body: move |env: Arc<Environment>, context| {
                            let sampler = sampler.try_clone();
                            let calls = Arc::clone(&calls);
                            async move {
                                let sampler = match sampler {
                                    Ok(sampler) => sampler,
                                    Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                                };
                                while calls.load(Ordering::SeqCst) < next_sample {
                                    tokio::time::sleep(Duration::from_millis(1)).await;
                                }
                                loop {
                                    let first = match effect! {
                                        run_in_context;
                                        context: context,
                                        program: sampler.status(),
                                        environment: Arc::clone(&env),
                                    }.await.into_failure() {
                                        Ok(first) => first,
                                        Err(failure) => return failure,
                                    };
                                    let second = match effect! {
                                        run_in_context;
                                        context: context,
                                        program: sampler.status(),
                                        environment: Arc::clone(&env),
                                    }.await.into_failure() {
                                        Ok(second) => second,
                                        Err(failure) => return failure,
                                    };
                                    if first.sample.process_id == second.sample.process_id {
                                        assert!(std::ptr::eq(first.as_ref(), second.as_ref()));
                                        return Exit::Success(second);
                                    }
                                }
                            }
                        },
                    }
                },
            }
        },
    };
    for _ in 0..3 {
        let frames = frames.try_clone().map_err(memory_error)?;
        let result = runtime
            .block_on(async {
                tokio::time::timeout(
                    Duration::from_secs(5),
                    program.clone().run_with_frames(Arc::clone(&env), frames),
                )
                .await
            })
            .map_err(|error| error.to_string())?;
        let result = result.map_error(|error| match error {
            DiagnosticsError::Source(()) => "synthetic sample failed".to_owned(),
            DiagnosticsError::Subscription(error) => format!("{error:?}"),
            DiagnosticsError::Memory(error) => memory_error(error),
            DiagnosticsError::Native(error) => error.to_string(),
            DiagnosticsError::Definition => "sampler rejected the definition".to_owned(),
        });
        let status = result.into_failure::<()>().map_err(|failure| {
            format!("sampler did not publish its initial status: {failure:?}")
        })?;
        assert!(status.sample.process_id >= 47);
    }
    runtime
        .block_on(env.tasks.stop().wait())
        .expect("provider drains");
    Ok(())
}
