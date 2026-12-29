//! Exercise live native span drain and SDK cleanup on the independent provider.

#[path = "../../effect/tests/fixtures/shared/prepared_provider.rs"]
#[allow(
    dead_code,
    reason = "Sibling provider tests use the shared scalar working-set witness"
)]
/// Shared prepared memory and native working-set fixtures used by lifecycle integration tests.
mod fixture;

use effect::memory::RunFrames;
use effect::prepared_provider::ProviderWorkingSet;
use effect::{
    AdmissionCapacity, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, Effect,
    EffectConstruction, Exit, HasBlockingExecutor, HasClock, HasTracer, PanicMessageOverflow,
    PreparedPanicConfig, PreparedPanicPool, Tracer, effect_future, span,
};
use effect_otel::{
    LogRouting, MetricPolicy, NativeError, OtelBackend, OtelBackendConfig, OtelContext,
    OtelMetricError, OtelMetricRecorder, PreparedOwnedProviders, PreparedProviderLifecycle,
    PreparedProviderLifecycleError, PreparedShutdownWorkers, ProviderFactories, Redaction,
    ShutdownPolicy,
};
use effect_tokio::{TokioBlocking, TokioClock};
use fixture::{NATIVE, REGION};
use opentelemetry::InstrumentationScope;
use opentelemetry_sdk::trace::InMemorySpanExporter;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::Duration;

#[global_allocator]
/// Global program allocator routing bootstrap and activated process allocations.
static GLOBAL: effect::memory::ProgramAllocator =
    effect::memory::ProgramAllocator::with_process_root(effect::memory::Bytes::new(
        64 * 1024 * 1024,
    ));

/// Build the prepared memory root used by SDK lifecycle integration scenarios.
fn provider_memory() -> Result<effect::memory::PreparedMemory<'static>, effect::memory::MemoryError>
{
    let backing = GLOBAL
        .active_region_allocator()
        .ok_or(effect::memory::MemoryError::MissingRuntimeStorage)?;
    fixture::memory_with(|plan| plan.prepare_in(backing))
}

/// Native SDK working-set contract and storage retained by the lifecycle test provider.
struct SdkFixtureWork {
    /// Native exporter working-set reservation retained for the test provider.
    _exporter: InMemorySpanExporter,
}

// SAFETY: This fixture queues one fixed-name span in one preconfigured simple
// exporter. Its owned exporter, SDK providers and borrowed reactor retain that
// native domain through the dedicated worker's report. No retry or user I/O is
// reachable from this workload.
unsafe impl ProviderWorkingSet for SdkFixtureWork {
    /// Native allocation-domain contract inherited or declared for this provider working set.
    const CONTRACT: &'static str = "one fixture span and fixed simple exporter";
}

/// Test startup environment exposing the selected Tokio blocking executor.
struct Startup(
    #[doc = "Blocking executor used to acquire native SDK providers in the test."] TokioBlocking,
);
impl HasBlockingExecutor for Startup {
    /// Blocking executor used for native SDK acquisition in this test.
    type Executor = TokioBlocking;

    /// Borrow the selected blocking executor for SDK lifecycle startup.
    fn blocking_executor(&self) -> &Self::Executor {
        &self.0
    }
}

/// Test environment exposing a clock and tracer while a native span remains live.
struct SpanEnv {
    /// Clock capability selected for this environment’s timing operations.
    clock: TokioClock,
    /// Tracing capability retained by this environment.
    tracer: Tracer,
}
impl HasClock for SpanEnv {
    /// Clock capability selected by this environment.
    type Clock = TokioClock;

    /// Borrow the environment’s selected clock capability.
    fn clock(&self) -> &Self::Clock {
        &self.clock
    }
}
impl HasTracer for SpanEnv {
    /// Borrow the configured tracing capability for this environment.
    fn tracer(&self) -> &Tracer {
        &self.tracer
    }
}

