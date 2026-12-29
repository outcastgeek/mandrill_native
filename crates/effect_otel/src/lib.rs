//! Optional OpenTelemetry signals over Effect's existing tracing lifetime.
//!
//! Put an [`OtelBackend`] in `R` through [`HasOtel`], expose its core tracer
//! through `effect::HasTracer`, and install [`Otel::instrument`] at the host
//! boundary. Both `span!` and [`otel!`] then use `Effect::with_span`; local Effect
//! IDs are never used as distributed IDs. No global SDK, subscriber, collector,
//! sampler, runtime, payload serializer or exporter is installed here.
//!
//! The caller builds native SDK providers with its resource, sampler, readers,
//! processors and exporters. [`BorrowedProviders`] does not shut those providers
//! down. [`OwnedProviders`] has an explicit, joined, typed shutdown and can be
//! acquired in an Effect scope. SDK background tasks retain the runtime contract
//! of the caller's chosen processors/exporters.
//!
//! [`ProviderFactories::prepared_export`] selects finite SDK trace/log queues and
//! batch sizes, borrowed record checks before those queues retain payloads, and a
//! metric reader with an explicit stream cardinality. [`PreparedExport`] stages
//! each encoded batch in its actual region and keeps that lease through one
//! sender call. SDK records, native allocations and the supplied transport have
//! their own ownership and limits.
//!
//! The `watch_order_progress` example uses the `server` feature to run an
//! HTTP/SSE host. It acquires [`OwnedProviders`] in the application scope and
//! uses server request hooks to trace incoming requests and their streamed
//! responses. The example guide supplies the invocation and a sample history
//! file.

extern crate self as effect_otel;

/// Typed callback blocks using this facade's existing Effect dependency.
pub use effect::{
    EffectEnvironment, codec, effect_all, effect_all_concurrent, effect_blocking, effect_cpu,
    effect_die, effect_fail, effect_finalizer, effect_for_each, effect_for_each_concurrent,
    effect_from_option, effect_from_result, effect_future, effect_map, effect_map_error,
    effect_on_interrupt, effect_permit, effect_provide_some, effect_provided, effect_race,
    effect_recover, effect_ref, effect_repeat, effect_resource, effect_retry, effect_sandbox,
    effect_schema_parse, effect_scope, effect_scope_acquire, effect_socket, effect_stream_for_each,
    effect_sync, effect_timeout, effect_try_blocking, effect_try_cpu, effect_try_future,
    effect_try_sync, effect_uninterruptible, effect_using, effect_with_layer, layer, pool,
    request_resolver, schedule, sink, weak_cache,
};

/// Charge the span context’s retained trace-state text against the ingress envelope.
mod context;
/// Exact fresh-partition demand accounting over `RegionAllocator::fresh_partition_capacity`.
mod demand;
/// Metric registration, identity validation, and bounded series admission for native OpenTelemetry instruments.
mod metrics;
/// Owned and borrowed SDK provider lifecycle with ordered acquisition and shutdown reporting.
mod providers;
#[cfg(feature = "server")]
/// Inbound request context extraction and scoped server-span integration.
pub mod server;
/// Logging, tracing, and poll-context adapters connecting Effect telemetry to OpenTelemetry.
mod signals;

pub use context::{
    OtelContext, PreparedPropagationCapacity, PreparedPropagationCarriers, PropagatingTransport,
    Propagation, parse_w3c_traceparent_ids, validate_w3c_traceparent,
};
pub use demand::PartitionDemand;
/// Describe a lazy span on the same lifetime path as `effect::span!`.
///
/// Required `name: Into<Arc<str>>` and exactly one `body { ... }` or
/// `effect: Effect<A,E,R>` select the program. Optional `attributes: Vec<KeyValue>`,
/// `links: Vec<Link>`, `kind: SpanKind` and `parent: OtelContext` are evaluated once
/// in declaration order and emitted at execution. `parent_option: Option<OtelContext>`
/// retains an optional parent and conflicts with `parent`. `?` inside an inline
/// body binds Effects using the existing DSL; Results need explicit conversion. Use lazy
/// `Otel::tag`, `tag_bool`, `tag_int`, `tag_number`, `event`, `event_with`, `count`,
/// `log`, `status` and `link` operations with `?` at their intended positions.
/// `R: HasOtel` supplies the same core tracer used by ordinary `span!`; business
/// values/errors move without blanket Clone bounds. Invalid/duplicate fields or
/// conflicting body forms produce source diagnostics. Construction exports nothing.
pub use effect_macros::otel;
pub use effect_tracing::TracingStorage;
pub use metrics::{
    LatencyUnit, MetricDefinition, MetricPolicy, NativeInstrument, NativeInstrumentKind,
    OtelMetricError, OtelMetricRecorder, PreparedOtelMetricCapacity,
};
/// Native context, kinds, links and status keep the SDK's exact representations.
pub use opentelemetry::trace::{Link, SpanContext, SpanKind, Status};
/// Native types remain available for explicit, checked interoperation.
pub use opentelemetry::{KeyValue, Value};
pub use providers::{
    BorrowedProviders, ExportBuffer, ExportConfigurationError, LifecycleCause, LifecycleError,
    LifecycleFailure, LifecyclePhase, OwnedProviders, PreparedBatchLimits, PreparedExport,
    PreparedExportBatch, PreparedExportCapacity, PreparedLifecycleCause, PreparedLifecycleError,
    PreparedLifecycleFailure, PreparedOwnedProviders, PreparedProviderLifecycle,
    PreparedProviderLifecycleError, PreparedProviderLimits, PreparedShutdown,
    PreparedShutdownRefusal, PreparedShutdownWorkers, ProviderFactories, ShutdownPolicy, Signal,
};
pub use signals::{
    FilterSinkLayer, HasOtel, LogRouting, NativeError, Otel, OtelBackend, OtelBackendConfig,
    OtelBackendStorage, PreparedAttributeWriter, PreparedOtelBackendConfig, PreparedOtelRedaction,
    PreparedOtelSignalCapacity, Redaction, SpanOptions,
};
#[cfg(feature = "server")]
pub use server::{
    RequestPhase, phase_attr, phase_span_in, record_client_disconnect, record_encoded_body_size,
    record_http_route, record_http_route_shared, record_response_metadata_in,
    record_response_status, record_ttfb,
};
pub use tracing::Level;

/// Minimal native OpenTelemetry SDK configuration types re-exported for explicit
/// host provider-factory construction without requiring direct upstream dependencies.
pub mod native {
    pub use opentelemetry::InstrumentationScope;
    pub use opentelemetry::propagation::TextMapCompositePropagator;
    pub use opentelemetry_sdk::Resource;
    pub use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
    pub use opentelemetry_sdk::metrics::{self, Temporality};
    pub use opentelemetry_sdk::propagation::{BaggagePropagator, TraceContextPropagator};
    pub use opentelemetry_sdk::trace::{Sampler, SpanLimits};
}

/// Hygienic macro lowering support; not an alternate application interpreter.
#[doc(hidden)]
pub mod __private {
    /// Existing Effect implementation used by generated domain bodies.
    pub use effect;
    pub use effect_tracing::with_span as tracing_span;
}
