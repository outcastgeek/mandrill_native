//! Thin C-ABI export of `crates/effect_server_web`:
//! - Declarative Layer-1 browser security (`Security`, `Csp`, `ResponseNonce`, `HstsPolicy`,
//!   `CorsPolicy`, `CorsOrigin`, `TrustedForwarding`, `MethodOverride`, `BrowserDefaults`,
//!   `StaticAssets`, `compute_strong_etag`, `effect_server_web::native::zstd`)
//! - Real `Localization` (`web_i18n.rs`), `OutputCache`/`DependentReadThrough`, `Maintenance`,
//!   `Availability`, `Diagnostics`, and `Prometheus` loopback host (`web_subsystems.rs`)
//! - Vite manifests & path-safe RFC 9110 static file serving (`StaticAssets::native()`,
//!   `if_none_match_matches`, `resolve_single_byte_range`).

use crate::abi::{
    MANDRILL_WEB_FLAG_COMPRESSION, MANDRILL_WEB_FLAG_CORS, MANDRILL_WEB_FLAG_CSP_NONCE,
    MANDRILL_WEB_FLAG_ETAG, MANDRILL_WEB_FLAG_HSTS, MANDRILL_WEB_FLAG_OUTPUT_CACHE,
    MandrillAvailabilityConfig, MandrillDiagnosticsSnapshot, MandrillForwardedHeaderKind,
    MandrillI18nLimitsConfig, MandrillOutputCacheConfig, MandrillOutputCacheStats,
    MandrillPrometheusHostConfig, MandrillStatus, MandrillWebPolicyConfig,
    MandrillWebSecurityConfig,
};
use crate::effect_ops::parse_json_value as parse_effect_json;
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, RegionalMap, map_memory_status, read_slice_utf8};
use crate::http::{WebRequestHooks, WebResponseContext};
use crate::http_helpers::encode_url_part;
use crate::memory::REGION_WEB;
use crate::otel::ServiceNameSlot;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use crate::tokio_ops::await_with_prepared_timeout;
use crate::web_i18n::{CultureResolveRequest, I18nSubsystem, LocalePreferenceStatus};
use crate::web_subsystems::{
    AvailabilityHookAction, AvailabilityReportResult, AvailabilitySubsystem, CachedHttpResponse,
    DashboardConfigInput, DashboardSubsystem, DiagnosticsSubsystem, MaintenanceSubsystem,
    ObservabilitySubsystem, OutputCacheError, OutputCacheSubsystem, PrometheusSubsystem,
    RateLimitSubsystem, SessionAdmissionSubsystem, WebApplicationSummary, WebDatabaseStatus,
    WebRateDecision, check_web_database_status, check_web_identity_stage, describe_web_application,
    render_escaped_html_prepared,
};
use effect::memory::{Allocation, Buffer, Bytes, MetadataLock, RegionAllocator, SlotPool};
use effect::{
    Effect, Exit, JsonValue, LogLevel, MetricKind, MetricValue, effect, effect_try_blocking,
    effect_try_future, effect_try_sync, memory_write,
};
use effect_tracing::SinkFieldValue;
use effect_server::native::axum::Router as AxumRouter;
use effect_server::native::axum::body::Body;
use effect_server::native::bytes::Bytes as HttpBytes;
use effect_server::native::headers::ETag;
use effect_server::native::http::header::{
    ACCEPT_ENCODING, ACCESS_CONTROL_ALLOW_HEADERS, ACCESS_CONTROL_ALLOW_METHODS,
    ACCESS_CONTROL_ALLOW_ORIGIN, ACCESS_CONTROL_REQUEST_HEADERS, ACCESS_CONTROL_REQUEST_METHOD,
    CACHE_CONTROL, CONTENT_TYPE, HeaderName, HeaderValue, IF_NONE_MATCH, ORIGIN, VARY,
};
use effect_server::native::http::{self, HeaderMap, Method, StatusCode};
use effect_server::native::tower::{Layer, Service, service_fn};
use effect_server::{
    BodyLimit, ByteRangeOutcome, FieldBounds, FormPolicy, ServerError, TextUnit,
    if_none_match_matches, resolve_single_byte_range,
};
use effect_server_identity::presets::{NativeOsRandomBytes, NativeRandomBytes};
use effect_server_web::availability::AvailabilityError;
use effect_server_web::csp::{Csp, CspDirective, CspSource, CspSources, ResponseNonce};
use effect_server_web::localization::{CultureId, negotiate_accept_language};
use effect_server_web::native::zstd;
use effect_server_web::security::{
    BrowserDefaults, CorsOrigin, CorsOrigins, CorsPolicy, ForwardedHeader, HstsPolicy,
    MethodOverride, Security, StaticAssets, TrustedForwarding, compute_strong_etag,
};
use effect_server_web::{WebError, csp, security};
use std::alloc::Layout;
use std::convert::Infallible;
use std::fs;
use std::future::Future;
use std::io::Read as _;
use std::net::{IpAddr, SocketAddr};
use std::num::{NonZeroU64, NonZeroUsize};
use std::path::{Component, Path, PathBuf};
use std::pin::{Pin, pin};
use std::sync::Arc;
use std::task::{Context, Poll, Waker};
use std::time::Duration;

const DEFAULT_MAX_BODY_BYTES: usize = 16 * 1024 * 1024;
const DEFAULT_ZSTD_LEVEL: i32 = 3;
const MIN_ZSTD_LEVEL: i32 = -7;
const MAX_ZSTD_LEVEL: i32 = 22;
const CSP_BUFFER_SLOTS: usize = 4;
const MIN_CSP_BUFFER_BYTES: usize = 256;

/// Hook implemented by `html.rs` so `mandrill_web_i18n_write_html_sink*` streams
/// HTML-escaped localized text directly into an active `effect_html` sink.
pub trait HtmlTextWriter: Send + Sync + 'static {
    /// HTML-escape and write `text` into `sink_id` with atomic rollback on overflow.
    fn write_escaped_text(&self, sink_id: u64, text: &str) -> BridgeResult<()>;
}

struct SecurityConfigState {
    feature_flags: u32,
    security: Option<Security<ServerError, ()>>,
    cors_wildcard: bool,
    cors_origins: Vec<CorsOrigin>,
    static_dir: Option<PathBuf>,
    default_locale: String,
    max_body_bytes: usize,
    compression_level: i32,
}

impl Default for SecurityConfigState {
    fn default() -> Self {
        Self {
            feature_flags: 0,
            security: None,
            cors_wildcard: false,
            cors_origins: Vec::new(),
            static_dir: None,
            default_locale: String::from("en-US"),
            max_body_bytes: DEFAULT_MAX_BODY_BYTES,
            compression_level: DEFAULT_ZSTD_LEVEL,
        }
    }
}

/// Resolved static file payload ready for `mandrill_web_read_static_file*` C-ABI serialization.
pub struct StaticFileResult {
    pub status: u16,
    pub total_size: u64,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

/// Parameters for `WebState::read_static_file_full`.
pub struct StaticFileRequest<'a> {
    pub prefix: &'a str,
    pub root_dir: &'a str,
    pub req_path: &'a str,
    pub range_hdr: &'a str,
    pub inm_hdr: &'a str,
    pub max_age_secs: u32,
    pub immutable: bool,
}

fn clone_opt_alloc(
    alloc: Option<&RegionAllocator<'static>>,
) -> Option<RegionAllocator<'static>> {
    alloc.and_then(|a| a.try_clone().ok())
}

struct MapExitFuture<F: Future, O> {
    fut: Pin<Box<F>>,
    map: fn(F::Output) -> O,
}

impl<F: Future, O> Future for MapExitFuture<F, O> {
    type Output = O;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        match self.fut.as_mut().poll(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(out) => Poll::Ready((self.map)(out)),
        }
    }
}

/// Complete `effect_server_web` state owned by `MandrillRuntimeInner`.
pub struct WebState {
    env: Arc<MandrillRuntimeEnv>,
    alloc: Option<RegionAllocator<'static>>,
    sec: MetadataLock<SecurityConfigState>,
    csp_buffers: MetadataLock<Option<(usize, SlotPool<'static, Buffer<'static>>)>>,
    i18n: I18nSubsystem,
    output_cache: OutputCacheSubsystem,
    maintenance: MaintenanceSubsystem,
    availability: AvailabilitySubsystem,
    diagnostics: DiagnosticsSubsystem,
    prom: PrometheusSubsystem,
    session_admission: SessionAdmissionSubsystem,
    rate_limit: RateLimitSubsystem,
    observability: ObservabilitySubsystem,
    dashboard: DashboardSubsystem,
    vite: RegionalMap<String, String>,
    html_writer: MetadataLock<Option<Arc<dyn HtmlTextWriter>>>,
    static_version: std::sync::atomic::AtomicU64,
}

impl WebState {
    #[must_use]
    pub fn new(env: Arc<MandrillRuntimeEnv>, alloc: Option<RegionAllocator<'static>>) -> Self {
        let i18n_alloc = clone_opt_alloc(alloc.as_ref());
        let prom_alloc = clone_opt_alloc(alloc.as_ref());
        let session_alloc = clone_opt_alloc(alloc.as_ref());
        Self {
            i18n: I18nSubsystem::new(Arc::clone(&env), i18n_alloc),
            output_cache: OutputCacheSubsystem::new(Arc::clone(&env)),
            maintenance: MaintenanceSubsystem::new(Arc::clone(&env)),
            availability: AvailabilitySubsystem::new(Arc::clone(&env)),
            diagnostics: DiagnosticsSubsystem::new(),
            prom: PrometheusSubsystem::new(Arc::clone(&env), prom_alloc),
            session_admission: SessionAdmissionSubsystem::new(Arc::clone(&env), session_alloc),
            rate_limit: RateLimitSubsystem::new(Arc::clone(&env)),
            observability: ObservabilitySubsystem::new(Arc::clone(&env)),
            dashboard: DashboardSubsystem::new(Arc::clone(&env)),
            env,
            alloc,
            sec: MetadataLock::new(SecurityConfigState::default()),
            csp_buffers: MetadataLock::new(None),
            vite: RegionalMap::new(),
            html_writer: MetadataLock::new(None),
            static_version: std::sync::atomic::AtomicU64::new(0),
        }
    }

    /// Deterministically tear down all regional `REGION_WEB` handles and background tasks.
    pub fn shutdown(&self) {
        self.dashboard.shutdown();
        self.observability.shutdown();
        self.rate_limit.shutdown();
        self.session_admission.shutdown();
        self.prom.shutdown();
        self.output_cache.shutdown();
        self.availability.shutdown();
        self.maintenance.shutdown();
        self.i18n.shutdown();
        self.csp_buffers.with(|slot| *slot = None);
        self.vite.clear_and_release();
    }

    /// Install the `effect_html` sink hook.
    pub fn set_html_writer(&self, writer: Arc<dyn HtmlTextWriter>) {
        self.html_writer.with(|slot| {
            *slot = Some(writer);
        });
    }

