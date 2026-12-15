//! In-memory and `PreparedExport` OpenTelemetry exporters with lock-free lifecycle observation.
//!
//! - `InMemoryCapture`: wraps `opentelemetry_sdk`'s `InMemorySpanExporter`,
//!   `InMemoryMetricExporter`, and `InMemoryLogExporter` while recording exact
//!   `force_flush` and `shutdown_with_timeout` signal order (`Logs -> Traces -> Metrics`)
//!   in a lock-free regional `OrderLog`.
//! - `PreparedExportCapture`: exercises untouched `effect_otel::PreparedExport` +
//!   `ProviderFactories::prepared_export` (`CheckedProcessor`, `BatchSpanProcessor`,
//!   `BatchLogProcessor`, `PeriodicReader`, `Stream` cardinality) with bounded encoding,
//!   regional `PreparedExportCounters`, and Effect-native `effect::StandardConsole` output
//!   for `OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE`.

use crate::abi::{
    COtelExportStats, COtelInMemoryStats, OTEL_ORDER_SLOTS, OTEL_SIGNAL_LOGS, OTEL_SIGNAL_METRICS,
    OTEL_SIGNAL_NONE, OTEL_SIGNAL_TRACES, encode_signal,
};
use core::alloc::Layout;
use core::fmt;
use core::future::Future;
use core::time::Duration;
use effect::memory::{MemoryError, PreparedMemory, RegionAllocator, RegionId, RegionalOwner};
use effect::{Console, ConsoleChannel, StandardConsole};
use effect_otel::{
    ExportBuffer, PreparedExport, PreparedExportBatch, PreparedExportCapacity, Signal, Status,
};
use mojo_effect_bridge::allocator::regional_owner_in;
use opentelemetry::InstrumentationScope;
use opentelemetry::logs::{AnyValue, Severity};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::logs::{
    InMemoryLogExporter, LogBatch, LogExporter, LogProcessor, SdkLogRecord, SimpleLogProcessor,
};
use opentelemetry_sdk::metrics::data::{AggregatedMetrics, MetricData, ResourceMetrics};
use opentelemetry_sdk::metrics::exporter::PushMetricExporter;
use opentelemetry_sdk::metrics::{InMemoryMetricExporter, PeriodicReader, Temporality};
use opentelemetry_sdk::trace::{
    InMemorySpanExporter, SimpleSpanProcessor, Span, SpanData, SpanExporter, SpanProcessor,
};
use std::io::Write as _;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

/// Lock a mutex while recovering cleanly if a prior holder panicked.
fn lock_mutex<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poison) => poison.into_inner(),
    }
}

/// Number of fixed lifecycle signal order slots (`OTEL_ORDER_SLOTS = 4`).
const ORDER_SLOTS: usize = OTEL_ORDER_SLOTS;
/// `u8` representation of `ORDER_SLOTS` for saturating atomic slot counters.
const ORDER_SLOTS_U8: u8 = 4;

const _: () = {
    assert!(ORDER_SLOTS == ORDER_SLOTS_U8 as usize);
};

/// Lock-free fixed `ORDER_SLOTS`-slot signal order recorder (`[AtomicU8; ORDER_SLOTS]` + `AtomicU8` length).
#[derive(Default)]
struct AtomicOrderSlots {
    slots: [AtomicU8; ORDER_SLOTS],
    len: AtomicU8,
}

impl AtomicOrderSlots {
    /// Reset all recorded signal slots and length to empty.
    fn clear(&self) {
        for slot in &self.slots {
            slot.store(OTEL_SIGNAL_NONE, Ordering::Release);
        }
        self.len.store(0, Ordering::Release);
    }

    /// Append `signal` once if not already present in the recorded order.
    fn push_unique(&self, signal: u8) {
        if signal == OTEL_SIGNAL_NONE {
            return;
        }
        loop {
            let current = self.len.load(Ordering::Acquire);
            if current >= ORDER_SLOTS_U8 {
                return;
            }
            let count = usize::from(current);
            for slot in self.slots.iter().take(count) {
                if slot.load(Ordering::Acquire) == signal {
                    return;
                }
            }
            let next = current + 1;
            if let Some(target) = self.slots.get(count)
                && target
                    .compare_exchange(
                        OTEL_SIGNAL_NONE,
                        signal,
                        Ordering::AcqRel,
                        Ordering::Acquire,
                    )
                    .is_ok()
            {
                let _ = self.len.fetch_max(next, Ordering::AcqRel);
                return;
            }
            let _ = self.len.fetch_max(next, Ordering::AcqRel);
        }
    }

    /// Append `signal` unconditionally into the next free slot.
    fn push(&self, signal: u8) {
        if signal == OTEL_SIGNAL_NONE {
            return;
        }
        let mut idx = usize::from(self.len.load(Ordering::Acquire));
        while let Some(slot) = self.slots.get(idx) {
            if slot
                .compare_exchange(
                    OTEL_SIGNAL_NONE,
                    signal,
                    Ordering::AcqRel,
                    Ordering::Acquire,
                )
                .is_ok()
            {
                if let Some(next) = idx.checked_add(1).and_then(|v| u8::try_from(v).ok()) {
                    let _ = self.len.fetch_max(next, Ordering::AcqRel);
                }
                return;
            }
            idx += 1;
        }
    }

