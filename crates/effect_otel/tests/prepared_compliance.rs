//! Exact-fit zero-slack partition demand, control-frame layout, error preservation,
//! prepared logging, framed `Otel::*_in` combinators, and prepared `RequestHooks` tests.

mod fixture {
    use effect::memory::{
        Bytes, FramePool, MemoryError, MemoryPlan, Partition, PreparedMemory, RegionId, SlotLease,
        SlotPool,
    };
    use effect::prepared_provider::{
        PreparedDiagnosticLease, ProviderBudget, ProviderDiagnostic, ProviderDiagnosticSinkLease,
        ProviderNativeEnvelope, ProviderRefusal, ProviderWorkingSet,
    };
    use std::alloc::Layout;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    pub const REGION: RegionId = RegionId::named("provider-fixture");
    pub const NATIVE: ProviderNativeEnvelope = ProviderNativeEnvelope {
        workers: 1,
        stack_bytes: 1024 * 1024,
        contract: "one native worker, one prepared entry, existing borrowed runtime reactor",
    };

    pub fn memory() -> Result<PreparedMemory<'static>, MemoryError> {
        let bytes = Bytes::new(2 * 1024 * 1024);
        let partitions = [Partition {
            id: REGION,
            capacity: bytes,
        }];
        MemoryPlan::new(bytes, &partitions)?
            .metadata(REGION)?
            .prepare()
    }

    struct DiagnosticSink {
        record: SlotLease<'static, Option<ProviderDiagnostic>>,
        delivered: Arc<AtomicUsize>,
    }

    // SAFETY: Checks out a preallocated regional record per delivery and drops it immediately.
    unsafe impl ProviderDiagnosticSinkLease for DiagnosticSink {
        const CONTRACT: &'static str = "preallocated fixture record with immediate counted receipt";

        fn deliver(mut self, event: ProviderDiagnostic) {
            *self.record = Some(event);
            self.delivered.fetch_add(1, Ordering::Relaxed);
            drop(self.record.take());
        }
    }

    pub struct Diagnostics {
        records: SlotPool<'static, Option<ProviderDiagnostic>>,
        frames: FramePool<'static>,
        delivered: Arc<AtomicUsize>,
    }

    impl Diagnostics {
        pub fn prepare(memory: &PreparedMemory<'static>) -> Result<Self, MemoryError> {
            Ok(Self {
                records: memory.slots(REGION, 3, |_| Ok(None))?,
                frames: memory.frames(REGION, 3, Layout::new::<DiagnosticSink>())?,
                delivered: Arc::new(AtomicUsize::new(0)),
            })
        }

        fn reserve(&self) -> Result<PreparedDiagnosticLease, ProviderRefusal> {
            let frame = self.frames.reserve()?;
            let record = self.records.try_checkout()?;
            PreparedDiagnosticLease::new(
                frame,
                DiagnosticSink {
                    record,
                    delivered: Arc::clone(&self.delivered),
                },
            )
        }

        pub fn budget<D: ProviderWorkingSet>(
            &self,
            working_set: D,
        ) -> Result<ProviderBudget<D>, ProviderRefusal> {
            Ok(ProviderBudget {
                working_set,
                notification: self.reserve()?,
                worker_retirement: self.reserve()?,
                execution_retirement: self.reserve()?,
            })
        }
    }
}

use effect::memory::{
    Bytes, MemoryError, MemoryPlan, Partition, PreparedMemory, RegionId, RunFrames,
};
use effect::prepared_provider::{ProviderNativeEnvelope, ProviderWorkingSet};
use effect::{
    AdmissionCapacity, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, EffectConstruction,
    Exit, HasClock, HasTracer, LogLevel, MetricDescriptor, MetricDomain, MetricKind, MetricLabels,
    MetricName, MetricSample, MetricValue, PanicMessageOverflow, PreparedDiagnosticCapacity,
    PreparedDiagnostics, PreparedPanicConfig, PreparedPanicPool, PreparedTraceCapacity,
    PreparedTracePool, Tracer, effect, effect_sync,
};
use effect_otel::{
    BorrowedProviders, KeyValue, LatencyUnit, LogRouting, MetricDefinition, MetricPolicy,
    NativeError, NativeInstrumentKind, Otel, OtelBackend, OtelBackendConfig, OtelBackendStorage,
    OtelContext, OtelMetricError, OtelMetricRecorder, PreparedExport, PreparedExportBatch,
    PreparedExportCapacity, PreparedOtelBackendConfig, PreparedOtelMetricCapacity,
    PreparedOtelRedaction, PreparedOtelSignalCapacity, PreparedPropagationCapacity,
    PreparedPropagationCarriers, PreparedProviderLifecycle, PreparedShutdownWorkers, Propagation,
    ProviderFactories, Redaction, TracingStorage, otel,
};
use effect_tokio::TokioClock;
use effect_tracing::PreparedTracingCapacity;
use opentelemetry::InstrumentationScope;
use opentelemetry::trace::{SpanKind, Status};
use opentelemetry_sdk::logs::{InMemoryLogExporter, SdkLoggerProvider};
use opentelemetry_sdk::metrics::{InMemoryMetricExporter, PeriodicReader, SdkMeterProvider};
use opentelemetry_sdk::propagation::{BaggagePropagator, TraceContextPropagator};
use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider};
use std::alloc::Layout;
use std::mem::{align_of, size_of};
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

const META: RegionId = RegionId::named("compliance-meta");
const DATA: RegionId = RegionId::named("compliance-data");
const CTRL: RegionId = RegionId::named("compliance-ctrl");

/// Prepare a 2-region memory plan where `DATA` has the exact requested capacity (zero slack).
fn exact_data_memory(
    data_bytes: Bytes,
    alignment: usize,
) -> Result<PreparedMemory<'static>, MemoryError> {
    let meta_bytes = Bytes::new(64 * 1024);
    let total = meta_bytes.checked_add(data_bytes)?;
    MemoryPlan::new(
        total,
        &[
            Partition {
                id: META,
                capacity: meta_bytes,
            },
            Partition {
                id: DATA,
                capacity: data_bytes,
            },
        ],
    )?
    .metadata(META)?
    .alignment(alignment.max(align_of::<usize>()))?
    .prepare()
}

/// Prepare a 3-region memory plan with dedicated metadata, control, and exact-capacity `DATA` regions.
fn exact_data_with_controls_memory(
    data_bytes: Bytes,
    ctrl_bytes: Bytes,
    alignment: usize,
) -> Result<PreparedMemory<'static>, MemoryError> {
    let meta_bytes = Bytes::new(64 * 1024);
    let total = meta_bytes
        .checked_add(ctrl_bytes)?
        .checked_add(data_bytes)?;
    MemoryPlan::new(
        total,
        &[
            Partition {
                id: META,
                capacity: meta_bytes,
            },
            Partition {
                id: CTRL,
                capacity: ctrl_bytes,
            },
            Partition {
                id: DATA,
                capacity: data_bytes,
            },
        ],
    )?
    .metadata(META)?
    .alignment(alignment.max(align_of::<usize>()))?
    .prepare()
}

/// Minimal unit working set for exact-fit lifecycle and shutdown demand tests.
struct UnitWork;

// SAFETY: Zero-sized working set performing no auxiliary allocations.
unsafe impl ProviderWorkingSet for UnitWork {
    const CONTRACT: &'static str = "zero-sized unit working set for exact-fit demand tests";
}

fn nonzero(value: usize) -> Result<NonZeroUsize, String> {
    NonZeroUsize::new(value).ok_or_else(|| "expected non-zero test capacity".to_owned())
}

fn default_providers() -> Result<
    (
        SdkTracerProvider,
        SdkMeterProvider,
        SdkLoggerProvider,
        BorrowedProviders,
    ),
    MemoryError,
> {
    let traces = SdkTracerProvider::builder().build();
    let metrics = SdkMeterProvider::builder().build();
    let logs = SdkLoggerProvider::builder().build();
    let borrowed = BorrowedProviders::new(&traces, &metrics, &logs)?;
    Ok((traces, metrics, logs, borrowed))
}

const fn exact_minus_word(bytes: Bytes) -> Bytes {
    Bytes::new(bytes.get().saturating_sub(size_of::<usize>()))
}

#[test]
fn exact_fit_prepared_propagation_capacity_zero_slack() -> Result<(), Box<dyn std::error::Error>> {
    let capacity = PreparedPropagationCapacity {
        carriers: nonzero(2)?,
        fields: nonzero(3)?,
        values: nonzero(4)?,
        bytes: Bytes::new(21),
    };
    let demand = capacity.partition_demand()?;
    assert_eq!(demand.partition_bytes, capacity.partition_bytes()?);
    assert_eq!(demand.storage_bytes, capacity.storage_bytes()?);

    let memory = exact_data_memory(demand.partition_bytes, demand.alignment)?;
    let carriers = PreparedPropagationCarriers::prepare(&memory, DATA, capacity)?;
    let usage = memory.usage(DATA)?;
    assert_eq!(usage.active_backing, demand.partition_bytes);
    assert_eq!(usage.active_payload, demand.storage_bytes);
    drop(carriers);

    let tight = exact_data_memory(exact_minus_word(demand.partition_bytes), demand.alignment)?;
    assert!(PreparedPropagationCarriers::prepare(&tight, DATA, capacity).is_err());

    // Exact control-frame layouts for Propagation and PreparedPropagationCarriers.
    let prop_layout = Propagation::control_frame_layout::<
        opentelemetry::propagation::TextMapCompositePropagator,
    >();
    let carrier_layout = PreparedPropagationCarriers::control_frame_layout();
    let prop_frames = memory.frames(META, 1, prop_layout)?;
    let carrier_frames = memory.frames(META, 1, carrier_layout)?;
    let carriers_for_overflow = PreparedPropagationCarriers::prepare(
        &memory,
        META,
        PreparedPropagationCapacity {
            carriers: NonZeroUsize::MIN,
            fields: NonZeroUsize::MIN,
            values: NonZeroUsize::MIN,
            bytes: Bytes::new(4),
        },
    )?;
    let shared_carriers = carrier_frames
        .reserve()?
        .initialize_shared(carriers_for_overflow);
    let propagation = Propagation::new(
        &prop_frames,
        opentelemetry::propagation::TextMapCompositePropagator::new(vec![
            Box::new(TraceContextPropagator::new()),
            Box::new(BaggagePropagator::new()),
        ]),
    )?
    .with_prepared_carriers(shared_carriers);

    // Overflow preserves distinct MemoryError instead of collapsing to ProviderCapacityFull.
    let mut outbound = std::collections::HashMap::<String, String>::new();
    let ctx = OtelContext::default().with_baggage([opentelemetry::baggage::KeyValueMetadata::new(
        "k",
        "too-long-for-4-bytes",
        opentelemetry::baggage::BaggageMetadata::default(),
    )]);
    let err = propagation.inject(&ctx, &mut outbound);
    assert!(matches!(
        err,
        Err(NativeError::Memory(MemoryError::ValueTooLarge { .. }))
    ));
    Ok(())
}

