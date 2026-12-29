//! Native span mapping, poll contexts and lazy typed telemetry operations.

/// Prepared native span records and checked metadata redaction backing.
mod prepared;
#[cfg(feature = "server")]
pub use prepared::SharedSignalRecord;
#[cfg(not(feature = "server"))]
use prepared::SharedSignalRecord;
pub use prepared::{PreparedAttributeWriter, PreparedOtelRedaction, PreparedOtelSignalCapacity};
use prepared::{PreparedSignals, SignalRecord};

use crate::context::{attached_parent_span_id, with_attached_parent_span_id};
use crate::demand::layout_union;
use crate::{BorrowedProviders, OtelContext, OtelMetricRecorder, effect_future, otel};
#[cfg(feature = "server")]
use effect::memory::MetadataLock;
use effect::memory::{MemoryError, PreparedMemory, RegionId, SharedFrameValue};
use effect::{
    Annotations, Defect, DefectKind, Diagnostics, Effect, EffectConstruction, Exit, HasClock,
    HasTracer, LogEvent, LogLevel, Logger, PollInstrumentation, PollScope, PreparedDiagnostics,
    PreparedLogEvent, PreparedPollHook, PreparedTraceAnnotations, PreparedTraceContext,
    PreparedTracePool, PrimaryOutcome, SpanFinish, SpanId, SpanOutcome, SpanStart, TraceContext,
    Tracer, effect, service,
};
use effect_tracing::{
    FilterLogSink, NativePollScope, PreparedSpanAnnotations, PreparedSpanStart, SinkEventRecord,
    SinkFieldValue, SinkSpanRecord, SinkTraceContext, SpanAdmission, TracingBackend,
    TracingStorage,
};
use opentelemetry::baggage::BaggageExt;
use opentelemetry::logs::{
    AnyValue, LogRecord as OtelLogRecord, Logger as OtelSdkLogger,
    LoggerProvider as OtelSdkLoggerProvider, Severity,
};
use opentelemetry::trace::TraceContextExt;
use opentelemetry::{KeyValue, Value};
use std::alloc::Layout;
use std::borrow::Cow;
use std::cell::Cell;
use std::fmt::Write as _;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, OnceLock};
use std::time::Instant;
use tracing::event;
use tracing_opentelemetry::OpenTelemetrySpanExt;
use tracing_subscriber::prelude::*;
use tracing_subscriber::registry::LookupSpan;

/// Checked failures retain provider diagnostics without exposing application data.
#[derive(Clone, Debug)]
pub enum NativeError {
    /// Caller-provided construction or retained ownership capacity was refused.
    Memory(#[doc = "Original typed cause retained for this failure."] effect::memory::MemoryError),
    /// No local span is active in this Effect execution.
    NoActiveSpan,
    /// The native SDK layer is absent or rejected parent attachment.
    Parent(
        #[doc = "Shared owner retaining the selected native resource or ordered failure records."]
        Arc<str>,
    ),
    /// An owned provider is closing/closed and rejects new native access.
    ProviderClosed,
    /// A selected native operation failed or panicked.
    Native(#[doc = "Original typed cause retained for this failure."] Defect),
}

impl NativeError {
    /// Preserve an actual native defect or exact `MemoryError`; describe structural rejections safely.
    pub(crate) fn into_defect(self) -> Defect {
        match self {
            Self::Native(defect) => defect,
            Self::Memory(error) => Defect::from(error),
            other @ (Self::NoActiveSpan | Self::Parent(_) | Self::ProviderClosed) => {
                Defect::new(other.to_string())
            }
        }
    }
}

impl std::fmt::Display for NativeError {
    /// Structural error text contains no attributes, payloads or credentials.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Memory(error) => write!(f, "native telemetry memory: {error}"),
            Self::NoActiveSpan => f.write_str("no active native telemetry span"),
            Self::Parent(error) => write!(f, "native parent rejected: {error}"),
            Self::ProviderClosed => f.write_str("telemetry provider is closed"),
            Self::Native(error) => write!(f, "native telemetry operation: {}", error.message()),
        }
    }
}
impl std::error::Error for NativeError {}

/// Redact core string annotations while retaining checked callback failures.
type AnnotationsRedactor = dyn Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync;
/// Redact native typed attributes without converting their values to strings.
type AttributesRedactor = dyn Fn(&[KeyValue]) -> Result<Vec<KeyValue>, Defect> + Send + Sync;
/// Redact application log text before the native log bridge observes it.
type MessageRedactor = dyn Fn(&str) -> Result<Arc<str>, Defect> + Send + Sync;

/// Caller-selected redaction callbacks, invoked before any Effect metadata export.
#[derive(Clone)]
pub struct Redaction {
    /// Core string annotations remain separate from typed native attributes.
    annotations: Arc<AnnotationsRedactor>,
    /// Typed values can be removed/replaced without debug-string conversion.
    attributes: Arc<AttributesRedactor>,
    /// Application log text has an explicit redaction boundary as well.
    message: Arc<MessageRedactor>,
}

impl Redaction {
    /// Supply all redaction decisions; no SQL/payload/credential serializer is used.
    #[must_use]
    pub fn new(
        annotations: impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        attributes: impl Fn(&[KeyValue]) -> Result<Vec<KeyValue>, Defect> + Send + Sync + 'static,
        message: impl Fn(&str) -> Result<Arc<str>, Defect> + Send + Sync + 'static,
    ) -> Self {
        Self {
            annotations: Arc::new(annotations),
            attributes: Arc::new(attributes),
            message: Arc::new(message),
        }
    }
}

/// Deliberate native event routing prevents equivalent records in two signals.
#[derive(Clone, Copy)]
pub enum LogRouting {
    /// Native tracing events go to logs; typed `Otel::event` goes only to traces.
    NativeEventsAsLogs,
    /// Native events go to traces; only the Effect log target reaches logs.
    EffectLogsOnly,
}

/// Immutable metadata applied before SDK span construction.
#[derive(Clone)]
pub struct SpanOptions {
    /// The SDK span kind; protocol values come from the native `OTel` contract.
    pub kind: opentelemetry::trace::SpanKind,
    /// Explicit remote/detached parent overrides the inherited parent when selected.
    pub parent: Option<OtelContext>,
    /// Caller-selected typed metadata is redacted before the span reaches the SDK.
    pub attributes: Vec<KeyValue>,
    /// Distributed links retain native flags/tracestate and their typed attributes.
    pub links: Vec<opentelemetry::trace::Link>,
}

impl Default for SpanOptions {
    /// Internal is the `OTel` protocol's ordinary business-span kind.
    /// No operational bounds, export policy or runtime is selected by this value.
    fn default() -> Self {
        Self {
            kind: opentelemetry::trace::SpanKind::Internal,
            parent: None,
            attributes: Vec::new(),
            links: Vec::new(),
        }
    }
}

/// Regional zero-heap pending span metadata carried through poll-scope attachment.
struct PreparedPendingSpan {
    /// SDK span kind for the upcoming span start.
    kind: opentelemetry::trace::SpanKind,
    /// Optional explicit parent overriding the inherited context.
    parent: Option<OtelContext>,
    /// Optional pre-staged regional signal record (name and redacted attributes).
    record: Option<SharedSignalRecord>,
    /// Whether the staged record's name should supply `otel.name`.
    use_record_name: bool,
}

impl PreparedPendingSpan {
    /// Retain another handle to the pending prepared span metadata.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            kind: self.kind.clone(),
            parent: self.parent.clone(),
            record: self
                .record
                .as_ref()
                .map(SharedSignalRecord::try_clone)
                .transpose()?,
            use_record_name: self.use_record_name,
        })
    }
}

/// Child span pending metadata carrying explicit target, kind, and shared immutable attributes.
struct ChildPendingSpan {
    /// Explicit target override for `FilterSinkLayer` and `effect.target` attribute.
    target: &'static str,
    /// SDK span kind for the child span.
    kind: opentelemetry::trace::SpanKind,
    /// Shared immutable initial attributes redacted before export.
    attributes: Arc<[KeyValue]>,
}

impl ChildPendingSpan {
    /// Retain another lightweight view of this child span's metadata.
    fn clone_shared(&self) -> Self {
        Self {
            target: self.target,
            kind: self.kind.clone(),
            attributes: Arc::clone(&self.attributes),
        }
    }
}

/// Ordinary or regional pending span-start metadata attached for one synchronous span start.
enum PendingOptions {
    /// Ordinary shared `SpanOptions` (carrying owned `Vec<KeyValue>` / `Vec<Link>`).
    Ordinary(Arc<SpanOptions>),
    /// Zero-heap regional span options with optional pre-staged `SharedSignalRecord`.
    Prepared(PreparedPendingSpan),
    /// Child span options carrying explicit target, kind, and immutable shared attributes.
    Child(ChildPendingSpan),
}

impl PendingOptions {
    /// Retain another view of the pending span options without duplicating payloads.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(options) => Ok(Self::Ordinary(Arc::clone(options))),
            Self::Prepared(prepared) => Ok(Self::Prepared(prepared.try_clone()?)),
            Self::Child(child) => Ok(Self::Child(child.clone_shared())),
        }
    }
}

/// Signal record handed from `before_start` to `start_native` on the prepared tracer path.
enum PreparedStartRecord {
    /// Freshly staged exclusive record checked out during `before_start`.
    Exclusive(SignalRecord),
    /// Pre-staged shared regional record supplied via `PreparedPendingSpan`.
    Shared(SharedSignalRecord),
}

impl PreparedStartRecord {
    /// Borrow the packed name and attribute groups from either record representation.
    fn parts(&self) -> Result<(&str, prepared::Groups<'_>), NativeError> {
        match self {
            Self::Exclusive(record) => record.parts(),
            Self::Shared(record) => record.parts(),
        }
    }
}

thread_local! {
    /// Marks whether the current thread's native OpenTelemetry context came from this bridge.
    static BRIDGE_ATTACHED: Cell<bool> = const { Cell::new(false) };
    /// Pending span-start options staged for the next child span created on this thread.
    static PENDING_OPTIONS: Cell<Option<PendingOptions>> = const { Cell::new(None) };
}

/// Check whether the current thread holds an explicit provider bridge attachment.
fn is_bridge_attached() -> bool {
    BRIDGE_ATTACHED.get()
}

/// Panic-safe RAII guard saving and restoring thread-local bridge state across nested polls.
struct BridgeGuard {
    /// Prior bridge-attachment state restored when this guard drops.
    previous_attached: bool,
    /// Prior pending span-start options restored when this guard drops.
    previous_options: Option<PendingOptions>,
}

impl BridgeGuard {
    /// Mark the current thread as bridge-attached with the supplied pending options.
    fn enter(pending_options: Option<PendingOptions>) -> Self {
        let previous_attached = BRIDGE_ATTACHED.replace(true);
        let previous_options = PENDING_OPTIONS.replace(pending_options);
        Self {
            previous_attached,
            previous_options,
        }
    }
}

impl Drop for BridgeGuard {
    /// Restore enclosing thread-local bridge state on normal exit or unwind.
    fn drop(&mut self) {
        BRIDGE_ATTACHED.set(self.previous_attached);
        PENDING_OPTIONS.set(self.previous_options.take());
    }
}

/// One provider bridge over the existing native tracing span map.
pub struct OtelBackend {
    /// Tracing owns local spans; this extension supplies no second lifetime engine.
    tracing: TracingBackend,
    /// Retained control backing used to admit instrumentation operations.
    controls: effect::memory::FramePool<'static>,
    /// Caller-owned providers and their lifecycle admission state.
    providers: BorrowedProviders,
    /// Explicit detached base parent and baggage for this environment generation.
    context: OtelContext,
    /// Redaction precedes SDK operations and core annotation emission.
    redaction: Redaction,
    /// Metrics use the native meter and explicit identity/capacity policies.
    metrics: OtelMetricRecorder,
    /// Telemetry failures never replace the business exit for concise operations.
    diagnostics: Diagnostics,
    /// Optional prepared backing retained in `controls` for bounded native telemetry.
    prepared: Option<SharedFrameValue<PreparedSignals>>,
    /// Preadmitted diagnostic storage used by the prepared tracing route.
    prepared_diagnostics: Option<PreparedDiagnostics>,
    /// Optional lock-free target filter and structured log/span waterfall sink.
    filter_sink: Option<Arc<FilterLogSink>>,
}

/// Borrowed tracing and callback storage for an OpenTelemetry backend.
pub struct OtelBackendStorage<'a> {
    /// Storage for the native tracing span map.
    pub tracing: &'a effect_tracing::TracingStorage,
    /// Storage for backend control callbacks.
    pub controls: &'a effect::memory::FramePool<'static>,
}

/// Configuration for ordinary [`OtelBackend::new`] construction over a supplied dispatch.
pub struct OtelBackendConfig<'a> {
    /// Per-backend tracing dispatch carrying official OpenTelemetry and optional filter layers.
    pub dispatch: tracing::Dispatch,
    /// Borrowed tracing span-map and callback control storage.
    pub storage: &'a OtelBackendStorage<'a>,
    /// Diagnostic sink retaining telemetry failures without altering business exits.
    pub diagnostics: Diagnostics,
    /// Caller-owned borrowed SDK providers.
    pub providers: BorrowedProviders,
    /// Explicit detached base OpenTelemetry context and baggage.
    pub context: OtelContext,
    /// Redaction callbacks applied prior to export and core annotation emission.
    pub redaction: Redaction,
    /// Configured native OpenTelemetry metric recorder.
    pub metrics: OtelMetricRecorder,
    /// Explicit `tracing::Level` used when creating spans through this backend.
    pub span_level: tracing::Level,
}

/// Configuration for direct prepared [`OtelBackend::new_prepared`] construction without an
/// intermediate ordinary [`TracingStorage`] or discarded [`TracingBackend::new`].
pub struct PreparedOtelBackendConfig<'a> {
    /// Per-backend tracing dispatch carrying official OpenTelemetry and optional filter layers.
    pub dispatch: tracing::Dispatch,
    /// Caller-owned regional memory backing prepared tracing and signal records.
    pub memory: &'a PreparedMemory<'static>,
    /// Target region inside `memory` funding signal and prepared tracing storage.
    pub region: RegionId,
    /// Control frame pool retaining prepared signals, tracing controls, and callback closures.
    pub controls: &'a effect::memory::FramePool<'static>,
    /// Physical bounds for prepared tracing spans, signal staging records, attributes, and links.
    pub capacity: PreparedOtelSignalCapacity,
    /// Regional zero-heap span annotation and attribute redaction closures.
    pub prepared_redaction: PreparedOtelRedaction,
    /// Ordinary redaction callbacks retained for message redaction and ordinary compatibility paths.
    pub redaction: Redaction,
    /// Fallback core diagnostic sink retained alongside `prepared_diagnostics`.
    pub diagnostics: Diagnostics,
    /// Pre-admitted regional diagnostics sink attached to tracing and signal operations.
    pub prepared_diagnostics: PreparedDiagnostics,
    /// Caller-owned borrowed SDK providers.
    pub providers: BorrowedProviders,
    /// Explicit detached base OpenTelemetry context and baggage.
    pub context: OtelContext,
    /// Configured native OpenTelemetry metric recorder.
    pub metrics: OtelMetricRecorder,
    /// Explicit `tracing::Level` used when creating spans through this backend.
    pub span_level: tracing::Level,
    /// Optional lock-free target filter and structured log/span waterfall sink.
    pub filter_sink: Option<Arc<FilterLogSink>>,
}

impl OtelBackend {
    /// Exact control-frame layout reserved from `controls` for prepared signal storage
    /// by [`Self::with_prepared_signals`].
    #[must_use]
    pub const fn prepared_signals_control_frame_layout() -> Layout {
        Layout::new::<PreparedSignals>()
    }

    /// Exact control-frame layout reserved from `controls` by [`Self::tracer`] on
    /// an ordinary (non-prepared-signals) backend.
    ///
    /// Note that ordinary span creation also temporarily reserves `Layout::new::<Annotations>()`
    /// from `controls` while redacting annotations.
    #[must_use]
    pub fn tracer_control_frame_layout() -> Layout {
        let redact = make_ordinary_otel_annotate(None);
        let admit = make_ordinary_otel_admit(None);
        let start = make_ordinary_otel_start(None);
        let finish = make_finish_otel_span();
        TracingBackend::tracer_with_retained_hooks_control_frame_layout(
            &redact,
            &admit,
            &start,
            &finish,
        )
    }

    /// Exact control-frame layout reserved from `controls` by [`Self::tracer`] on
    /// a prepared backend (after [`Self::with_prepared_signals`]).
    ///
    /// Prepared span creation reserves zero additional control frames during execution.
    #[must_use]
    pub fn tracer_prepared_control_frame_layout() -> Layout {
        let redact = make_prepared_otel_annotate(None);
        let before = make_prepared_otel_before_start(None);
        let start = make_prepared_otel_start(None);
        let finish = make_finish_otel_span();
        TracingBackend::tracer_with_prepared_retained_hooks_control_frame_layout(
            &redact,
            &before,
            &start,
            &finish,
        )
    }

    /// Exact control-frame layout reserved from `controls` by [`Self::logger`].
    ///
    /// Note that ordinary log emission also temporarily reserves `Layout::new::<Annotations>()`
    /// from `controls` while redacting annotations.
    #[must_use]
    pub fn logger_control_frame_layout() -> Layout {
        let redact = make_ordinary_otel_log_redact(None);
        let write = make_ordinary_otel_log_writer(None);
        layout_of_pair(&redact, &write)
    }