    /// Mount configured `effect_server_web::security::StaticAssets::native()` (`ServeDir`)
    /// onto an `effect_server::native::axum::Router` when `static_files` is configured.
    ///
    /// # Errors
    /// Returns `ServerError::Configuration` if the configured static prefix is invalid or conflicts.
    pub fn mount_static_assets(&self, router: AxumRouter) -> Result<AxumRouter, ServerError> {
        let assets_opt = self
            .sec
            .with(|st| st.security.as_ref().and_then(|s| s.static_files.clone()));
        let Some(assets) = assets_opt else {
            return Ok(router);
        };
        if assets.prefix.as_ref() == "/" {
            return Err(ServerError::Configuration(
                "static asset prefix cannot be root '/'".into(),
            ));
        }
        effect_server::Route::validate_literal(&assets.prefix)
            .map_err(|_| ServerError::Configuration("invalid static asset prefix".into()))?;
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            router.nest_service(&assets.prefix, assets.native())
        }))
        .map_err(|_| ServerError::Configuration("native static asset registration conflict".into()))
    }

    fn prepare_csp_buffer_pool(
        &self,
        rt: &MandrillRuntimeInner,
        min_bytes: usize,
    ) -> BridgeResult<SlotPool<'static, Buffer<'static>>> {
        let existing = self.csp_buffers.with(|slot| {
            slot.as_ref()
                .filter(|(cap, _)| *cap >= min_bytes)
                .map(|(_, pool)| pool.try_clone())
        });
        if let Some(pool_res) = existing {
            return pool_res
                .map_err(|e| (map_memory_status(e), "CSP buffer pool clone refused"));
        }
        if rt.memory.allocator(REGION_WEB).is_err() {
            return Err((MandrillStatus::SubsystemDisabled, "web partition disabled"));
        }
        self.csp_buffers.with(|slot| *slot = None);
        let cap = min_bytes.max(MIN_CSP_BUFFER_BYTES);
        let pool = rt
            .memory
            .buffers(REGION_WEB, CSP_BUFFER_SLOTS, Bytes::new(cap))
            .map_err(|e| (map_memory_status(e), "CSP regional buffer pool refused"))?;
        let ret = pool
            .try_clone()
            .map_err(|e| (map_memory_status(e), "CSP buffer pool clone refused"))?;
        self.csp_buffers.with(|slot| *slot = Some((cap, pool)));
        Ok(ret)
    }

    /// Configure Layer-1 `effect_server_web::security::Security` from legacy 80B struct.
    ///
    /// # Safety
    /// Slices inside `cfg` must be valid for the call duration.
    pub unsafe fn configure(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &MandrillWebSecurityConfig,
    ) -> BridgeResult<()> {
        let mut policy = MandrillWebPolicyConfig::defaults();
        policy.feature_flags = cfg.feature_flags;
        policy.hsts_include_subdomains = 1;
        policy.hsts_max_age_secs = u64::from(cfg.hsts_max_age_secs);
        policy.max_body_bytes = cfg.max_body_bytes;
        policy.csp_policy = cfg.csp_policy;
        policy.cors_origins = cfg.cors_origin;
        policy.static_dir = cfg.static_dir;
        policy.default_locale = cfg.default_locale;
        // SAFETY: caller guarantees slices in `cfg` are valid.
        unsafe { self.configure_policy(rt, &policy) }
    }

    /// Configure full Layer-1 `effect_server_web::security::Security` from R12 policy struct.
    ///
    /// # Safety
    /// Slices inside `cfg` must be valid for the call duration.
    pub unsafe fn configure_policy(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &MandrillWebPolicyConfig,
    ) -> BridgeResult<()> {
        // SAFETY: caller guarantees slices inside `cfg` are valid.
        let built = match unsafe { build_security_state(cfg) } {
            Ok(b) => b,
            Err((st, msg)) => {
                if msg.contains("CSP") {
                    self.env.otel_emit_borrowed(
                        LogLevel::Warn,
                        "effect_server_web::csp",
                        "web.csp.policy_invalid",
                        &[("reason", SinkFieldValue::Str(msg))],
                    );
                }
                return Err((st, msg));
            }
        };
        let needed_csp_bytes = built
            .security
            .as_ref()
            .and_then(|s| s.csp.as_ref())
            .and_then(|c| {
                let nbytes = if c.needs_nonce() {
                    ResponseNonce::HEX_NONCE_BYTES
                } else {
                    0
                };
                c.prepared_header_bytes(nbytes).ok().map(Bytes::get)
            });
        if let Some(bytes) = needed_csp_bytes
            && rt.memory.allocator(REGION_WEB).is_ok()
        {
            let _ = self.prepare_csp_buffer_pool(rt, bytes)?;
        }
        let static_changed = built
            .security
            .as_ref()
            .and_then(|s| s.static_files.as_ref())
            .map(|a| (a.prefix.clone(), a.directory.clone(), a.append_index));
        let prev_static = self.sec.with(|st| {
            let prev = st
                .security
                .as_ref()
                .and_then(|s| s.static_files.as_ref())
                .map(|a| (a.prefix.clone(), a.directory.clone(), a.append_index));
            *st = built;
            prev
        });
        if prev_static != static_changed {
            let _ = self
                .static_version
                .fetch_add(1, std::sync::atomic::Ordering::Release);
        }
        Ok(())
    }

    /// Generate a fresh 128-bit CSPRNG `ResponseNonce` and render `Csp::header_prepared`
    /// backed by a regional `Buffer<'static>` from `REGION_WEB`.
    pub fn generate_csp_header(&self, rt: &MandrillRuntimeInner) -> BridgeResult<(String, String)> {
        let nonce = generate_response_nonce()?;
        let csp_opt = self
            .sec
            .with(|st| st.security.as_ref().and_then(|s| s.csp.clone()));
        let policy = match csp_opt {
            Some(c) => {
                let Ok(p) = c.ensure_script_nonce() else {
                    self.env.otel_emit_borrowed(
                        LogLevel::Warn,
                        "effect_server_web::csp",
                        "web.csp.policy_invalid",
                        &[("reason", SinkFieldValue::Str("script_src_rejects_nonce"))],
                    );
                    return Err((MandrillStatus::InvalidConfig, "CSP script-src rejects nonce"));
                };
                p
            }
            None => build_default_nonce_csp()?,
        };
        let required = policy
            .prepared_header_bytes(ResponseNonce::HEX_NONCE_BYTES)
            .map_err(|_| (MandrillStatus::InvalidConfig, "CSP prepared header sizing failed"))?;
        let pool = self.prepare_csp_buffer_pool(rt, required.get())?;
        let mut lease = pool
            .checkout()
            .map_err(|e| (map_memory_status(e), "CSP regional buffer checkout refused"))?;
        lease.clear();
        let hdr = policy
            .header_prepared(Some(&nonce), lease)
            .map_err(|_| (MandrillStatus::InvalidConfig, "CSP prepared header render failed"))?;
        let hdr_str = hdr
            .to_str()
            .map_err(|_| (MandrillStatus::InternalDefect, "non-UTF-8 CSP header"))?
            .to_owned();
        drop(hdr);
        Ok((nonce.as_str().to_owned(), hdr_str))
    }

    /// Check `origin` against configured `effect_server_web::security::CorsOrigin` allowlist.
    pub fn check_cors_origin(&self, origin: &str) -> BridgeResult<()> {
        let Ok(parsed) = CorsOrigin::new(origin) else {
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_server_web::security",
                "web.cors.rejected",
                &[("reason", SinkFieldValue::Str("invalid_origin"))],
            );
            self.env.otel_record_metric_once(
                "web_cors_rejections_total",
                MetricKind::Counter,
                &[("reason", "invalid_origin")],
                MetricValue::Counter(1),
            );
            return Err((MandrillStatus::Forbidden, "invalid or disallowed CORS origin"));
        };
        let allowed = self.sec.with(|st| {
            let enabled = (st.feature_flags & MANDRILL_WEB_FLAG_CORS) != 0
                || st.cors_wildcard
                || !st.cors_origins.is_empty();
            enabled && (st.cors_wildcard || st.cors_origins.iter().any(|o| o == &parsed))
        });
        if allowed {
            Ok(())
        } else {
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_server_web::security",
                "web.cors.rejected",
                &[("reason", SinkFieldValue::Str("origin_not_allowed"))],
            );
            self.env.otel_record_metric_once(
                "web_cors_rejections_total",
                MetricKind::Counter,
                &[("reason", "origin_not_allowed")],
                MetricValue::Counter(1),
            );
            Err((MandrillStatus::Forbidden, "CORS origin not in allowlist"))
        }
    }

    /// Evaluate a CORS preflight request through real `CorsPolicy::native()` (`CorsLayer`).
    pub fn check_cors_preflight(
        &self,
        origin: &str,
        req_method: &str,
        req_headers: &str,
    ) -> BridgeResult<(bool, Vec<(String, String)>)> {
        let cors_opt = self
            .sec
            .with(|st| st.security.as_ref().and_then(|s| s.cors.clone()));
        let Some(cors) = cors_opt else {
            return Ok((false, Vec::new()));
        };
        let res = run_cors_preflight(&cors, origin, req_method, req_headers)?;
        if !res.0 {
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_server_web::security",
                "web.cors.rejected",
                &[("reason", SinkFieldValue::Str("preflight_rejected"))],
            );
            self.env.otel_record_metric_once(
                "web_cors_rejections_total",
                MetricKind::Counter,
                &[("reason", "preflight_rejected")],
                MetricValue::Counter(1),
            );
        }
        Ok(res)
    }

    /// Resolve effective client/scheme/authority via configured `TrustedForwarding::resolve`.
    pub fn resolve_forwarding(
        &self,
        peer_addr: &str,
        headers: &[(&str, &str)],
    ) -> BridgeResult<(String, String, String)> {
        let peer = parse_peer_socket_addr(peer_addr)?;
        let header_map = build_header_map(headers)?;
        let tf_opt = self
            .sec
            .with(|st| st.security.as_ref().and_then(|s| s.forwarded_from.clone()));
        let Some(tf) = tf_opt else {
            return Ok((peer.ip().to_string(), String::new(), String::new()));
        };
        let Ok(resolved) = tf.resolve(peer, &header_map) else {
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_server_web::security",
                "web.forwarding.rejected",
                &[("reason", SinkFieldValue::Str("invalid_or_untrusted_forwarding"))],
            );
            return Err((
                MandrillStatus::ProtocolError,
                "malformed or rejected forwarding headers",
            ));
        };
        let scheme = resolved
            .scheme
            .map_or_else(String::new, |s| s.as_str().to_owned());
        let authority = resolved
            .authority
            .map_or_else(String::new, |a| a.as_str().to_owned());
        Ok((resolved.client.to_string(), scheme, authority))
    }

    // ---- Localization delegation (`web_i18n.rs`) ----

    pub fn i18n_configure_limits(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &MandrillI18nLimitsConfig,
    ) -> BridgeResult<()> {
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        self.i18n.configure_limits(rt, cfg, &default_loc)
    }

    pub fn i18n_register(
        &self,
        rt: &MandrillRuntimeInner,
        locale: &str,
        key: &str,
        message: &str,
    ) -> BridgeResult<()> {
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        self.i18n.register(rt, locale, key, message, &default_loc)
    }

    pub fn i18n_stage(&self, locale: &str, key: &str, message: &str) -> BridgeResult<()> {
        self.i18n.stage(locale, key, message)
    }

    pub fn i18n_publish(&self, rt: &MandrillRuntimeInner) -> BridgeResult<u64> {
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        self.i18n.publish(rt, &default_loc)
    }

    pub fn i18n_load_dir(
        &self,
        rt: &MandrillRuntimeInner,
        dir_path: &str,
    ) -> BridgeResult<(u64, usize)> {
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        self.i18n.load_dir(rt, dir_path, &default_loc)
    }

    pub fn i18n_reload(&self, rt: &MandrillRuntimeInner) -> BridgeResult<(u64, usize)> {
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        self.i18n.reload(rt, &default_loc)
    }

    pub fn i18n_pin_request(
        &self,
        accept_language: &str,
        explicit_locale: &str,
    ) -> BridgeResult<(u64, String)> {
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        self.i18n
            .pin_request(accept_language, explicit_locale, &default_loc)
    }

    pub fn i18n_translate_args(
        &self,
        gen_id: u64,
        locale_or_accept: &str,
        key: &str,
        args: &[(&str, &str)],
    ) -> BridgeResult<(String, String)> {
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        self.i18n
            .translate_args(gen_id, locale_or_accept, key, args, &default_loc)
    }

    pub fn i18n_write_html_sink_args(
        &self,
        gen_id: u64,
        locale_or_accept: &str,
        key: &str,
        args: &[(&str, &str)],
        sink_id: u64,
    ) -> BridgeResult<()> {
        let (_, text) = self.i18n_translate_args(gen_id, locale_or_accept, key, args)?;
        let writer = self.html_writer.with(|slot| slot.clone());
        let Some(w) = writer else {
            return Err((MandrillStatus::NotFound, "HTML sink subsystem not wired"));
        };
        w.write_escaped_text(sink_id, &text)
    }

    pub fn i18n_preferences_init(
        &self,
        rt: &MandrillRuntimeInner,
        buffered: u32,
        maximum_offers: u32,
        offer_deadline_ms: u64,
    ) -> BridgeResult<()> {
        self.i18n
            .init_preferences(rt, buffered, maximum_offers, offer_deadline_ms)
    }

    pub fn i18n_preferences_submit(&self, user: &str, locale: &str) -> BridgeResult<bool> {
        self.i18n.submit_preference(user, locale)
    }

    pub fn i18n_preferences_status(&self) -> BridgeResult<LocalePreferenceStatus> {
        self.i18n.preference_status()
    }

    pub fn i18n_resolve_cultures(
        &self,
        user: &str,
        accept_language: &str,
        explicit_ui: &str,
        explicit_fmt: &str,
    ) -> BridgeResult<(String, String)> {
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        self.i18n.resolve_cultures(&CultureResolveRequest {
            user,
            accept_language,
            explicit_ui,
            explicit_fmt,
            default_locale: &default_loc,
        })
    }

    // ---- SessionAdmission & RateLimit delegation (`web_subsystems.rs`) ----

    pub fn session_admission_init(
        &self,
        rt: &MandrillRuntimeInner,
        maximum: u32,
    ) -> BridgeResult<()> {
        self.session_admission.init(rt, maximum)
    }

    pub fn session_acquire(&self) -> BridgeResult<u64> {
        self.session_admission.acquire()
    }

    pub fn session_release(&self, session_id: u64) -> BridgeResult<()> {
        self.session_admission.release(session_id)
    }

    pub fn session_active(&self) -> BridgeResult<usize> {
        self.session_admission.active()
    }

    pub fn session_admission_shutdown(&self) -> BridgeResult<()> {
        self.session_admission.shutdown_admission()
    }

    pub fn rate_limit_init(
        &self,
        rt: &MandrillRuntimeInner,
        capacity: u64,
        period_ms: u64,
        max_partitions: u32,
    ) -> BridgeResult<()> {
        self.rate_limit.init(rt, capacity, period_ms, max_partitions)
    }

    pub fn rate_limit_enforce(
        &self,
        partition_key: &str,
        cost: u64,
        now_utc_ms: i64,
    ) -> BridgeResult<WebRateDecision> {
        self.rate_limit.enforce(partition_key, cost, now_utc_ms)
    }

    // ---- Application, Observability, Dashboard, Database, Identity, Rendering ----

    pub fn application_describe(
        &self,
        listen_addr: &str,
        protocols: u32,
    ) -> BridgeResult<WebApplicationSummary> {
        let has_static = self
            .sec
            .with(|st| st.security.as_ref().is_some_and(|s| s.static_files.is_some()));
        let _mounted = self
            .mount_static_assets(AxumRouter::new())
            .map_err(|_| (MandrillStatus::InvalidConfig, "static assets mount validation failed"))?;
        let summary = describe_web_application(&self.env, listen_addr, protocols, has_static)?;
        self.env.otel_emit_borrowed(
            LogLevel::Debug,
            "effect_server_web::application",
            "web.application.described",
            &[("has_static", SinkFieldValue::Bool(has_static))],
        );
        Ok(summary)
    }

    pub fn observability_configure(
        &self,
        rt: &MandrillRuntimeInner,
        enabled: bool,
        span_name: &str,
        max_concurrent_spans: u32,
    ) -> BridgeResult<()> {
        self.observability
            .configure(rt, enabled, span_name, max_concurrent_spans)
    }

    #[must_use]
    pub fn observability_status(&self) -> (bool, u32, ServiceNameSlot) {
        self.observability.status()
    }

    pub fn dashboard_configure(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &DashboardConfigInput<'_>,
    ) -> BridgeResult<()> {
        self.dashboard.configure(rt, cfg)
    }

    pub fn dashboard_check_access_and_snapshot(
        &self,
        role: &str,
    ) -> BridgeResult<(bool, String, MandrillDiagnosticsSnapshot)> {
        self.dashboard.check_access_and_snapshot(role)
    }

    pub fn database_status(
        rt: &MandrillRuntimeInner,
        pool_id: u64,
        prepared_readiness: bool,
    ) -> BridgeResult<WebDatabaseStatus> {
        check_web_database_status(rt, pool_id, prepared_readiness)
    }

    pub fn identity_stage_check(
        rt: &MandrillRuntimeInner,
        stage_kind: u32,
        max_concurrent: u32,
        header_bytes: usize,
        header_value: &str,
    ) -> BridgeResult<bool> {
        check_web_identity_stage(
            rt,
            stage_kind,
            max_concurrent,
            header_bytes,
            header_value,
        )
    }

    pub fn render_escaped_html(
        rt: &MandrillRuntimeInner,
        prefix_markup: &str,
        escaped_text: &str,
        suffix_markup: &str,
        buffer_bytes: usize,
    ) -> BridgeResult<String> {
        render_escaped_html_prepared(
            rt,
            prefix_markup,
            escaped_text,
            suffix_markup,
            buffer_bytes,
        )
    }

    // ---- OutputCache & DependentReadThrough delegation (`web_subsystems.rs`) ----

    /// Configure regional `OutputCache` + `DependentReadThrough` in `REGION_WEB`.
    ///
    /// # Safety
    /// Slices inside `cfg` must be valid for reads.
    pub unsafe fn output_cache_configure(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &MandrillOutputCacheConfig,
    ) -> BridgeResult<()> {
        // SAFETY: forwarded from caller.
        unsafe { self.output_cache.configure(rt, cfg) }
    }

    #[must_use]
    pub fn output_cache_stats(&self) -> MandrillOutputCacheStats {
        self.output_cache.stats()
    }

    pub fn cache_invalidate_dependency(&self, dep: &str) -> BridgeResult<()> {
        self.output_cache.invalidate_dependency(dep)
    }

    // ---- Maintenance & Admission delegation (`web_subsystems.rs`) ----

    pub fn maintenance_init(
        &self,
        rt: &MandrillRuntimeInner,
        initial_mode: u32,
        retry_after_secs: u64,
    ) -> BridgeResult<()> {
        self.maintenance.init(rt, initial_mode, retry_after_secs)
    }

    pub fn maintenance_set_mode(&self, mode: u32) -> BridgeResult<()> {
        self.maintenance.set_mode(mode)
    }

    #[must_use]
    pub fn maintenance_get_mode(&self) -> u32 {
        self.maintenance.get_mode()
    }

    pub fn maintenance_check(&self, admission_class: u32) -> BridgeResult<(bool, Vec<(String, String)>)> {
        self.maintenance.check(admission_class)
    }

    // ---- Availability & Probes delegation (`web_subsystems.rs`) ----

    /// Configure `Availability` + `PreparedAvailability` in `REGION_WEB`.
    ///
    /// # Safety
    /// Slices and probe array inside `cfg` must be valid for reads.
    pub unsafe fn availability_configure(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &MandrillAvailabilityConfig,
    ) -> BridgeResult<()> {
        // SAFETY: forwarded from caller.
        unsafe { self.availability.configure(rt, cfg, &self.maintenance) }
    }

    pub fn availability_report(&self, role: u32) -> BridgeResult<AvailabilityReportResult> {
        self.availability.report(role)
    }

    // ---- Diagnostics delegation (`web_subsystems.rs`) ----

    pub fn diagnostics_snapshot(&self) -> BridgeResult<MandrillDiagnosticsSnapshot> {
        let res = self.diagnostics.snapshot();
        if res.is_err() {
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_server_web::diagnostics",
                "web.diagnostics.snapshot_failed",
                &[],
            );
        }
        res
    }

    // ---- Prometheus & Loopback Host delegation (`web_subsystems.rs`) ----

    pub fn prometheus_inc_counter(&self, name: &str, help: &str, delta: u64) -> BridgeResult<()> {
        self.prom.inc_counter(name, help, delta)
    }

    pub fn prometheus_inc_counter_labeled(
        &self,
        name: &str,
        help: &str,
        labels: &[(&str, &str)],
        delta: u64,
    ) -> BridgeResult<()> {
        self.prom.inc_counter_labeled(name, help, labels, delta)
    }

    pub fn prometheus_set_gauge(
        &self,
        name: &str,
        help: &str,
        labels: &[(&str, &str)],
        value: f64,
    ) -> BridgeResult<()> {
        self.prom.set_gauge(name, help, labels, value)
    }

    pub fn prometheus_observe_histogram(
        &self,
        name: &str,
        help: &str,
        labels: &[(&str, &str)],
        buckets: &[f64],
        value: f64,
    ) -> BridgeResult<()> {
        self.prom
            .observe_histogram(name, help, labels, buckets, value)
    }

    pub fn prometheus_scrape(&self) -> BridgeResult<String> {
        self.prom.scrape()
    }

    /// Start an isolated loopback Prometheus exporter host in `REGION_WEB`.
    ///
    /// # Safety
    /// Slices inside `cfg` must be valid for reads.
    pub unsafe fn prometheus_start_loopback(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &MandrillPrometheusHostConfig,
    ) -> BridgeResult<u16> {
        // SAFETY: forwarded from caller.
        unsafe { self.prom.start_loopback(rt, cfg) }
    }

    pub fn prometheus_stop_loopback(&self) {
        self.prom.stop_loopback();
    }

    // ---- Vite manifest & RFC 9110 static file serving ----

    /// Load a Vite manifest (`.vite/manifest.json` or `manifest.json`) using `effect_try_blocking!`
    /// + regional `REGION_WEB` allocation and `effect::codec!`.
    pub fn load_vite_manifest(&self, static_dir: &str) -> BridgeResult<usize> {
        let alloc = self
            .alloc
            .as_ref()
            .ok_or((MandrillStatus::SubsystemDisabled, "web partition disabled"))?;
        let alloc_bg = alloc
            .try_clone()
            .map_err(|e| (map_memory_status(e), "web allocator clone refused"))?;
        let max_bytes = self.sec.with(|st| st.max_body_bytes);
        let dir = PathBuf::from(static_dir);
        let read_eff: Effect<Allocation<'static>, (MandrillStatus, &'static str), MandrillRuntimeEnv> =
            effect_try_blocking! {
                once;
                body: move |cancel| {
                    if cancel.is_requested() {
                        return Err((MandrillStatus::Cancelled, "Vite manifest read cancelled"));
                    }
                    let candidate_dot = dir.join(".vite").join("manifest.json");
                    let candidate_root = dir.join("manifest.json");
                    let path = if candidate_dot.is_file() {
                        candidate_dot
                    } else if candidate_root.is_file() {
                        candidate_root
                    } else {
                        return Err((MandrillStatus::NotFound, "Vite manifest.json not found"));
                    };
                    read_bounded_file_into_region(&path, &alloc_bg, max_bytes, "Vite manifest")
                },
                on_error: core::convert::identity,
            };
        let buf = match self
            .env
            .block_on_framed(&read_eff)
            .map_err(|e| (map_memory_status(e), "Vite manifest blocking frame refused"))?
        {
            Exit::Success(buf) => buf,
            Exit::Fail(err) => return Err(err),
            Exit::Interrupted => {
                return Err((MandrillStatus::Cancelled, "Vite manifest read interrupted"));
            }
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                return Err((MandrillStatus::InternalDefect, "Vite manifest read defect"));
            }
        };
        let raw = core::str::from_utf8(&buf)
            .map_err(|_| (MandrillStatus::InvalidArg, "Vite manifest must be valid UTF-8"))?;
        let val = parse_effect_json(raw, 64)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid Vite manifest JSON"))?;
        drop(buf);
        let JsonValue::Object(entries) = val else {
            return Err((MandrillStatus::InvalidArg, "Vite manifest root must be JSON object"));
        };
        let cap = self.env.handle_capacity();
        self.vite.clear_and_release();
        for (k, v) in entries {
            if let JsonValue::Object(fields) = v
                && let Some((_, JsonValue::String(file))) =
                    fields.iter().find(|(fk, _)| *fk == "file")
            {
                let _ = self.vite.insert_in(
                    alloc,
                    cap,
                    k,
                    file.clone(),
                    "Vite manifest regional capacity refused",
                )?;
            }
        }
        Ok(self.vite.len())
    }

    /// Resolve a Vite logical asset key to its hashed output path.
    pub fn resolve_vite_asset(&self, key: &str) -> BridgeResult<String> {
        self.vite.with_entries(|entries| {
            entries
                .iter()
                .find(|(k, _)| k == key)
                .map(|(_, v)| v.clone())
                .ok_or((MandrillStatus::NotFound, "Vite asset key not found"))
        })
    }

    /// Path-safe RFC 9110 static file reader backed by `effect_try_blocking!` (`TokioBlocking`),
    /// regional `REGION_WEB` allocation, `StaticAssets::native()`, `compute_strong_etag`,
    /// `if_none_match_matches`, and `resolve_single_byte_range`.
    pub fn read_static_file_full(&self, req: &StaticFileRequest<'_>) -> BridgeResult<StaticFileResult> {
        let StaticFileRequest {
            prefix,
            root_dir,
            req_path,
            ..
        } = *req;
        let alloc = self
            .alloc
            .as_ref()
            .ok_or((MandrillStatus::SubsystemDisabled, "web partition disabled"))?;
        let alloc_bg = alloc
            .try_clone()
            .map_err(|e| (map_memory_status(e), "web allocator clone refused"))?;
        let (base_root, max_bytes) = self.sec.with(|st| {
            let root = if root_dir.trim().is_empty() {
                st.static_dir.clone()
            } else {
                Some(PathBuf::from(root_dir))
            };
            (root, st.max_body_bytes)
        });
        let base_root =
            base_root.ok_or((MandrillStatus::NotFound, "static_dir not configured"))?;
        let rel = strip_static_prefix(prefix, req_path)?;
        let safe_rel = validate_safe_rel_path(rel)?;
        let safe_rel_bg = safe_rel.clone();
        let read_eff: Effect<
            (PathBuf, Allocation<'static>),
            (MandrillStatus, &'static str),
            MandrillRuntimeEnv,
        > = effect_try_blocking! {
            once;
            body: move |cancel| {
                if cancel.is_requested() {
                    return Err((MandrillStatus::Cancelled, "static file read cancelled"));
                }
                let canon_root = fs::canonicalize(&base_root)
                    .map_err(|_| (MandrillStatus::NotFound, "static root dir missing"))?;
                let canon_file = fs::canonicalize(canon_root.join(&safe_rel_bg))
                    .map_err(|_| (MandrillStatus::NotFound, "static file not found"))?;
                if !canon_file.starts_with(&canon_root) || !canon_file.is_file() {
                    return Err((MandrillStatus::Forbidden, "static file escapes root"));
                }
                let buf =
                    read_bounded_file_into_region(&canon_file, &alloc_bg, max_bytes, "static file")?;
                Ok((canon_root, buf))
            },
            on_error: core::convert::identity,
        };
        let (canon_root, buf) = match self
            .env
            .block_on_framed(&read_eff)
            .map_err(|e| (map_memory_status(e), "static file blocking frame refused"))?
        {
            Exit::Success(pair) => pair,
            Exit::Fail(err) => return Err(err),
            Exit::Interrupted => {
                return Err((MandrillStatus::Cancelled, "static file read interrupted"));
            }
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                return Err((MandrillStatus::InternalDefect, "static file read defect"));
            }
        };
        finalize_static_file_response(&self.env, &canon_root, &safe_rel, &buf, req)
    }
}

