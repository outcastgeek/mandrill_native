//! `effect_otel_bridge` (`rlib`): OpenTelemetry 0.32 Rust FFI bridge over
//! `crates/effect_otel`, `crates/effect_tracing`, and `crates/effect`.
//!
//! ZERO `#[global_allocator]`, ZERO `Box::new` bridge/context/stats handles, and ZERO hardcoded
//! default capacities live here. Every regional partition (`otel.{signals,metrics,carriers,export,
//! lifecycle,shutdown}`) is funded strictly from the consumer's dedicated Mojo `Region[OtelSeg]`
//! via `MojoRegionAllocator`, sealed under `MemoryPolicy::PreparedReuse` immediately after
//! startup preparation.
//!
//! Architectural notes:
//! - `crates/effect_otel::OtelMetricRecorder::native` inserts descriptors with `portable: None`,
//!   whereas `MetricRecorder::record` expects `portable: Some((kind, domain))`, and
//!   `LatencyUnit::unit()` / `validate_metric_definition` are private to `crates/effect_otel`.
//!   To delegate 100% of `OTel` 0.32 metric definition validation, conflict detection, and
//!   descriptor-capacity enforcement to `OtelMetricRecorder::native` without poisoning portable
//!   metric entries on the live recorder, this bridge prepares a dedicated regional validator
//!   `OtelMetricRecorder::new_prepared` backed by a noop `SdkMeterProvider` alongside a regional
//!   `FixedIndex<MetricNameKey, MetricDefinition>` in `REGION_METRICS`.
//! - Detached `OtelContext` handles (`effect_otel_context_*`, `effect_otel_span_current_context`,
//!   `effect_otel_propagation_extract`) and ASGI observer stats handles (`OtelAsgiHookStatsHandle`)
//!   are allocated strictly from regional pools inside `REGION_CARRIERS` / `REGION_LIFECYCLE`.

pub use effect_tracing_bridge;
pub use mojo_effect_bridge;

pub mod abi;
#[cfg(feature = "server")]
pub mod asgi;
pub mod codec;
pub mod demand;
pub mod exporters;
pub mod spans;

use crate::abi::{
    COtelCapacity, COtelDemand, COtelExportLimits, COtelExportStats, COtelInMemoryStats,
    COtelLifecycleReport, COtelMemoryReport, COtelSegmentBudget, COtelSpanContext, OTEL_ATTR_BOOL,
    OTEL_ATTR_F64, OTEL_ATTR_I64, OTEL_ATTR_STRING, OTEL_CAUSE_REFUSAL, OTEL_ERR_BUFFER_TOO_SMALL,
    OTEL_ERR_EXPORT_CONFIG_BATCH, OTEL_ERR_EXPORT_CONFIG_METRICS, OTEL_ERR_INVALID_METRIC_DEF,
    OTEL_ERR_LIFECYCLE_ACQUIRE, OTEL_ERR_LIFECYCLE_CLOSE, OTEL_ERR_LIFECYCLE_OBSERVE,
    OTEL_ERR_METRIC_WRONG_KIND, OTEL_ERR_NO_ACTIVE_SPAN, OTEL_ERR_PROVIDER_CLOSED,
    OTEL_ERR_SHUTDOWN_REFUSAL, OTEL_PROVIDER_IN_MEMORY, OTEL_PROVIDER_NOOP,
    OTEL_PROVIDER_PREPARED_EXPORT, OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE, OTEL_SPAN_ID_BYTES,
    OTEL_STATUS_ERROR, OTEL_STATUS_OK, OTEL_STATUS_UNSET, OTEL_TRACE_ID_BYTES, decode_latency_unit,
    decode_log_level, decode_log_routing, decode_metric_domain, decode_metric_kind,
    decode_native_instrument_kind, decode_span_kind, decode_span_level, decode_span_outcome,
    decode_temporality, encode_cause, encode_phase, encode_signal, saturating_u32,
    status_from_export_config, status_from_metric_error, status_from_native_error,
};
#[cfg(feature = "server")]
use crate::asgi::{OtelAsgiHookStatsHandle, OtelAsgiObserverState};
use crate::codec::{
    BorrowedHeaderExtractor, PackedHeaderInjector, decode_annotations, decode_baggage_entries,
    decode_links, decode_metric_labels, decode_typed_attributes, with_native_metric_label_kvs,
};
use crate::demand::{
    CARRIER_FRAMES, OtelWorkingSet, PreparedBlockingEnv, PreparedBlockingExecutor,
    PreparedBlockingProvider, REGION_CARRIERS, REGION_EXPORT, REGION_LIFECYCLE, REGION_METRICS,
    REGION_SHUTDOWN, REGION_SIGNALS, SHUTDOWN_DIAGNOSTIC_SINKS, ShutdownDiagnostics,
    ValidatedOtelCapacity, carrier_frame_layout, compute_otel_demand, control_frame_layout,
    validate_capacity, validate_segment_budget, validator_metric_capacity,
};
use crate::exporters::{InMemoryCapture, PreparedExportCapture};
#[cfg(feature = "server")]
use crate::spans::SharedContextGuard;
use crate::spans::{
    OtelBridgeEnv, OtelContextPool, OtelParkerPool, OtelSpanTable, attribute_effect_in,
    event_effect_in, link_effect_in, log_effect_in, otel_context_to_abi, status_effect_in,
};
use core::cell::Cell;
use core::mem::DropGuard;
use core::num::NonZeroUsize;
use core::time::Duration;
#[cfg(feature = "server")]
use effect::memory::SharedFrameValue;
use effect::memory::{
    Bytes, FixedIndex, FramePool, Memory, MemoryError, MemoryPolicy, MemoryReport, MemoryUsage,
    Partition, PreparedMemory, RegionAllocator, RegionId, RegionalOwner,
};
use effect::prepared_provider::ProviderNativeEnvelope;
use effect::{
    AdmissionCapacity, Annotations, Defect, DiagnosticCapacity, DiagnosticOverflow, Diagnostics,
    EffectConstruction, Exit, GaugeValue, MetricDescriptor, MetricKind, MetricName, MetricRecorder,
    MetricSample, MetricValue, PanicMessageOverflow, PreparedDiagnostics, PreparedPanicConfig,
    PreparedPanicPool, Tracer,
};
use effect_otel::{
    BorrowedProviders, KeyValue, Level, Link, LogRouting, MetricDefinition, MetricPolicy,
    NativeError, NativeInstrument, NativeInstrumentKind, OtelBackend, OtelBackendStorage,
    OtelContext, OtelMetricError, OtelMetricRecorder, PreparedAttributeWriter, PreparedBatchLimits,
    PreparedOtelRedaction, PreparedOwnedProviders, PreparedPropagationCarriers,
    PreparedProviderLifecycle, PreparedProviderLifecycleError, PreparedProviderLimits,
    PreparedShutdownWorkers, Propagation, ProviderFactories, Redaction, ShutdownPolicy,
    SpanContext, Status, TracingStorage, Value,
};
use effect_tracing::PreparedSpanAnnotations;
use mojo_effect_bridge::abi::{BridgeStatus, MojoAllocatorVTable, MojoSlice};
use mojo_effect_bridge::allocator::{
    VTableDropGuard, prepare_partitioned_segment, regional_as_mut, regional_as_ref,
    regional_from_raw, regional_into_raw, regional_owner_in, to_abi_usage,
};
use native_interop::catch_ffi;
use opentelemetry::InstrumentationScope;
use opentelemetry::baggage::BaggageExt;
use opentelemetry::propagation::TextMapCompositePropagator;
use opentelemetry::trace::{SpanId, TraceFlags, TraceId, TraceState};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::logs::SdkLoggerProvider;
use opentelemetry_sdk::metrics::{SdkMeterProvider, Temporality};
use opentelemetry_sdk::propagation::{BaggagePropagator, TraceContextPropagator};
use opentelemetry_sdk::trace::{Sampler, SdkTracerProvider, SpanLimits};
use std::sync::{Arc, Mutex, MutexGuard, RwLock, RwLockReadGuard, RwLockWriteGuard};

/// Lock a mutex while recovering cleanly if a prior holder panicked.
fn lock_mutex<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poison) => poison.into_inner(),
    }
}

/// Acquire a shared read guard on an `RwLock`, recovering cleanly from poison.
fn read_rwlock<T>(lock: &RwLock<T>) -> RwLockReadGuard<'_, T> {
    match lock.read() {
        Ok(guard) => guard,
        Err(poison) => poison.into_inner(),
    }
}

/// Acquire an exclusive write guard on an `RwLock`, recovering cleanly from poison.
fn write_rwlock<T>(lock: &RwLock<T>) -> RwLockWriteGuard<'_, T> {
    match lock.write() {
        Ok(guard) => guard,
        Err(poison) => poison.into_inner(),
    }
}

/// Maximum `OTel` 0.32 metric instrument name length in bytes.
const MAX_METRIC_NAME_BYTES: usize = 255;

/// Tuple returned by `build_provider_factories` containing factories, capture handles, and working set.
type ProviderSetup = (
    ProviderFactories,
    Option<InMemoryCapture>,
    Option<PreparedExportCapture>,
    OtelWorkingSet,
);

/// Regional owner retaining the bounded `FixedIndex` of validated `MetricDefinition` entries.
type MetricDefsOwner = RegionalOwner<
    RwLock<FixedIndex<'static, MetricNameKey, MetricDefinition>>,
    RegionAllocator<'static>,
>;

/// Drop guard ensuring `PreparedBlockingProvider` worker threads join on early startup failure.
type BlockingProviderGuard = DropGuard<PreparedBlockingProvider, fn(PreparedBlockingProvider)>;

/// Drop guard ensuring `PreparedShutdownWorkers` OS threads join on early startup failure.
type ShutdownWorkersGuard =
    DropGuard<PreparedShutdownWorkers<OtelWorkingSet>, fn(PreparedShutdownWorkers<OtelWorkingSet>)>;

/// Join callback for `BlockingProviderGuard`.
fn join_blocking_provider(mut provider: PreparedBlockingProvider) {
    provider.join();
}

/// Join callback for `ShutdownWorkersGuard`.
fn join_shutdown_workers(mut workers: PreparedShutdownWorkers<OtelWorkingSet>) {
    workers.join();
}

/// Stateless prepared annotation copy callback for `PreparedOtelRedaction::from_functions`.
fn copy_otel_annotations(
    annotations: &Annotations,
    out: &mut PreparedSpanAnnotations<'_>,
) -> Result<(), Defect> {
    for (k, v) in annotations {
        out.push(k, v).map_err(Defect::from)?;
    }
    Ok(())
}

/// Stateless prepared attribute copy callback for `PreparedOtelRedaction::from_functions`.
fn copy_otel_attributes(
    attrs: &[KeyValue],
    writer: &mut PreparedAttributeWriter<'_>,
) -> Result<(), Defect> {
    for kv in attrs {
        writer.push(kv).map_err(Defect::from)?;
    }
    Ok(())
}

/// Panic-safe C-ABI boundary wrapper returning `fallback` if a closure unwinds.
pub(crate) fn ffi_guard<T>(fallback: T, body: impl FnOnce() -> T) -> T {
    catch_ffi(|| Ok(body())).unwrap_or(fallback)
}

thread_local! {
    /// Per-OS-thread active OTel poll envelope pointer (`*const OtelContext` as `usize`, `0` = none).
    static ACTIVE_OTEL_ENVELOPE: Cell<usize> = const { Cell::new(0) };
}

/// Inline stack/regional key for `FixedIndex<'static, MetricNameKey, MetricDefinition>`
/// (zero global-heap `String` allocations).
#[derive(Clone, Copy)]
pub(crate) struct MetricNameKey {
    bytes: [u8; MAX_METRIC_NAME_BYTES],
    len: u8,
}

impl MetricNameKey {
    /// Copy a metric instrument name into an inline `MetricNameKey` if within `MAX_METRIC_NAME_BYTES`.
    #[must_use]
    pub(crate) fn try_from_str(name: &str) -> Option<Self> {
        let raw = name.as_bytes();
        let len = u8::try_from(raw.len()).ok()?;
        let mut bytes = [0_u8; MAX_METRIC_NAME_BYTES];
        bytes.get_mut(..raw.len())?.copy_from_slice(raw);
        Some(Self { bytes, len })
    }

    /// Borrow the valid UTF-8 byte prefix stored in this key.
    #[must_use]
    fn as_bytes(&self) -> &[u8] {
        match self.bytes.get(..usize::from(self.len)) {
            Some(slice) => slice,
            None => &self.bytes,
        }
    }
}

impl PartialEq for MetricNameKey {
    fn eq(&self, other: &Self) -> bool {
        self.len == other.len && self.as_bytes() == other.as_bytes()
    }
}

impl Eq for MetricNameKey {}

