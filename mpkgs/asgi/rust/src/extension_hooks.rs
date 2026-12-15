//! Extension seams for sibling derived Mojo Effect packages.
//!
//! Connects `mpkgs/effect_otel`, `mpkgs/effect_server_identity`, `mpkgs/effect_server_web`,
//! and `mpkgs/effect_sql` without bloating standalone `mpkgs/asgi` or mutating `crates/*`.

use crate::abi::{AsgiExtensionEntry, AsgiSlice};
use crate::routing::{AsgiRouteTable, project_route_match_extension};
use effect::ProviderAdmission;
use effect::memory::{MemoryError, PreparedMemory, RegionAllocator, RegionalOwner};
use effect_server::native::axum::body::Body;
use effect_server::native::bytes::Bytes;
use effect_server::native::http;
use effect_server::{EffectEnvironment, Request, Server, ServerError};
use effect_tokio::{RuntimeOwner, TokioProviders};
use std::ffi::c_void;
use std::sync::Arc;

/// Unified Rust-side bridge error mapped through `ServerPolicy::native_error`.
pub enum AsgiBridgeError {
    /// Typed failure originating in `effect_server`.
    Server(ServerError),
    /// Static configuration validation failure.
    Configuration(&'static str),
    /// Static bridge lifecycle or protocol failure.
    Bridge(&'static str),
    /// Intentional HTTP short-circuit response from an extension hook (401/403/429/503/CORS).
    ShortCircuit(Box<http::Response<Body>>),
}

impl core::fmt::Debug for AsgiBridgeError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            Self::Server(err) => f.debug_tuple("Server").field(err).finish(),
            Self::Configuration(msg) => f.debug_tuple("Configuration").field(msg).finish(),
            Self::Bridge(msg) => f.debug_tuple("Bridge").field(msg).finish(),
            Self::ShortCircuit(resp) => f
                .debug_tuple("ShortCircuit")
                .field(&resp.status().as_u16())
                .finish(),
        }
    }
}

impl core::fmt::Display for AsgiBridgeError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            Self::Server(err) => write!(f, "{err}"),
            Self::Configuration(msg) => write!(f, "asgi configuration error: {msg}"),
            Self::Bridge(msg) => write!(f, "asgi bridge error: {msg}"),
            Self::ShortCircuit(resp) => {
                write!(f, "asgi extension short-circuit ({})", resp.status())
            }
        }
    }
}

impl std::error::Error for AsgiBridgeError {}

impl From<ServerError> for AsgiBridgeError {
    fn from(value: ServerError) -> Self {
        Self::Server(value)
    }
}

/// Request extension carrying the authoritative `effect_server::Router` route ID
/// when a consumer mounts typed routes via `AsgiRouteTable`.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub struct MatchedRouteId(pub u32);

/// FNV-1a 64-bit extension ID for `asgi.route_match` (matches `asgi.types.EXT_ASGI_ROUTE_MATCH`).
pub const EXT_ASGI_ROUTE_MATCH: u64 = fnv1a_64(b"asgi.route_match");

/// Compile-time FNV-1a 64-bit extension ID helper shared across ASGI extension hooks.
#[must_use]
pub const fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xCBF2_9CE4_8422_2325;
    let mut rest = bytes;
    while let [byte, tail @ ..] = rest {
        hash ^= *byte as u64;
        hash = hash.wrapping_mul(0x0000_0100_0000_01B3);
        rest = tail;
    }
    hash
}

/// Optional consumer-configured `PreparedEndpointBytePools` sizing inside `REGION_BODIES`.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct EndpointBytePoolConfig {
    /// Buffer count for encoded request body pools.
    pub encoded_buffers: usize,
    /// Byte size per encoded request body buffer.
    pub encoded_bytes: usize,
    /// Buffer count for decoded request payload pools.
    pub decoded_buffers: usize,
    /// Byte size per decoded request payload buffer.
    pub decoded_bytes: usize,
    /// Buffer count for encoded response output pools.
    pub output_buffers: usize,
    /// Byte size per encoded response output buffer.
    pub output_bytes: usize,
    /// Buffer count for response header scratch pools.
    pub response_header_buffers: usize,
    /// Byte size per response header scratch buffer.
    pub response_header_bytes: usize,
}