    /// Exact control-frame layout reserved from `controls` by [`Self::logger_prepared`].
    ///
    /// Prepared log emission reserves zero additional control frames during execution.
    #[must_use]
    pub fn logger_prepared_control_frame_layout<R, M>(
        redact_annotations: &R,
        _redact_message: &M,
    ) -> Layout
    where
        R: Fn(&PreparedTraceContext, &mut PreparedTraceAnnotations<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
        M: Fn(&str, &mut dyn FnMut(&str)) -> Result<(), Defect> + Send + Sync + 'static,
    {
        let write = make_prepared_otel_log_writer::<M>(None);
        Logger::prepared_layout(redact_annotations, &write)
    }

    /// Exact control-frame layout envelope covering every non-generic control frame
    /// reserved from `controls` by [`TracingStorage::prepare`],
    /// [`Self::with_prepared_signals`], [`Self::tracer`], and [`Self::logger`].
    ///
    /// Callers using [`Self::logger_prepared`] or [`PreparedOtelRedaction::prepare`]
    /// with stateful closures should also take the maximum with
    /// [`Self::logger_prepared_control_frame_layout`] and
    /// [`PreparedOtelRedaction::control_frame_layout`].
    #[must_use]
    pub fn control_frame_layout() -> Layout {
        let base = layout_union(
            TracingStorage::control_frame_layout(),
            Self::prepared_signals_control_frame_layout(),
        );
        let with_tracers = layout_union(
            layout_union(base, Self::tracer_control_frame_layout()),
            Self::tracer_prepared_control_frame_layout(),
        );
        layout_union(
            layout_union(with_tracers, Self::logger_control_frame_layout()),
            Layout::new::<Annotations>(),
        )
    }

    /// Build over a supplied dispatch with the appropriate official native layers.
    /// `config.storage` bounds tracing and control records; metric bounds live in `config.metrics`.
    /// `config.span_level` explicitly selects the native `tracing` level used for created spans.
    /// The providers are retained but never implicitly shut down by this backend.
    ///
    /// # Errors
    /// Returns the actual memory refusal while retaining tracing or control storage.
    pub fn new(config: OtelBackendConfig<'_>) -> Result<Self, MemoryError> {
        let OtelBackendConfig {
            dispatch,
            storage,
            diagnostics,
            providers,
            context,
            redaction,
            metrics,
            span_level,
        } = config;
        let &OtelBackendStorage {
            tracing: storage,
            controls,
        } = storage;
        Ok(Self {
            tracing: TracingBackend::new(dispatch, storage, diagnostics.clone(), span_level)?,
            controls: controls.try_clone()?,
            providers,
            context,
            redaction,
            metrics,
            diagnostics,
            prepared: None,
            prepared_diagnostics: None,
            filter_sink: None,
        })
    }

    /// Build a prepared [`OtelBackend`] directly against `config.memory` and `config.region`,
    /// provisioning [`TracingBackend::prepare`] and `PreparedSignals` in one pass with zero
    /// discarded intermediate [`TracingBackend::new`].
    ///
    /// # Errors
    /// Returns the actual layout, regional allocation, control-frame, or ownership refusal while
    /// preparing tracing, signal, and diagnostic backing.
    pub fn new_prepared(config: PreparedOtelBackendConfig<'_>) -> Result<Self, MemoryError> {
        let PreparedOtelBackendConfig {
            dispatch,
            memory,
            region,
            controls,
            capacity,
            prepared_redaction,
            redaction,
            diagnostics,
            prepared_diagnostics,
            providers,
            context,
            metrics,
            span_level,
            filter_sink,
        } = config;
        let controls = controls.try_clone()?;
        let frame = controls.reserve::<PreparedSignals>()?;
        let signals = PreparedSignals::prepare(memory, region, capacity, prepared_redaction)?;
        let tracing = TracingBackend::prepare(
            dispatch,
            &controls,
            memory,
            region,
            capacity.tracing,
            diagnostics.clone(),
            span_level,
        )?
        .with_prepared_diagnostics(prepared_diagnostics.try_clone()?);
        Ok(Self {
            tracing,
            controls,
            providers,
            context,
            redaction,
            metrics,
            diagnostics,
            prepared: Some(frame.initialize_shared(signals)),
            prepared_diagnostics: Some(prepared_diagnostics),
            filter_sink,
        })
    }

    /// Attach a shared [`FilterLogSink`] for lock-free target filtering and direct
    /// structured log/span emission (retained across [`Self::try_clone`]).
    #[must_use]
    pub fn with_filter_sink(mut self, sink: Arc<FilterLogSink>) -> Self {
        self.filter_sink = Some(sink);
        self
    }

    /// Borrow the directly attached [`FilterLogSink`], if configured.
    #[must_use]
    pub const fn filter_sink(&self) -> Option<&Arc<FilterLogSink>> {
        self.filter_sink.as_ref()
    }

    /// Borrow the directly attached [`FilterLogSink`], if configured.
    fn active_filter_sink(&self) -> Option<&FilterLogSink> {
        self.filter_sink.as_deref()
    }

    /// Fast-check whether `target` at `level` is currently permitted by the attached
    /// [`FilterLogSink`] or the underlying tracing dispatch.
    #[must_use]
    pub fn allows(&self, target: &str, level: tracing::Level) -> bool {
        if let Some(sink) = self.active_filter_sink() {
            return sink.allows(target, level);
        }
        self.tracing_level_enabled(level)
    }

    /// Return `(trace_id_hi, trace_id_lo, span_id, parent_span_id, trace_flags)` from `ctx`
    /// when valid, otherwise from the active native OpenTelemetry context or this backend's
    /// explicit base context.
    #[must_use]
    pub fn active_trace_ids(
        &self,
        ctx: Option<&OtelContext>,
    ) -> Option<(u64, u64, u64, u64, u8)> {
        if let Some(explicit) = ctx
            && let Some(ids) = explicit.trace_ids_with_parent()
        {
            return Some(ids);
        }
        let current = opentelemetry::Context::current();
        if current.span().span_context().is_valid() {
            return OtelContext::from_native(&current).trace_ids_with_parent();
        }
        self.context.trace_ids_with_parent()
    }

    /// Read the explicit native `tracing` level configured for spans created by this backend.
    #[must_use]
    pub const fn span_level(&self) -> tracing::Level {
        self.tracing.span_level()
    }

    /// Override the native `tracing` level used for spans created by this backend handle.
    #[must_use]
    pub fn with_span_level(mut self, span_level: tracing::Level) -> Self {
        self.tracing = self.tracing.with_span_level(span_level);
        self
    }

    /// Retain the same regional backend controls with checked owner accounting.
    ///
    /// # Errors
    /// Returns the actual memory refusal if tracing, control, provider, metric,
    /// prepared signal, or prepared diagnostic ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            tracing: self.tracing.try_clone()?,
            controls: self.controls.try_clone()?,
            providers: self.providers.try_clone()?,
            context: self.context.clone(),
            redaction: self.redaction.clone(),
            metrics: self.metrics.try_clone()?,
            diagnostics: self.diagnostics.clone(),
            prepared: self
                .prepared
                .as_ref()
                .map(SharedFrameValue::try_clone)
                .transpose()?,
            prepared_diagnostics: self
                .prepared_diagnostics
                .as_ref()
                .map(PreparedDiagnostics::try_clone)
                .transpose()?,
            filter_sink: self.filter_sink.as_ref().map(Arc::clone),
        })
    }

    /// Select physical signal and span records before this backend is installed.
    /// Signal controls are retained directly inside `self.controls` without global-heap `Arc`s.
    /// Provider processors, exporters and their retained native state remain
    /// independently selected. Existing emitter APIs use these records.
    ///
    /// # Errors
    /// Returns the actual layout, regional allocation, or ownership refusal
    /// while provisioning signal, tracing, control-frame, and diagnostic records.
    pub fn with_prepared_signals(
        mut self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedOtelSignalCapacity,
        redact: PreparedOtelRedaction,
        diagnostics: PreparedDiagnostics,
    ) -> Result<Self, MemoryError> {
        let frame = self.controls.reserve::<PreparedSignals>()?;
        let signals = PreparedSignals::prepare(memory, region, capacity, redact)?;
        self.tracing = TracingBackend::prepare(
            self.tracing.dispatch().clone(),
            &self.controls,
            memory,
            region,
            capacity.tracing,
            self.diagnostics.clone(),
            self.tracing.span_level(),
        )?
        .with_prepared_diagnostics(diagnostics.try_clone()?);
        self.prepared = Some(frame.initialize_shared(signals));
        self.prepared_diagnostics = Some(diagnostics);
        Ok(self)
    }

    /// Borrow the underlying per-backend `tracing::Dispatch` without installing a global subscriber.
    #[must_use]
    pub const fn dispatch_ref(&self) -> &tracing::Dispatch {
        self.tracing.dispatch()
    }

    /// Compose official trace and log layers with explicit event routing.
    ///
    /// The supplied SDK tracer/provider already contains the caller's samplers,
    /// resources and processors. Custom subscribers remain usable through `new`.
    /// Native tracing events are an explicit native escape: redact their fields
    /// at the application's emission boundary or its selected subscriber layer.
    ///
    /// # Errors
    /// Returns provider admission refusal or a native error if SDK layer
    /// construction panics.
    pub fn dispatch(
        providers: &BorrowedProviders,
        scope: opentelemetry::InstrumentationScope,
        routing: LogRouting,
    ) -> Result<tracing::Dispatch, NativeError> {
        Self::dispatch_with_layer(
            providers,
            scope,
            routing,
            tracing_subscriber::layer::Identity::new(),
        )
    }

    /// Compose official trace and log layers with explicit event routing plus an additional
    /// caller-owned `tracing_subscriber::Layer` (for example, a hot-reloadable `EnvFilter` +
    /// formatter or regional log observer) without installing a process-global subscriber.
    ///
    /// # Errors
    /// Returns provider admission refusal or a native error if SDK layer
    /// construction panics.
    pub fn dispatch_with_layer<L>(
        providers: &BorrowedProviders,
        scope: opentelemetry::InstrumentationScope,
        routing: LogRouting,
        extra_layer: L,
    ) -> Result<tracing::Dispatch, NativeError>
    where
        L: tracing_subscriber::Layer<tracing_subscriber::Registry> + Send + Sync + 'static,
    {
        let _permit = providers.admit()?;
        catch_unwind(AssertUnwindSafe(|| {
            use opentelemetry::trace::TracerProvider;
            let trace = tracing_opentelemetry::layer()
                .with_tracer(providers.tracer().tracer_with_scope(scope));
            let trace = trace.with_filter(tracing_subscriber::filter::filter_fn(move |metadata| {
                metadata.is_span()
                    || matches!(routing, LogRouting::EffectLogsOnly)
                        && metadata.target() != "effect::log"
            }));
            let logs = opentelemetry_appender_tracing::layer::OpenTelemetryTracingBridge::new(
                providers.logger(),
            );
            let logs = logs.with_filter(tracing_subscriber::filter::filter_fn(move |metadata| {
                metadata.is_event()
                    && (matches!(routing, LogRouting::NativeEventsAsLogs)
                        || metadata.target() == "effect::log")
            }));
            tracing::Dispatch::new(
                tracing_subscriber::registry()
                    .with(extra_layer)
                    .with(trace)
                    .with(logs),
            )
        }))
        .map_err(|panic| NativeError::Native(Defect::from_panic(panic)))
    }

    /// Create the core tracer used by both ordinary `span!` and `otel!`.
    /// Native SDK timestamps are used; core monotonic durations are never epoch times.
    ///
    /// # Errors
    /// Returns the actual memory refusal if retained hooks, backend owners,
    /// or tracer controls cannot be admitted.
    pub fn tracer(&self) -> Result<Tracer, MemoryError> {
        let start = self.try_clone()?;
        if let Some(records) = &self.prepared {
            let redact = records.value().redact.try_clone()?;
            let records = records.try_clone()?;
            let prepare = self.try_clone()?;
            return self.tracing.tracer_with_prepared_retained_hooks(
                make_prepared_otel_annotate(Some(redact)),
                make_prepared_otel_before_start(Some((prepare, records))),
                make_prepared_otel_start(Some(start)),
                make_finish_otel_span(),
            );
        }
        let redaction = self.redaction.clone();
        let admit = self.providers.try_clone()?;
        self.tracing.tracer_with_retained_hooks(
            make_ordinary_otel_annotate(Some(redaction)),
            make_ordinary_otel_admit(Some(admit)),
            make_ordinary_otel_start(Some(start)),
            make_finish_otel_span(),
        )
    }

    /// Attach the native OpenTelemetry parent context, name, and kind to a tracing span.
    fn attach_span_fields(
        &self,
        span: &tracing::Span,
        name: &str,
        kind: &opentelemetry::trace::SpanKind,
        explicit_parent: Option<&OtelContext>,
        parent: Option<&SpanId>,
    ) -> Result<(), Defect> {
        let raw_parent = if let Some(explicit) = explicit_parent {
            explicit.native().clone()
        } else if is_bridge_attached() {
            OtelContext::from_native(&opentelemetry::Context::current()).into_native()
        } else {
            OtelContext::from_native(
                &self
                    .native_context_for(parent.map(SpanId::as_str))
                    .map_err(Defect::from)?,
            )
            .into_native()
        };
        let parent_span_ref = raw_parent.span();
        let parent_sc = parent_span_ref.span_context();
        let parent_sid = if parent_sc.is_valid() {
            u64::from_be_bytes(parent_sc.span_id().to_bytes())
        } else {
            0
        };
        let parent = with_attached_parent_span_id(&raw_parent, parent_sid);
        span.set_parent(parent)
            .map_err(|error| Defect::new(error.to_string()))?;
        span.record("otel.name", name);
        span.record("otel.kind", kind_name(kind));
        Ok(())
    }

    /// Stage a borrowed span name and typed attributes into this backend's prepared signal pool.
    #[cfg(feature = "server")]
    pub(crate) fn stage_prepared_signal(
        &self,
        name: &str,
        attributes: &[KeyValue],
    ) -> Result<SharedSignalRecord, NativeError> {
        let Some(prepared) = &self.prepared else {
            return Err(NativeError::Memory(MemoryError::MissingRuntimeStorage));
        };
        prepared
            .value()
            .stage(name, attributes, &[])
            .map(SignalRecord::into_shared)
    }

    /// Check whether the selected tracing dispatch can accept events at `level`.
    fn log_level_enabled(&self, level: LogLevel) -> bool {
        self.tracing
            .dispatch()
            .enabled(otel_log_event_metadata(level))
    }

    /// Check whether the selected tracing dispatch can accept events at a `tracing::Level`.
    fn tracing_level_enabled(&self, level: tracing::Level) -> bool {
        self.tracing
            .dispatch()
            .enabled(otel_log_event_metadata_for_level(level))
    }

    /// Emit one redacted log directly without cloning the backend, trace context, or building a temporary `Logger`.
    fn emit_log(
        &self,
        level: LogLevel,
        message: &str,
        trace: &TraceContext,
    ) -> Result<(), NativeError> {
        if !self.log_level_enabled(level) {
            return Ok(());
        }
        let annotations = (self.redaction.annotations)(trace.annotations.as_ref())
            .map_err(NativeError::Native)?;
        let _permit = self.providers.admit()?;
        let message = (self.redaction.message)(message).map_err(NativeError::Native)?;
        let _guard = self.enter_event(trace).map_err(NativeError::Native)?;
        emit_tracing_event(level, &message, &annotations);
        Ok(())
    }

    /// Attach configured prepared diagnostics to a constructed core `Logger`.
    fn logger_diagnostics(&self, logger: Logger) -> Result<Logger, MemoryError> {
        match &self.prepared_diagnostics {
            Some(diagnostics) => Ok(logger.with_prepared_diagnostics(diagnostics.try_clone()?)),
            None => Ok(logger),
        }
    }

    /// Build a redacting core logger whose events route to the official log bridge.
    /// Log events never implicitly serialize their application error or payload.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the backend, logger callbacks,
    /// prepared diagnostics, or logger controls cannot be retained.
    pub fn logger(&self, minimum: LogLevel) -> Result<Logger, MemoryError> {
        let redact = self.redaction.clone();
        let backend = self.try_clone()?;
        let logger = Logger::new_with_storage(
            &self.controls,
            minimum,
            self.diagnostics.clone(),
            make_ordinary_otel_log_redact(Some(redact)),
            make_ordinary_otel_log_writer(Some(backend)),
        )?;
        self.logger_diagnostics(logger)
    }

    /// Build a level-filtered prepared core logger backed by `pool` whose events
    /// route to the official OpenTelemetry log bridge without global-heap
    /// `Annotations` or message `Arc<str>` allocations.
    ///
    /// `redact_annotations` copies approved annotations into regional
    /// `PreparedTraceAnnotations` storage, and `redact_message` emits redacted
    /// borrowed UTF-8 directly into the `"effect::log"` event under the active
    /// OpenTelemetry context while holding provider admission.
    ///
    /// # Errors
    /// Returns the actual memory refusal if backend ownership, prepared
    /// diagnostics, or the prepared logger backend cannot be admitted in
    /// `self.controls`.
    pub fn logger_prepared<R, M>(
        &self,
        minimum: LogLevel,
        pool: PreparedTracePool,
        redact_annotations: R,
        redact_message: M,
    ) -> Result<Logger, MemoryError>
    where
        R: Fn(&PreparedTraceContext, &mut PreparedTraceAnnotations<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
        M: Fn(&str, &mut dyn FnMut(&str)) -> Result<(), Defect> + Send + Sync + 'static,
    {
        let backend = self.try_clone()?;
        let logger = Logger::new_prepared(
            &self.controls,
            minimum,
            self.diagnostics.clone(),
            pool,
            redact_annotations,
            make_prepared_otel_log_writer(Some((backend, redact_message))),
        )?;
        self.logger_diagnostics(logger)
    }

    /// Emit one prepared redacted `PreparedLogEvent` through the `"effect::log"` bridge.
    fn emit_prepared_log_event<M>(
        &self,
        event: &PreparedLogEvent<'_>,
        redact_message: &M,
    ) -> Result<(), Defect>
    where
        M: Fn(&str, &mut dyn FnMut(&str)) -> Result<(), Defect> + Send + Sync + 'static,
    {
        if !self.log_level_enabled(event.level) {
            return Ok(());
        }
        let _permit = self.providers.admit().map_err(NativeError::into_defect)?;
        let _guard = self.enter_prepared_event(event.context)?;
        redact_message(event.message, &mut |message| {
            emit_prepared_tracing_event(event.level, message, event.context);
        })
    }

    /// Scope a different explicit base context while sharing native service handles.
    ///
    /// # Errors
    /// Returns the actual memory refusal if backend ownership cannot be retained.
    pub fn with_context(&self, context: OtelContext) -> Result<Self, MemoryError> {
        let mut selected = self.try_clone()?;
        selected.context = context;
        Ok(selected)
    }

    /// Borrow the diagnostic sink used by concise best-effort operations.
    #[must_use]
    pub const fn diagnostics(&self) -> &Diagnostics {
        &self.diagnostics
    }

    /// Borrow the metric recorder without constructing a new instrument registry.
    #[must_use]
    pub const fn metrics(&self) -> &OtelMetricRecorder {
        &self.metrics
    }

    /// Perform a checked synchronous native operation while the local span is live.
    ///
    /// # Errors
    /// Returns provider admission refusal, missing or retired span identity,
    /// span-retention refusal, the callback's error, or a native error on panic.
    pub fn with_native<A>(
        &self,
        trace: &TraceContext,
        action: impl FnOnce(&tracing::Span) -> Result<A, NativeError>,
    ) -> Result<A, NativeError> {
        let _permit = self.providers.admit()?;
        let id = trace.span.as_ref().ok_or(NativeError::NoActiveSpan)?;
        catch_unwind(AssertUnwindSafe(|| {
            self.tracing.with_native(id, |span| {
                if span.is_disabled() || !span.context().span().span_context().is_valid() {
                    return Err(NativeError::NoActiveSpan);
                }
                action(span)
            })
        }))
        .map_err(|panic| NativeError::Native(Defect::from_panic(panic)))?
        .map_err(NativeError::Memory)?
        .ok_or(NativeError::NoActiveSpan)?
    }

    /// Resolve detached propagation identity from the active poll bridge or local span map.
    pub(crate) fn current_otel_context(&self, trace: &TraceContext) -> Result<OtelContext, Defect> {
        catch_unwind(AssertUnwindSafe(|| {
            if is_bridge_attached() {
                Ok(OtelContext::from_native(&opentelemetry::Context::current()))
            } else {
                self.native_context(trace)
                    .map(|native| OtelContext::from_native(&native))
                    .map_err(Defect::from)
            }
        }))
        .unwrap_or_else(|panic| Err(Defect::from_panic(panic)))
    }

    /// Preserve current local identity when live, otherwise retain the explicit base.
    fn native_context(&self, trace: &TraceContext) -> Result<opentelemetry::Context, MemoryError> {
        self.native_context_for(trace.span.as_ref().map(SpanId::as_str))
    }

    /// Resolve an optional Effect span identifier to the native context retained by the tracing backend.
    fn native_context_for(&self, id: Option<&str>) -> Result<opentelemetry::Context, MemoryError> {
        let native = id
            .map(|id| self.tracing.with_native_text(id, span_otel_context))
            .transpose()?
            .flatten()
            .unwrap_or_else(|| self.context.native().clone());
        Ok(self.merge_baggage(native))
    }

    /// Select the native context associated with the currently entered tracing poll scope.
    fn context_for_guard(&self, tracing: &NativePollScope) -> opentelemetry::Context {
        let native = tracing
            .with_native(span_otel_context)
            .unwrap_or_else(|| self.context.native().clone());
        self.merge_baggage(native)
    }

    /// Merge the adapter’s retained baggage into the selected native tracing context.
    fn merge_baggage(&self, native: opentelemetry::Context) -> opentelemetry::Context {
        let selected = self.context.native().baggage();
        if selected.is_empty() {
            return native;
        }
        let inherited = native.baggage();
        let inherited = inherited.iter().map(|(key, (value, metadata))| {
            opentelemetry::baggage::KeyValueMetadata::new(
                key.clone(),
                value.clone(),
                metadata.clone(),
            )
        });
        let selected = selected.iter().map(|(key, (value, metadata))| {
            opentelemetry::baggage::KeyValueMetadata::new(
                key.clone(),
                value.clone(),
                metadata.clone(),
            )
        });
        native.with_baggage(inherited.chain(selected))
    }

    /// Respect an explicit detached/log bridge attachment without capturing an unrelated span.
    /// A captured core log context with another local ID still uses its own native map entry.
    fn enter_event(&self, trace: &TraceContext) -> Result<OtelPollScope, Defect> {
        catch_unwind(AssertUnwindSafe(|| {
            let tracing = self.tracing.enter_poll_scope(trace).map_err(Defect::from)?;
            Ok(self.attach_event_context(tracing, trace.span.is_none()))
        }))
        .unwrap_or_else(|panic| Err(Defect::from_panic(panic)))
    }

    /// Enter the prepared tracing poll scope and `OTel` context for a `PreparedLogEvent`.
    fn enter_prepared_event(&self, trace: &PreparedTraceContext) -> Result<OtelPollScope, Defect> {
        catch_unwind(AssertUnwindSafe(|| {
            let tracing = PreparedPollHook::enter(&self.tracing, Some(trace))?;
            Ok(self.attach_event_context(tracing, trace.span().is_none()))
        }))
        .unwrap_or_else(|panic| Err(Defect::from_panic(panic)))
    }

    /// Complete `OTel` context attachment for either ordinary or prepared event emission.
    fn attach_event_context(&self, tracing: NativePollScope, no_local_span: bool) -> OtelPollScope {
        let attached = is_bridge_attached();
        if attached && no_local_span {
            return OtelPollScope {
                bridge: None,
                context: None,
                tracing,
            };
        }
        let selected = self.context_for_guard(&tracing);
        if attached
            && opentelemetry::Context::current().span().span_context()
                == selected.span().span_context()
        {
            return OtelPollScope {
                bridge: None,
                context: None,
                tracing,
            };
        }
        let context = selected.attach();
        let bridge = BridgeGuard::enter(None);
        OtelPollScope {
            bridge: Some(bridge),
            context: Some(context),
            tracing,
        }
    }

    /// Enter the configured tracing dispatch and native context for one Effect poll.
    fn poll_scope(
        &self,
        trace: &TraceContext,
        pending_options: Option<PendingOptions>,
    ) -> Result<OtelPollScope, Defect> {
        catch_unwind(AssertUnwindSafe(|| {
            // Retain the same owner across SDK context extraction and attachment;
            // neither callback runs while the Effect registry lock is held.
            let tracing = self.tracing.enter_poll_scope(trace).map_err(Defect::from)?;
            let context = self.context_for_guard(&tracing).attach();
            let bridge = BridgeGuard::enter(pending_options);
            Ok(OtelPollScope {
                bridge: Some(bridge),
                context: Some(context),
                tracing,
            })
        }))
        .unwrap_or_else(|panic| Err(Defect::from_panic(panic)))
    }

    /// Enter the configured tracing dispatch and native context for a prepared Effect poll.
    fn poll_scope_prepared(
        &self,
        trace: Option<&PreparedTraceContext>,
        pending_options: Option<PendingOptions>,
    ) -> Result<PreparedOtelPollScope, Defect> {
        catch_unwind(AssertUnwindSafe(|| {
            let tracing = PreparedPollHook::enter(&self.tracing, trace)?;
            let context = self.context_for_guard(&tracing).attach();
            let bridge = BridgeGuard::enter(pending_options);
            Ok(PreparedOtelPollScope {
                _bridge: Some(bridge),
                _context: Some(context),
                _tracing: Some(tracing),
            })
        }))
        .unwrap_or_else(|panic| Err(Defect::from_panic(panic)))
    }

    /// Record instrumentation failure through the configured diagnostics sink.
    pub(crate) fn record_failure(&self, defect: Defect) {
        match &self.prepared_diagnostics {
            Some(diagnostics) => {
                let _ = diagnostics.record_defect(&defect);
            }
            None => self.diagnostics.record(defect),
        }
    }

    /// Isolate concise operation failures, including panics in user redaction.
    fn diagnose(&self, action: impl FnOnce() -> Result<(), NativeError>) {
        match catch_unwind(AssertUnwindSafe(action)) {
            Ok(Ok(())) => {}
            Ok(Err(error)) => self.record_failure(error.into_defect()),
            Err(panic) => self.record_failure(Defect::from_panic(panic)),
        }
    }

    /// Start one handle-addressed OpenTelemetry span tracked in regional `TracingStorage`
    /// with retained `SpanAdmission`, returning its local [`SpanId`] and distributed [`OtelContext`].
    ///
    /// # Errors
    /// Returns provider closure, regional slot refusal, invalid parent attachment, or native defects.
    pub fn start_span(
        &self,
        name: &str,
        kind: &opentelemetry::trace::SpanKind,
        parent: Option<&OtelContext>,
        level: tracing::Level,
    ) -> Result<(SpanId, OtelContext), NativeError> {
        let scoped_tracing = self
            .tracing
            .try_clone()
            .map_err(NativeError::Memory)?
            .with_span_level(level);
        let info = SpanStart {
            name: Arc::from(name),
            parent: None,
            annotations: effect::SharedAnnotations::default(),
            time: std::time::Duration::ZERO,
        };
        let captured = std::cell::RefCell::new(None);
        let span_id = scoped_tracing
            .start_retained_span(
                &info,
                || {
                    self.providers
                        .admit()
                        .map(Some)
                        .map_err(NativeError::into_defect)
                },
                |span, start_info| {
                    self.attach_span_fields(span, &start_info.name, kind, parent, None)?;
                    let otel_ctx = OtelContext::from_native(&span.context());
                    if otel_ctx.span_context().is_valid()
                        && let Some(sink) = self.active_filter_sink()
                    {
                        activate_span_sink_meta(span, &otel_ctx, sink);
                    }
                    *captured.borrow_mut() = Some(otel_ctx);
                    Ok(())
                },
            )
            .map_err(defect_to_native_error)?
            .ok_or(NativeError::NoActiveSpan)?;
        let ctx = captured.into_inner().ok_or(NativeError::NoActiveSpan)?;
        if !ctx.span_context().is_valid() {
            let _ = self.end_span(span_id, SpanOutcome::Failed);
            return Err(NativeError::NoActiveSpan);
        }
        Ok((span_id, ctx))
    }

    /// Attach one redacted typed attribute to a live span tracked by this backend.
    ///
    /// # Errors
    /// Returns provider closure, missing span, redaction failure, or memory refusal.
    pub fn set_span_attribute(&self, id: &SpanId, value: &KeyValue) -> Result<(), NativeError> {
        let trace = TraceContext {
            span: Some(id.clone()),
            annotations: effect::SharedAnnotations::default(),
        };
        emit_attribute(self, &trace, value)
    }

    /// Record one named event with redacted attributes on a live span tracked by this backend.
    ///
    /// # Errors
    /// Returns provider closure, missing span, redaction failure, or memory refusal.
    pub fn add_span_event(
        &self,
        id: &SpanId,
        name: &str,
        attributes: &[KeyValue],
    ) -> Result<(), NativeError> {
        let trace = TraceContext {
            span: Some(id.clone()),
            annotations: effect::SharedAnnotations::default(),
        };
        emit_event(self, &trace, name, attributes)
    }

    /// Set an explicit redacted OpenTelemetry status on a live span tracked by this backend.
    ///
    /// # Errors
    /// Returns provider closure, missing span, redaction failure, or memory refusal.
    pub fn set_span_status(
        &self,
        id: &SpanId,
        status: &opentelemetry::trace::Status,
    ) -> Result<(), NativeError> {
        let trace = TraceContext {
            span: Some(id.clone()),
            annotations: effect::SharedAnnotations::default(),
        };
        emit_status(self, &trace, status)
    }

    /// Attach a distributed [`opentelemetry::trace::Link`] to a live span tracked by this backend.
    ///
    /// # Errors
    /// Returns provider closure, missing span, redaction failure, or memory refusal.
    pub fn add_span_link(
        &self,
        id: &SpanId,
        link: &opentelemetry::trace::Link,
    ) -> Result<(), NativeError> {
        let trace = TraceContext {
            span: Some(id.clone()),
            annotations: effect::SharedAnnotations::default(),
        };
        emit_link(self, &trace, link)
    }

    /// Finish and retire a live handle-addressed span tracked by this backend, exporting its
    /// completed `SpanData` while its retained `SpanAdmission` permit remains live.
    ///
    /// # Errors
    /// Returns any underlying memory or native finish error.
    pub fn end_span(&self, id: SpanId, outcome: SpanOutcome) -> Result<(), NativeError> {
        let info = SpanFinish {
            id,
            outcome,
            cleanup_failed: false,
            time: std::time::Duration::ZERO,
        };
        self.tracing
            .finish_retained_span(&info, make_finish_otel_span())
            .map_err(defect_to_native_error)
    }

    /// Emit one structured, trace-correlated log event directly from borrowed fields without
    /// allocating intermediate `Vec`, `Arc`, or `String` buffers on the hot path.
    ///
    /// Executes the lock-free [`Self::allows`] fast-path first (~1 ns, zero allocations when
    /// disabled), resolves trace/span identifiers on the stack, writes directly into the active
    /// [`FilterLogSink`], and only constructs an OpenTelemetry SDK `LogRecord` when provider
    /// admission succeeds and `logger.event_enabled(...)` is true.
    pub fn emit_structured_log_borrowed(
        &self,
        level: tracing::Level,
        target: &str,
        event: &str,
        fields: &[(&str, SinkFieldValue<'_>)],
        ctx: Option<&OtelContext>,
    ) {
        if !self.allows(target, level) {
            return;
        }
        let ids = self.active_trace_ids(ctx);
        let hex = StackHexIds::from_ids(ids);
        let sink = self.active_filter_sink();
        if let Some(sink) = sink {
            let rec = SinkEventRecord {
                level,
                target,
                event,
                message: "",
                ctx: hex.as_sink_context("", ""),
                fields,
            };
            sink.record_structured_event(&rec);
        }
        let Ok(_permit) = self.providers.admit() else {
            return;
        };
        let log_meta = StructuredLogMeta {
            level,
            target,
            event_name: event,
            message: "",
        };
        if let Some(sink) = sink {
            self.emit_sdk_log_record_with_fields(&log_meta, ids, hex.parent_span_id_str(), |emit| {
                for &(key, val) in fields {
                    if !key.is_empty() && !sink.is_redacted(key) {
                        emit(key, val);
                    }
                }
            });
            return;
        }
        // Fail-closed redaction when no `FilterLogSink` is attached: route through
        // `self.prepared` / `self.redaction` so public callers never leak raw sensitive fields.
        let mut raw_kvs = Vec::with_capacity(fields.len());
        for &(key, val) in fields {
            if !key.is_empty() {
                raw_kvs.push(KeyValue::new(
                    key.to_owned(),
                    match val {
                        SinkFieldValue::Str(s) => opentelemetry::Value::String(s.to_owned().into()),
                        SinkFieldValue::I64(v) => opentelemetry::Value::I64(v),
                        SinkFieldValue::U64(v) => {
                            opentelemetry::Value::I64(i64::try_from(v).unwrap_or(i64::MAX))
                        }
                        SinkFieldValue::F64(v) => opentelemetry::Value::F64(v),
                        SinkFieldValue::Bool(v) => opentelemetry::Value::Bool(v),
                    },
                ));
            }
        }
        let mut redacted = StoredAttrs::<SINK_ATTR_ARENA_BYTES, MAX_SINK_ATTRS>::new();
        if self
            .redact_attrs_into_stack(event, &raw_kvs, &mut redacted)
            .is_err()
        {
            return;
        }
        let mut buf = [("", SinkFieldValue::Bool(false)); MAX_SINK_ATTRS];
        let count = redacted.collect(&mut buf);
        let safe_fields = buf.get(..count).unwrap_or(&[]);
        self.emit_sdk_log_record_with_fields(&log_meta, ids, hex.parent_span_id_str(), |emit| {
            for &(key, val) in safe_fields {
                emit(key, val);
            }
        });
    }

    /// Emit one structured, redacted, trace-correlated log event without heap `String`
    /// allocations for trace/span IDs.
    ///
    /// Fast-rejects via [`Self::allows`] before acquiring provider admission or running redaction.
    ///
    /// # Errors
    /// Returns provider closure, prepared staging refusal, or attribute redaction failure.
    pub fn emit_structured_log_prepared(
        &self,
        level: tracing::Level,
        target: &str,
        event_name: &str,
        attrs: &[KeyValue],
        context: Option<&OtelContext>,
    ) -> Result<(), NativeError> {
        if !self.allows(target, level) {
            return Ok(());
        }
        let _permit = self.providers.admit()?;
        let ids = self.active_trace_ids(context);
        let hex = StackHexIds::from_ids(ids);
        let mut staged = StoredAttrs::<SINK_ATTR_ARENA_BYTES, MAX_SINK_ATTRS>::new();
        self.redact_attrs_into_stack(event_name, attrs, &mut staged)?;
        let log_meta = StructuredLogMeta {
            level,
            target,
            event_name,
            message: "",
        };
        if let Some(sink) = self.active_filter_sink() {
            let mut fields_buf = [("", SinkFieldValue::Bool(false)); MAX_SINK_ATTRS];
            let count = staged.collect(&mut fields_buf);
            let fields = fields_buf.get(..count).unwrap_or(&[]);
            let rec = SinkEventRecord {
                level,
                target,
                event: event_name,
                message: "",
                ctx: hex.as_sink_context("", ""),
                fields,
            };
            sink.record_structured_event(&rec);
        }
        self.emit_sdk_log_record(&log_meta, ids, hex.parent_span_id_str(), &staged);
        Ok(())
    }

    /// Emit one redacted, optionally trace-correlated structured log record through this
    /// backend's `"effect::log"` dispatch with explicit `effect.target`, `effect.trace_id`,
    /// `effect.span_id`, and `effect.parent_span_id` formatted in stack hex buffers.
    ///
    /// # Errors
    /// Returns provider closure or message redaction failure.
    pub fn emit_correlated_log(
        &self,
        level: tracing::Level,
        target: &str,
        message: &str,
        context: Option<&OtelContext>,
    ) -> Result<(), NativeError> {
        self.emit_correlated_log_with_fields(level, target, message, &[], context)
    }

    /// Emit one redacted, optionally trace-correlated structured log record carrying typed
    /// attributes, formatting `(trace_id, span_id, parent_span_id)` strictly in stack hex buffers.
    ///
    /// # Errors
    /// Returns provider closure, prepared staging refusal, or message/attribute redaction failure.
    pub fn emit_correlated_log_with_fields(
        &self,
        level: tracing::Level,
        target: &str,
        message: &str,
        fields: &[KeyValue],
        context: Option<&OtelContext>,
    ) -> Result<(), NativeError> {
        if !self.allows(target, level) {
            return Ok(());
        }
        let _permit = self.providers.admit()?;
        let redacted = (self.redaction.message)(message).map_err(NativeError::Native)?;
        let ids = self.active_trace_ids(context);
        let hex = StackHexIds::from_ids(ids);
        let mut staged = StoredAttrs::<SINK_ATTR_ARENA_BYTES, MAX_SINK_ATTRS>::new();
        if !fields.is_empty() {
            self.redact_attrs_into_stack("", fields, &mut staged)?;
        }
        let log_meta = StructuredLogMeta {
            level,
            target,
            event_name: "",
            message: &redacted,
        };
        if let Some(sink) = self.active_filter_sink() {
            let mut fields_buf = [("", SinkFieldValue::Bool(false)); MAX_SINK_ATTRS];
            let count = staged.collect(&mut fields_buf);
            let slice = fields_buf.get(..count).unwrap_or(&[]);
            let rec = SinkEventRecord {
                level,
                target,
                event: "",
                message: &redacted,
                ctx: hex.as_sink_context("", ""),
                fields: slice,
            };
            sink.record_structured_event(&rec);
            self.emit_sdk_log_record(&log_meta, ids, hex.parent_span_id_str(), &staged);
            return Ok(());
        }
        if !fields.is_empty() {
            self.emit_sdk_log_record(&log_meta, ids, hex.parent_span_id_str(), &staged);
            return Ok(());
        }
        let _ctx_guard = context.map(|ctx| ctx.native().clone().attach());
        emit_correlated_tracing_event(
            self.tracing.dispatch(),
            level,
            target,
            &hex,
            &redacted,
        );
        Ok(())
    }

    /// Redact `attrs` via prepared regional staging or ordinary redaction into a stack attribute table.
    fn redact_attrs_into_stack(
        &self,
        name: &str,
        attrs: &[KeyValue],
        out: &mut StoredAttrs<SINK_ATTR_ARENA_BYTES, MAX_SINK_ATTRS>,
    ) -> Result<(), NativeError> {
        if attrs.is_empty() {
            return Ok(());
        }
        if let Some(prepared) = &self.prepared {
            let record = prepared.value().stage(name, attrs, &[])?;
            let (_, mut groups) = record.parts()?;
            let group = groups.next()?;
            group.for_each(|kv| out.upsert_kv(&kv))?;
            return Ok(());
        }
        for kv in (self.redaction.attributes)(attrs).map_err(NativeError::Native)? {
            out.upsert_kv(&kv);
        }
        Ok(())
    }

    /// Emit one typed `SdkLogRecord` directly to `self.providers.logger()` without re-entering
    /// `FilterSinkLayer`.
    fn emit_sdk_log_record(
        &self,
        meta: &StructuredLogMeta<'_>,
        ids: Option<(u64, u64, u64, u64, u8)>,
        parent_hex: &str,
        attrs: &StoredAttrs<SINK_ATTR_ARENA_BYTES, MAX_SINK_ATTRS>,
    ) {
        self.emit_sdk_log_record_with_fields(meta, ids, parent_hex, |emit| {
            attrs.for_each_field(emit);
        });
    }

    /// Emit one typed `SdkLogRecord` directly to `self.providers.logger()` only when
    /// `logger.event_enabled(...)` permits emission.
    fn emit_sdk_log_record_with_fields(
        &self,
        meta: &StructuredLogMeta<'_>,
        ids: Option<(u64, u64, u64, u64, u8)>,
        parent_hex: &str,
        visit_fields: impl FnOnce(&mut dyn FnMut(&str, SinkFieldValue<'_>)),
    ) {
        let severity = tracing_level_to_severity(meta.level);
        let logger = self.providers.logger().logger("effect::log");
        let ev_opt = (!meta.event_name.is_empty()).then_some(meta.event_name);
        if !logger.event_enabled(severity, meta.target, ev_opt) {
            return;
        }
        let mut record = logger.create_log_record();
        record.set_severity_number(severity);
        record.set_severity_text(meta.level.as_str());
        record.set_target(Cow::Owned(meta.target.to_owned()));
        if !meta.message.is_empty() {
            record.set_body(AnyValue::from(meta.message.to_owned()));
        } else if !meta.event_name.is_empty() {
            record.set_body(AnyValue::from(meta.event_name.to_owned()));
        }
        if let Some((hi, lo, sid, _, flags)) = ids {
            let tb = ((u128::from(hi) << 64) | u128::from(lo)).to_be_bytes();
            record.set_trace_context(
                opentelemetry::trace::TraceId::from_bytes(tb),
                opentelemetry::trace::SpanId::from_bytes(sid.to_be_bytes()),
                Some(opentelemetry::trace::TraceFlags::new(flags)),
            );
        }
        if !meta.target.is_empty() {
            record.add_attribute("effect.target", AnyValue::from(meta.target.to_owned()));
        }
        if !meta.event_name.is_empty() {
            record.add_attribute("effect.event", AnyValue::from(meta.event_name.to_owned()));
        }
        if !parent_hex.is_empty() {
            record.add_attribute(
                "effect.parent_span_id",
                AnyValue::from(parent_hex.to_owned()),
            );
        }
        visit_fields(&mut |key, val| {
            let any = match val {
                SinkFieldValue::Str(s) => AnyValue::from(s.to_owned()),
                SinkFieldValue::I64(n) => AnyValue::from(n),
                SinkFieldValue::U64(n) => i64::try_from(n)
                    .map_or_else(|_| AnyValue::from(n.to_string()), AnyValue::from),
                SinkFieldValue::F64(f) => AnyValue::from(f),
                SinkFieldValue::Bool(b) => AnyValue::from(b),
            };
            record.add_attribute(key.to_owned(), any);
        });
        logger.emit(record);
    }
}

/// Borrowed metadata describing a structured log record emitted directly to the `OTel` SDK logger.
struct StructuredLogMeta<'a> {
    level: tracing::Level,
    target: &'a str,
    event_name: &'a str,
    message: &'a str,
}

macro_rules! define_correlated_emitter {
    ($fn_name:ident, $lvl:expr) => {
        fn $fn_name(target: &str, hex: &StackHexIds, message: &str) {
            event!(
                target: "effect::log",
                $lvl,
                effect.target = target,
                effect.trace_id = hex.trace_id_opt(),
                effect.span_id = hex.span_id_opt(),
                effect.parent_span_id = hex.parent_span_id_opt(),
                message = %message,
            );
        }
    };
}
define_correlated_emitter!(emit_correlated_trace, tracing::Level::TRACE);
define_correlated_emitter!(emit_correlated_debug, tracing::Level::DEBUG);
define_correlated_emitter!(emit_correlated_info, tracing::Level::INFO);
define_correlated_emitter!(emit_correlated_warn, tracing::Level::WARN);
define_correlated_emitter!(emit_correlated_error, tracing::Level::ERROR);

/// Emit a correlated `"effect::log"` tracing event with stack-hex IDs when no `FilterLogSink` is attached.
fn emit_correlated_tracing_event(
    dispatch: &tracing::Dispatch,
    level: tracing::Level,
    target: &str,
    hex: &StackHexIds,
    message: &str,
) {
    tracing::dispatcher::with_default(dispatch, || match level {
        tracing::Level::TRACE => emit_correlated_trace(target, hex, message),
        tracing::Level::DEBUG => emit_correlated_debug(target, hex, message),
        tracing::Level::INFO => emit_correlated_info(target, hex, message),
        tracing::Level::WARN => emit_correlated_warn(target, hex, message),
        tracing::Level::ERROR => emit_correlated_error(target, hex, message),
    });
}

/// Map a [`Defect`] preserving any embedded [`MemoryError`] back to [`NativeError`].
fn defect_to_native_error(defect: Defect) -> NativeError {
    defect
        .memory_error()
        .map_or(NativeError::Native(defect), NativeError::Memory)
}

/// Map `tracing::Level` into OpenTelemetry `Severity`.
const fn tracing_level_to_severity(level: tracing::Level) -> Severity {
    match level {
        tracing::Level::TRACE => Severity::Trace,
        tracing::Level::DEBUG => Severity::Debug,
        tracing::Level::INFO => Severity::Info,
        tracing::Level::WARN => Severity::Warn,
        tracing::Level::ERROR => Severity::Error,
    }
}

/// Map `effect::LogLevel` into `tracing::Level`.
const fn log_level_to_tracing_level(level: LogLevel) -> tracing::Level {
    match level {
        LogLevel::Debug => tracing::Level::DEBUG,
        LogLevel::Info => tracing::Level::INFO,
        LogLevel::Warn => tracing::Level::WARN,
        LogLevel::Error => tracing::Level::ERROR,
    }
}

/// Lowercase ASCII hex character for a 4-bit nibble.
const fn hex_nibble(nibble: u8) -> u8 {
    match nibble & 0x0f {
        0 => b'0',
        1 => b'1',
        2 => b'2',
        3 => b'3',
        4 => b'4',
        5 => b'5',
        6 => b'6',
        7 => b'7',
        8 => b'8',
        9 => b'9',
        10 => b'a',
        11 => b'b',
        12 => b'c',
        13 => b'd',
        14 => b'e',
        _ => b'f',
    }
}

/// Format a 64-bit span identifier into 16 lowercase ASCII hex bytes on the stack (zero alloc).
#[must_use]
const fn fmt_hex_u64(value: u64) -> [u8; 16] {
    let b = value.to_be_bytes();
    [
        hex_nibble(b[0] >> 4),
        hex_nibble(b[0]),
        hex_nibble(b[1] >> 4),
        hex_nibble(b[1]),
        hex_nibble(b[2] >> 4),
        hex_nibble(b[2]),
        hex_nibble(b[3] >> 4),
        hex_nibble(b[3]),
        hex_nibble(b[4] >> 4),
        hex_nibble(b[4]),
        hex_nibble(b[5] >> 4),
        hex_nibble(b[5]),
        hex_nibble(b[6] >> 4),
        hex_nibble(b[6]),
        hex_nibble(b[7] >> 4),
        hex_nibble(b[7]),
    ]
}

/// Format a 128-bit trace identifier into 32 lowercase ASCII hex bytes on the stack (zero alloc).
#[must_use]
const fn fmt_hex_u128(value: u128) -> [u8; 32] {
    let b = value.to_be_bytes();
    [
        hex_nibble(b[0] >> 4),
        hex_nibble(b[0]),
        hex_nibble(b[1] >> 4),
        hex_nibble(b[1]),
        hex_nibble(b[2] >> 4),
        hex_nibble(b[2]),
        hex_nibble(b[3] >> 4),
        hex_nibble(b[3]),
        hex_nibble(b[4] >> 4),
        hex_nibble(b[4]),
        hex_nibble(b[5] >> 4),
        hex_nibble(b[5]),
        hex_nibble(b[6] >> 4),
        hex_nibble(b[6]),
        hex_nibble(b[7] >> 4),
        hex_nibble(b[7]),
        hex_nibble(b[8] >> 4),
        hex_nibble(b[8]),
        hex_nibble(b[9] >> 4),
        hex_nibble(b[9]),
        hex_nibble(b[10] >> 4),
        hex_nibble(b[10]),
        hex_nibble(b[11] >> 4),
        hex_nibble(b[11]),
        hex_nibble(b[12] >> 4),
        hex_nibble(b[12]),
        hex_nibble(b[13] >> 4),
        hex_nibble(b[13]),
        hex_nibble(b[14] >> 4),
        hex_nibble(b[14]),
        hex_nibble(b[15] >> 4),
        hex_nibble(b[15]),
    ]
}

/// Format `(hi, lo)` 64-bit trace ID halves into 32 lowercase ASCII hex bytes on the stack.
#[must_use]
const fn fmt_hex_u64_pair(hi: u64, lo: u64) -> [u8; 32] {
    fmt_hex_u128(((hi as u128) << 64) | (lo as u128))
}

/// Bitmask flags for [`StackHexIds`] presence tracking.
const HEX_HAS_TRACE: u8 = 1;
const HEX_HAS_SPAN: u8 = 2;
const HEX_HAS_PARENT: u8 = 4;

/// Stack-allocated formatted W3C trace, span, and parent span IDs (zero heap allocation).
#[derive(Clone, Copy)]
struct StackHexIds {
    trace_id: [u8; 32],
    span_id: [u8; 16],
    parent_span_id: [u8; 16],
    flags: u8,
}

impl StackHexIds {
    const fn empty() -> Self {
        Self {
            trace_id: [0; 32],
            span_id: [0; 16],
            parent_span_id: [0; 16],
            flags: 0,
        }
    }

    const fn from_ids(ids: Option<(u64, u64, u64, u64, u8)>) -> Self {
        match ids {
            Some((hi, lo, sid, parent_sid, _)) => {
                let mut flags = HEX_HAS_TRACE;
                if sid != 0 {
                    flags |= HEX_HAS_SPAN;
                }
                if parent_sid != 0 {
                    flags |= HEX_HAS_PARENT;
                }
                Self {
                    trace_id: fmt_hex_u64_pair(hi, lo),
                    span_id: fmt_hex_u64(sid),
                    parent_span_id: fmt_hex_u64(parent_sid),
                    flags,
                }
            }
            None => Self::empty(),
        }
    }

    fn from_otel_context(context: &opentelemetry::Context) -> Self {
        let span_ref = context.span();
        let sc = span_ref.span_context();
        if !sc.is_valid() {
            return Self::empty();
        }
        let trace_val = u128::from_be_bytes(sc.trace_id().to_bytes());
        let span_val = u64::from_be_bytes(sc.span_id().to_bytes());
        let parent_val = attached_parent_span_id(context).unwrap_or(0);
        let mut flags = HEX_HAS_TRACE | HEX_HAS_SPAN;
        if parent_val != 0 {
            flags |= HEX_HAS_PARENT;
        }
        Self {
            trace_id: fmt_hex_u128(trace_val),
            span_id: fmt_hex_u64(span_val),
            parent_span_id: fmt_hex_u64(parent_val),
            flags,
        }
    }

    fn trace_id_str(&self) -> &str {
        if (self.flags & HEX_HAS_TRACE) != 0 {
            core::str::from_utf8(&self.trace_id).unwrap_or("")
        } else {
            ""
        }
    }

    fn span_id_str(&self) -> &str {
        if (self.flags & HEX_HAS_SPAN) != 0 {
            core::str::from_utf8(&self.span_id).unwrap_or("")
        } else {
            ""
        }
    }

    fn parent_span_id_str(&self) -> &str {
        if (self.flags & HEX_HAS_PARENT) != 0 {
            core::str::from_utf8(&self.parent_span_id).unwrap_or("")
        } else {
            ""
        }
    }

    fn trace_id_opt(&self) -> Option<&str> {
        let s = self.trace_id_str();
        (!s.is_empty()).then_some(s)
    }

    fn span_id_opt(&self) -> Option<&str> {
        let s = self.span_id_str();
        (!s.is_empty()).then_some(s)
    }

    fn parent_span_id_opt(&self) -> Option<&str> {
        let s = self.parent_span_id_str();
        (!s.is_empty()).then_some(s)
    }

    fn as_sink_context<'a>(&'a self, kind: &'a str, span_name: &'a str) -> SinkTraceContext<'a> {
        SinkTraceContext {
            trace_id: self.trace_id_str(),
            span_id: self.span_id_str(),
            parent_span_id: self.parent_span_id_str(),
            kind,
            span_name,
        }
    }
}

/// Fixed-capacity UTF-8 stack string (zero heap allocation, char-boundary safe truncation).
#[derive(Clone, Copy)]
struct InlineStr<const N: usize> {
    buf: [u8; N],
    len: usize,
}

impl<const N: usize> InlineStr<N> {
    const fn new() -> Self {
        Self {
            buf: [0; N],
            len: 0,
        }
    }

    const fn clear(&mut self) {
        self.len = 0;
    }

    fn set(&mut self, value: &str) {
        self.clear();
        self.push_str(value);
    }

    fn push_str(&mut self, value: &str) {
        let avail = N.saturating_sub(self.len);
        if avail == 0 || value.is_empty() {
            return;
        }
        let mut end = value.len().min(avail);
        while end > 0 && !value.is_char_boundary(end) {
            end -= 1;
        }
        let target_end = self.len.saturating_add(end);
        if let (Some(dst), Some(src)) = (
            self.buf.get_mut(self.len..target_end),
            value.as_bytes().get(..end),
        ) {
            dst.copy_from_slice(src);
            self.len = target_end;
        }
    }

    fn as_str(&self) -> &str {
        core::str::from_utf8(self.buf.get(..self.len).unwrap_or(&[])).unwrap_or("")
    }

    fn slice(&self, start: usize, len: usize) -> &str {
        let end = start.saturating_add(len);
        core::str::from_utf8(self.buf.get(start..end).unwrap_or(&[])).unwrap_or("")
    }

    const fn is_empty(&self) -> bool {
        self.len == 0
    }
}

impl<const N: usize> core::fmt::Write for InlineStr<N> {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        self.push_str(s);
        Ok(())
    }
}