/// Memory owner transitioning from `Prepared` to `Sealed` immediately after placing
/// `RegionalNode<OtelBridgeHandle>` in `REGION_LIFECYCLE`.
enum BridgeMemory {
    /// Unsealed memory accepting initial regional allocations during bootstrap.
    Prepared(PreparedMemory<'static>),
    /// Sealed memory enforcing `MemoryPolicy::PreparedReuse` after bootstrap completes.
    Sealed(Memory<'static>),
    /// Closed placeholder during state replacement.
    Closed,
}

impl BridgeMemory {
    /// Transition from `Prepared` to `Sealed` in place.
    fn seal_in_place(&mut self) {
        let prev = core::mem::replace(self, Self::Closed);
        *self = match prev {
            Self::Prepared(prepared) => Self::Sealed(prepared.seal()),
            Self::Sealed(sealed) => Self::Sealed(sealed),
            Self::Closed => Self::Closed,
        };
    }

    /// Return the current overall `MemoryReport` while memory is active.
    const fn report(&self) -> Option<MemoryReport> {
        match self {
            Self::Prepared(memory) => Some(memory.report()),
            Self::Sealed(memory) => Some(memory.report()),
            Self::Closed => None,
        }
    }

    /// Query per-partition usage for `region`.
    fn usage(&self, region: RegionId) -> Result<MemoryUsage, MemoryError> {
        match self {
            Self::Prepared(memory) => memory.usage(region),
            Self::Sealed(memory) => memory.usage(region),
            Self::Closed => Err(MemoryError::Closed),
        }
    }
}

/// Active resources that MUST drop BEFORE joining `PreparedShutdownWorkers`/`PreparedBlockingProvider`
/// and before dropping `BridgeMemory`.
struct ActiveOtelResources {
    bridge_env: Arc<OtelBridgeEnv>,
    otel_tracer: Arc<Tracer>,
    otel_backend: Arc<OtelBackend>,
    def_validator: OtelMetricRecorder,
    borrowed_providers: BorrowedProviders,
    owned_providers: PreparedOwnedProviders<OtelWorkingSet>,
    propagation: Propagation,
    prepared_export: Option<PreparedExportCapture>,
    in_memory: Option<InMemoryCapture>,
}

/// Lifecycle state tracking explicit `close()` completion and cached `COtelLifecycleReport`.
#[derive(Default)]
struct LifecycleState {
    closed: bool,
    report: Option<COtelLifecycleReport>,
}

/// Shared inner state backing `OtelBridgeHandle` and optional `OtelAsgiHook`, hosted strictly
/// inside `REGION_LIFECYCLE` via `RegionalOwner`.
///
/// Field declaration & `Drop` order guarantees 100% regional reclamation (`0` active slots):
/// 1. Retire active Mojo spans (`ffi_spans`)
/// 2. Close `PreparedOwnedProviders` if not already closed (`Logs -> Traces -> Metrics`)
/// 3. Retire live regional `OtelContext` handles (`contexts`) and ASGI stats (`asgi_stats`)
/// 4. Drop `ActiveOtelResources` (releases `signals`, `metrics`, `carriers`, `export`, `lifecycle`)
/// 5. Join & drop `PreparedShutdownWorkers` and `PreparedBlockingProvider`
/// 6. Drop `metric_defs`, `blocking_executor`, diagnostics, `panic_pool`, `parkers`, `controls`, `carrier_frames`
/// 7. Drop `memory` LAST, returning 100% of `Region[OtelSeg]` to Mojo!
pub struct OtelBridgeState {
    ffi_spans: OtelSpanTable,
    contexts: OtelContextPool,
    #[cfg(feature = "server")]
    asgi_stats: Mutex<FixedIndex<'static, usize, SharedFrameValue<OtelAsgiObserverState>>>,
    lifecycle: Mutex<LifecycleState>,
    resources: Mutex<Option<ActiveOtelResources>>,
    metric_defs: MetricDefsOwner,
    shutdown_workers: Mutex<Option<PreparedShutdownWorkers<OtelWorkingSet>>>,
    blocking_provider: Mutex<Option<PreparedBlockingProvider>>,
    blocking_executor: PreparedBlockingExecutor,
    shutdown_diagnostics: ShutdownDiagnostics,
    _blocking_diagnostics: ShutdownDiagnostics,
    _panic_pool: PreparedPanicPool,
    parkers: OtelParkerPool,
    controls: FramePool<'static>,
    _carrier_frames: FramePool<'static>,
    prepared_diagnostics: PreparedDiagnostics,
    memory: BridgeMemory,
}

impl OtelBridgeState {
    /// Borrow `Arc<OtelBackend>` and `Arc<Tracer>` for sibling Rust crates (`asgi`, `effect_server_web`).
    ///
    /// # Errors
    /// Returns `BridgeStatus::MemoryClosed` if resources were already torn down.
    pub fn try_backend_and_tracer(&self) -> Result<(Arc<OtelBackend>, Arc<Tracer>), BridgeStatus> {
        let pair = lock_mutex(&self.resources)
            .as_ref()
            .map(|res| (Arc::clone(&res.otel_backend), Arc::clone(&res.otel_tracer)));
        pair.ok_or(BridgeStatus::MemoryClosed)
    }

    /// Checkout one regional `SharedContextGuard` from `OtelContextPool` in `REGION_CARRIERS`.
    ///
    /// # Errors
    /// Returns `MemoryError::NoSlot` if all consumer-configured `context_slots` are occupied.
    #[cfg(feature = "server")]
    pub(crate) fn checkout_shared_context(
        &self,
        ctx: OtelContext,
    ) -> Result<SharedContextGuard, MemoryError> {
        self.contexts.checkout_shared(ctx)
    }

    /// Record a diagnostic defect into both `PreparedDiagnostics` and (if live) `OtelBackend::diagnostics()`.
    #[cfg(feature = "server")]
    pub(crate) fn record_diagnostic(&self, defect: &Defect) {
        let _ = self.prepared_diagnostics.record_defect(defect);
        if let Ok((backend, _)) = self.try_backend_and_tracer() {
            backend.diagnostics().record(defect.clone());
        }
    }

    /// Clone the regional controls `FramePool<'static>` inside `REGION_LIFECYCLE`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if the pool handle cannot be cloned.
    pub fn controls_pool(&self) -> Result<FramePool<'static>, MemoryError> {
        self.controls.try_clone()
    }

    /// Clone the prepared W3C `Propagation` (backed by `PreparedPropagationCarriers`).
    ///
    /// # Errors
    /// Returns `MemoryError` if propagation ownership cannot be retained.
    pub fn propagation(&self) -> Result<Propagation, MemoryError> {
        lock_mutex(&self.resources)
            .as_ref()
            .ok_or(MemoryError::Closed)?
            .propagation
            .try_clone()
    }

    /// Clone `BorrowedProviders` without transferring shutdown ownership.
    ///
    /// # Errors
    /// Returns `MemoryError` if provider admission cannot be retained.
    pub fn borrowed_providers(&self) -> Result<BorrowedProviders, MemoryError> {
        lock_mutex(&self.resources)
            .as_ref()
            .ok_or(MemoryError::Closed)?
            .borrowed_providers
            .try_clone()
    }

    /// Execute framed `PreparedOwnedProviders::close()` on the dedicated `PreparedShutdownWorkers`
    /// pool using regional `EffectConstruction`, `RunFrames`, and `PreparedParker`.
    ///
    /// # Errors
    /// Returns `BridgeStatus::MemoryBusy` when active spans remain and `fail_if_active_spans` is true,
    /// or `OTEL_ERR_PROVIDER_CLOSED` if already torn down.
    pub fn close_providers(&self, fail_if_active_spans: bool) -> Result<COtelLifecycleReport, i32> {
        if fail_if_active_spans && self.ffi_spans.active_count() > 0 {
            return Err(BridgeStatus::MemoryBusy.as_i32());
        }

        // Fast path if already closed.
        {
            let lc = lock_mutex(&self.lifecycle);
            if lc.closed
                && let Some(report) = lc.report
            {
                return Ok(report);
            }
        }

        let (owned_clone, in_mem_order, export_counters) = self.clone_close_handles()?;
        if let Some(order) = in_mem_order.as_ref() {
            order.begin_close_flush();
        }
        if let Some(counters) = export_counters.as_ref() {
            counters.order.begin_close_flush();
        }

        let close_storage: EffectConstruction<(), PreparedProviderLifecycleError> =
            effect::effect! {
                construction;
                pool: &self.controls,
                on_capacity: PreparedProviderLifecycleError::Observe,
            }
            .map_err(|err| BridgeStatus::from_memory(err).as_i32())?;
        let close_frames = self
            .ffi_spans
            .clone_run_frames()
            .map_err(|err| BridgeStatus::from_memory(err).as_i32())?;
        let close_prog = effect_otel::otel! {
            close;
            storage: &close_storage,
            source: owned_clone,
        };
        let exit = self
            .parkers
            .drive(effect::effect! {
                run_with_frames;
                program: close_prog,
                environment: Arc::new(()),
                frames: close_frames,
            })
            .map_err(|err| BridgeStatus::from_memory(err).as_i32())?;
        drop(close_prog);
        drop(close_storage);
        drop(owned_clone);

        let mut report = COtelLifecycleReport {
            closed: 1,
            diagnostic_deliveries: saturating_u32(self.shutdown_diagnostics.deliveries()),
            ..COtelLifecycleReport::default()
        };
        if let Some(order) = in_mem_order {
            report.flush_order = order.flush_order();
            report.shutdown_order = order.shutdown_order();
        } else if let Some(counters) = export_counters {
            report.flush_order = counters.order.flush_order();
            report.shutdown_order = counters.order.shutdown_order();
        }

        match exit {
            Exit::Success(()) => {
                report.outcome_code = BridgeStatus::Ok.as_i32();
            }
            Exit::Fail(err) => {
                populate_lifecycle_error(&mut report, &err);
            }
            Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                report.outcome_code = BridgeStatus::Defect.as_i32();
            }
        }

        {
            let mut lc = lock_mutex(&self.lifecycle);
            lc.closed = true;
            lc.report = Some(report);
        }

        Ok(report)
    }

    /// Retain `PreparedOwnedProviders` and optional capture order trackers for provider close.
    #[allow(clippy::type_complexity)]
    fn clone_close_handles(
        &self,
    ) -> Result<
        (
            PreparedOwnedProviders<OtelWorkingSet>,
            Option<RegionalOwner<crate::exporters::OrderLog, RegionAllocator<'static>>>,
            Option<
                RegionalOwner<crate::exporters::PreparedExportCounters, RegionAllocator<'static>>,
            >,
        ),
        i32,
    > {
        let extracted = lock_mutex(&self.resources).as_ref().map(|res| {
            let owned = res.owned_providers.try_clone()?;
            let in_mem = res
                .in_memory
                .as_ref()
                .map(|im| im.order.try_clone())
                .transpose()?;
            let exp = res
                .prepared_export
                .as_ref()
                .map(|pe| pe.counters.try_clone())
                .transpose()?;
            Ok::<_, MemoryError>((owned, in_mem, exp))
        });
        match extracted {
            Some(Ok(triple)) => Ok(triple),
            Some(Err(err)) => Err(BridgeStatus::from_memory(err).as_i32()),
            None => Err(OTEL_ERR_PROVIDER_CLOSED),
        }
    }

    /// Force-flush all 3 signals (`Logs -> Traces -> Metrics`) on the fixed
    /// `PreparedBlockingProvider` worker pool inside regional `RunFrames`.
    pub fn flush_providers(&self) -> i32 {
        let borrowed = {
            let cloned = lock_mutex(&self.resources)
                .as_ref()
                .map(|res| res.borrowed_providers.try_clone());
            match cloned {
                Some(Ok(b)) => b,
                Some(Err(err)) => return BridgeStatus::from_memory(err).as_i32(),
                None => return OTEL_ERR_PROVIDER_CLOSED,
            }
        };
        if let Err(err) = borrowed.ensure_open() {
            return status_from_native_error(&err);
        }
        let exec = match self.blocking_executor.try_clone() {
            Ok(exec) => exec,
            Err(err) => return BridgeStatus::from_memory(err).as_i32(),
        };
        let flush_frames = match self.ffi_spans.clone_run_frames() {
            Ok(frames) => frames,
            Err(err) => return BridgeStatus::from_memory(err).as_i32(),
        };
        let env = Arc::new(PreparedBlockingEnv::new(exec));
        let flush_prog = borrowed.flush::<PreparedBlockingEnv>();
        let exit = match self.parkers.drive(effect::effect! {
            run_with_frames;
            program: flush_prog,
            environment: env,
            frames: flush_frames,
        }) {
            Ok(exit) => exit,
            Err(err) => return BridgeStatus::from_memory(err).as_i32(),
        };
        match exit {
            Exit::Success(()) => BridgeStatus::Ok.as_i32(),
            Exit::Fail(_) => OTEL_ERR_LIFECYCLE_CLOSE,
            Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                BridgeStatus::Defect.as_i32()
            }
        }
    }

    /// Validate `(name_str, def)` via `OtelMetricRecorder::native` on the prepared
    /// definition validator and record it in the regional `FixedIndex`.
    fn register_metric_definition(&self, name_str: &str, def: MetricDefinition) -> i32 {
        let validator = {
            let guard = lock_mutex(&self.resources);
            let cloned = guard.as_ref().map_or(Err(OTEL_ERR_PROVIDER_CLOSED), |res| {
                res.borrowed_providers
                    .ensure_open()
                    .map_err(|err| status_from_native_error(&err))?;
                res.def_validator
                    .try_clone()
                    .map_err(|err| BridgeStatus::from_memory(err).as_i32())
            });
            drop(guard);
            match cloned {
                Ok(v) => v,
                Err(code) => return code,
            }
        };

        // Delegate 100% of OTel 0.32 name/unit/LatencyUnit validation, conflict checking,
        // and descriptor-capacity enforcement to `OtelMetricRecorder::native`.
        if let Err(err) = validator.native(name_str, def.clone()) {
            return status_from_metric_error(&err);
        }

        let Some(key) = MetricNameKey::try_from_str(name_str) else {
            return OTEL_ERR_INVALID_METRIC_DEF;
        };
        let mut defs = write_rwlock(&self.metric_defs);
        if let Some(existing) = defs.get(&key) {
            if existing != &def {
                return crate::abi::OTEL_ERR_CONFLICTING_METRIC_DEF;
            }
            return BridgeStatus::Ok.as_i32();
        }
        if defs.insert(key, def).is_err() {
            return crate::abi::OTEL_ERR_METRIC_CAPACITY;
        }
        drop(defs);
        BridgeStatus::Ok.as_i32()
    }

    /// Ensure an unregistered portable float gauge has a stable `GaugeF64` entry in the
    /// regional `FixedIndex`.
    fn ensure_portable_float_gauge(&self, name_str: &str) -> Result<(), i32> {
        let Some(key) = MetricNameKey::try_from_str(name_str) else {
            return Err(OTEL_ERR_INVALID_METRIC_DEF);
        };
        if read_rwlock(&self.metric_defs).get(&key).is_some() {
            return Ok(());
        }
        let def = MetricDefinition {
            kind: NativeInstrumentKind::GaugeF64,
            unit: Arc::from(""),
            latency_unit: None,
        };
        let rc = self.register_metric_definition(name_str, def);
        if rc == BridgeStatus::Ok.as_i32() {
            Ok(())
        } else {
            Err(rc)
        }
    }

    /// Snapshot per-partition memory usage across all 6 `Region[OtelSeg]` partitions.
    #[must_use]
    pub fn memory_report(&self) -> COtelMemoryReport {
        let (committed, root_control, partition_storage) =
            self.memory.report().map_or((0, 0, 0), |rep| {
                (
                    rep.committed.get(),
                    rep.control.get(),
                    rep.partition_storage.get(),
                )
            });
        let usage = |region| self.memory.usage(region).map_or_default(to_abi_usage);
        COtelMemoryReport {
            committed_bytes: committed,
            root_control_bytes: root_control,
            partition_storage_bytes: partition_storage,
            signals: usage(REGION_SIGNALS),
            metrics: usage(REGION_METRICS),
            carriers: usage(REGION_CARRIERS),
            export: usage(REGION_EXPORT),
            lifecycle: usage(REGION_LIFECYCLE),
            shutdown: usage(REGION_SHUTDOWN),
            active_spans: self.ffi_spans.active_count(),
            active_control_frames: self.controls.active(),
        }
    }
}