#[test]
fn exact_fit_prepared_export_capacity_zero_slack() -> Result<(), Box<dyn std::error::Error>> {
    // 1. ZST closures with odd bytes_per_batch.
    let cap_zst = PreparedExportCapacity {
        batches: nonzero(2)?,
        bytes_per_batch: Bytes::new(13),
    };
    let encode_zst = |_batch: PreparedExportBatch<'_>, _buf: &mut effect_otel::ExportBuffer<'_>| {
        Ok::<(), opentelemetry_sdk::error::OTelSdkError>(())
    };
    let send_zst = |_signal: effect_otel::Signal, _bytes: &[u8]| {
        Ok::<(), opentelemetry_sdk::error::OTelSdkError>(())
    };
    let demand_zst = cap_zst.partition_demand_with_callbacks(&encode_zst, &send_zst)?;
    assert_eq!(
        demand_zst.partition_bytes,
        cap_zst.partition_bytes_with_callbacks(&encode_zst, &send_zst)?
    );
    assert_eq!(
        demand_zst.storage_bytes,
        cap_zst.storage_bytes_with_callbacks(&encode_zst, &send_zst)?
    );
    let memory = exact_data_memory(demand_zst.partition_bytes, demand_zst.alignment)?;
    let prepared = PreparedExport::prepare(&memory, DATA, cap_zst, encode_zst, send_zst)?;
    assert_eq!(
        memory.usage(DATA)?.active_backing,
        demand_zst.partition_bytes
    );
    drop(prepared);

    let tight = exact_data_memory(
        exact_minus_word(demand_zst.partition_bytes),
        demand_zst.alignment,
    )?;
    assert!(PreparedExport::prepare(&tight, DATA, cap_zst, encode_zst, send_zst).is_err());

    // 2. Stateful capturing closures with odd bytes_per_batch.
    let cap_cap = PreparedExportCapacity {
        batches: nonzero(3)?,
        bytes_per_batch: Bytes::new(19),
    };
    let encode_tag = 42usize;
    let send_count = Arc::new(AtomicUsize::new(0));
    let send_counter = Arc::clone(&send_count);
    let encode_cap = move |_batch: PreparedExportBatch<'_>,
                           _buf: &mut effect_otel::ExportBuffer<'_>| {
        let _ = encode_tag;
        Ok::<(), opentelemetry_sdk::error::OTelSdkError>(())
    };
    let send_cap = move |_signal: effect_otel::Signal, _bytes: &[u8]| {
        send_counter.fetch_add(1, Ordering::Relaxed);
        Ok::<(), opentelemetry_sdk::error::OTelSdkError>(())
    };
    let demand_cap = cap_cap.partition_demand_with_callbacks(&encode_cap, &send_cap)?;
    let memory = exact_data_memory(demand_cap.partition_bytes, demand_cap.alignment)?;
    let prepared = PreparedExport::prepare(&memory, DATA, cap_cap, encode_cap, send_cap)?;
    assert_eq!(
        memory.usage(DATA)?.active_backing,
        demand_cap.partition_bytes
    );
    drop(prepared);

    let send_counter_tight = Arc::clone(&send_count);
    let tight = exact_data_memory(
        exact_minus_word(demand_cap.partition_bytes),
        demand_cap.alignment,
    )?;
    let encode_cap_tight =
        move |_batch: PreparedExportBatch<'_>, _buf: &mut effect_otel::ExportBuffer<'_>| {
            let _ = encode_tag;
            Ok::<(), opentelemetry_sdk::error::OTelSdkError>(())
        };
    let send_cap_tight = move |_signal: effect_otel::Signal, _bytes: &[u8]| {
        send_counter_tight.fetch_add(1, Ordering::Relaxed);
        Ok::<(), opentelemetry_sdk::error::OTelSdkError>(())
    };
    assert!(
        PreparedExport::prepare(&tight, DATA, cap_cap, encode_cap_tight, send_cap_tight).is_err()
    );
    Ok(())
}

#[test]
fn exact_fit_prepared_otel_metric_capacity_zero_slack() -> Result<(), Box<dyn std::error::Error>> {
    let (_t, _m, _l, providers) = default_providers()?;
    let policy = MetricPolicy::new(
        nonzero(2)?,
        nonzero(3)?,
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
        drafts: nonzero(2)?,
        labels_per_series: nonzero(2)?,
        label_bytes_per_series: nonzero(13)?,
    };
    let demand = capacity.partition_demand(&policy)?;
    assert_eq!(demand.partition_bytes, capacity.partition_bytes(&policy)?);
    assert_eq!(demand.storage_bytes, capacity.storage_bytes(&policy)?);

    let memory = exact_data_memory(demand.partition_bytes, demand.alignment)?;
    let recorder = OtelMetricRecorder::new_prepared(
        providers.try_clone()?,
        InstrumentationScope::builder("exact-fit-metrics").build(),
        policy.clone(),
        &memory,
        DATA,
        capacity,
    )?;
    assert_eq!(memory.usage(DATA)?.active_backing, demand.partition_bytes);
    drop(recorder);

    let tight = exact_data_memory(exact_minus_word(demand.partition_bytes), demand.alignment)?;
    assert!(matches!(
        OtelMetricRecorder::new_prepared(
            providers,
            InstrumentationScope::builder("exact-fit-metrics").build(),
            policy,
            &tight,
            DATA,
            capacity,
        ),
        Err(OtelMetricError::Memory(_))
    ));
    Ok(())
}

fn identity_annotations(
    source: &effect::Annotations,
    output: &mut effect_tracing::PreparedSpanAnnotations<'_>,
) -> Result<(), effect::Defect> {
    for (key, value) in source {
        output.push(key, value).map_err(effect::Defect::from)?;
    }
    Ok(())
}

fn identity_attributes(
    source: &[KeyValue],
    output: &mut effect_otel::PreparedAttributeWriter<'_>,
) -> Result<(), effect::Defect> {
    for item in source {
        output.push(item).map_err(effect::Defect::from)?;
    }
    Ok(())
}

fn minimal_metric_policy() -> MetricPolicy {
    MetricPolicy::new(
        NonZeroUsize::MIN,
        NonZeroUsize::MIN,
        |_| Err(OtelMetricError::InvalidDefinition),
        |labels| Ok(labels.clone()),
    )
}

const fn minimal_metric_capacity() -> PreparedOtelMetricCapacity {
    PreparedOtelMetricCapacity {
        drafts: NonZeroUsize::MIN,
        labels_per_series: NonZeroUsize::MIN,
        label_bytes_per_series: NonZeroUsize::MIN,
    }
}

fn minimal_metric_demand() -> Result<effect_otel::PartitionDemand, MemoryError> {
    minimal_metric_capacity().partition_demand(&minimal_metric_policy())
}

fn prepare_minimal_metrics(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    providers: BorrowedProviders,
    scope: InstrumentationScope,
) -> Result<OtelMetricRecorder, Box<dyn std::error::Error>> {
    Ok(OtelMetricRecorder::new_prepared(
        providers,
        scope,
        minimal_metric_policy(),
        memory,
        region,
        minimal_metric_capacity(),
    )?)
}

/// Prepare a direct `OtelBackend::new_prepared` instance against `memory` (`DATA` region).
fn prepare_direct_signal_backend(
    memory: &PreparedMemory<'static>,
    providers: BorrowedProviders,
    scope_name: &'static str,
    capacity: PreparedOtelSignalCapacity,
) -> Result<OtelBackend, Box<dyn std::error::Error>> {
    let controls = memory.frames(CTRL, 4, OtelBackend::control_frame_layout())?;
    let prepared_diag = PreparedDiagnostics::prepare(
        memory,
        CTRL,
        PreparedDiagnosticCapacity {
            entries: nonzero(2)?,
            messages: nonzero(4)?,
            bytes_per_message: Bytes::new(64),
            snapshots: NonZeroUsize::MIN,
        },
        DiagnosticOverflow::DiscardNewest,
    )?;
    let scope = InstrumentationScope::builder(scope_name).build();
    let dispatch = OtelBackend::dispatch(&providers, scope.clone(), LogRouting::EffectLogsOnly)?;
    let metrics = prepare_minimal_metrics(memory, CTRL, providers.try_clone()?, scope)?;
    let backend = OtelBackend::new_prepared(PreparedOtelBackendConfig {
        dispatch,
        memory,
        region: DATA,
        controls: &controls,
        capacity,
        prepared_redaction: PreparedOtelRedaction::from_functions(
            identity_annotations,
            identity_attributes,
        ),
        redaction: Redaction::new(|a| Ok(a.clone()), |a| Ok(a.to_vec()), |m| Ok(Arc::from(m))),
        diagnostics: Diagnostics::new(
            DiagnosticCapacity::Bounded(NonZeroUsize::MIN),
            DiagnosticOverflow::DiscardNewest,
        ),
        prepared_diagnostics: prepared_diag,
        providers,
        context: OtelContext::default(),
        metrics,
        span_level: tracing::Level::INFO,
        filter_sink: None,
    })?;
    Ok(backend)
}