/// Byte span inside an [`InlineStr`] arena.
#[derive(Clone, Copy)]
struct ArenaSlice {
    start: u16,
    len: u16,
}

/// Typed field value stored inline inside [`StoredAttrs`].
#[derive(Clone, Copy)]
enum StoredVal {
    Str(ArenaSlice),
    I64(i64),
    U64(u64),
    F64(f64),
    Bool(bool),
}

/// Single key/value slot inside [`StoredAttrs`].
#[derive(Clone, Copy)]
struct StoredEntry {
    key: ArenaSlice,
    val: StoredVal,
}

/// Maximum attributes staged in a structured log or span event on the stack.
const MAX_SINK_ATTRS: usize = 32;
/// Inline UTF-8 arena size for structured log attributes.
const SINK_ATTR_ARENA_BYTES: usize = 2048;
/// Maximum attributes retained per span in [`SpanSinkMeta`].
const SPAN_META_MAX_ATTRS: usize = 16;
/// Inline UTF-8 arena size retained per span in [`SpanSinkMeta`].
const SPAN_META_ARENA_BYTES: usize = 512;

/// Fixed-capacity stack-friendly typed attribute store (zero heap allocations).
#[derive(Clone, Copy)]
struct StoredAttrs<const ARENA: usize, const MAX: usize> {
    arena: InlineStr<ARENA>,
    entries: [Option<StoredEntry>; MAX],
    len: usize,
}

