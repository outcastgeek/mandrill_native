//! Fixed V07 cases: native context/signals, carriers, and provider ownership.
#![cfg(feature = "server")]

extern crate effect as fx;
use effect::{effect, effect_all_concurrent, effect_future, effect_map, effect_try_blocking, span};
use effect_otel::otel;
use tokio::join;
#[path = "../examples/cafe_telemetry/mod.rs"]
/// Shared cafe example environment, provider configuration, and explicit telemetry storage.
mod cafe_telemetry;
/// Local prepared scope funding used by the integration-test environment without forbidden lint allows.
mod scope_memory {
    use fx::memory::{
        Bytes, FramePool, Memory, MemoryError, MemoryPlan, Partition, RegionId, RunFrames,
    };
    use fx::{
        EffectConstruction, PreparedCleanupConfig, PreparedCleanupPool, PreparedScopeLimits,
        PreparedScopedExecution,
    };
    use std::alloc::Layout;
    use std::num::NonZeroUsize;

    /// Shared fixture storage retaining recipe frames, scope controls, and execution backing.
    pub struct ScopeMemory<E: Send + 'static> {
        recipes: FramePool<'static>,
        /// Execution and cleanup frames with selected cancellation capacity.
        pub frames: RunFrames,
        /// Prepared scoped execution authority sharing this fixture backing.
        pub execution: PreparedScopedExecution<E>,
        _memory: Memory<'static>,
    }

    impl<E: Send + 'static> ScopeMemory<E> {
        /// Provision scope fixtures with child cancellation groups for parallel execution.
        pub fn prepare_parallel(finalizers: usize, scopes: usize) -> Result<Self, MemoryError> {
            let region = RegionId::named("scope-lifecycle-fixture");
            let bytes = Bytes::new(32 * 1024 * 1024);
            let partitions = [Partition {
                id: region,
                capacity: bytes,
            }];
            let memory = MemoryPlan::new(bytes, &partitions)?
                .metadata(region)?
                .alignment(64)?
                .prepare()?;
            let layout =
                Layout::from_size_align(32768, 64).map_err(|_| MemoryError::InvalidLayout)?;
            let recipes = memory.frames(region, 128, layout)?;
            let frames = RunFrames::new(
                memory.frames(region, 384, layout)?,
                memory.frames(region, 192, layout)?,
            )?
            .with_cancellation(&memory, region, 64, 64)?
            .with_child_cancellation_groups(
                &memory,
                region,
                64,
                64,
                NonZeroUsize::new(16).ok_or(MemoryError::InvalidLayout)?,
                NonZeroUsize::new(32).ok_or(MemoryError::InvalidLayout)?,
            )?;
            let cleanup = PreparedCleanupConfig::new(
                PreparedCleanupPool::<E>::prepare(&memory, region, 64, 32)?,
                memory.frames(region, 64, PreparedCleanupPool::<E>::frame_layout())?,
            );
            let panics = fx::PreparedPanicPool::prepare(
                &memory,
                region,
                fx::PreparedPanicConfig {
                    slots: 64,
                    bytes_per_message: Bytes::new(256),
                    overflow: fx::PanicMessageOverflow::Utf8Prefix,
                },
            )?;
            let callbacks = memory.frames(region, 32, layout)?;
            let limits = PreparedScopeLimits {
                finalizers,
                segments: 0,
            };
            let scopes = fx::effect_scope! {
                prepare_pool;
                memory: &memory,
                metadata: region,
                scopes: scopes,
                limits: limits,
                callbacks: callbacks,
                cleanup: cleanup,
                panic_diagnostics: panics,
            }?;
            let execution = fx::effect_scope! {
                prepare_execution;
                scopes: &scopes,
                frames: &frames,
            }?;
            Ok(Self {
                recipes,
                frames,
                execution,
                _memory: memory.seal(),
            })
        }

        /// Admit recipe construction against this fixture pool with the selected capacity mapping.
        pub fn construction<R: Send + Sync + 'static>(
            &self,
            on_capacity: fn(MemoryError) -> E,
        ) -> Result<EffectConstruction<R, E>, MemoryError> {
            fx::effect! {
                construction;
                pool: &self.recipes,
                on_capacity: on_capacity,
            }
        }
    }
}
use cafe_telemetry::{Environment, TelemetryCapacity};
use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
use effect::{
    Effect, Exit, LogLevel, MetricDescriptor, MetricDomain, MetricKind, MetricLabels, MetricName,
    MetricRecorder, MetricSample, MetricValue,
};
use effect_otel::{
    BorrowedProviders, NativeError, Otel, OtelContext, OwnedProviders, Propagation,
    ProviderFactories, ShutdownPolicy,
};
use opentelemetry::baggage::BaggageExt;
use opentelemetry::trace::{SpanContext, Status, TraceContextExt};
use opentelemetry_sdk::{
    logs::{InMemoryLogExporter, SdkLoggerProvider},
    metrics::{InMemoryMetricExporter, PeriodicReader, SdkMeterProvider},
    trace::{InMemorySpanExporter, SdkTracerProvider},
};
use std::collections::HashMap;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::Duration;

/// Two workers drive the finite concurrent-child case on one caller-owned reactor.
fn runtime() -> Result<Arc<tokio::runtime::Runtime>, std::io::Error> {
    Ok(Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?,
    ))
}