    /// Read the fixed array of recorded signal codes in order.
    #[must_use]
    fn snapshot(&self) -> [u8; ORDER_SLOTS] {
        let [s0, s1, s2, s3] = &self.slots;
        [
            s0.load(Ordering::Acquire),
            s1.load(Ordering::Acquire),
            s2.load(Ordering::Acquire),
            s3.load(Ordering::Acquire),
        ]
    }
}

/// Lock-free ordered log of signal codes observed during `force_flush` and `shutdown`.
#[derive(Default)]
pub struct OrderLog {
    flush: AtomicOrderSlots,
    shutdown: AtomicOrderSlots,
    observing_close_flush: AtomicBool,
    trace_shutdown: AtomicBool,
    metric_shutdown: AtomicBool,
    log_shutdown: AtomicBool,
}

impl OrderLog {
    /// Clear recorded flush order and begin observing close-phase flush exports.
    pub fn begin_close_flush(&self) {
        self.flush.clear();
        self.observing_close_flush.store(true, Ordering::Release);
    }

    /// Record a unique `force_flush` observation for `signal`.
    pub fn record_flush(&self, signal: u8) {
        self.flush.push_unique(signal);
    }

    /// Record an export observed while close-phase flushing is active.
    pub fn record_export_during_close_flush(&self, signal: u8) {
        if self.observing_close_flush.load(Ordering::Acquire) {
            self.record_flush(signal);
        }
    }

    /// Record a metric export observed while close-phase flushing is active.
    pub fn record_metric_export_during_flush(&self) {
        self.record_export_during_close_flush(OTEL_SIGNAL_METRICS);
    }

    /// Record a signal shutdown completion in exact observed order.
    pub fn record_shutdown(&self, signal: u8) {
        match signal {
            OTEL_SIGNAL_TRACES => self.trace_shutdown.store(true, Ordering::Release),
            OTEL_SIGNAL_METRICS => self.metric_shutdown.store(true, Ordering::Release),
            OTEL_SIGNAL_LOGS => self.log_shutdown.store(true, Ordering::Release),
            _ => {}
        }
        self.shutdown.push(signal);
    }

    /// Snapshot the observed flush order across all signal slots.
    #[must_use]
    pub fn flush_order(&self) -> [u8; ORDER_SLOTS] {
        self.flush.snapshot()
    }

    /// Snapshot the observed shutdown order across all signal slots.
    #[must_use]
    pub fn shutdown_order(&self) -> [u8; ORDER_SLOTS] {
        self.shutdown.snapshot()
    }

    /// Return whether trace exporter shutdown was observed.
    #[must_use]
    pub fn trace_shutdown_called(&self) -> bool {
        self.trace_shutdown.load(Ordering::Acquire)
    }

    /// Return whether metric exporter shutdown was observed.
    #[must_use]
    pub fn metric_shutdown_called(&self) -> bool {
        self.metric_shutdown.load(Ordering::Acquire)
    }

    /// Return whether log exporter shutdown was observed.
    #[must_use]
    pub fn log_shutdown_called(&self) -> bool {
        self.log_shutdown.load(Ordering::Acquire)
    }
}

/// Pre-shutdown retained telemetry snapshot because `opentelemetry_sdk`'s `InMemory*Exporter`
/// clears its internal vectors when `shutdown_with_timeout` runs.
#[derive(Default)]
pub struct RetainedTelemetry {
    /// Captured finished spans preserved prior to exporter shutdown.
    pub finished_spans: Option<Vec<SpanData>>,
    /// Total emitted log records preserved prior to exporter shutdown.
    pub emitted_log_count: Option<u64>,
    /// Emitted log records carrying a valid trace context prior to exporter shutdown.
    pub logs_with_trace_id: Option<u64>,
    /// Exported metric batch count preserved prior to exporter shutdown.
    pub metric_batches_count: Option<u64>,
    /// Exported metric data point count preserved prior to exporter shutdown.
    pub metric_points_count: Option<u64>,
    /// Exported metric instrument names preserved prior to exporter shutdown.
    pub metric_names: Option<Vec<String>>,
}

/// Delegating wrapper around `InMemorySpanExporter` that records flush/shutdown order.
pub struct OrderedSpanExporter {
    inner: InMemorySpanExporter,
    order: RegionalOwner<OrderLog, RegionAllocator<'static>>,
    retained: Arc<Mutex<RetainedTelemetry>>,
}

impl fmt::Debug for OrderedSpanExporter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OrderedSpanExporter")
            .finish_non_exhaustive()
    }
}

impl SpanExporter for OrderedSpanExporter {
    fn export(&self, batch: Vec<SpanData>) -> impl Future<Output = OTelSdkResult> + Send {
        self.inner.export(batch)
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.order.record_shutdown(OTEL_SIGNAL_TRACES);
        if let Ok(spans) = self.inner.get_finished_spans() {
            let mut guard = lock_mutex(&self.retained);
            if guard.finished_spans.is_none() {
                guard.finished_spans = Some(spans);
            }
        }
        self.inner.shutdown_with_timeout(timeout)
    }

    fn force_flush(&self) -> OTelSdkResult {
        self.order.record_flush(OTEL_SIGNAL_TRACES);
        self.inner.force_flush()
    }

    fn set_resource(&mut self, resource: &Resource) {
        self.inner.set_resource(resource);
    }
}

/// Delegating wrapper around `InMemoryMetricExporter` that records flush/shutdown order.
pub struct OrderedMetricExporter {
    inner: InMemoryMetricExporter,
    temporality: Temporality,
    order: RegionalOwner<OrderLog, RegionAllocator<'static>>,
    retained: Arc<Mutex<RetainedTelemetry>>,
}

