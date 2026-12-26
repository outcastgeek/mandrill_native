//! Thin C-ABI export of `crates/effect_server_web`:
//! - Declarative Layer-1 browser security (`Security`, `Csp`, `ResponseNonce`, `HstsPolicy`,
//!   `CorsOrigin`, `BrowserDefaults`, `compute_strong_etag`)
//! - `PinnedCatalog` i18n generations (`CultureId`, `Template::parse_dynamic`, `ArgumentList`,
//!   `negotiate_accept_language`)
//! - Vite manifests & path-safe RFC 9110 static file serving (`if_none_match_matches`,
//!   `resolve_single_byte_range`)
//! - Prometheus exposition via `effect_server_web::management::prometheus` (zero direct dep).

use crate::abi::{MandrillStatus, MandrillWebSecurityConfig};
use crate::effect_ops::parse_json_value as parse_effect_json;
use crate::ffi::{BridgeResult, read_slice_utf8};
use crate::http::WebRequestHooks;
use effect::JsonValue;
use effect::memory::MetadataLock;
use effect_server::native::axum::body::Body;
use effect_server::native::headers::ETag;
use effect_server::native::http::{self, HeaderMap, HeaderValue};
use effect_server::{
    ByteRangeOutcome, ServerError, if_none_match_matches, resolve_single_byte_range,
};
use effect_server_identity::presets::{NativeOsRandomBytes, NativeRandomBytes};
use effect_server_web::csp::{Csp, ResponseNonce};
use effect_server_web::localization::{
    ArgumentList, CultureId, LocalizationError, Template, negotiate_accept_language,
};
use effect_server_web::management::prometheus::{Encoder, IntCounter, Opts, Registry, TextEncoder};
use effect_server_web::security;
use effect_server_web::security::{
    BrowserDefaults, CorsOrigin, HstsPolicy, Security, compute_strong_etag,
};
use std::collections::BTreeMap;
use std::fs;
use std::num::NonZeroU64;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

/// Bit flags matching `cl/mandrill_ffi/structs.lisp`.
pub const MANDRILL_WEB_FLAG_CSP_NONCE: u32 = 1;
pub const MANDRILL_WEB_FLAG_HSTS: u32 = 2;
pub const MANDRILL_WEB_FLAG_CORS: u32 = 8;

/// Hook implemented by Step 5 (`html.rs`) so `mandrill_web_i18n_write_html_sink*` streams
/// HTML-escaped localized text directly into an active `effect_html` sink.
pub trait HtmlTextWriter: Send + Sync + 'static {
    /// HTML-escape and write `text` into `sink_id` with atomic rollback on overflow.
    fn write_escaped_text(&self, sink_id: u64, text: &str) -> BridgeResult<()>;
}

#[derive(Clone)]
struct OwnedArgs(Vec<(String, String)>);

impl ArgumentList for OwnedArgs {
    fn names(&self) -> Vec<&str> {
        self.0.iter().map(|(k, _)| k.as_str()).collect()
    }

    fn value(&self, field: &str, _culture: &CultureId) -> Result<String, LocalizationError> {
        self.0
            .iter()
            .find(|(k, _)| k == field)
            .map(|(_, v)| v.clone())
            .ok_or_else(|| LocalizationError::Template(field.into()))
    }

    fn write_value(
        &self,
        field: &str,
        _culture: &CultureId,
        append: &mut dyn FnMut(&str) -> Result<(), LocalizationError>,
    ) -> Result<(), LocalizationError> {
        let val = self
            .0
            .iter()
            .find(|(k, _)| k == field)
            .map(|(_, v)| v.as_str())
            .ok_or_else(|| LocalizationError::Template(field.into()))?;
        append(val)
    }
}

/// Default maximum request body size when `MandrillWebSecurityConfig::max_body_bytes == 0`.
const DEFAULT_MAX_BODY_BYTES: usize = 16 * 1024 * 1024;

struct SecurityConfigState {
    feature_flags: u32,
    security: Option<Security<ServerError, ()>>,
    cors_wildcard: bool,
    cors_origins: Vec<CorsOrigin>,
    static_dir: Option<PathBuf>,
    default_locale: String,
    max_body_bytes: usize,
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
        }
    }
}

#[derive(Clone, Default)]
struct CatalogGeneration {
    locales: Vec<(String, String)>,
    entries: BTreeMap<String, BTreeMap<String, Template>>,
}