impl<const ARENA: usize, const MAX: usize> StoredAttrs<ARENA, MAX> {
    const fn new() -> Self {
        Self {
            arena: InlineStr::new(),
            entries: [None; MAX],
            len: 0,
        }
    }

    const fn is_empty(&self) -> bool {
        self.len == 0
    }

    fn alloc_str(&mut self, text: &str) -> Option<ArenaSlice> {
        let start = self.arena.len;
        self.arena.push_str(text);
        let written = self.arena.len.saturating_sub(start);
        let start_u16 = u16::try_from(start).ok()?;
        let len_u16 = u16::try_from(written).ok()?;
        Some(ArenaSlice {
            start: start_u16,
            len: len_u16,
        })
    }

    fn alloc_debug(&mut self, value: &dyn core::fmt::Debug) -> Option<ArenaSlice> {
        let start = self.arena.len;
        let _ = write!(self.arena, "{value:?}");
        let written = self.arena.len.saturating_sub(start);
        let start_u16 = u16::try_from(start).ok()?;
        let len_u16 = u16::try_from(written).ok()?;
        Some(ArenaSlice {
            start: start_u16,
            len: len_u16,
        })
    }

    fn upsert_val(&mut self, key: &str, val: StoredVal) {
        if key.is_empty() {
            return;
        }
        for idx in 0..self.len {
            if let Some(entry) = self.entries.get(idx).copied().flatten()
                && self
                    .arena
                    .slice(usize::from(entry.key.start), usize::from(entry.key.len))
                    == key
            {
                if let Some(slot) = self.entries.get_mut(idx) {
                    *slot = Some(StoredEntry {
                        key: entry.key,
                        val,
                    });
                }
                return;
            }
        }
        if self.len >= MAX {
            return;
        }
        let Some(key_slice) = self.alloc_str(key) else {
            return;
        };
        if let Some(slot) = self.entries.get_mut(self.len) {
            *slot = Some(StoredEntry {
                key: key_slice,
                val,
            });
            self.len += 1;
        }
    }

    fn upsert_str(&mut self, key: &str, value: &str) {
        if let Some(val_slice) = self.alloc_str(value) {
            self.upsert_val(key, StoredVal::Str(val_slice));
        }
    }

    fn upsert_debug(&mut self, key: &str, value: &dyn core::fmt::Debug) {
        if let Some(val_slice) = self.alloc_debug(value) {
            self.upsert_val(key, StoredVal::Str(val_slice));
        }
    }

    fn upsert_kv(&mut self, kv: &KeyValue) {
        let key = kv.key.as_str();
        match &kv.value {
            Value::Bool(b) => self.upsert_val(key, StoredVal::Bool(*b)),
            Value::I64(n) => self.upsert_val(key, StoredVal::I64(*n)),
            Value::F64(f) => self.upsert_val(key, StoredVal::F64(*f)),
            Value::String(s) => self.upsert_str(key, s.as_str()),
            Value::Array(arr) => self.upsert_debug(key, arr),
            other => self.upsert_debug(key, other),
        }
    }

    fn for_each_field<'a>(&'a self, mut emit: impl FnMut(&'a str, SinkFieldValue<'a>)) {
        for idx in 0..self.len {
            let Some(entry) = self.entries.get(idx).copied().flatten() else {
                continue;
            };
            let key = self
                .arena
                .slice(usize::from(entry.key.start), usize::from(entry.key.len));
            let typed = match entry.val {
                StoredVal::Str(r) => {
                    SinkFieldValue::Str(self.arena.slice(usize::from(r.start), usize::from(r.len)))
                }
                StoredVal::I64(n) => SinkFieldValue::I64(n),
                StoredVal::U64(n) => SinkFieldValue::U64(n),
                StoredVal::F64(f) => SinkFieldValue::F64(f),
                StoredVal::Bool(b) => SinkFieldValue::Bool(b),
            };
            emit(key, typed);
        }
    }

    fn collect<'a>(&'a self, out: &mut [(&'a str, SinkFieldValue<'a>)]) -> usize {
        let mut count = 0_usize;
        self.for_each_field(|key, val| {
            if let Some(dst) = out.get_mut(count) {
                *dst = (key, val);
                count += 1;
            }
        });
        count
    }
}

/// Bitflag indicating `SpanSinkMeta` has emitted its `span.open` waterfall record.
const META_OPEN_EMITTED: u8 = 1;

/// Lightweight stack-friendly per-span metadata retained in `tracing_subscriber::Registry`
/// span extensions for zero-allocation `OTel` context correlation and span waterfall capture.
#[derive(Clone)]
struct SpanSinkMeta {
    started: Instant,
    level: tracing::Level,
    target: InlineStr<128>,
    name: InlineStr<128>,
    kind: InlineStr<16>,
    status: InlineStr<16>,
    ids: StackHexIds,
    state_flags: u8,
    parent_tracing_id: Option<tracing::span::Id>,
    attrs: StoredAttrs<SPAN_META_ARENA_BYTES, SPAN_META_MAX_ATTRS>,
}

impl SpanSinkMeta {
    fn new(level: tracing::Level, target: &str, name: &str) -> Self {
        let mut target_buf = InlineStr::new();
        target_buf.set(target);
        let mut name_buf = InlineStr::new();
        name_buf.set(name);
        Self {
            started: Instant::now(),
            level,
            target: target_buf,
            name: name_buf,
            kind: InlineStr::new(),
            status: InlineStr::new(),
            ids: StackHexIds::empty(),
            state_flags: 0,
            parent_tracing_id: None,
            attrs: StoredAttrs::new(),
        }
    }

    const fn is_open_emitted(&self) -> bool {
        (self.state_flags & META_OPEN_EMITTED) != 0
    }

    const fn mark_open_emitted(&mut self) {
        self.state_flags |= META_OPEN_EMITTED;
    }

    const fn has_span_id(&self) -> bool {
        (self.ids.flags & HEX_HAS_SPAN) != 0
    }

    const fn has_parent_span_id(&self) -> bool {
        (self.ids.flags & HEX_HAS_PARENT) != 0
    }

    fn target_str(&self) -> &str {
        self.target.as_str()
    }

    fn name_str(&self) -> &str {
        self.name.as_str()
    }

    fn kind_str(&self) -> &str {
        self.kind.as_str()
    }

    fn status_str(&self) -> &str {
        self.status.as_str()
    }

    fn apply_otel_status_str(&mut self, raw: &str) {
        let trimmed = raw.trim_matches('"');
        if trimmed.eq_ignore_ascii_case("ok") {
            self.status.set("ok");
        } else if trimmed.eq_ignore_ascii_case("error") {
            self.status.set("error");
        } else if trimmed.eq_ignore_ascii_case("unset") {
            self.status.clear();
        }
    }

    fn apply_effect_outcome_str(&mut self, raw: &str) {
        let trimmed = raw.trim_matches('"');
        if trimmed.eq_ignore_ascii_case("succeeded") {
            if self.status.is_empty() {
                self.status.set("ok");
            }
        } else if trimmed.eq_ignore_ascii_case("interrupted")
            || trimmed.eq_ignore_ascii_case("abandoned")
        {
            self.status.set("cancelled");
        } else if trimmed.eq_ignore_ascii_case("failed")
            || trimmed.eq_ignore_ascii_case("defected")
        {
            self.status.set("error");
        }
    }

    const fn snapshot_correlation(&self) -> SpanCorrelationSnapshot {
        SpanCorrelationSnapshot {
            ids: self.ids,
            kind: self.kind,
            name: self.name,
        }
    }
}

/// Compact `Copy` snapshot copied out of `SpanSinkMeta` before releasing registry locks.
#[derive(Clone, Copy)]
struct SpanCorrelationSnapshot {
    ids: StackHexIds,
    kind: InlineStr<16>,
    name: InlineStr<128>,
}

impl SpanCorrelationSnapshot {
    fn as_sink_context(&self) -> SinkTraceContext<'_> {
        self.ids
            .as_sink_context(self.kind.as_str(), self.name.as_str())
    }
}

/// Visitor extracting span attributes into [`SpanSinkMeta`] (and optionally a per-record delta).
struct SpanMetaVisitor<'a> {
    meta: &'a mut SpanSinkMeta,
    delta: Option<&'a mut StoredAttrs<SPAN_META_ARENA_BYTES, SPAN_META_MAX_ATTRS>>,
}

impl SpanMetaVisitor<'_> {
    fn record_delta_val(&mut self, key: &str, val: StoredVal, str_val: Option<&str>) {
        if let Some(delta) = self.delta.as_deref_mut() {
            if let Some(s) = str_val {
                delta.upsert_str(key, s);
            } else {
                delta.upsert_val(key, val);
            }
        }
    }
}

/// Return whether a tracing span field is internal Effect plumbing omitted from user attributes.
fn is_internal_span_plumbing_field(name: &str) -> bool {
    matches!(
        name,
        "annotations" | "started" | "finished" | "otel.name" | "otel.kind" | "name" | "outcome"
    )
}

impl tracing::field::Visit for SpanMetaVisitor<'_> {
    fn record_f64(&mut self, field: &tracing::field::Field, value: f64) {
        let name = field.name();
        if !is_internal_span_plumbing_field(name) {
            self.meta.attrs.upsert_val(name, StoredVal::F64(value));
            self.record_delta_val(name, StoredVal::F64(value), None);
        }
    }

    fn record_i64(&mut self, field: &tracing::field::Field, value: i64) {
        let name = field.name();
        if !is_internal_span_plumbing_field(name) {
            self.meta.attrs.upsert_val(name, StoredVal::I64(value));
            self.record_delta_val(name, StoredVal::I64(value), None);
        }
    }

    fn record_u64(&mut self, field: &tracing::field::Field, value: u64) {
        let name = field.name();
        if !is_internal_span_plumbing_field(name) {
            self.meta.attrs.upsert_val(name, StoredVal::U64(value));
            self.record_delta_val(name, StoredVal::U64(value), None);
        }
    }

    fn record_bool(&mut self, field: &tracing::field::Field, value: bool) {
        let name = field.name();
        if name == "cleanup_failed" {
            if value {
                self.meta.status.set("error");
                self.meta.attrs.upsert_val(name, StoredVal::Bool(true));
            }
            return;
        }
        if !is_internal_span_plumbing_field(name) {
            self.meta.attrs.upsert_val(name, StoredVal::Bool(value));
            self.record_delta_val(name, StoredVal::Bool(value), None);
        }
    }

    fn record_str(&mut self, field: &tracing::field::Field, value: &str) {
        let name = field.name();
        match name {
            "effect.target" => {
                if !value.is_empty() {
                    self.meta.target.set(value);
                }
            }
            "otel.name" | "name" => {
                if !value.is_empty() {
                    self.meta.name.set(value);
                }
            }
            "otel.kind" => {
                if !value.is_empty() {
                    self.meta.kind.set(value);
                }
            }
            "otel.status_code" => {
                self.meta.apply_otel_status_str(value);
                self.record_delta_val(name, StoredVal::Bool(false), Some(value));
            }
            "otel.status_description" => {
                if !value.is_empty() {
                    self.meta.status.set("error");
                }
            }
            "outcome" | "effect.outcome" => {
                self.meta.apply_effect_outcome_str(value);
            }
            other if !is_internal_span_plumbing_field(other) => {
                self.meta.attrs.upsert_str(other, value);
                self.record_delta_val(other, StoredVal::Bool(false), Some(value));
            }
            _ => {}
        }
    }

    fn record_debug(&mut self, field: &tracing::field::Field, value: &dyn core::fmt::Debug) {
        let name = field.name();
        if matches!(name, "annotations" | "started" | "finished") {
            return;
        }
        let mut scratch = InlineStr::<128>::new();
        let _ = write!(scratch, "{value:?}");
        let text = scratch.as_str().trim_matches('"');
        match name {
            "effect.target" => {
                if !text.is_empty() {
                    self.meta.target.set(text);
                }
            }
            "otel.name" | "name" => {
                if !text.is_empty() {
                    self.meta.name.set(text);
                }
            }
            "otel.kind" => {
                if !text.is_empty() {
                    self.meta.kind.set(text);
                }
            }
            "otel.status_code" => {
                self.meta.apply_otel_status_str(text);
                self.record_delta_val(name, StoredVal::Bool(false), Some(text));
            }
            "outcome" | "effect.outcome" => {
                self.meta.apply_effect_outcome_str(text);
            }
            other => {
                self.meta.attrs.upsert_str(other, text);
                self.record_delta_val(other, StoredVal::Bool(false), Some(text));
            }
        }
    }
}

/// Hydrate a handle-addressed span's [`SpanSinkMeta`] and emit `span.open` immediately.
fn activate_span_sink_meta(span: &tracing::Span, ctx: &OtelContext, sink: &FilterLogSink) {
    let hex = StackHexIds::from_ids(ctx.trace_ids_with_parent());
    let mut snapshot: Option<SpanSinkMeta> = None;
    let _ = span.with_subscriber(|(id, dispatch)| {
        let Some(registry) = dispatch.downcast_ref::<tracing_subscriber::Registry>() else {
            return;
        };
        let Some(span_ref) = registry.span(id) else {
            return;
        };
        let mut ext = span_ref.extensions_mut();
        if let Some(meta) = ext.get_mut::<SpanSinkMeta>() {
            meta.ids = hex;
            if meta.target_str() == "effect_tracing" {
                if meta.name_str().contains("::") {
                    let name_copy = meta.name;
                    meta.target.set(name_copy.as_str());
                } else {
                    meta.target.set("effect_otel::signals");
                }
            }
            if !meta.is_open_emitted() {
                meta.mark_open_emitted();
                snapshot = Some(meta.clone());
            }
        }
    });
    if let Some(meta) = snapshot
        && sink.allows(meta.target_str(), meta.level)
    {
        emit_meta_span_open(sink, &meta);
    }
}

