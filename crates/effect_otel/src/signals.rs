//! Native span mapping, poll contexts and lazy typed telemetry operations.

/// Prepared native span records and checked metadata redaction backing.
mod prepared;
#[cfg(feature = "server")]
pub use prepared::SharedSignalRecord;
#[cfg(not(feature = "server"))]
use prepared::SharedSignalRecord;
pub use prepared::{PreparedAttributeWriter, PreparedOtelRedaction, PreparedOtelSignalCapacity};
use prepared::{PreparedSignals, SignalRecord};

use crate::demand::layout_union;
use crate::{BorrowedProviders, OtelContext, OtelMetricRecorder, effect_future, otel};
#[cfg(feature = "server")]
use effect::memory::MetadataLock;
use effect::memory::{MemoryError, PreparedMemory, RegionId, SharedFrameValue};
use effect::{
    Annotations, Defect, Diagnostics, Effect, EffectConstruction, Exit, HasClock, HasTracer,
    LogEvent, LogLevel, Logger, PollInstrumentation, PollScope, PreparedDiagnostics,
    PreparedLogEvent, PreparedPollHook, PreparedTraceAnnotations, PreparedTraceContext,
    PreparedTracePool, SpanFinish, SpanId, SpanOutcome, SpanStart, TraceContext, Tracer, effect,
    service,
};
use effect_tracing::{
    NativePollScope, PreparedSpanAnnotations, PreparedSpanStart, SpanAdmission, TracingBackend,
    TracingStorage,
};
use opentelemetry::baggage::BaggageExt;
use opentelemetry::trace::TraceContextExt;
use opentelemetry::{KeyValue, Value};
use std::alloc::Layout;
use std::cell::Cell;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;
use tracing::event;
use tracing_opentelemetry::OpenTelemetrySpanExt;
use tracing_subscriber::prelude::*;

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

/// Ordinary or regional pending span-start metadata attached for one synchronous span start.
enum PendingOptions {
    /// Ordinary shared `SpanOptions` (carrying owned `Vec<KeyValue>` / `Vec<Link>`).
    Ordinary(Arc<SpanOptions>),
    /// Zero-heap regional span options with optional pre-staged `SharedSignalRecord`.
    Prepared(PreparedPendingSpan),
}

impl PendingOptions {
    /// Retain another view of the pending span options without duplicating payloads.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(options) => Ok(Self::Ordinary(Arc::clone(options))),
            Self::Prepared(prepared) => Ok(Self::Prepared(prepared.try_clone()?)),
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
}