fn finalize_static_file_response(
    env: &Arc<MandrillRuntimeEnv>,
    canon_root: &Path,
    safe_rel: &Path,
    bytes: &[u8],
    req: &StaticFileRequest<'_>,
) -> BridgeResult<StaticFileResult> {
    let total_size = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
    let etag = compute_strong_etag(bytes)
        .map_err(|_| (MandrillStatus::InternalDefect, "ETag computation failed"))?;
    let etag_str = format_etag_string(&etag)?;
    let cache_ctl = format_cache_control(req.max_age_secs, req.immutable);
    let mime = resolve_static_mime_via_serve_dir(env, canon_root, safe_rel);

    let headers = vec![
        (String::from("Content-Type"), mime),
        (String::from("ETag"), etag_str),
        (String::from("Accept-Ranges"), String::from("bytes")),
        (String::from("Cache-Control"), cache_ctl),
    ];
    if !req.inm_hdr.trim().is_empty()
        && if_none_match_matches(req.inm_hdr, &etag)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid If-None-Match header"))?
    {
        return Ok(StaticFileResult {
            status: 304,
            total_size,
            headers,
            body: Vec::new(),
        });
    }
    apply_static_byte_range(req.range_hdr, &etag, total_size, headers, bytes)
}

impl WebRequestHooks for WebState {
    fn prepare_request(&self, headers: &HeaderMap) -> (String, String) {
        let (nonce_on, default_loc) = self.sec.with(|st| {
            (
                (st.feature_flags & MANDRILL_WEB_FLAG_CSP_NONCE) != 0,
                st.default_locale.clone(),
            )
        });
        let nonce = if nonce_on {
            generate_response_nonce().map_or_default(|n| n.as_str().to_owned())
        } else {
            String::new()
        };
        let accept = headers
            .get(http::header::ACCEPT_LANGUAGE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("");
        let locale = self.i18n.negotiate_for_headers(accept, &default_loc);
        (nonce, locale)
    }

    fn resolve_secure_transport(&self, peer_addr: Option<SocketAddr>, headers: &HeaderMap) -> bool {
        let Some(peer) = peer_addr else {
            return false;
        };
        let tf_opt = self
            .sec
            .with(|st| st.security.as_ref().and_then(|s| s.forwarded_from.clone()));
        let Some(tf) = tf_opt else {
            return false;
        };
        if let Ok(res) = tf.resolve(peer, headers) {
            res.scheme == Some(http::uri::Scheme::HTTPS)
        } else {
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_server_web::security",
                "web.forwarding.rejected",
                &[("reason", SinkFieldValue::Str("untrusted_or_malformed_peer"))],
            );
            false
        }
    }