/// Stashed outgoing Mojo `Set-Cookie` values preserved across `effect_server::ResponseHeaders`
/// merging (RFC 6265 allows multiple `Set-Cookie` headers).
#[derive(Clone, Debug)]
pub struct AsgiExtraSetCookies(pub Vec<http::HeaderValue>);

/// Stash outgoing `Set-Cookie` values from a Mojo ASGI response onto `request` extensions so
/// `attach_multi_set_cookie_preservation` restores any entry overwritten by `ResponseHeaders::try_insert`.
pub fn stash_extra_set_cookies(request: &Request, response: &http::Response<Body>) {
    let cookies: Vec<http::HeaderValue> = response
        .headers()
        .get_all(http::header::SET_COOKIE)
        .iter()
        .cloned()
        .collect();
    if !cookies.is_empty() {
        request.insert_extension(AsgiExtraSetCookies(cookies));
    }
}

/// Attach a lightweight `after_response` hook that appends any stashed Mojo `Set-Cookie` values
/// overwritten when `effect_server::host` applies `ResponseHeaders` via `try_insert`.
#[must_use]
pub fn attach_multi_set_cookie_preservation(
    server: Server<AsgiBridgeError, AsgiBridgeEnv>,
) -> Server<AsgiBridgeError, AsgiBridgeEnv> {
    effect_server::server! {
        source: server,
        after_response: move |req, mut resp| {
            let extra = req.with_extensions(|ext| ext.get::<AsgiExtraSetCookies>().cloned());
            if let Some(AsgiExtraSetCookies(cookies)) = extra {
                for cookie in cookies {
                    let already_present = resp
                        .headers()
                        .get_all(http::header::SET_COOKIE)
                        .iter()
                        .any(|existing| existing == cookie);
                    if !already_present {
                        resp.headers_mut().append(http::header::SET_COOKIE, cookie);
                    }
                }
            }
            effect::effect_from_result! { once; result: Ok(resp), }
        },
    }
}

/// Rust-side Effect environment composed from the consumer's `AsgiRustRuntime`.
#[derive(EffectEnvironment)]
#[effect_environment(
    request = request,
    tokio = self.runtime.handle(),
    server_error(error = AsgiBridgeError, map = AsgiBridgeError::Server),
    cancellation = self.request.cancellation(),
    clock(provider = effect_tokio::TokioClock, get = &self.providers.clock),
    task_spawner(provider = effect_tokio::TokioTasks, get = &self.providers.tasks),
    blocking_executor(provider = effect_tokio::TokioBlocking, get = &self.providers.blocking),
)]
#[cfg_attr(
    feature = "otel",
    effect_environment(tracer = self.tracer.as_ref(), otel = self.otel.as_ref())
)]
pub struct AsgiBridgeEnv {
    /// Regional Tokio runtime owner.
    pub runtime: RuntimeOwner,
    /// Regional `effect_tokio::TokioProviders` capability.
    pub providers: RegionalOwner<TokioProviders, RegionAllocator<'static>>,
    /// Bounded task admission capability.
    pub task_admission: ProviderAdmission,
    /// Active HTTP/placeholder `Request` capability.
    pub request: Request,
    /// Shared regional `PreparedMemory<'static>` capability.
    pub memory: RegionalOwner<PreparedMemory<'static>, RegionAllocator<'static>>,
    /// OpenTelemetry backend capability when the `otel` feature is enabled.
    #[cfg(feature = "otel")]
    pub otel: Arc<effect_otel::OtelBackend>,
    /// Effect `Tracer` capability when the `otel` feature is enabled.
    #[cfg(feature = "otel")]
    pub tracer: Arc<effect::Tracer>,
}