impl PushMetricExporter for OrderedMetricExporter {
    fn export(&self, metrics: &ResourceMetrics) -> impl Future<Output = OTelSdkResult> + Send {
        self.order.record_metric_export_during_flush();
        self.inner.export(metrics)
    }

    fn force_flush(&self) -> OTelSdkResult {
        self.order.record_flush(OTEL_SIGNAL_METRICS);
        self.inner.force_flush()
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.order.record_shutdown(OTEL_SIGNAL_METRICS);
        if let Ok(batches) = self.inner.get_finished_metrics() {
            let mut points = 0_u64;
            let mut names = Vec::new();
            for batch in &batches {
                for scope in batch.scope_metrics() {
                    for metric in scope.metrics() {
                        points = points.saturating_add(count_metric_points(metric.data()));
                        names.push(metric.name().to_owned());
                    }
                }
            }
            let mut guard = lock_mutex(&self.retained);
            if guard.metric_batches_count.is_none() {
                guard.metric_batches_count = Some(batches.len() as u64);
                guard.metric_points_count = Some(points);
                guard.metric_names = Some(names);
            }
        }
        self.inner.shutdown_with_timeout(timeout)
    }

    fn temporality(&self) -> Temporality {
        self.temporality
    }
}

/// Delegating wrapper around `InMemoryLogExporter` that records flush/shutdown order.
pub struct OrderedLogExporter {
    inner: InMemoryLogExporter,
    order: RegionalOwner<OrderLog, RegionAllocator<'static>>,
    retained: Arc<Mutex<RetainedTelemetry>>,
}

impl fmt::Debug for OrderedLogExporter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OrderedLogExporter").finish_non_exhaustive()
    }
}

impl LogExporter for OrderedLogExporter {
    fn export(&self, batch: LogBatch<'_>) -> impl Future<Output = OTelSdkResult> + Send {
        self.inner.export(batch)
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.order.record_shutdown(OTEL_SIGNAL_LOGS);
        if let Ok(logs) = self.inner.get_emitted_logs() {
            let mut with_trace = 0_u64;
            for entry in &logs {
                if entry.record.trace_context().is_some() {
                    with_trace = with_trace.saturating_add(1);
                }
            }
            let mut guard = lock_mutex(&self.retained);
            if guard.emitted_log_count.is_none() {
                guard.emitted_log_count = Some(logs.len() as u64);
                guard.logs_with_trace_id = Some(with_trace);
            }
        }
        self.inner.shutdown_with_timeout(timeout)
    }

    fn set_resource(&mut self, resource: &Resource) {
        self.inner.set_resource(resource);
    }
}

/// Delegating `LogProcessor` wrapping `SimpleLogProcessor<OrderedLogExporter>` so `force_flush`
/// also records `OTEL_SIGNAL_LOGS` in `OrderLog`.
pub struct OrderedLogProcessor {
    inner: SimpleLogProcessor<OrderedLogExporter>,
    order: RegionalOwner<OrderLog, RegionAllocator<'static>>,
}

impl fmt::Debug for OrderedLogProcessor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OrderedLogProcessor")
            .finish_non_exhaustive()
    }
}

/// Delegating `SpanProcessor` wrapping `SimpleSpanProcessor<OrderedSpanExporter>` so `force_flush`
/// records `OTEL_SIGNAL_TRACES` in `OrderLog`.
pub struct OrderedSpanProcessor {
    inner: SimpleSpanProcessor<OrderedSpanExporter>,
    order: RegionalOwner<OrderLog, RegionAllocator<'static>>,
}

impl fmt::Debug for OrderedSpanProcessor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OrderedSpanProcessor")
            .finish_non_exhaustive()
    }
}

impl SpanProcessor for OrderedSpanProcessor {
    fn on_start(&self, span: &mut Span, cx: &opentelemetry::Context) {
        self.inner.on_start(span, cx);
    }

    fn on_end(&self, span: SpanData) {
        self.inner.on_end(span);
    }

    fn force_flush(&self) -> OTelSdkResult {
        self.order.record_flush(OTEL_SIGNAL_TRACES);
        self.inner.force_flush()
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.inner.shutdown_with_timeout(timeout)
    }

    fn set_resource(&mut self, resource: &Resource) {
        self.inner.set_resource(resource);
    }
}

impl LogProcessor for OrderedLogProcessor {
    fn emit(&self, record: &mut SdkLogRecord, instrumentation: &InstrumentationScope) {
        self.inner.emit(record, instrumentation);
    }

    fn force_flush(&self) -> OTelSdkResult {
        self.order.record_flush(OTEL_SIGNAL_LOGS);
        self.inner.force_flush()
    }

    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.inner.shutdown_with_timeout(timeout)
    }

    fn event_enabled(&self, level: Severity, target: &str, name: Option<&str>) -> bool {
        self.inner.event_enabled(level, target, name)
    }

    fn set_resource(&mut self, resource: &Resource) {
        self.inner.set_resource(resource);
    }
}