    fn check_before_request<'a>(
        &'a self,
        method: &'a Method,
        path: &'a str,
        query: Option<&'a str>,
        headers: &'a HeaderMap,
    ) -> Pin<Box<dyn Future<Output = Option<http::Response<Body>>> + Send + 'a>> {
        if *method == Method::GET
            && let Some(action) = self.availability.standard_path_effect(path)
        {
            return match action {
                AvailabilityHookAction::Ready(rep) => {
                    Box::pin(core::future::ready(Some(build_availability_http_response(rep))))
                }
                AvailabilityHookAction::Run(eff, frames) => {
                    let run_fut = effect! {
                        run_with_frames;
                        program: eff,
                        environment: Arc::clone(&self.env),
                        frames: frames,
                    };
                    Box::pin(MapExitFuture {
                        fut: Box::pin(run_fut),
                        map: exit_to_availability_response,
                    })
                }
            };
        }
        if let Some(rej_hdrs) = self.maintenance.check_http_request(method) {
            return Box::pin(core::future::ready(Some(build_maintenance_http_response(
                &rej_hdrs,
            ))));
        }
        let cache_on = self
            .sec
            .with(|st| (st.feature_flags & MANDRILL_WEB_FLAG_OUTPUT_CACHE) != 0);
        if cache_on
            && let Some((eff, frames)) =
                self.output_cache
                    .lookup_request_effect(method, path, query, headers)
        {
            let run_fut = effect! {
                run_with_frames;
                program: eff,
                environment: Arc::clone(&self.env),
                frames: frames,
            };
            return Box::pin(MapExitFuture {
                fut: Box::pin(run_fut),
                map: exit_to_cached_response,
            });
        }
        Box::pin(core::future::ready(None))
    }

    fn postprocess_finite_response<'a>(
        &'a self,
        ctx: &'a WebResponseContext<'a>,
        status: &'a mut StatusCode,
        headers: &'a mut Vec<(String, String)>,
        content_type: &'a str,
        body: &'a mut HttpBytes,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + 'a>> {
        let (flags, comp_level) = self.sec.with(|st| (st.feature_flags, st.compression_level));
        let store_task = if (flags & MANDRILL_WEB_FLAG_OUTPUT_CACHE) != 0 {
            let snapshot = CachedHttpResponse {
                status: status.as_u16(),
                content_type: content_type.to_owned(),
                headers: headers.clone(),
                body: body.to_vec(),
            };
            self.output_cache.store_response_effect(
                ctx.method,
                ctx.path,
                ctx.query,
                ctx.req_headers,
                &snapshot,
            )
        } else {
            None
        };
        apply_etag_and_compression(flags, comp_level, ctx.req_headers, status, headers, body);
        if let Some((eff, frames)) = store_task {
            let run_fut = effect! {
                run_with_frames;
                program: eff,
                environment: Arc::clone(&self.env),
                frames: frames,
            };
            Box::pin(MapExitFuture {
                fut: Box::pin(run_fut),
                map: discard_store_exit,
            })
        } else {
            Box::pin(core::future::ready(()))
        }
    }

    fn apply_response_headers(&self, ctx: &WebResponseContext<'_>, response: &mut http::Response<Body>) {
        let parsed_nonce = if ctx.nonce.is_empty() {
            None
        } else {
            ResponseNonce::new(ctx.nonce).ok()
        };
        let secure = self.resolve_secure_transport(ctx.peer_addr, ctx.req_headers);
        let csp_pool = self
            .csp_buffers
            .with(|slot| slot.as_ref().and_then(|(_, pool)| pool.try_clone().ok()));
        let (cors_opt, flags) = self.sec.with(|st| {
            if let Some(sec) = &st.security {
                let _ = sec.wrap_headers_with(
                    response.headers_mut(),
                    secure,
                    |csp| render_csp_with_optional_pool(csp_pool.as_ref(), csp, parsed_nonce.as_ref()),
                    || sec.hsts.map(HstsPolicy::header).transpose(),
                );
            }
            (
                st.security.as_ref().and_then(|s| s.cors.clone()),
                st.feature_flags,
            )
        });
        if (flags & MANDRILL_WEB_FLAG_CORS) != 0
            && let Some(cors) = cors_opt
            && let Some(origin_hv) = ctx.req_headers.get(ORIGIN)
            && let Ok(origin_str) = origin_hv.to_str()
        {
            apply_cors_response_headers(&cors, origin_str, response.headers_mut());
        }
    }

    fn max_body_bytes(&self) -> usize {
        self.sec.with(|st| st.max_body_bytes)
    }

    fn mount_extra_routes(
        &self,
        router: effect_server::native::axum::Router,
    ) -> effect_server::native::axum::Router {
        let has_static = self
            .sec
            .with(|st| st.security.as_ref().is_some_and(|s| s.static_files.is_some()));
        if !has_static {
            return router;
        }
        self.mount_static_assets(router.clone())
            .unwrap_or(router)
    }

    fn extra_routes_version(&self) -> u64 {
        self.static_version
            .load(std::sync::atomic::Ordering::Acquire)
    }

    fn observability_config(&self) -> Option<(String, u32)> {
        let (enabled, max_spans, span_name) = self.observability.status();
        enabled.then(|| (span_name.as_str().to_owned(), max_spans))
    }
}