/// Mirror one redacted `KeyValue` onto a live span's [`SpanSinkMeta`] (if `FilterSinkLayer` is active).
fn mirror_span_meta_kv(span: &tracing::Span, kv: &KeyValue, sink: Option<&FilterLogSink>) {
    let mut record_info: Option<(InlineStr<128>, tracing::Level, [u8; 16], bool)> = None;
    let _ = span.with_subscriber(|(id, dispatch)| {
        let Some(registry) = dispatch.downcast_ref::<tracing_subscriber::Registry>() else {
            return;
        };
        let Some(span_ref) = registry.span(id) else {
            return;
        };
        let mut ext = span_ref.extensions_mut();
        if let Some(meta) = ext.get_mut::<SpanSinkMeta>() {
            if kv.key.as_str() == "effect.target" {
                if let Value::String(s) = &kv.value
                    && !s.as_str().is_empty()
                {
                    meta.target.set(s.as_str());
                }
            } else {
                meta.attrs.upsert_kv(kv);
                if meta.is_open_emitted() {
                    record_info = Some((
                        meta.target,
                        meta.level,
                        meta.ids.span_id,
                        meta.has_span_id(),
                    ));
                }
            }
        }
    });
    if let (Some(sink), Some((target, level, span_id_buf, has_sid))) = (sink, record_info)
        && sink.allows(target.as_str(), level)
    {
        let mut delta = StoredAttrs::<SINK_ATTR_ARENA_BYTES, 1>::new();
        delta.upsert_kv(kv);
        let mut buf = [("", SinkFieldValue::Bool(false)); 1];
        let count = delta.collect(&mut buf);
        let sid = if has_sid {
            core::str::from_utf8(&span_id_buf).unwrap_or("")
        } else {
            ""
        };
        if let Some(slice) = buf.get(..count)
            && !slice.is_empty()
        {
            sink.record_span_record(level, target.as_str(), sid, slice);
        }
    }
}

/// Mirror a status string (`"ok"`, `"error"`, `"cancelled"`, or `""`) onto a live span's [`SpanSinkMeta`].
fn mirror_span_meta_status(span: &tracing::Span, status: &str) {
    let _ = span.with_subscriber(|(id, dispatch)| {
        let Some(registry) = dispatch.downcast_ref::<tracing_subscriber::Registry>() else {
            return;
        };
        let Some(span_ref) = registry.span(id) else {
            return;
        };
        let mut ext = span_ref.extensions_mut();
        if let Some(meta) = ext.get_mut::<SpanSinkMeta>() {
            if status.is_empty() {
                meta.status.clear();
            } else {
                meta.status.set(status);
            }
        }
    });
}

/// Forward an in-span `OTel` event onto [`FilterLogSink::record_span_event`] when active.
fn mirror_span_event_to_sink(
    span: &tracing::Span,
    sink: &FilterLogSink,
    event_name: &str,
    attrs: &StoredAttrs<SINK_ATTR_ARENA_BYTES, MAX_SINK_ATTRS>,
) {
    let mut info: Option<(InlineStr<128>, tracing::Level, SpanCorrelationSnapshot)> = None;
    let _ = span.with_subscriber(|(id, dispatch)| {
        let Some(registry) = dispatch.downcast_ref::<tracing_subscriber::Registry>() else {
            return;
        };
        let Some(span_ref) = registry.span(id) else {
            return;
        };
        if let Some(meta) = span_ref.extensions().get::<SpanSinkMeta>() {
            info = Some((meta.target, meta.level, meta.snapshot_correlation()));
        }
    });
    let (target_buf, level, corr) = info.unwrap_or_else(|| {
        let mut target_buf = InlineStr::<128>::new();
        target_buf.set(module_path!());
        let corr = SpanCorrelationSnapshot {
            ids: StackHexIds::from_otel_context(&span.context()),
            kind: InlineStr::new(),
            name: InlineStr::new(),
        };
        (target_buf, tracing::Level::INFO, corr)
    });
    if !sink.allows(target_buf.as_str(), level) {
        return;
    }
    let mut fields_buf = [("", SinkFieldValue::Bool(false)); MAX_SINK_ATTRS];
    let count = attrs.collect(&mut fields_buf);
    let fields = fields_buf.get(..count).unwrap_or(&[]);
    let ctx = corr.as_sink_context();
    sink.record_span_event(level, target_buf.as_str(), event_name, &ctx, fields);
}

/// Emit `span.open` from a captured [`SpanSinkMeta`] snapshot.
fn emit_meta_span_open(sink: &FilterLogSink, meta: &SpanSinkMeta) {
    let mut fields_buf = [("", SinkFieldValue::Bool(false)); SPAN_META_MAX_ATTRS];
    let count = meta.attrs.collect(&mut fields_buf);
    let fields = fields_buf.get(..count).unwrap_or(&[]);
    let ctx = meta.ids.as_sink_context(meta.kind_str(), meta.name_str());
    sink.record_span_open(meta.level, meta.target_str(), &ctx, fields);
}

/// Emit `span.close` from a removed [`SpanSinkMeta`] with monotonic elapsed duration.
fn emit_meta_span_close(sink: &FilterLogSink, meta: &SpanSinkMeta, dur_ms: f64) {
    let mut fields_buf = [("", SinkFieldValue::Bool(false)); SPAN_META_MAX_ATTRS];
    let count = meta.attrs.collect(&mut fields_buf);
    let fields = fields_buf.get(..count).unwrap_or(&[]);
    let rec = SinkSpanRecord {
        level: meta.level,
        target: meta.target_str(),
        name: meta.name_str(),
        kind: meta.kind_str(),
        trace_id: meta.ids.trace_id_str(),
        span_id: meta.ids.span_id_str(),
        parent_span_id: meta.ids.parent_span_id_str(),
        dur_ms,
        status: meta.status_str(),
        fields,
    };
    sink.record_span_close(&rec);
}

/// Composable `tracing_subscriber::Layer` bridging spans and logs into [`FilterLogSink`].
///
/// Captures full span lifecycle events (`open`, `record`, `close`), attaches live
/// OpenTelemetry `(trace_id, span_id, parent_span_id)` correlation, and enforces
/// per-target filtering.
pub struct FilterSinkLayer {
    sink: Arc<effect_tracing::FilterLogSink>,
    dispatch: OnceLock<tracing::dispatcher::WeakDispatch>,
}

impl FilterSinkLayer {
    /// Wrap a shared [`effect_tracing::FilterLogSink`] as a `tracing_subscriber::Layer`.
    #[must_use]
    pub const fn new(sink: Arc<effect_tracing::FilterLogSink>) -> Self {
        Self {
            sink,
            dispatch: OnceLock::new(),
        }
    }

    /// Query the live OpenTelemetry context for `id` via `tracing_opentelemetry::get_otel_context`
    /// without holding any `Registry` span-extension lock.
    fn query_otel_context(&self, id: &tracing::span::Id) -> Option<opentelemetry::Context> {
        if let Some(dispatch) = self
            .dispatch
            .get()
            .and_then(tracing::dispatcher::WeakDispatch::upgrade)
        {
            return tracing_opentelemetry::get_otel_context(id, &dispatch);
        }
        tracing::dispatcher::get_default(|d| tracing_opentelemetry::get_otel_context(id, d))
    }

    /// Hydrate `(trace_id, span_id, parent_span_id)` on `SpanSinkMeta` out of lock.
    fn hydrate_otel_ids(
        &self,
        id: &tracing::span::Id,
        ctx: &tracing_subscriber::layer::Context<'_, tracing_subscriber::Registry>,
    ) {
        let query_state = ctx.span(id).and_then(|span| {
            span.extensions().get::<SpanSinkMeta>().map(|meta| {
                let need_self = !meta.has_span_id();
                let need_parent = if meta.has_parent_span_id() {
                    None
                } else {
                    meta.parent_tracing_id.clone()
                };
                (need_self, need_parent)
            })
        });
        let Some((need_self, need_parent)) = query_state else {
            return;
        };
        let parent_sid_hex = need_parent.and_then(|pid| self.resolve_parent_span_hex(&pid, ctx));
        let otel_cx = if need_self {
            self.query_otel_context(id)
        } else {
            None
        };
        if let Some(span) = ctx.span(id)
            && let Some(meta) = span.extensions_mut().get_mut::<SpanSinkMeta>()
        {
            if let Some((parent_hex, maybe_trace_hex)) = parent_sid_hex
                && !meta.has_parent_span_id()
            {
                meta.ids.parent_span_id = parent_hex;
                meta.ids.flags |= HEX_HAS_PARENT;
                if (meta.ids.flags & HEX_HAS_TRACE) == 0
                    && let Some(trace_hex) = maybe_trace_hex
                {
                    meta.ids.trace_id = trace_hex;
                    meta.ids.flags |= HEX_HAS_TRACE;
                }
            }
            if let Some(cx) = otel_cx {
                let span_ref = cx.span();
                let sc = span_ref.span_context();
                if sc.is_valid() {
                    meta.ids.trace_id = fmt_hex_u128(u128::from_be_bytes(sc.trace_id().to_bytes()));
                    meta.ids.span_id = fmt_hex_u64(u64::from_be_bytes(sc.span_id().to_bytes()));
                    meta.ids.flags |= HEX_HAS_TRACE | HEX_HAS_SPAN;
                }
                if let Some(attached_parent) = attached_parent_span_id(&cx) {
                    if attached_parent != 0 {
                        meta.ids.parent_span_id = fmt_hex_u64(attached_parent);
                        meta.ids.flags |= HEX_HAS_PARENT;
                    } else {
                        meta.ids.flags &= !HEX_HAS_PARENT;
                    }
                }
            }
        }
    }

    /// Resolve a parent tracing span's 16-byte hex span ID (and optional 32-byte hex trace ID).
    fn resolve_parent_span_hex(
        &self,
        parent_id: &tracing::span::Id,
        ctx: &tracing_subscriber::layer::Context<'_, tracing_subscriber::Registry>,
    ) -> Option<([u8; 16], Option<[u8; 32]>)> {
        let cached = ctx.span(parent_id).and_then(|parent| {
            parent.extensions().get::<SpanSinkMeta>().and_then(|meta| {
                if meta.has_span_id() {
                    let trace_opt =
                        ((meta.ids.flags & HEX_HAS_TRACE) != 0).then_some(meta.ids.trace_id);
                    Some((meta.ids.span_id, trace_opt))
                } else {
                    None
                }
            })
        });
        if cached.is_some() {
            return cached;
        }
        let cx = self.query_otel_context(parent_id)?;
        let span_ref = cx.span();
        let sc = span_ref.span_context();
        if !sc.is_valid() {
            return None;
        }
        let sid = fmt_hex_u64(u64::from_be_bytes(sc.span_id().to_bytes()));
        let tid = fmt_hex_u128(u128::from_be_bytes(sc.trace_id().to_bytes()));
        Some((sid, Some(tid)))
    }
}

impl tracing_subscriber::Layer<tracing_subscriber::Registry> for FilterSinkLayer {
    fn on_register_dispatch(&self, collector: &tracing::Dispatch) {
        let _ = self.dispatch.set(collector.downgrade());
    }

    fn enabled(
        &self,
        metadata: &tracing::Metadata<'_>,
        _ctx: tracing_subscriber::layer::Context<'_, tracing_subscriber::Registry>,
    ) -> bool {
        if metadata.is_span() || metadata.target() == "effect::log" {
            return true;
        }
        self.sink.allows(metadata.target(), *metadata.level())
    }

    fn on_new_span(
        &self,
        attrs: &tracing::span::Attributes<'_>,
        id: &tracing::span::Id,
        ctx: tracing_subscriber::layer::Context<'_, tracing_subscriber::Registry>,
    ) {
        let metadata = attrs.metadata();
        let mut meta = SpanSinkMeta::new(*metadata.level(), metadata.target(), metadata.name());
        if metadata.name() == "EffectSpan" {
            let (pending_target, pending_kind) = pending_span_hints();
            if let Some(t) = pending_target {
                meta.target.set(t);
            }
            if let Some(k) = pending_kind {
                meta.kind.set(k);
            }
        }
        attrs.record(&mut SpanMetaVisitor {
            meta: &mut meta,
            delta: None,
        });
        let parent_ref = attrs
            .parent()
            .and_then(|parent_id| ctx.span(parent_id))
            .or_else(|| attrs.is_contextual().then(|| ctx.lookup_current()).flatten());
        if let Some(parent_span) = parent_ref {
            meta.parent_tracing_id = Some(parent_span.id());
            if let Some(parent_meta) = parent_span.extensions().get::<SpanSinkMeta>() {
                if (parent_meta.ids.flags & HEX_HAS_TRACE) != 0 {
                    meta.ids.trace_id = parent_meta.ids.trace_id;
                    meta.ids.flags |= HEX_HAS_TRACE;
                }
                if parent_meta.has_span_id() {
                    meta.ids.parent_span_id = parent_meta.ids.span_id;
                    meta.ids.flags |= HEX_HAS_PARENT;
                }
            }
        } else if attrs.is_contextual() {
            let current = opentelemetry::Context::current();
            let span_ref = current.span();
            let sc = span_ref.span_context();
            if sc.is_valid() {
                meta.ids.trace_id = fmt_hex_u128(u128::from_be_bytes(sc.trace_id().to_bytes()));
                meta.ids.parent_span_id = fmt_hex_u64(u64::from_be_bytes(sc.span_id().to_bytes()));
                meta.ids.flags |= HEX_HAS_TRACE | HEX_HAS_PARENT;
            }
        }
        if let Some(span) = ctx.span(id) {
            span.extensions_mut().insert(meta);
        }
    }

    fn on_enter(
        &self,
        id: &tracing::span::Id,
        ctx: tracing_subscriber::layer::Context<'_, tracing_subscriber::Registry>,
    ) {
        self.hydrate_otel_ids(id, &ctx);
        let open_snapshot = ctx.span(id).and_then(|span| {
            span.extensions_mut()
                .get_mut::<SpanSinkMeta>()
                .and_then(|meta| {
                    if meta.is_open_emitted() {
                        return None;
                    }
                    meta.mark_open_emitted();
                    Some(meta.clone())
                })
        });
        if let Some(meta) = open_snapshot
            && self.sink.allows(meta.target_str(), meta.level)
        {
            emit_meta_span_open(&self.sink, &meta);
        }
    }

    fn on_record(
        &self,
        id: &tracing::span::Id,
        values: &tracing::span::Record<'_>,
        ctx: tracing_subscriber::layer::Context<'_, tracing_subscriber::Registry>,
    ) {
        let mut delta = StoredAttrs::<SPAN_META_ARENA_BYTES, SPAN_META_MAX_ATTRS>::new();
        let emit_info = ctx.span(id).and_then(|span| {
            span.extensions_mut()
                .get_mut::<SpanSinkMeta>()
                .and_then(|meta| {
                    values.record(&mut SpanMetaVisitor {
                        meta,
                        delta: Some(&mut delta),
                    });
                    if meta.is_open_emitted() && !delta.is_empty() {
                        Some((meta.target, meta.level, meta.ids))
                    } else {
                        None
                    }
                })
        });
        if let Some((target, level, ids)) = emit_info
            && self.sink.allows(target.as_str(), level)
        {
            let mut fields_buf = [("", SinkFieldValue::Bool(false)); SPAN_META_MAX_ATTRS];
            let count = delta.collect(&mut fields_buf);
            let fields = fields_buf.get(..count).unwrap_or(&[]);
            self.sink
                .record_span_record(level, target.as_str(), ids.span_id_str(), fields);
        }
    }

    fn on_exit(
        &self,
        _id: &tracing::span::Id,
        _ctx: tracing_subscriber::layer::Context<'_, tracing_subscriber::Registry>,
    ) {
    }

    fn on_event(
        &self,
        event: &tracing::Event<'_>,
        ctx: tracing_subscriber::layer::Context<'_, tracing_subscriber::Registry>,
    ) {
        let span_id = event
            .parent()
            .cloned()
            .or_else(|| event.is_contextual().then(|| ctx.lookup_current().map(|s| s.id())).flatten());
        if let Some(id) = span_id {
            self.hydrate_otel_ids(&id, &ctx);
            let corr = ctx.span(&id).and_then(|span| {
                span.extensions()
                    .get::<SpanSinkMeta>()
                    .map(SpanSinkMeta::snapshot_correlation)
            });
            if let Some(snapshot) = corr {
                let sink_ctx = snapshot.as_sink_context();
                self.sink.record_event_with_context(event, &sink_ctx);
                return;
            }
        }
        let current = opentelemetry::Context::current();
        if current.span().span_context().is_valid() {
            let hex = StackHexIds::from_otel_context(&current);
            let sink_ctx = hex.as_sink_context("", "");
            self.sink.record_event_with_context(event, &sink_ctx);
            return;
        }
        self.sink
            .record_event_with_context(event, &SinkTraceContext::default());
    }

    fn on_close(
        &self,
        id: tracing::span::Id,
        ctx: tracing_subscriber::layer::Context<'_, tracing_subscriber::Registry>,
    ) {
        self.hydrate_otel_ids(&id, &ctx);
        let removed = ctx
            .span(&id)
            .and_then(|span| span.extensions_mut().remove::<SpanSinkMeta>());
        let Some(meta) = removed else {
            return;
        };
        if !self.sink.allows(meta.target_str(), meta.level) {
            return;
        }
        if !meta.is_open_emitted() {
            emit_meta_span_open(&self.sink, &meta);
        }
        let dur_ms = meta.started.elapsed().as_secs_f64() * 1000.0;
        emit_meta_span_close(&self.sink, &meta, dur_ms);
    }
}

/// Exact `Layout` of a pair `(A, B)` matching `Logger::new_with_storage`.
const fn layout_of_pair<A, B>(_first: &A, _second: &B) -> Layout {
    Layout::new::<(A, B)>()
}

/// Concrete ordinary annotation redactor shared by `OtelBackend::tracer` and its layout query.
fn make_ordinary_otel_annotate(
    redaction: Option<Redaction>,
) -> impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static {
    move |annotations| {
        let Some(redaction) = redaction.as_ref() else {
            return Err(Defect::from(MemoryError::UnsupportedRunContract));
        };
        (redaction.annotations)(annotations)
    }
}

/// Concrete ordinary provider admission closure shared by `OtelBackend::tracer` and its layout query.
fn make_ordinary_otel_admit(
    admit: Option<BorrowedProviders>,
) -> impl Fn() -> Result<SpanAdmission, Defect> + Send + Sync + 'static {
    move || {
        let Some(admit) = admit.as_ref() else {
            return Err(Defect::from(MemoryError::UnsupportedRunContract));
        };
        admit.admit().map_err(NativeError::into_defect)
    }
}

/// Concrete ordinary native span start decorator shared by `OtelBackend::tracer` and its layout query.
fn make_ordinary_otel_start(
    start: Option<OtelBackend>,
) -> impl Fn(&tracing::Span, &SpanStart) -> Result<(), Defect> + Send + Sync + 'static {
    move |span, info| {
        let Some(start) = start.as_ref() else {
            return Err(Defect::from(MemoryError::UnsupportedRunContract));
        };
        if span.is_disabled() {
            return Ok(());
        }
        let options = pending_options().map_err(Defect::from)?;
        match options {
            Some(PendingOptions::Ordinary(options)) => {
                start.attach_span_fields(
                    span,
                    &info.name,
                    &options.kind,
                    options.parent.as_ref(),
                    info.parent.as_ref(),
                )?;
                for (key, value) in info.annotations.iter() {
                    span.set_attribute(key.to_string(), value.to_string());
                }
                for value in (start.redaction.attributes)(&options.attributes)? {
                    mirror_span_meta_kv(span, &value, None);
                    span.set_attribute(value.key, value.value);
                }
                for link in &options.links {
                    span.add_link_with_attributes(
                        link.span_context.clone(),
                        (start.redaction.attributes)(&link.attributes)?,
                    );
                }
            }
            Some(PendingOptions::Prepared(prepared)) => {
                if let Some(record) = &prepared.record {
                    let (staged_name, mut groups) =
                        record.parts().map_err(NativeError::into_defect)?;
                    let otel_name = if prepared.use_record_name && !staged_name.is_empty() {
                        staged_name
                    } else {
                        &info.name
                    };
                    start.attach_span_fields(
                        span,
                        otel_name,
                        &prepared.kind,
                        prepared.parent.as_ref(),
                        info.parent.as_ref(),
                    )?;
                    for (key, value) in info.annotations.iter() {
                        span.set_attribute(key.to_string(), value.to_string());
                    }
                    groups
                        .next()
                        .and_then(|attributes| {
                            attributes.for_each(|value| {
                                mirror_span_meta_kv(span, &value, None);
                                span.set_attribute(value.key, value.value);
                            })
                        })
                        .map_err(NativeError::into_defect)?;
                } else {
                    start.attach_span_fields(
                        span,
                        &info.name,
                        &prepared.kind,
                        prepared.parent.as_ref(),
                        info.parent.as_ref(),
                    )?;
                    for (key, value) in info.annotations.iter() {
                        span.set_attribute(key.to_string(), value.to_string());
                    }
                }
            }
            Some(PendingOptions::Child(child)) => {
                start.attach_span_fields(span, &info.name, &child.kind, None, info.parent.as_ref())?;
                span.set_attribute("effect.target", child.target);
                for (key, value) in info.annotations.iter() {
                    span.set_attribute(key.to_string(), value.to_string());
                }
                for value in (start.redaction.attributes)(&child.attributes)? {
                    mirror_span_meta_kv(span, &value, None);
                    span.set_attribute(value.key, value.value);
                }
            }
            None => {
                start.attach_span_fields(
                    span,
                    &info.name,
                    &opentelemetry::trace::SpanKind::Internal,
                    None,
                    info.parent.as_ref(),
                )?;
                for (key, value) in info.annotations.iter() {
                    span.set_attribute(key.to_string(), value.to_string());
                }
            }
        }
        Ok(())
    }
}