impl AsgiBridgeEnv {
    /// Derive a per-request environment referencing the exact incoming `Request` using
    /// checked regional handle retention (zero global-heap `Arc` overhead on inner handles).
    ///
    /// # Errors
    /// Propagates `MemoryError` if any regional owner limit is reached.
    pub fn try_for_request(&self, request: Request) -> Result<Arc<Self>, MemoryError> {
        Ok(Arc::new(Self {
            runtime: self.runtime.try_clone()?,
            providers: self.providers.try_clone()?,
            task_admission: self.task_admission.try_clone()?,
            request,
            memory: self.memory.try_clone()?,
            #[cfg(feature = "otel")]
            otel: Arc::clone(&self.otel),
            #[cfg(feature = "otel")]
            tracer: Arc::clone(&self.tracer),
        }))
    }
}

/// Control frame count for `build_fallback_otel_env`:
/// 1 frame for `TracingStorage::prepare` + 1 frame for `OtelBackend::tracer` callbacks.
#[cfg(feature = "otel")]
const FALLBACK_OTEL_CONTROL_FRAMES: usize = 2;

/// Exact alignment required by the compiler-derived `OtelBackend::control_frame_layout()`.
#[cfg(feature = "otel")]
#[must_use]
pub fn fallback_otel_control_alignment() -> usize {
    effect_otel::OtelBackend::control_frame_layout().align()
}

/// Exact selected-region backing demand for `build_fallback_otel_env`.
///
/// Used by `demand.rs` and sibling `effect_server_web`; derived directly from
/// `OtelBackend::control_frame_layout()` and `PreparedTracingCapacity::partition_bytes()` with zero
/// magic constants.
///
/// # Errors
/// Returns `MemoryError` if layout or storage arithmetic overflows.
#[cfg(feature = "otel")]
pub fn fallback_otel_storage_bytes() -> Result<effect::memory::Bytes, MemoryError> {
    use mojo_effect_bridge::allocator::{allocation_overhead, word_allocation_overhead};

    let word = word_allocation_overhead()?;
    let layout = effect_otel::OtelBackend::control_frame_layout();
    // 1 `SlotPool<Cell>` slab + `FALLBACK_OTEL_CONTROL_FRAMES` frame payload allocations.
    let controls = effect::memory::FramePool::storage_bytes(FALLBACK_OTEL_CONTROL_FRAMES, layout)?
        .checked_add(word)?
        .checked_add(allocation_overhead(layout)?.checked_mul(FALLBACK_OTEL_CONTROL_FRAMES)?)?;
    let tracing_cap = effect_tracing::PreparedTracingCapacity {
        spans: std::num::NonZeroUsize::MIN,
        name_bytes: effect::memory::Bytes::new(0),
        annotations: 0,
        annotation_bytes: effect::memory::Bytes::new(0),
    };
    let tracing = tracing_cap.partition_bytes()?;
    controls.checked_add(tracing)
}