#[test]
fn exact_fit_prepared_otel_signal_capacity_zero_slack() -> Result<(), Box<dyn std::error::Error>> {
    let (_t, _m, _l, providers) = default_providers()?;
    let capacity = PreparedOtelSignalCapacity {
        tracing: PreparedTracingCapacity {
            spans: nonzero(2)?,
            name_bytes: Bytes::new(17),
            annotations: 2,
            annotation_bytes: Bytes::new(33),
        },
        records: nonzero(2)?,
        record_bytes: Bytes::new(45),
        event_name_bytes: Bytes::new(15),
        attributes: 4,
        links: 2,
    };
    let demand = capacity.partition_demand()?;
    assert_eq!(demand.partition_bytes, capacity.partition_bytes()?);
    assert_eq!(demand.storage_bytes, capacity.storage_bytes()?);

    let metric_demand = minimal_metric_demand()?;
    let ctrl_bytes = Bytes::new(128 * 1024).checked_add(metric_demand.partition_bytes)?;
    let alignment = demand.alignment.max(metric_demand.alignment);

    let memory = exact_data_with_controls_memory(demand.partition_bytes, ctrl_bytes, alignment)?;
    let backend = prepare_direct_signal_backend(
        &memory,
        providers.try_clone()?,
        "exact-fit-signals",
        capacity,
    )?;
    assert_eq!(memory.usage(DATA)?.active_backing, demand.partition_bytes);
    assert_eq!(memory.usage(DATA)?.active_payload, demand.storage_bytes);
    drop(backend);

    // Shrinking DATA by one word must fail.
    let tight = exact_data_with_controls_memory(
        exact_minus_word(demand.partition_bytes),
        ctrl_bytes,
        alignment,
    )?;
    assert!(
        prepare_direct_signal_backend(&tight, providers, "exact-fit-signals-tight", capacity)
            .is_err()
    );
    Ok(())
}

/// Verify exact-fit zero-slack preparation and 1-word tight refusal for one observer count.
fn assert_lifecycle_exact_fit_case(
    workers: &PreparedShutdownWorkers<UnitWork>,
    report: &fixture::Diagnostics,
    additional_observers: usize,
) -> Result<(), Box<dyn std::error::Error>> {
    let demand = PreparedProviderLifecycle::<UnitWork>::partition_demand(additional_observers)?;
    assert_eq!(
        demand.partition_bytes,
        PreparedProviderLifecycle::<UnitWork>::partition_bytes(additional_observers)?
    );
    assert_eq!(
        demand.storage_bytes,
        PreparedProviderLifecycle::<UnitWork>::storage_bytes(additional_observers)?
    );

    let memory = exact_data_memory(demand.partition_bytes, demand.alignment)?;
    let shutdown = workers
        .reserve(report.budget(UnitWork).map_err(|e| format!("{e:?}"))?)
        .map_err(|e| format!("{e:?}"))?;
    let native_access = nonzero(3)?;
    let factories = ProviderFactories::new(
        AdmissionCapacity::Bounded(native_access),
        |builder| Ok(builder.build()),
        |builder| Ok(builder.build()),
        |builder| Ok(builder.build()),
    );
    let lifecycle = PreparedProviderLifecycle::prepare(
        &memory,
        DATA,
        factories,
        native_access,
        additional_observers,
        shutdown,
    )?;
    assert_eq!(memory.usage(DATA)?.active_backing, demand.partition_bytes);
    drop(lifecycle);

    // Shrinking DATA by one word must fail.
    let tight = exact_data_memory(exact_minus_word(demand.partition_bytes), demand.alignment)?;
    let shutdown_tight = workers
        .reserve(report.budget(UnitWork).map_err(|e| format!("{e:?}"))?)
        .map_err(|e| format!("{e:?}"))?;
    let factories_tight = ProviderFactories::new(
        AdmissionCapacity::Unbounded,
        |builder| Ok(builder.build()),
        |builder| Ok(builder.build()),
        |builder| Ok(builder.build()),
    );
    assert!(
        PreparedProviderLifecycle::prepare(
            &tight,
            DATA,
            factories_tight,
            native_access,
            additional_observers,
            shutdown_tight,
        )
        .is_err()
    );
    Ok(())
}