/// Concrete prepared annotation redactor shared by `OtelBackend::tracer` and its layout query.
fn make_prepared_otel_annotate(
    redact: Option<PreparedOtelRedaction>,
) -> impl Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect> + Send + Sync + 'static
{
    move |source, output| {
        let Some(redact) = redact.as_ref() else {
            return Err(Defect::from(MemoryError::UnsupportedRunContract));
        };
        redact.redact_annotations(source, output)
    }
}

/// Payload transferred from prepared `before_start` to `start_native`.
type PreparedOtelStartPayload = (Option<PendingOptions>, PreparedStartRecord);

/// Output of prepared `before_start`: admission permit plus staged start payload.
type PreparedOtelBeforeStartOutput = (SpanAdmission, PreparedOtelStartPayload);

/// Concrete prepared `before_start` hook shared by `OtelBackend::tracer` and its layout query.
fn make_prepared_otel_before_start(
    state: Option<(OtelBackend, SharedFrameValue<PreparedSignals>)>,
) -> impl Fn(&PreparedSpanStart<'_>) -> Result<PreparedOtelBeforeStartOutput, Defect>
+ Send
+ Sync
+ 'static {
    move |_| {
        let Some((prepare, records)) = state.as_ref() else {
            return Err(Defect::from(MemoryError::UnsupportedRunContract));
        };
        let permit = prepare
            .providers
            .admit()
            .map_err(NativeError::into_defect)?;
        let options = pending_options().map_err(Defect::from)?;
        let record = match &options {
            Some(PendingOptions::Prepared(prepared)) => {
                if let Some(staged) = &prepared.record {
                    PreparedStartRecord::Shared(staged.try_clone().map_err(Defect::from)?)
                } else {
                    PreparedStartRecord::Exclusive(
                        records
                            .value()
                            .stage("", &[], &[])
                            .map_err(NativeError::into_defect)?,
                    )
                }
            }
            Some(PendingOptions::Ordinary(ordinary)) => PreparedStartRecord::Exclusive(
                records
                    .value()
                    .stage("", &ordinary.attributes, &ordinary.links)
                    .map_err(NativeError::into_defect)?,
            ),
            Some(PendingOptions::Child(child)) => PreparedStartRecord::Exclusive(
                records
                    .value()
                    .stage("", &child.attributes, &[])
                    .map_err(NativeError::into_defect)?,
            ),
            None => PreparedStartRecord::Exclusive(
                records
                    .value()
                    .stage("", &[], &[])
                    .map_err(NativeError::into_defect)?,
            ),
        };
        Ok((permit, (options, record)))
    }
}

/// Concrete prepared `start_native` hook shared by `OtelBackend::tracer` and its layout query.
fn make_prepared_otel_start(
    start: Option<OtelBackend>,
) -> impl Fn(
    &tracing::Span,
    &PreparedSpanStart<'_>,
    (Option<PendingOptions>, PreparedStartRecord),
) -> Result<(), Defect>
+ Send
+ Sync
+ 'static {
    move |span, info, (options, record)| {
        let Some(start) = start.as_ref() else {
            return Err(Defect::from(MemoryError::UnsupportedRunContract));
        };
        if span.is_disabled() {
            return Ok(());
        }
        let (staged_name, mut groups) = record.parts().map_err(NativeError::into_defect)?;
        let (kind, parent, otel_name, child_target) = match &options {
            Some(PendingOptions::Prepared(prepared)) => (
                &prepared.kind,
                prepared.parent.as_ref(),
                if prepared.use_record_name && !staged_name.is_empty() {
                    staged_name
                } else {
                    info.name
                },
                None,
            ),
            Some(PendingOptions::Ordinary(ordinary)) => {
                (&ordinary.kind, ordinary.parent.as_ref(), info.name, None)
            }
            Some(PendingOptions::Child(child)) => {
                (&child.kind, None, info.name, Some(child.target))
            }
            None => (
                &opentelemetry::trace::SpanKind::Internal,
                None,
                info.name,
                None,
            ),
        };
        start.attach_span_fields(span, otel_name, kind, parent, info.parent)?;
        if let Some(target) = child_target {
            span.set_attribute("effect.target", target);
        }
        for (key, value) in info.annotations() {
            span.set_attribute(key.to_owned(), value.to_owned());
        }
        groups
            .next()
            .and_then(|attributes| {
                attributes.for_each(|value| {
                    mirror_span_meta_kv(span, &value, None);
                    span.set_attribute(value.key, value.value);
                })
            })
            .map_err(NativeError::into_defect)?;
        if let Some(PendingOptions::Ordinary(ordinary)) = options {
            for link in &ordinary.links {
                let attributes = groups
                    .next()
                    .and_then(prepared::Attributes::native)
                    .map_err(NativeError::into_defect)?;
                span.add_link_with_attributes(link.span_context.clone(), attributes);
            }
        }
        Ok(())
    }
}

/// Concrete span finish hook shared by `OtelBackend::tracer` and its layout queries.
const fn make_finish_otel_span()
-> impl Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect> + Send + Sync + 'static {
    |span, info| {
        finish_span(span, info);
        Ok(())
    }
}

/// Concrete ordinary log annotation redactor shared by `OtelBackend::logger` and its layout query.
fn make_ordinary_otel_log_redact(
    redact: Option<Redaction>,
) -> impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static {
    move |annotations| {
        let Some(redact) = redact.as_ref() else {
            return Err(Defect::from(MemoryError::UnsupportedRunContract));
        };
        (redact.annotations)(annotations)
    }
}

/// Concrete ordinary log writer shared by `OtelBackend::logger` and its layout query.
fn make_ordinary_otel_log_writer(
    backend: Option<OtelBackend>,
) -> impl Fn(&LogEvent) -> Result<(), Defect> + Send + Sync + 'static {
    move |event| {
        let Some(backend) = backend.as_ref() else {
            return Err(Defect::from(MemoryError::UnsupportedRunContract));
        };
        if !backend.log_level_enabled(event.level) {
            return Ok(());
        }
        let _permit = backend
            .providers
            .admit()
            .map_err(NativeError::into_defect)?;
        let message = (backend.redaction.message)(&event.message)?;
        let _guard = backend.enter_event(&event.context)?;
        emit_tracing_event(event.level, &message, event.context.annotations.as_ref());
        Ok(())
    }
}

/// Concrete prepared log writer shared by `OtelBackend::logger_prepared` and its layout query.
fn make_prepared_otel_log_writer<M>(
    state: Option<(OtelBackend, M)>,
) -> impl Fn(&PreparedLogEvent<'_>) -> Result<(), Defect> + Send + Sync + 'static
where
    M: Fn(&str, &mut dyn FnMut(&str)) -> Result<(), Defect> + Send + Sync + 'static,
{
    move |event| {
        let Some((backend, redact_message)) = state.as_ref() else {
            return Err(Defect::from(MemoryError::UnsupportedRunContract));
        };
        backend.emit_prepared_log_event(event, redact_message)
    }
}

/// Record terminal span outcome and duration on the native tracing span.
fn finish_span(span: &tracing::Span, info: &SpanFinish) {
    // Outcome classification contains no typed business error/defect payload.
    span.set_attribute("effect.outcome", outcome_name(info.outcome));
    span.set_attribute("effect.cleanup_failed", info.cleanup_failed);
    if matches!(info.outcome, SpanOutcome::Interrupted) {
        span.set_attribute("cancelled", true);
        mirror_span_meta_kv(span, &KeyValue::new("cancelled", true), None);
        mirror_span_meta_status(span, "cancelled");
    }
    if info.cleanup_failed || !matches!(info.outcome, SpanOutcome::Succeeded) {
        span.set_status(opentelemetry::trace::Status::error(outcome_name(
            info.outcome,
        )));
    }
    // Admitted spans finish while close waits on their retained permit.
}

/// Extract the native OpenTelemetry context without subscriber lookup on disabled spans.
fn span_otel_context(span: &tracing::Span) -> opentelemetry::Context {
    if span.is_disabled() {
        opentelemetry::Context::new()
    } else {
        span.context()
    }
}

/// Return static `effect::log` event metadata for early `Dispatch::enabled` filtering.
fn otel_log_event_metadata(level: LogLevel) -> &'static tracing::Metadata<'static> {
    otel_log_event_metadata_for_level(log_level_to_tracing_level(level))
}

/// Return static `effect::log` event metadata for any `tracing::Level`.
fn otel_log_event_metadata_for_level(level: tracing::Level) -> &'static tracing::Metadata<'static> {
    use tracing::callsite::{Callsite, Identifier};
    use tracing::field::FieldSet;
    use tracing::metadata::Kind;
    use tracing::subscriber::Interest;

    /// Zero-cost static callsite anchor for `effect::log` enablement checks.
    struct StaticLogCallsite(&'static tracing::Metadata<'static>);
    impl Callsite for StaticLogCallsite {
        /// Ignore interest notifications; callers query `Dispatch::enabled` directly.
        fn set_interest(&self, _: Interest) {}
        /// Borrow the static metadata descriptor for this log level.
        fn metadata(&self) -> &tracing::Metadata<'_> {
            self.0
        }
    }

    const FIELDS: &[&str] = &[
        "effect.target",
        "effect.trace_id",
        "effect.span_id",
        "effect.parent_span_id",
        "effect.kind",
        "effect.event",
        "message",
        "effect.annotations",
    ];
    static TRACE_SITE: StaticLogCallsite = StaticLogCallsite(&TRACE_META);
    static TRACE_META: tracing::Metadata<'static> = tracing::Metadata::new(
        "effect_otel_log_trace",
        "effect::log",
        tracing::Level::TRACE,
        None,
        None,
        Some(module_path!()),
        FieldSet::new(FIELDS, Identifier(&TRACE_SITE)),
        Kind::EVENT,
    );
    static DEBUG_SITE: StaticLogCallsite = StaticLogCallsite(&DEBUG_META);
    static DEBUG_META: tracing::Metadata<'static> = tracing::Metadata::new(
        "effect_otel_log_debug",
        "effect::log",
        tracing::Level::DEBUG,
        None,
        None,
        Some(module_path!()),
        FieldSet::new(FIELDS, Identifier(&DEBUG_SITE)),
        Kind::EVENT,
    );
    static INFO_SITE: StaticLogCallsite = StaticLogCallsite(&INFO_META);
    static INFO_META: tracing::Metadata<'static> = tracing::Metadata::new(
        "effect_otel_log_info",
        "effect::log",
        tracing::Level::INFO,
        None,
        None,
        Some(module_path!()),
        FieldSet::new(FIELDS, Identifier(&INFO_SITE)),
        Kind::EVENT,
    );
    static WARN_SITE: StaticLogCallsite = StaticLogCallsite(&WARN_META);
    static WARN_META: tracing::Metadata<'static> = tracing::Metadata::new(
        "effect_otel_log_warn",
        "effect::log",
        tracing::Level::WARN,
        None,
        None,
        Some(module_path!()),
        FieldSet::new(FIELDS, Identifier(&WARN_SITE)),
        Kind::EVENT,
    );
    static ERROR_SITE: StaticLogCallsite = StaticLogCallsite(&ERROR_META);
    static ERROR_META: tracing::Metadata<'static> = tracing::Metadata::new(
        "effect_otel_log_error",
        "effect::log",
        tracing::Level::ERROR,
        None,
        None,
        Some(module_path!()),
        FieldSet::new(FIELDS, Identifier(&ERROR_SITE)),
        Kind::EVENT,
    );

    match level {
        tracing::Level::TRACE => &TRACE_META,
        tracing::Level::DEBUG => &DEBUG_META,
        tracing::Level::INFO => &INFO_META,
        tracing::Level::WARN => &WARN_META,
        tracing::Level::ERROR => &ERROR_META,
    }
}

/// Return whether `key` is projected into a dedicated `effect.*` tracing event field.
fn is_projected_log_key(key: &str) -> bool {
    matches!(
        key,
        "effect.target"
            | "effect.trace_id"
            | "effect.span_id"
            | "effect.parent_span_id"
            | "effect.kind"
            | "effect.event"
    )
}

/// Format redacted `(key, value)` annotation pairs as structured zero-allocation `k=v` text.
fn fmt_structured_annotation_pairs<'a>(
    f: &mut std::fmt::Formatter<'_>,
    pairs: impl Iterator<Item = (&'a str, &'a str)>,
) -> std::fmt::Result {
    let mut first = true;
    for (key, value) in pairs {
        if key.is_empty() || is_projected_log_key(key) {
            continue;
        }
        if first {
            first = false;
        } else {
            f.write_str(" ")?;
        }
        for ch in key.chars() {
            if ch.is_ascii_whitespace() || ch == '=' {
                f.write_str("_")?;
            } else {
                std::fmt::Write::write_char(f, ch)?;
            }
        }
        f.write_str("=")?;
        let needs_quotes = value.is_empty()
            || value
                .bytes()
                .any(|b| b <= b' ' || b == b'=' || b == b'"' || b == b'\\');
        if needs_quotes {
            f.write_str("\"")?;
            for ch in value.chars() {
                match ch {
                    '"' => f.write_str("\\\"")?,
                    '\\' => f.write_str("\\\\")?,
                    '\n' => f.write_str("\\n")?,
                    '\r' => f.write_str("\\r")?,
                    '\t' => f.write_str("\\t")?,
                    other => std::fmt::Write::write_char(f, other)?,
                }
            }
            f.write_str("\"")?;
        } else {
            f.write_str(value)?;
        }
    }
    Ok(())
}

/// Zero-allocation structured formatter over redacted ordinary [`Annotations`].
struct OrdinaryAnnotationsDisplay<'a>(&'a Annotations);

impl OrdinaryAnnotationsDisplay<'_> {
    fn has_entries(&self) -> bool {
        self.0
            .keys()
            .any(|k| !k.is_empty() && !is_projected_log_key(k.as_ref()))
    }
}

impl std::fmt::Display for OrdinaryAnnotationsDisplay<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        fmt_structured_annotation_pairs(f, self.0.iter().map(|(k, v)| (k.as_ref(), v.as_ref())))
    }
}

/// Zero-allocation structured formatter over redacted [`PreparedTraceContext`] annotations.
struct PreparedAnnotationsDisplay<'a>(&'a PreparedTraceContext);

impl PreparedAnnotationsDisplay<'_> {
    fn has_entries(&self) -> bool {
        self.0
            .annotations()
            .any(|(k, _)| !k.is_empty() && !is_projected_log_key(k))
    }
}

impl std::fmt::Display for PreparedAnnotationsDisplay<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        fmt_structured_annotation_pairs(f, self.0.annotations())
    }
}

/// Projected `effect.*` envelope metadata for structured `"effect::log"` tracing events.
struct ProjectedOtelLogMeta<'a> {
    target: &'a str,
    trace_id: Option<&'a str>,
    span_id: Option<&'a str>,
    parent_span_id: Option<&'a str>,
    kind: Option<&'a str>,
    event_name: Option<&'a str>,
}

macro_rules! define_structured_effect_emitter {
    ($fn_name:ident, $lvl:expr) => {
        fn $fn_name<D: std::fmt::Display>(
            meta: &ProjectedOtelLogMeta<'_>,
            message: &str,
            annotations: Option<&tracing::field::DisplayValue<D>>,
        ) {
            event!(
                target: "effect::log",
                $lvl,
                effect.target = meta.target,
                effect.trace_id = meta.trace_id,
                effect.span_id = meta.span_id,
                effect.parent_span_id = meta.parent_span_id,
                effect.kind = meta.kind,
                effect.event = meta.event_name,
                message = %message,
                effect.annotations = annotations,
            );
        }
    };
}
define_structured_effect_emitter!(emit_structured_debug, tracing::Level::DEBUG);
define_structured_effect_emitter!(emit_structured_info, tracing::Level::INFO);
define_structured_effect_emitter!(emit_structured_warn, tracing::Level::WARN);
define_structured_effect_emitter!(emit_structured_error, tracing::Level::ERROR);

/// Emit one static-callsite structured `"effect::log"` event with projected fields.
fn emit_structured_effect_log<D: std::fmt::Display>(
    level: LogLevel,
    meta: &ProjectedOtelLogMeta<'_>,
    message: &str,
    annotations: Option<&tracing::field::DisplayValue<D>>,
) {
    match level {
        LogLevel::Debug => emit_structured_debug(meta, message, annotations),
        LogLevel::Info => emit_structured_info(meta, message, annotations),
        LogLevel::Warn => emit_structured_warn(meta, message, annotations),
        LogLevel::Error => emit_structured_error(meta, message, annotations),
    }
}

/// Emit a redacted log message and structured annotations on the `"effect::log"` target,
/// projecting `effect.target`, `effect.trace_id`, `effect.span_id`, `effect.parent_span_id`,
/// `effect.kind`, and structured redacted annotations without raw `Debug` dumps.
fn emit_tracing_event(level: LogLevel, message: &str, annotations: &Annotations) {
    let current = opentelemetry::Context::current();
    let hex = StackHexIds::from_otel_context(&current);
    let get = |k: &str| {
        annotations
            .get(k)
            .map(Arc::as_ref)
            .filter(|v: &&str| !v.is_empty())
    };
    let meta = ProjectedOtelLogMeta {
        target: get("effect.target").unwrap_or(module_path!()),
        trace_id: get("effect.trace_id").or_else(|| hex.trace_id_opt()),
        span_id: get("effect.span_id").or_else(|| hex.span_id_opt()),
        parent_span_id: get("effect.parent_span_id").or_else(|| hex.parent_span_id_opt()),
        kind: get("effect.kind"),
        event_name: get("effect.event"),
    };
    let extra = OrdinaryAnnotationsDisplay(annotations);
    let extra_val = extra.has_entries().then(|| tracing::field::display(&extra));
    emit_structured_effect_log(level, &meta, message, extra_val.as_ref());
}

/// Emit a redacted log message and structured prepared annotations on the `"effect::log"` target,
/// projecting `effect.target`, `effect.trace_id`, `effect.span_id`, `effect.parent_span_id`,
/// `effect.kind`, and structured redacted annotations from `PreparedTraceContext` / entered `OtelContext`.
fn emit_prepared_tracing_event(level: LogLevel, message: &str, context: &PreparedTraceContext) {
    let current = opentelemetry::Context::current();
    let hex = StackHexIds::from_otel_context(&current);
    let get = |k: &str| context.get(k).filter(|v| !v.is_empty());
    let meta = ProjectedOtelLogMeta {
        target: get("effect.target").unwrap_or(module_path!()),
        trace_id: get("effect.trace_id").or_else(|| hex.trace_id_opt()),
        span_id: get("effect.span_id").or_else(|| hex.span_id_opt()),
        parent_span_id: get("effect.parent_span_id").or_else(|| hex.parent_span_id_opt()),
        kind: get("effect.kind"),
        event_name: get("effect.event"),
    };
    let extra = PreparedAnnotationsDisplay(context);
    let extra_val = extra.has_entries().then(|| tracing::field::display(&extra));
    emit_structured_effect_log(level, &meta, message, extra_val.as_ref());
}

/// Peek the optional static `(target, kind)` hints from the thread-local pending span options.
fn pending_span_hints() -> (Option<&'static str>, Option<&'static str>) {
    PENDING_OPTIONS.with(|cell| {
        let current = cell.take();
        let hints = match current.as_ref() {
            Some(PendingOptions::Ordinary(opts)) => (None, Some(kind_name(&opts.kind))),
            Some(PendingOptions::Prepared(prep)) => (None, Some(kind_name(&prep.kind))),
            Some(PendingOptions::Child(child)) => (Some(child.target), Some(kind_name(&child.kind))),
            None => (None, None),
        };
        cell.set(current);
        hints
    })
}

/// Retain a handle to the span-start options staged for the current synchronous native span start.
fn pending_options() -> Result<Option<PendingOptions>, MemoryError> {
    PENDING_OPTIONS.with(|cell| {
        let current = cell.take();
        let cloned = current.as_ref().map(PendingOptions::try_clone).transpose();
        cell.set(current);
        cloned
    })
}

/// Guards restore thread-local bridge state, then `OTel`, then native span/dispatch before a poll returns.
struct OtelPollScope {
    /// Thread-local bridge attachment and pending options restored first.
    bridge: Option<BridgeGuard>,
    /// The native context guard is thread-bound and never retained in a future.
    context: Option<opentelemetry::ContextGuard>,
    /// Existing tracing adapter's span and dispatcher guards.
    tracing: NativePollScope,
}

/// Instrumentation selected after a diagnostic-only native failure.
struct Uninstrumented;
impl PollInstrumentation for Uninstrumented {
    /// Enter the selected native trace scope for one poll and restore the previous dispatch afterward.
    fn with_scope(&self, _: &TraceContext, poll: &mut dyn FnMut()) -> Result<(), Defect> {
        poll();
        Ok(())
    }
}

/// Concise instrumentation reports retention refusal through its existing
/// diagnostic channel while preserving the application's terminal outcome.
fn selected_instrumentation<I: PollInstrumentation>(
    backend: &OtelBackend,
    selected: Result<I, MemoryError>,
) -> Arc<dyn PollInstrumentation> {
    match selected {
        Ok(selected) => Arc::new(selected),
        Err(error) => {
            backend.record_failure(NativeError::Memory(error).into_defect());
            Arc::new(Uninstrumented)
        }
    }
}

impl PollInstrumentation for OtelBackend {
    /// Enter this execution's native span and immutable distributed context.
    fn with_scope(&self, trace: &TraceContext, poll: &mut dyn FnMut()) -> Result<(), Defect> {
        let _guard = self.poll_scope(trace, None)?;
        poll();
        Ok(())
    }
}