#[test]
#[allow(
    clippy::too_many_lines,
    reason = "End-to-end prepared lifecycle start/drain/close integration fixture"
)]
/// Verify that selected close waits for live span with ordinary blocking stopped.
fn selected_close_waits_for_live_span_with_ordinary_blocking_stopped() -> Result<(), String> {
    let runtime = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .map_err(|error| error.to_string())?,
    );
    let memory = provider_memory().map_err(|error| format!("{error:?}"))?;
    let report = fixture::Diagnostics::prepare(&memory).map_err(|error| format!("{error:?}"))?;
    let panics = PreparedPanicPool::prepare(
        &memory,
        REGION,
        PreparedPanicConfig {
            slots: PreparedShutdownWorkers::<SdkFixtureWork>::PARKED_SHUTDOWN_PANICS,
            bytes_per_message: 256.into(),
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
    )
    .map_err(|error| format!("{error:?}"))?;
    let mut workers = PreparedShutdownWorkers::<SdkFixtureWork>::prepare(
        &memory,
        REGION,
        NonZeroUsize::MIN,
        NATIVE,
        &panics,
    )
    .map_err(|error| format!("{error:?}"))?;
    let observations = InMemorySpanExporter::default();
    let budget = report
        .budget(SdkFixtureWork {
            _exporter: observations.clone(),
        })
        .map_err(|error| format!("{error:?}"))?;
    let command = workers
        .reserve(budget)
        .map_err(|error| format!("{error:?}"))?;
    let exporter = observations.clone();
    let native_access = NonZeroUsize::MIN.saturating_add(3);
    let factories = ProviderFactories::new(
        AdmissionCapacity::Bounded(native_access),
        move |builder| Ok(builder.with_simple_exporter(exporter.clone()).build()),
        |builder| Ok(builder.build()),
        |builder| Ok(builder.build()),
    );
    let before = memory
        .usage(REGION)
        .map_err(|error| format!("{error:?}"))?
        .active_payload;
    let needed = PreparedProviderLifecycle::<SdkFixtureWork>::storage_bytes(1)
        .map_err(|error| format!("{error:?}"))?;
    let lifecycle =
        PreparedProviderLifecycle::prepare(&memory, REGION, factories, native_access, 1, command)
            .map_err(|error| format!("{error:?}"))?;
    let after = memory
        .usage(REGION)
        .map_err(|error| format!("{error:?}"))?
        .active_payload;
    assert_eq!(
        after,
        before
            .checked_add(needed)
            .map_err(|error| format!("{error:?}"))?
    );
    let controls = memory
        .frames(
            REGION,
            16,
            std::alloc::Layout::from_size_align(4096, 8).map_err(|error| error.to_string())?,
        )
        .map_err(|error| format!("{error:?}"))?;
    let work_frames = memory
        .frames(
            REGION,
            16,
            std::alloc::Layout::from_size_align(4096, 8).map_err(|error| error.to_string())?,
        )
        .map_err(|error| format!("{error:?}"))?;
    let cleanup_frames = memory
        .frames(
            REGION,
            8,
            std::alloc::Layout::from_size_align(4096, 8).map_err(|error| error.to_string())?,
        )
        .map_err(|error| format!("{error:?}"))?;
    let run_frames = RunFrames::new(work_frames, cleanup_frames)
        .and_then(|frames| frames.with_cancellation(&memory, REGION, 8, 8))
        .and_then(|frames| {
            frames.with_child_cancellation_groups(
                &memory,
                REGION,
                4,
                4,
                NonZeroUsize::MIN.saturating_add(1),
                NonZeroUsize::MIN.saturating_add(1),
            )
        })
        .map_err(|error| format!("{error:?}"))?;
    let startup_storage: EffectConstruction<Startup, PreparedProviderLifecycleError> =
        effect::effect! {
            construction;
            pool: &controls,
            on_capacity: PreparedProviderLifecycleError::Observe,
        }
        .map_err(|error| format!("{error:?}"))?;
    let close_storage: EffectConstruction<(), PreparedProviderLifecycleError> = effect::effect! {
        construction;
        pool: &controls,
        on_capacity: PreparedProviderLifecycleError::Observe,
    }
    .map_err(|error| format!("{error:?}"))?;
    let tracing =
        effect_otel::TracingStorage::prepare(&controls, &memory, REGION, NonZeroUsize::MIN)
            .map_err(|error| format!("{error:?}"))?;
    let _memory = memory.seal();
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Bounded(NonZeroUsize::MIN.saturating_add(3)),
        DiagnosticOverflow::DiscardNewest,
    );
    let startup = Arc::new(Startup(TokioBlocking::new(
        runtime.clone(),
        AdmissionCapacity::Bounded(NonZeroUsize::MIN),
        diagnostics.clone(),
    )));
    let policy =
        ShutdownPolicy::new(Duration::from_secs(5), true).map_err(|error| error.to_string())?;
    let before_sdk = GLOBAL.usage().allocation_calls;
    let owned = match runtime.block_on(
        PreparedOwnedProviders::start(&startup_storage, lifecycle, policy).run_with_frames(
            startup.clone(),
            run_frames
                .try_clone()
                .map_err(|error| format!("{error:?}"))?,
        ),
    ) {
        Exit::Success(owned) => owned,
        Exit::Fail(error) => return Err(error.to_string()),
        Exit::Die(defect) => return Err(defect.message().to_owned()),
        Exit::Interrupted | Exit::FinalizationFailed(_) => {
            return Err("prepared startup did not settle".into());
        }
    };
    assert!(
        GLOBAL.usage().allocation_calls > before_sdk,
        "SDK provider construction bypassed the process allocator"
    );
    runtime
        .block_on(
            startup
                .0
                .stop()
                .map_err(|error| format!("{error:?}"))?
                .wait(),
        )
        .map_err(|error| format!("{error:?}"))?;
    let owned = owned.try_clone().map_err(|error| format!("{error:?}"))?;
    let providers = owned.borrowed().map_err(|error| format!("{error:?}"))?;
    let scope = InstrumentationScope::builder("prepared-lifecycle-fixture").build();
    let dispatch = OtelBackend::dispatch(&providers, scope.clone(), LogRouting::EffectLogsOnly)
        .map_err(|error| error.to_string())?;
    let metrics = OtelMetricRecorder::new(
        providers
            .try_clone()
            .map_err(|error| format!("{error:?}"))?,
        scope,
        MetricPolicy::new(
            NonZeroUsize::MIN,
            NonZeroUsize::MIN,
            |_| Err(OtelMetricError::InvalidDefinition),
            |labels| Ok(labels.clone()),
        ),
    )
    .map_err(|error| error.to_string())?;
    let backend = OtelBackend::new(OtelBackendConfig {
        dispatch,
        storage: &effect_otel::OtelBackendStorage {
            tracing: &tracing,
            controls: &controls,
        },
        diagnostics,
        providers: providers
            .try_clone()
            .map_err(|error| format!("{error:?}"))?,
        context: OtelContext::default(),
        redaction: Redaction::new(
            |annotations| Ok(annotations.clone()),
            |attributes| Ok(attributes.to_vec()),
            |message| Ok(Arc::from(message)),
        ),
        metrics,
        span_level: tracing::Level::INFO,
    })
    .map_err(|error| format!("{error:?}"))?;
    let span_env = Arc::new(SpanEnv {
        clock: TokioClock::new(runtime.clone()),
        tracer: backend.tracer().map_err(|error| format!("{error:?}"))?,
    });
    let (ready, span_ready) = tokio::sync::oneshot::channel();
    let (release, span_release) = tokio::sync::oneshot::channel();
    let work: Effect<(), String, SpanEnv> = effect_future! { once; body: move |_| async move {
        let _ = ready.send(());
        let _ = span_release.await;
    }, };
    let work = span! { name: "prepared-test-held-span", effect: work };
    runtime.block_on(async {
        let span = tokio::spawn(async move { work.run(span_env).await });
        tokio::time::timeout(Duration::from_secs(5), span_ready)
            .await
            .map_err(|error| error.to_string())?
            .map_err(|error| error.to_string())?;
        let first = owned.close::<()>(&close_storage);
        let mut first = std::pin::pin!(
            first.run_with_frames(
                Arc::new(()),
                run_frames
                    .try_clone()
                    .map_err(|error| format!("{error:?}"))?,
            )
        );
        assert!(
            tokio::time::timeout(Duration::from_millis(100), &mut first)
                .await
                .is_err()
        );
        assert!(!observations.is_shutdown_called());
        assert!(matches!(
            providers.ensure_open(),
            Err(NativeError::ProviderClosed)
        ));
        release
            .send(())
            .map_err(|()| "live span ended early".to_owned())?;
        let span = span.await.map_err(|error| error.to_string())?;
        assert!(matches!(span, Exit::Success(())));
        let first = tokio::time::timeout(Duration::from_secs(5), &mut first)
            .await
            .map_err(|error| error.to_string())?;
        assert!(matches!(first, Exit::Success(())), "{first:?}");
        assert!(matches!(
            owned
                .close::<()>(&close_storage)
                .run_with_frames(
                    Arc::new(()),
                    run_frames
                        .try_clone()
                        .map_err(|error| format!("{error:?}"))?,
                )
                .await,
            Exit::Success(())
        ));
        Ok::<_, String>(())
    })?;
    workers.join();
    assert!(observations.is_shutdown_called());
    assert!(workers.worker_panics().payloads().is_empty());
    assert_eq!(report.deliveries(), 0);
    Ok(())
}