#[test]
fn exact_fit_prepared_provider_lifecycle_and_admission_validation()
-> Result<(), Box<dyn std::error::Error>> {
    let support = fixture::memory()?;
    let report = fixture::Diagnostics::prepare(&support)?;
    let panics = PreparedPanicPool::prepare(
        &support,
        fixture::REGION,
        PreparedPanicConfig {
            slots: PreparedShutdownWorkers::<UnitWork>::PARKED_SHUTDOWN_PANICS * 6,
            bytes_per_message: Bytes::new(128),
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
    )?;
    let mut workers = PreparedShutdownWorkers::<UnitWork>::prepare(
        &support,
        fixture::REGION,
        nonzero(6)?,
        fixture::NATIVE,
        &panics,
    )
    .map_err(|error| format!("{error:?}"))?;

    for additional_observers in [0usize, 2usize] {
        assert_lifecycle_exact_fit_case(&workers, &report, additional_observers)?;
    }

    // Conflicting bounded factory admission is explicitly rejected (no silent clamp).
    let demand = PreparedProviderLifecycle::<UnitWork>::partition_demand(0)?;
    for (factory_bound, native_access) in [(2usize, 4usize), (4usize, 2usize)] {
        let memory = exact_data_memory(demand.partition_bytes, demand.alignment)?;
        let shutdown = workers
            .reserve(report.budget(UnitWork).map_err(|e| format!("{e:?}"))?)
            .map_err(|e| format!("{e:?}"))?;
        let factories = ProviderFactories::new(
            AdmissionCapacity::Bounded(nonzero(factory_bound)?),
            |builder| Ok(builder.build()),
            |builder| Ok(builder.build()),
            |builder| Ok(builder.build()),
        );
        let err = PreparedProviderLifecycle::prepare(
            &memory,
            DATA,
            factories,
            nonzero(native_access)?,
            0,
            shutdown,
        );
        assert!(matches!(err, Err(MemoryError::UnsupportedRunContract)));
    }

    workers.join();
    Ok(())
}

#[test]
fn exact_fit_prepared_shutdown_workers_zero_slack() -> Result<(), Box<dyn std::error::Error>> {
    assert_eq!(
        PreparedShutdownWorkers::<UnitWork>::PARKED_SHUTDOWN_PANICS,
        7
    );

    for (installations, worker_count) in [(1usize, 1usize), (2usize, 2usize)] {
        let installations = nonzero(installations)?;
        let demand =
            PreparedShutdownWorkers::<UnitWork>::partition_demand(installations, worker_count)?;
        assert_eq!(
            demand.partition_bytes,
            PreparedShutdownWorkers::<UnitWork>::partition_bytes(installations, worker_count)?
        );
        assert_eq!(
            demand.storage_bytes,
            PreparedShutdownWorkers::<UnitWork>::storage_bytes(installations, worker_count)?
        );

        let memory = exact_data_with_controls_memory(
            demand.partition_bytes,
            Bytes::new(128 * 1024),
            demand.alignment,
        )?;
        let panics = PreparedPanicPool::prepare(
            &memory,
            CTRL,
            PreparedPanicConfig {
                slots: PreparedShutdownWorkers::<UnitWork>::PARKED_SHUTDOWN_PANICS
                    * installations.get(),
                bytes_per_message: Bytes::new(128),
                overflow: PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let native = ProviderNativeEnvelope {
            workers: worker_count,
            stack_bytes: fixture::NATIVE.stack_bytes,
            contract: fixture::NATIVE.contract,
        };
        let mut workers = PreparedShutdownWorkers::<UnitWork>::prepare(
            &memory,
            DATA,
            installations,
            native,
            &panics,
        )
        .map_err(|error| format!("{error:?}"))?;
        workers.join();

        // Shrinking DATA by one word must fail during preparation.
        let tight = exact_data_with_controls_memory(
            exact_minus_word(demand.partition_bytes),
            Bytes::new(128 * 1024),
            demand.alignment,
        )?;
        let tight_panics = PreparedPanicPool::prepare(
            &tight,
            CTRL,
            PreparedPanicConfig {
                slots: PreparedShutdownWorkers::<UnitWork>::PARKED_SHUTDOWN_PANICS
                    * installations.get(),
                bytes_per_message: Bytes::new(128),
                overflow: PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        assert!(
            PreparedShutdownWorkers::<UnitWork>::prepare(
                &tight,
                DATA,
                installations,
                native,
                &tight_panics,
            )
            .is_err()
        );
    }
    Ok(())
}

/// Verify `PreparedOtelRedaction::control_frame_layout` with stateful closures fits in 1 frame.
fn assert_redaction_control_frame_layout(
    memory: &PreparedMemory<'static>,
) -> Result<(), Box<dyn std::error::Error>> {
    let prefix = 7usize;
    let ann_closure =
        move |source: &effect::Annotations,
              output: &mut effect_tracing::PreparedSpanAnnotations<'_>| {
            let _ = prefix;
            identity_annotations(source, output)
        };
    let attr_closure =
        move |source: &[KeyValue], output: &mut effect_otel::PreparedAttributeWriter<'_>| {
            let _ = prefix;
            identity_attributes(source, output)
        };
    let redaction_layout = PreparedOtelRedaction::control_frame_layout(&ann_closure, &attr_closure);
    let redaction_frames = memory.frames(CTRL, 1, redaction_layout)?;
    let prepared_redaction =
        PreparedOtelRedaction::prepare(&redaction_frames, ann_closure, attr_closure)?;
    assert_eq!(redaction_frames.active(), 1);
    drop(prepared_redaction);
    assert_eq!(redaction_frames.active(), 0);
    Ok(())
}

/// Verify an exact 1-frame pool sized to `logger_prepared_control_frame_layout` succeeds with zero slack.
fn assert_exact_prepared_logger_frame<R, M>(
    memory: &PreparedMemory<'static>,
    tracing: &TracingStorage,
    lp_layout: Layout,
    redact_ann: R,
    redact_msg: M,
) -> Result<(), Box<dyn std::error::Error>>
where
    R: Fn(&effect::PreparedTraceContext, &mut effect::PreparedTraceAnnotations<'_>) -> Result<(), effect::Defect>
        + Send
        + Sync
        + 'static,
    M: Fn(&str, &mut dyn FnMut(&str)) -> Result<(), effect::Defect> + Send + Sync + 'static,
{
    let (_t, _m, _l, providers) = default_providers()?;
    let exact_lp_frames = memory.frames(CTRL, 1, lp_layout)?;
    let scope = InstrumentationScope::builder("exact-lp").build();
    let backend_for_exact_lp = OtelBackend::new(OtelBackendConfig {
        dispatch: OtelBackend::dispatch(&providers, scope.clone(), LogRouting::EffectLogsOnly)?,
        storage: &OtelBackendStorage {
            tracing,
            controls: &exact_lp_frames,
        },
        diagnostics: Diagnostics::new(
            DiagnosticCapacity::Bounded(NonZeroUsize::MIN),
            DiagnosticOverflow::DiscardNewest,
        ),
        providers: providers.try_clone()?,
        context: OtelContext::default(),
        redaction: Redaction::new(|a| Ok(a.clone()), |a| Ok(a.to_vec()), |m| Ok(Arc::from(m))),
        metrics: prepare_minimal_metrics(memory, DATA, providers, scope)?,
        span_level: tracing::Level::INFO,
    })?;
    let exact_trace_pool = PreparedTracePool::prepare(
        memory,
        DATA,
        PreparedTraceCapacity {
            snapshots: 2,
            annotations: 2,
            bytes_per_snapshot: Bytes::new(96),
        },
    )?;
    let _exact_lp = backend_for_exact_lp.logger_prepared(
        LogLevel::Info,
        exact_trace_pool,
        redact_ann,
        redact_msg,
    )?;
    assert_eq!(exact_lp_frames.active(), 1);
    Ok(())
}

#[test]
fn exact_control_frame_layouts_fit_without_slack() -> Result<(), Box<dyn std::error::Error>> {
    let (_t, _m, _l, providers) = default_providers()?;
    let metric_demand = minimal_metric_demand()?;
    let data_bytes =
        Bytes::new(256 * 1024).checked_add(metric_demand.partition_bytes.checked_mul(2)?)?;
    let memory = exact_data_with_controls_memory(
        data_bytes,
        Bytes::new(256 * 1024),
        64usize.max(metric_demand.alignment),
    )?;

    assert_redaction_control_frame_layout(&memory)?;

    // OtelBackend::control_frame_layout covers TracingStorage, PreparedSignals, tracers, loggers.
    let envelope = OtelBackend::control_frame_layout();
    for layout in [
        TracingStorage::control_frame_layout(),
        OtelBackend::prepared_signals_control_frame_layout(),
        OtelBackend::tracer_control_frame_layout(),
        OtelBackend::tracer_prepared_control_frame_layout(),
        OtelBackend::logger_control_frame_layout(),
    ] {
        assert!(envelope.size() >= layout.size());
        assert!(envelope.align() >= layout.align());
    }

    // Exact logger_prepared_control_frame_layout fits OtelBackend::logger_prepared in 1 frame.
    let redact_ann = |source: &effect::PreparedTraceContext,
                      output: &mut effect::PreparedTraceAnnotations<'_>| {
        for (k, v) in source.annotations() {
            output.push(k, v).map_err(effect::Defect::from)?;
        }
        Ok(())
    };
    let redact_msg = |msg: &str, emit: &mut dyn FnMut(&str)| {
        emit(msg);
        Ok(())
    };
    let lp_layout = OtelBackend::logger_prepared_control_frame_layout(&redact_ann, &redact_msg);
    let ctrl_layout = Layout::from_size_align(
        envelope.size().max(lp_layout.size()),
        envelope.align().max(lp_layout.align()),
    )?;
    let controls = memory.frames(CTRL, 5, ctrl_layout)?;
    let tracing = TracingStorage::prepare(&controls, &memory, DATA, NonZeroUsize::MIN)?;
    let trace_pool = PreparedTracePool::prepare(
        &memory,
        DATA,
        PreparedTraceCapacity {
            snapshots: 2,
            annotations: 4,
            bytes_per_snapshot: Bytes::new(128),
        },
    )?;
    let scope = InstrumentationScope::builder("layout-fixture").build();
    let dispatch = OtelBackend::dispatch(&providers, scope.clone(), LogRouting::EffectLogsOnly)?;
    let metrics = prepare_minimal_metrics(&memory, DATA, providers.try_clone()?, scope)?;
    let backend = OtelBackend::new(OtelBackendConfig {
        dispatch,
        storage: &OtelBackendStorage {
            tracing: &tracing,
            controls: &controls,
        },
        diagnostics: Diagnostics::new(
            DiagnosticCapacity::Bounded(NonZeroUsize::MIN),
            DiagnosticOverflow::DiscardNewest,
        ),
        providers,
        context: OtelContext::default(),
        redaction: Redaction::new(|a| Ok(a.clone()), |a| Ok(a.to_vec()), |m| Ok(Arc::from(m))),
        metrics,
        span_level: tracing::Level::DEBUG,
    })?;
    assert_eq!(backend.span_level(), tracing::Level::DEBUG);
    let _ordinary_tracer = backend.tracer()?;
    let _ordinary_logger = backend.logger(LogLevel::Info)?;
    let _prepared_logger =
        backend.logger_prepared(LogLevel::Info, trace_pool, redact_ann, redact_msg)?;

    assert_exact_prepared_logger_frame(&memory, &tracing, lp_layout, redact_ann, redact_msg)
}

/// Test environment for prepared logger and `Otel::*_in` framed combinator verification.
struct FramedEnv {
    clock: TokioClock,
    tracer: Tracer,
    otel: OtelBackend,
}

impl HasClock for FramedEnv {
    type Clock = TokioClock;
    fn clock(&self) -> &Self::Clock {
        &self.clock
    }
}

impl HasTracer for FramedEnv {
    fn tracer(&self) -> &Tracer {
        &self.tracer
    }
}

impl effect_otel::HasOtel for FramedEnv {
    fn otel(&self) -> &OtelBackend {
        &self.otel
    }
}

/// Build the metric policy used by `prepared_logger_and_otel_in_combinators_framed`.
fn framed_combinator_metric_policy() -> Result<MetricPolicy, Box<dyn std::error::Error>> {
    Ok(MetricPolicy::new(
        nonzero(4)?,
        nonzero(4)?,
        |descriptor| {
            let (kind, unit, latency_unit) = match descriptor.kind() {
                MetricKind::Counter => (NativeInstrumentKind::CounterU64, "{item}", None),
                MetricKind::Gauge => (NativeInstrumentKind::GaugeI64, "{level}", None),
                MetricKind::Latency => (
                    NativeInstrumentKind::HistogramU64,
                    "ns",
                    Some(LatencyUnit::Nanoseconds),
                ),
            };
            Ok(MetricDefinition {
                kind,
                unit: Arc::from(unit),
                latency_unit,
            })
        },
        |labels| Ok(labels.clone()),
    ))
}

/// Build the prepared `OtelBackend` + `Logger` used by `prepared_logger_and_otel_in_combinators_framed`.
fn build_framed_combinator_backend(
    memory: &PreparedMemory<'static>,
    controls: &effect::memory::FramePool<'static>,
    providers: BorrowedProviders,
) -> Result<(OtelBackend, effect::Logger), Box<dyn std::error::Error>> {
    let prepared_diag = PreparedDiagnostics::prepare(
        memory,
        CTRL,
        PreparedDiagnosticCapacity {
            entries: nonzero(8)?,
            messages: nonzero(16)?,
            bytes_per_message: Bytes::new(128),
            snapshots: NonZeroUsize::MIN,
        },
        DiagnosticOverflow::DiscardNewest,
    )?;
    let signal_cap = PreparedOtelSignalCapacity {
        tracing: PreparedTracingCapacity {
            spans: nonzero(4)?,
            name_bytes: Bytes::new(64),
            annotations: 4,
            annotation_bytes: Bytes::new(128),
        },
        records: nonzero(4)?,
        record_bytes: Bytes::new(512),
        event_name_bytes: Bytes::new(64),
        attributes: 8,
        links: 2,
    };
    let scope = InstrumentationScope::builder("framed-otel-test").build();
    let dispatch = OtelBackend::dispatch(&providers, scope.clone(), LogRouting::EffectLogsOnly)?;
    let metrics = OtelMetricRecorder::new_prepared(
        providers.try_clone()?,
        scope,
        framed_combinator_metric_policy()?,
        memory,
        DATA,
        PreparedOtelMetricCapacity {
            drafts: nonzero(2)?,
            labels_per_series: nonzero(4)?,
            label_bytes_per_series: nonzero(64)?,
        },
    )?;
    let redaction =
        PreparedOtelRedaction::prepare(controls, identity_annotations, identity_attributes)?;
    let backend = OtelBackend::new_prepared(PreparedOtelBackendConfig {
        dispatch,
        memory,
        region: DATA,
        controls,
        capacity: signal_cap,
        prepared_redaction: redaction,
        redaction: Redaction::new(|a| Ok(a.clone()), |a| Ok(a.to_vec()), |m| Ok(Arc::from(m))),
        diagnostics: Diagnostics::new(
            DiagnosticCapacity::Bounded(nonzero(8)?),
            DiagnosticOverflow::DiscardNewest,
        ),
        prepared_diagnostics: prepared_diag,
        providers,
        context: OtelContext::default(),
        metrics,
        span_level: tracing::Level::INFO,
        filter_sink: None,
    })?;
    let trace_pool = PreparedTracePool::prepare(
        memory,
        DATA,
        PreparedTraceCapacity {
            snapshots: 4,
            annotations: 4,
            bytes_per_snapshot: Bytes::new(192),
        },
    )?;
    let prepared_logger = backend.logger_prepared(
        LogLevel::Info,
        trace_pool,
        |source, out| {
            for (k, v) in source.annotations() {
                out.push(k, v).map_err(effect::Defect::from)?;
            }
            Ok(())
        },
        |msg, emit| {
            emit(if msg == "secret" { "[redacted]" } else { msg });
            Ok(())
        },
    )?;
    Ok((backend, prepared_logger))
}

/// Append the final context check, prepared log emission, and `Otel::log_in` step.
fn append_framed_log_and_context_step(
    storage: &EffectConstruction<FramedEnv, NativeError>,
    prefix: effect::Effect<(), NativeError, FramedEnv>,
    prepared_logger: &effect::Logger,
) -> Result<effect::Effect<bool, NativeError, FramedEnv>, MemoryError> {
    let inner_logger = prepared_logger.try_clone()?;
    let s7 = storage.try_clone()?;
    let s8 = storage.try_clone()?;
    let s9 = storage.try_clone()?;
    let step = effect! {
        bind;
        storage: storage,
        program: prefix,
        body: move |()| Otel::current_context_in(&s7),
    };
    Ok(effect! {
        bind;
        storage: storage,
        program: step,
        body: move |ctx: OtelContext| {
            let valid = ctx.span_context().is_valid();
            inner_logger.emit(effect::LogEvent {
                level: LogLevel::Info,
                message: Arc::from("secret"),
                context: effect::TraceContext::default(),
            });
            let log_prog = Otel::log_in(&s8, LogLevel::Info, "framed.log");
            let s9_inner = match s9.try_clone() {
                Ok(s) => s,
                Err(e) => {
                    return effect::effect_from_result! {
                        once;
                        storage: &s8,
                        result: Err::<bool, _>(e),
                        on_error: NativeError::Memory,
                    };
                }
            };
            effect! {
                bind;
                storage: &s8,
                program: log_prog,
                body: move |()| effect_sync! { storage: &s9_inner, body: move || valid, },
            }
        },
    })
}

/// Build the nested framed `Otel::*_in` combinator program exercising tags, events, status, metrics, and logs.
fn build_framed_combinator_body(
    storage: &EffectConstruction<FramedEnv, NativeError>,
    prepared_logger: &effect::Logger,
    metric_descriptor: MetricDescriptor,
) -> Result<effect::Effect<bool, NativeError, FramedEnv>, MemoryError> {
    let s0 = storage.try_clone()?;
    let s1 = storage.try_clone()?;
    let s2 = storage.try_clone()?;
    let s3 = storage.try_clone()?;
    let s4 = storage.try_clone()?;
    let s5 = storage.try_clone()?;
    let s6 = storage.try_clone()?;
    let step = effect! {
        bind;
        storage: storage,
        program: Otel::tag_in(storage, "mode", "prepared"),
        body: move |()| Otel::tag_bool_in(&s0, "framed", true),
    };
    let step = effect! {
        bind;
        storage: storage,
        program: step,
        body: move |()| Otel::tag_int_in(&s1, "items", 5),
    };
    let step = effect! {
        bind;
        storage: storage,
        program: step,
        body: move |()| Otel::tag_number_in(&s2, "ratio", 0.5),
    };
    let step = effect! {
        bind;
        storage: storage,
        program: step,
        body: move |()| Otel::event_with_in(&s3, "framed.evt", vec![KeyValue::new("ok", true)]),
    };
    let step = effect! {
        bind;
        storage: storage,
        program: step,
        body: move |()| Otel::status_in(&s4, Status::Ok),
    };
    let step = effect! {
        bind;
        storage: storage,
        program: step,
        body: move |()| Otel::count_in(&s5, "framed.count", 2),
    };
    let step = effect! {
        bind;
        storage: storage,
        program: step,
        body: move |()| match MetricSample::new(
            metric_descriptor.clone(),
            MetricLabels::default(),
            MetricValue::Counter(3),
        ) {
            Ok(sample) => otel! { record_metric; storage: &s6, sample: sample, },
            Err(error) => effect::effect_from_result! {
                once;
                storage: &s6,
                result: Err::<(), _>(NativeError::Native(effect::Defect::new(
                    error.to_string(),
                ))),
            },
        },
    };
    append_framed_log_and_context_step(storage, step, prepared_logger)
}

/// Assert spans, logs, and metrics exported by `prepared_logger_and_otel_in_combinators_framed`.
fn assert_framed_combinator_exports(
    spans: &InMemorySpanExporter,
    logs: &InMemoryLogExporter,
    metrics_exp: &InMemoryMetricExporter,
) -> Result<(), Box<dyn std::error::Error>> {
    let finished_spans = spans.get_finished_spans()?;
    let root = finished_spans
        .iter()
        .find(|span| span.name == "framed.root")
        .ok_or("missing framed.root span")?;
    assert!(matches!(root.status, Status::Ok));
    assert!(root.events.events.iter().any(|ev| ev.name == "framed.evt"));

    let emitted_logs = logs.get_emitted_logs()?;
    assert!(emitted_logs.len() >= 2);
    assert!(emitted_logs.iter().any(|log| {
        log.record.trace_context().map(|c| c.span_id) == Some(root.span_context.span_id())
    }));

    let exported_metrics = metrics_exp.get_finished_metrics()?;
    let has_metric = |name: &str| {
        exported_metrics
            .iter()
            .flat_map(opentelemetry_sdk::metrics::data::ResourceMetrics::scope_metrics)
            .flat_map(opentelemetry_sdk::metrics::data::ScopeMetrics::metrics)
            .any(|metric| metric.name() == name)
    };
    assert!(has_metric("framed.count"));
    assert!(has_metric("framed.samples"));
    Ok(())
}

#[test]
fn prepared_logger_and_otel_in_combinators_framed() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?,
    );
    let spans = InMemorySpanExporter::default();
    let logs = InMemoryLogExporter::default();
    let metrics_exp = InMemoryMetricExporter::default();
    let trace_provider = SdkTracerProvider::builder()
        .with_simple_exporter(spans.clone())
        .build();
    let meter_provider = SdkMeterProvider::builder()
        .with_reader(
            PeriodicReader::builder(metrics_exp.clone())
                .with_interval(Duration::from_secs(3600))
                .build(),
        )
        .build();
    let log_provider = SdkLoggerProvider::builder()
        .with_simple_exporter(logs.clone())
        .build();
    let providers = BorrowedProviders::new(&trace_provider, &meter_provider, &log_provider)?;

    let memory =
        exact_data_with_controls_memory(Bytes::new(768 * 1024), Bytes::new(512 * 1024), 64)?;
    let controls = memory.frames(CTRL, 64, Layout::from_size_align(4096, 64)?)?;
    let work = memory.frames(DATA, 64, Layout::from_size_align(4096, 64)?)?;
    let cleanup = memory.frames(DATA, 32, Layout::from_size_align(4096, 64)?)?;
    let run_frames = RunFrames::new(work, cleanup)?.with_cancellation(&memory, DATA, 8, 8)?;
    let (backend, prepared_logger) =
        build_framed_combinator_backend(&memory, &controls, providers)?;
    let tracer = backend.tracer()?;
    let storage: EffectConstruction<FramedEnv, NativeError> = effect! {
        construction;
        pool: &controls,
        on_capacity: NativeError::Memory,
    }?;
    let _sealed = memory.seal();

    let env = Arc::new(FramedEnv {
        clock: TokioClock::new(runtime.clone()),
        tracer,
        otel: backend,
    });
    let metric_descriptor = MetricDescriptor::new(
        MetricName::new("framed.samples")?,
        MetricKind::Counter,
        MetricDomain::General,
    );
    let body = build_framed_combinator_body(&storage, &prepared_logger, metric_descriptor)?;
    let program = Otel::instrument_in(
        &storage,
        otel! {
            storage: &storage,
            name: "framed.root",
            kind: SpanKind::Internal,
            effect: body,
        },
    );
    let exit = runtime.block_on(program.run_with_frames(env.clone(), run_frames.try_clone()?));
    assert!(matches!(exit, Exit::Success(true)), "unexpected exit: {exit:?}");

    let provider_check = Otel::use_providers_in(&storage, |borrowed| {
        borrowed.ensure_open()?;
        Ok(42usize)
    });
    let provider_exit =
        runtime.block_on(provider_check.run_with_frames(env.clone(), run_frames.try_clone()?));
    assert!(matches!(provider_exit, Exit::Success(42)));

    let enveloped = otel! {
        envelope;
        storage: &storage,
        context: OtelContext::default(),
        program: Otel::current_context_in(&storage),
    };
    let envelope_exit = runtime.block_on(enveloped.run_with_frames(env, run_frames));
    assert!(matches!(envelope_exit, Exit::Success(_)));

    trace_provider.force_flush()?;
    meter_provider.force_flush()?;
    log_provider.force_flush()?;
    assert_framed_combinator_exports(&spans, &logs, &metrics_exp)?;

    log_provider.shutdown()?;
    trace_provider.shutdown()?;
    meter_provider.shutdown()?;
    Ok(())
}

#[cfg(feature = "server")]
mod prepared_server_fixture {
    use super::*;
    use effect_otel::server::{PreparedRequestSpan, RequestHooks, RequestObservation};
    use effect_server::{
        BodyPolicy, HostPolicy, HttpProtocols, ServerError, endpoint, reply, router, server,
    };
    use effect_tokio::{TokioBlocking, TokioProviders, TokioTasks};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Debug)]
    pub enum AppError {
        Server(ServerError),
        Otel(NativeError),
    }

    impl std::fmt::Display for AppError {
        fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            match self {
                Self::Server(error) => write!(f, "server: {error:?}"),
                Self::Otel(error) => write!(f, "otel: {error}"),
            }
        }
    }

    #[derive(effect_server::EffectEnvironment)]
    #[effect_environment(
        tokio = self.runtime.handle(),
        server_error(error = AppError, map = AppError::Server),
        clock(provider = TokioClock, get = &self.clock),
        tracer = tracer,
        otel = otel,
        cancellation = cancellation,
        task_spawner(provider = TokioTasks, get = &self.tasks),
        blocking_executor(provider = TokioBlocking, get = &self.blocking),
    )]
    pub struct ServerEnv {
        pub runtime: Arc<tokio::runtime::Runtime>,
        pub tasks: TokioTasks,
        pub blocking: TokioBlocking,
        pub clock: Arc<TokioClock>,
        pub tracer: Tracer,
        pub otel: effect::memory::RegionalOwner<OtelBackend, effect::memory::RegionAllocator<'static>>,
        pub cancellation: effect::Cancellation,
    }

    impl ServerEnv {
        pub fn try_clone(&self) -> Result<Self, MemoryError> {
            Ok(Self {
                runtime: Arc::clone(&self.runtime),
                tasks: self.tasks.try_clone()?,
                blocking: self.blocking.try_clone()?,
                clock: Arc::clone(&self.clock),
                tracer: self.tracer.try_clone()?,
                otel: self.otel.try_clone()?,
                cancellation: self.cancellation.try_clone()?,
            })
        }
    }

    pub struct PreparedHooksRuntime {
        pub runtime: Arc<tokio::runtime::Runtime>,
        pub root: Arc<ServerEnv>,
        pub storage: EffectConstruction<ServerEnv, AppError>,
        pub execution: effect::PreparedScopedExecution<AppError>,
        pub run_frames: RunFrames,
        pub observed_count: Arc<AtomicUsize>,
        pub prepared_hooks: RequestHooks<AppError, ServerEnv>,
        pub propagation: Propagation,
        pub _scope_pool: effect::PreparedScopePool<AppError>,
        pub _sealed: effect::memory::Memory<'static>,
    }

    struct ServerScopes {
        run_frames: RunFrames,
        scope_pool: effect::PreparedScopePool<AppError>,
        execution: effect::PreparedScopedExecution<AppError>,
    }

    struct HooksAndPropagation {
        observed_count: Arc<AtomicUsize>,
        prepared_hooks: RequestHooks<AppError, ServerEnv>,
        propagation: Propagation,
    }

    fn prepare_server_scopes(
        memory: &PreparedMemory<'static>,
    ) -> Result<ServerScopes, Box<dyn std::error::Error>> {
        let work = memory.frames(DATA, 256, Layout::from_size_align(16384, 64)?)?;
        let cleanup = memory.frames(DATA, 256, Layout::from_size_align(16384, 64)?)?;
        let run_frames = RunFrames::new(work, cleanup)?
            .with_cancellation(memory, DATA, 32, 16)?
            .with_child_cancellation_groups(memory, DATA, 32, 16, nonzero(8)?, nonzero(8)?)?;
        let cleanup_cfg = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::<AppError>::prepare(memory, DATA, 64, 16)?,
            memory.frames(
                DATA,
                64,
                effect::PreparedCleanupPool::<AppError>::frame_layout(),
            )?,
        );
        let scope_panics = PreparedPanicPool::prepare(
            memory,
            DATA,
            PreparedPanicConfig {
                slots: 64,
                bytes_per_message: Bytes::new(256),
                overflow: PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let scope_callbacks = memory.frames(DATA, 128, Layout::from_size_align(4096, 64)?)?;
        let scope_pool: effect::PreparedScopePool<AppError> = effect::effect_scope! {
            prepare_pool;
            memory: memory,
            metadata: DATA,
            scopes: 16,
            limits: effect::PreparedScopeLimits {
                finalizers: 16,
                segments: 4,
            },
            panic_diagnostics: scope_panics,
            callbacks: scope_callbacks,
            cleanup: cleanup_cfg,
        }?;
        let execution = effect::effect_scope! {
            prepare_execution;
            scopes: &scope_pool,
            frames: &run_frames,
        }?;
        Ok(ServerScopes {
            run_frames,
            scope_pool,
            execution,
        })
    }

    fn prepare_hooks_and_propagation(
        memory: &PreparedMemory<'static>,
        storage: &EffectConstruction<ServerEnv, AppError>,
    ) -> Result<HooksAndPropagation, Box<dyn std::error::Error>> {
        let observed_count = Arc::new(AtomicUsize::new(0));
        let observed_counter = Arc::clone(&observed_count);
        let observe_storage = storage.try_clone()?;
        let metadata_cb = |req: &effect_server::Request,
                           emit: &mut dyn FnMut(PreparedRequestSpan<'_>)| {
            let attrs = [KeyValue::new(
                "http.method",
                req.method().as_str().to_owned(),
            )];
            emit(PreparedRequestSpan {
                name: "prepared.ping",
                attributes: &attrs,
            });
        };
        let observe_cb = move |_summary: RequestObservation| {
            let counter = Arc::clone(&observed_counter);
            effect_sync! {
                storage: &observe_storage,
                body: move || {
                    counter.fetch_add(1, Ordering::SeqCst);
                },
            }
        };
        let hooks_layout =
            RequestHooks::<AppError, ServerEnv>::control_frame_layout(&metadata_cb, &observe_cb);
        let hooks_frames = memory.frames(CTRL, 1, hooks_layout)?;
        let prepared_hooks = RequestHooks::new_prepared(
            &hooks_frames,
            storage,
            Arc::from("server.request"),
            metadata_cb,
            observe_cb,
            AppError::Otel,
        )?;
        assert_eq!(hooks_frames.active(), 1);

        let prop_frames = memory.frames(
            CTRL,
            2,
            Layout::from_size_align(
                Propagation::control_frame_layout::<TraceContextPropagator>()
                    .size()
                    .max(PreparedPropagationCarriers::control_frame_layout().size()),
                Propagation::control_frame_layout::<TraceContextPropagator>()
                    .align()
                    .max(PreparedPropagationCarriers::control_frame_layout().align()),
            )?,
        )?;
        let carriers = prop_frames
            .reserve()?
            .initialize_shared(PreparedPropagationCarriers::prepare(
                memory,
                DATA,
                PreparedPropagationCapacity {
                    carriers: nonzero(2)?,
                    fields: nonzero(8)?,
                    values: nonzero(8)?,
                    bytes: Bytes::new(256),
                },
            )?);
        let propagation = Propagation::new(&prop_frames, TraceContextPropagator::new())?
            .with_prepared_carriers(carriers);
        Ok(HooksAndPropagation {
            observed_count,
            prepared_hooks,
            propagation,
        })
    }

    fn prepare_hooks_otel_backend(
        memory: &PreparedMemory<'static>,
        controls: &effect::memory::FramePool<'static>,
        providers: BorrowedProviders,
        diagnostics: &Diagnostics,
    ) -> Result<OtelBackend, Box<dyn std::error::Error>> {
        let prepared_diag = PreparedDiagnostics::prepare(
            memory,
            CTRL,
            PreparedDiagnosticCapacity {
                entries: nonzero(8)?,
                messages: nonzero(16)?,
                bytes_per_message: Bytes::new(128),
                snapshots: NonZeroUsize::MIN,
            },
            DiagnosticOverflow::DiscardNewest,
        )?;
        let scope = InstrumentationScope::builder("prepared-hooks-test").build();
        let dispatch = OtelBackend::dispatch(&providers, scope.clone(), LogRouting::EffectLogsOnly)?;
        let metrics = prepare_minimal_metrics(memory, CTRL, providers.try_clone()?, scope)?;
        Ok(OtelBackend::new_prepared(PreparedOtelBackendConfig {
            dispatch,
            memory,
            region: DATA,
            controls,
            capacity: PreparedOtelSignalCapacity {
                tracing: PreparedTracingCapacity {
                    spans: nonzero(4)?,
                    name_bytes: Bytes::new(64),
                    annotations: 4,
                    annotation_bytes: Bytes::new(128),
                },
                records: nonzero(4)?,
                record_bytes: Bytes::new(512),
                event_name_bytes: Bytes::new(64),
                attributes: 8,
                links: 2,
            },
            prepared_redaction: PreparedOtelRedaction::from_functions(
                identity_annotations,
                identity_attributes,
            ),
            redaction: Redaction::new(|a| Ok(a.clone()), |a| Ok(a.to_vec()), |m| Ok(Arc::from(m))),
            diagnostics: diagnostics.clone(),
            prepared_diagnostics: prepared_diag,
            providers,
            context: OtelContext::default(),
            metrics,
            span_level: tracing::Level::INFO,
            filter_sink: None,
        })?)
    }

    pub fn build_prepared_hooks_runtime(
        providers: BorrowedProviders,
    ) -> Result<PreparedHooksRuntime, Box<dyn std::error::Error>> {
        let runtime = Arc::new(
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()?,
        );
        let metric_demand = minimal_metric_demand()?;
        let ctrl_bytes = Bytes::new(512 * 1024).checked_add(metric_demand.partition_bytes)?;
        let memory = exact_data_with_controls_memory(
            Bytes::new(16 * 1024 * 1024),
            ctrl_bytes,
            64usize.max(metric_demand.alignment),
        )?;
        let controls = memory.frames(CTRL, 64, Layout::from_size_align(4096, 64)?)?;
        let recipes = memory.frames(DATA, 128, Layout::from_size_align(8192, 64)?)?;
        let ServerScopes {
            run_frames,
            scope_pool,
            execution,
        } = prepare_server_scopes(&memory)?;
        let storage: EffectConstruction<ServerEnv, AppError> = effect! {
            construction;
            pool: &recipes,
            on_capacity: |err| AppError::Otel(NativeError::Memory(err)),
        }?;
        let diagnostics = Diagnostics::new(
            DiagnosticCapacity::Bounded(nonzero(8)?),
            DiagnosticOverflow::DiscardNewest,
        );
        let otel_backend =
            prepare_hooks_otel_backend(&memory, &controls, providers, &diagnostics)?;
        let tracer = otel_backend.tracer()?;
        let otel = effect::memory::RegionalOwner::try_new_in(otel_backend, memory.allocator(CTRL)?)?;
        let TokioProviders {
            tasks,
            blocking,
            clock,
        } = TokioProviders::new(
            runtime.clone(),
            AdmissionCapacity::Unbounded,
            AdmissionCapacity::Unbounded,
            diagnostics,
        )
        .map_err(|e| e.message().to_owned())?;
        let root = Arc::new(ServerEnv {
            runtime: runtime.clone(),
            tasks,
            blocking,
            clock: Arc::new(clock),
            tracer,
            otel,
            cancellation: effect::Cancellation::try_new()?,
        });
        let HooksAndPropagation {
            observed_count,
            prepared_hooks,
            propagation,
        } = prepare_hooks_and_propagation(&memory, &storage)?;
        let sealed = memory.seal();
        Ok(PreparedHooksRuntime {
            runtime,
            root,
            storage,
            execution,
            run_frames,
            observed_count,
            prepared_hooks,
            propagation,
            _scope_pool: scope_pool,
            _sealed: sealed,
        })
    }

    pub fn build_base_ping_server(
        root: &Arc<ServerEnv>,
    ) -> Result<effect_server::Server<AppError, ServerEnv>, Box<dyn std::error::Error>> {
        let ping = endpoint! {
            reply! { text("pong".into()); }
        };
        let routes = router! {
            get("/ping", ping);
        };
        let policy = server! {
            policy;
            body_policy: BodyPolicy {
                frames: NonZeroUsize::MIN,
                chunk_bytes: nonzero(256)?,
            },
            host_policy: HostPolicy {
                drain: Duration::from_secs(5),
            },
            native_error: AppError::Server,
            on_error: |_| effect_sync! { body: || reply! { text("err".into()); }, },
        };
        let selected_root = Arc::clone(root);
        let listen: std::net::SocketAddr = "127.0.0.1:0".parse()?;
        Ok(server! {
            policy: policy,
            environment: move |request: effect_server::Request| {
                let projected = selected_root.try_clone().and_then(|mut env| {
                    env.cancellation = request.cancellation().try_clone()?;
                    Ok(Arc::new(env))
                });
                effect::effect_from_result! {
                    once;
                    result: projected,
                    on_error: |error| AppError::Otel(NativeError::Memory(error)),
                }
            },
            listen: listen,
            protocols: HttpProtocols::Http1,
            routes: routes,
        }?)
    }

    pub async fn send_loopback_ping(
        addr: std::net::SocketAddr,
        traceparent: String,
    ) -> Result<(), ServerError> {
        let mut stream = tokio::net::TcpStream::connect(addr)
            .await
            .map_err(ServerError::Io)?;
        let request_bytes = format!(
            "GET /ping HTTP/1.1\r\nHost: {addr}\r\nTraceparent: {traceparent}\r\nConnection: close\r\n\r\n"
        );
        stream
            .write_all(request_bytes.as_bytes())
            .await
            .map_err(ServerError::Io)?;
        let mut response = Vec::new();
        stream
            .read_to_end(&mut response)
            .await
            .map_err(ServerError::Io)?;
        let text =
            String::from_utf8(response).map_err(|e| ServerError::Invalid(e.to_string()))?;
        assert!(
            text.starts_with("HTTP/1.1 200 OK"),
            "unexpected response: {text}"
        );
        assert!(text.ends_with("\r\n\r\npong"), "unexpected body: {text}");
        Ok(())
    }
}