/// A concrete stack guard for the prepared runtime's selected poll hook.
#[doc(hidden)]
pub struct PreparedOtelPollScope {
    /// Thread-local bridge attachment guard restored before native context exit.
    _bridge: Option<BridgeGuard>,
    /// Native context entry retained for the current poll.
    _context: Option<opentelemetry::ContextGuard>,
    /// Native tracing scope guard retained for this poll.
    _tracing: Option<NativePollScope>,
}

impl PollScope for PreparedOtelPollScope {}
impl PreparedPollHook for OtelBackend {
    /// Scope guard restoring the previously entered native context when dropped.
    type Guard<'a> = PreparedOtelPollScope;

    /// Enter this adapter’s selected native context and return its restoration guard.
    fn enter<'a>(
        &'a self,
        trace: Option<&'a PreparedTraceContext>,
    ) -> Result<Self::Guard<'a>, Defect> {
        self.poll_scope_prepared(trace, None)
    }

    /// Enter the ordinary Effect trace context and return the guard that restores its native scope.
    fn enter_ordinary<'a>(&'a self, trace: &'a TraceContext) -> Result<Self::Guard<'a>, Defect> {
        let guard = self.poll_scope(trace, None)?;
        Ok(PreparedOtelPollScope {
            _bridge: guard.bridge,
            _context: guard.context,
            _tracing: Some(guard.tracing),
        })
    }
}

/// One span's configuration attachment; nested spans cannot inherit pending options.
struct SpanInstrumentation {
    /// Environment-selected bridge shared for the execution.
    backend: OtelBackend,
    /// Parent local ID selects the pre-start transition only.
    parent: Option<SpanId>,
    /// Configuration is immutable and shared, without payload clones.
    options: Arc<SpanOptions>,
}
impl PollInstrumentation for SpanInstrumentation {
    /// Attach pending metadata only when the new span is being created.
    fn with_scope(&self, trace: &TraceContext, poll: &mut dyn FnMut()) -> Result<(), Defect> {
        if trace.span != self.parent {
            return self.backend.with_scope(trace, poll);
        }
        let _guard = self.backend.poll_scope(
            trace,
            Some(PendingOptions::Ordinary(Arc::clone(&self.options))),
        )?;
        poll();
        Ok(())
    }
}

/// Prepared poll hook attaching `SpanOptions` without allocating `Arc<dyn PollInstrumentation>`.
enum PreparedSpanOptions {
    /// Fast path when no attributes or links are attached (zero `Arc<SpanOptions>`).
    Inline {
        /// SDK span kind.
        kind: opentelemetry::trace::SpanKind,
        /// Optional explicit remote/detached parent.
        parent: Option<OtelContext>,
    },
    /// Shared `SpanOptions` carrying caller-supplied attributes or links.
    Shared(Arc<SpanOptions>),
    /// Child span options carrying explicit target, kind, and shared immutable attributes.
    Child {
        /// Explicit target override for `FilterSinkLayer` and `effect.target`.
        target: &'static str,
        /// SDK span kind.
        kind: opentelemetry::trace::SpanKind,
        /// Shared immutable initial attributes slice.
        attributes: Arc<[KeyValue]>,
    },
}

impl PreparedSpanOptions {
    /// Project into pending thread-local options for span start.
    fn pending(&self) -> PendingOptions {
        match self {
            Self::Inline { kind, parent } => PendingOptions::Prepared(PreparedPendingSpan {
                kind: kind.clone(),
                parent: parent.clone(),
                record: None,
                use_record_name: false,
            }),
            Self::Shared(options) => PendingOptions::Ordinary(Arc::clone(options)),
            Self::Child {
                target,
                kind,
                attributes,
            } => PendingOptions::Child(ChildPendingSpan {
                target,
                kind: kind.clone(),
                attributes: Arc::clone(attributes),
            }),
        }
    }

    /// Cheaply clone this options descriptor for hook re-entry.
    fn clone_shared(&self) -> Self {
        match self {
            Self::Inline { kind, parent } => Self::Inline {
                kind: kind.clone(),
                parent: parent.clone(),
            },
            Self::Shared(shared) => Self::Shared(Arc::clone(shared)),
            Self::Child {
                target,
                kind,
                attributes,
            } => Self::Child {
                target,
                kind: kind.clone(),
                attributes: Arc::clone(attributes),
            },
        }
    }
}

/// Concrete `PreparedPollHook` used by `Otel::span_in`.
struct PreparedSpanHook {
    /// Environment-selected bridge retained for this span run.
    backend: OtelBackend,
    /// Enclosing local span ID matching only the pre-start transition.
    parent: Option<SpanId>,
    /// Span options attached only while starting the child span.
    options: PreparedSpanOptions,
}

impl PreparedPollHook for PreparedSpanHook {
    type Guard<'a> = PreparedOtelPollScope;

    fn enter<'a>(
        &'a self,
        trace: Option<&'a PreparedTraceContext>,
    ) -> Result<Self::Guard<'a>, Defect> {
        let pending = if trace.and_then(PreparedTraceContext::span)
            == self.parent.as_ref().map(SpanId::as_str)
        {
            Some(self.options.pending())
        } else {
            None
        };
        self.backend.poll_scope_prepared(trace, pending)
    }

    fn enter_ordinary<'a>(&'a self, trace: &'a TraceContext) -> Result<Self::Guard<'a>, Defect> {
        let pending = if trace.span == self.parent {
            Some(self.options.pending())
        } else {
            None
        };
        let guard = self.backend.poll_scope(trace, pending)?;
        Ok(PreparedOtelPollScope {
            _bridge: guard.bridge,
            _context: guard.context,
            _tracing: Some(guard.tracing),
        })
    }
}

/// Concrete `PreparedPollHook` carrying a single pre-staged regional `SharedSignalRecord`
/// and returning its buffer slot to `PreparedSignals` immediately after span start.
#[cfg(feature = "server")]
struct PreparedStagedSpanHook {
    /// Environment-selected bridge retained for this span run.
    backend: OtelBackend,
    /// Enclosing local span ID matching only the pre-start transition.
    parent: Option<SpanId>,
    /// SDK span kind for the started span.
    kind: opentelemetry::trace::SpanKind,
    /// Optional explicit parent overriding the inherited context.
    parent_context: Option<OtelContext>,
    /// One-shot staged record released as soon as the span-start poll completes.
    record: MetadataLock<Option<SharedSignalRecord>>,
}

#[cfg(feature = "server")]
impl PreparedStagedSpanHook {
    /// Take the staged record on the pre-start transition so its regional slot returns
    /// to `PreparedSignals` immediately once the span starts.
    fn take_pending(&self) -> PendingOptions {
        PendingOptions::Prepared(PreparedPendingSpan {
            kind: self.kind.clone(),
            parent: self.parent_context.clone(),
            record: self.record.with(Option::take),
            use_record_name: true,
        })
    }
}

#[cfg(feature = "server")]
impl PreparedPollHook for PreparedStagedSpanHook {
    type Guard<'a> = PreparedOtelPollScope;

    fn enter<'a>(
        &'a self,
        trace: Option<&'a PreparedTraceContext>,
    ) -> Result<Self::Guard<'a>, Defect> {
        let pending = if trace.and_then(PreparedTraceContext::span)
            == self.parent.as_ref().map(SpanId::as_str)
        {
            Some(self.take_pending())
        } else {
            None
        };
        self.backend.poll_scope_prepared(trace, pending)
    }

    fn enter_ordinary<'a>(&'a self, trace: &'a TraceContext) -> Result<Self::Guard<'a>, Defect> {
        let pending = if trace.span == self.parent {
            Some(self.take_pending())
        } else {
            None
        };
        let guard = self.backend.poll_scope(trace, pending)?;
        Ok(PreparedOtelPollScope {
            _bridge: guard.bridge,
            _context: guard.context,
            _tracing: Some(guard.tracing),
        })
    }
}

/// Selects the `OTel` bridge through the single application environment `R`.
/// Implementations expose `otel().tracer()` as the same environment's core tracer.
pub trait HasOtel: HasTracer + HasClock {
    /// Borrow the selected bridge; no global provider discovery occurs.
    fn otel(&self) -> &OtelBackend;
}

/// Typed Effect operations; concise signals are lazy and diagnostic-only.
pub struct Otel;
impl Otel {
    /// Install the environment's poll bridge around ordinary Effects and `span!`.
    /// This preserves the interpreter and typed exit, including ordered cleanup.
    pub fn instrument<A, E, R>(program: Effect<A, E, R>) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        effect! {
            poll_instrumentation;
            program: program,
            select: |env: &R| selected_instrumentation(env.otel(), selected_backend(env)),
        }
    }

    /// Install the environment's prepared poll hook framed in `storage` without
    /// allocating global-heap `Effect` or `Arc<dyn PollInstrumentation>` owners.
    pub fn instrument_in<A, E, R>(
        storage: &EffectConstruction<R, E>,
        program: Effect<A, E, R>,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        program.with_prepared_poll_instrumentation(storage, selected_backend::<R>)
    }

    /// Lower the convenience DSL to the exact `Effect::with_span` lifetime path.
    /// Metadata is shared configuration; business values/errors need no Clone.
    pub fn span<A, E, R>(
        name: impl Into<Arc<str>>,
        options: SpanOptions,
        program: Effect<A, E, R>,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let name = name.into();
        let options = Arc::new(options);
        effect! {
            bind;
            program: effect! { trace_context; },
            body: move |trace: TraceContext| {
                let parent = trace.span;
                let options = Arc::clone(&options);
                otel! {
                    instrumented_span;
                    name: Arc::clone(&name),
                    program: program.clone(),
                    select: move |env: &R| {
                        selected_instrumentation(env.otel(), selected_backend(env).map(|backend| SpanInstrumentation {
                            backend,
                            parent: parent.clone(),
                            options: Arc::clone(&options),
                        }))
                    },
                }
            },
        }
    }

    /// Exact compiler-derived recipe-frame `Layout` for the `PreparedPollHook` installed by
    /// [`Self::span_in`].
    #[must_use]
    pub const fn span_hook_frame_layout() -> Layout {
        Layout::new::<PreparedSpanHook>()
    }

    /// Framed prepared counterpart of [`Self::span`] drawing recipe and poll-hook
    /// storage exclusively from `storage`.
    pub fn span_in<A, E, R>(
        storage: &EffectConstruction<R, E>,
        name: impl Into<Arc<str>>,
        options: SpanOptions,
        program: Effect<A, E, R>,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let inner_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let name = name.into();
        let options = if options.attributes.is_empty() && options.links.is_empty() {
            PreparedSpanOptions::Inline {
                kind: options.kind,
                parent: options.parent,
            }
        } else {
            PreparedSpanOptions::Shared(Arc::new(options))
        };
        let parent_span = effect_future! {
            exit_with_context;
            storage: storage,
            body: move |_: Arc<R>, native| {
                let exit = match native.trace() {
                    Ok(trace) => Exit::Success(trace.span.clone()),
                    Err(error) => Exit::Die(Defect::from(error)),
                };
                std::future::ready(exit)
            },
        };
        effect! {
            bind;
            storage: storage,
            program: parent_span,
            body: move |parent: Option<SpanId>| {
                let program = match program.try_clone_recipe() {
                    Ok(program) => program,
                    Err(error) => return Effect::construction_refused(&inner_storage, error),
                };
                let options = options.clone_shared();
                effect_tracing::with_span_in(
                    &inner_storage,
                    Arc::clone(&name),
                    program,
                    move |env: &R| {
                        let hook_options = options.clone_shared();
                        selected_backend(env).map(|backend| PreparedSpanHook {
                            backend,
                            parent: parent.clone(),
                            options: hook_options,
                        })
                    },
                )
            },
        }
    }

    /// Framed child span carrying an explicit `target`, [`opentelemetry::trace::SpanKind`], and
    /// initial attributes, automatically classifying the terminal [`Exit`] of `program` onto
    /// the live span before close:
    /// - `Exit::Success(_)` -> `Status::Ok`
    /// - `Exit::Fail(_)` -> `error.type` + `Status::Error`
    /// - `Exit::Die(defect)` -> `exception.type` + `Status::Error`
    /// - `Exit::Interrupted` -> `cancelled = true`
    /// - `Exit::FinalizationFailed(cf)` -> `cleanup.failures = <n>` + `Status::Error`
    pub fn child_span_in<A, E, R>(
        storage: &EffectConstruction<R, E>,
        name: impl Into<Arc<str>>,
        target: &'static str,
        kind: opentelemetry::trace::SpanKind,
        attributes: impl Into<Arc<[KeyValue]>>,
        program: Effect<A, E, R>,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let inner_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let name = name.into();
        let options = PreparedSpanOptions::Child {
            target,
            kind,
            attributes: attributes.into(),
        };
        let parent_span = effect_future! {
            exit_with_context;
            storage: storage,
            body: move |_: Arc<R>, native| {
                let exit = match native.trace() {
                    Ok(trace) => Exit::Success(trace.span.clone()),
                    Err(error) => Exit::Die(Defect::from(error)),
                };
                std::future::ready(exit)
            },
        };
        effect! {
            bind;
            storage: storage,
            program: parent_span,
            body: move |parent: Option<SpanId>| {
                let body_program = match program.try_clone_recipe() {
                    Ok(program) => program,
                    Err(error) => return Effect::construction_refused(&inner_storage, error),
                };
                let observed = effect_future! {
                    exit_with_context;
                    storage: &inner_storage,
                    body: move |env: Arc<R>, native| {
                        let cloned = body_program.try_clone_recipe();
                        async move {
                            let inner = match cloned {
                                Ok(inner) => inner,
                                Err(error) => return Exit::Die(Defect::from(error)),
                            };
                            let trace_snapshot = native.trace().and_then(TraceContext::try_clone);
                            let exit = native.run(inner, Arc::clone(&env)).await;
                            if let Ok(trace) = trace_snapshot {
                                let backend = env.otel();
                                backend.diagnose(|| classify_exit_on_span(backend, &trace, &exit));
                            }
                            exit
                        }
                    },
                };
                let options = options.clone_shared();
                effect_tracing::with_span_in(
                    &inner_storage,
                    Arc::clone(&name),
                    observed,
                    move |env: &R| {
                        let hook_options = options.clone_shared();
                        selected_backend(env).map(|backend| PreparedSpanHook {
                            backend,
                            parent: parent.clone(),
                            options: hook_options,
                        })
                    },
                )
            },
        }
    }

    /// Framed prepared span backed by an already-staged regional `SharedSignalRecord`
    /// (zero per-request `Arc<SpanOptions>`, `Vec<KeyValue>`, or `Arc<dyn PollInstrumentation>`).
    #[cfg(feature = "server")]
    pub(crate) fn span_staged_in<A, E, R>(
        storage: &EffectConstruction<R, E>,
        core_name: Arc<str>,
        kind: opentelemetry::trace::SpanKind,
        parent_context: Option<OtelContext>,
        record: SharedSignalRecord,
        program: Effect<A, E, R>,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let inner_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let parent_span = effect_future! {
            exit_with_context;
            storage: storage,
            body: move |_: Arc<R>, native| {
                let exit = match native.trace() {
                    Ok(trace) => Exit::Success(trace.span.clone()),
                    Err(error) => Exit::Die(Defect::from(error)),
                };
                std::future::ready(exit)
            },
        };
        let staged = MetadataLock::new(Some(record));
        effect! {
            bind;
            storage: storage,
            program: parent_span,
            body: move |parent: Option<SpanId>| {
                let program = match program.try_clone_recipe() {
                    Ok(program) => program,
                    Err(error) => return Effect::construction_refused(&inner_storage, error),
                };
                let kind = kind.clone();
                let parent_context = parent_context.clone();
                let record = staged.with(|slot| slot.as_ref().map(SharedSignalRecord::try_clone).transpose());
                let record = match record {
                    Ok(record) => MetadataLock::new(record),
                    Err(error) => return Effect::construction_refused(&inner_storage, error),
                };
                effect_tracing::with_span_in(
                    &inner_storage,
                    Arc::clone(&core_name),
                    program,
                    move |env: &R| {
                        let hook_record = record
                            .with(|slot| slot.as_ref().map(SharedSignalRecord::try_clone).transpose())?;
                        selected_backend(env).map(|backend| PreparedStagedSpanHook {
                            backend,
                            parent: parent.clone(),
                            kind: kind.clone(),
                            parent_context: parent_context.clone(),
                            record: MetadataLock::new(hook_record),
                        })
                    },
                )
            },
        }
    }

    /// Capture detached flags/tracestate/baggage from the current poll attachment.
    /// Use inside `instrument`, `otel!`, or `envelope`; the native thread guard is
    /// supplied by the environment's bridge and never used to discover a provider.
    pub fn current_context<E, R>() -> Effect<OtelContext, E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        effect! {
            let trace = effect! { trace_context; }?;
            let result = service! {
                env |env: &R| { env.otel().current_otel_context(&trace) },
            }?;
            match result {
                Ok(context) => context,
                Err(defect) => effect::effect_die! { defect: defect, }?,
            }
        }
    }

    /// Framed counterpart of [`Self::current_context`] drawing storage from `storage`.
    pub fn current_context_in<E, R>(storage: &EffectConstruction<R, E>) -> Effect<OtelContext, E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        effect_future! {
            exit_with_context;
            storage: storage,
            body: move |env: Arc<R>, native| {
                let exit = match native.trace() {
                    Ok(trace) => match env.otel().current_otel_context(trace) {
                        Ok(context) => Exit::Success(context),
                        Err(defect) => Exit::Die(defect),
                    },
                    Err(error) => Exit::Die(Defect::from(error)),
                };
                std::future::ready(exit)
            },
        }
    }

    /// Attach a detached context for a lexical boundary without changing `R`.
    /// The inherited local span is cleared for this detached boundary; the caller's
    /// local context and instrumentation are restored by core continuation tags.
    pub fn envelope<A, E, R>(context: OtelContext, program: Effect<A, E, R>) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        effect! {
        bind;
        program: effect! { trace_context; },
        body: move |mut trace: TraceContext| {
            trace.span = None;
            let context = context.clone();
            effect! {
                with_trace_context;
                program: effect! {
                    poll_instrumentation;
                    program: program.clone(),
                    select: move |env: &R| selected_instrumentation(env.otel(), env.otel().with_context(context.clone())),
                },
                context: trace,
            }
        },
        }
    }

    /// Framed counterpart of [`Self::envelope`] drawing recipe and poll-hook
    /// storage exclusively from `storage`.
    pub fn envelope_in<A, E, R>(
        storage: &EffectConstruction<R, E>,
        context: OtelContext,
        program: Effect<A, E, R>,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let inner_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let detached_trace = effect_future! {
            exit_with_context;
            storage: storage,
            body: move |_: Arc<R>, native| {
                let exit = match native.trace().and_then(TraceContext::try_clone) {
                    Ok(mut trace) => {
                        trace.span = None;
                        Exit::Success(trace)
                    }
                    Err(error) => Exit::Die(Defect::from(error)),
                };
                std::future::ready(exit)
            },
        };
        effect! {
            bind;
            storage: storage,
            program: detached_trace,
            body: move |trace: TraceContext| {
                let context = context.clone();
                let program = match program.try_clone_recipe() {
                    Ok(program) => program,
                    Err(error) => return Effect::construction_refused(&inner_storage, error),
                };
                program
                    .with_prepared_poll_instrumentation(&inner_storage, move |env: &R| {
                        env.otel().with_context(context.clone())
                    })
                    .with_trace_context_with_storage(&inner_storage, trace)
            },
        }
    }

    /// Scope baggage updates while retaining the same live local span.
    /// Native W3C baggage validation/bounds apply; entries are explicit propagation
    /// metadata and the caller owns their disclosure/redaction policy.
    pub fn with_baggage<A, E, R>(
        entries: Vec<opentelemetry::baggage::KeyValueMetadata>,
        program: Effect<A, E, R>,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let entries = Arc::new(entries);
        effect! {
        bind;
        program: otel! { current_context; },
        body: move |context| {
                   let next = context.with_baggage(entries.iter().cloned());
                   effect! {
                       poll_instrumentation;
                       program: program.clone(),
                       select: move |env: &R| selected_instrumentation(env.otel(), env.otel().with_context(next.clone())),
                   }
               },
        }
    }

    /// Framed counterpart of [`Self::with_baggage`] drawing storage from `storage`.
    pub fn with_baggage_in<A, E, R>(
        storage: &EffectConstruction<R, E>,
        entries: Vec<opentelemetry::baggage::KeyValueMetadata>,
        program: Effect<A, E, R>,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let inner_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        effect! {
            bind;
            storage: storage,
            program: Self::current_context_in(storage),
            body: move |context| {
                let next = context.with_baggage(entries.iter().cloned());
                let program = match program.try_clone_recipe() {
                    Ok(program) => program,
                    Err(error) => return Effect::construction_refused(&inner_storage, error),
                };
                program.with_prepared_poll_instrumentation(&inner_storage, move |env: &R| {
                    env.otel().with_context(next.clone())
                })
            },
        }
    }

    /// Run a checked native callback; missing layers/live spans are typed errors.
    pub fn use_span<A, R>(
        action: impl Fn(&tracing::Span) -> Result<A, NativeError> + Send + Sync + 'static,
    ) -> Effect<A, NativeError, R>
    where
        A: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let action = Arc::new(action);
        effect! {
            bind;
            program: effect! { trace_context; },
            body: move |trace: TraceContext| {
                let action = Arc::clone(&action);
                effect! {
                    bind;
                    program: service! {
                        env: move |env: &R| env.otel().with_native(&trace, |span| action(span)),
                    },
                    body: |result| effect::effect_from_result! { once; result: result, },
                }
            },
        }
    }

    /// Framed counterpart of [`Self::use_span`] drawing storage from `storage`.
    pub fn use_span_in<A, R>(
        storage: &EffectConstruction<R, NativeError>,
        action: impl Fn(&tracing::Span) -> Result<A, NativeError> + Send + Sync + 'static,
    ) -> Effect<A, NativeError, R>
    where
        A: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        effect_future! {
            exit_with_context;
            storage: storage,
            body: move |env: Arc<R>, native| {
                let exit = match native.trace() {
                    Ok(trace) => match env.otel().with_native(trace, &action) {
                        Ok(value) => Exit::Success(value),
                        Err(error) => Exit::Fail(error),
                    },
                    Err(error) => Exit::Fail(NativeError::Memory(error)),
                };
                std::future::ready(exit)
            },
        }
    }

    /// Perform native provider access as a checked lazy Effect.
    /// The callback receives host-owned handles, with lifecycle admission checked.
    pub fn use_providers<A, R>(
        action: impl Fn(&BorrowedProviders) -> Result<A, NativeError> + Send + Sync + 'static,
    ) -> Effect<A, NativeError, R>
    where
        A: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        effect! {
            bind;
            program: service! {
                env: move |env: &R| {
                    let providers = &env.otel().providers;
                    let _permit = providers.admit()?;
                    catch_unwind(AssertUnwindSafe(|| action(providers)))
                        .map_err(|panic| NativeError::Native(Defect::from_panic(panic)))?
                },
            },
            body: |result| effect::effect_from_result! { once; result: result, },
        }
    }

    /// Framed counterpart of [`Self::use_providers`] drawing storage from `storage`.
    pub fn use_providers_in<A, R>(
        storage: &EffectConstruction<R, NativeError>,
        action: impl Fn(&BorrowedProviders) -> Result<A, NativeError> + Send + Sync + 'static,
    ) -> Effect<A, NativeError, R>
    where
        A: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let inner_storage = match storage.try_clone() {
            Ok(storage) => storage,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let evaluated = service! {
            storage: storage,
            env: move |env: &R| {
                let providers = &env.otel().providers;
                let _permit = providers.admit()?;
                catch_unwind(AssertUnwindSafe(|| action(providers)))
                    .map_err(|panic| NativeError::Native(Defect::from_panic(panic)))?
            },
        };
        effect! {
            bind;
            storage: storage,
            program: evaluated,
            body: move |result| effect::effect_from_result! {
                once;
                storage: &inner_storage,
                result: result,
            },
        }
    }

    /// Add a typed string/bool/i64/f64 attribute when this statement is reached.
    pub fn attribute<E, R>(
        key: impl Into<opentelemetry::Key>,
        value: impl Into<Value>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let value = KeyValue::new(key, value);
        best_effort(move |backend, trace| emit_attribute(backend, trace, &value))
    }

    /// Framed counterpart of [`Self::attribute`] drawing storage from `storage`.
    pub fn attribute_in<E, R>(
        storage: &EffectConstruction<R, E>,
        key: impl Into<opentelemetry::Key>,
        value: impl Into<Value>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let value = KeyValue::new(key, value);
        best_effort_in(storage, move |backend, trace| {
            emit_attribute(backend, trace, &value)
        })
    }

    /// String shorthand for the typed attribute operation, with lazy emission.
    pub fn tag<E, R>(
        key: impl Into<opentelemetry::Key>,
        value: impl Into<String>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        otel! { attribute; key: key, value: value.into(), }
    }

    /// Framed counterpart of [`Self::tag`] drawing storage from `storage`.
    pub fn tag_in<E, R>(
        storage: &EffectConstruction<R, E>,
        key: impl Into<opentelemetry::Key>,
        value: impl Into<String>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        Self::attribute_in(storage, key, value.into())
    }

    /// Emit a native boolean without string conversion.
    pub fn tag_bool<E, R>(key: impl Into<opentelemetry::Key>, value: bool) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        otel! { attribute; key: key, value: value, }
    }

    /// Framed counterpart of [`Self::tag_bool`] drawing storage from `storage`.
    pub fn tag_bool_in<E, R>(
        storage: &EffectConstruction<R, E>,
        key: impl Into<opentelemetry::Key>,
        value: bool,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        Self::attribute_in(storage, key, value)
    }

    /// Emit the SDK's exact signed 64-bit integer representation.
    pub fn tag_int<E, R>(key: impl Into<opentelemetry::Key>, value: i64) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        otel! { attribute; key: key, value: value, }
    }

    /// Framed counterpart of [`Self::tag_int`] drawing storage from `storage`.
    pub fn tag_int_in<E, R>(
        storage: &EffectConstruction<R, E>,
        key: impl Into<opentelemetry::Key>,
        value: i64,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        Self::attribute_in(storage, key, value)
    }

    /// Emit a native floating point attribute, preserving numeric kind.
    pub fn tag_number<E, R>(key: impl Into<opentelemetry::Key>, value: f64) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        otel! { attribute; key: key, value: value, }
    }

    /// Framed counterpart of [`Self::tag_number`] drawing storage from `storage`.
    pub fn tag_number_in<E, R>(
        storage: &EffectConstruction<R, E>,
        key: impl Into<opentelemetry::Key>,
        value: f64,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        Self::attribute_in(storage, key, value)
    }

    /// Emit a trace event only, without also creating an equivalent log record.
    pub fn event<E, R>(name: impl Into<Arc<str>>) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        otel! { event; name: name, attributes: Vec::new(), }
    }

    /// Framed counterpart of [`Self::event`] drawing storage from `storage`.
    pub fn event_in<E, R>(
        storage: &EffectConstruction<R, E>,
        name: impl Into<Arc<str>>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        otel! { event; storage: storage, name: name, attributes: Vec::new(), }
    }

    /// Emit typed redacted event attributes with SDK time, never core epoch guesses.
    pub fn event_with<E, R>(
        name: impl Into<Arc<str>>,
        attributes: Vec<KeyValue>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let name = name.into();
        best_effort(move |backend, trace| emit_event(backend, trace, &name, &attributes))
    }

    /// Framed counterpart of [`Self::event_with`] drawing storage from `storage`.
    pub fn event_with_in<E, R>(
        storage: &EffectConstruction<R, E>,
        name: impl Into<Arc<str>>,
        attributes: Vec<KeyValue>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let name = name.into();
        best_effort_in(storage, move |backend, trace| {
            emit_event(backend, trace, &name, &attributes)
        })
    }

    /// Apply an explicitly selected native status; success does not overwrite it.
    pub fn status<E, R>(status: opentelemetry::trace::Status) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        best_effort(move |backend, trace| emit_status(backend, trace, &status))
    }

    /// Framed counterpart of [`Self::status`] drawing storage from `storage`.
    pub fn status_in<E, R>(
        storage: &EffectConstruction<R, E>,
        status: opentelemetry::trace::Status,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        best_effort_in(storage, move |backend, trace| {
            emit_status(backend, trace, &status)
        })
    }

    /// Link another distributed operation with typed attributes and native identity.
    pub fn link<E, R>(link: opentelemetry::trace::Link) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        best_effort(move |backend, trace| emit_link(backend, trace, &link))
    }

    /// Framed counterpart of [`Self::link`] drawing storage from `storage`.
    pub fn link_in<E, R>(
        storage: &EffectConstruction<R, E>,
        link: opentelemetry::trace::Link,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        best_effort_in(storage, move |backend, trace| {
            emit_link(backend, trace, &link)
        })
    }

    /// Submit a core metric sample as diagnostic-only telemetry at this position.
    /// Explicit checked metrics remain available through `MetricRecorder`.
    pub fn record_metric<E, R>(sample: effect::MetricSample) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        best_effort_without_trace(move |backend| record_metric_sample(backend, &sample))
    }

    /// Framed counterpart of [`Self::record_metric`] drawing storage from `storage`.
    pub fn record_metric_in<E, R>(
        storage: &EffectConstruction<R, E>,
        sample: effect::MetricSample,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        best_effort_without_trace_in(storage, move |backend| {
            record_metric_sample(backend, &sample)
        })
    }

    /// Best-effort unsigned count using the selected metric policy for its units.
    /// Name validation and emission occur only when reached; native registry
    /// compatibility/cardinality constraints are unchanged. This short form has
    /// no labels; use `record_metric` for an explicit core descriptor/label set.
    pub fn count<E, R>(name: impl Into<Arc<str>>, value: u64) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let name = name.into();
        best_effort_without_trace(move |backend| record_count(backend, &name, value))
    }

    /// Framed counterpart of [`Self::count`] drawing storage from `storage`.
    pub fn count_in<E, R>(
        storage: &EffectConstruction<R, E>,
        name: impl Into<Arc<str>>,
        value: u64,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let name = name.into();
        best_effort_without_trace_in(storage, move |backend| record_count(backend, &name, value))
    }

    /// Emit a redacted application log through the official appender only.
    pub fn log<E, R>(level: LogLevel, message: impl Into<Arc<str>>) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let message = message.into();
        best_effort(move |backend, trace| backend.emit_log(level, &message, trace))
    }

    /// Framed counterpart of [`Self::log`] drawing storage from `storage`.
    pub fn log_in<E, R>(
        storage: &EffectConstruction<R, E>,
        level: LogLevel,
        message: impl Into<Arc<str>>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let message = message.into();
        best_effort_in(storage, move |backend, trace| {
            backend.emit_log(level, &message, trace)
        })
    }

    /// Framed structured log operation emitting a typed event against the live span context.
    ///
    /// Fast-rejects via [`OtelBackend::allows`] before acquiring any lock or redacting
    /// attributes when `(target, level)` is disabled.
    pub fn log_with_in<E, R>(
        storage: &EffectConstruction<R, E>,
        level: LogLevel,
        target: &'static str,
        event_name: &'static str,
        attributes: impl Into<Arc<[KeyValue]>>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        let attributes: Arc<[KeyValue]> = attributes.into();
        let tracing_level = log_level_to_tracing_level(level);
        best_effort_in(storage, move |backend, trace| {
            if !backend.allows(target, tracing_level) {
                return Ok(());
            }
            let ctx = backend
                .current_otel_context(trace)
                .map_err(NativeError::Native)?;
            let ctx_opt = ctx.span_context().is_valid().then_some(ctx);
            backend.emit_structured_log_prepared(
                tracing_level,
                target,
                event_name,
                &attributes,
                ctx_opt.as_ref(),
            )
        })
    }
}