/// Borrowed tracing and callback storage for an OpenTelemetry backend.
pub struct OtelBackendStorage<'a> {
    /// Storage for the native tracing span map.
    pub tracing: &'a effect_tracing::TracingStorage,
    /// Storage for backend control callbacks.
    pub controls: &'a effect::memory::FramePool<'static>,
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
        TracingBackend::tracer_with_retained_hooks_control_frame_layout(
            &redact,
            &admit,
            &start,
            &finish_otel_span,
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
        TracingBackend::tracer_with_prepared_retained_hooks_control_frame_layout(
            &redact,
            &before,
            &start,
            &finish_otel_span,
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
    /// `storage` bounds tracing and control records; metric bounds live in `metrics`.
    /// `span_level` explicitly selects the native `tracing` level used for created spans.
    /// The providers are retained but never implicitly shut down by this backend.
    ///
    /// # Errors
    /// Returns the actual memory refusal while retaining tracing or control storage.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        dispatch: tracing::Dispatch,
        storage: &OtelBackendStorage<'_>,
        diagnostics: Diagnostics,
        providers: BorrowedProviders,
        context: OtelContext,
        redaction: Redaction,
        metrics: OtelMetricRecorder,
        span_level: tracing::Level,
    ) -> Result<Self, MemoryError> {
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
        })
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
                finish_otel_span,
            );
        }
        let redaction = self.redaction.clone();
        let admit = self.providers.try_clone()?;
        self.tracing.tracer_with_retained_hooks(
            make_ordinary_otel_annotate(Some(redaction)),
            make_ordinary_otel_admit(Some(admit)),
            make_ordinary_otel_start(Some(start)),
            finish_otel_span,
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
        let parent = if let Some(explicit) = explicit_parent {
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
                    *captured.borrow_mut() = Some(OtelContext::from_native(&span.context()));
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
            .finish_retained_span(&info, finish_otel_span)
            .map_err(defect_to_native_error)
    }

    /// Emit one redacted, optionally trace-correlated structured log record through this
    /// backend's `"effect::log"` dispatch with explicit `effect.target` and `effect.trace_id`.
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
        let _permit = self.providers.admit()?;
        let redacted = (self.redaction.message)(message).map_err(NativeError::Native)?;
        let trace_hex = context
            .and_then(OtelContext::trace_ids)
            .map_or_else(String::new, |(hi, lo, _, _)| format!("{hi:016x}{lo:016x}"));
        let _ctx_guard = context.map(|ctx| ctx.native().clone().attach());
        tracing::dispatcher::with_default(self.tracing.dispatch(), || match level {
            tracing::Level::TRACE => {
                event!(target: "effect::log", tracing::Level::TRACE, effect.target = target, effect.trace_id = trace_hex.as_str(), message = %redacted);
            }
            tracing::Level::DEBUG => {
                event!(target: "effect::log", tracing::Level::DEBUG, effect.target = target, effect.trace_id = trace_hex.as_str(), message = %redacted);
            }
            tracing::Level::INFO => {
                event!(target: "effect::log", tracing::Level::INFO, effect.target = target, effect.trace_id = trace_hex.as_str(), message = %redacted);
            }
            tracing::Level::WARN => {
                event!(target: "effect::log", tracing::Level::WARN, effect.target = target, effect.trace_id = trace_hex.as_str(), message = %redacted);
            }
            tracing::Level::ERROR => {
                event!(target: "effect::log", tracing::Level::ERROR, effect.target = target, effect.trace_id = trace_hex.as_str(), message = %redacted);
            }
        });
        Ok(())
    }
}

/// Map a [`Defect`] preserving any embedded [`MemoryError`] back to [`NativeError`].
fn defect_to_native_error(defect: Defect) -> NativeError {
    defect
        .memory_error()
        .map_or(NativeError::Native(defect), NativeError::Memory)
}

/// Composable `tracing_subscriber::Layer` forwarding target filtering and structured log-ring
/// capture to a shared [`effect_tracing::FilterLogSink`].
pub struct FilterSinkLayer {
    sink: Arc<effect_tracing::FilterLogSink>,
}

impl FilterSinkLayer {
    /// Wrap a shared [`effect_tracing::FilterLogSink`] as a `tracing_subscriber::Layer`.
    #[must_use]
    pub const fn new(sink: Arc<effect_tracing::FilterLogSink>) -> Self {
        Self { sink }
    }
}

impl tracing_subscriber::Layer<tracing_subscriber::Registry> for FilterSinkLayer {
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