#[cfg(feature = "server")]
#[test]
fn prepared_request_hooks_zero_heap_span_and_install_contract()
-> Result<(), Box<dyn std::error::Error>> {
    use effect_otel::server::{RequestHooks, RequestSpan};
    use effect_server::server;
    use prepared_server_fixture::{
        AppError, build_base_ping_server, build_prepared_hooks_runtime, send_loopback_ping,
    };

    let spans = InMemorySpanExporter::default();
    let trace_provider = SdkTracerProvider::builder()
        .with_simple_exporter(spans.clone())
        .build();
    let metrics_provider = SdkMeterProvider::builder().build();
    let logs = SdkLoggerProvider::builder().build();
    let providers = BorrowedProviders::new(&trace_provider, &metrics_provider, &logs)?;

    let rt = build_prepared_hooks_runtime(providers)?;
    let base_server = build_base_ping_server(&rt.root)?;

    // Verify install_prepared rejects ordinary RequestHooks::new.
    let ordinary_hooks = RequestHooks::new(
        &rt.storage,
        |_| RequestSpan {
            name: Arc::from("ordinary"),
            attributes: Vec::new(),
        },
        |_| effect_sync! { body: || (), },
        AppError::Otel,
    )?;
    assert!(matches!(
        ordinary_hooks.install_prepared(base_server.try_clone()?, rt.propagation.try_clone()?),
        Err(MemoryError::UnsupportedRunContract)
    ));

    // Install prepared hooks and execute a real HTTP/1 request over loopback.
    let server = rt
        .prepared_hooks
        .install_prepared(base_server, rt.propagation)?;
    let expected_trace_id = "0123456789abcdef0123456789abcdef";
    let expected_parent_id = "0123456789abcdef";
    let traceparent = format!("00-{expected_trace_id}-{expected_parent_id}-01");

    let host_program = server! {
        with_host;
        source: server,
        storage: &rt.storage,
        execution: &rt.execution,
        body: move |host| {
            let addr = host.address;
            let traceparent = traceparent.clone();
            effect::effect_try_future! {
                with_env;
                body: move |_, _| send_loopback_ping(addr, traceparent.clone()),
                on_error: AppError::Server,
            }
        },
    };

    let exit = rt
        .runtime
        .block_on(host_program.run_with_frames(rt.root.clone(), rt.run_frames));
    assert!(matches!(exit, Exit::Success(())), "host exited: {exit:?}");
    assert_eq!(rt.observed_count.load(Ordering::SeqCst), 1);

    trace_provider.force_flush()?;
    let finished = spans.get_finished_spans()?;
    let server_span = finished
        .iter()
        .find(|span| span.name == "prepared.ping")
        .ok_or("missing prepared.ping server span")?;
    assert_eq!(
        server_span.span_context.trace_id().to_string(),
        expected_trace_id
    );
    assert_eq!(server_span.parent_span_id.to_string(), expected_parent_id);
    assert!(server_span.attributes.iter().any(|kv| {
        kv.key.as_str() == "http.method" && kv.value == opentelemetry::Value::String("GET".into())
    }));

    rt.runtime.block_on(rt.root.tasks.stop()?.wait())?;
    rt.runtime.block_on(rt.root.blocking.stop()?.wait())?;
    logs.shutdown()?;
    trace_provider.shutdown()?;
    metrics_provider.shutdown()?;
    Ok(())
}