/// Safe static exception type label derived from [`Defect::kind`] without leaking raw payloads.
const fn defect_exception_type(defect: &Defect) -> &'static str {
    if defect.memory_error().is_some() {
        return "effect.memory_error";
    }
    match defect.kind() {
        DefectKind::CallbackPanic => "effect.panic",
        DefectKind::Custom => "effect.defect",
        DefectKind::Library(_) => "effect.library_defect",
    }
}

/// Automatically classify a terminal [`Exit`] onto the currently active child span before close.
fn classify_exit_on_span<A, E>(
    backend: &OtelBackend,
    trace: &TraceContext,
    exit: &Exit<A, E>,
) -> Result<(), NativeError> {
    match exit {
        Exit::Success(_) => emit_status(backend, trace, &opentelemetry::trace::Status::Ok),
        Exit::Fail(_) => {
            emit_attribute(
                backend,
                trace,
                &KeyValue::new("error.type", std::any::type_name::<E>()),
            )?;
            emit_status(
                backend,
                trace,
                &opentelemetry::trace::Status::error("failed"),
            )
        }
        Exit::Die(defect) => {
            emit_attribute(
                backend,
                trace,
                &KeyValue::new("exception.type", defect_exception_type(defect)),
            )?;
            emit_status(
                backend,
                trace,
                &opentelemetry::trace::Status::error("defected"),
            )
        }
        Exit::Interrupted => {
            emit_attribute(backend, trace, &KeyValue::new("cancelled", true))?;
            let _ = backend.with_native(trace, |span| {
                mirror_span_meta_status(span, "cancelled");
                Ok(())
            });
            Ok(())
        }
        Exit::FinalizationFailed(details) => {
            let count = 1_usize.saturating_add(details.rest.len());
            emit_attribute(
                backend,
                trace,
                &KeyValue::new("cleanup.failures", i64::try_from(count).unwrap_or(i64::MAX)),
            )?;
            match &details.primary {
                PrimaryOutcome::Succeeded => {}
                PrimaryOutcome::Failed(_) => {
                    emit_attribute(
                        backend,
                        trace,
                        &KeyValue::new("error.type", std::any::type_name::<E>()),
                    )?;
                }
                PrimaryOutcome::Defected(defect) => {
                    emit_attribute(
                        backend,
                        trace,
                        &KeyValue::new("exception.type", defect_exception_type(defect)),
                    )?;
                }
                PrimaryOutcome::WasInterrupted => {
                    emit_attribute(backend, trace, &KeyValue::new("cancelled", true))?;
                }
            }
            emit_status(
                backend,
                trace,
                &opentelemetry::trace::Status::error("finalization_failed"),
            )
        }
    }
}

/// Emit one typed attribute on the live span through prepared or ordinary redaction.
fn emit_attribute(
    backend: &OtelBackend,
    trace: &TraceContext,
    value: &KeyValue,
) -> Result<(), NativeError> {
    let source = std::slice::from_ref(value);
    let sink = backend.active_filter_sink();
    if let Some(prepared) = &backend.prepared {
        let record = prepared.value().stage("", source, &[])?;
        let (_, mut groups) = record.parts()?;
        let attributes = groups.next()?;
        return backend.with_native(trace, |span| {
            attributes.for_each(|value| {
                mirror_span_meta_kv(span, &value, sink);
                span.set_attribute(value.key, value.value);
            })
        });
    }
    backend.with_native(trace, |span| {
        for value in (backend.redaction.attributes)(source).map_err(NativeError::Native)? {
            mirror_span_meta_kv(span, &value, sink);
            span.set_attribute(value.key, value.value);
        }
        Ok(())
    })
}

/// Emit one trace event on the live span through prepared or ordinary redaction.
fn emit_event(
    backend: &OtelBackend,
    trace: &TraceContext,
    name: &str,
    attributes: &[KeyValue],
) -> Result<(), NativeError> {
    let sink = backend.active_filter_sink();
    if let Some(prepared) = &backend.prepared {
        let record = prepared.value().stage(name, attributes, &[])?;
        let (name, mut groups) = record.parts()?;
        let attributes = groups.next()?;
        return backend.with_native(trace, |span| {
            let native_attrs = attributes.native()?;
            if let Some(sink) = sink {
                let mut staged = StoredAttrs::<SINK_ATTR_ARENA_BYTES, MAX_SINK_ATTRS>::new();
                for kv in &native_attrs {
                    staged.upsert_kv(kv);
                }
                mirror_span_event_to_sink(span, sink, name, &staged);
            }
            span.add_event(name.to_owned(), native_attrs);
            Ok(())
        });
    }
    backend.with_native(trace, |span| {
        let redacted = (backend.redaction.attributes)(attributes).map_err(NativeError::Native)?;
        if let Some(sink) = sink {
            let mut staged = StoredAttrs::<SINK_ATTR_ARENA_BYTES, MAX_SINK_ATTRS>::new();
            for kv in &redacted {
                staged.upsert_kv(kv);
            }
            mirror_span_event_to_sink(span, sink, name, &staged);
        }
        span.add_event(name.to_owned(), redacted);
        Ok(())
    })
}

/// Emit one status update on the live span with redacted error description.
fn emit_status(
    backend: &OtelBackend,
    trace: &TraceContext,
    status: &opentelemetry::trace::Status,
) -> Result<(), NativeError> {
    backend.with_native(trace, |span| {
        let (status, label) = match status {
            opentelemetry::trace::Status::Unset => (opentelemetry::trace::Status::Unset, ""),
            opentelemetry::trace::Status::Ok => (opentelemetry::trace::Status::Ok, "ok"),
            opentelemetry::trace::Status::Error { description } => (
                opentelemetry::trace::Status::error(
                    (backend.redaction.message)(description)
                        .map_err(NativeError::Native)?
                        .to_string(),
                ),
                "error",
            ),
        };
        mirror_span_meta_status(span, label);
        span.set_status(status);
        Ok(())
    })
}

/// Emit one distributed span link on the live span through prepared or ordinary redaction.
fn emit_link(
    backend: &OtelBackend,
    trace: &TraceContext,
    link: &opentelemetry::trace::Link,
) -> Result<(), NativeError> {
    if let Some(prepared) = &backend.prepared {
        let record = prepared.value().stage("", &link.attributes, &[])?;
        let (_, mut groups) = record.parts()?;
        let attributes = groups.next()?;
        return backend.with_native(trace, |span| {
            span.add_link_with_attributes(link.span_context.clone(), attributes.native()?);
            Ok(())
        });
    }
    backend.with_native(trace, |span| {
        span.add_link_with_attributes(
            link.span_context.clone(),
            (backend.redaction.attributes)(&link.attributes).map_err(NativeError::Native)?,
        );
        Ok(())
    })
}

/// Submit one metric sample through the backend's configured metric recorder.
fn record_metric_sample(
    backend: &OtelBackend,
    sample: &effect::MetricSample,
) -> Result<(), NativeError> {
    use effect::MetricRecorder;
    backend
        .metrics
        .record(sample)
        .map_err(|error| NativeError::Native(Defect::new(error.to_string())))
}

/// Submit one unlabeled unsigned counter increment through the backend's metric recorder.
fn record_count(backend: &OtelBackend, name: &Arc<str>, value: u64) -> Result<(), NativeError> {
    use effect::MetricRecorder;
    let name = effect::MetricName::new(Arc::clone(name))
        .map_err(|error| NativeError::Native(Defect::new(error.to_string())))?;
    let descriptor = effect::MetricDescriptor::new(
        name,
        effect::MetricKind::Counter,
        effect::MetricDomain::General,
    );
    let sample = effect::MetricSample::new(
        descriptor,
        effect::MetricLabels::default(),
        effect::MetricValue::Counter(value),
    )
    .map_err(|error| NativeError::Native(Defect::new(error.to_string())))?;
    backend
        .metrics
        .record(&sample)
        .map_err(|error| NativeError::Native(Defect::new(error.to_string())))
}

/// Preserve a lexical detached parent/baggage attachment when selecting a nested
/// bridge. Without this snapshot, a nested `otel!` would fall back to the original
/// environment's base after replacing an enclosing `envelope` instrumentation.
fn selected_backend<R: HasOtel>(env: &R) -> Result<OtelBackend, MemoryError> {
    if is_bridge_attached() {
        let current = opentelemetry::Context::current();
        env.otel().with_context(OtelContext::from_native(&current))
    } else {
        env.otel().try_clone()
    }
}

/// Lift one best-effort signal lazily with the current execution's context.
fn best_effort<E, R>(
    action: impl Fn(&OtelBackend, &TraceContext) -> Result<(), NativeError> + Send + Sync + 'static,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    let action = Arc::new(action);
    effect! {
        bind;
        program: effect! { trace_context; },
        body: move |trace: TraceContext| {
            let action = Arc::clone(&action);
            service! {
                env: move |env: &R| {
                    let backend = env.otel();
                    backend.diagnose(|| action(backend, &trace));
                },
            }
        },
    }
}

/// Lift one best-effort signal lazily framed in `storage` with the current execution's trace context.
fn best_effort_in<E, R>(
    storage: &EffectConstruction<R, E>,
    action: impl Fn(&OtelBackend, &TraceContext) -> Result<(), NativeError> + Send + Sync + 'static,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    effect_future! {
        exit_with_context;
        storage: storage,
        body: move |env: Arc<R>, native| {
            let backend = env.otel();
            match native.trace() {
                Ok(trace) => backend.diagnose(|| action(backend, trace)),
                Err(error) => backend.record_failure(NativeError::Memory(error).into_defect()),
            }
            std::future::ready(Exit::Success(()))
        },
    }
}

/// Lift one best-effort signal lazily without reading or cloning execution trace context.
fn best_effort_without_trace<E, R>(
    action: impl Fn(&OtelBackend) -> Result<(), NativeError> + Send + Sync + 'static,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    service! {
        env: move |env: &R| {
            let backend = env.otel();
            backend.diagnose(|| action(backend));
        },
    }
}

/// Lift one best-effort signal lazily framed in `storage` without reading execution trace context.
fn best_effort_without_trace_in<E, R>(
    storage: &EffectConstruction<R, E>,
    action: impl Fn(&OtelBackend) -> Result<(), NativeError> + Send + Sync + 'static,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasOtel + Send + Sync + 'static,
{
    service! {
        storage: storage,
        env: move |env: &R| {
            let backend = env.otel();
            backend.diagnose(|| action(backend));
        },
    }
}

/// `OTel` protocol spellings recognized by tracing-opentelemetry's special field.
const fn kind_name(kind: &opentelemetry::trace::SpanKind) -> &'static str {
    match kind {
        opentelemetry::trace::SpanKind::Internal => "internal",
        opentelemetry::trace::SpanKind::Server => "server",
        opentelemetry::trace::SpanKind::Client => "client",
        opentelemetry::trace::SpanKind::Producer => "producer",
        opentelemetry::trace::SpanKind::Consumer => "consumer",
    }
}

/// Safe structural outcome metadata, with no error/credential formatting.
const fn outcome_name(outcome: SpanOutcome) -> &'static str {
    match outcome {
        SpanOutcome::Succeeded => "succeeded",
        SpanOutcome::Failed => "failed",
        SpanOutcome::Defected => "defected",
        SpanOutcome::Interrupted => "interrupted",
        SpanOutcome::Abandoned => "abandoned",
    }
}