/// Complete in-memory exporter set + lock-free regional flush/shutdown order observer.
pub struct InMemoryCapture {
    /// Underlying SDK in-memory span exporter.
    pub spans: InMemorySpanExporter,
    /// Underlying SDK in-memory metric exporter.
    pub metrics: InMemoryMetricExporter,
    /// Underlying SDK in-memory log exporter.
    pub logs: InMemoryLogExporter,
    /// Metric aggregation temporality configured for this capture.
    pub temporality: Temporality,
    /// Lock-free regional flush and shutdown order log.
    pub order: RegionalOwner<OrderLog, RegionAllocator<'static>>,
    /// Retained telemetry snapshot populated immediately prior to exporter shutdown.
    pub retained: Arc<Mutex<RetainedTelemetry>>,
}

impl InMemoryCapture {
    /// Prepare in-memory capture with its lock-free `OrderLog` placed in `region`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `region` cannot admit `RegionalOwner<OrderLog, _>`.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        temporality: Temporality,
    ) -> Result<Self, MemoryError> {
        let order = regional_owner_in(OrderLog::default(), memory.allocator(region)?)?;
        Ok(Self {
            spans: InMemorySpanExporter::default(),
            metrics: InMemoryMetricExporter::default(),
            logs: InMemoryLogExporter::default(),
            temporality,
            order,
            retained: Arc::new(Mutex::new(RetainedTelemetry::default())),
        })
    }

    /// Retain another handle to this capture using checked regional ownership.
    ///
    /// # Errors
    /// Propagates `MemoryError::OwnerLimit` if the regional `OrderLog` owner cannot be cloned.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            spans: self.spans.clone(),
            metrics: self.metrics.clone(),
            logs: self.logs.clone(),
            temporality: self.temporality,
            order: self.order.try_clone()?,
            retained: Arc::clone(&self.retained),
        })
    }

    /// Build an `OrderedSpanExporter` sharing this capture's regional `OrderLog`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if regional ownership cannot be retained.
    pub fn span_exporter(&self) -> Result<OrderedSpanExporter, MemoryError> {
        Ok(OrderedSpanExporter {
            inner: self.spans.clone(),
            order: self.order.try_clone()?,
            retained: Arc::clone(&self.retained),
        })
    }

    /// Build an `OrderedMetricExporter` sharing this capture's regional `OrderLog`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if regional ownership cannot be retained.
    pub fn metric_exporter(&self) -> Result<OrderedMetricExporter, MemoryError> {
        Ok(OrderedMetricExporter {
            inner: self.metrics.clone(),
            temporality: self.temporality,
            order: self.order.try_clone()?,
            retained: Arc::clone(&self.retained),
        })
    }

    /// Build an `OrderedLogExporter` sharing this capture's regional `OrderLog`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if regional ownership cannot be retained.
    pub fn log_exporter(&self) -> Result<OrderedLogExporter, MemoryError> {
        Ok(OrderedLogExporter {
            inner: self.logs.clone(),
            order: self.order.try_clone()?,
            retained: Arc::clone(&self.retained),
        })
    }

    /// Build an `OrderedLogProcessor` sharing this capture's regional `OrderLog`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if regional ownership cannot be retained.
    pub fn log_processor(&self) -> Result<OrderedLogProcessor, MemoryError> {
        Ok(OrderedLogProcessor {
            inner: SimpleLogProcessor::new(self.log_exporter()?),
            order: self.order.try_clone()?,
        })
    }

    /// Build an `OrderedSpanProcessor` sharing this capture's regional `OrderLog`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if regional ownership cannot be retained.
    pub fn span_processor(&self) -> Result<OrderedSpanProcessor, MemoryError> {
        Ok(OrderedSpanProcessor {
            inner: SimpleSpanProcessor::new(self.span_exporter()?),
            order: self.order.try_clone()?,
        })
    }

    /// Build a `PeriodicReader` over `OrderedMetricExporter`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if regional ownership cannot be retained.
    pub fn metric_reader(
        &self,
        interval: Duration,
    ) -> Result<PeriodicReader<OrderedMetricExporter>, MemoryError> {
        Ok(PeriodicReader::builder(self.metric_exporter()?)
            .with_interval(interval)
            .build())
    }

    /// Snapshot captured spans, metrics, logs, and shutdown state.
    #[must_use]
    pub fn stats(&self) -> COtelInMemoryStats {
        let mut out = COtelInMemoryStats {
            trace_shutdown_called: u8::from(
                self.spans.is_shutdown_called() || self.order.trace_shutdown_called(),
            ),
            metric_shutdown_called: u8::from(self.order.metric_shutdown_called()),
            log_shutdown_called: u8::from(self.order.log_shutdown_called()),
            ..COtelInMemoryStats::default()
        };

        let retained = lock_mutex(&self.retained);
        if let Some(saved) = retained.finished_spans.as_deref() {
            accumulate_span_stats(&mut out, saved);
        } else if let Ok(finished) = self.spans.get_finished_spans() {
            accumulate_span_stats(&mut out, &finished);
        }

        if let (Some(count), Some(with_trace)) =
            (retained.emitted_log_count, retained.logs_with_trace_id)
        {
            out.exported_log_records = count;
            out.logs_with_trace_id = with_trace;
        } else if let Ok(logs) = self.logs.get_emitted_logs() {
            out.exported_log_records = logs.len() as u64;
            for entry in &logs {
                if entry.record.trace_context().is_some() {
                    out.logs_with_trace_id = out.logs_with_trace_id.saturating_add(1);
                }
            }
        }

        if let (Some(batches), Some(points)) =
            (retained.metric_batches_count, retained.metric_points_count)
        {
            out.exported_metric_batches = batches;
            out.exported_metric_points = points;
        } else if let Ok(batches) = self.metrics.get_finished_metrics() {
            out.exported_metric_batches = batches.len() as u64;
            for batch in &batches {
                for scope in batch.scope_metrics() {
                    for metric in scope.metrics() {
                        out.exported_metric_points = out
                            .exported_metric_points
                            .saturating_add(count_metric_points(metric.data()));
                    }
                }
            }
        }
        drop(retained);

        out
    }

    /// Check whether a finished span with the given name exists in memory.
    #[must_use]
    pub fn has_span_named(&self, expected: &str) -> bool {
        let retained = lock_mutex(&self.retained);
        if let Some(spans) = retained.finished_spans.as_deref() {
            return spans.iter().any(|span| span.name.as_ref() == expected);
        }
        drop(retained);
        self.spans
            .get_finished_spans()
            .is_ok_and(|spans| spans.iter().any(|span| span.name.as_ref() == expected))
    }

    /// Check whether a finished metric with the given instrument name exists in memory.
    #[must_use]
    pub fn has_metric_named(&self, expected: &str) -> bool {
        let retained = lock_mutex(&self.retained);
        if let Some(names) = retained.metric_names.as_deref() {
            return names.iter().any(|name| name == expected);
        }
        drop(retained);
        self.metrics.get_finished_metrics().is_ok_and(|batches| {
            batches.iter().any(|batch| {
                batch
                    .scope_metrics()
                    .any(|scope| scope.metrics().any(|metric| metric.name() == expected))
            })
        })
    }
}