#[derive(Default)]
/// Condition-variable gate used to hold native export in flight during queue-capacity tests.
struct ExportGate {
    /// Shared mutable lifecycle or test-gate state protected by its synchronization primitive.
    state: std::sync::Mutex<(bool, bool)>,
    /// Condition variable waking test threads when the export gate changes state.
    changed: std::sync::Condvar,
}
impl ExportGate {
    /// Enter this adapter’s selected native context and return its restoration guard.
    #[allow(
        clippy::significant_drop_tightening,
        reason = "Condvar::wait_while consumes the MutexGuard atomically"
    )]
    fn enter(&self) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.0 = true;
        self.changed.notify_all();
        let waited = self
            .changed
            .wait_while(state, |state| !state.1)
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        drop(waited);
    }

    /// Wait for export to enter the gate with a bounded test timeout.
    fn wait_entered(&self) -> bool {
        let (state, _) = self
            .changed
            .wait_timeout_while(
                self.state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
                Duration::from_secs(5),
                |state| !state.0,
            )
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let entered = state.0;
        drop(state);
        entered
    }

    /// Release a blocked exporter and wake its waiting native worker.
    fn open(&self) {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .1 = true;
        self.changed.notify_all();
    }
}

#[test]
#[allow(
    clippy::too_many_lines,
    reason = "End-to-end bounded export backpressure and recovery fixture"
)]
/// Verify that blocked trace delivery keeps native queue finite and recovers.
fn blocked_trace_delivery_keeps_native_queue_finite_and_recovers() -> Result<(), String> {
    use effect_otel::{
        ExportBuffer, OwnedProviders, PreparedBatchLimits, PreparedExport, PreparedExportBatch,
        PreparedExportCapacity, PreparedProviderLimits, Signal,
    };
    use opentelemetry::trace::{Span as _, Tracer as _, TracerProvider as _};
    use opentelemetry_sdk::{
        Resource,
        error::OTelSdkError,
        metrics::Temporality,
        trace::{Sampler, SpanLimits},
    };
    use std::sync::atomic::{AtomicUsize, Ordering};

    let runtime = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .map_err(|error| error.to_string())?,
    );
    let memory = provider_memory().map_err(|error| format!("{error:?}"))?;
    let gate = Arc::new(ExportGate::default());
    let entered = gate.clone();
    let calls = Arc::new(AtomicUsize::new(0));
    let sends = calls.clone();
    let capacity = PreparedExportCapacity {
        batches: NonZeroUsize::MIN,
        bytes_per_batch: 8.into(),
    };
    let encode = |batch: PreparedExportBatch<'_>, bytes: &mut ExportBuffer<'_>| {
        if let PreparedExportBatch::Traces { records, .. } = batch
            && !records.is_empty()
        {
            bytes
                .extend(b"trace")
                .map_err(|error| OTelSdkError::InternalFailure(format!("{error:?}")))?;
        }
        Ok(())
    };
    let send = move |signal, bytes: &[u8]| {
        if signal == Signal::Traces && bytes == b"trace" {
            let previous = sends.fetch_add(1, Ordering::Relaxed);
            if previous == 0 {
                entered.enter();
            }
        }
        Ok(())
    };
    let expected = capacity
        .storage_bytes_with_callbacks(&encode, &send)
        .map_err(|error| format!("{error:?}"))?;
    let before = memory
        .usage(REGION)
        .map_err(|error| format!("{error:?}"))?
        .active_payload;
    let export = Arc::new(
        PreparedExport::prepare(&memory, REGION, capacity, encode, send)
            .map_err(|error| format!("{error:?}"))?,
    );
    let after = memory
        .usage(REGION)
        .map_err(|error| format!("{error:?}"))?
        .active_payload;
    assert_eq!(after.get() - before.get(), expected.get());
    let batch = PreparedBatchLimits {
        queue: NonZeroUsize::MIN.saturating_add(1),
        batch: NonZeroUsize::MIN,
        record_bytes: 512.into(),
        interval: Duration::from_secs(1),
        max_export_timeout: Duration::from_secs(5),
        max_concurrent_exports: NonZeroUsize::MIN,
    };
    let limits = PreparedProviderLimits {
        native_access: NonZeroUsize::MIN.saturating_add(1),
        spans: SpanLimits::default(),
        traces: batch,
        logs: batch,
        log_nesting: 4,
        metric_series: NonZeroUsize::MIN,
        metrics_per_export: NonZeroUsize::MIN,
        metric_interval: Duration::from_secs(60),
        temporality: Temporality::Cumulative,
    };
    let factories = ProviderFactories::prepared_export(
        limits,
        Resource::builder_empty().build(),
        Sampler::AlwaysOn,
        export.clone(),
    )
    .map_err(|error| format!("{error:?}"))?;
    let memory = memory.seal();
    let startup = Arc::new(Startup(TokioBlocking::new(
        runtime.clone(),
        AdmissionCapacity::Bounded(NonZeroUsize::MIN),
        Diagnostics::new(
            DiagnosticCapacity::Bounded(NonZeroUsize::MIN),
            DiagnosticOverflow::DiscardNewest,
        ),
    )));
    let policy =
        ShutdownPolicy::new(Duration::from_secs(5), true).map_err(|error| error.to_string())?;
    let owned =
        match runtime.block_on(OwnedProviders::start(factories, policy).run(startup.clone())) {
            Exit::Success(owned) => owned,
            Exit::Fail(error) => return Err(error.to_string()),
            Exit::Die(defect) => return Err(defect.message().to_owned()),
            Exit::Interrupted | Exit::FinalizationFailed(_) => {
                return Err("provider startup did not settle".into());
            }
        };
    let rollback = std::mem::DropGuard::new(gate.clone(), |gate| gate.open());
    let borrowed = owned.borrowed().map_err(|error| format!("{error:?}"))?;
    let tracer = borrowed.tracer().tracer("bounded-export-fixture");
    tracer.start("first").end();
    assert!(gate.wait_entered());
    tracer.start("x".repeat(513)).end();
    for _ in 0..64 {
        tracer.start("queued").end();
    }
    assert_eq!(export.discarded_records(Signal::Traces), 1);
    assert_eq!(calls.load(Ordering::Relaxed), 1);
    drop(rollback);

    let close = runtime.block_on(owned.close().run(startup.clone()));
    assert!(matches!(close, Exit::Success(())), "{close:?}");
    let delivered = calls.load(Ordering::Relaxed);
    assert!(
        (2..=3).contains(&delivered),
        "bounded queue delivered {delivered} batches"
    );
    assert_eq!(export.discarded_batches(Signal::Traces), 0);
    runtime
        .block_on(
            startup
                .0
                .stop()
                .map_err(|error| format!("{error:?}"))?
                .wait(),
        )
        .map_err(|error| format!("{error:?}"))?;
    drop(tracer);
    drop(borrowed);
    drop(owned);
    drop(export);
    assert_eq!(Arc::strong_count(&gate), 1);
    assert_eq!(
        memory
            .usage(REGION)
            .map_err(|error| format!("{error:?}"))?
            .active_payload,
        before,
    );
    Ok(())
}