/// Construct an inert noop `OtelBackend` + `Tracer` inside `region` when the `otel`
/// feature is enabled in a bundle but no live `OtelBackend` was attached to `AsgiExtensionList`.
///
/// Exposed `pub` so sibling bridges (e.g. `effect_server_web`) can reuse it directly without
/// duplicating fallback OpenTelemetry setup.
///
/// # Errors
/// Propagates `MemoryError` if `region` lacks space for the minimal control frames.
#[cfg(feature = "otel")]
pub fn build_fallback_otel_env(
    memory: &PreparedMemory<'static>,
    region: effect::memory::RegionId,
) -> Result<(Arc<effect_otel::OtelBackend>, Arc<effect::Tracer>), MemoryError> {
    use effect::{DiagnosticCapacity, DiagnosticOverflow, Diagnostics};
    use effect_otel::{
        BorrowedProviders, MetricPolicy, OtelBackend, OtelBackendStorage, OtelContext,
        OtelMetricError, OtelMetricRecorder, Redaction, TracingStorage,
    };
    use opentelemetry_sdk::logs::SdkLoggerProvider;
    use opentelemetry_sdk::metrics::SdkMeterProvider;
    use opentelemetry_sdk::trace::SdkTracerProvider;
    use std::num::NonZeroUsize;

    let one = NonZeroUsize::MIN;
    let controls = memory.frames(
        region,
        FALLBACK_OTEL_CONTROL_FRAMES,
        OtelBackend::control_frame_layout(),
    )?;
    let tracing_storage = TracingStorage::prepare(&controls, memory, region, one)?;
    let trace_provider = SdkTracerProvider::builder().build();
    let metrics_provider = SdkMeterProvider::builder().build();
    let logs_provider = SdkLoggerProvider::builder().build();
    let borrowed = BorrowedProviders::new(&trace_provider, &metrics_provider, &logs_provider)?;
    let scope = opentelemetry::InstrumentationScope::builder("asgi.noop").build();
    let policy = MetricPolicy::new(
        one,
        one,
        |_| Err(OtelMetricError::InvalidDefinition),
        |labels| Ok(labels.clone()),
    );
    let recorder = OtelMetricRecorder::new(borrowed.try_clone()?, scope, policy)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Bounded(one),
        DiagnosticOverflow::DiscardOldest,
    );
    let redaction = Redaction::new(|a| Ok(a.clone()), |a| Ok(a.to_vec()), |m| Ok(Arc::from(m)));
    let storage = OtelBackendStorage {
        tracing: &tracing_storage,
        controls: &controls,
    };
    let backend = OtelBackend::new(
        tracing::Dispatch::none(),
        &storage,
        diagnostics,
        borrowed,
        OtelContext::default(),
        redaction,
        recorder,
        tracing::Level::INFO,
    )?;
    let tracer = backend.tracer()?;
    Ok((Arc::new(backend), Arc::new(tracer)))
}

/// Stable owned extension record projected into Mojo's `AsgiScope.extensions`.
#[derive(Clone, Debug)]
pub struct OwnedExtensionEntry {
    /// Stable consumer-assigned numeric extension identifier.
    pub extension_id: u64,
    /// Owned extension payload bytes.
    pub data: Bytes,
    /// Optional opaque extension handle pointer.
    pub opaque_handle: *mut c_void,
}

// SAFETY: Extension hooks only attach read-only/synchronized opaque handles scoped to the request.
unsafe impl Send for OwnedExtensionEntry {}
unsafe impl Sync for OwnedExtensionEntry {}

impl OwnedExtensionEntry {
    /// Project this owned entry into a C-ABI `AsgiExtensionEntry` view.
    #[must_use]
    pub fn as_abi(&self) -> AsgiExtensionEntry {
        AsgiExtensionEntry {
            extension_id: self.extension_id,
            data: AsgiSlice::from_bytes(&self.data),
            opaque_handle: self.opaque_handle,
        }
    }
}

/// Request extension bag populated by installed `AsgiExtensionHook`s.
#[derive(Clone, Default)]
pub struct AsgiScopeExtensions {
    /// Projected extension entries in hook registration order.
    pub entries: Vec<OwnedExtensionEntry>,
}

/// Extension seam allowing separate derived crates (CORS/CSRF/identity/OTel/SQL) to wrap
/// the underlying `effect_server::Server` and project typed data into Mojo `AsgiScope`.
pub trait AsgiExtensionHook: Send + Sync + 'static {
    /// Decorate the `effect_server::Server` before serving (`before_routing`, `after_response`,
    /// `before_environment`, `around_selection`, `around_request`, `configure_app`).
    ///
    /// # Errors
    /// Returns `AsgiBridgeError` if the extension rejects the server configuration.
    fn apply_to_server(
        &self,
        server: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError>;

    /// Project extension metadata for the incoming request into Mojo `AsgiScope`.
    fn project_scope_extensions(&self, request: &Request, out: &mut Vec<OwnedExtensionEntry>);
}