/// The suite uses one root and two concurrent children, three named metrics,
/// and one empty label set per metric; bounds follow those actual fixture counts.
fn telemetry_capacity() -> Result<TelemetryCapacity, Box<dyn std::error::Error>> {
    let child_names = ["first", "second"];
    let metric_names = ["cafe.orders", "cafe.subscriptions", "cafe.wait"];
    Ok(TelemetryCapacity {
        active_spans: NonZeroUsize::new(1 + child_names.len()).ok_or("empty span capacity")?,
        metric_descriptors: NonZeroUsize::new(metric_names.len())
            .ok_or("empty metric vocabulary")?,
        series_per_descriptor: NonZeroUsize::MIN,
    })
}

/// Construct the native signal test environment from explicit provider and telemetry capacities.
fn environment(
    runtime: Arc<tokio::runtime::Runtime>,
    providers: BorrowedProviders,
) -> Result<Environment, Box<dyn std::error::Error>> {
    let region = RegionId::named("native-signal-controls");
    let capacity = Bytes::new(1024 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let controls = memory.frames(region, 32, std::alloc::Layout::from_size_align(4096, 64)?)?;
    let env = Environment::new(
        runtime,
        providers,
        telemetry_capacity()?,
        &memory,
        region,
        &controls,
    )?;
    let _sealed = memory.seal();
    Ok(env)
}

/// Discard only a success payload; typed failures, defects, interruption and the
/// complete ordered finalization carrier move unchanged into the unit exit.
fn discard_success<A, E>(exit: Exit<A, E>) -> Exit<(), E> {
    match exit {
        Exit::Success(_) => Exit::Success(()),
        Exit::Fail(error) => Exit::Fail(error),
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
    }
}

/// Capture a native future's identity after suspension, then check the selected
/// blocking callback receives exactly that same request/span context.
fn native_child(name: &'static str) -> Effect<SpanContext, NativeError, Environment> {
    let future = effect_future! { with_env; body: |_, _| async {
        tokio::task::yield_now().await;
        opentelemetry::Context::current()
            .span()
            .span_context()
            .clone()
    }, };
    span! { name: name, effect: effect! {
    bind;
    program: future,
    body: |native: SpanContext| {
               let expected = native;
               effect_try_blocking! { body: move |_| {
                       let actual = opentelemetry::Context::current()
                           .span()
                           .span_context()
                           .clone();
                       if actual == expected {
                           Ok(actual)
                       } else {
                           Err(NativeError::Parent(Arc::from("blocking context differs")))
                       }
                   }, on_error: std::convert::identity, }
           },
    }, }
}

/// Build the nested concurrent-child + signal-emission program used by `parent_native_carrier_and_signal_mapping`.
fn build_native_carrier_program(
    construction: effect::EffectConstruction<Environment, NativeError>,
    execution: effect::PreparedScopedExecution<NativeError>,
    child_concurrency: NonZeroUsize,
) -> Effect<(), NativeError, Environment> {
    effect_future! { exit_with_context; body: move |env: Arc<Environment>, context| {
           let admitted = construction.try_clone().and_then(|storage| execution.try_clone().map(|execution| (storage, execution)));
           async move {
               let (storage, execution) = match admitted {
                   Ok(owners) => owners,
                   Err(error) => return Exit::Fail(NativeError::Memory(error)),
               };
               // Core owns sibling joining and retains whichever side actually failed.
               let children = effect_map! { program: effect_all_concurrent! { storage: &storage, execution: &execution, concurrency: child_concurrency, items: vec![native_child("first"), native_child("second")], }, map: |spans| {
                   assert_eq!(spans.len(), 2);
                   if let Some((a, b)) = spans.first().zip(spans.get(1)) {
                       assert_ne!(a.span_id(), b.span_id());
                       assert_eq!(a.trace_id(), b.trace_id());
                   }
               }, };
               let before = opentelemetry::Context::current()
                   .span()
                   .span_context()
                   .clone();
               let result = context.run(children, env.clone()).await;
               if !matches!(result, Exit::Success(())) {
                   return result;
               }
               let after = opentelemetry::Context::current()
                   .span()
                   .span_context()
                   .clone();
               assert_eq!(before, after);
               let checked = context
                   .run(
                       Otel::use_span(|span| {
                           use tracing_opentelemetry::OpenTelemetrySpanExt;
                           Ok(span.context().span().span_context().clone())
                       }),
                       env.clone(),
                   )
                   .await;
               match checked {
                   Exit::Success(checked) => assert_eq!(checked, before),
                   failed @ (Exit::Fail(_)
                   | Exit::Die(_)
                   | Exit::Interrupted
                   | Exit::FinalizationFailed(_)) => return discard_success(failed),
               }
               context
                   .run(
                       effect! {
    bind;
    program: effect! {
    bind;
    program: effect! {
    bind;
    program: Otel::event_with(
                           "order.ready",
                           vec![
                               effect_otel::KeyValue::new("cups", 2_i64),
                               effect_otel::KeyValue::new("paid", true),
                           ],
                       ),
    body: |()| Otel::status(Status::Ok),
    },
    body: |()| Otel::count("cafe.orders", 1),
    },
    body: |()| Otel::log(LogLevel::Info, "pickup ready"),
    },
                       env,
                   )
                   .await
           }
    }, }
}

/// Assert spans, logs, metrics, and outbound carrier propagation for `parent_native_carrier_and_signal_mapping`.
fn assert_exported_native_signals(
    spans: &InMemorySpanExporter,
    logs: &InMemoryLogExporter,
    metrics: &InMemoryMetricExporter,
    propagation: &Propagation,
    expected_trace: opentelemetry::trace::TraceId,
    expected_parent: opentelemetry::trace::SpanId,
) -> Result<(), Box<dyn std::error::Error>> {
    let finished = spans.get_finished_spans()?;
    let root = finished
        .iter()
        .find(|span| span.name == "order")
        .ok_or("missing root span")?;
    assert_eq!(root.span_context.trace_id(), expected_trace);
    assert_eq!(root.parent_span_id, expected_parent);
    assert!(matches!(root.status, Status::Ok));
    assert!(
        root.links
            .links
            .iter()
            .any(|link| link.span_context.span_id() == expected_parent)
    );
    assert!(root.events.events.iter().any(|event| {
        event.name == "order.ready"
            && event
                .attributes
                .iter()
                .any(|kv| kv.key.as_str() == "paid" && kv.value == opentelemetry::Value::Bool(true))
    }));
    assert!(
        finished
            .iter()
            .filter(|span| span.name == "first" || span.name == "second")
            .all(|span| span.parent_span_id == root.span_context.span_id())
    );
    let emitted = logs.get_emitted_logs()?;
    assert_eq!(emitted.len(), 3);
    assert_eq!(
        emitted
            .first()
            .ok_or("missing first log")?
            .record
            .trace_context()
            .map(|context| context.span_id),
        Some(root.span_context.span_id())
    );
    assert!(
        emitted
            .get(1)
            .ok_or("missing second log")?
            .record
            .trace_context()
            .is_none()
    );
    assert_eq!(
        emitted
            .get(2)
            .ok_or("missing third log")?
            .record
            .trace_context()
            .map(|context| (context.trace_id, context.span_id)),
        Some((expected_trace, expected_parent))
    );
    let exported = metrics.get_finished_metrics()?;
    assert!(exported.iter().flat_map(opentelemetry_sdk::metrics::data::ResourceMetrics::scope_metrics).flat_map(opentelemetry_sdk::metrics::data::ScopeMetrics::metrics).any(|metric| metric.name() == "cafe.orders" && metric.unit() == "{order}" && matches!(metric.data(), opentelemetry_sdk::metrics::data::AggregatedMetrics::U64(opentelemetry_sdk::metrics::data::MetricData::Sum(sum)) if sum.data_points().any(|point| point.value() == 1))));
    let mut outbound = HashMap::new();
    propagation.inject(
        &OtelContext::from_native(
            &opentelemetry::Context::new().with_remote_span_context(root.span_context.clone()),
        ),
        &mut outbound,
    )?;
    assert!(
        outbound
            .get("traceparent")
            .is_some_and(|value| value.contains(&root.span_context.span_id().to_string()))
    );
    assert!(!outbound.contains_key("baggage"));
    Ok(())
}

/// Build a W3C tracecontext + baggage composite `Propagation` backed by a small sealed region.
fn build_test_propagation() -> Result<Propagation, Box<dyn std::error::Error>> {
    let region = effect::memory::RegionId::named("native-propagator");
    let capacity = effect::memory::Bytes::new(64 * 1024);
    let memory = effect::memory::MemoryPlan::new(
        capacity,
        &[effect::memory::Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let propagation_frames =
        memory.frames(region, 1, std::alloc::Layout::from_size_align(256, 64)?)?;
    let _memory = memory.seal();
    Ok(Propagation::new(
        &propagation_frames,
        opentelemetry::propagation::TextMapCompositePropagator::new(vec![
            Box::new(opentelemetry_sdk::propagation::TraceContextPropagator::new()),
            Box::new(opentelemetry_sdk::propagation::BaggagePropagator::new()),
        ]),
    )?)
}

/// Concurrent/nested native work restores its parent and exports typed signals
/// once through the selected native subscriber/SDK stack.
#[test]
fn parent_native_carrier_and_signal_mapping() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = runtime()?;
    let spans = InMemorySpanExporter::default();
    let logs = InMemoryLogExporter::default();
    let metrics = InMemoryMetricExporter::default();
    let traces = SdkTracerProvider::builder()
        .with_simple_exporter(spans.clone())
        .build();
    // Force-flush is the only collection trigger used by this finite fixture.
    let meter = SdkMeterProvider::builder()
        .with_reader(
            PeriodicReader::builder(metrics.clone())
                .with_interval(Duration::from_secs(3600))
                .build(),
        )
        .build();
    let logger = SdkLoggerProvider::builder()
        .with_simple_exporter(logs.clone())
        .build();
    let providers = BorrowedProviders::new(&traces, &meter, &logger)?;
    let environment = Arc::new(environment(runtime.clone(), providers.try_clone()?)?);
    let scopes = scope_memory::ScopeMemory::prepare_parallel(2, 1)?;
    let construction = scopes.construction(NativeError::Memory)?;
    let execution = scopes.execution.try_clone()?;
    let child_concurrency =
        NonZeroUsize::new(["first", "second"].len()).ok_or("empty child set")?;
    let propagation = build_test_propagation()?;
    let carrier = HashMap::from([
        (
            "traceparent".to_owned(),
            "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01".to_owned(),
        ),
        ("baggage".to_owned(), "cafe=neighborhood".to_owned()),
    ]);
    let parent = propagation.extract(&OtelContext::default(), &carrier)?;
    assert_eq!(
        parent
            .native()
            .baggage()
            .get("cafe")
            .map(ToString::to_string),
        Some("neighborhood".to_owned())
    );
    let expected_trace = parent.span_context().trace_id();
    let expected_parent = parent.span_context().span_id();
    let detached = parent.clone();
    let linked = parent.span_context();
    let source = build_native_carrier_program(construction, execution, child_concurrency);
    let program = otel! { name: "order", parent: parent, links: vec![effect_otel::Link::with_context(linked)], effect: source };
    assert!(matches!(
        runtime.block_on(program.run_with_frames(environment.clone(), scopes.frames.try_clone()?)),
        Exit::Success(())
    ));
    let outside_span = Otel::log::<NativeError, Environment>(LogLevel::Info, "no local span");
    assert!(matches!(
        runtime.block_on(outside_span.run(environment.clone())),
        Exit::Success(())
    ));
    let detached_log = Otel::envelope(
        detached,
        Otel::log::<NativeError, Environment>(LogLevel::Info, "detached context"),
    );
    assert!(matches!(
        runtime.block_on(detached_log.run(environment.clone())),
        Exit::Success(())
    ));
    meter.force_flush()?;
    traces.force_flush()?;
    logger.force_flush()?;
    assert_exported_native_signals(
        &spans,
        &logs,
        &metrics,
        &propagation,
        expected_trace,
        expected_parent,
    )?;
    // Dropping extension borrows never claims native provider shutdown.
    drop(providers);
    assert!(!spans.is_shutdown_called());
    assert!(!logs.is_shutdown_called());
    runtime.block_on(environment.tasks.stop()?.wait())?;
    runtime.block_on(environment.blocking.stop()?.wait())?;
    logger.shutdown()?;
    traces.shutdown()?;
    meter.shutdown()?;
    Ok(())
}

/// Exact signed gauges and durations keep distinct native numeric kinds/units.
#[test]
fn gauge_latency_precision_and_identity() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = runtime()?;
    let exporter = InMemoryMetricExporter::default();
    let traces = SdkTracerProvider::builder().build();
    let logs = SdkLoggerProvider::builder().build();
    let meter = SdkMeterProvider::builder()
        .with_reader(
            PeriodicReader::builder(exporter.clone())
                .with_interval(Duration::from_secs(3600))
                .build(),
        )
        .build();
    let env = environment(runtime, BorrowedProviders::new(&traces, &meter, &logs)?)?;
    let gauge = MetricDescriptor::new(
        MetricName::new("cafe.subscriptions")?,
        MetricKind::Gauge,
        MetricDomain::General,
    );
    let latency = MetricDescriptor::new(
        MetricName::new("cafe.wait")?,
        MetricKind::Latency,
        MetricDomain::General,
    );
    env.otel.metrics().record(&MetricSample::new(
        gauge.clone(),
        MetricLabels::default(),
        MetricValue::Gauge(effect::GaugeValue::Integer(-2)),
    )?)?;
    env.otel.metrics().record(&MetricSample::new(
        latency,
        MetricLabels::default(),
        MetricValue::Latency(Duration::from_nanos(17)),
    )?)?;
    assert!(matches!(
        env.otel.metrics().record(&MetricSample::new(
            gauge,
            MetricLabels::default(),
            MetricValue::Gauge(effect::GaugeValue::Integer(i128::MAX))
        )?),
        Err(effect_otel::OtelMetricError::PrecisionLoss)
    ));
    meter.force_flush()?;
    let data = exporter.get_finished_metrics()?;
    assert!(data.iter().flat_map(opentelemetry_sdk::metrics::data::ResourceMetrics::scope_metrics).flat_map(opentelemetry_sdk::metrics::data::ScopeMetrics::metrics).any(|m| m.name() == "cafe.wait" && m.unit() == "ns" && matches!(m.data(), opentelemetry_sdk::metrics::data::AggregatedMetrics::U64(opentelemetry_sdk::metrics::data::MetricData::Histogram(histogram)) if histogram.data_points().any(|point| point.count() == 1 && point.sum() == 17))));
    assert!(data.iter().flat_map(opentelemetry_sdk::metrics::data::ResourceMetrics::scope_metrics).flat_map(opentelemetry_sdk::metrics::data::ScopeMetrics::metrics).any(|m| m.name() == "cafe.subscriptions" && matches!(m.data(), opentelemetry_sdk::metrics::data::AggregatedMetrics::I64(opentelemetry_sdk::metrics::data::MetricData::Gauge(gauge)) if gauge.data_points().any(|point| point.value() == -2))));
    logs.shutdown()?;
    traces.shutdown()?;
    meter.shutdown()?;
    Ok(())
}

/// Owned concurrent close joins one terminal result, and partial acquisition
/// failure shuts down the already acquired trace provider.
#[test]
fn owned_close_and_partial_acquisition_failure() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = runtime()?;
    let host_traces = SdkTracerProvider::builder().build();
    let host_meter = SdkMeterProvider::builder().build();
    let host_logs = SdkLoggerProvider::builder().build();
    let env = Arc::new(environment(
        runtime.clone(),
        BorrowedProviders::new(&host_traces, &host_meter, &host_logs)?,
    )?);
    let spans = InMemorySpanExporter::default();
    let logs = InMemoryLogExporter::default();
    let trace = spans.clone();
    let logger = logs.clone();
    let factories = ProviderFactories::new(
        effect::AdmissionCapacity::Unbounded,
        move |builder| Ok(builder.with_simple_exporter(trace.clone()).build()),
        |builder| Ok(builder.build()),
        move |builder| Ok(builder.with_simple_exporter(logger.clone()).build()),
    );
    let policy = ShutdownPolicy::new(Duration::from_secs(5), true)?;
    let owned = match runtime.block_on(OwnedProviders::start(factories, policy).run(env.clone())) {
        Exit::Success(owned) => owned,
        other
        @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            return Err(format!("acquire failed: {:?}", discard_success(other)).into());
        }
    };
    let first = owned.close();
    let second = owned.close();
    let (a, b) = runtime.block_on(async { join!(first.run(env.clone()), second.run(env.clone())) });
    assert!(matches!(a, Exit::Success(())));
    assert!(matches!(b, Exit::Success(())));
    assert!(spans.is_shutdown_called());
    assert!(logs.is_shutdown_called());
    assert!(matches!(
        owned.borrowed()?.ensure_open(),
        Err(NativeError::ProviderClosed)
    ));
    let rollback_exporter = InMemorySpanExporter::default();
    let acquired = rollback_exporter.clone();
    let failed = ProviderFactories::new(
        effect::AdmissionCapacity::Unbounded,
        move |builder| Ok(builder.with_simple_exporter(acquired.clone()).build()),
        |_| Err(NativeError::Parent(Arc::from("fixture meter acquisition"))),
        |builder| Ok(builder.build()),
    );
    let failed = runtime.block_on(OwnedProviders::start(failed, policy).run(env.clone()));
    match failed {
        Exit::Fail(lifecycle_err) => {
            let cafe_lifecycle = cafe_telemetry::CafeError::Lifecycle(lifecycle_err);
            assert!(cafe_lifecycle.to_string().contains("provider lifecycle"));
        }
        other
        @ (Exit::Success(_)
        | Exit::Die(_)
        | Exit::Interrupted
        | Exit::FinalizationFailed(_)) => {
            return Err(format!("expected Fail, got {:?}", discard_success(other)).into());
        }
    }
    let cloned_env = env.try_clone()?;
    drop(cloned_env);
    let cafe_otel = cafe_telemetry::CafeError::Otel(NativeError::NoActiveSpan);
    assert!(cafe_otel.to_string().contains("telemetry:"));
    let cafe_server =
        cafe_telemetry::CafeError::Server(effect_server::ServerError::Invalid("test".to_owned()));
    assert!(cafe_server.to_string().contains("server:"));
    assert!(rollback_exporter.is_shutdown_called());
    runtime.block_on(env.tasks.stop()?.wait())?;
    runtime.block_on(env.blocking.stop()?.wait())?;
    host_logs.shutdown()?;
    host_traces.shutdown()?;
    host_meter.shutdown()?;
    Ok(())
}