impl Drop for OtelBridgeState {
    fn drop(&mut self) {
        // 1. Retire any remaining live spans so `drain` never blocks.
        self.ffi_spans.abandon_all();
        // 2. Ensure `PreparedOwnedProviders::close()` ran on `PreparedShutdownWorkers`.
        let _ = self.close_providers(false);
        // 3. Release any remaining live regional `OtelContext` handles and ASGI stats frames.
        self.contexts.clear_all();
        #[cfg(feature = "server")]
        lock_mutex(&self.asgi_stats).clear();
        // 4. Drop `OtelBackend`, `Tracer`, `OwnedProviders`, `Propagation`, `PreparedExport`
        //    BEFORE joining fixed worker pools and freeing `BridgeMemory`.
        let taken = lock_mutex(&self.resources).take();
        drop(taken);
        // 5. Join and drop dedicated `PreparedShutdownWorkers` OS threads.
        let workers = lock_mutex(&self.shutdown_workers).take();
        if let Some(mut workers) = workers {
            workers.join();
            drop(workers);
        }
        // 6. Join and drop fixed `PreparedBlockingProvider` OS worker thread.
        let blocking = lock_mutex(&self.blocking_provider).take();
        if let Some(mut provider) = blocking {
            provider.join();
            drop(provider);
        }
    }
}

/// Encode a `PreparedProviderLifecycleError` into `COtelLifecycleReport`.
fn populate_lifecycle_error(
    report: &mut COtelLifecycleReport,
    err: &PreparedProviderLifecycleError,
) {
    match err {
        PreparedProviderLifecycleError::Acquire(acq) => {
            report.outcome_code = OTEL_ERR_LIFECYCLE_ACQUIRE;
            report.failure_count = saturating_u32(acq.failures().len());
            if let Some(first) = acq.failures().first() {
                report.first_signal = encode_signal(first.signal);
                report.first_phase = encode_phase(first.phase);
            }
        }
        PreparedProviderLifecycleError::Close(close) => {
            report.outcome_code = OTEL_ERR_LIFECYCLE_CLOSE;
            report.failure_count = saturating_u32(close.failures().len());
            report.discarded_failures = saturating_u32(close.discarded());
            if let Some(first) = close.failures().first() {
                report.first_signal = encode_signal(first.signal);
                report.first_phase = encode_phase(first.phase);
                report.first_cause = encode_cause(&first.cause);
            } else if close.provider_refusal().is_some() {
                report.first_cause = OTEL_CAUSE_REFUSAL;
            }
        }
        PreparedProviderLifecycleError::Observe(_) => {
            report.outcome_code = OTEL_ERR_LIFECYCLE_OBSERVE;
        }
    }
}

/// Owned handle backing Mojo's `PreparedOwnedProviders` / `OtelBackend` and composable with sibling Rust crates.
pub struct OtelBridgeHandle {
    state: RegionalOwner<OtelBridgeState, RegionAllocator<'static>>,
}

impl OtelBridgeHandle {
    /// Share the underlying regional state (used by `OtelAsgiHook` and sibling Rust crates).
    ///
    /// # Errors
    /// Propagates `MemoryError::OwnerLimit` if the regional owner count cannot grow.
    pub fn shared_state(
        &self,
    ) -> Result<RegionalOwner<OtelBridgeState, RegionAllocator<'static>>, MemoryError> {
        self.state.try_clone()
    }

    /// Borrow `Arc<OtelBackend>` and `Arc<effect::Tracer>` for zero-FFI Rust interop.
    ///
    /// # Errors
    /// Returns `BridgeStatus::MemoryClosed` if already torn down.
    pub fn backend_and_tracer(&self) -> Result<(Arc<OtelBackend>, Arc<Tracer>), BridgeStatus> {
        self.state.try_backend_and_tracer()
    }

    /// Clone `Propagation` (with `PreparedPropagationCarriers`).
    ///
    /// # Errors
    /// Propagates `MemoryError`.
    pub fn propagation(&self) -> Result<Propagation, MemoryError> {
        self.state.propagation()
    }

    /// Clone `BorrowedProviders`.
    ///
    /// # Errors
    /// Propagates `MemoryError`.
    pub fn borrowed_providers(&self) -> Result<BorrowedProviders, MemoryError> {
        self.state.borrowed_providers()
    }

    /// Create a complete sealed `OtelBridgeHandle` hosted strictly inside consumer's dedicated `Region[OtelSeg]`.
    ///
    /// # Errors
    /// Returns a C-ABI status code on invalid capacity/limits, insufficient segment budget,
    /// or provider startup failure.
    pub fn create(
        vtable: MojoAllocatorVTable,
        budget: COtelSegmentBudget,
        capacity: COtelCapacity,
        limits: COtelExportLimits,
        scope_name: &str,
        service_name: &str,
    ) -> Result<Self, i32> {
        let vt_guard = VTableDropGuard::new(vtable);
        let (mut handle, _handle_alloc) =
            Self::prepare_unsealed(vt_guard, budget, &capacity, limits, scope_name, service_name)?;
        handle.seal_memory();
        Ok(handle)
    }

    /// Create and place `OtelBridgeHandle` directly inside `REGION_LIFECYCLE` via `regional_into_raw`
    /// (zero global-heap `Box::new`), sealing `PreparedMemory` immediately afterward.
    fn create_raw(
        vt_guard: VTableDropGuard,
        budget: COtelSegmentBudget,
        capacity: &COtelCapacity,
        limits: COtelExportLimits,
        scope_name: &str,
        service_name: &str,
    ) -> Result<*mut Self, i32> {
        let (handle, handle_alloc) =
            Self::prepare_unsealed(vt_guard, budget, capacity, limits, scope_name, service_name)?;
        let raw = regional_into_raw(handle, handle_alloc, REGION_LIFECYCLE)
            .map_err(|err| BridgeStatus::from_memory(err).as_i32())?;
        // SAFETY: `raw` was just initialized by `regional_into_raw::<Self>` and is uniquely owned.
        if let Some(placed) = unsafe { regional_as_mut::<Self>(raw) } {
            placed.seal_memory();
        }
        Ok(raw.cast::<Self>())
    }

    /// Register a regional `SharedFrameValue<OtelAsgiObserverState>` and return its C-ABI handle.
    ///
    /// # Errors
    /// Returns `MemoryError::NoSlot` if the regional ASGI stats index is full.
    #[cfg(feature = "server")]
    pub(crate) fn register_asgi_stats(
        &self,
        observer: SharedFrameValue<OtelAsgiObserverState>,
    ) -> Result<*mut OtelAsgiHookStatsHandle, MemoryError> {
        let ptr = core::ptr::from_ref(observer.value())
            .cast::<OtelAsgiHookStatsHandle>()
            .cast_mut();
        let key = ptr as usize;
        let inserted = lock_mutex(&self.state.asgi_stats).insert(key, observer);
        match inserted {
            Ok(previous) => {
                drop(previous);
                Ok(ptr)
            }
            Err((_, rejected)) => {
                drop(rejected);
                Err(MemoryError::NoSlot)
            }
        }
    }

    /// Release a regional `OtelAsgiHookStatsHandle` registered via `register_asgi_stats`.
    #[cfg(feature = "server")]
    pub(crate) fn unregister_asgi_stats(&self, stats_handle: *mut OtelAsgiHookStatsHandle) {
        if stats_handle.is_null() {
            return;
        }
        let key = stats_handle as usize;
        let removed = lock_mutex(&self.state.asgi_stats).remove(&key);
        drop(removed);
    }

    /// Seal the underlying `PreparedMemory` in place under `MemoryPolicy::PreparedReuse`.
    fn seal_memory(&mut self) {
        if let Some(state) = self.state.get_mut() {
            state.memory.seal_in_place();
        }
    }

    /// Provision all regional pools, worker threads, propagation carriers, context pool,
    /// and active span table before sealing `PreparedMemory`.
    fn prepare_unsealed(
        vt_guard: VTableDropGuard,
        budget: COtelSegmentBudget,
        capacity: &COtelCapacity,
        limits: COtelExportLimits,
        scope_name: &str,
        service_name: &str,
    ) -> Result<(Self, RegionAllocator<'static>), i32> {
        let cfg = validate_startup_config(&budget, capacity, &limits)?;
        let memory = prepare_segment_memory(vt_guard, &budget)?;
        let infra = prepare_lifecycle_infra(&memory, &cfg.valid_cap)?;
        let (factories, in_memory, prepared_export, working_set) = build_provider_factories(
            &memory,
            &cfg.valid_cap,
            cfg.validated_limits,
            limits.provider_mode,
            cfg.temporality,
            service_name,
        )?;
        let owned_providers = start_prepared_providers(
            &memory,
            &infra,
            &cfg.valid_cap,
            factories,
            cfg.validated_limits.native_access,
            working_set,
            cfg.shutdown_policy,
        )?;
        let borrowed_providers = owned_providers
            .borrowed()
            .map_err(|err| BridgeStatus::from_memory(err).as_i32())?;
        let (metric_defs, def_validator, otel_backend, otel_tracer, bridge_env) =
            prepare_metrics_and_backend(
                &memory,
                &infra,
                &cfg.valid_cap,
                &borrowed_providers,
                scope_name,
                cfg.log_routing,
                cfg.span_level,
            )?;

        let state_alloc = memory
            .allocator(REGION_LIFECYCLE)
            .map_err(|err| BridgeStatus::from_memory(err).as_i32())?;
        let handle_alloc = memory
            .allocator(REGION_LIFECYCLE)
            .map_err(|err| BridgeStatus::from_memory(err).as_i32())?;

        let shutdown_workers = Some(DropGuard::dismiss(infra.shutdown_guard));
        let blocking_provider = Some(DropGuard::dismiss(infra.blocking_guard));
        let raw_state = OtelBridgeState {
            ffi_spans: infra.ffi_spans,
            contexts: infra.contexts,
            #[cfg(feature = "server")]
            asgi_stats: Mutex::new(infra.asgi_stats),
            lifecycle: Mutex::new(LifecycleState::default()),
            resources: Mutex::new(Some(ActiveOtelResources {
                bridge_env,
                otel_tracer,
                otel_backend,
                def_validator,
                borrowed_providers,
                owned_providers,
                propagation: infra.propagation,
                prepared_export,
                in_memory,
            })),
            metric_defs,
            shutdown_workers: Mutex::new(shutdown_workers),
            blocking_provider: Mutex::new(blocking_provider),
            blocking_executor: infra.blocking_executor,
            shutdown_diagnostics: infra.shutdown_diagnostics,
            _blocking_diagnostics: infra.blocking_diagnostics,
            _panic_pool: infra.panic_pool,
            parkers: infra.parkers,
            controls: infra.controls,
            _carrier_frames: infra.carrier_frames,
            prepared_diagnostics: infra.prepared_diagnostics,
            memory: BridgeMemory::Prepared(memory),
        };
        let state = regional_owner_in(raw_state, state_alloc)
            .map_err(|err| BridgeStatus::from_memory(err).as_i32())?;

        Ok((Self { state }, handle_alloc))
    }

    /// Snapshot in-memory exporter counters (returns `None` if not in `OTEL_PROVIDER_IN_MEMORY` mode).
    #[must_use]
    pub fn in_memory_stats(&self) -> Option<COtelInMemoryStats> {
        let guard = lock_mutex(&self.state.resources);
        guard
            .as_ref()?
            .in_memory
            .as_ref()
            .map(InMemoryCapture::stats)
    }

    /// Snapshot bounded `PreparedExport` counters (returns `None` if not in `OTEL_PROVIDER_PREPARED_EXPORT*` mode).
    #[must_use]
    pub fn export_stats(&self) -> Option<COtelExportStats> {
        let guard = lock_mutex(&self.state.resources);
        guard
            .as_ref()?
            .prepared_export
            .as_ref()
            .map(PreparedExportCapture::stats)
    }

    /// Close providers and return `COtelLifecycleReport`.
    ///
    /// # Errors
    /// Returns a C-ABI status code if busy or closed.
    pub fn close(&self, fail_if_active_spans: bool) -> Result<COtelLifecycleReport, i32> {
        self.state.close_providers(fail_if_active_spans)
    }

    /// Snapshot per-partition memory usage across all 6 `Region[OtelSeg]` partitions.
    #[must_use]
    pub fn memory_report(&self) -> COtelMemoryReport {
        self.state.memory_report()
    }

    /// Number of currently active spans.
    #[must_use]
    pub fn active_spans(&self) -> usize {
        self.state.ffi_spans.active_count()
    }

    /// Drain diagnostic defect messages recorded by `OtelBackend` / `Tracer`.
    #[must_use]
    pub fn drain_diagnostics(&self) -> Vec<String> {
        let mut out = Vec::new();
        if let Ok(snap) = self.state.prepared_diagnostics.try_drain() {
            for entry in snap.entries() {
                out.push(format!("prepared({:?}): {}", entry.kind(), entry.message()));
            }
        }
        if let Ok((backend, _)) = self.state.try_backend_and_tracer() {
            for defect in backend.diagnostics().drain() {
                out.push(format!("diag: {}", defect.message()));
            }
        }
        out
    }
}