#[derive(Default)]
struct I18nState {
    active_gen: u64,
    generations: BTreeMap<u64, Arc<CatalogGeneration>>,
    staged: Vec<(String, String, Template)>,
}

struct PrometheusState {
    registry: Registry,
    counters: BTreeMap<String, IntCounter>,
}

impl PrometheusState {
    fn new() -> Self {
        Self {
            registry: Registry::new(),
            counters: BTreeMap::new(),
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

/// Complete `effect_server_web` state owned by `MandrillRuntimeInner`.
pub struct WebState {
    sec: MetadataLock<SecurityConfigState>,
    i18n: MetadataLock<I18nState>,
    vite: MetadataLock<BTreeMap<String, String>>,
    prom: MetadataLock<PrometheusState>,
    html_writer: MetadataLock<Option<Arc<dyn HtmlTextWriter>>>,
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

impl WebState {
    #[must_use]
    pub fn new() -> Self {
        Self {
            sec: MetadataLock::new(SecurityConfigState::default()),
            i18n: MetadataLock::new(I18nState::default()),
            vite: MetadataLock::new(BTreeMap::new()),
            prom: MetadataLock::new(PrometheusState::new()),
            html_writer: MetadataLock::new(None),
        }
    }

    /// Install the `effect_html` sink hook.
    pub fn set_html_writer(&self, writer: Arc<dyn HtmlTextWriter>) {
        self.html_writer.with(|slot| {
            *slot = Some(writer);
        });
    }

    /// Configure Layer-1 `effect_server_web::security::Security` from C-ABI struct.
    ///
    /// # Safety
    /// Slices inside `cfg` must be valid for the call duration.
    pub unsafe fn configure(&self, cfg: &MandrillWebSecurityConfig) -> BridgeResult<()> {
        // SAFETY: caller guarantees slices in `cfg` are valid.
        let (csp_raw, cors_raw, static_raw, locale_raw) = unsafe {
            (
                read_slice_utf8(cfg.csp_policy).map_err(|st| (st, "invalid csp_policy"))?,
                read_slice_utf8(cfg.cors_origin).map_err(|st| (st, "invalid cors_origin"))?,
                read_slice_utf8(cfg.static_dir).map_err(|st| (st, "invalid static_dir"))?,
                read_slice_utf8(cfg.default_locale).map_err(|st| (st, "invalid default_locale"))?,
            )
        };

        let mut security: Security<ServerError, ()> = security! {
            browser_defaults: BrowserDefaults {
                referrer: HeaderValue::from_static("strict-origin-when-cross-origin"),
                frame: HeaderValue::from_static("DENY"),
            },
        }
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid security config"))?;

        let nonce_on = (cfg.feature_flags & MANDRILL_WEB_FLAG_CSP_NONCE) != 0;
        if !csp_raw.trim().is_empty() {
            let parsed = Csp::parse(csp_raw)
                .map_err(|_| (MandrillStatus::InvalidConfig, "invalid CSP policy"))?;
            security.csp = Some(if nonce_on {
                parsed
                    .ensure_script_nonce()
                    .map_err(|_| (MandrillStatus::InvalidConfig, "CSP script-src rejects nonce"))?
            } else {
                parsed
            });
        } else if nonce_on {
            security.csp = Some(
                Csp::parse("default-src 'self'; script-src 'self' 'nonce'")
                    .map_err(|_| (MandrillStatus::InternalDefect, "default CSP build failed"))?,
            );
        }

        if (cfg.feature_flags & MANDRILL_WEB_FLAG_HSTS) != 0 && cfg.hsts_max_age_secs > 0 {
            let secs = NonZeroU64::new(u64::from(cfg.hsts_max_age_secs))
                .ok_or((MandrillStatus::InvalidConfig, "HSTS max-age must be > 0"))?;
            security.hsts = Some(
                HstsPolicy::new(secs, true, false)
                    .map_err(|_| (MandrillStatus::InvalidConfig, "invalid HSTS policy"))?,
            );
        }

        let (cors_wildcard, cors_origins) = parse_cors_origins(cors_raw)?;
        let default_locale = if locale_raw.trim().is_empty() {
            String::from("en-US")
        } else {
            CultureId::parse_flexible(locale_raw)
                .map_err(|_| (MandrillStatus::InvalidConfig, "invalid default_locale"))?
                .canonical_bcp47()
        };
        let static_dir = (!static_raw.trim().is_empty()).then(|| PathBuf::from(static_raw));
        let max_body_bytes = if cfg.max_body_bytes == 0 {
            DEFAULT_MAX_BODY_BYTES
        } else {
            usize::try_from(cfg.max_body_bytes)
                .map_err(|_| (MandrillStatus::InvalidConfig, "max_body_bytes exceeds usize"))?
        };

        self.sec.with(|st| {
            st.feature_flags = cfg.feature_flags;
            st.security = Some(security);
            st.cors_wildcard = cors_wildcard;
            st.cors_origins = cors_origins;
            st.static_dir = static_dir;
            st.default_locale = default_locale;
            st.max_body_bytes = max_body_bytes;
        });
        Ok(())
    }

    /// Generate a fresh 128-bit CSPRNG `ResponseNonce` and render `Csp::header`.
    pub fn generate_csp_header(&self) -> BridgeResult<(String, String)> {
        let nonce = generate_response_nonce()?;
        let csp = self
            .sec
            .with(|st| st.security.as_ref().and_then(|s| s.csp.clone()));
        let policy = match csp {
            Some(c) => c
                .ensure_script_nonce()
                .map_err(|_| (MandrillStatus::InvalidConfig, "CSP script-src rejects nonce"))?,
            None => Csp::parse("default-src 'self'; script-src 'self' 'nonce'")
                .map_err(|_| (MandrillStatus::InternalDefect, "default CSP build failed"))?,
        };
        let hdr = policy
            .header(Some(&nonce))
            .map_err(|_| (MandrillStatus::InvalidConfig, "CSP header render failed"))?;
        let hdr_str = hdr
            .to_str()
            .map_err(|_| (MandrillStatus::InternalDefect, "non-UTF-8 CSP header"))?
            .to_owned();
        Ok((nonce.as_str().to_owned(), hdr_str))
    }

    /// Check `origin` against configured `effect_server_web::security::CorsOrigin` allowlist.
    pub fn check_cors_origin(&self, origin: &str) -> BridgeResult<()> {
        let parsed = CorsOrigin::new(origin)
            .map_err(|_| (MandrillStatus::Forbidden, "invalid or disallowed CORS origin"))?;
        let allowed = self.sec.with(|st| {
            let enabled = (st.feature_flags & MANDRILL_WEB_FLAG_CORS) != 0
                || st.cors_wildcard
                || !st.cors_origins.is_empty();
            enabled && (st.cors_wildcard || st.cors_origins.iter().any(|o| o == &parsed))
        });
        if allowed {
            Ok(())
        } else {
            Err((MandrillStatus::Forbidden, "CORS origin not in allowlist"))
        }
    }

    /// Register and immediately publish a single i18n entry (`effect_server_web::localization::Template`).
    pub fn i18n_register(&self, locale: &str, key: &str, message: &str) -> BridgeResult<()> {
        let (canonical, tmpl) = validate_i18n_entry(locale, key, message)?;
        self.i18n.with(|st| {
            let mut next = st
                .generations
                .get(&st.active_gen)
                .map_or_else(CatalogGeneration::default, |g| (**g).clone());
            insert_catalog_entry(&mut next, canonical, key.to_owned(), tmpl);
            let next_id = st.active_gen.saturating_add(1);
            st.active_gen = next_id;
            let _ = st.generations.insert(next_id, Arc::new(next));
        });
        Ok(())
    }

    /// Stage a validated i18n entry without publishing a new generation yet.
    pub fn i18n_stage(&self, locale: &str, key: &str, message: &str) -> BridgeResult<()> {
        let (canonical, tmpl) = validate_i18n_entry(locale, key, message)?;
        self.i18n.with(|st| {
            st.staged.push((canonical, key.to_owned(), tmpl));
        });
        Ok(())
    }

    /// Atomically publish all staged i18n entries into one new generation.
    pub fn i18n_publish(&self) -> u64 {
        self.i18n.with(|st| {
            let mut next = st
                .generations
                .get(&st.active_gen)
                .map_or_else(CatalogGeneration::default, |g| (**g).clone());
            for (loc, key, tmpl) in st.staged.drain(..) {
                insert_catalog_entry(&mut next, loc, key, tmpl);
            }
            let next_id = st.active_gen.saturating_add(1);
            st.active_gen = next_id;
            let _ = st.generations.insert(next_id, Arc::new(next));
            next_id
        })
    }

    /// Load all `<locale>.json` files from `dir_path` using `effect::codec!` and publish ONE generation.
    pub fn i18n_load_dir(&self, dir_path: &str) -> BridgeResult<(u64, usize)> {
        let entries = fs::read_dir(dir_path)
            .map_err(|_| (MandrillStatus::NotFound, "i18n directory not readable"))?;
        let mut parsed_entries: Vec<(String, String, Template)> = Vec::new();
        for item in entries {
            let entry = item.map_err(|_| (MandrillStatus::IoError, "i18n dir entry error"))?;
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            let stem = path
                .file_stem()
                .and_then(|s| s.to_str())
                .ok_or((MandrillStatus::InvalidArg, "non-UTF-8 locale filename"))?;
            let canonical = CultureId::parse_flexible(stem)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid locale filename"))?
                .canonical_bcp47();
            let raw = fs::read_to_string(&path)
                .map_err(|_| (MandrillStatus::IoError, "failed reading locale JSON"))?;
            let val = parse_json_value(&raw)?;
            let mut flat = Vec::new();
            flatten_effect_json(&val, "", &mut flat)?;
            for (k, msg) in flat {
                let tmpl = Template::parse_dynamic(&msg)
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid i18n template"))?;
                parsed_entries.push((canonical.clone(), k, tmpl));
            }
        }
        let total = parsed_entries.len();
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        let gen_id = self.i18n.with(|st| {
            let mut next = st
                .generations
                .get(&st.active_gen)
                .map_or_else(CatalogGeneration::default, |g| (**g).clone());
            for (loc, k, tmpl) in parsed_entries {
                insert_catalog_entry(&mut next, loc, k, tmpl);
            }
            sort_catalog_locales(&mut next.locales, &default_loc);
            let next_id = st.active_gen.saturating_add(1);
            st.active_gen = next_id;
            let _ = st.generations.insert(next_id, Arc::new(next));
            next_id
        });
        Ok((gen_id, total))
    }

    /// Pin the active catalog generation and negotiate the request's winning locale.
    pub fn i18n_pin_request(
        &self,
        accept_language: &str,
        explicit_locale: &str,
    ) -> BridgeResult<(u64, String)> {
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        let (gen_id, catalog) = self.i18n.with(|st| {
            (st.active_gen, st.generations.get(&st.active_gen).cloned())
        });
        let resolved = if !explicit_locale.trim().is_empty() {
            CultureId::parse_flexible(explicit_locale)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid explicit locale"))?
                .canonical_bcp47()
        } else if let Some(cat) = catalog {
            negotiate_catalog_locale(accept_language, &cat.locales, &default_loc)
        } else {
            default_loc
        };
        Ok((gen_id, resolved))
    }

    /// Translate `key` with typed `args` against `gen_id` (`0` = active) via `Template::render`.
    pub fn i18n_translate_args(
        &self,
        gen_id: u64,
        locale_or_accept: &str,
        key: &str,
        args: &[(&str, &str)],
    ) -> BridgeResult<(String, String)> {
        let default_loc = self.sec.with(|st| st.default_locale.clone());
        let catalog = self.i18n.with(|st| {
            let target = if gen_id == 0 { st.active_gen } else { gen_id };
            st.generations.get(&target).cloned()
        });
        let Some(cat) = catalog else {
            return Err((MandrillStatus::NotFound, "i18n catalog generation not found"));
        };
        let negotiated = negotiate_catalog_locale(locale_or_accept, &cat.locales, &default_loc);
        let (winner_loc, tmpl) = resolve_catalog_entry(&cat, &negotiated, &default_loc, key)
            .ok_or((MandrillStatus::NotFound, "i18n key not found"))?;
        let culture = CultureId::parse_flexible(&winner_loc)
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid catalog culture"))?;
        let owned = OwnedArgs(
            args.iter()
                .map(|&(k, v)| (k.to_owned(), v.to_owned()))
                .collect(),
        );
        let rendered = tmpl
            .render(&owned, &culture, 64 * 1024)
            .map_err(|_| (MandrillStatus::InvalidArg, "i18n template formatting failed"))?;
        Ok((winner_loc, rendered))
    }

    /// Translate `key` with `args` and stream HTML-escaped text into `sink_id`.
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

    /// Load a Vite manifest (`.vite/manifest.json` or `manifest.json`) using `effect::codec!`.
    pub fn load_vite_manifest(&self, static_dir: &str) -> BridgeResult<usize> {
        let dir = Path::new(static_dir);
        let candidate_dot = dir.join(".vite").join("manifest.json");
        let candidate_root = dir.join("manifest.json");
        let path = if candidate_dot.is_file() {
            candidate_dot
        } else if candidate_root.is_file() {
            candidate_root
        } else {
            return Err((MandrillStatus::NotFound, "Vite manifest.json not found"));
        };
        let raw = fs::read_to_string(&path)
            .map_err(|_| (MandrillStatus::IoError, "failed reading Vite manifest"))?;
        let val = parse_json_value(&raw)?;
        let JsonValue::Object(entries) = val else {
            return Err((MandrillStatus::InvalidArg, "Vite manifest root must be JSON object"));
        };
        let mut map = BTreeMap::new();
        for (k, v) in entries {
            if let JsonValue::Object(fields) = v
                && let Some((_, JsonValue::String(file))) =
                    fields.iter().find(|(fk, _)| *fk == "file")
            {
                let _ = map.insert(k, file.clone());
            }
        }
        let count = map.len();
        self.vite.with(|slot| {
            *slot = map;
        });
        Ok(count)
    }

    /// Resolve a Vite logical asset key to its hashed output path.
    pub fn resolve_vite_asset(&self, key: &str) -> BridgeResult<String> {
        self.vite.with(|m| {
            m.get(key)
                .cloned()
                .ok_or((MandrillStatus::NotFound, "Vite asset key not found"))
        })
    }

    fn resolve_static_file_path(
        &self,
        prefix: &str,
        root_dir: &str,
        req_path: &str,
    ) -> BridgeResult<PathBuf> {
        let base_root = if root_dir.trim().is_empty() {
            self.sec
                .with(|st| st.static_dir.clone())
                .ok_or((MandrillStatus::NotFound, "static_dir not configured"))?
        } else {
            PathBuf::from(root_dir)
        };
        let rel = strip_static_prefix(prefix, req_path)?;
        let safe_rel = validate_safe_rel_path(rel)?;
        let canon_root = fs::canonicalize(&base_root)
            .map_err(|_| (MandrillStatus::NotFound, "static root dir missing"))?;
        let canon_file = fs::canonicalize(canon_root.join(&safe_rel))
            .map_err(|_| (MandrillStatus::NotFound, "static file not found"))?;
        if !canon_file.starts_with(&canon_root) || !canon_file.is_file() {
            return Err((MandrillStatus::Forbidden, "static file escapes root"));
        }
        Ok(canon_file)
    }

    /// Path-safe RFC 9110 static file reader with `ETag`, `If-None-Match`, and `Range` support.
    pub fn read_static_file_full(&self, req: &StaticFileRequest<'_>) -> BridgeResult<StaticFileResult> {
        let StaticFileRequest {
            prefix,
            root_dir,
            req_path,
            range_hdr,
            inm_hdr,
            max_age_secs,
            immutable,
        } = *req;
        let canon_file = self.resolve_static_file_path(prefix, root_dir, req_path)?;

        let bytes =
            fs::read(&canon_file).map_err(|_| (MandrillStatus::IoError, "static file read error"))?;
        let total_size = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
        let etag = compute_strong_etag(&bytes)
            .map_err(|_| (MandrillStatus::InternalDefect, "ETag computation failed"))?;
        let etag_str = format_etag_string(&etag)?;
        let cache_ctl = format_cache_control(max_age_secs, immutable);
        let mime = guess_mime(&canon_file);

        let mut headers = vec![
            (String::from("Content-Type"), String::from(mime)),
            (String::from("ETag"), etag_str),
            (String::from("Accept-Ranges"), String::from("bytes")),
            (String::from("Cache-Control"), cache_ctl),
        ];

        if !inm_hdr.trim().is_empty()
            && if_none_match_matches(inm_hdr, &etag)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid If-None-Match header"))?
        {
            return Ok(StaticFileResult {
                status: 304,
                total_size,
                headers,
                body: Vec::new(),
            });
        }

        let range_hv = if range_hdr.trim().is_empty() {
            None
        } else {
            Some(
                HeaderValue::from_str(range_hdr.trim())
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid Range header"))?,
            )
        };
        let outcome = resolve_single_byte_range(
            range_hv.as_ref(),
            None,
            Some(&etag),
            None,
            total_size,
        )
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid Range header"))?;

        match outcome {
            ByteRangeOutcome::Full => Ok(StaticFileResult {
                status: 200,
                total_size,
                headers,
                body: bytes,
            }),
            ByteRangeOutcome::Partial {
                start,
                end_inclusive,
            } => {
                let s = usize::try_from(start).unwrap_or(bytes.len());
                let e = usize::try_from(end_inclusive.saturating_add(1)).unwrap_or(bytes.len());
                let slice = bytes.get(s..e).unwrap_or(&[]).to_vec();
                headers.push((
                    String::from("Content-Range"),
                    format!("bytes {start}-{end_inclusive}/{total_size}"),
                ));
                Ok(StaticFileResult {
                    status: 206,
                    total_size,
                    headers,
                    body: slice,
                })
            }
            ByteRangeOutcome::Unsatisfiable => {
                headers.push((
                    String::from("Content-Range"),
                    format!("bytes */{total_size}"),
                ));
                Ok(StaticFileResult {
                    status: 416,
                    total_size,
                    headers,
                    body: Vec::new(),
                })
            }
        }
    }

    /// Increment a Prometheus counter via `effect_server_web::management::prometheus`.
    pub fn prometheus_inc_counter(&self, name: &str, help: &str, delta: u64) -> BridgeResult<()> {
        if name.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty Prometheus metric name"));
        }
        self.prom.with(|st| {
            if let Some(counter) = st.counters.get(name) {
                counter.inc_by(delta);
                return Ok(());
            }
            let help_str = if help.is_empty() { name } else { help };
            let counter = IntCounter::with_opts(Opts::new(name, help_str))
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid Prometheus metric name"))?;
            st.registry
                .register(Box::new(counter.clone()))
                .map_err(|_| (MandrillStatus::InternalDefect, "Prometheus registration failed"))?;
            counter.inc_by(delta);
            let _ = st.counters.insert(name.to_owned(), counter);
            Ok(())
        })
    }

    /// Render Prometheus text exposition via `effect_server_web::management::prometheus::TextEncoder`.
    pub fn prometheus_scrape(&self) -> BridgeResult<String> {
        let families = self.prom.with(|st| st.registry.gather());
        let mut buf = Vec::new();
        TextEncoder::new()
            .encode(&families, &mut buf)
            .map_err(|_| (MandrillStatus::InternalDefect, "Prometheus text encoding failed"))?;
        String::from_utf8(buf)
            .map_err(|_| (MandrillStatus::InternalDefect, "non-UTF-8 Prometheus output"))
    }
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
        let locale = self.i18n.with(|st| {
            st.generations.get(&st.active_gen).map_or_else(
                || default_loc.clone(),
                |cat| negotiate_catalog_locale(accept, &cat.locales, &default_loc),
            )
        });
        (nonce, locale)
    }

    fn apply_response_headers(&self, nonce: &str, response: &mut http::Response<Body>) {
        let parsed_nonce = if nonce.is_empty() {
            None
        } else {
            ResponseNonce::new(nonce).ok()
        };
        self.sec.with(|st| {
            if let Some(sec) = &st.security {
                let secure = (st.feature_flags & MANDRILL_WEB_FLAG_HSTS) != 0;
                let _ = sec.wrap_headers(response.headers_mut(), parsed_nonce.as_ref(), secure);
            }
        });
    }

    fn max_body_bytes(&self) -> usize {
        self.sec.with(|st| st.max_body_bytes)
    }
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

fn validate_i18n_entry(locale: &str, key: &str, message: &str) -> BridgeResult<(String, Template)> {
    if key.trim().is_empty() {
        return Err((MandrillStatus::InvalidArg, "empty i18n key"));
    }
    let canonical = CultureId::parse_flexible(locale)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid i18n locale"))?
        .canonical_bcp47();
    let tmpl = Template::parse_dynamic(message)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid i18n template"))?;
    Ok((canonical, tmpl))
}

fn insert_catalog_entry(
    gen_cat: &mut CatalogGeneration,
    canonical: String,
    key: String,
    tmpl: Template,
) {
    let lower = canonical.to_ascii_lowercase();
    if !gen_cat.locales.iter().any(|(l, _)| l == &lower) {
        gen_cat.locales.push((lower, canonical.clone()));
    }
    let _ = gen_cat
        .entries
        .entry(canonical)
        .or_default()
        .insert(key, tmpl);
}

fn sort_catalog_locales(locales: &mut [(String, String)], default_locale: &str) {
    let def_lower = default_locale.to_ascii_lowercase();
    locales.sort_by(|(la, _), (lb, _)| {
        let a_is_def = la == &def_lower;
        let b_is_def = lb == &def_lower;
        b_is_def.cmp(&a_is_def).then_with(|| la.cmp(lb))
    });
}

fn resolve_catalog_entry<'a>(
    cat: &'a CatalogGeneration,
    negotiated: &str,
    default_loc: &str,
    key: &str,
) -> Option<(String, &'a Template)> {
    if let Some(t) = cat.entries.get(negotiated).and_then(|m| m.get(key)) {
        return Some((negotiated.to_owned(), t));
    }
    // RFC 4647 progressive parent-subtag fallback (e.g. `fr-CA` -> `fr`) before default locale.
    let mut prefix = negotiated;
    while let Some((head, _)) = prefix.rsplit_once('-') {
        if let Some((_, canon)) = cat
            .locales
            .iter()
            .find(|(lower, _)| lower.eq_ignore_ascii_case(head))
            && let Some(t) = cat.entries.get(canon).and_then(|m| m.get(key))
        {
            return Some((canon.clone(), t));
        }
        prefix = head;
    }
    cat.entries
        .get(default_loc)
        .and_then(|m| m.get(key))
        .map(|t| (default_loc.to_owned(), t))
}

fn negotiate_catalog_locale(
    accept: &str,
    locales: &[(String, String)],
    default_locale: &str,
) -> String {
    let pairs: Vec<(&str, &str)> = locales
        .iter()
        .map(|(l, c)| (l.as_str(), c.as_str()))
        .collect();
    negotiate_accept_language(accept, &pairs, default_locale)
}

fn parse_json_value(raw: &str) -> BridgeResult<JsonValue> {
    parse_effect_json(raw, 64).map_err(|_| (MandrillStatus::InvalidArg, "invalid JSON document"))
}

fn flatten_effect_json(
    val: &JsonValue,
    prefix: &str,
    out: &mut Vec<(String, String)>,
) -> BridgeResult<()> {
    let JsonValue::Object(entries) = val else {
        return Err((MandrillStatus::InvalidArg, "locale JSON root must be object"));
    };
    for (k, v) in entries {
        let full = if prefix.is_empty() {
            k.clone()
        } else {
            format!("{prefix}.{k}")
        };
        match v {
            JsonValue::String(text) => {
                if full.trim().is_empty() {
                    return Err((MandrillStatus::InvalidArg, "empty i18n key"));
                }
                out.push((full, text.clone()));
            }
            JsonValue::Object(_) => flatten_effect_json(v, &full, out)?,
            JsonValue::Null
            | JsonValue::Bool(_)
            | JsonValue::Number(_)
            | JsonValue::Array(_) => {
                return Err((MandrillStatus::InvalidArg, "i18n JSON leaf must be string"));
            }
        }
    }
    Ok(())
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
        String::from("no-cache")
    } else if immutable {
        format!("public, max-age={max_age_secs}, immutable")
    } else {
        format!("public, max-age={max_age_secs}")
    }
}

fn guess_mime(path: &Path) -> &'static str {
    match path
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("html" | "htm") => "text/html; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("js" | "mjs") => "application/javascript; charset=utf-8",
        Some("json") => "application/json; charset=utf-8",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("webp") => "image/webp",
        Some("gif") => "image/gif",
        Some("ico") => "image/x-icon",
        Some("woff2") => "font/woff2",
        Some("woff") => "font/woff",
        Some("wasm") => "application/wasm",
        Some("txt") => "text/plain; charset=utf-8",
        Some("xml") => "application/xml; charset=utf-8",
        _ => "application/octet-stream",
    }
}