/// Lightweight fixture pairing `OtelBackend`, `FilterLogSink`, and in-memory exporters.
struct SinkFixture {
    traces: SdkTracerProvider,
    meter: SdkMeterProvider,
    logger: SdkLoggerProvider,
    span_exp: InMemorySpanExporter,
    log_exp: InMemoryLogExporter,
    sink: Arc<effect_tracing::FilterLogSink>,
    backend: effect_otel::OtelBackend,
}

/// Build a lightweight `OtelBackend` + `FilterLogSink` pair with in-memory span and log exporters.
fn build_sink_fixture(
    directives: &str,
    json_format: bool,
) -> Result<SinkFixture, Box<dyn std::error::Error>> {
    let span_exp = InMemorySpanExporter::default();
    let log_exp = InMemoryLogExporter::default();
    let traces = SdkTracerProvider::builder()
        .with_simple_exporter(span_exp.clone())
        .build();
    let meter = SdkMeterProvider::builder().build();
    let logger = SdkLoggerProvider::builder()
        .with_simple_exporter(log_exp.clone())
        .build();
    let providers = BorrowedProviders::new(&traces, &meter, &logger)?;
    let sink = Arc::new(effect_tracing::FilterLogSink::new(64, |key| {
        key.eq_ignore_ascii_case("secret")
    }));
    sink.set_directives_atomic(directives, false, json_format)?;
    let scope = opentelemetry::InstrumentationScope::builder("sink-fixture").build();
    let dispatch = effect_otel::OtelBackend::dispatch_with_layer(
        &providers,
        scope.clone(),
        effect_otel::LogRouting::EffectLogsOnly,
        effect_otel::FilterSinkLayer::new(Arc::clone(&sink)),
    )?;
    let metric_policy = effect_otel::MetricPolicy::new(
        NonZeroUsize::MIN,
        NonZeroUsize::MIN,
        |_| Err(effect_otel::OtelMetricError::InvalidDefinition),
        |labels| Ok(labels.clone()),
    );
    let metric_capacity = effect_otel::PreparedOtelMetricCapacity {
        drafts: NonZeroUsize::MIN,
        labels_per_series: NonZeroUsize::MIN,
        label_bytes_per_series: NonZeroUsize::MIN,
    };
    let metric_demand = metric_capacity.partition_demand(&metric_policy)?;
    let region = RegionId::named("sink-fixture");
    let capacity = Bytes::new(512 * 1024).checked_add(metric_demand.partition_bytes)?;
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .alignment(64usize.max(metric_demand.alignment))?
    .prepare()?;
    let controls = memory.frames(region, 16, effect_otel::OtelBackend::control_frame_layout())?;
    let storage = effect_otel::TracingStorage::prepare(
        &controls,
        &memory,
        region,
        NonZeroUsize::MIN.saturating_add(7),
    )?;
    let metrics = effect_otel::OtelMetricRecorder::new_prepared(
        providers.try_clone()?,
        scope,
        metric_policy,
        &memory,
        region,
        metric_capacity,
    )?;
    let backend = effect_otel::OtelBackend::new(effect_otel::OtelBackendConfig {
        dispatch,
        storage: &effect_otel::OtelBackendStorage {
            tracing: &storage,
            controls: &controls,
        },
        diagnostics: effect::Diagnostics::new(
            effect::DiagnosticCapacity::Bounded(NonZeroUsize::MIN.saturating_add(7)),
            effect::DiagnosticOverflow::DiscardNewest,
        ),
        providers,
        context: OtelContext::default(),
        redaction: effect_otel::Redaction::new(
            |a| Ok(a.clone()),
            |a| Ok(a.to_vec()),
            |m| Ok(Arc::from(m)),
        ),
        metrics,
        span_level: effect_otel::Level::INFO,
    })?
    .with_filter_sink(Arc::clone(&sink));
    let _sealed = memory.seal();
    Ok(SinkFixture {
        traces,
        meter,
        logger,
        span_exp,
        log_exp,
        sink,
        backend,
    })
}