/// Ordered collection of installed `AsgiExtensionHook`s passed across the C-ABI or Rust API.
#[derive(Clone, Default)]
pub struct AsgiExtensionList {
    /// Ordered hook callbacks applied to the host server and per-request scopes.
    hooks: Vec<Arc<dyn AsgiExtensionHook>>,
    /// Optional consumer-selected endpoint byte pool configuration.
    endpoint_byte_pools: Option<EndpointBytePoolConfig>,
    /// Optional compiled typed reversible route table mounted onto `effect_server::Router`.
    route_table: Option<Arc<AsgiRouteTable>>,
    /// Optional live OpenTelemetry backend and tracer attached by `mpkgs/effect_otel`.
    #[cfg(feature = "otel")]
    otel_backend: Option<(Arc<effect_otel::OtelBackend>, Arc<effect::Tracer>)>,
}

impl AsgiExtensionList {
    /// Construct an empty extension list.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            hooks: Vec::new(),
            endpoint_byte_pools: None,
            route_table: None,
            #[cfg(feature = "otel")]
            otel_backend: None,
        }
    }

    /// Append one extension hook to the ordered registration list.
    pub fn push(&mut self, hook: Arc<dyn AsgiExtensionHook>) {
        self.hooks.push(hook);
    }

    /// Configure optional consumer-selected `PreparedEndpointBytePools` sizing.
    pub const fn set_endpoint_byte_pools(&mut self, cfg: EndpointBytePoolConfig) {
        self.endpoint_byte_pools = Some(cfg);
    }

    /// Inspect configured optional `PreparedEndpointBytePools` sizing.
    #[must_use]
    pub const fn endpoint_byte_pools(&self) -> Option<EndpointBytePoolConfig> {
        self.endpoint_byte_pools
    }

    /// Attach a typed reversible [`AsgiRouteTable`] mounted onto `effect_server::Router`.
    pub fn set_route_table(&mut self, table: Arc<AsgiRouteTable>) {
        self.route_table = Some(table);
    }

    /// Detach any previously attached [`AsgiRouteTable`].
    pub fn clear_route_table(&mut self) {
        self.route_table = None;
    }

    /// Borrow the attached [`AsgiRouteTable`], if any.
    #[must_use]
    pub const fn route_table(&self) -> Option<&Arc<AsgiRouteTable>> {
        self.route_table.as_ref()
    }

    /// Attach a live `OtelBackend` and `Tracer` for `AsgiBridgeEnv`.
    #[cfg(feature = "otel")]
    pub fn set_otel_backend(
        &mut self,
        backend: Arc<effect_otel::OtelBackend>,
        tracer: Arc<effect::Tracer>,
    ) {
        self.otel_backend = Some((backend, tracer));
    }

    /// Clone the attached `OtelBackend` and `Tracer`, if any.
    #[cfg(feature = "otel")]
    #[must_use]
    pub fn otel_backend(&self) -> Option<(Arc<effect_otel::OtelBackend>, Arc<effect::Tracer>)> {
        self.otel_backend
            .as_ref()
            .map(|(b, t)| (Arc::clone(b), Arc::clone(t)))
    }

    /// Borrow all registered hooks in order.
    #[must_use]
    pub fn hooks(&self) -> &[Arc<dyn AsgiExtensionHook>] {
        &self.hooks
    }

    /// Report whether no extension hooks and no route table are registered.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.hooks.is_empty() && self.route_table.is_none()
    }

    /// Apply every hook in registration order to the `effect_server::Server`.
    ///
    /// # Errors
    /// Returns the first hook configuration error.
    pub fn apply_all(
        &self,
        mut server: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
        for hook in &self.hooks {
            server = hook.apply_to_server(server)?;
        }
        Ok(server)
    }

    /// Collect projected scope extensions, returning `MemoryError::CapacityExceeded` if hooks
    /// emit more entries than the consumer's configured `max_entries` bound (no silent truncation).
    ///
    /// # Errors
    /// Returns `MemoryError::CapacityExceeded` when projected entries exceed `max_entries`.
    pub fn collect_scope_extensions(
        &self,
        request: &Request,
        max_entries: usize,
    ) -> Result<Vec<OwnedExtensionEntry>, MemoryError> {
        if self.hooks.is_empty() && self.route_table.is_none() {
            return Ok(Vec::new());
        }
        if max_entries == 0 {
            let mut probe = Vec::new();
            if self.route_table.is_some() {
                project_route_match_extension(request, &mut probe);
                if !probe.is_empty() {
                    return Err(MemoryError::CapacityExceeded {
                        resource: 0,
                        requested: probe.len(),
                        available: 0,
                        control: false,
                    });
                }
            }
            for hook in &self.hooks {
                hook.project_scope_extensions(request, &mut probe);
                if !probe.is_empty() {
                    return Err(MemoryError::CapacityExceeded {
                        resource: 0,
                        requested: probe.len(),
                        available: 0,
                        control: false,
                    });
                }
            }
            return Ok(probe);
        }
        let mut out = Vec::with_capacity(max_entries);
        if self.route_table.is_some() {
            project_route_match_extension(request, &mut out);
            if out.len() > max_entries {
                return Err(MemoryError::CapacityExceeded {
                    resource: 0,
                    requested: out.len(),
                    available: max_entries,
                    control: false,
                });
            }
        }
        for hook in &self.hooks {
            hook.project_scope_extensions(request, &mut out);
            if out.len() > max_entries {
                return Err(MemoryError::CapacityExceeded {
                    resource: 0,
                    requested: out.len(),
                    available: max_entries,
                    control: false,
                });
            }
        }
        Ok(out)
    }
}