    fn on_event(
        &self,
        event: &tracing::Event<'_>,
        _ctx: tracing_subscriber::layer::Context<'_, tracing_subscriber::Registry>,
    ) {
        self.sink.record_event(event);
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
                            attributes.for_each(|value| span.set_attribute(value.key, value.value))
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
        let (kind, parent, otel_name) = match &options {
            Some(PendingOptions::Prepared(prepared)) => (
                &prepared.kind,
                prepared.parent.as_ref(),
                if prepared.use_record_name && !staged_name.is_empty() {
                    staged_name
                } else {
                    info.name
                },
            ),
            Some(PendingOptions::Ordinary(ordinary)) => {
                (&ordinary.kind, ordinary.parent.as_ref(), info.name)
            }
            None => (&opentelemetry::trace::SpanKind::Internal, None, info.name),
        };
        start.attach_span_fields(span, otel_name, kind, parent, info.parent)?;
        for (key, value) in info.annotations() {
            span.set_attribute(key.to_owned(), value.to_owned());
        }
        groups
            .next()
            .and_then(|attributes| {
                attributes.for_each(|value| span.set_attribute(value.key, value.value))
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
#[allow(
    clippy::unnecessary_wraps,
    reason = "Matches effect_tracing::TracingBackend finish hook signature"
)]
fn finish_otel_span(span: &tracing::Span, info: &SpanFinish) -> Result<(), Defect> {
    finish_span(span, info);
    Ok(())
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

    const FIELDS: &[&str] = &["message", "annotations"];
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
        LogLevel::Debug => &DEBUG_META,
        LogLevel::Info => &INFO_META,
        LogLevel::Warn => &WARN_META,
        LogLevel::Error => &ERROR_META,
    }
}

/// Emit a redacted log message and annotations on the Effect log target.
fn emit_tracing_event(level: LogLevel, message: &str, annotations: &Annotations) {
    emit_prepared_tracing_event(level, message, annotations);
}

/// Emit a redacted log message and debug-formatted annotations on the `"effect::log"` target.
fn emit_prepared_tracing_event(level: LogLevel, message: &str, annotations: &dyn std::fmt::Debug) {
    match level {
        LogLevel::Debug => {
            event!(target: "effect::log", tracing::Level::DEBUG, message = %message, annotations = ?annotations);
        }
        LogLevel::Info => {
            event!(target: "effect::log", tracing::Level::INFO, message = %message, annotations = ?annotations);
        }
        LogLevel::Warn => {
            event!(target: "effect::log", tracing::Level::WARN, message = %message, annotations = ?annotations);
        }
        LogLevel::Error => {
            event!(target: "effect::log", tracing::Level::ERROR, message = %message, annotations = ?annotations);
        }
    }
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
                let options = match &options {
                    PreparedSpanOptions::Inline { kind, parent } => PreparedSpanOptions::Inline {
                        kind: kind.clone(),
                        parent: parent.clone(),
                    },
                    PreparedSpanOptions::Shared(shared) => {
                        PreparedSpanOptions::Shared(Arc::clone(shared))
                    }
                };
                effect_tracing::with_span_in(
                    &inner_storage,
                    Arc::clone(&name),
                    program,
                    move |env: &R| {
                        let hook_options = match &options {
                            PreparedSpanOptions::Inline { kind, parent } => {
                                PreparedSpanOptions::Inline {
                                    kind: kind.clone(),
                                    parent: parent.clone(),
                                }
                            }
                            PreparedSpanOptions::Shared(shared) => {
                                PreparedSpanOptions::Shared(Arc::clone(shared))
                            }
                        };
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
        Self::event_with_in(storage, name, Vec::new())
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
}

/// Emit one typed attribute on the live span through prepared or ordinary redaction.
fn emit_attribute(
    backend: &OtelBackend,
    trace: &TraceContext,
    value: &KeyValue,
) -> Result<(), NativeError> {
    let source = std::slice::from_ref(value);
    if let Some(prepared) = &backend.prepared {
        let record = prepared.value().stage("", source, &[])?;
        let (_, mut groups) = record.parts()?;
        let attributes = groups.next()?;
        return backend.with_native(trace, |span| {
            attributes.for_each(|value| span.set_attribute(value.key, value.value))
        });
    }
    backend.with_native(trace, |span| {
        for value in (backend.redaction.attributes)(source).map_err(NativeError::Native)? {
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
    if let Some(prepared) = &backend.prepared {
        let record = prepared.value().stage(name, attributes, &[])?;
        let (name, mut groups) = record.parts()?;
        let attributes = groups.next()?;
        return backend.with_native(trace, |span| {
            span.add_event(name.to_owned(), attributes.native()?);
            Ok(())
        });
    }
    backend.with_native(trace, |span| {
        span.add_event(
            name.to_owned(),
            (backend.redaction.attributes)(attributes).map_err(NativeError::Native)?,
        );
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
        let status = match status {
            opentelemetry::trace::Status::Unset => opentelemetry::trace::Status::Unset,
            opentelemetry::trace::Status::Ok => opentelemetry::trace::Status::Ok,
            opentelemetry::trace::Status::Error { description } => {
                opentelemetry::trace::Status::error(
                    (backend.redaction.message)(description)
                        .map_err(NativeError::Native)?
                        .to_string(),
                )
            }
        };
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