#[test]
fn filter_sink_layer_full_span_waterfall_and_context_correlation()
-> Result<(), Box<dyn std::error::Error>> {
    let SinkFixture {
        traces,
        meter,
        logger,
        span_exp,
        sink,
        backend,
        ..
    } = build_sink_fixture("app=info", true)?;
    tracing::dispatcher::with_default(backend.dispatch_ref(), || {
        let parent = tracing::info_span!(
            target: "app::http",
            "http.request",
            otel.kind = "server",
            http.route = "/orders",
            http.response.status_code = tracing::field::Empty,
        );
        let _p = parent.enter();
        tracing::info!(target: "app::http", stage = "ingress", "received request");
        {
            let child = tracing::info_span!(
                target: "app::sql",
                "db.query",
                otel.kind = "client",
                otel.status_code = tracing::field::Empty,
                db.rows = tracing::field::Empty,
            );
            let _c = child.enter();
            child.record("db.rows", 7_i64);
            child.record("otel.status_code", "OK");
            tracing::info!(target: "app::sql", rows = 7_i64, "query ok");
        }
        parent.record("http.response.status_code", 200_i64);
    });
    traces.force_flush()?;
    let finished = span_exp.get_finished_spans()?;
    let parent_span = finished
        .iter()
        .find(|s| s.name == "http.request")
        .ok_or("missing parent span")?;
    let child_span = finished
        .iter()
        .find(|s| s.name == "db.query")
        .ok_or("missing child span")?;
    let tid = parent_span.span_context.trace_id().to_string();
    let pid = parent_span.span_context.span_id().to_string();
    let cid = child_span.span_context.span_id().to_string();

    let spans_out = sink.read_recent_spans();
    assert!(spans_out.contains("\"event\":\"span.open\""));
    assert!(spans_out.contains("\"event\":\"span.record\""));
    assert!(spans_out.contains("\"event\":\"span.close\""));
    assert!(spans_out.contains(&tid));
    assert!(spans_out.contains(&pid));
    assert!(spans_out.contains(&cid));
    assert!(spans_out.contains(&format!("\"parent_span_id\":\"{pid}\"")));

    let logs_out = sink.read_recent_logs();
    assert!(logs_out.contains(&tid));
    assert!(logs_out.contains(&cid));
    assert!(logs_out.contains(&format!("\"parent_span_id\":\"{pid}\"")));

    logger.shutdown()?;
    traces.shutdown()?;
    meter.shutdown()?;
    Ok(())
}