/// Built-in lightweight header/scope-tag extension hook used for validating the extension seam
/// across the C-ABI (`asgi_extensions_add_demo_tag`).
pub struct DemoHeaderTagHook {
    /// Numeric extension identifier exposed on `AsgiScope`.
    extension_id: u64,
    /// HTTP header name copied into scope extensions and echoed on responses.
    header_name: http::HeaderName,
    /// Optional static response header value appended by `after_response`.
    header_value: Option<http::HeaderValue>,
    /// Fallback tag bytes projected when the incoming request omits `header_name`.
    static_tag: Bytes,
}

impl DemoHeaderTagHook {
    /// Create a header/tag hook; returns `None` if `header_name` is invalid.
    #[must_use]
    pub fn new(extension_id: u64, header_name: &[u8], static_tag: &[u8]) -> Option<Self> {
        let name = http::HeaderName::from_bytes(header_name).ok()?;
        let header_value = http::HeaderValue::from_bytes(static_tag).ok();
        Some(Self {
            extension_id,
            header_name: name,
            header_value,
            static_tag: Bytes::copy_from_slice(static_tag),
        })
    }
}

impl AsgiExtensionHook for DemoHeaderTagHook {
    fn apply_to_server(
        &self,
        server: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
        let name = self.header_name.clone();
        let header_value = self.header_value.clone();
        Ok(effect_server::server! {
            source: server,
            after_response: move |_req, mut resp| {
                if let Some(val) = header_value.clone() {
                    resp.headers_mut().insert(name.clone(), val);
                }
                effect::effect_from_result! { once; result: Ok(resp), }
            },
        })
    }

    fn project_scope_extensions(&self, request: &Request, out: &mut Vec<OwnedExtensionEntry>) {
        let payload = request.headers().get(&self.header_name).map_or_else(
            || self.static_tag.clone(),
            |incoming| Bytes::copy_from_slice(incoming.as_bytes()),
        );
        out.push(OwnedExtensionEntry {
            extension_id: self.extension_id,
            data: payload,
            opaque_handle: core::ptr::null_mut(),
        });
    }
}