fn render_csp_with_optional_pool(
    pool_opt: Option<&SlotPool<'static, Buffer<'static>>>,
    csp: &Csp,
    nonce: Option<&ResponseNonce>,
) -> Result<HeaderValue, WebError> {
    if let Some(pool) = pool_opt
        && let Ok(mut lease) = pool.checkout()
    {
        lease.clear();
        return csp.header_prepared(nonce, lease);
    }
    csp.header(nonce)
}

// ---------------------------------------------------------------------------
// Security Policy Parsing & `security!` / `csp!` Construction
// ---------------------------------------------------------------------------

struct ParsedSecurityParts {
    browser_defaults: BrowserDefaults,
    body_limit: BodyLimit,
    csp: Option<Csp>,
    nonce_on: bool,
    hsts: Option<HstsPolicy>,
    cors: Option<CorsPolicy>,
    cors_wildcard: bool,
    cors_origins: Vec<CorsOrigin>,
    forwarded_from: Option<TrustedForwarding>,
    method_override: Option<MethodOverride>,
    static_files: Option<StaticAssets>,
    static_dir: Option<PathBuf>,
    default_locale: String,
    compression_level: i32,
}

unsafe fn build_security_state(cfg: &MandrillWebPolicyConfig) -> BridgeResult<SecurityConfigState> {
    // SAFETY: caller guarantees slices inside `cfg` are valid.
    let parts = unsafe { parse_security_parts(cfg)? };
    let max_body_bytes = parts.body_limit.bytes();
    let mut sec = assemble_security_via_macro(
        parts.browser_defaults,
        parts.body_limit,
        parts.csp,
        parts.nonce_on,
        parts.method_override,
        parts.static_files,
    )?;
    attach_transport_policies(&mut sec, parts.hsts, parts.cors, parts.forwarded_from)?;
    Ok(SecurityConfigState {
        feature_flags: cfg.feature_flags,
        security: Some(sec),
        cors_wildcard: parts.cors_wildcard,
        cors_origins: parts.cors_origins,
        static_dir: parts.static_dir,
        default_locale: parts.default_locale,
        max_body_bytes,
        compression_level: parts.compression_level,
    })
}

unsafe fn parse_security_parts(cfg: &MandrillWebPolicyConfig) -> BridgeResult<ParsedSecurityParts> {
    // SAFETY: caller guarantees slices in `cfg` are valid.
    let (csp_raw, ref_raw, frame_raw, locale_raw) = unsafe {
        (
            read_slice_utf8(cfg.csp_policy).map_err(|st| (st, "invalid csp_policy"))?,
            read_slice_utf8(cfg.referrer_policy).map_err(|st| (st, "invalid referrer_policy"))?,
            read_slice_utf8(cfg.frame_options).map_err(|st| (st, "invalid frame_options"))?,
            read_slice_utf8(cfg.default_locale).map_err(|st| (st, "invalid default_locale"))?,
        )
    };
    let browser_defaults = BrowserDefaults {
        referrer: parse_header_or_default(ref_raw, "strict-origin-when-cross-origin")?,
        frame: parse_header_or_default(frame_raw, "DENY")?,
    };
    let max_body = if cfg.max_body_bytes == 0 {
        DEFAULT_MAX_BODY_BYTES
    } else {
        usize::try_from(cfg.max_body_bytes)
            .map_err(|_| (MandrillStatus::InvalidConfig, "max_body_bytes exceeds usize"))?
    };
    let body_limit = BodyLimit::new(
        NonZeroUsize::new(max_body)
            .ok_or((MandrillStatus::InvalidConfig, "max_body_bytes must be > 0"))?,
    );
    let nonce_on = (cfg.feature_flags & MANDRILL_WEB_FLAG_CSP_NONCE) != 0;
    let csp = parse_csp_policy(csp_raw, nonce_on)?;
    let hsts = parse_hsts_policy(cfg)?;
    // SAFETY: forwarded from caller.
    let (cors, cors_wildcard, cors_origins) = unsafe { parse_cors_policy(cfg)? };
    // SAFETY: forwarded from caller.
    let forwarded_from = unsafe { parse_trusted_forwarding(cfg)? };
    // SAFETY: forwarded from caller.
    let method_override = unsafe { parse_method_override(cfg)? };
    // SAFETY: forwarded from caller.
    let (static_files, static_dir) = unsafe { parse_static_assets(cfg)? };
    let default_locale = if locale_raw.trim().is_empty() {
        String::from("en-US")
    } else {
        CultureId::parse_flexible(locale_raw)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid default_locale"))?
            .canonical_bcp47()
    };
    let compression_level = parse_compression_level(cfg.compression_level)?;
    Ok(ParsedSecurityParts {
        browser_defaults,
        body_limit,
        csp,
        nonce_on,
        hsts,
        cors,
        cors_wildcard,
        cors_origins,
        forwarded_from,
        method_override,
        static_files,
        static_dir,
        default_locale,
        compression_level,
    })
}

fn assemble_security_via_macro(
    browser_defaults: BrowserDefaults,
    body_limit: BodyLimit,
    csp_opt: Option<Csp>,
    nonce_on: bool,
    method_override: Option<MethodOverride>,
    static_files: Option<StaticAssets>,
) -> BridgeResult<Security<ServerError, ()>> {
    let mut sec = build_security_core(browser_defaults, body_limit, csp_opt, nonce_on)?;
    if let Some(mo) = method_override {
        let checked: Security<ServerError, ()> = security! {
            body_limit: body_limit,
            method_override: mo,
        }
        .map_err(|_| {
            (
                MandrillStatus::InvalidConfig,
                "method_override failed Security::validate",
            )
        })?;
        sec.method_override = checked.method_override;
    }
    if let Some(assets) = static_files {
        let checked: Security<ServerError, ()> = security! {
            static_files: assets,
        }
        .map_err(|_| (MandrillStatus::InvalidConfig, "static_files failed Security::validate"))?;
        sec.static_files = checked.static_files;
    }
    Ok(sec)
}

fn attach_transport_policies(
    sec: &mut Security<ServerError, ()>,
    hsts: Option<HstsPolicy>,
    cors: Option<CorsPolicy>,
    forwarded_from: Option<TrustedForwarding>,
) -> BridgeResult<()> {
    if let Some(hsts_val) = hsts {
        let checked: Security<ServerError, ()> = security! { hsts: hsts_val, }
            .map_err(|_| (MandrillStatus::InvalidConfig, "hsts failed Security::validate"))?;
        sec.hsts = checked.hsts;
    }
    if let Some(cors_val) = cors {
        let checked: Security<ServerError, ()> = security! { cors: cors_val, }
            .map_err(|_| (MandrillStatus::InvalidConfig, "cors failed Security::validate"))?;
        sec.cors = checked.cors;
    }
    if let Some(tf_val) = forwarded_from {
        let checked: Security<ServerError, ()> = security! { forwarded_from: tf_val, }.map_err(
            |_| {
                (
                    MandrillStatus::InvalidConfig,
                    "forwarded_from failed Security::validate",
                )
            },
        )?;
        sec.forwarded_from = checked.forwarded_from;
    }
    Ok(())
}