/// Accumulate finished span counts, events, links, attributes, and status totals into `out`.
fn accumulate_span_stats(out: &mut COtelInMemoryStats, finished: &[SpanData]) {
    out.finished_spans = finished.len() as u64;
    for span in finished {
        out.span_events_total = out
            .span_events_total
            .saturating_add(span.events.events.len() as u64);
        out.span_links_total = out
            .span_links_total
            .saturating_add(span.links.links.len() as u64);
        out.span_attributes_total = out
            .span_attributes_total
            .saturating_add(span.attributes.len() as u64);
        match span.status {
            Status::Error { .. } => {
                out.error_spans_total = out.error_spans_total.saturating_add(1);
            }
            Status::Ok => {
                out.ok_spans_total = out.ok_spans_total.saturating_add(1);
            }
            Status::Unset => {}
        }
    }
}

/// Count total exported data points across any aggregated numeric metric variant.
fn count_metric_points(data: &AggregatedMetrics) -> u64 {
    match data {
        AggregatedMetrics::F64(m) => count_typed_points(m),
        AggregatedMetrics::U64(m) => count_typed_points(m),
        AggregatedMetrics::I64(m) => count_typed_points(m),
    }
}

/// Count data points in a single typed `MetricData<T>` aggregation.
fn count_typed_points<T>(data: &MetricData<T>) -> u64 {
    match data {
        MetricData::Gauge(g) => g.data_points().count() as u64,
        MetricData::Sum(s) => s.data_points().count() as u64,
        MetricData::Histogram(h) => h.data_points().count() as u64,
        MetricData::ExponentialHistogram(h) => h.data_points().count() as u64,
    }
}

/// Shared regional atomic counters and close-flush order log for bounded `PreparedExport` deliveries.
#[derive(Default)]
pub struct PreparedExportCounters {
    /// Total trace batches successfully delivered.
    pub trace_batches: AtomicU64,
    /// Total log batches successfully delivered.
    pub log_batches: AtomicU64,
    /// Total metric batches successfully delivered.
    pub metric_batches: AtomicU64,
    /// Total encoded trace bytes delivered.
    pub trace_bytes: AtomicU64,
    /// Total encoded log bytes delivered.
    pub log_bytes: AtomicU64,
    /// Total encoded metric bytes delivered.
    pub metric_bytes: AtomicU64,
    /// Lock-free flush/shutdown order observer.
    pub order: OrderLog,
}

/// Concrete encoder function pointer type stored inside `PreparedExport`'s regional callback frame.
pub type PreparedExportEncodeFn =
    fn(PreparedExportBatch<'_>, &mut ExportBuffer<'_>) -> OTelSdkResult;

/// Named encoder selectors for `PreparedExport`.
#[derive(Clone, Copy)]
pub struct PreparedExportEncoder;

impl PreparedExportEncoder {
    /// Return the compact binary encoder used for `OTEL_PROVIDER_PREPARED_EXPORT`.
    #[must_use]
    pub const fn sample() -> PreparedExportEncodeFn {
        encode_prepared_batch
    }

    /// Return the human-readable UTF-8 console line encoder used for `OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE`.
    #[must_use]
    pub const fn console() -> PreparedExportEncodeFn {
        encode_prepared_console_batch
    }
}

/// Named sender capturing regional `PreparedExportCounters` + console mode flag.
pub struct PreparedExportSender {
    counters: RegionalOwner<PreparedExportCounters, RegionAllocator<'static>>,
    console: bool,
}

impl PreparedExportSender {
    /// Construct a prepared export sender bound to regional counters and console emission mode.
    #[must_use]
    pub const fn new(
        counters: RegionalOwner<PreparedExportCounters, RegionAllocator<'static>>,
        console: bool,
    ) -> Self {
        Self { counters, console }
    }

