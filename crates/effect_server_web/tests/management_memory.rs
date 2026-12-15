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
    let demand = PreparedMetricsOutput::partition_demand(2, output_bytes, &mapper)?;
    assert!(demand.bytes.get() >= required.get());
    let output = PreparedMetricsOutput::prepare(&memory, region, 2, output_bytes, mapper)?;
    assert_eq!(output.buffer_capacity(), output_bytes.get());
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

#[cfg(feature = "prometheus")]
#[test]
fn prepared_prometheus_host_rejects_maximum_bytes_above_buffer_capacity()
-> Result<(), Box<dyn std::error::Error>> {
    use effect::memory::MemoryError;
    use effect::{Cancellation, HasCancellation, HasTaskSpawner};
    use effect_server::{
        BodyPolicy, HasTokio, HostPolicy, HttpProtocols, ServerError, ServerPolicy, reply, server,
    };
    use effect_server_web::management::{
        LoopbackExposure, PreparedMetricsOutput, with_prepared_prometheus_host,
    };
    use effect_tokio::TokioTasks;
    use std::net::{IpAddr, Ipv4Addr, SocketAddr};
    use std::num::NonZeroUsize;
    use std::time::Duration;

    struct HostEnv {
        /// Tokio runtime handle backing the test server.
        runtime: tokio::runtime::Handle,
        /// Cancellation capability for the test host.
        cancellation: Cancellation,
        /// Bounded Tokio task provider.
        tasks: TokioTasks,
    }
    impl HasTokio for HostEnv {
        fn tokio(&self) -> &tokio::runtime::Handle {
            &self.runtime
        }
    }
    impl HasCancellation for HostEnv {
        fn cancellation(&self) -> &Cancellation {
            &self.cancellation
        }
    }
    impl HasTaskSpawner for HostEnv {
        type Tasks = TokioTasks;
        fn task_spawner(&self) -> &Self::Tasks {
            &self.tasks
        }
    }

    let region = RegionId::named("prom-cap-mismatch");
    let output_bytes = Bytes::new(128);
    let mapper = |error: MemoryError| format!("{error:?}");
    let demand = PreparedMetricsOutput::partition_demand(1, output_bytes, &mapper)?;
    let capacity = demand.bytes.checked_add(Bytes::new(4096))?;
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .alignment(demand.alignment)?
    .prepare()?;
    let output = PreparedMetricsOutput::prepare(&memory, region, 1, output_bytes, mapper)?;
    assert_eq!(output.buffer_capacity(), 128);

    let fixture = scope_memory::ScopeMemory::prepare(1, 1)?;
    let storage = fixture.construction::<HostEnv>(|error| format!("{error:?}"))?;
    let policy: ServerPolicy<String, HostEnv> = server! {
        policy;
        body_policy: BodyPolicy {
            frames: NonZeroUsize::MIN,
            chunk_bytes: NonZeroUsize::new(256).ok_or("nonzero")?,
        },
        host_policy: HostPolicy {
            drain: Duration::from_millis(50),
        },
        native_error: |error: ServerError| error.to_string(),
        on_error: |_| effect::effect_sync! { body: || reply! { empty() }, },
    };
    let exposure = LoopbackExposure::new(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0))?;
    let oversized = NonZeroUsize::new(256).ok_or("nonzero")?;
    let result = with_prepared_prometheus_host(
        &storage,
        &fixture.execution,
        policy,
        exposure,
        HttpProtocols::Http1,
        "/metrics",
        (prometheus::Registry::new(), oversized, output),
        |error| error.to_string(),
        |_| effect::effect_sync! { body: || (), },
    );
    assert!(matches!(
        result,
        Err(ServerError::Memory(MemoryError::ValueTooLarge {
            requested,
            capacity,
        })) if requested == Bytes::new(256) && capacity == Bytes::new(128)
    ));
    let _memory = memory.seal();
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
    let demand = PreparedDashboardOutput::partition_demand(2, page_bytes, 3, frame_bytes)?;
    assert!(demand.bytes.get() >= required.get());
    let output = PreparedDashboardOutput::prepare(
        &memory,
        region,
        2,
        page_bytes,
        3,
        frame_bytes,
        NonZeroUsize::MIN,
    )?;
    assert_eq!(output.page_capacity(), page_bytes);
    assert_eq!(output.frame_capacity(), frame_bytes);
    assert_eq!(output.session_capacity(), NonZeroUsize::MIN);
    assert_eq!(
        memory.usage(region)?.active_payload,
        initial.checked_add(required)?,
    );
    let cloned = output.try_clone()?;
    drop(cloned);
    let memory = memory.seal();
    drop(output);
    assert_eq!(memory.usage(region)?.active_payload, initial);
    Ok(())
}