fn build_security_core(
    browser_defaults: BrowserDefaults,
    body_limit: BodyLimit,
    csp_opt: Option<Csp>,
    nonce_on: bool,
) -> BridgeResult<Security<ServerError, ()>> {
    let mk_nonce = || {
        effect_try_sync! {
            body: generate_response_nonce_server_err,
            on_error: core::convert::identity,
        }
    };
    let built = match (csp_opt, nonce_on) {
        (Some(csp_val), true) => security! {
            browser_defaults: browser_defaults,
            body_limit: body_limit,
            csp: csp_val,
            nonce: mk_nonce,
        },
        (Some(csp_val), false) => security! {
            browser_defaults: browser_defaults,
            body_limit: body_limit,
            csp: csp_val,
        },
        (None, true) => security! {
            browser_defaults: browser_defaults,
            body_limit: body_limit,
            nonce: mk_nonce,
        },
        (None, false) => security! {
            browser_defaults: browser_defaults,
            body_limit: body_limit,
        },
    };
    built.map_err(|_| (MandrillStatus::InvalidConfig, "Security::validate rejected policy"))
}

fn build_default_nonce_csp() -> BridgeResult<Csp> {
    let script_sources = CspSources::new(vec![CspSource::SelfOrigin, CspSource::Nonce])
        .map_err(|_| (MandrillStatus::InternalDefect, "default CSP sources failed"))?;
    csp! {
        directive(CspDirective::DefaultSrc, CspSources::self_origin());
        directive(CspDirective::ScriptSrc, script_sources);
    }
    .map_err(|_| (MandrillStatus::InternalDefect, "default CSP build failed"))
}

fn parse_csp_policy(csp_raw: &str, nonce_on: bool) -> BridgeResult<Option<Csp>> {
    if csp_raw.trim().is_empty() {
        return if nonce_on {
            Ok(Some(build_default_nonce_csp()?))
        } else {
            Ok(None)
        };
    }
    let parsed =
        Csp::parse(csp_raw).map_err(|_| (MandrillStatus::InvalidConfig, "invalid CSP policy"))?;
    Ok(Some(if nonce_on {
        parsed
            .ensure_script_nonce()
            .map_err(|_| (MandrillStatus::InvalidConfig, "CSP script-src rejects nonce"))?
    } else {
        parsed
    }))
}

fn parse_hsts_policy(cfg: &MandrillWebPolicyConfig) -> BridgeResult<Option<HstsPolicy>> {
    let include_subdomains = parse_bool_u32(cfg.hsts_include_subdomains, "hsts_include_subdomains")?;
    let preload = parse_bool_u32(cfg.hsts_preload, "hsts_preload")?;
    let hsts_flag = (cfg.feature_flags & MANDRILL_WEB_FLAG_HSTS) != 0;
    if !hsts_flag && cfg.hsts_max_age_secs == 0 {
        return Ok(None);
    }
    let secs = NonZeroU64::new(cfg.hsts_max_age_secs)
        .ok_or((MandrillStatus::InvalidConfig, "HSTS max-age must be > 0"))?;
    let policy = HstsPolicy::new(secs, include_subdomains, preload)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid HSTS policy"))?;
    Ok(Some(policy))
}

unsafe fn parse_cors_policy(
    cfg: &MandrillWebPolicyConfig,
) -> BridgeResult<(Option<CorsPolicy>, bool, Vec<CorsOrigin>)> {
    let credentials = parse_bool_u32(cfg.cors_credentials, "cors_credentials")?;
    // SAFETY: caller guarantees slices inside `cfg` are valid.
    let (origins_raw, methods_raw, headers_raw, expose_raw) = unsafe {
        (
            read_slice_utf8(cfg.cors_origins).map_err(|st| (st, "invalid cors_origins"))?,
            read_slice_utf8(cfg.cors_methods).map_err(|st| (st, "invalid cors_methods"))?,
            read_slice_utf8(cfg.cors_headers).map_err(|st| (st, "invalid cors_headers"))?,
            read_slice_utf8(cfg.cors_expose_headers)
                .map_err(|st| (st, "invalid cors_expose_headers"))?,
        )
    };
    let (wildcard, origins_vec) = parse_cors_origins(origins_raw)?;
    let cors_flag = (cfg.feature_flags & MANDRILL_WEB_FLAG_CORS) != 0;
    if !cors_flag && !wildcard && origins_vec.is_empty() {
        return Ok((None, false, Vec::new()));
    }
    if wildcard && !origins_vec.is_empty() {
        return Err((
            MandrillStatus::InvalidConfig,
            "CORS cannot mix wildcard '*' with explicit origins",
        ));
    }
    let origins = if wildcard {
        CorsOrigins::Any
    } else {
        CorsOrigins::Explicit(origins_vec.clone())
    };
    let methods = parse_cors_methods(methods_raw)?;
    let headers = parse_header_name_list(headers_raw, "invalid cors_headers")?;
    let expose = parse_header_name_list(expose_raw, "invalid cors_expose_headers")?;
    let max_age = (cfg.cors_max_age_secs > 0).then(|| Duration::from_secs(cfg.cors_max_age_secs));
    let policy = CorsPolicy::new(origins, methods, headers, expose, credentials, max_age)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid CorsPolicy"))?;
    Ok((Some(policy), wildcard, origins_vec))
}

unsafe fn parse_trusted_forwarding(
    cfg: &MandrillWebPolicyConfig,
) -> BridgeResult<Option<TrustedForwarding>> {
    let header_kind = if cfg.forwarded_header_kind == MandrillForwardedHeaderKind::None as u32 {
        return Ok(None);
    } else if cfg.forwarded_header_kind == MandrillForwardedHeaderKind::Standard as u32 {
        ForwardedHeader::Standard
    } else if cfg.forwarded_header_kind == MandrillForwardedHeaderKind::Legacy as u32 {
        ForwardedHeader::Legacy
    } else {
        return Err((
            MandrillStatus::InvalidConfig,
            "invalid forwarded_header_kind discriminant",
        ));
    };
    // SAFETY: caller guarantees slice inside `cfg` is valid.
    let peers_raw =
        unsafe { read_slice_utf8(cfg.forwarded_peers).map_err(|st| (st, "invalid forwarded_peers"))? };
    let mut peers = Vec::new();
    for item in peers_raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        peers.push(parse_trusted_peer_ip(item)?);
    }
    let hops = usize::try_from(cfg.forwarded_max_hops)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "forwarded_max_hops must be > 0"))?;
    let tf = TrustedForwarding::new(peers, hops, header_kind)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid TrustedForwarding"))?;
    Ok(Some(tf))
}

fn parse_trusted_peer_ip(item: &str) -> BridgeResult<IpAddr> {
    if let Some((addr_str, prefix_str)) = item.split_once('/') {
        let ip: IpAddr = addr_str
            .trim()
            .parse()
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid trusted peer IP"))?;
        let prefix: u8 = prefix_str
            .trim()
            .parse()
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid trusted peer CIDR prefix"))?;
        let valid_host_prefix = match ip {
            IpAddr::V4(_) => prefix == 32,
            IpAddr::V6(_) => prefix == 128,
        };
        if !valid_host_prefix {
            return Err((
                MandrillStatus::InvalidConfig,
                "trusted peer CIDR must be an exact host (/32 for IPv4, /128 for IPv6)",
            ));
        }
        return Ok(ip);
    }
    item.parse()
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid trusted peer IP"))
}

unsafe fn parse_method_override(cfg: &MandrillWebPolicyConfig) -> BridgeResult<Option<MethodOverride>> {
    // SAFETY: caller guarantees slices inside `cfg` are valid.
    let (methods_raw, header_raw, field_raw) = unsafe {
        (
            read_slice_utf8(cfg.method_override_methods)
                .map_err(|st| (st, "invalid method_override_methods"))?,
            read_slice_utf8(cfg.method_override_header)
                .map_err(|st| (st, "invalid method_override_header"))?,
            read_slice_utf8(cfg.method_override_form_field)
                .map_err(|st| (st, "invalid method_override_form_field"))?,
        )
    };
    if methods_raw.trim().is_empty() {
        return Ok(None);
    }
    let mut allowed = Vec::new();
    for item in methods_raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        let m = Method::from_bytes(item.to_ascii_uppercase().as_bytes())
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid override HTTP method"))?;
        allowed.push(m);
    }
    let hdr_str = if header_raw.trim().is_empty() {
        "x-http-method-override"
    } else {
        header_raw.trim()
    };
    let header = HeaderName::from_bytes(hdr_str.as_bytes())
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid method_override_header"))?;
    let field = if field_raw.trim().is_empty() {
        "_method"
    } else {
        field_raw.trim()
    };
    let form = if cfg.method_override_form_max_bytes > 0 {
        let max = usize::try_from(cfg.method_override_form_max_bytes)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((
                MandrillStatus::InvalidConfig,
                "method_override_form_max_bytes overflow",
            ))?;
        Some(FormPolicy {
            body: BodyLimit::new(max),
            fields: NonZeroUsize::MIN.saturating_add(15),
            values: FieldBounds {
                count: NonZeroUsize::MIN,
                length: NonZeroUsize::MIN.saturating_add(31),
                unit: TextUnit::Bytes,
            },
        })
    } else {
        None
    };
    let mo = MethodOverride::new(allowed, header, form, field)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid MethodOverride"))?;
    Ok(Some(mo))
}

unsafe fn parse_static_assets(
    cfg: &MandrillWebPolicyConfig,
) -> BridgeResult<(Option<StaticAssets>, Option<PathBuf>)> {
    let append_index = parse_bool_u32(cfg.static_append_index, "static_append_index")?;
    // SAFETY: caller guarantees slices inside `cfg` are valid.
    let (prefix_raw, dir_raw) = unsafe {
        (
            read_slice_utf8(cfg.static_prefix).map_err(|st| (st, "invalid static_prefix"))?,
            read_slice_utf8(cfg.static_dir).map_err(|st| (st, "invalid static_dir"))?,
        )
    };
    let static_dir = (!dir_raw.trim().is_empty()).then(|| PathBuf::from(dir_raw));
    let assets = if prefix_raw.trim().is_empty() {
        None
    } else {
        Some(StaticAssets {
            prefix: Arc::from(prefix_raw.trim()),
            directory: static_dir.clone().unwrap_or_default(),
            append_index,
        })
    };
    Ok((assets, static_dir))
}

const fn parse_compression_level(raw: i32) -> BridgeResult<i32> {
    if raw == 0 {
        Ok(DEFAULT_ZSTD_LEVEL)
    } else if raw >= MIN_ZSTD_LEVEL && raw <= MAX_ZSTD_LEVEL {
        Ok(raw)
    } else {
        Err((
            MandrillStatus::InvalidConfig,
            "compression_level must be 0 (default) or within -7..=22",
        ))
    }
}

const fn parse_bool_u32(val: u32, label: &'static str) -> BridgeResult<bool> {
    match val {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err((MandrillStatus::InvalidConfig, label)),
    }
}