#[test]
/// Verify that metric registry refuses wide drafts and keeps existing series.
fn metric_registry_refuses_wide_drafts_and_keeps_existing_series() -> Result<(), String> {
    use effect::{
        MetricDescriptor, MetricDomain, MetricKind, MetricLabels, MetricName, MetricRecorder,
        MetricSample, MetricValue,
    };
    use effect_otel::{
        BorrowedProviders, MetricDefinition, NativeInstrumentKind, PreparedOtelMetricCapacity,
    };
    use opentelemetry_sdk::{
        logs::SdkLoggerProvider, metrics::SdkMeterProvider, trace::SdkTracerProvider,
    };

    let memory = provider_memory().map_err(|error| format!("{error:?}"))?;
    let providers = BorrowedProviders::new(
        &SdkTracerProvider::builder().build(),
        &SdkMeterProvider::builder().build(),
        &SdkLoggerProvider::builder().build(),
    )
    .map_err(|error| format!("{error:?}"))?;
    let policy = MetricPolicy::new(
        NonZeroUsize::MIN,
        NonZeroUsize::MIN,
        |_| {
            Ok(MetricDefinition {
                kind: NativeInstrumentKind::CounterU64,
                unit: Arc::from(""),
                latency_unit: None,
            })
        },
        |labels| Ok(labels.clone()),
    );
    let capacity = PreparedOtelMetricCapacity {
        drafts: NonZeroUsize::MIN,
        labels_per_series: NonZeroUsize::MIN,
        label_bytes_per_series: NonZeroUsize::MIN.saturating_add(3),
    };
    let payload = |memory: &effect::memory::Memory<'static>| {
        memory
            .usage(REGION)
            .map(|usage| usage.active_payload)
            .map_err(|error| error.to_string())
    };
    let before = memory
        .usage(REGION)
        .map_err(|error| error.to_string())?
        .active_payload;
    let expected = capacity
        .storage_bytes(&policy)
        .map_err(|error| error.to_string())?;
    let recorder = OtelMetricRecorder::new_prepared(
        providers,
        InstrumentationScope::builder("fixed-series-fixture").build(),
        policy,
        &memory,
        REGION,
        capacity,
    )
    .map_err(|error| error.to_string())?;
    let memory = memory.seal();
    let funded = before
        .checked_add(expected)
        .map_err(|error| error.to_string())?;
    assert_eq!(payload(&memory)?, funded);
    let descriptor = MetricDescriptor::new(
        MetricName::new("fixture.measurements").map_err(|error| error.to_string())?,
        MetricKind::Counter,
        MetricDomain::General,
    );
    let make = |label: &'static str| {
        let labels = MetricLabels::new([(Arc::from("n"), Arc::from(label))].into())
            .map_err(|error| error.to_string())?;
        MetricSample::new(descriptor.clone(), labels, MetricValue::Counter(1))
            .map_err(|error| error.to_string())
    };
    assert!(matches!(
        recorder.record(&make("wide")?),
        Err(OtelMetricError::Memory(
            effect::memory::MemoryError::ValueTooLarge { .. }
        ))
    ));
    recorder
        .record(&make("one")?)
        .map_err(|error| error.to_string())?;
    let retained = recorder.try_clone().map_err(|error| error.to_string())?;
    drop(recorder);
    assert_eq!(payload(&memory)?, funded);
    assert!(matches!(
        retained.record(&make("two")?),
        Err(OtelMetricError::CapacityReached)
    ));
    retained
        .record(&make("one")?)
        .map_err(|error| error.to_string())?;
    drop(retained);
    assert_eq!(payload(&memory)?, before);
    Ok(())
}

