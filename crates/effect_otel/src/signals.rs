//! Native span mapping, poll contexts and lazy typed telemetry operations.

/// Prepared native span records and checked metadata redaction backing.
mod prepared;
use prepared::PreparedSignals;
pub use prepared::{PreparedAttributeWriter, PreparedOtelRedaction, PreparedOtelSignalCapacity};

use crate::{BorrowedProviders, OtelContext, OtelMetricRecorder, otel};
use effect::memory::{MemoryError, PreparedMemory, RegionId};
use effect::{
    Annotations, Defect, Diagnostics, Effect, HasClock, HasTracer, LogLevel, Logger,
    PollInstrumentation, PollScope, PreparedDiagnostics, PreparedPollHook, PreparedTraceContext,
    SpanFinish, SpanId, SpanOutcome, TraceContext, Tracer, effect, service,
};
use effect_tracing::{NativePollScope, TracingBackend};
use opentelemetry::baggage::BaggageExt;
use opentelemetry::trace::TraceContextExt;
use opentelemetry::{KeyValue, Value};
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
    /// Preserve an actual native defect; describe structural rejections safely.
    pub(crate) fn into_defect(self) -> Defect {
        match self {
            Self::Native(defect) => defect,
            Self::Memory(_) => effect::LibraryDefect::ProviderCapacityFull.into(),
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
    ///
    /// # Errors
    /// Returns the actual memory refusal while retaining tracing or control storage.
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

thread_local! {
    /// Marks whether the current thread's native OpenTelemetry context came from this bridge.
    static BRIDGE_ATTACHED: Cell<bool> = const { Cell::new(false) };
    /// Pending span-start options staged for the next child span created on this thread.
    static PENDING_OPTIONS: Cell<Option<Arc<SpanOptions>>> = const { Cell::new(None) };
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
    previous_options: Option<Arc<SpanOptions>>,
}

impl BridgeGuard {
    /// Mark the current thread as bridge-attached with the supplied pending options.
    fn enter(pending_options: Option<Arc<SpanOptions>>) -> Self {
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
    /// Optional prepared backing selected for bounded native telemetry.
    prepared: Option<Arc<PreparedSignals>>,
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
    /// Build over a supplied dispatch with the appropriate official native layers.
    /// `storage` bounds tracing and control records; metric bounds live in `metrics`.
    /// The providers are retained but never implicitly shut down by this backend.
    ///
    /// # Errors
    /// Returns the actual memory refusal while retaining tracing or control storage.
    pub fn new(
        dispatch: tracing::Dispatch,
        storage: &OtelBackendStorage<'_>,
        diagnostics: Diagnostics,
        providers: BorrowedProviders,
        context: OtelContext,
        redaction: Redaction,
        metrics: OtelMetricRecorder,
    ) -> Result<Self, MemoryError> {
        let &OtelBackendStorage {
            tracing: storage,
            controls,
        } = storage;
        Ok(Self {
            tracing: TracingBackend::new(dispatch, storage, diagnostics.clone())?,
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

    ///
    /// # Errors
    /// Returns the actual memory refusal if tracing, control, provider, or metric
    /// ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            tracing: self.tracing.try_clone()?,
            controls: self.controls.try_clone()?,
            providers: self.providers.try_clone()?,
            context: self.context.clone(),
            redaction: self.redaction.clone(),
            metrics: self.metrics.try_clone()?,
            diagnostics: self.diagnostics.clone(),
            prepared: self.prepared.clone(),
            prepared_diagnostics: self.prepared_diagnostics.clone(),
        })
    }

    /// Select physical signal and span records before this backend is installed.
    /// Provider processors, exporters and their retained native state remain
    /// independently selected. Existing emitter APIs use these records.
    ///
    /// # Errors
    /// Returns the actual layout, regional allocation, or ownership refusal
    /// while provisioning signal and tracing records.
    pub fn with_prepared_signals(
        mut self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedOtelSignalCapacity,
        redact: PreparedOtelRedaction,
        diagnostics: PreparedDiagnostics,
    ) -> Result<Self, MemoryError> {
        let signals = PreparedSignals::prepare(memory, region, capacity, redact)?;
        self.tracing = TracingBackend::prepare(
            self.tracing.dispatch().clone(),
            &self.controls,
            memory,
            region,
            capacity.tracing,
            self.diagnostics.clone(),
        )?
        .with_prepared_diagnostics(diagnostics.clone());
        self.prepared = Some(Arc::new(signals));
        self.prepared_diagnostics = Some(diagnostics);
        Ok(self)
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
            tracing::Dispatch::new(tracing_subscriber::registry().with(trace).with(logs))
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
            let annotations = records.redact.annotations.clone();
            let records = records.clone();
            let prepare = self.try_clone()?;
            return self.tracing.tracer_with_prepared_retained_hooks(
                move |source, output| annotations(source, output),
                move |_| {
                    let permit = prepare
                        .providers
                        .admit()
                        .map_err(NativeError::into_defect)?;
                    let options = pending_options();
                    let (attributes, links) = option_attributes(options.as_deref());
                    let record = records
                        .stage("", attributes, links)
                        .map_err(NativeError::into_defect)?;
                    Ok((permit, (options, record)))
                },
                move |span, info, (options, record)| {
                    if span.is_disabled() {
                        return Ok(());
                    }
                    start.attach_span(span, info.name, info.parent, options.as_deref())?;
                    for (key, value) in info.annotations() {
                        span.set_attribute(key.to_owned(), value.to_owned());
                    }
                    let (_, mut groups) = record.parts().map_err(NativeError::into_defect)?;
                    groups
                        .next()
                        .and_then(|attributes| {
                            attributes.for_each(|value| span.set_attribute(value.key, value.value))
                        })
                        .map_err(NativeError::into_defect)?;
                    if let Some(options) = options {
                        for link in &options.links {
                            let attributes = groups
                                .next()
                                .and_then(prepared::Attributes::native)
                                .map_err(NativeError::into_defect)?;
                            span.add_link_with_attributes(link.span_context.clone(), attributes);
                        }
                    }
                    Ok(())
                },
                |span, info| {
                    finish_span(span, info);
                    Ok(())
                },
            );
        }
        let redaction = self.redaction.clone();
        let admit = self.providers.try_clone()?;
        self.tracing.tracer_with_retained_hooks(
            move |a| (redaction.annotations)(a),
            move || admit.admit().map_err(NativeError::into_defect),
            move |span, info| {
                if span.is_disabled() {
                    return Ok(());
                }
                let options = pending_options();
                start.attach_span(span, &info.name, info.parent.as_ref(), options.as_deref())?;
                for (key, value) in info.annotations.iter() {
                    span.set_attribute(key.to_string(), value.to_string());
                }
                if let Some(options) = options {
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
                Ok(())
            },
            |span, info| {
                finish_span(span, info);
                Ok(())
            },
        )
    }

    /// Attach the native OpenTelemetry parent context to a tracing span while preserving adapter errors.
    fn attach_span(
        &self,
        span: &tracing::Span,
        name: &str,
        parent: Option<&SpanId>,
        options: Option<&SpanOptions>,
    ) -> Result<(), Defect> {
        let parent = if let Some(explicit) = options.and_then(|options| options.parent.as_ref()) {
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
        let kind = options.map_or(&opentelemetry::trace::SpanKind::Internal, |options| {
            &options.kind
        });
        span.record("otel.kind", kind_name(kind));
        Ok(())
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

    /// Build a redacting core logger whose events route to the official log bridge.
    /// Log events never implicitly serialize their application error or payload.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the backend, logger callbacks,
    /// or logger controls cannot be retained.
    pub fn logger(&self, minimum: LogLevel) -> Result<Logger, MemoryError> {
        let redact = self.redaction.clone();
        let backend = self.try_clone()?;
        Logger::new_with_storage(
            &self.controls,
            minimum,
            self.diagnostics.clone(),
            move |a| (redact.annotations)(a),
            move |event| {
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
            },
        )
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
            let attached = is_bridge_attached();
            if attached && trace.span.is_none() {
                return Ok(OtelPollScope {
                    bridge: None,
                    context: None,
                    tracing,
                });
            }
            let selected = self.context_for_guard(&tracing);
            if attached
                && opentelemetry::Context::current().span().span_context()
                    == selected.span().span_context()
            {
                return Ok(OtelPollScope {
                    bridge: None,
                    context: None,
                    tracing,
                });
            }
            let context = selected.attach();
            let bridge = BridgeGuard::enter(None);
            Ok(OtelPollScope {
                bridge: Some(bridge),
                context: Some(context),
                tracing,
            })
        }))
        .unwrap_or_else(|panic| Err(Defect::from_panic(panic)))
    }

    /// Enter the configured tracing dispatch and native context for one Effect poll.
    fn poll_scope(
        &self,
        trace: &TraceContext,
        pending_options: Option<Arc<SpanOptions>>,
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

    /// Record instrumentation failure through the configured diagnostics sink.
    fn record_failure(&self, defect: Defect) {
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

/// Borrow the span-start options staged for the current synchronous native span construction.
fn pending_options() -> Option<Arc<SpanOptions>> {
    PENDING_OPTIONS.with(|cell| {
        let current = cell.take();
        let cloned = current.clone();
        cell.set(current);
        cloned
    })
}

/// Convert the selected start options into native OpenTelemetry attributes.
fn option_attributes(
    options: Option<&SpanOptions>,
) -> (&[KeyValue], &[opentelemetry::trace::Link]) {
    options.map_or((&[], &[]), |options| (&options.attributes, &options.links))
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
        catch_unwind(AssertUnwindSafe(|| {
            let tracing = PreparedPollHook::enter(&self.tracing, trace)?;
            let context = self.context_for_guard(&tracing).attach();
            let bridge = BridgeGuard::enter(None);
            Ok(PreparedOtelPollScope {
                _bridge: Some(bridge),
                _context: Some(context),
                _tracing: Some(tracing),
            })
        }))
        .unwrap_or_else(|panic| Err(Defect::from_panic(panic)))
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
        let _guard = self
            .backend
            .poll_scope(trace, Some(Arc::clone(&self.options)))?;
        poll();
        Ok(())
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
        best_effort(move |backend, trace| {
            let source = std::slice::from_ref(&value);
            if let Some(prepared) = &backend.prepared {
                let record = prepared.stage("", source, &[])?;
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
    /// Emit a native boolean without string conversion.
    pub fn tag_bool<E, R>(key: impl Into<opentelemetry::Key>, value: bool) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        otel! { attribute; key: key, value: value, }
    }
    /// Emit the SDK's exact signed 64-bit integer representation.
    pub fn tag_int<E, R>(key: impl Into<opentelemetry::Key>, value: i64) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        otel! { attribute; key: key, value: value, }
    }
    /// Emit a native floating point attribute, preserving numeric kind.
    pub fn tag_number<E, R>(key: impl Into<opentelemetry::Key>, value: f64) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        otel! { attribute; key: key, value: value, }
    }

    /// Emit a trace event only, without also creating an equivalent log record.
    pub fn event<E, R>(name: impl Into<Arc<str>>) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        otel! { event; name: name, attributes: Vec::new(), }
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
        best_effort(move |backend, trace| {
            if let Some(prepared) = &backend.prepared {
                let record = prepared.stage(&name, &attributes, &[])?;
                let (name, mut groups) = record.parts()?;
                let attributes = groups.next()?;
                return backend.with_native(trace, |span| {
                    span.add_event(name.to_owned(), attributes.native()?);
                    Ok(())
                });
            }
            backend.with_native(trace, |span| {
                span.add_event(
                    name.to_string(),
                    (backend.redaction.attributes)(&attributes).map_err(NativeError::Native)?,
                );
                Ok(())
            })
        })
    }

    /// Apply an explicitly selected native status; success does not overwrite it.
    pub fn status<E, R>(status: opentelemetry::trace::Status) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        best_effort(move |backend, trace| {
            backend.with_native(trace, |span| {
                let status = match &status {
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
        })
    }

    /// Link another distributed operation with typed attributes and native identity.
    pub fn link<E, R>(link: opentelemetry::trace::Link) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        best_effort(move |backend, trace| {
            if let Some(prepared) = &backend.prepared {
                let record = prepared.stage("", &link.attributes, &[])?;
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
                    (backend.redaction.attributes)(&link.attributes)
                        .map_err(NativeError::Native)?,
                );
                Ok(())
            })
        })
    }

    /// Submit a core metric sample as diagnostic-only telemetry at this position.
    /// Explicit checked metrics remain available through `MetricRecorder`.
    pub fn record_metric<E, R>(sample: effect::MetricSample) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasOtel + Send + Sync + 'static,
    {
        best_effort_without_trace(move |backend| {
            use effect::MetricRecorder;
            backend
                .metrics
                .record(&sample)
                .map_err(|error| NativeError::Native(Defect::new(error.to_string())))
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
        best_effort_without_trace(move |backend| {
            use effect::MetricRecorder;
            let name = effect::MetricName::new(Arc::clone(&name))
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
        })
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