fn parse_header_or_default(raw: &str, default_val: &'static str) -> BridgeResult<HeaderValue> {
    if raw.trim().is_empty() {
        Ok(HeaderValue::from_static(default_val))
    } else {
        HeaderValue::from_str(raw.trim())
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid security header value"))
    }
}

fn parse_cors_origins(raw: &str) -> BridgeResult<(bool, Vec<CorsOrigin>)> {
    let mut wildcard = false;
    let mut list = Vec::new();
    for item in raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        if item == "*" {
            wildcard = true;
        } else {
            let origin = CorsOrigin::new(item)
                .map_err(|_| (MandrillStatus::InvalidConfig, "invalid CORS origin"))?;
            list.push(origin);
        }
    }
    Ok((wildcard, list))
}

fn parse_cors_methods(raw: &str) -> BridgeResult<Vec<Method>> {
    if raw.trim().is_empty() {
        return Ok(vec![
            Method::GET,
            Method::HEAD,
            Method::POST,
            Method::PUT,
            Method::PATCH,
            Method::DELETE,
            Method::OPTIONS,
        ]);
    }
    let mut out = Vec::new();
    for item in raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        let m = Method::from_bytes(item.to_ascii_uppercase().as_bytes())
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid CORS method"))?;
        out.push(m);
    }
    Ok(out)
}

fn parse_header_name_list(raw: &str, msg: &'static str) -> BridgeResult<Vec<HeaderName>> {
    let mut out = Vec::new();
    for item in raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        let hn = HeaderName::from_bytes(item.as_bytes())
            .map_err(|_| (MandrillStatus::InvalidConfig, msg))?;
        out.push(hn);
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// Real `CorsPolicy::native()`, `StaticAssets::native()`, & zstd Compression
// ---------------------------------------------------------------------------

fn poll_cors_once(cors: &CorsPolicy, req: http::Request<Body>) -> Option<http::Response<Body>> {
    let mut svc = cors.native().layer(service_fn(|_r: http::Request<Body>| {
        core::future::ready(Ok::<_, Infallible>(http::Response::new(Body::empty())))
    }));
    let mut cx = Context::from_waker(Waker::noop());
    let _ = svc.poll_ready(&mut cx);
    let mut fut = pin!(svc.call(req));
    match fut.as_mut().poll(&mut cx) {
        Poll::Ready(Ok(resp)) => Some(resp),
        Poll::Ready(Err(never)) => match never {},
        Poll::Pending => None,
    }
}

fn run_cors_preflight(
    cors: &CorsPolicy,
    origin: &str,
    req_method: &str,
    req_headers: &str,
) -> BridgeResult<(bool, Vec<(String, String)>)> {
    let mut builder = http::Request::builder().method(Method::OPTIONS).uri("/");
    if !origin.trim().is_empty() {
        let hv = HeaderValue::from_str(origin.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid CORS Origin header"))?;
        builder = builder.header(ORIGIN, hv);
    }
    let method_upper = req_method.trim().to_ascii_uppercase();
    if !method_upper.is_empty() {
        let hv = HeaderValue::from_str(&method_upper)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid Access-Control-Request-Method"))?;
        builder = builder.header(ACCESS_CONTROL_REQUEST_METHOD, hv);
    }
    if !req_headers.trim().is_empty() {
        let hv = HeaderValue::from_str(req_headers.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid Access-Control-Request-Headers"))?;
        builder = builder.header(ACCESS_CONTROL_REQUEST_HEADERS, hv);
    }
    let req = builder
        .body(Body::empty())
        .map_err(|_| (MandrillStatus::InvalidArg, "failed building CORS preflight request"))?;
    let resp = poll_cors_once(cors, req)
        .ok_or((MandrillStatus::InternalDefect, "CORS preflight did not settle"))?;
    let hdrs = resp.headers();
    let origin_ok = hdrs.contains_key(ACCESS_CONTROL_ALLOW_ORIGIN);
    let method_ok =
        method_upper.is_empty() || header_list_contains(hdrs, &ACCESS_CONTROL_ALLOW_METHODS, &method_upper);
    let headers_ok = req_headers
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .all(|h| header_list_contains(hdrs, &ACCESS_CONTROL_ALLOW_HEADERS, h));
    let allowed = origin_ok && method_ok && headers_ok;
    let pairs = hdrs
        .iter()
        .filter_map(|(k, v)| {
            v.to_str()
                .ok()
                .map(|val| (k.as_str().to_owned(), val.to_owned()))
        })
        .collect();
    Ok((allowed, pairs))
}

fn header_list_contains(headers: &HeaderMap, name: &HeaderName, target: &str) -> bool {
    for hv in headers.get_all(name) {
        if let Ok(text) = hv.to_str() {
            for item in text.split(',').map(str::trim) {
                if item == "*" || item.eq_ignore_ascii_case(target) {
                    return true;
                }
            }
        }
    }
    false
}

fn apply_cors_response_headers(
    cors: &CorsPolicy,
    origin: &str,
    target_headers: &mut HeaderMap,
) {
    let Ok(origin_hv) = HeaderValue::from_str(origin) else {
        return;
    };
    let Ok(req) = http::Request::builder()
        .method(Method::GET)
        .uri("/")
        .header(ORIGIN, origin_hv)
        .body(Body::empty())
    else {
        return;
    };
    let Some(resp) = poll_cors_once(cors, req) else {
        return;
    };
    for (name, value) in resp.headers() {
        if *name == VARY {
            let _ = target_headers.try_append(VARY, value.clone());
        } else {
            let _ = target_headers.try_insert(name.clone(), value.clone());
        }
    }
}

fn resolve_static_mime_via_serve_dir(
    env: &Arc<MandrillRuntimeEnv>,
    canon_root: &Path,
    safe_rel: &Path,
) -> String {
    let mut uri_path = String::new();
    for comp in safe_rel.components() {
        if let Component::Normal(part) = comp
            && let Some(seg) = part.to_str()
            && let Ok(enc) = encode_url_part(0, seg)
        {
            uri_path.push('/');
            uri_path.push_str(&enc);
        }
    }
    if uri_path.is_empty() {
        return String::from("application/octet-stream");
    }
    let assets = StaticAssets {
        prefix: Arc::from("/static"),
        directory: canon_root.to_path_buf(),
        append_index: false,
    };
    let Ok(req) = http::Request::builder()
        .method(Method::HEAD)
        .uri(uri_path)
        .body(Body::empty())
    else {
        return String::from("application/octet-stream");
    };
    let Ok(sleep) = env.prepared_clock.reserve_sleep(Duration::from_secs(2)) else {
        return String::from("application/octet-stream");
    };
    let mut svc = assets.native();
    let eff: Effect<Option<String>, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |cancel| async move {
            let fut = async move {
                let _ = core::future::poll_fn(|cx| {
                    <_ as Service<http::Request<Body>>>::poll_ready(&mut svc, cx)
                })
                .await;
                Service::call(&mut svc, req).await
            };
            let resp = await_with_prepared_timeout(fut, sleep, cancel)
                .await?
                .map_err(|_| MandrillStatus::IoError)?;
            Ok(resp
                .headers()
                .get(CONTENT_TYPE)
                .and_then(|v| v.to_str().ok())
                .map(str::to_owned))
        },
        on_error: core::convert::identity,
    };
    match env.block_on_framed(&eff) {
        Ok(Exit::Success(Some(mime))) => mime,
        Ok(
            Exit::Success(None)
            | Exit::Fail(_)
            | Exit::Interrupted
            | Exit::Die(_)
            | Exit::FinalizationFailed(_),
        )
        | Err(_) => String::from("application/octet-stream"),
    }
}

fn build_availability_http_response(report: AvailabilityReportResult) -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(HttpBytes::from(report.json)));
    *resp.status_mut() =
        StatusCode::from_u16(report.http_status).unwrap_or(StatusCode::SERVICE_UNAVAILABLE);
    resp.headers_mut()
        .insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    resp.headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    resp
}

fn build_maintenance_http_response(rej_hdrs: &HeaderMap) -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(HttpBytes::from_static(b"Service Unavailable")));
    *resp.status_mut() = StatusCode::SERVICE_UNAVAILABLE;
    resp.headers_mut().insert(
        CONTENT_TYPE,
        HeaderValue::from_static("text/plain; charset=utf-8"),
    );
    for (k, v) in rej_hdrs {
        resp.headers_mut().insert(k.clone(), v.clone());
    }
    resp
}

fn exit_to_availability_response(
    exit: Exit<BridgeResult<AvailabilityReportResult>, AvailabilityError>,
) -> Option<http::Response<Body>> {
    match exit {
        Exit::Success(Ok(rep)) => Some(build_availability_http_response(rep)),
        Exit::Success(Err(_))
        | Exit::Fail(_)
        | Exit::Interrupted
        | Exit::Die(_)
        | Exit::FinalizationFailed(_) => None,
    }
}

fn exit_to_cached_response(
    exit: Exit<Option<CachedHttpResponse>, OutputCacheError>,
) -> Option<http::Response<Body>> {
    match exit {
        Exit::Success(Some(cached)) => Some(build_cached_http_response(cached)),
        Exit::Success(None)
        | Exit::Fail(_)
        | Exit::Interrupted
        | Exit::Die(_)
        | Exit::FinalizationFailed(_) => None,
    }
}

fn discard_store_exit(_exit: Exit<(), OutputCacheError>) {}

fn apply_etag_and_compression(
    flags: u32,
    comp_level: i32,
    req_headers: &HeaderMap,
    status: &mut StatusCode,
    headers: &mut Vec<(String, String)>,
    body: &mut HttpBytes,
) {
    if (flags & MANDRILL_WEB_FLAG_ETAG) != 0
        && *status == StatusCode::OK
        && !headers.iter().any(|(k, _)| k.eq_ignore_ascii_case("etag"))
        && let Ok(etag) = compute_strong_etag(body)
        && let Ok(etag_str) = format_etag_string(&etag)
    {
        headers.push((String::from("ETag"), etag_str));
        if let Some(inm) = req_headers.get(IF_NONE_MATCH).and_then(|v| v.to_str().ok())
            && if_none_match_matches(inm, &etag).unwrap_or(false)
        {
            *status = StatusCode::NOT_MODIFIED;
            *body = HttpBytes::new();
        }
    }
    if (flags & MANDRILL_WEB_FLAG_COMPRESSION) != 0 {
        ensure_vary_accept_encoding(headers);
        if *status != StatusCode::NO_CONTENT
            && *status != StatusCode::NOT_MODIFIED
            && !body.is_empty()
            && !headers
                .iter()
                .any(|(k, _)| k.eq_ignore_ascii_case("content-encoding"))
            && accepts_zstd(req_headers)
            && let Ok(compressed) = zstd::bulk::compress(body, comp_level)
        {
            *body = HttpBytes::from(compressed);
            headers.push((String::from("Content-Encoding"), String::from("zstd")));
        }
    }
}