/// Prepared regional infrastructure assembled before provider startup; field order guarantees
/// worker threads join before their regional backing pools drop on early startup failure.
struct LifecycleInfra {
    shutdown_guard: ShutdownWorkersGuard,
    blocking_guard: BlockingProviderGuard,
    ffi_spans: OtelSpanTable,
    contexts: OtelContextPool,
    #[cfg(feature = "server")]
    asgi_stats: FixedIndex<'static, usize, SharedFrameValue<OtelAsgiObserverState>>,
    propagation: Propagation,
    blocking_executor: PreparedBlockingExecutor,
    shutdown_diagnostics: ShutdownDiagnostics,
    blocking_diagnostics: ShutdownDiagnostics,
    panic_pool: PreparedPanicPool,
    parkers: OtelParkerPool,
    controls: FramePool<'static>,
    carrier_frames: FramePool<'static>,
    prepared_diagnostics: PreparedDiagnostics,
}

/// Validated startup configuration extracted eagerly before touching consumer memory.
struct ValidatedStartupConfig {
    valid_cap: ValidatedOtelCapacity,
    validated_limits: PreparedProviderLimits,
    log_routing: LogRouting,
    temporality: Temporality,
    span_level: Level,
    shutdown_policy: ShutdownPolicy,
}

/// Validate capacities, segment budget, export limits, span level, and shutdown policy eagerly.
fn validate_startup_config(
    budget: &COtelSegmentBudget,
    capacity: &COtelCapacity,
    limits: &COtelExportLimits,
) -> Result<ValidatedStartupConfig, i32> {
    let valid_cap =
        validate_capacity(capacity).map_err(|err| BridgeStatus::from_memory(err).as_i32())?;
    let floor =
        compute_otel_demand(capacity).map_err(|err| BridgeStatus::from_memory(err).as_i32())?;
    validate_segment_budget(budget, &floor)
        .map_err(|err| BridgeStatus::from_memory(err).as_i32())?;
    let validated_limits = validate_export_limits(limits)?;
    let log_routing =
        decode_log_routing(limits.log_routing).ok_or(BridgeStatus::Config.as_i32())?;
    let temporality =
        decode_temporality(limits.temporality).ok_or(BridgeStatus::Config.as_i32())?;
    let span_level = decode_span_level(limits.span_level).ok_or(BridgeStatus::Config.as_i32())?;
    let shutdown_policy = ShutdownPolicy::new(
        Duration::from_millis(limits.shutdown_budget_ms),
        limits.flush_before_shutdown != 0,
    )
    .map_err(|_| BridgeStatus::Config.as_i32())?;
    Ok(ValidatedStartupConfig {
        valid_cap,
        validated_limits,
        log_routing,
        temporality,
        span_level,
        shutdown_policy,
    })
}

/// Prepare the consumer's 6-partition `Region[OtelSeg]` backing memory under `PreparedReuse`.
fn prepare_segment_memory(
    vt_guard: VTableDropGuard,
    budget: &COtelSegmentBudget,
) -> Result<PreparedMemory<'static>, i32> {
    let partitions = [
        Partition {
            id: REGION_LIFECYCLE,
            capacity: Bytes::new(budget.lifecycle_bytes),
        },
        Partition {
            id: REGION_SIGNALS,
            capacity: Bytes::new(budget.signals_bytes),
        },
        Partition {
            id: REGION_METRICS,
            capacity: Bytes::new(budget.metrics_bytes),
        },
        Partition {
            id: REGION_CARRIERS,
            capacity: Bytes::new(budget.carriers_bytes),
        },
        Partition {
            id: REGION_EXPORT,
            capacity: Bytes::new(budget.export_bytes),
        },
        Partition {
            id: REGION_SHUTDOWN,
            capacity: Bytes::new(budget.shutdown_bytes),
        },
    ];
    let owned_vtable = vt_guard.disarm();
    prepare_partitioned_segment(
        owned_vtable,
        budget.total_segment_bytes,
        budget.alignment,
        &partitions,
        REGION_LIFECYCLE,
        MemoryPolicy::PreparedReuse,
    )
    .map_err(|err| BridgeStatus::from_memory(err).as_i32())
}

/// Prepared worker pools, panic storage, and shutdown/blocking diagnostics in `REGION_SHUTDOWN`.
struct ShutdownInfra {
    shutdown_guard: ShutdownWorkersGuard,
    blocking_guard: BlockingProviderGuard,
    blocking_executor: PreparedBlockingExecutor,
    shutdown_diagnostics: ShutdownDiagnostics,
    blocking_diagnostics: ShutdownDiagnostics,
    panic_pool: PreparedPanicPool,
}

/// Prepare shutdown panic storage, diagnostic sinks, `PreparedBlockingProvider`, and
/// `PreparedShutdownWorkers` strictly inside `REGION_SHUTDOWN`.
fn prepare_shutdown_and_blocking(
    memory: &PreparedMemory<'static>,
    valid_cap: &ValidatedOtelCapacity,
) -> Result<ShutdownInfra, i32> {
    let map_mem = |err: MemoryError| BridgeStatus::from_memory(err).as_i32();
    let panic_pool = PreparedPanicPool::prepare(
        memory,
        REGION_SHUTDOWN,
        PreparedPanicConfig {
            slots: PreparedShutdownWorkers::<OtelWorkingSet>::PARKED_SHUTDOWN_PANICS,
            bytes_per_message: valid_cap.shutdown_panic_bytes,
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
    )
    .map_err(map_mem)?;
    let shutdown_diagnostics =
        ShutdownDiagnostics::prepare(memory, REGION_SHUTDOWN).map_err(map_mem)?;
    let blocking_diag_count = valid_cap
        .blocking_queue_capacity
        .get()
        .checked_mul(SHUTDOWN_DIAGNOSTIC_SINKS)
        .ok_or(BridgeStatus::MemoryBudget.as_i32())?;
    let blocking_diagnostics =
        ShutdownDiagnostics::prepare_with_count(memory, REGION_SHUTDOWN, blocking_diag_count)
            .map_err(map_mem)?;

    let blocking_envelope = ProviderNativeEnvelope {
        workers: valid_cap.blocking_workers.get(),
        stack_bytes: valid_cap.shutdown_worker_stack_bytes.get(),
        contract: "fixed OTel blocking worker for provider startup and force_flush",
    };
    let blocking_provider = PreparedBlockingProvider::prepare(
        memory,
        REGION_SHUTDOWN,
        valid_cap.blocking_queue_capacity.get(),
        blocking_envelope,
    )
    .map_err(|_| OTEL_ERR_SHUTDOWN_REFUSAL)?;
    let blocking_guard: BlockingProviderGuard = effect::effect_drop_guard! {
        value: blocking_provider,
        cleanup: join_blocking_provider as fn(PreparedBlockingProvider),
    };
    let blocking_submitter = blocking_guard.submitter().map_err(map_mem)?;
    let blocking_executor = PreparedBlockingExecutor::new(
        blocking_submitter,
        blocking_diagnostics.try_clone().map_err(map_mem)?,
    );

    let worker_envelope = ProviderNativeEnvelope {
        workers: valid_cap.shutdown_workers.get(),
        stack_bytes: valid_cap.shutdown_worker_stack_bytes.get(),
        contract: "dedicated OTel shutdown workers for ordered Logs->Traces->Metrics close",
    };
    let shutdown_workers = PreparedShutdownWorkers::<OtelWorkingSet>::prepare(
        memory,
        REGION_SHUTDOWN,
        NonZeroUsize::MIN,
        worker_envelope,
        &panic_pool,
    )
    .map_err(|_| OTEL_ERR_SHUTDOWN_REFUSAL)?;
    let shutdown_guard: ShutdownWorkersGuard = effect::effect_drop_guard! {
        value: shutdown_workers,
        cleanup: join_shutdown_workers as fn(PreparedShutdownWorkers<OtelWorkingSet>),
    };

    Ok(ShutdownInfra {
        shutdown_guard,
        blocking_guard,
        blocking_executor,
        shutdown_diagnostics,
        blocking_diagnostics,
        panic_pool,
    })
}

/// Prepare regional controls, diagnostics, parkers, worker pools, carriers, context pool,
/// and span table inside their respective disjoint partitions.
fn prepare_lifecycle_infra(
    memory: &PreparedMemory<'static>,
    valid_cap: &ValidatedOtelCapacity,
) -> Result<LifecycleInfra, i32> {
    let map_mem = |err: MemoryError| BridgeStatus::from_memory(err).as_i32();
    let frame_layout = control_frame_layout().map_err(map_mem)?;
    let controls = memory
        .frames(REGION_LIFECYCLE, valid_cap.controls_frames, frame_layout)
        .map_err(map_mem)?;
    let prepared_diagnostics = PreparedDiagnostics::prepare(
        memory,
        REGION_LIFECYCLE,
        valid_cap.diagnostics,
        DiagnosticOverflow::DiscardOldest,
    )
    .map_err(map_mem)?;
    let parkers = OtelParkerPool::prepare(memory, REGION_LIFECYCLE, valid_cap.parker_slots)
        .map_err(map_mem)?;
    #[cfg(feature = "server")]
    let asgi_stats = FixedIndex::prepare(
        memory.allocator(REGION_LIFECYCLE).map_err(map_mem)?,
        valid_cap.controls_frames,
    )
    .map_err(map_mem)?;
    let shutdown = prepare_shutdown_and_blocking(memory, valid_cap)?;
    let (carrier_frames, propagation, contexts, ffi_spans) =
        prepare_carriers_and_spans(memory, valid_cap)?;

    Ok(LifecycleInfra {
        shutdown_guard: shutdown.shutdown_guard,
        blocking_guard: shutdown.blocking_guard,
        ffi_spans,
        contexts,
        #[cfg(feature = "server")]
        asgi_stats,
        propagation,
        blocking_executor: shutdown.blocking_executor,
        shutdown_diagnostics: shutdown.shutdown_diagnostics,
        blocking_diagnostics: shutdown.blocking_diagnostics,
        panic_pool: shutdown.panic_pool,
        parkers,
        controls,
        carrier_frames,
        prepared_diagnostics,
    })
}

/// Prepare regional W3C propagation carriers, `OtelContextPool`, and `OtelSpanTable`.
fn prepare_carriers_and_spans(
    memory: &PreparedMemory<'static>,
    valid_cap: &ValidatedOtelCapacity,
) -> Result<
    (
        FramePool<'static>,
        Propagation,
        OtelContextPool,
        OtelSpanTable,
    ),
    i32,
> {
    let map_mem = |err: MemoryError| BridgeStatus::from_memory(err).as_i32();
    let carrier_layout = carrier_frame_layout().map_err(map_mem)?;
    let carrier_frames = memory
        .frames(REGION_CARRIERS, CARRIER_FRAMES, carrier_layout)
        .map_err(map_mem)?;
    let prepared_carriers =
        PreparedPropagationCarriers::prepare(memory, REGION_CARRIERS, valid_cap.propagation)
            .map_err(map_mem)?;
    let carriers_shared = carrier_frames
        .reserve()
        .map_err(map_mem)?
        .initialize_shared(prepared_carriers);
    let composite_prop = TextMapCompositePropagator::new(vec![
        Box::new(TraceContextPropagator::new()),
        Box::new(BaggagePropagator::new()),
    ]);
    let propagation = Propagation::new(&carrier_frames, composite_prop)
        .map_err(map_mem)?
        .with_prepared_carriers(carriers_shared);
    let contexts = OtelContextPool::prepare(memory, REGION_CARRIERS, valid_cap.context_slots)
        .map_err(map_mem)?;
    let ffi_spans = OtelSpanTable::prepare(
        memory,
        REGION_SIGNALS,
        valid_cap.signals.tracing.spans,
        valid_cap.parker_slots,
        valid_cap.run_frame_size,
    )
    .map_err(map_mem)?;
    Ok((carrier_frames, propagation, contexts, ffi_spans))
}

/// Build `Resource` and `ProviderFactories` for the caller-selected `provider_mode` with explicit
/// `AdmissionCapacity::Bounded(validated_limits.native_access)`.
fn build_provider_factories(
    memory: &PreparedMemory<'static>,
    valid_cap: &ValidatedOtelCapacity,
    validated_limits: PreparedProviderLimits,
    provider_mode: u8,
    temporality: Temporality,
    service_name: &str,
) -> Result<ProviderSetup, i32> {
    let map_mem = |err: MemoryError| BridgeStatus::from_memory(err).as_i32();
    let admission = AdmissionCapacity::Bounded(validated_limits.native_access);
    let resource = if service_name.is_empty() {
        Resource::builder_empty().build()
    } else {
        Resource::builder_empty()
            .with_attribute(KeyValue::new("service.name", service_name.to_owned()))
            .build()
    };

    match provider_mode {
        OTEL_PROVIDER_NOOP => {
            let res_t = resource.clone();
            let res_m = resource.clone();
            let res_l = resource;
            let factories = ProviderFactories::new(
                admission,
                move |b| Ok(b.with_resource(res_t.clone()).build()),
                move |b| Ok(b.with_resource(res_m.clone()).build()),
                move |b| Ok(b.with_resource(res_l.clone()).build()),
            );
            Ok((factories, None, None, OtelWorkingSet::Noop))
        }
        OTEL_PROVIDER_IN_MEMORY => {
            let capture =
                InMemoryCapture::prepare(memory, REGION_EXPORT, temporality).map_err(map_mem)?;
            let trace_capture = capture.try_clone().map_err(map_mem)?;
            let metric_capture = capture.try_clone().map_err(map_mem)?;
            let log_capture = capture.try_clone().map_err(map_mem)?;
            let keep = OtelWorkingSet::InMemory(capture.try_clone().map_err(map_mem)?);
            let span_limits = validated_limits.spans;
            let metric_interval = validated_limits.metric_interval;
            let res_t = resource.clone();
            let res_m = resource.clone();
            let res_l = resource;
            let factories = ProviderFactories::new(
                admission,
                move |b| {
                    let processor = trace_capture
                        .span_processor()
                        .map_err(NativeError::Memory)?;
                    Ok(b.with_resource(res_t.clone())
                        .with_span_limits(span_limits)
                        .with_span_processor(processor)
                        .build())
                },
                move |b| {
                    let reader = metric_capture
                        .metric_reader(metric_interval)
                        .map_err(NativeError::Memory)?;
                    Ok(b.with_resource(res_m.clone()).with_reader(reader).build())
                },
                move |b| {
                    let processor = log_capture.log_processor().map_err(NativeError::Memory)?;
                    Ok(b.with_resource(res_l.clone())
                        .with_log_processor(processor)
                        .build())
                },
            );
            Ok((factories, Some(capture), None, keep))
        }
        OTEL_PROVIDER_PREPARED_EXPORT | OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE => {
            let capture = if provider_mode == OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE {
                PreparedExportCapture::prepare_console(memory, REGION_EXPORT, valid_cap.export)
            } else {
                PreparedExportCapture::prepare(memory, REGION_EXPORT, valid_cap.export)
            }
            .map_err(map_mem)?;
            let factories = ProviderFactories::prepared_export(
                validated_limits,
                resource,
                Sampler::AlwaysOn,
                Arc::clone(&capture.export),
            )
            .map_err(status_from_export_config)?;
            let keep =
                OtelWorkingSet::PreparedExport(capture.counters.try_clone().map_err(map_mem)?);
            Ok((factories, None, Some(capture), keep))
        }
        _ => Err(BridgeStatus::Config.as_i32()),
    }
}

/// Reserve independent shutdown command + `PreparedProviderLifecycle` and acquire SDK providers
/// through framed `otel! { start_prepared; storage: ..., ... }` inside regional `RunFrames`.
fn start_prepared_providers(
    memory: &PreparedMemory<'static>,
    infra: &LifecycleInfra,
    valid_cap: &ValidatedOtelCapacity,
    factories: ProviderFactories,
    native_access: NonZeroUsize,
    working_set: OtelWorkingSet,
    shutdown_policy: ShutdownPolicy,
) -> Result<PreparedOwnedProviders<OtelWorkingSet>, i32> {
    let map_mem = |err: MemoryError| BridgeStatus::from_memory(err).as_i32();
    let provider_budget = infra
        .shutdown_diagnostics
        .budget(working_set)
        .map_err(|_| OTEL_ERR_SHUTDOWN_REFUSAL)?;
    let shutdown_cmd = infra
        .shutdown_guard
        .reserve(provider_budget)
        .map_err(|_| OTEL_ERR_SHUTDOWN_REFUSAL)?;
    let lifecycle_prep = PreparedProviderLifecycle::prepare(
        memory,
        REGION_LIFECYCLE,
        factories,
        native_access,
        valid_cap.lifecycle_additional_observers,
        shutdown_cmd,
    )
    .map_err(map_mem)?;

    let startup_exec = infra.blocking_executor.try_clone().map_err(map_mem)?;
    let startup_env = Arc::new(PreparedBlockingEnv::new(startup_exec));
    let startup_storage: EffectConstruction<PreparedBlockingEnv, PreparedProviderLifecycleError> =
        effect::effect! {
            construction;
            pool: &infra.controls,
            on_capacity: PreparedProviderLifecycleError::Observe,
        }
        .map_err(map_mem)?;
    let start_frames = infra.ffi_spans.clone_run_frames().map_err(map_mem)?;
    let start_prog = effect_otel::otel! {
        start_prepared;
        storage: &startup_storage,
        prepared: lifecycle_prep,
        shutdown: shutdown_policy,
    };
    let start_exit = infra
        .parkers
        .drive(effect::effect! {
            run_with_frames;
            program: start_prog,
            environment: startup_env,
            frames: start_frames,
        })
        .map_err(map_mem)?;
    drop(start_prog);
    drop(startup_storage);

    match start_exit {
        Exit::Success(owned) => Ok(owned),
        Exit::Fail(PreparedProviderLifecycleError::Acquire(_)) => Err(OTEL_ERR_LIFECYCLE_ACQUIRE),
        Exit::Fail(PreparedProviderLifecycleError::Close(_)) => Err(OTEL_ERR_LIFECYCLE_CLOSE),
        Exit::Fail(PreparedProviderLifecycleError::Observe(err)) => {
            Err(BridgeStatus::from_memory(err).as_i32())
        }
        Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
            Err(BridgeStatus::Defect.as_i32())
        }
    }
}