#[test]
fn prepared_admission_and_availability_demands_fund_exact_partitions()
-> Result<(), Box<dyn std::error::Error>> {
    use effect_server_web::admission::{
        Maintenance, MaintenanceMode, RetryAfter, SessionAdmission,
    };
    use effect_server_web::availability::PreparedAvailability;
    use std::num::{NonZeroU64, NonZeroUsize};

    let region = RegionId::named("demand-exact-fit");
    let maint_demand = Maintenance::partition_demand()?;
    let sess_demand = SessionAdmission::partition_demand(2)?;
    let avail_demand = PreparedAvailability::<()>::partition_demand(
        NonZeroUsize::MIN,
        NonZeroUsize::new(2).ok_or("nonzero")?,
        Bytes::new(256),
    )?;
    let combined = maint_demand
        .checked_add(sess_demand)?
        .checked_add(avail_demand)?;
    let metadata = Bytes::new(64 * 1024);
    let total = combined.bytes.checked_add(metadata)?;
    let meta_region = RegionId::named("demand-meta");
    let memory = MemoryPlan::new(
        total,
        &[
            Partition {
                id: meta_region,
                capacity: metadata,
            },
            Partition {
                id: region,
                capacity: combined.bytes,
            },
        ],
    )?
    .metadata(meta_region)?
    .alignment(combined.alignment)?
    .prepare()?;
    let maint = Maintenance::prepare(
        &memory,
        region,
        MaintenanceMode::Open,
        RetryAfter::seconds(NonZeroU64::MIN),
    )?;
    assert_eq!(maint.mode(), MaintenanceMode::Open);
    let maint_clone = maint.try_clone()?;
    assert_eq!(maint_clone.mode(), MaintenanceMode::Open);
    let sessions = SessionAdmission::prepare(&memory, region, NonZeroUsize::MIN, 2)?;
    assert_eq!(sessions.active(), 0);
    let avail = PreparedAvailability::<()>::prepare(
        &memory,
        region,
        NonZeroUsize::MIN,
        NonZeroUsize::new(2).ok_or("nonzero")?,
        Bytes::new(256),
    )?;
    let avail_clone = avail.try_clone()?;
    let memory = memory.seal();
    drop((maint, maint_clone, sessions, avail, avail_clone));
    assert_eq!(memory.usage(region)?.active_payload, Bytes::new(0));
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
    let tracker = Arc::new(OperationTracker::new());
    let observed = Arc::clone(&tracker);
    let program: Effect<usize, MemoryError> = effect_scope! {
        storage: &storage, execution: &fixture.execution,
        body: move |scope| {
            let scoped_op = observed.scoped(scope, |_| MemoryError::NoSlot);
            let observed = Arc::clone(&observed);
            effect! {
                bind;
                program: scoped_op,
                body: move |()| {
                    let observed = Arc::clone(&observed);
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
#[allow(clippy::too_many_lines)]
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
                let delta = u32::try_from(next).unwrap_or(u32::MAX);
                snapshot(47_u32.saturating_add(delta))
            };
            let interval = Duration::from_millis(5);
            let sampler = if runs.fetch_add(1, Ordering::SeqCst) < 2 {
                RuntimeSampler::scoped_prepared(
                    &body_storage, scope, interval, Arc::clone(&output), source,
                )
            } else {
                RuntimeSampler::scoped(&body_storage, scope, interval, subscribers, source)
            };
            let status_storage = body_storage.try_clone();
            effect! {
                bind; storage: &body_storage,
                program: sampler,
                body: move |sampler| {
                    let calls = Arc::clone(&observe_calls);
                    let status_storage = status_storage
                        .as_ref()
                        .map_err(|error| *error)
                        .and_then(effect::EffectConstruction::try_clone);
                    effect_future! {
                        exit_with_context;
                        body: move |env: Arc<Environment>, context| {
                            let sampler = sampler.try_clone();
                            let status_storage = status_storage
                                .as_ref()
                                .map_err(|error| *error)
                                .and_then(effect::EffectConstruction::try_clone);
                            let calls = Arc::clone(&calls);
                            async move {
                                let sampler = match sampler {
                                    Ok(sampler) => sampler,
                                    Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                                };
                                let status_storage = match status_storage {
                                    Ok(storage) => storage,
                                    Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                                };
                                while calls.load(Ordering::SeqCst) < next_sample {
                                    tokio::time::sleep(Duration::from_millis(1)).await;
                                }
                                loop {
                                    let first = match effect! {
                                        run_in_context;
                                        context: context,
                                        program: sampler.status(&status_storage),
                                        environment: Arc::clone(&env),
                                    }.await.into_failure() {
                                        Ok(first) => first,
                                        Err(failure) => return failure,
                                    };
                                    let second = match effect! {
                                        run_in_context;
                                        context: context,
                                        program: sampler.status(&status_storage),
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
    let drain = env.tasks.stop().map_err(memory_error)?;
    runtime.block_on(drain.wait()).map_err(memory_error)?;
    Ok(())
}