fn accepts_zstd(headers: &HeaderMap) -> bool {
    for hv in headers.get_all(ACCEPT_ENCODING) {
        if let Ok(text) = hv.to_str() {
            for item in text.split(',') {
                let mut parts = item.split(';');
                let Some(coding) = parts.next().map(str::trim) else {
                    continue;
                };
                if !coding.eq_ignore_ascii_case("zstd") {
                    continue;
                }
                let rejected = parts.any(|p| {
                    p.trim()
                        .split_once('=')
                        .is_some_and(|(k, v)| k.trim().eq_ignore_ascii_case("q") && is_zero_q(v))
                });
                if !rejected {
                    return true;
                }
            }
        }
    }
    false
}

fn is_zero_q(raw: &str) -> bool {
    let s = raw.trim();
    s == "0" || s == "0.0" || s == "0.00" || s == "0.000"
}

fn ensure_vary_accept_encoding(headers: &mut Vec<(String, String)>) {
    let has_it = headers.iter().any(|(k, v)| {
        k.eq_ignore_ascii_case("vary")
            && v.split(',')
                .any(|p| p.trim().eq_ignore_ascii_case("accept-encoding"))
    });
    if !has_it {
        headers.push((String::from("Vary"), String::from("Accept-Encoding")));
    }
}

fn build_cached_http_response(cached: CachedHttpResponse) -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(HttpBytes::from(cached.body)));
    *resp.status_mut() = StatusCode::from_u16(cached.status).unwrap_or(StatusCode::OK);
    if !cached.content_type.is_empty()
        && let Ok(hv) = HeaderValue::from_str(&cached.content_type)
    {
        resp.headers_mut().insert(CONTENT_TYPE, hv);
    }
    for (k, v) in cached.headers {
        if let (Ok(hn), Ok(hv)) = (HeaderName::from_bytes(k.as_bytes()), HeaderValue::from_str(&v)) {
            resp.headers_mut().append(hn, hv);
        }
    }
    resp.headers_mut().insert(
        HeaderName::from_static("x-mandrill-cache"),
        HeaderValue::from_static("HIT"),
    );
    resp
}

fn read_bounded_file_into_region(
    path: &Path,
    alloc: &RegionAllocator<'static>,
    max_bytes: usize,
    label: &'static str,
) -> BridgeResult<Allocation<'static>> {
    let mut file = fs::File::open(path).map_err(|_| (MandrillStatus::IoError, label))?;
    let meta = file.metadata().map_err(|_| (MandrillStatus::IoError, label))?;
    let len = usize::try_from(meta.len())
        .map_err(|_| (MandrillStatus::MemoryUnderbudget, "file length exceeds usize"))?;
    if len > max_bytes {
        return Err((MandrillStatus::MemoryUnderbudget, "file exceeds configured max_body_bytes"));
    }
    let layout = Layout::array::<u8>(len)
        .map_err(|_| (MandrillStatus::MemoryUnderbudget, "invalid file buffer layout"))?;
    let mut buf = alloc
        .allocate_bytes(layout)
        .map_err(|e| (map_memory_status(e), "regional file buffer allocation refused"))?;
    if len > 0 {
        file.read_exact(&mut buf)
            .map_err(|_| (MandrillStatus::IoError, label))?;
    }
    Ok(buf)
}

fn apply_static_byte_range(
    range_hdr: &str,
    etag: &ETag,
    total_size: u64,
    mut headers: Vec<(String, String)>,
    bytes: &[u8],
) -> BridgeResult<StaticFileResult> {
    let range_hv = if range_hdr.trim().is_empty() {
        None
    } else {
        Some(
            HeaderValue::from_str(range_hdr.trim())
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Range header"))?,
        )
    };
    let outcome = resolve_single_byte_range(range_hv.as_ref(), None, Some(etag), None, total_size)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid Range header"))?;
    match outcome {
        ByteRangeOutcome::Full => Ok(StaticFileResult {
            status: 200,
            total_size,
            headers,
            body: bytes.to_vec(),
        }),
        ByteRangeOutcome::Partial {
            start,
            end_inclusive,
        } => {
            let s = usize::try_from(start).unwrap_or(bytes.len());
            let e = usize::try_from(end_inclusive.saturating_add(1)).unwrap_or(bytes.len());
            let slice = bytes.get(s..e).unwrap_or(&[]).to_vec();
            let mut range_fmt = StackFmt::<64>::new();
            let _ = memory_write! {
                into: range_fmt,
                format: format_args!("bytes {start}-{end_inclusive}/{total_size}"),
            };
            headers.push((String::from("Content-Range"), range_fmt.as_str().to_owned()));
            Ok(StaticFileResult {
                status: 206,
                total_size,
                headers,
                body: slice,
            })
        }
        ByteRangeOutcome::Unsatisfiable => {
            let mut range_fmt = StackFmt::<64>::new();
            let _ = memory_write! {
                into: range_fmt,
                format: format_args!("bytes */{total_size}"),
            };
            headers.push((String::from("Content-Range"), range_fmt.as_str().to_owned()));
            Ok(StaticFileResult {
                status: 416,
                total_size,
                headers,
                body: Vec::new(),
            })
        }
    }
}

fn parse_peer_socket_addr(raw: &str) -> BridgeResult<SocketAddr> {
    let trimmed = raw.trim();
    if let Ok(sock) = trimmed.parse::<SocketAddr>() {
        return Ok(sock);
    }
    let ip: IpAddr = trimmed
        .parse()
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid peer_addr"))?;
    Ok(SocketAddr::new(ip, 0))
}

fn build_header_map(headers: &[(&str, &str)]) -> BridgeResult<HeaderMap> {
    let mut map = HeaderMap::new();
    for &(k, v) in headers {
        let hn = HeaderName::from_bytes(k.as_bytes())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid HTTP header name"))?;
        let hv = HeaderValue::from_str(v)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid HTTP header value"))?;
        map.append(hn, hv);
    }
    Ok(map)
}

// ---------------------------------------------------------------------------
// Stateless Exports & Small Helpers
// ---------------------------------------------------------------------------

pub fn canonicalize_locale(raw: &str) -> Result<String, MandrillStatus> {
    CultureId::parse_flexible(raw)
        .map(|c| c.canonical_bcp47())
        .map_err(|_| MandrillStatus::InvalidArg)
}

pub fn culture_primary_subtag(raw: &str) -> Result<String, MandrillStatus> {
    CultureId::parse_flexible(raw)
        .map(|c| c.primary_subtag().to_owned())
        .map_err(|_| MandrillStatus::InvalidArg)
}

pub fn negotiate_locale(
    accept: &str,
    supported: &[(&str, &str)],
    default_locale: &str,
) -> Result<String, MandrillStatus> {
    if supported.is_empty() && default_locale.trim().is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    Ok(negotiate_accept_language(accept, supported, default_locale))
}

pub fn compute_etag_str(body: &[u8]) -> Result<String, MandrillStatus> {
    let etag = compute_strong_etag(body).map_err(|_| MandrillStatus::InternalDefect)?;
    format_etag_string(&etag).map_err(|(st, _)| st)
}

pub fn eval_if_none_match(header: &str, etag_str: &str) -> Result<bool, MandrillStatus> {
    let etag = etag_str
        .trim()
        .parse::<ETag>()
        .map_err(|_| MandrillStatus::InvalidArg)?;
    if_none_match_matches(header, &etag).map_err(|_| MandrillStatus::InvalidArg)
}

fn format_etag_string(etag: &ETag) -> BridgeResult<String> {
    use effect_server::native::headers::Header;
    let mut vals = Vec::with_capacity(1);
    etag.encode(&mut vals);
    vals.first()
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned)
        .ok_or((MandrillStatus::InternalDefect, "ETag header encode failed"))
}

const fn hex_lower_nibble(n: u8) -> u8 {
    match n & 0x0F {
        0..=9 => b'0' + (n & 0x0F),
        v => b'a' + (v - 10),
    }
}

fn generate_response_nonce() -> BridgeResult<ResponseNonce> {
    let mut raw = [0_u8; 16];
    NativeOsRandomBytes
        .fill_bytes(&mut raw)
        .map_err(|_| (MandrillStatus::InternalDefect, "CSPRNG nonce fill failed"))?;
    let mut hex = [0_u8; ResponseNonce::HEX_NONCE_BYTES];
    for (idx, &b) in raw.iter().enumerate() {
        if let Some(hi) = hex.get_mut(idx * 2) {
            *hi = hex_lower_nibble(b >> 4);
        }
        if let Some(lo) = hex.get_mut(idx * 2 + 1) {
            *lo = hex_lower_nibble(b & 0x0F);
        }
    }
    ResponseNonce::from_hex_bytes(hex)
        .map_err(|_| (MandrillStatus::InternalDefect, "invalid generated hex nonce"))
}

fn generate_response_nonce_server_err() -> Result<ResponseNonce, ServerError> {
    generate_response_nonce().map_err(|(_, msg)| ServerError::Invalid(msg.into()))
}

fn strip_static_prefix<'a>(prefix: &str, req_path: &'a str) -> BridgeResult<&'a str> {
    let clean_prefix = prefix.trim_end_matches('/');
    if clean_prefix.is_empty() {
        return Ok(req_path.trim_start_matches('/'));
    }
    let Some(rest) = req_path.strip_prefix(clean_prefix) else {
        return Err((MandrillStatus::NotFound, "request path outside static prefix"));
    };
    if rest.is_empty() {
        return Err((MandrillStatus::NotFound, "missing static asset path"));
    }
    rest.strip_prefix('/')
        .ok_or((MandrillStatus::NotFound, "request path outside static prefix boundary"))
}

fn validate_safe_rel_path(rel: &str) -> BridgeResult<PathBuf> {
    if rel.is_empty() || rel.contains('\\') || rel.contains('\0') || rel.starts_with('/') {
        return Err((MandrillStatus::Forbidden, "unsafe static relative path"));
    }
    let mut out = PathBuf::new();
    for comp in Path::new(rel).components() {
        match comp {
            Component::Normal(part) => {
                let s = part.to_str().unwrap_or("");
                if s.eq_ignore_ascii_case("manifest.json") || s == ".vite" {
                    return Err((MandrillStatus::Forbidden, "manifest metadata is not servable"));
                }
                out.push(part);
            }
            Component::CurDir
            | Component::ParentDir
            | Component::RootDir
            | Component::Prefix(_) => {
                return Err((MandrillStatus::Forbidden, "path traversal rejected"));
            }
        }
    }
    if out.as_os_str().is_empty() {
        return Err((MandrillStatus::NotFound, "empty static asset path"));
    }
    Ok(out)
}

fn format_cache_control(max_age_secs: u32, immutable: bool) -> String {
    if max_age_secs == 0 {
        return String::from("no-cache");
    }
    let mut buf = StackFmt::<64>::new();
    let _ = if immutable {
        memory_write! {
            into: buf,
            format: format_args!("public, max-age={max_age_secs}, immutable"),
        }
    } else {
        memory_write! {
            into: buf,
            format: format_args!("public, max-age={max_age_secs}"),
        }
    };
    buf.as_str().to_owned()
}