/// Prepare regional `MetricDefsOwner`, primary `OtelMetricRecorder`, and validation recorder
/// inside `REGION_METRICS`.
fn prepare_metric_recorders(
    memory: &PreparedMemory<'static>,
    valid_cap: &ValidatedOtelCapacity,
    borrowed_providers: &BorrowedProviders,
    scope: &InstrumentationScope,
) -> Result<(MetricDefsOwner, OtelMetricRecorder, OtelMetricRecorder), i32> {
    let map_mem = |err: MemoryError| BridgeStatus::from_memory(err).as_i32();
    let defs_index = FixedIndex::prepare(
        memory.allocator(REGION_METRICS).map_err(map_mem)?,
        valid_cap.metric_descriptors.get(),
    )
    .map_err(map_mem)?;
    let metric_defs = regional_owner_in(
        RwLock::new(defs_index),
        memory.allocator(REGION_METRICS).map_err(map_mem)?,
    )
    .map_err(map_mem)?;
    let defs_for_policy = metric_defs.try_clone().map_err(map_mem)?;
    let metric_policy = MetricPolicy::new(
        valid_cap.metric_descriptors,
        valid_cap.metric_series_per_descriptor,
        move |descriptor: &MetricDescriptor| {
            let name = descriptor.name().as_str();
            if let Some(key) = MetricNameKey::try_from_str(name)
                && let Some(def) = read_rwlock(&defs_for_policy).get(&key).cloned()
            {
                return Ok(def);
            }
            Ok(match descriptor.kind() {
                MetricKind::Counter => MetricDefinition {
                    kind: NativeInstrumentKind::CounterU64,
                    unit: Arc::from(""),
                    latency_unit: None,
                },
                MetricKind::Gauge => MetricDefinition {
                    kind: NativeInstrumentKind::GaugeI64,
                    unit: Arc::from(""),
                    latency_unit: None,
                },
                MetricKind::Latency => MetricDefinition {
                    kind: NativeInstrumentKind::HistogramU64,
                    unit: Arc::from("ns"),
                    latency_unit: Some(effect_otel::LatencyUnit::Nanoseconds),
                },
            })
        },
        |labels| Ok(labels.clone()),
    );
    let metric_recorder = OtelMetricRecorder::new_prepared(
        borrowed_providers.try_clone().map_err(map_mem)?,
        scope.clone(),
        metric_policy,
        memory,
        REGION_METRICS,
        valid_cap.metrics,
    )
    .map_err(|err| status_from_metric_error(&err))?;

    let noop_traces = SdkTracerProvider::builder().build();
    let noop_metrics = SdkMeterProvider::builder().build();
    let noop_logs = SdkLoggerProvider::builder().build();
    let noop_borrowed =
        BorrowedProviders::new(&noop_traces, &noop_metrics, &noop_logs).map_err(map_mem)?;
    let validator_policy = MetricPolicy::new(
        valid_cap.metric_descriptors,
        NonZeroUsize::MIN,
        |_| Err(OtelMetricError::InvalidDefinition),
        |labels| Ok(labels.clone()),
    );
    let def_validator = OtelMetricRecorder::new_prepared(
        noop_borrowed,
        scope.clone(),
        validator_policy,
        memory,
        REGION_METRICS,
        validator_metric_capacity(),
    )
    .map_err(|err| status_from_metric_error(&err))?;

    Ok((metric_defs, metric_recorder, def_validator))
}

/// Compose metric recorders, subscriber dispatch, prepared `OtelBackend`, `Tracer`, and `OtelBridgeEnv`.
#[allow(clippy::type_complexity)]
fn prepare_metrics_and_backend(
    memory: &PreparedMemory<'static>,
    infra: &LifecycleInfra,
    valid_cap: &ValidatedOtelCapacity,
    borrowed_providers: &BorrowedProviders,
    scope_name: &str,
    log_routing: LogRouting,
    span_level: Level,
) -> Result<
    (
        MetricDefsOwner,
        OtelMetricRecorder,
        Arc<OtelBackend>,
        Arc<Tracer>,
        Arc<OtelBridgeEnv>,
    ),
    i32,
> {
    let map_mem = |err: MemoryError| BridgeStatus::from_memory(err).as_i32();
    let scope = InstrumentationScope::builder(scope_name.to_owned()).build();
    let (metric_defs, metric_recorder, def_validator) =
        prepare_metric_recorders(memory, valid_cap, borrowed_providers, &scope)?;

    let dispatch = OtelBackend::dispatch(borrowed_providers, scope, log_routing)
        .map_err(|err| status_from_native_error(&err))?;
    let base_tracing =
        TracingStorage::prepare(&infra.controls, memory, REGION_LIFECYCLE, NonZeroUsize::MIN)
            .map_err(map_mem)?;
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Bounded(valid_cap.diagnostics.entries),
        DiagnosticOverflow::DiscardOldest,
    );
    let redaction = Redaction::new(
        |annotations| Ok(annotations.clone()),
        |attributes| Ok(attributes.to_vec()),
        |message| Ok(Arc::from(message)),
    );
    let prepared_redaction =
        PreparedOtelRedaction::from_functions(copy_otel_annotations, copy_otel_attributes);
    let backend_storage = OtelBackendStorage {
        tracing: &base_tracing,
        controls: &infra.controls,
    };
    let otel_backend = OtelBackend::new(
        dispatch,
        &backend_storage,
        diagnostics,
        borrowed_providers.try_clone().map_err(map_mem)?,
        OtelContext::default(),
        redaction,
        metric_recorder,
        span_level,
    )
    .map_err(map_mem)?
    .with_prepared_signals(
        memory,
        REGION_SIGNALS,
        valid_cap.signals,
        prepared_redaction,
        infra.prepared_diagnostics.try_clone().map_err(map_mem)?,
    )
    .map_err(map_mem)?;

    // Drop temporary bootstrap `TracingStorage` BEFORE `otel_backend.tracer()` reserves
    // its permanent callback frame so steady-state active frames stay at `ACTIVE_STANDALONE_CONTROL_FRAMES`.
    drop(base_tracing);

    let otel_tracer = otel_backend.tracer().map_err(map_mem)?;
    let otel_backend = Arc::new(otel_backend);
    let otel_tracer = Arc::new(otel_tracer);
    let bridge_env = Arc::new(OtelBridgeEnv::new(
        Arc::clone(&otel_backend),
        Arc::clone(&otel_tracer),
    ));

    Ok((
        metric_defs,
        def_validator,
        otel_backend,
        otel_tracer,
        bridge_env,
    ))
}