    /// Record delivered encoded bytes for `signal`, writing UTF-8 console output through
    /// `effect::Console::write(&effect::StandardConsole, effect::ConsoleChannel::Error, ...)`
    /// when console export is enabled (propagating any `Defect` as `OTelSdkError::InternalFailure`).
    ///
    /// # Errors
    /// Returns `OTelSdkError::InternalFailure` if console export encounters invalid UTF-8 or a
    /// `Console::write` I/O defect.
    pub fn send(&self, signal: Signal, bytes: &[u8]) -> OTelSdkResult {
        if self.console && !bytes.is_empty() {
            write_console_bytes(&StandardConsole, bytes)?;
        }
        self.counters
            .order
            .record_export_during_close_flush(encode_signal(signal));
        let len = bytes.len() as u64;
        match signal {
            Signal::Traces => {
                self.counters.trace_batches.fetch_add(1, Ordering::Relaxed);
                self.counters.trace_bytes.fetch_add(len, Ordering::Relaxed);
            }
            Signal::Logs => {
                self.counters.log_batches.fetch_add(1, Ordering::Relaxed);
                self.counters.log_bytes.fetch_add(len, Ordering::Relaxed);
            }
            Signal::Metrics => {
                self.counters.metric_batches.fetch_add(1, Ordering::Relaxed);
                self.counters.metric_bytes.fetch_add(len, Ordering::Relaxed);
            }
        }
        Ok(())
    }
}

/// Write encoded UTF-8 telemetry batch lines through `effect::Console` on `ConsoleChannel::Error`,
/// propagating every UTF-8 or console I/O defect as `OTelSdkError::InternalFailure`.
fn write_console_bytes<C: Console + ?Sized>(console: &C, bytes: &[u8]) -> OTelSdkResult {
    let text = core::str::from_utf8(bytes).map_err(|err| {
        OTelSdkError::InternalFailure(format!("console export utf-8 error: {err}"))
    })?;
    // `StandardConsole::write` appends one platform newline (`writeln!`), so strip a single
    // trailing `\n` from the encoded batch to keep line-per-record formatting without blank lines.
    let payload = text.strip_suffix('\n').unwrap_or(text);
    console
        .write(ConsoleChannel::Error, payload)
        .map_err(|defect| OTelSdkError::InternalFailure(defect.message().to_owned()))
}

/// Construct the concrete sender closure shared between `PreparedExportCapture::prepare_with_mode`
/// and `demand.rs`'s `PreparedExportCapacity::partition_demand_with_callbacks`.
pub(crate) fn make_prepared_export_sender(
    sender: Option<PreparedExportSender>,
) -> impl Fn(Signal, &[u8]) -> OTelSdkResult + Send + Sync + 'static {
    move |signal, bytes| {
        sender.as_ref().map_or_else(
            || {
                Err(OTelSdkError::InternalFailure(
                    "prepared export sender probe invoked".into(),
                ))
            },
            |active| active.send(signal, bytes),
        )
    }
}

/// Exact `Layout` of the `(Encode, SendBatch)` pair stored inside `PreparedExport`'s regional
/// callback `FramePool`, queried directly from `PreparedExportCapacity::callback_frame_layout`.
#[must_use]
pub fn export_callback_layout() -> Layout {
    let encode: PreparedExportEncodeFn = PreparedExportEncoder::sample();
    let send = make_prepared_export_sender(None);
    PreparedExportCapacity::callback_frame_layout(&encode, &send)
}

/// Map a bounded `ExportBuffer` I/O write error into `OTelSdkError::InternalFailure`.
#[allow(clippy::needless_pass_by_value)]
fn map_export_io(err: std::io::Error) -> OTelSdkError {
    OTelSdkError::InternalFailure(err.to_string())
}

/// Format trace spans into `out` as human-readable console lines.
fn encode_console_traces(records: &[SpanData], out: &mut ExportBuffer<'_>) -> OTelSdkResult {
    for span in records {
        let sc = &span.span_context;
        let dur_us = span
            .end_time
            .duration_since(span.start_time)
            .map_or(0_u128, |d| d.as_micros());
        write!(
            out,
            "[otel.span] trace={} span={} name=\"{}\" status=",
            sc.trace_id(),
            sc.span_id(),
            span.name
        )
        .map_err(map_export_io)?;
        match &span.status {
            Status::Unset => out.write_all(b"Unset").map_err(map_export_io)?,
            Status::Ok => out.write_all(b"Ok").map_err(map_export_io)?,
            Status::Error { description } => {
                write!(out, "Error({description})").map_err(map_export_io)?;
            }
        }
        write!(out, " dur_us={dur_us}").map_err(map_export_io)?;
        if !span.attributes.is_empty() {
            out.write_all(b" attrs={").map_err(map_export_io)?;
            for (idx, kv) in span.attributes.iter().enumerate() {
                if idx > 0 {
                    out.write_all(b", ").map_err(map_export_io)?;
                }
                write!(out, "{}={}", kv.key.as_str(), kv.value).map_err(map_export_io)?;
            }
            out.write_all(b"}").map_err(map_export_io)?;
        }
        out.write_all(b"\n").map_err(map_export_io)?;
    }
    Ok(())
}