#[derive(Debug)]
/// Test propagator whose oversized fields exercise carrier rollback and reuse.
struct CarrierWriter {
    /// Optional second test propagation value used to exceed the staged carrier envelope.
    second: bool,
    /// Test counter tracking when retained propagator ownership retires.
    drops: Arc<std::sync::atomic::AtomicUsize>,
}
impl Drop for CarrierWriter {
    /// Retire this owner’s resources, releasing retained payloads when their last owner leaves.
    fn drop(&mut self) {
        self.drops.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }
}
impl opentelemetry::propagation::TextMapPropagator for CarrierWriter {
    /// Emit the propagator’s fields into the supplied injector.
    fn inject_context(
        &self,
        _: &opentelemetry::Context,
        sink: &mut dyn opentelemetry::propagation::Injector,
    ) {
        sink.set("first", "saved".into());
        if self.second {
            sink.set("second", "refused".into());
        }
    }

    /// Return the extracted context while preserving the caller-supplied parent context.
    fn extract_with_context(
        &self,
        base: &opentelemetry::Context,
        _: &dyn opentelemetry::propagation::Extractor,
    ) -> opentelemetry::Context {
        base.clone()
    }

    /// List the propagation field names understood by this propagator.
    fn fields(&self) -> opentelemetry::propagation::text_map_propagator::FieldIter<'_> {
        opentelemetry::propagation::text_map_propagator::FieldIter::new(&[])
    }
}