/// Helper fixture assembling a framed `FramedEnv`, `EffectConstruction`, `RunFrames`, and `FilterLogSink`.
struct ChildSpanFixture {
    runtime: Arc<tokio::runtime::Runtime>,
    trace_provider: SdkTracerProvider,
    meter_provider: SdkMeterProvider,
    log_provider: SdkLoggerProvider,
    spans: InMemorySpanExporter,
    sink: Arc<effect_tracing::FilterLogSink>,
    env: Arc<FramedEnv>,
    storage: EffectConstruction<FramedEnv, NativeError>,
    run_frames: RunFrames,
    scope_pool: effect::PreparedScopePool<NativeError>,
    _sealed: effect::memory::Memory<'static>,
}

/// Prepare the regional scope pool and run frames for [`prepare_child_span_fixture`].
fn prepare_child_span_scope_pool(
    memory: &PreparedMemory<'static>,
) -> Result<(RunFrames, effect::PreparedScopePool<NativeError>), MemoryError> {
    let work = memory.frames(DATA, 128, Layout::from_size_align(8192, 64).map_err(|_| MemoryError::InvalidLayout)?)?;
    let cleanup = memory.frames(DATA, 64, Layout::from_size_align(8192, 64).map_err(|_| MemoryError::InvalidLayout)?)?;
    let run_frames = RunFrames::new(work, cleanup)?.with_cancellation(memory, DATA, 16, 16)?;
    let cleanup_cfg = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::<NativeError>::prepare(memory, DATA, 16, 8)?,
        memory.frames(
            DATA,
            16,
            effect::PreparedCleanupPool::<NativeError>::frame_layout(),
        )?,
    );
    let panics = PreparedPanicPool::prepare(
        memory,
        DATA,
        PreparedPanicConfig {
            slots: 16,
            bytes_per_message: Bytes::new(128),
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
    )?;
    let scope_callbacks = memory.frames(DATA, 32, Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?)?;
    let scope_pool: effect::PreparedScopePool<NativeError> = effect::effect_scope! {
        prepare_pool;
        memory: memory,
        metadata: DATA,
        scopes: 8,
        limits: effect::PreparedScopeLimits {
            finalizers: 8,
            segments: 2,
        },
        panic_diagnostics: panics,
        callbacks: scope_callbacks,
        cleanup: cleanup_cfg,
    }?;
    Ok((run_frames, scope_pool))
}