/// Format log records into `out` as human-readable console lines.
fn encode_console_logs(records: &LogBatch<'_>, out: &mut ExportBuffer<'_>) -> OTelSdkResult {
    for (record, scope) in records.iter() {
        let level = record
            .severity_text()
            .or_else(|| record.severity_number().map(|severity| severity.name()))
            .unwrap_or("UNSET");
        if let Some(tc) = record.trace_context() {
            write!(
                out,
                "[otel.log]  trace={} span={} level={} scope={}",
                tc.trace_id,
                tc.span_id,
                level,
                scope.name()
            )
            .map_err(map_export_io)?;
        } else {
            write!(
                out,
                "[otel.log]  trace=none span=none level={} scope={}",
                level,
                scope.name()
            )
            .map_err(map_export_io)?;
        }
        if let Some(body) = record.body() {
            out.write_all(b" msg=").map_err(map_export_io)?;
            match body {
                AnyValue::String(s) => write!(out, "\"{}\"", s.as_str()).map_err(map_export_io)?,
                AnyValue::Boolean(b) => write!(out, "{b}").map_err(map_export_io)?,
                AnyValue::Int(v) => write!(out, "{v}").map_err(map_export_io)?,
                AnyValue::Double(v) => write!(out, "{v}").map_err(map_export_io)?,
                AnyValue::Bytes(_) | AnyValue::ListAny(_) | AnyValue::Map(_) | &_ => {
                    write!(out, "{body:?}").map_err(map_export_io)?;
                }
            }
        }
        out.write_all(b"\n").map_err(map_export_io)?;
    }
    Ok(())
}

/// Format resource metrics into `out` as human-readable console lines.
fn encode_console_metrics(metrics: &ResourceMetrics, out: &mut ExportBuffer<'_>) -> OTelSdkResult {
    for scope in metrics.scope_metrics() {
        for metric in scope.metrics() {
            let pts = count_metric_points(metric.data());
            writeln!(
                out,
                "[otel.metric] scope={} name={} points={pts}",
                scope.scope().name(),
                metric.name()
            )
            .map_err(map_export_io)?;
        }
    }
    Ok(())
}

/// Encode a `PreparedExportBatch` as readable OpenTelemetry lines directly inside consumer's
/// bounded regional `ExportBuffer` (`REGION_EXPORT`) via `ExportBuffer`'s `std::io::Write`.
///
/// # Errors
/// Returns `OTelSdkError::InternalFailure` if formatting exceeds the regional `ExportBuffer` bound.
pub fn encode_prepared_console_batch(
    batch: PreparedExportBatch<'_>,
    out: &mut ExportBuffer<'_>,
) -> OTelSdkResult {
    match batch {
        PreparedExportBatch::Traces { records, .. } => encode_console_traces(records, out),
        PreparedExportBatch::Logs { records, .. } => encode_console_logs(&records, out),
        PreparedExportBatch::Metrics(metrics) => encode_console_metrics(metrics, out),
    }
}

/// Encode a `PreparedExportBatch` compactly into the bounded regional `ExportBuffer`.
///
/// # Errors
/// Returns `OTelSdkError::InternalFailure` if the batch exceeds `ExportBuffer` capacity.
pub fn encode_prepared_batch(
    batch: PreparedExportBatch<'_>,
    out: &mut ExportBuffer<'_>,
) -> OTelSdkResult {
    let map_err = |err: MemoryError| OTelSdkError::InternalFailure(format!("{err:?}"));
    match batch {
        PreparedExportBatch::Traces { records, .. } => {
            out.extend(b"T:").map_err(map_err)?;
            let count = u32::try_from(records.len()).map_err(|_| {
                OTelSdkError::InternalFailure("trace record count exceeds u32".into())
            })?;
            out.extend(&count.to_le_bytes()).map_err(map_err)?;
            for span in records {
                let name = span.name.as_bytes();
                let prefix = u16::try_from(name.len())
                    .map_err(|_| OTelSdkError::InternalFailure("span name exceeds u16".into()))?;
                out.extend(&prefix.to_le_bytes()).map_err(map_err)?;
                out.extend(name).map_err(map_err)?;
            }
        }
        PreparedExportBatch::Logs { records, .. } => {
            out.extend(b"L:").map_err(map_err)?;
            let count = u32::try_from(records.iter().count()).map_err(|_| {
                OTelSdkError::InternalFailure("log record count exceeds u32".into())
            })?;
            out.extend(&count.to_le_bytes()).map_err(map_err)?;
        }
        PreparedExportBatch::Metrics(metrics) => {
            out.extend(b"M:").map_err(map_err)?;
            let count = u32::try_from(
                metrics
                    .scope_metrics()
                    .flat_map(opentelemetry_sdk::metrics::data::ScopeMetrics::metrics)
                    .count(),
            )
            .map_err(|_| OTelSdkError::InternalFailure("metric count exceeds u32".into()))?;
            out.extend(&count.to_le_bytes()).map_err(map_err)?;
        }
    }
    Ok(())
}

/// Owner combining `Arc<PreparedExport>` (required by `ProviderFactories::prepared_export`)
/// with regional `PreparedExportCounters`.
pub struct PreparedExportCapture {
    /// Prepared bounded export buffer pool and callback frame owner.
    pub export: Arc<PreparedExport>,
    /// Regional atomic delivery counters and flush/shutdown order log.
    pub counters: RegionalOwner<PreparedExportCounters, RegionAllocator<'static>>,
}