#[test]
#[allow(
    clippy::too_many_lines,
    reason = "End-to-end carrier overflow and slot reuse fixture"
)]
/// Verify that oversized carrier does not mutate destination and slot is reusable.
fn oversized_carrier_does_not_mutate_destination_and_slot_is_reusable() -> Result<(), String> {
    use effect_otel::{PreparedPropagationCapacity, PreparedPropagationCarriers, Propagation};

    let drops = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let memory = provider_memory().map_err(|error| format!("{error:?}"))?;
    let layout = std::alloc::Layout::new::<CarrierWriter>()
        .extend(std::alloc::Layout::new::<PreparedPropagationCarriers>())
        .map_err(|error| error.to_string())?
        .0;
    let frames = memory
        .frames(REGION, 3, layout)
        .map_err(|error| error.to_string())?;
    let carriers = frames
        .reserve()
        .map_err(|error| error.to_string())?
        .initialize_shared(
            PreparedPropagationCarriers::prepare(
                &memory,
                REGION,
                PreparedPropagationCapacity {
                    carriers: NonZeroUsize::MIN,
                    fields: NonZeroUsize::MIN,
                    values: NonZeroUsize::MIN,
                    bytes: 20.into(),
                },
            )
            .map_err(|error| format!("{error:?}"))?,
        );
    let _memory = memory.seal();
    let mut headers =
        std::collections::HashMap::<String, String>::from([("existing".into(), "yes".into())]);
    let context = OtelContext::default();
    let refusing = Propagation::new(
        &frames,
        CarrierWriter {
            second: true,
            drops: drops.clone(),
        },
    )
    .map_err(|error| error.to_string())?
    .with_prepared_carriers(carriers.try_clone().map_err(|error| error.to_string())?);
    assert!(refusing.inject(&context, &mut headers).is_err());
    assert_eq!(headers.len(), 1);
    let accepted = Propagation::new(
        &frames,
        CarrierWriter {
            second: false,
            drops: drops.clone(),
        },
    )
    .map_err(|error| error.to_string())?
    .with_prepared_carriers(carriers);
    accepted
        .inject(&context, &mut headers)
        .map_err(|error| error.to_string())?;
    assert_eq!(headers.get("first").map(String::as_str), Some("saved"));
    assert_eq!(headers.get("existing").map(String::as_str), Some("yes"));
    assert!(matches!(
        Propagation::new(
            &frames,
            CarrierWriter {
                second: false,
                drops: Arc::clone(&drops),
            },
        ),
        Err(effect::memory::MemoryError::NoSlot)
    ));
    assert_eq!(
        drops.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "refused input retired once"
    );
    let retained = accepted.try_clone().map_err(|error| error.to_string())?;
    drop(accepted);
    drop(refusing);
    assert_eq!(
        frames.active(),
        2,
        "native propagator and carrier owner both remain live"
    );
    assert_eq!(
        drops.load(std::sync::atomic::Ordering::SeqCst),
        2,
        "alias retained accepted native propagator"
    );
    retained
        .inject(&context, &mut headers)
        .map_err(|error| error.to_string())?;
    drop(retained);
    assert_eq!(frames.active(), 0);
    assert_eq!(
        drops.load(std::sync::atomic::Ordering::SeqCst),
        3,
        "last alias retired native propagator once"
    );
    assert!(
        Propagation::new(
            &frames,
            CarrierWriter {
                second: false,
                drops,
            },
        )
        .is_ok()
    );
    Ok(())
}