fn prepare_child_span_fixture(
    directives: &str,
) -> Result<ChildSpanFixture, Box<dyn std::error::Error>> {
    let runtime = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?,
    );
    let spans = InMemorySpanExporter::default();
    let logs = InMemoryLogExporter::default();
    let trace_provider = SdkTracerProvider::builder()
        .with_simple_exporter(spans.clone())
        .build();
    let meter_provider = SdkMeterProvider::builder().build();
    let log_provider = SdkLoggerProvider::builder()
        .with_simple_exporter(logs)
        .build();
    let providers = BorrowedProviders::new(&trace_provider, &meter_provider, &log_provider)?;
    let sink = Arc::new(effect_tracing::FilterLogSink::new(64, |key| {
        key.eq_ignore_ascii_case("password")
    }));
    sink.set_directives_atomic(directives, false, true)?;

    let metric_demand = minimal_metric_demand()?;
    let memory = exact_data_with_controls_memory(
        Bytes::new(2 * 1024 * 1024).checked_add(metric_demand.partition_bytes)?,
        Bytes::new(512 * 1024),
        64usize.max(metric_demand.alignment),
    )?;
    let controls = memory.frames(CTRL, 64, Layout::from_size_align(4096, 64)?)?;
    let (run_frames, scope_pool) = prepare_child_span_scope_pool(&memory)?;
    let bootstrap_tracing = TracingStorage::prepare(&controls, &memory, CTRL, nonzero(8)?)?;
    let scope = InstrumentationScope::builder("child-span-fixture").build();
    let dispatch = OtelBackend::dispatch_with_layer(
        &providers,
        scope.clone(),
        LogRouting::EffectLogsOnly,
        effect_otel::FilterSinkLayer::new(Arc::clone(&sink)),
    )?;
    let metrics = prepare_minimal_metrics(&memory, DATA, providers.try_clone()?, scope)?;
    let backend = OtelBackend::new(OtelBackendConfig {
        dispatch,
        storage: &OtelBackendStorage {
            tracing: &bootstrap_tracing,
            controls: &controls,
        },
        diagnostics: Diagnostics::new(
            DiagnosticCapacity::Bounded(nonzero(8)?),
            DiagnosticOverflow::DiscardNewest,
        ),
        providers,
        context: OtelContext::default(),
        redaction: Redaction::new(|a| Ok(a.clone()), |a| Ok(a.to_vec()), |m| Ok(Arc::from(m))),
        metrics,
        span_level: tracing::Level::INFO,
    })?
    .with_filter_sink(Arc::clone(&sink));
    let tracer = backend.tracer()?;
    let storage: EffectConstruction<FramedEnv, NativeError> = effect! {
        construction;
        pool: &controls,
        on_capacity: NativeError::Memory,
    }?;
    let sealed = memory.seal();
    let env = Arc::new(FramedEnv {
        clock: TokioClock::new(Arc::clone(&runtime)),
        tracer,
        otel: backend,
    });
    Ok(ChildSpanFixture {
        runtime,
        trace_provider,
        meter_provider,
        log_provider,
        spans,
        sink,
        env,
        storage,
        run_frames,
        scope_pool,
        _sealed: sealed,
    })
}

#[test]
fn otel_log_with_in_fast_reject_and_structured_json() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = prepare_child_span_fixture("app::allowed=info")?;
    let s1 = fixture.storage.try_clone()?;
    let body = effect! {
        bind;
        storage: &fixture.storage,
        program: otel! {
            log_with;
            storage: &fixture.storage,
            level: LogLevel::Debug,
            target: "app::denied",
            event_name: "should.reject",
            attributes: [KeyValue::new("k", 1_i64)],
        },
        body: move |()| otel! {
            log_with;
            storage: &s1,
            level: LogLevel::Info,
            target: "app::allowed",
            event_name: "order.accepted",
            attributes: [
                KeyValue::new("order.id", 99_i64),
                KeyValue::new("priority", true),
                KeyValue::new("password", "hidden"),
            ],
        },
    };
    let root = Otel::instrument_in(
        &fixture.storage,
        otel! {
            child_span;
            storage: &fixture.storage,
            name: "order.root",
            target: "app::allowed",
            kind: SpanKind::Server,
            attributes: [KeyValue::new("svc", "orders")],
            effect: body,
        },
    );
    let exit = fixture.runtime.block_on(
        root.run_with_frames(Arc::clone(&fixture.env), fixture.run_frames.try_clone()?),
    );
    assert!(matches!(exit, Exit::Success(())));
    let recent = fixture.sink.read_recent_logs();
    assert!(!recent.contains("should.reject"));
    assert!(recent.contains("\"event\":\"order.accepted\""));
    assert!(recent.contains("\"order.id\":99"));
    assert!(recent.contains("\"priority\":true"));
    assert!(!recent.contains("hidden"));

    fixture.log_provider.shutdown()?;
    fixture.trace_provider.shutdown()?;
    fixture.meter_provider.shutdown()?;
    Ok(())
}