#[test]
fn otel_context_parent_span_id_and_tracestate_round_trip()
-> Result<(), Box<dyn std::error::Error>> {
    let ctx = OtelContext::from_trace_ids_with_parent(
        0x0123_4567_89ab_cdef,
        0xfedc_ba98_7654_3210,
        0x1111_2222_3333_4444,
        0x5555_6666_7777_8888,
        0x01,
    );
    assert_eq!(ctx.parent_span_id(), 0x5555_6666_7777_8888);
    assert_eq!(
        ctx.trace_ids_with_parent(),
        Some((
            0x0123_4567_89ab_cdef,
            0xfedc_ba98_7654_3210,
            0x1111_2222_3333_4444,
            0x5555_6666_7777_8888,
            0x01,
        ))
    );
    let with_baggage = ctx.with_baggage([opentelemetry::baggage::KeyValueMetadata::new(
        "tenant",
        "acme",
        opentelemetry::baggage::BaggageMetadata::default(),
    )]);
    assert_eq!(with_baggage.parent_span_id(), 0x5555_6666_7777_8888);
    let from_native = OtelContext::from_native(with_baggage.native());
    assert_eq!(from_native.parent_span_id(), 0x5555_6666_7777_8888);

    let region = RegionId::named("tracestate-roundtrip");
    let capacity = Bytes::new(64 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let frames = memory.frames(
        region,
        1,
        Propagation::control_frame_layout::<opentelemetry_sdk::propagation::TraceContextPropagator>(),
    )?;
    let _sealed = memory.seal();
    let prop = Propagation::new(
        &frames,
        opentelemetry_sdk::propagation::TraceContextPropagator::new(),
    )?;
    let inbound = HashMap::from([
        (
            "traceparent".to_owned(),
            "00-0123456789abcdeffedcba9876543210-1111222233334444-01".to_owned(),
        ),
        (
            "tracestate".to_owned(),
            "vendor1=opaque1,vendor2=opaque2".to_owned(),
        ),
    ]);
    let extracted = prop.extract(&OtelContext::default(), &inbound)?;
    let with_extra = extracted.with_baggage([opentelemetry::baggage::KeyValueMetadata::new(
        "k",
        "v",
        opentelemetry::baggage::BaggageMetadata::default(),
    )]);
    let mut outbound = HashMap::new();
    prop.inject(&with_extra, &mut outbound)?;
    assert_eq!(
        outbound.get("traceparent").map(String::as_str),
        Some("00-0123456789abcdeffedcba9876543210-1111222233334444-01")
    );
    assert_eq!(
        outbound.get("tracestate").map(String::as_str),
        Some("vendor1=opaque1,vendor2=opaque2")
    );
    Ok(())
}

#[test]
fn emit_correlated_log_with_fields_stack_hex_propagation()
-> Result<(), Box<dyn std::error::Error>> {
    let SinkFixture {
        traces,
        meter,
        logger,
        log_exp,
        sink,
        backend,
        ..
    } = build_sink_fixture("app::cl=info", true)?;
    let ctx = OtelContext::from_trace_ids_with_parent(
        0x0123_4567_89ab_cdef,
        0xfedc_ba98_7654_3210,
        0x1111_2222_3333_4444,
        0x9999_aaaa_bbbb_cccc,
        0x01,
    );
    let fields = [
        effect_otel::KeyValue::new("order.id", 42_i64),
        effect_otel::KeyValue::new("cached", true),
        effect_otel::KeyValue::new("secret", "do-not-leak"),
    ];
    backend.emit_correlated_log_with_fields(
        effect_otel::Level::INFO,
        "app::cl",
        "order processed",
        &fields,
        Some(&ctx),
    )?;
    assert!(!backend.allows("app::cl", effect_otel::Level::DEBUG));
    backend.emit_correlated_log_with_fields(
        effect_otel::Level::DEBUG,
        "app::cl",
        "filtered debug",
        &fields,
        Some(&ctx),
    )?;
    logger.force_flush()?;

    let recent = sink.read_recent_logs();
    assert!(recent.contains("0123456789abcdeffedcba9876543210"));
    assert!(recent.contains("1111222233334444"));
    assert!(recent.contains("9999aaaabbbbcccc"));
    assert!(recent.contains("\"order.id\":42"));
    assert!(recent.contains("\"cached\":true"));
    assert!(!recent.contains("do-not-leak"));
    assert!(!recent.contains("filtered debug"));

    let exported = log_exp.get_emitted_logs()?;
    assert_eq!(exported.len(), 1);
    logger.shutdown()?;
    traces.shutdown()?;
    meter.shutdown()?;
    Ok(())
}

#[test]
fn emit_structured_log_borrowed_fast_path_and_sdk_gating()
-> Result<(), Box<dyn std::error::Error>> {
    let SinkFixture {
        traces,
        meter,
        logger,
        log_exp,
        sink,
        backend,
        ..
    } = build_sink_fixture("app::borrowed=info", true)?;
    let ctx = OtelContext::from_trace_ids_with_parent(
        0x0123_4567_89ab_cdef,
        0xfedc_ba98_7654_3210,
        0x1111_2222_3333_4444,
        0x5555_6666_7777_8888,
        0x01,
    );
    let fields = [
        ("rows", effect_tracing::SinkFieldValue::U64(7)),
        ("ok", effect_tracing::SinkFieldValue::Bool(true)),
        ("secret", effect_tracing::SinkFieldValue::Str("never-leak")),
    ];
    backend.emit_structured_log_borrowed(
        effect_otel::Level::DEBUG,
        "app::borrowed",
        "filtered.out",
        &fields,
        Some(&ctx),
    );
    backend.emit_structured_log_borrowed(
        effect_otel::Level::INFO,
        "app::borrowed",
        "borrowed.ok",
        &fields,
        Some(&ctx),
    );
    logger.force_flush()?;

    let recent = sink.read_recent_logs();
    assert!(!recent.contains("filtered.out"));
    assert!(recent.contains("\"event\":\"borrowed.ok\""));
    assert!(recent.contains("\"rows\":7"));
    assert!(recent.contains("\"ok\":true"));
    assert!(!recent.contains("never-leak"));
    assert_eq!(log_exp.get_emitted_logs()?.len(), 1);

    logger.shutdown()?;
    traces.shutdown()?;
    meter.shutdown()?;
    Ok(())
}

fn build_redacting_no_sink_backend(
    providers: BorrowedProviders,
    scope: opentelemetry::InstrumentationScope,
    dispatch: tracing::Dispatch,
    memory: &effect::memory::PreparedMemory<'static>,
    region: RegionId,
    metric_policy: effect_otel::MetricPolicy,
    metric_capacity: effect_otel::PreparedOtelMetricCapacity,
) -> Result<(effect_otel::OtelBackend, effect_otel::TracingStorage), Box<dyn std::error::Error>> {
    let controls = memory.frames(region, 16, effect_otel::OtelBackend::control_frame_layout())?;
    let storage = effect_otel::TracingStorage::prepare(
        &controls,
        memory,
        region,
        NonZeroUsize::MIN.saturating_add(7),
    )?;
    let metrics = effect_otel::OtelMetricRecorder::new_prepared(
        providers.try_clone()?,
        scope,
        metric_policy,
        memory,
        region,
        metric_capacity,
    )?;
    let backend = effect_otel::OtelBackend::new(effect_otel::OtelBackendConfig {
        dispatch,
        storage: &effect_otel::OtelBackendStorage {
            tracing: &storage,
            controls: &controls,
        },
        diagnostics: effect::Diagnostics::new(
            effect::DiagnosticCapacity::Bounded(NonZeroUsize::MIN.saturating_add(7)),
            effect::DiagnosticOverflow::DiscardNewest,
        ),
        providers,
        context: OtelContext::default(),
        redaction: effect_otel::Redaction::new(
            |a| Ok(a.clone()),
            |attrs| {
                Ok(attrs
                    .iter()
                    .filter(|kv| !kv.key.as_str().eq_ignore_ascii_case("secret"))
                    .cloned()
                    .collect())
            },
            |m| Ok(Arc::from(m)),
        ),
        metrics,
        span_level: effect_otel::Level::INFO,
    })?;
    Ok((backend, storage))
}

#[test]
fn emit_structured_log_borrowed_redacts_without_filter_sink()
-> Result<(), Box<dyn std::error::Error>> {
    let log_exp = InMemoryLogExporter::default();
    let traces = SdkTracerProvider::builder()
        .with_simple_exporter(InMemorySpanExporter::default())
        .build();
    let meter = SdkMeterProvider::builder().build();
    let logger = SdkLoggerProvider::builder()
        .with_simple_exporter(log_exp.clone())
        .build();
    let providers = BorrowedProviders::new(&traces, &meter, &logger)?;
    let scope = opentelemetry::InstrumentationScope::builder("no-sink-fixture").build();
    let dispatch = effect_otel::OtelBackend::dispatch_with_layer(
        &providers,
        scope.clone(),
        effect_otel::LogRouting::EffectLogsOnly,
        tracing_subscriber::layer::Identity::new(),
    )?;
    let metric_policy = effect_otel::MetricPolicy::new(
        NonZeroUsize::MIN,
        NonZeroUsize::MIN,
        |_| Err(effect_otel::OtelMetricError::InvalidDefinition),
        |labels| Ok(labels.clone()),
    );
    let metric_capacity = effect_otel::PreparedOtelMetricCapacity {
        drafts: NonZeroUsize::MIN,
        labels_per_series: NonZeroUsize::MIN,
        label_bytes_per_series: NonZeroUsize::MIN,
    };
    let metric_demand = metric_capacity.partition_demand(&metric_policy)?;
    let region = RegionId::named("no-sink-fixture");
    let capacity = Bytes::new(512 * 1024).checked_add(metric_demand.partition_bytes)?;
    let memory = MemoryPlan::new(capacity, &[Partition { id: region, capacity }])?
        .metadata(region)?
        .alignment(64usize.max(metric_demand.alignment))?
        .prepare()?;
    let (backend, _storage) = build_redacting_no_sink_backend(
        providers,
        scope,
        dispatch,
        &memory,
        region,
        metric_policy,
        metric_capacity,
    )?;
    let fields = [
        ("rows", effect_tracing::SinkFieldValue::I64(7)),
        ("secret", effect_tracing::SinkFieldValue::Str("never-leak")),
    ];
    backend.emit_structured_log_borrowed(
        effect_otel::Level::INFO,
        "app::nosink",
        "nosink.ok",
        &fields,
        None,
    );
    logger.force_flush()?;
    let exported = log_exp.get_emitted_logs()?;
    assert_eq!(exported.len(), 1);
    let attrs: Vec<_> = exported
        .first()
        .ok_or("missing exported log record")?
        .record
        .attributes_iter()
        .collect();
    assert!(attrs.iter().any(|(k, _)| k.as_str() == "rows"));
    assert!(!attrs.iter().any(|(k, _)| k.as_str() == "secret"));
    assert!(!format!("{attrs:?}").contains("never-leak"));
    let _sealed = memory.seal();
    logger.shutdown()?;
    traces.shutdown()?;
    meter.shutdown()?;
    Ok(())
}
