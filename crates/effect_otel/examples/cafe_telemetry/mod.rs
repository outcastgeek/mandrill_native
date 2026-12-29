//! Caller-owned native providers for the café stream and finite V07 fixtures.
//!
//! Borrowed mode keeps the three SDK originals in the caller and passes
//! `BorrowedProviders::new(&traces, &metrics, &logs)` to `Environment::new`.
//! Both modes also require caller-selected nonzero telemetry capacities.
//! Owned mode configures the same official builders with `ProviderFactories`,
//! acquires `OwnedProviders` in a core scope, and shares `owned.borrowed()`.
//! Neither mode installs a global subscriber or collector.

use effect::{
    AdmissionCapacity, Cancellation, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, Tracer,
};
use effect_otel::{
    BorrowedProviders, LatencyUnit, LogRouting, MetricDefinition, MetricPolicy,
    NativeInstrumentKind, OtelBackend, OtelBackendConfig, OtelContext, OtelMetricRecorder,
    Redaction,
};
use effect_tokio::{TokioBlocking, TokioClock, TokioProviders, TokioTasks};
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Example errors retain the native typed boundary that failed.
#[derive(Debug)]
pub enum CafeError {
    /// A checked `OTel` operation failed.
    Otel(#[doc = "Original typed cause retained for this failure."] effect_otel::NativeError),
    /// Owned acquisition/flush/shutdown retained its ordered failures.
    Lifecycle(
        #[doc = "Original typed cause retained for this failure."] effect_otel::LifecycleError,
    ),
    /// Server input or transport failed.
    Server(#[doc = "Original typed cause retained for this failure."] effect_server::ServerError),
}
impl std::fmt::Display for CafeError {
    /// Retain a safe category and its actual native cause.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Otel(error) => write!(f, "telemetry: {error}"),
            Self::Lifecycle(error) => write!(f, "provider lifecycle: {error}"),
            Self::Server(error) => write!(f, "server: {error}"),
        }
    }
}
/// Typed native failures remain inspectable through their café error variants.
impl std::error::Error for CafeError {}

/// Caller-selected storage bounds; none is substituted when the caller supplies zero.
#[derive(Clone, Copy)]
pub struct TelemetryCapacity {
    /// Maximum simultaneously retained native span identities.
    pub active_spans: NonZeroUsize,
    /// Maximum distinct metric descriptors retained by this recorder.
    pub metric_descriptors: NonZeroUsize,
    /// Maximum distinct label sets retained per metric descriptor.
    pub series_per_descriptor: NonZeroUsize,
}

/// Shared services keep request projections on the same clock and native span map.
#[derive(effect_server::EffectEnvironment)]
#[effect_environment(
    tokio = self.runtime.handle(),
    server_error(error = CafeError, map = CafeError::Server),
    clock(provider = TokioClock, get = &self.clock),
    tracer = tracer,
    otel = otel,
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = &self.tasks),
    blocking_executor(provider = TokioBlocking, get = &self.blocking),
)]
/// Capability environment retaining the providers and storage used by this example or test.
pub struct Environment {
    /// Caller-owned reactor survives all managed work and provider shutdown.
    pub runtime: Arc<tokio::runtime::Runtime>,
    /// Core task admission chosen explicitly by this example.
    pub tasks: TokioTasks,
    /// Core blocking executor used for native SDK lifecycle operations.
    pub blocking: TokioBlocking,
    /// One monotonic service shared by root and request projections.
    pub clock: Arc<TokioClock>,
    /// Core tracer and `OTel` backend use the same existing tracing span map.
    pub tracer: Tracer,
    /// Native bridge selected through R, with no global fallback.
    pub otel: effect::memory::RegionalOwner<OtelBackend, effect::memory::RegionAllocator<'static>>,
    /// Request projection replaces only its cooperative token.
    pub cancellation: Cancellation,
}
impl Environment {
    /// Bind explicit native providers, runtime and storage bounds supplied by the caller.
    ///
    /// # Errors
    /// Returns a diagnostic string if provider, metric, dispatch, tracing, or backend setup fails.
    pub fn new(
        runtime: Arc<tokio::runtime::Runtime>,
        providers: BorrowedProviders,
        capacity: TelemetryCapacity,
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        controls: &effect::memory::FramePool<'static>,
    ) -> Result<Self, String> {
        let diagnostics = Diagnostics::new(
            DiagnosticCapacity::Unbounded,
            DiagnosticOverflow::DiscardOldest,
        );
        let TokioProviders {
            tasks,
            blocking,
            clock,
        } = TokioProviders::new(
            runtime.clone(),
            AdmissionCapacity::Unbounded,
            AdmissionCapacity::Unbounded,
            diagnostics.clone(),
        )
        .map_err(|e| e.message().to_owned())?;
        let scope = opentelemetry::InstrumentationScope::builder("cafe.order-progress").build();
        let policy = MetricPolicy::new(
            capacity.metric_descriptors,
            capacity.series_per_descriptor,
            |descriptor| {
                let (kind, unit, latency_unit) = match descriptor.kind() {
                    effect::MetricKind::Counter => {
                        (NativeInstrumentKind::CounterU64, "{order}", None)
                    }
                    effect::MetricKind::Gauge => {
                        (NativeInstrumentKind::GaugeI64, "{subscription}", None)
                    }
                    effect::MetricKind::Latency => (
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
        );
        let metrics = OtelMetricRecorder::new(
            providers.try_clone().map_err(|e| e.to_string())?,
            scope.clone(),
            policy,
        )
        .map_err(|e| e.to_string())?;
        let dispatch = OtelBackend::dispatch(&providers, scope, LogRouting::EffectLogsOnly)
            .map_err(|e| e.to_string())?;
        let redaction = Redaction::new(|a| Ok(a.clone()), |a| Ok(a.to_vec()), |m| Ok(Arc::from(m)));
        let storage =
            effect_otel::TracingStorage::prepare(controls, memory, region, capacity.active_spans)
                .map_err(|error| error.to_string())?;
        let otel = OtelBackend::new(OtelBackendConfig {
            dispatch,
            storage: &effect_otel::OtelBackendStorage {
                tracing: &storage,
                controls,
            },
            diagnostics,
            providers,
            context: OtelContext::default(),
            redaction,
            metrics,
            span_level: effect_otel::Level::INFO,
        })
        .map_err(|error| error.to_string())?;
        let tracer = otel.tracer().map_err(|error| error.to_string())?;
        let otel = effect::memory::RegionalOwner::try_new_in(
            otel,
            memory
                .allocator(region)
                .map_err(|error| error.to_string())?,
        )
        .map_err(|error| error.to_string())?;
        Ok(Self {
            clock: Arc::new(clock),
            runtime,
            tasks,
            blocking,
            tracer,
            otel,
            cancellation: Cancellation::try_new().map_err(|error| error.to_string())?,
        })
    }

    /// Fallibly clone the shared environment handles without global-heap fallbacks.
    ///
    /// # Errors
    /// Returns a memory error if any regional or admitted handle cannot be retained.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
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