fn assert_classified_exit_spans(finished: &[opentelemetry_sdk::trace::SpanData]) {
    let find_span = |n: &str| finished.iter().find(|s| s.name == n);
    assert!(matches!(
        find_span("exit.ok").map(|s| &s.status),
        Some(Status::Ok)
    ));
    assert!(find_span("exit.fail").is_some_and(|s| {
        matches!(s.status, Status::Error { .. })
            && s.attributes.iter().any(|kv| kv.key.as_str() == "error.type")
    }));
    assert!(find_span("exit.die").is_some_and(|s| {
        matches!(s.status, Status::Error { .. })
            && s.attributes
                .iter()
                .any(|kv| kv.key.as_str() == "exception.type")
    }));
    assert!(find_span("exit.interrupt").is_some_and(|s| {
        s.attributes.iter().any(|kv| {
            kv.key.as_str() == "cancelled" && kv.value == opentelemetry::Value::Bool(true)
        })
    }));
    assert!(find_span("exit.finalization").is_some_and(|s| {
        matches!(s.status, Status::Error { .. })
            && s.attributes.iter().any(|kv| {
                kv.key.as_str() == "cleanup.failures" && kv.value == opentelemetry::Value::I64(1)
            })
    }));
}

#[test]
fn otel_child_span_in_exit_classification() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = prepare_child_span_fixture("app=info")?;
    let execution = effect::effect_scope! {
        prepare_execution;
        scopes: &fixture.scope_pool,
        frames: &fixture.run_frames,
    }?;
    let run_case = |name: &'static str,
                    prog: effect::Effect<(), NativeError, FramedEnv>|
     -> Result<Exit<(), NativeError>, MemoryError> {
        let wrapped = Otel::instrument_in(
            &fixture.storage,
            otel! {
                child_span;
                storage: &fixture.storage,
                name: name,
                target: "app::worker",
                kind: SpanKind::Internal,
                attributes: [KeyValue::new("case", name)],
                effect: prog,
            },
        );
        Ok(fixture.runtime.block_on(
            wrapped.run_with_frames(Arc::clone(&fixture.env), fixture.run_frames.try_clone()?),
        ))
    };

    assert!(matches!(
        run_case("exit.ok", effect_sync! { storage: &fixture.storage, body: || (), })?,
        Exit::Success(())
    ));
    assert!(matches!(
        run_case(
            "exit.fail",
            effect::effect_fail! { storage: &fixture.storage, error: NativeError::NoActiveSpan, },
        )?,
        Exit::Fail(NativeError::NoActiveSpan)
    ));
    assert!(matches!(
        run_case(
            "exit.die",
            effect::effect_die! {
                storage: &fixture.storage,
                defect: effect::Defect::static_message("boom"),
            },
        )?,
        Exit::Die(_)
    ));
    assert!(matches!(
        run_case(
            "exit.interrupt",
            effect::effect_future! {
                exit_with_context;
                storage: &fixture.storage,
                body: |_, _| std::future::ready(Exit::Interrupted),
            },
        )?,
        Exit::Interrupted
    ));

    let fin_prog: effect::Effect<(), NativeError, FramedEnv> = effect::effect_scope! {
        storage: &fixture.storage,
        execution: &execution,
        body: move |scope: effect::Scope<NativeError>| {
            effect::effect_finalizer! {
                release;
                scope: scope,
                release: || effect::effect_resource! {
                    release_try_sync;
                    body: || Err(NativeError::NoActiveSpan),
                },
            }
        },
    };
    assert!(matches!(
        run_case("exit.finalization", fin_prog)?,
        Exit::FinalizationFailed(_)
    ));

    fixture.trace_provider.force_flush()?;
    let finished = fixture.spans.get_finished_spans()?;
    assert_classified_exit_spans(&finished);

    fixture.log_provider.shutdown()?;
    fixture.trace_provider.shutdown()?;
    fixture.meter_provider.shutdown()?;
    Ok(())
}

#[cfg(feature = "server")]
#[test]
fn server_phase_span_and_request_metadata_helpers() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = prepare_child_span_fixture("app::http=info")?;
    let phase = effect_otel::server::RequestPhase::Handler;
    assert_eq!(phase.as_str(), "handler");
    assert_eq!(phase.span_name(), "http.phase.handler");
    assert_eq!(effect_otel::server::phase_attr::PHASE, "http.request.phase");
    let prog = Otel::instrument_in(
        &fixture.storage,
        effect_otel::server::phase_span_in(
            &fixture.storage,
            phase,
            "app::http",
            [KeyValue::new(
                effect_otel::server::phase_attr::HTTP_ROUTE,
                "/orders/:id",
            )],
            effect_sync! { storage: &fixture.storage, body: || 200_u16, },
        ),
    );
    let exit = fixture.runtime.block_on(
        prog.run_with_frames(Arc::clone(&fixture.env), fixture.run_frames.try_clone()?),
    );
    assert!(matches!(exit, Exit::Success(200)));
    fixture.trace_provider.force_flush()?;
    let finished = fixture.spans.get_finished_spans()?;
    assert!(finished.iter().any(|s| {
        s.name == "http.phase.handler"
            && s.attributes.iter().any(|kv| {
                kv.key.as_str() == effect_otel::server::phase_attr::PHASE
                    && kv.value == opentelemetry::Value::String("handler".into())
            })
            && s.attributes.iter().any(|kv| {
                kv.key.as_str() == effect_otel::server::phase_attr::HTTP_ROUTE
                    && kv.value == opentelemetry::Value::String("/orders/:id".into())
            })
    }));
    fixture.log_provider.shutdown()?;
    fixture.trace_provider.shutdown()?;
    fixture.meter_provider.shutdown()?;
    Ok(())
}

#[test]
fn prepared_signals_backend_start_set_attr_and_end_span() -> Result<(), Box<dyn std::error::Error>> {
    let spans = InMemorySpanExporter::default();
    let logs = InMemoryLogExporter::default();
    let trace_provider = SdkTracerProvider::builder()
        .with_simple_exporter(spans.clone())
        .build();
    let meter_provider = SdkMeterProvider::builder().build();
    let log_provider = SdkLoggerProvider::builder()
        .with_simple_exporter(logs)
        .build();
    let providers = BorrowedProviders::new(&trace_provider, &meter_provider, &log_provider)?;
    let sink = Arc::new(effect_tracing::FilterLogSink::new(32, |key| {
        key.eq_ignore_ascii_case("password")
    }));
    sink.set_directives_atomic("app::prepared=info", false, true)?;

    let metric_demand = minimal_metric_demand()?;
    let memory = exact_data_with_controls_memory(
        Bytes::new(2 * 1024 * 1024).checked_add(metric_demand.partition_bytes)?,
        Bytes::new(512 * 1024),
        64usize.max(metric_demand.alignment),
    )?;
    let controls = memory.frames(CTRL, 64, OtelBackend::control_frame_layout())?;
    let storage = TracingStorage::prepare(&controls, &memory, DATA, nonzero(8)?)?;
    let scope = InstrumentationScope::builder("prepared-span-regression").build();
    let dispatch = OtelBackend::dispatch_with_layer(
        &providers,
        scope.clone(),
        LogRouting::EffectLogsOnly,
        effect_otel::FilterSinkLayer::new(Arc::clone(&sink)),
    )?;
    let metrics = prepare_minimal_metrics(&memory, DATA, providers.try_clone()?, scope)?;
    let signal_cap = PreparedOtelSignalCapacity {
        tracing: PreparedTracingCapacity {
            spans: nonzero(8)?,
            name_bytes: Bytes::new(128),
            annotations: 8,
            annotation_bytes: Bytes::new(256),
        },
        records: nonzero(8)?,
        record_bytes: Bytes::new(512),
        event_name_bytes: Bytes::new(128),
        attributes: 8,
        links: 4,
    };
    let prepared_diag = PreparedDiagnostics::prepare(
        &memory,
        DATA,
        PreparedDiagnosticCapacity {
            entries: nonzero(8)?,
            messages: nonzero(8)?,
            bytes_per_message: Bytes::new(128),
            snapshots: NonZeroUsize::MIN,
        },
        DiagnosticOverflow::DiscardNewest,
    )?;
    let backend = OtelBackend::new(OtelBackendConfig {
        dispatch,
        storage: &OtelBackendStorage {
            tracing: &storage,
            controls: &controls,
        },
        diagnostics: Diagnostics::new(
            DiagnosticCapacity::Bounded(nonzero(8)?),
            DiagnosticOverflow::DiscardNewest,
        ),
        providers,
        context: OtelContext::default(),
        redaction: Redaction::new(|a| Ok(a.clone()), |a| Ok(a.to_vec()), |m| Ok(Arc::from(m))),
        metrics,
        span_level: tracing::Level::INFO,
    })?
    .with_prepared_signals(
        &memory,
        DATA,
        signal_cap,
        PreparedOtelRedaction::from_functions(|_, _| Ok(()), |_, _| Ok(())),
        prepared_diag,
    )?
    .with_filter_sink(sink);
    let _sealed = memory.seal();

    let (id, ctx) = backend.start_span("prepared.regression", &SpanKind::Server, None, tracing::Level::INFO)?;
    assert!(ctx.span_context().is_valid());
    backend.set_span_attribute(&id, &KeyValue::new("route", "/prepared"))?;
    backend.end_span(id, effect::SpanOutcome::Succeeded)?;

    trace_provider.force_flush()?;
    let finished = spans.get_finished_spans()?;
    assert!(finished.iter().any(|s| s.name == "prepared.regression"));

    log_provider.shutdown()?;
    trace_provider.shutdown()?;
    meter_provider.shutdown()?;
    Ok(())
}