/// Validate explicit SDK batch, metric, and span limits from C-ABI `COtelExportLimits`.
fn validate_export_limits(limits: &COtelExportLimits) -> Result<PreparedProviderLimits, i32> {
    let native_access =
        NonZeroUsize::new(limits.native_access).ok_or(BridgeStatus::Config.as_i32())?;
    let trace_queue = NonZeroUsize::new(limits.trace_queue).ok_or(OTEL_ERR_EXPORT_CONFIG_BATCH)?;
    let trace_batch = NonZeroUsize::new(limits.trace_batch).ok_or(OTEL_ERR_EXPORT_CONFIG_BATCH)?;
    let max_concurrent_exports =
        NonZeroUsize::new(limits.max_concurrent_exports).ok_or(OTEL_ERR_EXPORT_CONFIG_BATCH)?;
    if trace_batch > trace_queue
        || limits.trace_interval_ms == 0
        || limits.trace_record_bytes == 0
        || limits.max_export_timeout_ms == 0
    {
        return Err(OTEL_ERR_EXPORT_CONFIG_BATCH);
    }
    let log_queue = NonZeroUsize::new(limits.log_queue).ok_or(OTEL_ERR_EXPORT_CONFIG_BATCH)?;
    let log_batch = NonZeroUsize::new(limits.log_batch).ok_or(OTEL_ERR_EXPORT_CONFIG_BATCH)?;
    if log_batch > log_queue || limits.log_interval_ms == 0 || limits.log_record_bytes == 0 {
        return Err(OTEL_ERR_EXPORT_CONFIG_BATCH);
    }
    let metric_series =
        NonZeroUsize::new(limits.metric_series_limit).ok_or(OTEL_ERR_EXPORT_CONFIG_METRICS)?;
    let metrics_per_export =
        NonZeroUsize::new(limits.metrics_per_export).ok_or(OTEL_ERR_EXPORT_CONFIG_METRICS)?;
    if limits.metric_interval_ms == 0 || metric_series.get() == usize::MAX {
        return Err(OTEL_ERR_EXPORT_CONFIG_METRICS);
    }
    let temporality =
        decode_temporality(limits.temporality).ok_or(OTEL_ERR_EXPORT_CONFIG_METRICS)?;

    if limits.max_events_per_span == 0
        || limits.max_attributes_per_span == 0
        || limits.max_links_per_span == 0
        || limits.max_attributes_per_event == 0
        || limits.max_attributes_per_link == 0
    {
        return Err(BridgeStatus::Config.as_i32());
    }
    let span_limits = SpanLimits {
        max_events_per_span: limits.max_events_per_span,
        max_attributes_per_span: limits.max_attributes_per_span,
        max_links_per_span: limits.max_links_per_span,
        max_attributes_per_event: limits.max_attributes_per_event,
        max_attributes_per_link: limits.max_attributes_per_link,
    };
    let max_export_timeout = Duration::from_millis(limits.max_export_timeout_ms);

    Ok(PreparedProviderLimits {
        native_access,
        spans: span_limits,
        traces: PreparedBatchLimits {
            queue: trace_queue,
            batch: trace_batch,
            record_bytes: Bytes::new(limits.trace_record_bytes),
            interval: Duration::from_millis(limits.trace_interval_ms),
            max_export_timeout,
            max_concurrent_exports,
        },
        logs: PreparedBatchLimits {
            queue: log_queue,
            batch: log_batch,
            record_bytes: Bytes::new(limits.log_record_bytes),
            interval: Duration::from_millis(limits.log_interval_ms),
            max_export_timeout,
            max_concurrent_exports: NonZeroUsize::MIN,
        },
        log_nesting: limits.log_nesting,
        metric_series,
        metrics_per_export,
        metric_interval: Duration::from_millis(limits.metric_interval_ms),
        temporality,
    })
}

/// Decode a nullable `MojoSlice` pointer into a borrowed UTF-8 `&str`.
fn slice_to_str<'a>(ptr: *const MojoSlice) -> Result<&'a str, i32> {
    if ptr.is_null() {
        return Ok("");
    }
    // SAFETY: caller passes a valid `MojoSlice` pointing to readable UTF-8 bytes.
    let bytes = unsafe { (*ptr).as_bytes() }.ok_or(BridgeStatus::Invalid.as_i32())?;
    core::str::from_utf8(bytes).map_err(|_| BridgeStatus::Invalid.as_i32())
}

/// Decode a nullable `MojoSlice` pointer into a borrowed `&[u8]`.
fn slice_to_bytes<'a>(ptr: *const MojoSlice) -> Result<&'a [u8], i32> {
    if ptr.is_null() {
        return Ok(&[]);
    }
    // SAFETY: caller passes a valid `MojoSlice` pointing to readable bytes.
    unsafe { (*ptr).as_bytes() }.ok_or(BridgeStatus::Invalid.as_i32())
}

/// Write a status code to an optional C-ABI out-pointer.
fn write_optional_status(out_status: *mut i32, code: i32) {
    if !out_status.is_null() {
        // SAFETY: caller supplied a valid writable status out-pointer.
        unsafe { *out_status = code };
    }
}

/// Insert `ctx` into `handle`'s regional `OtelContextPool` in `REGION_CARRIERS`, writing `out_status`.
fn insert_regional_context(
    handle: &OtelBridgeHandle,
    ctx: OtelContext,
    out_status: *mut i32,
) -> *mut OtelContext {
    match handle.state.contexts.insert_raw(ctx) {
        Ok(ptr) => {
            write_optional_status(out_status, BridgeStatus::Ok.as_i32());
            ptr
        }
        Err(err) => {
            write_optional_status(out_status, BridgeStatus::from_memory(err).as_i32());
            core::ptr::null_mut()
        }
    }
}

/// Clone `OtelBridgeEnv` and check whether provider admission is currently open.
fn clone_bridge_env_and_open(handle: &OtelBridgeHandle) -> Result<(Arc<OtelBridgeEnv>, bool), i32> {
    let pair = lock_mutex(&handle.state.resources).as_ref().map(|res| {
        (
            Arc::clone(&res.bridge_env),
            res.borrowed_providers.ensure_open().is_ok(),
        )
    });
    pair.ok_or(OTEL_ERR_PROVIDER_CLOSED)
}

// ---------------------------------------------------------------------------
// C-ABI Exports (Demand, Lifecycle, Spans, Metrics, Logs, Context, Propagation)
// ---------------------------------------------------------------------------

/// Query exact checked lower-bound memory demand from untouched `crates/effect_otel`.
///
/// # Safety
/// `capacity` and `out_demand` must be non-null valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_query_demand(
    capacity: *const COtelCapacity,
    out_demand: *mut COtelDemand,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if capacity.is_null() || out_demand.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: validated non-null pointers.
        let cap = unsafe { *capacity };
        match compute_otel_demand(&cap) {
            Ok(demand) => {
                unsafe { *out_demand = demand };
                BridgeStatus::Ok.as_i32()
            }
            Err(err) => BridgeStatus::from_memory(err).as_i32(),
        }
    })
}

/// Create an owned `OtelBridgeHandle` placed directly inside consumer's dedicated `Region[OtelSeg]`
/// via `regional_into_raw` (zero global-heap `Box::new`).
///
/// Takes ownership of `allocator` (invoking `drop_ctx` on error or destroy).
///
/// # Safety
/// `allocator`, `budget`, `capacity`, and `limits` must be non-null valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_create(
    allocator: *const MojoAllocatorVTable,
    budget: *const COtelSegmentBudget,
    capacity: *const COtelCapacity,
    limits: *const COtelExportLimits,
    scope_name: *const MojoSlice,
    service_name: *const MojoSlice,
    out_status: *mut i32,
) -> *mut OtelBridgeHandle {
    ffi_guard(core::ptr::null_mut(), || {
        let write_status = |code: i32| {
            if !out_status.is_null() {
                // SAFETY: caller supplied a valid writable status pointer.
                unsafe { *out_status = code };
            }
        };
        if allocator.is_null() || budget.is_null() || capacity.is_null() || limits.is_null() {
            write_status(BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        }
        // SAFETY: validated non-null pointers.
        let vt = unsafe { *allocator };
        let vt_guard = VTableDropGuard::new(vt);
        let seg = unsafe { *budget };
        let cap = unsafe { *capacity };
        let lim = unsafe { *limits };
        let Ok(scope) = slice_to_str(scope_name) else {
            drop(vt_guard);
            write_status(BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        let Ok(service) = slice_to_str(service_name) else {
            drop(vt_guard);
            write_status(BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        match OtelBridgeHandle::create_raw(vt_guard, seg, &cap, lim, scope, service) {
            Ok(raw) => {
                write_status(BridgeStatus::Ok.as_i32());
                raw
            }
            Err(code) => {
                write_status(code);
                core::ptr::null_mut()
            }
        }
    })
}

/// Destroy a regional `OtelBridgeHandle`, closing providers if still open and returning `Region[OtelSeg]`.
///
/// # Safety
/// `handle` must be null or previously returned by `effect_otel_create` and freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_destroy(handle: *mut OtelBridgeHandle) {
    ffi_guard((), || {
        if !handle.is_null() {
            // SAFETY: caller transfers sole ownership of the regional `OtelBridgeHandle` back to Rust.
            drop(unsafe { regional_from_raw::<OtelBridgeHandle>(handle.cast()) });
        }
    });
}

/// Check whether provider admission is still open (`0 = Ok`, `100 = ProviderClosed`).
///
/// # Safety
/// `handle` must be a valid `*const OtelBridgeHandle`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_providers_ensure_open(handle: *const OtelBridgeHandle) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        match clone_bridge_env_and_open(handle) {
            Ok((_, true)) => BridgeStatus::Ok.as_i32(),
            Ok((_, false)) => OTEL_ERR_PROVIDER_CLOSED,
            Err(code) => code,
        }
    })
}

/// Force-flush all 3 signals (`Logs -> Traces -> Metrics`) while keeping providers open.
///
/// # Safety
/// `handle` must be a valid `*const OtelBridgeHandle`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_providers_flush(handle: *const OtelBridgeHandle) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        handle.state.flush_providers()
    })
}

/// Close `PreparedOwnedProviders` on `PreparedShutdownWorkers` (`Logs -> Traces -> Metrics`).
///
/// # Safety
/// `handle` must be non-null; `out_report` may be null or a valid writable pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_providers_close(
    handle: *const OtelBridgeHandle,
    fail_if_active_spans: u8,
    out_report: *mut COtelLifecycleReport,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        match handle.close(fail_if_active_spans != 0) {
            Ok(report) => {
                if !out_report.is_null() {
                    // SAFETY: caller supplied a valid writable pointer.
                    unsafe { *out_report = report };
                }
                report.outcome_code
            }
            Err(code) => code,
        }
    })
}

/// Start a live OpenTelemetry span through untouched `effect_otel::Otel::span`.
///
/// # Safety
/// `handle`, `name`, and `out_span_handle` must be valid pointers; optional pointers may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_span_start(
    handle: *const OtelBridgeHandle,
    name: *const MojoSlice,
    span_kind: u8,
    parent_span_handle: u64,
    parent_ctx: *const OtelContext,
    packed_annotations: *const MojoSlice,
    packed_attributes: *const MojoSlice,
    packed_links: *const MojoSlice,
    out_span_handle: *mut u64,
    out_context: *mut COtelSpanContext,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if name.is_null() || out_span_handle.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Some(kind) = decode_span_kind(span_kind) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(name_str) = slice_to_str(name) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(ann_bytes) = slice_to_bytes(packed_annotations) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(attr_bytes) = slice_to_bytes(packed_attributes) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(link_bytes) = slice_to_bytes(packed_links) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(annotations) = decode_annotations(ann_bytes) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(attributes) = decode_typed_attributes(attr_bytes) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(links) = decode_links(link_bytes) else {
            return BridgeStatus::Invalid.as_i32();
        };
        // SAFETY: optional parent context pointer validated non-null before deref.
        let explicit_parent = if parent_ctx.is_null() {
            None
        } else {
            Some(unsafe { &*parent_ctx })
        };
        let (env, open) = match clone_bridge_env_and_open(handle) {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        match handle.state.ffi_spans.start_span(
            &env,
            open,
            name_str,
            kind,
            parent_span_handle,
            explicit_parent,
            annotations,
            attributes,
            links,
        ) {
            Ok((span_handle, abi_ctx)) => {
                // SAFETY: caller supplied valid out-pointers.
                unsafe { *out_span_handle = span_handle };
                if !out_context.is_null() {
                    unsafe { *out_context = abi_ctx };
                }
                BridgeStatus::Ok.as_i32()
            }
            Err(code) => code,
        }
    })
}

/// Finish a live OpenTelemetry span with exact `SpanOutcome` (`0..=4`) and `cleanup_failed`.
///
/// # Safety
/// `handle` must be a valid `*const OtelBridgeHandle`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_span_finish(
    handle: *const OtelBridgeHandle,
    span_handle: u64,
    outcome_code: u8,
    cleanup_failed: u8,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Some(outcome) = decode_span_outcome(outcome_code) else {
            return BridgeStatus::Invalid.as_i32();
        };
        match handle.state.ffi_spans.finish_span(
            &handle.state.parkers,
            span_handle,
            outcome,
            cleanup_failed != 0,
        ) {
            Ok(()) => BridgeStatus::Ok.as_i32(),
            Err(code) => code,
        }
    })
}

/// Add a typed attribute (`0=Bool, 1=I64, 2=F64, 3=String`) to a live span via `otel! { attribute; ... }`.
///
/// # Safety
/// `handle` and `key` must be non-null valid pointers; `str_val` must be valid when `value_tag == 3`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_span_attribute(
    handle: *const OtelBridgeHandle,
    span_handle: u64,
    key: *const MojoSlice,
    value_tag: u8,
    bool_val: u8,
    i64_val: i64,
    f64_val: f64,
    str_val: *const MojoSlice,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if key.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(key_str) = slice_to_str(key) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let value = match value_tag {
            OTEL_ATTR_BOOL => Value::Bool(bool_val != 0),
            OTEL_ATTR_I64 => Value::I64(i64_val),
            OTEL_ATTR_F64 => Value::F64(f64_val),
            OTEL_ATTR_STRING => {
                let Ok(s) = slice_to_str(str_val) else {
                    return BridgeStatus::Invalid.as_i32();
                };
                Value::String(s.to_owned().into())
            }
            _ => return BridgeStatus::Invalid.as_i32(),
        };
        let (env, open) = match clone_bridge_env_and_open(handle) {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        if !open {
            return OTEL_ERR_PROVIDER_CLOSED;
        }
        let Some((span_id, _)) = handle.state.ffi_spans.lookup(span_handle) else {
            return OTEL_ERR_NO_ACTIVE_SPAN;
        };
        let storage = match handle.state.ffi_spans.signal_storage() {
            Ok(storage) => storage,
            Err(err) => return BridgeStatus::from_memory(err).as_i32(),
        };
        let program =
            attribute_effect_in(&storage, span_id, KeyValue::new(key_str.to_owned(), value));
        match handle
            .state
            .ffi_spans
            .run_signal_effect(&handle.state.parkers, &env, &program)
        {
            Ok(()) => BridgeStatus::Ok.as_i32(),
            Err(err) => status_from_native_error(&err),
        }
    })
}