impl PreparedExportCapture {
    /// Prepare bounded export storage inside `REGION_EXPORT`.
    ///
    /// # Errors
    /// Propagates `MemoryError` from `PreparedExport::prepare` or regional counter placement.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedExportCapacity,
    ) -> Result<Self, MemoryError> {
        Self::prepare_with_mode(memory, region, capacity, false)
    }

    /// Prepare bounded regional `PreparedExport` storage that writes formatted telemetry lines
    /// through `effect::StandardConsole` on `ConsoleChannel::Error`.
    ///
    /// # Errors
    /// Propagates `MemoryError` from `PreparedExport::prepare` or regional counter placement.
    pub fn prepare_console(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedExportCapacity,
    ) -> Result<Self, MemoryError> {
        Self::prepare_with_mode(memory, region, capacity, true)
    }

    /// Provision regional counters and `PreparedExport` with either compact or console encoding.
    fn prepare_with_mode(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedExportCapacity,
        console: bool,
    ) -> Result<Self, MemoryError> {
        let counters =
            regional_owner_in(PreparedExportCounters::default(), memory.allocator(region)?)?;
        let sender = PreparedExportSender::new(counters.try_clone()?, console);
        let encoder = if console {
            PreparedExportEncoder::console()
        } else {
            PreparedExportEncoder::sample()
        };
        let export = Arc::new(PreparedExport::prepare(
            memory,
            region,
            capacity,
            encoder,
            make_prepared_export_sender(Some(sender)),
        )?);
        Ok(Self { export, counters })
    }

    /// Snapshot delivered batch/byte counts and discarded record/batch counters.
    #[must_use]
    pub fn stats(&self) -> COtelExportStats {
        COtelExportStats {
            trace_batches_sent: self.counters.trace_batches.load(Ordering::Relaxed),
            log_batches_sent: self.counters.log_batches.load(Ordering::Relaxed),
            metric_batches_sent: self.counters.metric_batches.load(Ordering::Relaxed),
            trace_bytes_sent: self.counters.trace_bytes.load(Ordering::Relaxed),
            log_bytes_sent: self.counters.log_bytes.load(Ordering::Relaxed),
            metric_bytes_sent: self.counters.metric_bytes.load(Ordering::Relaxed),
            discarded_trace_records: self.export.discarded_records(Signal::Traces) as u64,
            discarded_trace_batches: self.export.discarded_batches(Signal::Traces) as u64,
            discarded_log_records: self.export.discarded_records(Signal::Logs) as u64,
            discarded_log_batches: self.export.discarded_batches(Signal::Logs) as u64,
            discarded_metric_records: self.export.discarded_records(Signal::Metrics) as u64,
            discarded_metric_batches: self.export.discarded_batches(Signal::Metrics) as u64,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{OrderLog, lock_mutex, write_console_bytes};
    use crate::abi::{OTEL_SIGNAL_LOGS, OTEL_SIGNAL_METRICS, OTEL_SIGNAL_NONE, OTEL_SIGNAL_TRACES};
    use effect::{Console, ConsoleChannel, Defect};
    use opentelemetry_sdk::error::OTelSdkError;
    use std::sync::Mutex;

    /// Recording test console capturing written channel/message pairs.
    struct RecordingConsole {
        fail: bool,
        lines: Mutex<Vec<(ConsoleChannel, String)>>,
    }

    impl Console for RecordingConsole {
        fn write(&self, channel: ConsoleChannel, message: &str) -> Result<(), Defect> {
            if self.fail {
                return Err(Defect::static_message("simulated console write failure"));
            }
            lock_mutex(&self.lines).push((channel, message.to_owned()));
            Ok(())
        }
    }

    #[test]
    fn order_log_lock_free_records_unique_flush_and_shutdown_order() {
        let log = OrderLog::default();
        log.begin_close_flush();
        log.record_flush(OTEL_SIGNAL_LOGS);
        log.record_flush(OTEL_SIGNAL_LOGS);
        log.record_flush(OTEL_SIGNAL_TRACES);
        log.record_export_during_close_flush(OTEL_SIGNAL_METRICS);
        assert_eq!(
            log.flush_order(),
            [
                OTEL_SIGNAL_LOGS,
                OTEL_SIGNAL_TRACES,
                OTEL_SIGNAL_METRICS,
                OTEL_SIGNAL_NONE,
            ]
        );

        log.record_shutdown(OTEL_SIGNAL_LOGS);
        log.record_shutdown(OTEL_SIGNAL_TRACES);
        log.record_shutdown(OTEL_SIGNAL_METRICS);
        assert_eq!(
            log.shutdown_order(),
            [
                OTEL_SIGNAL_LOGS,
                OTEL_SIGNAL_TRACES,
                OTEL_SIGNAL_METRICS,
                OTEL_SIGNAL_NONE,
            ]
        );
        assert!(log.log_shutdown_called());
        assert!(log.trace_shutdown_called());
        assert!(log.metric_shutdown_called());
    }

    #[test]
    fn console_sink_routes_through_effect_console_and_propagates_defects() {
        let ok_console = RecordingConsole {
            fail: false,
            lines: Mutex::new(Vec::new()),
        };
        let payload = b"[otel.span] trace=1 span=2 name=\"checkout\" status=Ok dur_us=42\n";
        assert!(write_console_bytes(&ok_console, payload).is_ok());
        let recorded = lock_mutex(&ok_console.lines);
        assert_eq!(recorded.len(), 1);
        assert_eq!(
            recorded.first(),
            Some(&(
                ConsoleChannel::Error,
                "[otel.span] trace=1 span=2 name=\"checkout\" status=Ok dur_us=42".to_owned()
            ))
        );
        drop(recorded);

        let failing_console = RecordingConsole {
            fail: true,
            lines: Mutex::new(Vec::new()),
        };
        let err = write_console_bytes(&failing_console, payload);
        assert!(matches!(err, Err(OTelSdkError::InternalFailure(_))));
    }
}