/// Emit a trace event with optional packed typed attributes on a live span via `otel! { event; ... }`.
///
/// # Safety
/// `handle` and `event_name` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_span_event(
    handle: *const OtelBridgeHandle,
    span_handle: u64,
    event_name: *const MojoSlice,
    packed_attributes: *const MojoSlice,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if event_name.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(name_str) = slice_to_str(event_name) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(attr_bytes) = slice_to_bytes(packed_attributes) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(attrs) = decode_typed_attributes(attr_bytes) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let (env, open) = match clone_bridge_env_and_open(handle) {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        if !open {
            return OTEL_ERR_PROVIDER_CLOSED;
        }
        let Some((span_id, _)) = handle.state.ffi_spans.lookup(span_handle) else {
            return OTEL_ERR_NO_ACTIVE_SPAN;
        };
        let storage = match handle.state.ffi_spans.signal_storage() {
            Ok(storage) => storage,
            Err(err) => return BridgeStatus::from_memory(err).as_i32(),
        };
        let program = event_effect_in(&storage, span_id, name_str.to_owned(), attrs);
        match handle
            .state
            .ffi_spans
            .run_signal_effect(&handle.state.parkers, &env, &program)
        {
            Ok(()) => BridgeStatus::Ok.as_i32(),
            Err(err) => status_from_native_error(&err),
        }
    })
}

/// Set status (`0=Unset, 1=Ok, 2=Error`) on a live span via `effect_otel::Otel::status`.
///
/// # Safety
/// `handle` must be a valid non-null pointer; `description` may be null or a valid UTF-8 slice.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_span_status(
    handle: *const OtelBridgeHandle,
    span_handle: u64,
    status_code: u8,
    description: *const MojoSlice,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let status = match status_code {
            OTEL_STATUS_UNSET => Status::Unset,
            OTEL_STATUS_OK => Status::Ok,
            OTEL_STATUS_ERROR => {
                let Ok(desc) = slice_to_str(description) else {
                    return BridgeStatus::Invalid.as_i32();
                };
                Status::error(desc.to_owned())
            }
            _ => return BridgeStatus::Invalid.as_i32(),
        };
        let (env, open) = match clone_bridge_env_and_open(handle) {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        if !open {
            return OTEL_ERR_PROVIDER_CLOSED;
        }
        let Some((span_id, _)) = handle.state.ffi_spans.lookup(span_handle) else {
            return OTEL_ERR_NO_ACTIVE_SPAN;
        };
        let storage = match handle.state.ffi_spans.signal_storage() {
            Ok(storage) => storage,
            Err(err) => return BridgeStatus::from_memory(err).as_i32(),
        };
        let program = status_effect_in(&storage, span_id, status);
        match handle
            .state
            .ffi_spans
            .run_signal_effect(&handle.state.parkers, &env, &program)
        {
            Ok(()) => BridgeStatus::Ok.as_i32(),
            Err(err) => status_from_native_error(&err),
        }
    })
}

/// Add a distributed link with optional packed typed attributes to a live span via `effect_otel::Otel::link`.
///
/// # Safety
/// `handle`, `trace_id_ptr` (16 bytes), and `span_id_ptr` (8 bytes) must be non-null valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_span_link(
    handle: *const OtelBridgeHandle,
    span_handle: u64,
    trace_id_ptr: *const u8,
    span_id_ptr: *const u8,
    trace_flags: u8,
    is_remote: u8,
    packed_attributes: *const MojoSlice,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if trace_id_ptr.is_null() || span_id_ptr.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(attr_bytes) = slice_to_bytes(packed_attributes) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(attrs) = decode_typed_attributes(attr_bytes) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let mut trace_bytes = [0_u8; OTEL_TRACE_ID_BYTES];
        let mut span_bytes = [0_u8; OTEL_SPAN_ID_BYTES];
        // SAFETY: caller guarantees `OTEL_TRACE_ID_BYTES` (16) and `OTEL_SPAN_ID_BYTES` (8) readable bytes.
        unsafe {
            core::ptr::copy_nonoverlapping(
                trace_id_ptr,
                trace_bytes.as_mut_ptr(),
                OTEL_TRACE_ID_BYTES,
            );
            core::ptr::copy_nonoverlapping(
                span_id_ptr,
                span_bytes.as_mut_ptr(),
                OTEL_SPAN_ID_BYTES,
            );
        }
        let sc = SpanContext::new(
            TraceId::from_bytes(trace_bytes),
            SpanId::from_bytes(span_bytes),
            TraceFlags::new(trace_flags),
            is_remote != 0,
            TraceState::default(),
        );
        let (env, open) = match clone_bridge_env_and_open(handle) {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        if !open {
            return OTEL_ERR_PROVIDER_CLOSED;
        }
        let Some((span_id, _)) = handle.state.ffi_spans.lookup(span_handle) else {
            return OTEL_ERR_NO_ACTIVE_SPAN;
        };
        let storage = match handle.state.ffi_spans.signal_storage() {
            Ok(storage) => storage,
            Err(err) => return BridgeStatus::from_memory(err).as_i32(),
        };
        let program = link_effect_in(&storage, span_id, Link::new(sc, attrs, 0));
        match handle
            .state
            .ffi_spans
            .run_signal_effect(&handle.state.parkers, &env, &program)
        {
            Ok(()) => BridgeStatus::Ok.as_i32(),
            Err(err) => status_from_native_error(&err),
        }
    })
}

/// Capture a regional detached `OtelContext` handle from a live span handle inside `REGION_CARRIERS`.
///
/// # Safety
/// `handle` must be a valid non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_span_current_context(
    handle: *const OtelBridgeHandle,
    span_handle: u64,
    out_status: *mut i32,
) -> *mut OtelContext {
    ffi_guard(core::ptr::null_mut(), || {
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            write_optional_status(out_status, BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        let Some((_, ctx)) = handle.state.ffi_spans.lookup(span_handle) else {
            write_optional_status(out_status, OTEL_ERR_NO_ACTIVE_SPAN);
            return core::ptr::null_mut();
        };
        insert_regional_context(handle, ctx, out_status)
    })
}

/// Emit a redacted log correlated with either a live span or a detached `OtelContext` envelope.
///
/// # Safety
/// `handle` and `message` must be non-null valid pointers; optional pointers may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_log_emit(
    handle: *const OtelBridgeHandle,
    level_code: u8,
    message: *const MojoSlice,
    span_handle: u64,
    envelope_ctx: *const OtelContext,
    packed_annotations: *const MojoSlice,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if message.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Some(level) = decode_log_level(level_code) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(msg_str) = slice_to_str(message) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(ann_bytes) = slice_to_bytes(packed_annotations) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(annotations) = decode_annotations(ann_bytes) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let (env, open) = match clone_bridge_env_and_open(handle) {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        if !open {
            return OTEL_ERR_PROVIDER_CLOSED;
        }
        let span_id = if span_handle != 0 {
            handle.state.ffi_spans.lookup(span_handle).map(|(id, _)| id)
        } else {
            None
        };
        let detached = if span_id.is_none() && !envelope_ctx.is_null() {
            Some(unsafe { (*envelope_ctx).clone() })
        } else {
            None
        };
        let storage = match handle.state.ffi_spans.signal_storage() {
            Ok(storage) => storage,
            Err(err) => return BridgeStatus::from_memory(err).as_i32(),
        };
        let program = log_effect_in(&storage, span_id, detached, annotations, level, msg_str);
        match handle
            .state
            .ffi_spans
            .run_signal_effect(&handle.state.parkers, &env, &program)
        {
            Ok(()) => BridgeStatus::Ok.as_i32(),
            Err(err) => status_from_native_error(&err),
        }
    })
}

/// Register an explicit `MetricDefinition` validated by untouched `OtelMetricRecorder::native`.
///
/// # Safety
/// `handle` and `name` must be non-null valid pointers; `unit` may be null for dimensionless metrics.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_metric_register(
    handle: *const OtelBridgeHandle,
    name: *const MojoSlice,
    instrument_kind: u8,
    unit: *const MojoSlice,
    latency_unit_code: u8,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if name.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(name_str) = slice_to_str(name) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(unit_str) = slice_to_str(unit) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Some(kind) = decode_native_instrument_kind(instrument_kind) else {
            return OTEL_ERR_INVALID_METRIC_DEF;
        };
        let latency_unit = match decode_latency_unit(latency_unit_code) {
            Ok(u) => u,
            Err(code) => return code,
        };
        let def = MetricDefinition {
            kind,
            unit: Arc::from(unit_str),
            latency_unit,
        };
        handle.state.register_metric_definition(name_str, def)
    })
}

/// Record a portable `effect::MetricSample` (`Counter`, `Gauge(Int/Float)`, `Latency`) through
/// untouched `OtelMetricRecorder` (`MetricRecorder::record`).
///
/// # Safety
/// `handle` and `name` must be valid non-null pointers.
#[allow(clippy::similar_names)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_metric_record_portable(
    handle: *const OtelBridgeHandle,
    name: *const MojoSlice,
    metric_kind_code: u8,
    metric_domain_code: u8,
    packed_labels: *const MojoSlice,
    gauge_is_float: u8,
    counter_u64: u64,
    gauge_i64: i64,
    gauge_f64: f64,
    latency_secs: u64,
    latency_subsec_nanos: u32,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if name.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(name_str) = slice_to_str(name) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Some(kind) = decode_metric_kind(metric_kind_code) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Some(domain) = decode_metric_domain(metric_domain_code) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(label_bytes) = slice_to_bytes(packed_labels) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(labels) = decode_metric_labels(label_bytes) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(metric_name) = MetricName::new(name_str.to_owned()) else {
            return OTEL_ERR_INVALID_METRIC_DEF;
        };
        let descriptor = MetricDescriptor::new(metric_name, kind, domain);
        let value = match kind {
            MetricKind::Counter => MetricValue::Counter(counter_u64),
            MetricKind::Gauge => {
                if gauge_is_float != 0 {
                    MetricValue::Gauge(GaugeValue::Float(gauge_f64))
                } else {
                    MetricValue::Gauge(GaugeValue::Integer(i128::from(gauge_i64)))
                }
            }
            MetricKind::Latency => {
                MetricValue::Latency(Duration::new(latency_secs, latency_subsec_nanos))
            }
        };
        let Ok(sample) = MetricSample::new(descriptor, labels, value) else {
            return OTEL_ERR_INVALID_METRIC_DEF;
        };
        let (env, open) = match clone_bridge_env_and_open(handle) {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        if !open {
            return OTEL_ERR_PROVIDER_CLOSED;
        }
        if kind == MetricKind::Gauge && gauge_is_float != 0 {
            if !gauge_f64.is_finite() {
                return OTEL_ERR_METRIC_WRONG_KIND;
            }
            if let Err(code) = handle.state.ensure_portable_float_gauge(name_str) {
                return code;
            }
        }
        match env.backend().metrics().record(&sample) {
            Ok(()) => BridgeStatus::Ok.as_i32(),
            Err(err) => status_from_metric_error(&err),
        }
    })
}

/// Record directly on any of the 9 `NativeInstrumentKind` variants.
///
/// Routes through untouched `OtelMetricRecorder::use_native` with stack-backed `&[KeyValue]`
/// slices (zero `BTreeMap` + `Vec` double allocation for up to 16 labels).
///
/// # Safety
/// `handle` and `name` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_metric_record_native(
    handle: *const OtelBridgeHandle,
    name: *const MojoSlice,
    instrument_kind: u8,
    unit: *const MojoSlice,
    latency_unit_code: u8,
    packed_labels: *const MojoSlice,
    u64_val: u64,
    i64_val: i64,
    f64_val: f64,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if name.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(name_str) = slice_to_str(name) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Ok(unit_str) = slice_to_str(unit) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Some(kind) = decode_native_instrument_kind(instrument_kind) else {
            return OTEL_ERR_INVALID_METRIC_DEF;
        };
        let latency_unit = match decode_latency_unit(latency_unit_code) {
            Ok(u) => u,
            Err(code) => return code,
        };
        let Ok(label_bytes) = slice_to_bytes(packed_labels) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let def = MetricDefinition {
            kind,
            unit: Arc::from(unit_str),
            latency_unit,
        };
        let (env, _) = match clone_bridge_env_and_open(handle) {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        match with_native_metric_label_kvs(label_bytes, |kvs| {
            env.backend().metrics().use_native(name_str, def, |inst| {
                match inst {
                    NativeInstrument::CounterU64(c) => c.add(u64_val, kvs),
                    NativeInstrument::CounterF64(c) => {
                        if !f64_val.is_finite() {
                            return Err(OtelMetricError::WrongKind);
                        }
                        c.add(f64_val, kvs);
                    }
                    NativeInstrument::UpDownI64(c) => c.add(i64_val, kvs),
                    NativeInstrument::UpDownF64(c) => {
                        if !f64_val.is_finite() {
                            return Err(OtelMetricError::WrongKind);
                        }
                        c.add(f64_val, kvs);
                    }
                    NativeInstrument::GaugeI64(g) => g.record(i64_val, kvs),
                    NativeInstrument::GaugeU64(g) => g.record(u64_val, kvs),
                    NativeInstrument::GaugeF64(g) => {
                        if !f64_val.is_finite() {
                            return Err(OtelMetricError::WrongKind);
                        }
                        g.record(f64_val, kvs);
                    }
                    NativeInstrument::HistogramU64(h) => h.record(u64_val, kvs),
                    NativeInstrument::HistogramF64(h) => {
                        if !f64_val.is_finite() {
                            return Err(OtelMetricError::WrongKind);
                        }
                        h.record(f64_val, kvs);
                    }
                }
                Ok(())
            })
        }) {
            Ok(Ok(())) => BridgeStatus::Ok.as_i32(),
            Ok(Err(err)) => status_from_metric_error(&err),
            Err(status) => status.as_i32(),
        }
    })
}

/// Swap the current OS thread's active OpenTelemetry poll envelope pointer and return the previous one.
#[must_use]
#[unsafe(no_mangle)]
pub extern "C" fn effect_otel_swap_thread_envelope(next: usize) -> usize {
    ACTIVE_OTEL_ENVELOPE.with(|cell| cell.replace(next))
}

/// Read the current OS thread's active OpenTelemetry poll envelope pointer (`0` if none).
#[must_use]
#[unsafe(no_mangle)]
pub extern "C" fn effect_otel_current_thread_envelope() -> usize {
    ACTIVE_OTEL_ENVELOPE.with(Cell::get)
}

/// Allocate an empty detached `OtelContext` from `handle`'s regional `OtelContextPool` in `REGION_CARRIERS`.
///
/// # Safety
/// `handle` must be a valid non-null pointer from `effect_otel_create`; `out_status` may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_context_empty(
    handle: *const OtelBridgeHandle,
    out_status: *mut i32,
) -> *mut OtelContext {
    ffi_guard(core::ptr::null_mut(), || {
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            write_optional_status(out_status, BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        insert_regional_context(handle, OtelContext::default(), out_status)
    })
}

/// Clone an owned or borrowed `*const OtelContext` into a new regional `*mut OtelContext`
/// inside `handle`'s `OtelContextPool`.
///
/// # Safety
/// `handle` must be a valid non-null pointer; `ctx` must be null or a valid live `*const OtelContext`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_context_clone(
    handle: *const OtelBridgeHandle,
    ctx: *const OtelContext,
    out_status: *mut i32,
) -> *mut OtelContext {
    ffi_guard(core::ptr::null_mut(), || {
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            write_optional_status(out_status, BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        let cloned = if ctx.is_null() {
            OtelContext::default()
        } else {
            // SAFETY: validated non-null context pointer.
            unsafe { (*ctx).clone() }
        };
        insert_regional_context(handle, cloned, out_status)
    })
}

/// Release a regional `*mut OtelContext` back to `handle`'s `OtelContextPool`.
///
/// # Safety
/// `handle` must be null or the live `*const OtelBridgeHandle` that owns `ctx`;
/// `ctx` must be null or previously returned by this bridge and released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_context_destroy(
    handle: *const OtelBridgeHandle,
    ctx: *mut OtelContext,
) {
    ffi_guard((), || {
        if ctx.is_null() {
            return;
        }
        // SAFETY: caller passes live `OtelBridgeHandle` or null.
        if let Some(handle) = unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) } {
            handle.state.contexts.remove_raw(ctx);
        }
    });
}

/// Inspect `OtelContext`'s `trace_id`, `span_id`, `trace_flags`, `is_remote`, `is_valid`, and `baggage_count`.
///
/// # Safety
/// `ctx` and `out_ctx` must be non-null valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_context_inspect(
    ctx: *const OtelContext,
    out_ctx: *mut COtelSpanContext,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if ctx.is_null() || out_ctx.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: validated non-null pointers.
        let ctx_ref = unsafe { &*ctx };
        unsafe { *out_ctx = otel_context_to_abi(ctx_ref) };
        BridgeStatus::Ok.as_i32()
    })
}

/// Derive a new regional `OtelContext` with additional W3C baggage entries (`[k_len][k][v_len][v][m_len][m]`).
///
/// # Safety
/// `handle` must be a valid non-null pointer; `base_ctx` may be null (empty context); `packed_entries` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_context_with_baggage(
    handle: *const OtelBridgeHandle,
    base_ctx: *const OtelContext,
    packed_entries: *const MojoSlice,
    out_status: *mut i32,
) -> *mut OtelContext {
    ffi_guard(core::ptr::null_mut(), || {
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            write_optional_status(out_status, BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        let Ok(raw) = slice_to_bytes(packed_entries) else {
            write_optional_status(out_status, BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        let Ok(entries) = decode_baggage_entries(raw) else {
            write_optional_status(out_status, BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        let base = if base_ctx.is_null() {
            OtelContext::default()
        } else {
            // SAFETY: validated non-null base context pointer.
            unsafe { (*base_ctx).clone() }
        };
        insert_regional_context(handle, base.with_baggage(entries), out_status)
    })
}

/// Look up a W3C baggage entry value by key, copying UTF-8 bytes into caller's buffer.
///
/// # Safety
/// `ctx`, `key`, `out_found`, and `out_len` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_context_baggage_get(
    ctx: *const OtelContext,
    key: *const MojoSlice,
    out_buf: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_found: *mut u8,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if ctx.is_null() || key.is_null() || out_len.is_null() || out_found.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        let Ok(key_str) = slice_to_str(key) else {
            return BridgeStatus::Invalid.as_i32();
        };
        // SAFETY: validated non-null pointers.
        let ctx_ref = unsafe { &*ctx };
        let Some(val) = ctx_ref.native().baggage().get(key_str) else {
            unsafe {
                *out_found = 0;
                *out_len = 0;
            }
            return BridgeStatus::Ok.as_i32();
        };
        let text = val.as_str();
        let bytes = text.as_bytes();
        unsafe {
            *out_found = 1;
            *out_len = bytes.len();
        }
        if bytes.is_empty() {
            return BridgeStatus::Ok.as_i32();
        }
        if out_buf.is_null() || bytes.len() > out_cap {
            return OTEL_ERR_BUFFER_TOO_SMALL;
        }
        // SAFETY: `out_buf` is valid for at least `out_cap >= bytes.len()` writable bytes.
        unsafe { core::ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf, bytes.len()) };
        BridgeStatus::Ok.as_i32()
    })
}

/// Extract W3C `traceparent`/`tracestate`/`baggage` from packed headers using `Propagation`
/// and a zero-copy `BorrowedHeaderExtractor`.
///
/// # Safety
/// `handle` must be a valid non-null pointer; `base_ctx` may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_propagation_extract(
    handle: *const OtelBridgeHandle,
    base_ctx: *const OtelContext,
    packed_headers: *const MojoSlice,
    out_status: *mut i32,
) -> *mut OtelContext {
    ffi_guard(core::ptr::null_mut(), || {
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            write_optional_status(out_status, BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        let Ok(raw) = slice_to_bytes(packed_headers) else {
            write_optional_status(out_status, BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        let Ok(extractor) = BorrowedHeaderExtractor::decode(raw) else {
            write_optional_status(out_status, BridgeStatus::Invalid.as_i32());
            return core::ptr::null_mut();
        };
        let prop = match handle.propagation() {
            Ok(p) => p,
            Err(err) => {
                write_optional_status(out_status, BridgeStatus::from_memory(err).as_i32());
                return core::ptr::null_mut();
            }
        };
        let base = if base_ctx.is_null() {
            OtelContext::default()
        } else {
            // SAFETY: validated non-null base context pointer.
            unsafe { (*base_ctx).clone() }
        };
        match prop.extract(&base, &extractor) {
            Ok(ctx) => insert_regional_context(handle, ctx, out_status),
            Err(err) => {
                write_optional_status(out_status, status_from_native_error(&err));
                core::ptr::null_mut()
            }
        }
    })
}

/// Inject W3C `traceparent`/`tracestate`/`baggage` via `PreparedPropagationCarriers` (`clear_zeroed()` on drop).
///
/// # Safety
/// `handle`, `ctx`, `out_buf` (for `out_cap` bytes), and `out_len` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_propagation_inject(
    handle: *const OtelBridgeHandle,
    ctx: *const OtelContext,
    out_buf: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if ctx.is_null() || out_len.is_null() || (out_cap > 0 && out_buf.is_null()) {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        // SAFETY: validated non-null context pointer.
        let ctx_ref = unsafe { &*ctx };
        let prop = match handle.propagation() {
            Ok(p) => p,
            Err(err) => return BridgeStatus::from_memory(err).as_i32(),
        };
        let dst = if out_cap == 0 {
            &mut []
        } else {
            // SAFETY: caller guarantees `out_buf` is valid for `out_cap` writable bytes.
            unsafe { core::slice::from_raw_parts_mut(out_buf, out_cap) }
        };
        let mut injector = PackedHeaderInjector::new(dst);
        if let Err(err) = prop.inject(ctx_ref, &mut injector) {
            return status_from_native_error(&err);
        }
        match injector.finish() {
            Ok(written) => {
                unsafe { *out_len = written };
                BridgeStatus::Ok.as_i32()
            }
            Err(code) => code,
        }
    })
}

/// Number of currently live spans in `OtelSpanTable`.
///
/// # Safety
/// `handle` may be null (returns `0`) or a valid `*const OtelBridgeHandle`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_active_spans(handle: *const OtelBridgeHandle) -> usize {
    ffi_guard(0, || {
        // SAFETY: caller guarantees `handle` is null or a live pointer from `effect_otel_create`.
        unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }
            .map_or(0, OtelBridgeHandle::active_spans)
    })
}

/// Snapshot per-partition memory usage across all 6 `Region[OtelSeg]` partitions.
///
/// # Safety
/// `handle` and `out_report` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_memory_usage(
    handle: *const OtelBridgeHandle,
    out_report: *mut COtelMemoryReport,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if out_report.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        unsafe { *out_report = handle.memory_report() };
        BridgeStatus::Ok.as_i32()
    })
}

/// Snapshot in-memory exporter counters (`OTEL_PROVIDER_IN_MEMORY` mode).
///
/// # Safety
/// `handle` and `out_stats` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_in_memory_stats(
    handle: *const OtelBridgeHandle,
    out_stats: *mut COtelInMemoryStats,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if out_stats.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Some(stats) = handle.in_memory_stats() else {
            return BridgeStatus::Config.as_i32();
        };
        unsafe { *out_stats = stats };
        BridgeStatus::Ok.as_i32()
    })
}

/// Check if an exported span with `name` exists in `InMemorySpanExporter` (`1 = found, 0 = not found`).
///
/// # Safety
/// `handle` and `name` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_in_memory_has_span(
    handle: *const OtelBridgeHandle,
    name: *const MojoSlice,
) -> u8 {
    ffi_guard(0, || {
        if name.is_null() {
            return 0;
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return 0;
        };
        let Ok(expected) = slice_to_str(name) else {
            return 0;
        };
        let found = lock_mutex(&handle.state.resources)
            .as_ref()
            .and_then(|res| res.in_memory.as_ref())
            .is_some_and(|im| im.has_span_named(expected));
        u8::from(found)
    })
}

/// Check if an exported metric instrument with `name` exists in `InMemoryMetricExporter`.
///
/// # Safety
/// `handle` and `name` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_in_memory_has_metric(
    handle: *const OtelBridgeHandle,
    name: *const MojoSlice,
) -> u8 {
    ffi_guard(0, || {
        if name.is_null() {
            return 0;
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return 0;
        };
        let Ok(expected) = slice_to_str(name) else {
            return 0;
        };
        let found = lock_mutex(&handle.state.resources)
            .as_ref()
            .and_then(|res| res.in_memory.as_ref())
            .is_some_and(|im| im.has_metric_named(expected));
        u8::from(found)
    })
}

/// Snapshot bounded `PreparedExport` delivery & discard counters (`OTEL_PROVIDER_PREPARED_EXPORT*` modes).
///
/// # Safety
/// `handle` and `out_stats` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_otel_export_stats(
    handle: *const OtelBridgeHandle,
    out_stats: *mut COtelExportStats,
) -> i32 {
    ffi_guard(BridgeStatus::Defect.as_i32(), || {
        if out_stats.is_null() {
            return BridgeStatus::Invalid.as_i32();
        }
        // SAFETY: caller guarantees `handle` is a live pointer from `effect_otel_create`.
        let Some(handle) = (unsafe { regional_as_ref::<OtelBridgeHandle>(handle.cast()) }) else {
            return BridgeStatus::Invalid.as_i32();
        };
        let Some(stats) = handle.export_stats() else {
            return BridgeStatus::Config.as_i32();
        };
        unsafe { *out_stats = stats };
        BridgeStatus::Ok.as_i32()
    })
}

#[cfg(test)]
mod tests {
    use super::{effect_otel_current_thread_envelope, effect_otel_swap_thread_envelope};
    use std::sync::Barrier;

    #[test]
    fn thread_local_envelope_is_isolated_across_concurrent_threads() {
        assert_eq!(effect_otel_current_thread_envelope(), 0);
        let barrier = Barrier::new(2);
        std::thread::scope(|scope| {
            let h1 = scope.spawn(|| {
                assert_eq!(effect_otel_current_thread_envelope(), 0);
                assert_eq!(effect_otel_swap_thread_envelope(0x1111), 0);
                let _ = barrier.wait();
                assert_eq!(effect_otel_current_thread_envelope(), 0x1111);
                assert_eq!(effect_otel_swap_thread_envelope(0x2222), 0x1111);
                assert_eq!(effect_otel_current_thread_envelope(), 0x2222);
                assert_eq!(effect_otel_swap_thread_envelope(0x1111), 0x2222);
                let _ = barrier.wait();
                assert_eq!(effect_otel_swap_thread_envelope(0), 0x1111);
                assert_eq!(effect_otel_current_thread_envelope(), 0);
            });
            let h2 = scope.spawn(|| {
                assert_eq!(effect_otel_current_thread_envelope(), 0);
                assert_eq!(effect_otel_swap_thread_envelope(0xaaaa), 0);
                let _ = barrier.wait();
                assert_eq!(effect_otel_current_thread_envelope(), 0xaaaa);
                let _ = barrier.wait();
                assert_eq!(effect_otel_swap_thread_envelope(0), 0xaaaa);
                assert_eq!(effect_otel_current_thread_envelope(), 0);
            });
            assert!(h1.join().is_ok());
            assert!(h2.join().is_ok());
        });
        assert_eq!(effect_otel_current_thread_envelope(), 0);
    }
}
