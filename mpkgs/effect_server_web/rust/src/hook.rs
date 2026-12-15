//! `WebAsgiHook` implementing `asgi_server::extension_hooks::AsgiExtensionHook`.
//!
//! Attaches untouched `crates/effect_server_web` native transport security stages directly
//! onto `effect_server::Server<AsgiBridgeError, AsgiBridgeEnv>` in the exact stage order
//! of `crates/effect_server_web/src/application.rs`:
//! 1. `configure_builder`:
//!    - `StaticAssets::ServeDir`
//!    - `CompressionLayer` (gzip/br/deflate/zstd with pinned `zstd = "=0.14.3"` `with-rust-allocator`)
//!    - `CorsLayer` (`CorsPolicy::native()`)
//!    - `RequestBodyLimitLayer` (`BodyLimit`)
//! 2. `before_routing_checked`:
//!    - `TrustedForwarding::resolve` -> updates routing head URI/Host + stores `ForwardedTransport`
//!      and encodes `EXT_WEB_FORWARDED` directly inside `asgi.bridge` regional `Buffer` memory
//!    - Per-request cryptographic `ResponseNonce` via `Security::nonce` (`NonceFactory`)
//!    - `MethodOverride::resolve` -> mutates `POST` -> allowed mutation method before routing
//! 3. `after_response` (runs on EVERY response — Tier-1 `fast_sync`, Tier-2/3 `Effect`, static assets,
//!    CORS preflights, 413 body-limit rejections, and 404/503 errors):
//!    - Delegates directly to untouched `effect_server_web::security::Security::wrap_headers`
//!      (custom headers, `BrowserDefaults`, `Csp` with its built-in `OnceLock<HeaderValue>` cache,
//!      and `HstsPolicy` gated on HTTPS or trusted `X-Forwarded-Proto: https`).
//! 4. `project_scope_extensions`:
//!    - `EXT_WEB_FORWARDED`: regional `Buffer`-backed binary `(client_ip, scheme, authority)`
//!    - `EXT_WEB_NONCE`: exact ASCII nonce bytes matching the response CSP header `'nonce-<value>'`.

use crate::abi::{
    COMPRESS_BR, COMPRESS_DEFLATE, COMPRESS_GZIP, COMPRESS_ZSTD, CSP_DIR_BASE_URI,
    CSP_DIR_BLOCK_ALL_MIXED_CONTENT, CSP_DIR_CONNECT_SRC, CSP_DIR_DEFAULT_SRC, CSP_DIR_FONT_SRC,
    CSP_DIR_FORM_ACTION, CSP_DIR_FRAME_ANCESTORS, CSP_DIR_FRAME_SRC, CSP_DIR_IMG_SRC,
    CSP_DIR_MEDIA_SRC, CSP_DIR_OBJECT_SRC, CSP_DIR_REPORT_TO, CSP_DIR_REPORT_URI, CSP_DIR_SANDBOX,
    CSP_DIR_SCRIPT_SRC, CSP_DIR_STYLE_SRC, CSP_DIR_UPGRADE_INSECURE_REQUESTS, CSP_DIR_WORKER_SRC,
    CSP_SRC_NATIVE, CSP_SRC_NONCE, CSP_SRC_NONE, CSP_SRC_SELF, CSP_SRC_STRICT_DYNAMIC,
    CSP_SRC_UNSAFE_EVAL, CSP_SRC_UNSAFE_INLINE, EXT_WEB_FORWARDED, EXT_WEB_NONCE, WebCspDirective,
    WebCspSource, WebHeaderPair, WebSecurityConfig, WebStatus,
};
use asgi_server::extension_hooks::{
    AsgiBridgeEnv, AsgiBridgeError, AsgiExtensionHook, OwnedExtensionEntry,
};
use asgi_server::memory_bridge::REGION_BRIDGE;
use effect::memory::{
    Buffer, BufferLease, BufferView, Bytes as MemBytes, MemoryError, MetadataLock, PreparedMemory,
    RegionId,
};
use effect::{
    Defect, Effect, effect, effect_die, effect_from_result, effect_map, effect_try_future,
    effect_try_sync,
};
use effect_server::native::axum::body::Body;
use effect_server::native::bytes::Bytes;
use effect_server::native::http::{self, HeaderMap, HeaderName, HeaderValue, Method};
use effect_server::{
    BodyLimit, BodyStatus, FieldBounds, FormPolicy, Reply, Request, RoutingRequest,
    RoutingSnapshotReservation, Server, ServerError, TextUnit, reply, server,
};
use effect_server_web::csp::{Csp, CspDirective, CspSource, CspSources, ResponseNonce};
use effect_server_web::security::{
    BrowserDefaults, CorsOrigin, CorsOrigins, CorsPolicy, ForwardedHeader, ForwardedTransport,
    HstsPolicy, MethodOverride, NonceFactory, Security, StaticAssets, TrustedForwarding,
};
use effect_server_web::{WebError, csp, security};
use mojo_effect_bridge::abi::MojoSlice;
use mojo_effect_bridge::allocator::StackIpBuf;
use std::net::{IpAddr, SocketAddr};
use std::num::{NonZeroU64, NonZeroUsize};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tower_http::compression::CompressionLayer;

/// Raw entropy byte count required to encode `ResponseNonce::HEX_NONCE_BYTES` ASCII hex digits.
const NONCE_ENTROPY_BYTES: usize = ResponseNonce::HEX_NONCE_BYTES / 2;
/// Lowercase hexadecimal lookup table for zero-allocation nonce formatting.
const HEX_DIGITS: [u8; 16] = *b"0123456789abcdef";
/// Standardized CSP report-only response header name (CSP Level 3).
const CSP_REPORT_ONLY_HEADER: HeaderName =
    HeaderName::from_static("content-security-policy-report-only");
/// Binary wire-format version for `EXT_WEB_FORWARDED`.
const FORWARDED_WIRE_VERSION: u8 = 1;
/// Fixed header byte count for `EXT_WEB_FORWARDED`: version(1) + flags(1) + 3 * u16 lengths(6).
const FORWARDED_WIRE_HEADER_BYTES: usize = 8;
/// Wire flag indicating verified HTTPS scheme.
const FORWARDED_FLAG_IS_HTTPS: u8 = 1 << 0;
/// Wire flag indicating presence of a scheme slice.
const FORWARDED_FLAG_HAS_SCHEME: u8 = 1 << 1;
/// Wire flag indicating presence of an authority slice.
const FORWARDED_FLAG_HAS_AUTHORITY: u8 = 1 << 2;

/// Generate a fresh 128-bit cryptographic hexadecimal `ResponseNonce` (zero heap allocation).
///
/// Untouched `crates/effect_server_web/src/csp.rs` intentionally leaves entropy acquisition
/// to the application's `Security::nonce` factory (`effect::Random` only supplies `UnitInterval`
/// jitter floats), so this helper fills a fixed stack hex buffer from OS CSPRNG and validates
/// it through untouched `ResponseNonce::from_hex_bytes`.
///
/// # Errors
/// Returns `WebError::Configuration` if OS entropy fails.
pub fn generate_crypto_nonce() -> Result<ResponseNonce, WebError> {
    let mut raw = [0u8; NONCE_ENTROPY_BYTES];
    getrandom::getrandom(&mut raw)
        .map_err(|_| WebError::Configuration("OS CSPRNG unavailable for CSP nonce".into()))?;
    let mut hex = [0u8; ResponseNonce::HEX_NONCE_BYTES];
    for (i, byte) in raw.iter().enumerate() {
        let hi = usize::from(byte >> 4);
        let lo = usize::from(byte & 0x0F);
        if let Some(dst_hi) = hex.get_mut(i * 2)
            && let Some(ch) = HEX_DIGITS.get(hi)
        {
            *dst_hi = *ch;
        }
        if let Some(dst_lo) = hex.get_mut(i * 2 + 1)
            && let Some(ch) = HEX_DIGITS.get(lo)
        {
            *dst_lo = *ch;
        }
    }
    ResponseNonce::from_hex_bytes(hex)
}

fn nonce_effect() -> Effect<ResponseNonce, AsgiBridgeError, AsgiBridgeEnv> {
    effect_try_sync! {
        body: generate_crypto_nonce,
        on_error: |_| AsgiBridgeError::Bridge("failed to generate CSP nonce"),
    }
}

/// Generate one `#[inline(never)]` per-arity `csp!` helper for `1..=18` directives so LLVM
/// optimizes tiny independent CFGs under `-O3` rather than one merged 171-op mega-CFG.
macro_rules! define_build_csp_arity_fn {
    ($fn_name:ident; $( $d:ident, $s:ident );+ $(;)?) => {
        #[inline(never)]
        fn $fn_name(
            mut iter: std::vec::IntoIter<(CspDirective, CspSources)>,
        ) -> Result<Csp, WebError> {
            $(
                let ($d, $s) = iter
                    .next()
                    .ok_or_else(|| WebError::Configuration("CSP directive".into()))?;
            )+
            csp! {
                $( directive($d, $s); )+
            }
        }
    };
}

define_build_csp_arity_fn!(build_csp_1; d0, s0);
define_build_csp_arity_fn!(build_csp_2; d0, s0; d1, s1);
define_build_csp_arity_fn!(build_csp_3; d0, s0; d1, s1; d2, s2);
define_build_csp_arity_fn!(build_csp_4; d0, s0; d1, s1; d2, s2; d3, s3);
define_build_csp_arity_fn!(build_csp_5; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4);
define_build_csp_arity_fn!(build_csp_6; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5);
define_build_csp_arity_fn!(build_csp_7; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6);
define_build_csp_arity_fn!(build_csp_8; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7);
define_build_csp_arity_fn!(build_csp_9; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7; d8, s8);
define_build_csp_arity_fn!(build_csp_10; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7; d8, s8; d9, s9);
define_build_csp_arity_fn!(build_csp_11; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7; d8, s8; d9, s9; d10, s10);
define_build_csp_arity_fn!(build_csp_12; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7; d8, s8; d9, s9; d10, s10; d11, s11);
define_build_csp_arity_fn!(build_csp_13; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7; d8, s8; d9, s9; d10, s10; d11, s11; d12, s12);
define_build_csp_arity_fn!(build_csp_14; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7; d8, s8; d9, s9; d10, s10; d11, s11; d12, s12; d13, s13);
define_build_csp_arity_fn!(build_csp_15; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7; d8, s8; d9, s9; d10, s10; d11, s11; d12, s12; d13, s13; d14, s14);
define_build_csp_arity_fn!(build_csp_16; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7; d8, s8; d9, s9; d10, s10; d11, s11; d12, s12; d13, s13; d14, s14; d15, s15);
define_build_csp_arity_fn!(build_csp_17; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7; d8, s8; d9, s9; d10, s10; d11, s11; d12, s12; d13, s13; d14, s14; d15, s15; d16, s16);
define_build_csp_arity_fn!(build_csp_18; d0, s0; d1, s1; d2, s2; d3, s3; d4, s4; d5, s5; d6, s6; d7, s7; d8, s8; d9, s9; d10, s10; d11, s11; d12, s12; d13, s13; d14, s14; d15, s15; d16, s16; d17, s17);

/// Assemble up to all 18 distinct `CspDirective` variants into a single untouched
/// `effect_server_web::csp::Csp` through the checked `csp!` DSL macro.
#[inline(never)]
fn build_csp(entries: Vec<(CspDirective, CspSources)>) -> Result<Csp, WebError> {
    let iter = entries.into_iter();
    match iter.len() {
        0 => Err(WebError::Configuration("empty CSP".into())),
        1 => build_csp_1(iter),
        2 => build_csp_2(iter),
        3 => build_csp_3(iter),
        4 => build_csp_4(iter),
        5 => build_csp_5(iter),
        6 => build_csp_6(iter),
        7 => build_csp_7(iter),
        8 => build_csp_8(iter),
        9 => build_csp_9(iter),
        10 => build_csp_10(iter),
        11 => build_csp_11(iter),
        12 => build_csp_12(iter),
        13 => build_csp_13(iter),
        14 => build_csp_14(iter),
        15 => build_csp_15(iter),
        16 => build_csp_16(iter),
        17 => build_csp_17(iter),
        18 => build_csp_18(iter),
        // Only 18 distinct `CspDirective` variants exist, so >18 entries guarantees a duplicate.
        _ => Err(WebError::Configuration("duplicate CSP directive".into())),
    }
}

const fn directive_from_id(id: u8) -> Option<CspDirective> {
    match id {
        CSP_DIR_DEFAULT_SRC => Some(CspDirective::DefaultSrc),
        CSP_DIR_SCRIPT_SRC => Some(CspDirective::ScriptSrc),
        CSP_DIR_STYLE_SRC => Some(CspDirective::StyleSrc),
        CSP_DIR_IMG_SRC => Some(CspDirective::ImgSrc),
        CSP_DIR_FONT_SRC => Some(CspDirective::FontSrc),
        CSP_DIR_CONNECT_SRC => Some(CspDirective::ConnectSrc),
        CSP_DIR_MEDIA_SRC => Some(CspDirective::MediaSrc),
        CSP_DIR_OBJECT_SRC => Some(CspDirective::ObjectSrc),
        CSP_DIR_FRAME_SRC => Some(CspDirective::FrameSrc),
        CSP_DIR_WORKER_SRC => Some(CspDirective::WorkerSrc),
        CSP_DIR_FRAME_ANCESTORS => Some(CspDirective::FrameAncestors),
        CSP_DIR_BASE_URI => Some(CspDirective::BaseUri),
        CSP_DIR_FORM_ACTION => Some(CspDirective::FormAction),
        CSP_DIR_UPGRADE_INSECURE_REQUESTS => Some(CspDirective::UpgradeInsecureRequests),
        CSP_DIR_BLOCK_ALL_MIXED_CONTENT => Some(CspDirective::BlockAllMixedContent),
        CSP_DIR_SANDBOX => Some(CspDirective::Sandbox),
        CSP_DIR_REPORT_URI => Some(CspDirective::ReportUri),
        CSP_DIR_REPORT_TO => Some(CspDirective::ReportTo),
        _ => None,
    }
}

unsafe fn slice_to_str<'a>(s: MojoSlice) -> Result<&'a str, WebStatus> {
    // SAFETY: caller guarantees `MojoSlice` points to valid memory during config parse.
    let bytes = unsafe { s.as_bytes() }.ok_or(WebStatus::Invalid)?;
    core::str::from_utf8(bytes).map_err(|_| WebStatus::Invalid)
}

unsafe fn parse_slice_vec(ptr: *const MojoSlice, count: usize) -> Result<Vec<String>, WebStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(WebStatus::Invalid);
    }
    // SAFETY: caller guarantees `ptr` points to `count` initialized `MojoSlice` entries.
    let entries = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for entry in entries {
        // SAFETY: caller guarantees slice backing bytes are readable.
        out.push(unsafe { slice_to_str(*entry) }?.to_owned());
    }
    Ok(out)
}

unsafe fn parse_static_assets(raw: &WebSecurityConfig) -> Result<Option<StaticAssets>, WebStatus> {
    if raw.static_enabled == 0 {
        return Ok(None);
    }
    // SAFETY: caller guarantees slices are readable.
    let prefix = unsafe { slice_to_str(raw.static_prefix) }?;
    // SAFETY: caller guarantees slices are readable.
    let directory = unsafe { slice_to_str(raw.static_directory) }?;
    if directory.is_empty() {
        return Err(WebStatus::Configuration);
    }
    Ok(Some(StaticAssets {
        prefix: Arc::from(prefix),
        directory: PathBuf::from(directory),
        append_index: raw.static_append_index != 0,
    }))
}

fn parse_compression(flags: u8) -> Option<CompressionLayer> {
    if flags == 0 {
        return None;
    }
    let mut layer = CompressionLayer::new()
        .no_gzip()
        .no_br()
        .no_deflate()
        .no_zstd();
    if (flags & COMPRESS_GZIP) != 0 {
        layer = layer.gzip(true);
    }
    if (flags & COMPRESS_BR) != 0 {
        layer = layer.br(true);
    }
    if (flags & COMPRESS_DEFLATE) != 0 {
        layer = layer.deflate(true);
    }
    if (flags & COMPRESS_ZSTD) != 0 {
        layer = layer.zstd(true);
    }
    Some(layer)
}

unsafe fn parse_cors_policy(raw: &WebSecurityConfig) -> Result<Option<CorsPolicy>, WebStatus> {
    if raw.cors_enabled == 0 {
        return Ok(None);
    }
    let origins = if raw.cors_allow_any_origin != 0 {
        CorsOrigins::Any
    } else {
        // SAFETY: validated pointer/count inside helper.
        let strs = unsafe { parse_slice_vec(raw.cors_origins, raw.cors_origin_count) }?;
        let mut parsed = Vec::with_capacity(strs.len());
        for s in strs {
            parsed.push(CorsOrigin::new(&s).map_err(|_| WebStatus::Configuration)?);
        }
        CorsOrigins::Explicit(parsed)
    };
    // SAFETY: validated pointer/count inside helper.
    let method_strs = unsafe { parse_slice_vec(raw.cors_methods, raw.cors_method_count) }?;
    let mut methods = Vec::with_capacity(method_strs.len());
    for s in method_strs {
        methods.push(Method::from_bytes(s.as_bytes()).map_err(|_| WebStatus::Configuration)?);
    }
    // SAFETY: validated pointer/count inside helper.
    let hdr_strs = unsafe { parse_slice_vec(raw.cors_headers, raw.cors_header_count) }?;
    let mut headers = Vec::with_capacity(hdr_strs.len());
    for s in hdr_strs {
        headers.push(HeaderName::from_bytes(s.as_bytes()).map_err(|_| WebStatus::Configuration)?);
    }
    // SAFETY: validated pointer/count inside helper.
    let exp_strs =
        unsafe { parse_slice_vec(raw.cors_expose_headers, raw.cors_expose_header_count) }?;
    let mut expose = Vec::with_capacity(exp_strs.len());
    for s in exp_strs {
        expose.push(HeaderName::from_bytes(s.as_bytes()).map_err(|_| WebStatus::Configuration)?);
    }
    let max_age =
        (raw.cors_max_age_seconds > 0).then(|| Duration::from_secs(raw.cors_max_age_seconds));
    CorsPolicy::new(
        origins,
        methods,
        headers,
        expose,
        raw.cors_allow_credentials != 0,
        max_age,
    )
    .map(Some)
    .map_err(|e| WebStatus::from_web_error(&e))
}

unsafe fn parse_trusted_forwarding(
    raw: &WebSecurityConfig,
) -> Result<Option<TrustedForwarding>, WebStatus> {
    if raw.forwarding_enabled == 0 {
        return Ok(None);
    }
    // SAFETY: validated pointer/count inside helper.
    let peer_strs = unsafe { parse_slice_vec(raw.trusted_peers, raw.trusted_peer_count) }?;
    let mut peers = Vec::with_capacity(peer_strs.len());
    for s in peer_strs {
        let ip = s.parse::<IpAddr>().map_err(|_| WebStatus::Configuration)?;
        peers.push(ip);
    }
    let hops = NonZeroUsize::new(raw.trusted_max_hops).ok_or(WebStatus::Configuration)?;
    let header = if raw.forwarding_standard_header != 0 {
        ForwardedHeader::Standard
    } else {
        ForwardedHeader::Legacy
    };
    TrustedForwarding::new(peers, hops, header)
        .map(Some)
        .map_err(|e| WebStatus::from_web_error(&e))
}

unsafe fn parse_method_override(
    raw: &WebSecurityConfig,
) -> Result<Option<MethodOverride>, WebStatus> {
    if raw.method_override_enabled == 0 {
        return Ok(None);
    }
    // SAFETY: caller guarantees slices are readable.
    let hdr_str = unsafe { slice_to_str(raw.method_override_header) }?;
    let hdr_name =
        HeaderName::from_bytes(hdr_str.as_bytes()).map_err(|_| WebStatus::Configuration)?;
    // SAFETY: caller guarantees slices are readable.
    let field_str = unsafe { slice_to_str(raw.method_override_form_field) }?;
    if field_str.is_empty() {
        return Err(WebStatus::Configuration);
    }
    // SAFETY: validated pointer/count inside helper.
    let allowed_strs = unsafe {
        parse_slice_vec(
            raw.method_override_allowed,
            raw.method_override_allowed_count,
        )
    }?;
    let mut allowed = Vec::with_capacity(allowed_strs.len());
    for s in allowed_strs {
        allowed.push(Method::from_bytes(s.as_bytes()).map_err(|_| WebStatus::Configuration)?);
    }
    let form = if raw.method_override_form_body_bytes > 0 {
        let form_body_nz = NonZeroUsize::new(raw.method_override_form_body_bytes)
            .ok_or(WebStatus::Configuration)?;
        let form_fields_nz = NonZeroUsize::new(raw.method_override_form_max_fields)
            .ok_or(WebStatus::Configuration)?;
        Some(FormPolicy {
            body: BodyLimit::new(form_body_nz),
            fields: form_fields_nz,
            values: FieldBounds {
                count: form_fields_nz,
                length: form_body_nz,
                unit: TextUnit::Bytes,
            },
        })
    } else {
        None
    };
    MethodOverride::new(allowed, hdr_name, form, field_str)
        .map(Some)
        .map_err(|e| WebStatus::from_web_error(&e))
}

unsafe fn parse_browser_defaults(
    raw: &WebSecurityConfig,
) -> Result<Option<BrowserDefaults>, WebStatus> {
    if raw.browser_defaults_enabled == 0 {
        return Ok(None);
    }
    // SAFETY: caller guarantees slices are readable.
    let referrer = unsafe { slice_to_str(raw.referrer_policy) }?;
    // SAFETY: caller guarantees slices are readable.
    let frame = unsafe { slice_to_str(raw.frame_options) }?;
    if referrer.is_empty() || frame.is_empty() {
        return Err(WebStatus::Configuration);
    }
    Ok(Some(BrowserDefaults {
        referrer: HeaderValue::from_str(referrer).map_err(|_| WebStatus::Configuration)?,
        frame: HeaderValue::from_str(frame).map_err(|_| WebStatus::Configuration)?,
    }))
}

unsafe fn parse_csp_policy(raw: &WebSecurityConfig) -> Result<Option<Csp>, WebStatus> {
    if raw.csp_enabled == 0 {
        return Ok(None);
    }
    if raw.csp_directive_count == 0 || raw.csp_directives.is_null() {
        return Err(WebStatus::Configuration);
    }
    // SAFETY: caller guarantees `csp_directives` points to `csp_directive_count` valid entries.
    let directives: &[WebCspDirective] =
        unsafe { core::slice::from_raw_parts(raw.csp_directives, raw.csp_directive_count) };
    let mut entries = Vec::with_capacity(directives.len());
    for dir in directives {
        let directive = directive_from_id(dir.directive_id).ok_or(WebStatus::Configuration)?;
        let sources = if dir.source_count == 0 {
            CspSources::flag()
        } else {
            if dir.sources.is_null() {
                return Err(WebStatus::Invalid);
            }
            // SAFETY: caller guarantees `dir.sources` points to `dir.source_count` valid entries.
            let raw_srcs: &[WebCspSource] =
                unsafe { core::slice::from_raw_parts(dir.sources, dir.source_count) };
            let mut parsed = Vec::with_capacity(raw_srcs.len());
            for s in raw_srcs {
                let item = match s.kind {
                    CSP_SRC_NONE => CspSource::None,
                    CSP_SRC_SELF => CspSource::SelfOrigin,
                    CSP_SRC_NONCE => CspSource::Nonce,
                    CSP_SRC_UNSAFE_INLINE => CspSource::UnsafeInline,
                    CSP_SRC_UNSAFE_EVAL => CspSource::UnsafeEval,
                    CSP_SRC_STRICT_DYNAMIC => CspSource::StrictDynamic,
                    CSP_SRC_NATIVE => {
                        // SAFETY: caller guarantees slice is readable.
                        let val = unsafe { slice_to_str(s.value) }?;
                        CspSource::native(val).map_err(|e| WebStatus::from_web_error(&e))?
                    }
                    _ => return Err(WebStatus::Configuration),
                };
                parsed.push(item);
            }
            CspSources::new(parsed).map_err(|e| WebStatus::from_web_error(&e))?
        };
        entries.push((directive, sources));
    }
    build_csp(entries)
        .map(Some)
        .map_err(|e| WebStatus::from_web_error(&e))
}

fn parse_hsts_policy(raw: &WebSecurityConfig) -> Result<Option<HstsPolicy>, WebStatus> {
    if raw.hsts_enabled == 0 {
        return Ok(None);
    }
    let secs = NonZeroU64::new(raw.hsts_max_age_seconds).ok_or(WebStatus::Configuration)?;
    HstsPolicy::new(
        secs,
        raw.hsts_include_subdomains != 0,
        raw.hsts_preload != 0,
    )
    .map(Some)
    .map_err(|e| WebStatus::from_web_error(&e))
}

unsafe fn parse_custom_headers(raw: &WebSecurityConfig) -> Result<HeaderMap, WebStatus> {
    let mut custom_headers = HeaderMap::new();
    if raw.custom_header_count == 0 {
        return Ok(custom_headers);
    }
    if raw.custom_headers.is_null() {
        return Err(WebStatus::Invalid);
    }
    // SAFETY: caller guarantees `custom_headers` points to `custom_header_count` valid pairs.
    let pairs: &[WebHeaderPair] =
        unsafe { core::slice::from_raw_parts(raw.custom_headers, raw.custom_header_count) };
    for pair in pairs {
        // SAFETY: caller guarantees slices are readable.
        let n = unsafe { slice_to_str(pair.name) }?;
        // SAFETY: caller guarantees slices are readable.
        let v = unsafe { slice_to_str(pair.value) }?;
        let name = HeaderName::from_bytes(n.as_bytes()).map_err(|_| WebStatus::Invalid)?;
        let val = HeaderValue::from_str(v).map_err(|_| WebStatus::Invalid)?;
        custom_headers.append(name, val);
    }
    Ok(custom_headers)
}

fn assemble_security(
    csp_policy: Option<Csp>,
    nonce_enabled: bool,
    static_files: Option<StaticAssets>,
    body_limit: Option<BodyLimit>,
    method_override: Option<MethodOverride>,
) -> Result<Security<AsgiBridgeError, AsgiBridgeEnv>, WebStatus> {
    // Construct and cross-validate `Security<AsgiBridgeError, AsgiBridgeEnv>` strictly through
    // untouched `effect_server_web::security!` (which runs `Security::validate` for CSP+nonce,
    // `body_limit`+`method_override`, and `static_files` prefix rules without silent overrides).
    let mut sec: Security<AsgiBridgeError, AsgiBridgeEnv> = match (csp_policy, nonce_enabled) {
        (Some(c), true) => security! { csp: c, nonce: nonce_effect, },
        (Some(c), false) => security! { csp: c, },
        (None, true) => security! { nonce: nonce_effect, },
        (None, false) => security! {},
    }
    .map_err(|e| WebStatus::from_web_error(&e))?;

    if let Some(sf) = static_files {
        let validated_sf: Security<AsgiBridgeError, AsgiBridgeEnv> =
            security! { static_files: sf, }.map_err(|e| WebStatus::from_web_error(&e))?;
        sec.static_files = validated_sf.static_files;
    }
    match (body_limit, method_override) {
        (Some(bl), Some(mo)) => {
            let validated_bm: Security<AsgiBridgeError, AsgiBridgeEnv> =
                security! { body_limit: bl, method_override: mo, }
                    .map_err(|e| WebStatus::from_web_error(&e))?;
            sec.body_limit = validated_bm.body_limit;
            sec.method_override = validated_bm.method_override;
        }
        (Some(bl), None) => {
            let validated_b: Security<AsgiBridgeError, AsgiBridgeEnv> =
                security! { body_limit: bl, }.map_err(|e| WebStatus::from_web_error(&e))?;
            sec.body_limit = validated_b.body_limit;
        }
        (None, Some(mo)) => {
            let validated_m: Security<AsgiBridgeError, AsgiBridgeEnv> =
                security! { method_override: mo, }.map_err(|e| WebStatus::from_web_error(&e))?;
            sec.method_override = validated_m.method_override;
        }
        (None, None) => {}
    }
    Ok(sec)
}

/// Validated, immutable native Web security configuration wrapping untouched
/// `effect_server_web::security::Security<AsgiBridgeError, AsgiBridgeEnv>`.
pub struct ParsedWebSecurityConfig {
    /// Checked `effect_server_web::security::Security` policy description.
    pub security: Security<AsgiBridgeError, AsgiBridgeEnv>,
    /// Whether CSP is emitted under `Content-Security-Policy-Report-Only`.
    pub csp_report_only: bool,
}

impl ParsedWebSecurityConfig {
    /// Parse and validate `WebSecurityConfig` using untouched `crates/effect_server_web` validators
    /// (`Csp::directive`, `CorsPolicy::new`, `TrustedForwarding::new`, `MethodOverride::new`,
    /// `HstsPolicy::new`, and `Security::validate`).
    ///
    /// # Errors
    /// Returns `WebStatus::Invalid` or `WebStatus::Configuration` on malformed/conflicting policies.
    ///
    /// # Safety
    /// All non-null pointers inside `raw` must remain readable for the duration of this call.
    pub unsafe fn from_abi(raw: &WebSecurityConfig) -> Result<Self, WebStatus> {
        // SAFETY: caller guarantees all non-null pointers in `raw` remain readable for this call.
        let static_files = unsafe { parse_static_assets(raw) }?;
        let compression = parse_compression(raw.compression_flags);
        // SAFETY: caller guarantees CORS slice pointers remain readable for this call.
        let cors = unsafe { parse_cors_policy(raw) }?;
        let body_limit = NonZeroUsize::new(raw.body_limit_bytes).map(BodyLimit::new);
        // SAFETY: caller guarantees forwarding slice pointers remain readable for this call.
        let forwarded_from = unsafe { parse_trusted_forwarding(raw) }?;
        // SAFETY: caller guarantees method-override pointers remain readable for this call.
        let method_override = unsafe { parse_method_override(raw) }?;
        // SAFETY: caller guarantees browser-defaults slices remain readable for this call.
        let browser_defaults = unsafe { parse_browser_defaults(raw) }?;
        // SAFETY: caller guarantees CSP directive/source pointers remain readable for this call.
        let csp_policy = unsafe { parse_csp_policy(raw) }?;
        let hsts = parse_hsts_policy(raw)?;
        // SAFETY: caller guarantees custom header pointers remain readable for this call.
        let custom_headers = unsafe { parse_custom_headers(raw) }?;

        let mut sec = assemble_security(
            csp_policy,
            raw.nonce_enabled != 0,
            static_files,
            body_limit,
            method_override,
        )?;
        sec.compression = compression;
        sec.cors = cors;
        sec.forwarded_from = forwarded_from;
        sec.browser_defaults = browser_defaults;
        sec.hsts = hsts;
        sec.headers = custom_headers;

        Ok(Self {
            security: sec,
            csp_report_only: raw.csp_report_only != 0,
        })
    }
}

fn short_circuit_status(status: http::StatusCode, msg: &'static [u8]) -> AsgiBridgeError {
    if let Some(limit) = NonZeroUsize::new(msg.len())
        && let Ok(body_status) = BodyStatus::new(status)
    {
        let built: Reply<AsgiBridgeError, AsgiBridgeEnv> = reply! {
            status(body_status);
            bytes(
                Bytes::from_static(msg),
                HeaderValue::from_static("text/plain; charset=utf-8"),
            );
        };
        if let Ok(finite) = built.into_finite(limit) {
            let mut resp = http::Response::new(if finite.bytes.is_empty() {
                Body::empty()
            } else {
                Body::from(finite.bytes)
            });
            *resp.status_mut() = finite.status;
            *resp.headers_mut() = finite.headers;
            return AsgiBridgeError::ShortCircuit(Box::new(resp));
        }
    }
    let mut resp = http::Response::new(Body::empty());
    *resp.status_mut() = status;
    AsgiBridgeError::ShortCircuit(Box::new(resp))
}

/// Apply verified `ForwardedTransport` onto `RoutingRequest` (matching `application.rs`).
fn apply_forwarded_head(
    routing: &mut RoutingRequest,
    transport: &ForwardedTransport,
) -> Result<(), WebError> {
    if transport.scheme.is_none() && transport.authority.is_none() {
        return Ok(());
    }
    let mut parts = routing.parts().uri.clone().into_parts();
    if let Some(authority) = &transport.authority {
        parts.authority = Some(authority.clone());
        let value = HeaderValue::from_str(authority.as_str())
            .map_err(|_| WebError::Metadata("forwarded authority".into()))?;
        routing
            .parts_mut()
            .headers
            .insert(http::header::HOST, value);
    }
    if let Some(scheme) = &transport.scheme {
        parts.scheme = Some(scheme.clone());
    }
    if parts.scheme.is_some() && parts.authority.is_none() {
        let hosts = routing.parts().headers.get_all(http::header::HOST);
        let mut values = hosts.iter();
        let (Some(value), None) = (values.next(), values.next()) else {
            return Err(WebError::Metadata("forwarded native Host".into()));
        };
        parts.authority = Some(
            value
                .to_str()
                .map_err(|_| WebError::Metadata("forwarded native Host".into()))?
                .parse()
                .map_err(|_| WebError::Metadata("forwarded native Host".into()))?,
        );
    }
    if parts.authority.is_some() && parts.scheme.is_none() {
        parts.scheme = Some(http::uri::Scheme::HTTP);
    }
    routing.parts_mut().uri =
        http::Uri::from_parts(parts).map_err(|_| WebError::Metadata("forwarded URI".into()))?;
    Ok(())
}

struct ForwardedWireParts<'a> {
    client: StackIpBuf,
    scheme: &'a str,
    authority: &'a str,
    flags: u8,
    c_len: u16,
    s_len: u16,
    a_len: u16,
    total_bytes: usize,
}

impl<'a> ForwardedWireParts<'a> {
    fn from_transport(transport: &'a ForwardedTransport) -> Result<Self, MemoryError> {
        let client = StackIpBuf::format_ip(transport.client);
        let scheme = transport
            .scheme
            .as_ref()
            .map_or("", http::uri::Scheme::as_str);
        let authority = transport
            .authority
            .as_ref()
            .map_or("", http::uri::Authority::as_str);

        let mut flags = 0u8;
        if transport.scheme.as_ref() == Some(&http::uri::Scheme::HTTPS) {
            flags |= FORWARDED_FLAG_IS_HTTPS;
        }
        if transport.scheme.is_some() {
            flags |= FORWARDED_FLAG_HAS_SCHEME;
        }
        if transport.authority.is_some() {
            flags |= FORWARDED_FLAG_HAS_AUTHORITY;
        }

        let max_field_len = usize::from(u16::MAX);
        let client_len = client.as_bytes().len();
        let c_len = u16::try_from(client_len).map_err(|_| MemoryError::ValueTooLarge {
            requested: MemBytes::new(client_len),
            capacity: MemBytes::new(max_field_len),
        })?;
        let s_len = u16::try_from(scheme.len()).map_err(|_| MemoryError::ValueTooLarge {
            requested: MemBytes::new(scheme.len()),
            capacity: MemBytes::new(max_field_len),
        })?;
        let a_len = u16::try_from(authority.len()).map_err(|_| MemoryError::ValueTooLarge {
            requested: MemBytes::new(authority.len()),
            capacity: MemBytes::new(max_field_len),
        })?;
        let total_bytes = FORWARDED_WIRE_HEADER_BYTES
            .checked_add(usize::from(c_len))
            .and_then(|v| v.checked_add(usize::from(s_len)))
            .and_then(|v| v.checked_add(usize::from(a_len)))
            .ok_or(MemoryError::ArithmeticOverflow)?;

        Ok(Self {
            client,
            scheme,
            authority,
            flags,
            c_len,
            s_len,
            a_len,
            total_bytes,
        })
    }

    const fn header_bytes(&self) -> [u8; FORWARDED_WIRE_HEADER_BYTES] {
        let [cl0, cl1] = self.c_len.to_le_bytes();
        let [sl0, sl1] = self.s_len.to_le_bytes();
        let [al0, al1] = self.a_len.to_le_bytes();
        [
            FORWARDED_WIRE_VERSION,
            self.flags,
            cl0,
            cl1,
            sl0,
            sl1,
            al0,
            al1,
        ]
    }

    fn write_into_buffer(&self, buf: &mut Buffer<'_>) -> Result<(), MemoryError> {
        buf.extend_from_slice(&self.header_bytes())?;
        buf.extend_from_slice(self.client.as_bytes())?;
        buf.extend_from_slice(self.scheme.as_bytes())?;
        buf.extend_from_slice(self.authority.as_bytes())
    }
}

/// Owned regional `effect::memory::Buffer<'static>` backing a zero-copy `bytes::Bytes` view.
struct RegionalBufferOwner(Buffer<'static>);

impl AsRef<[u8]> for RegionalBufferOwner {
    fn as_ref(&self) -> &[u8] {
        self.0.as_slice()
    }
}

/// Zero-copy `bytes::Bytes` owner retaining an inline `ResponseNonce`.
struct NonceBytesOwner(ResponseNonce);

impl AsRef<[u8]> for NonceBytesOwner {
    fn as_ref(&self) -> &[u8] {
        self.0.as_str().as_bytes()
    }
}

/// Pre-encoded regional `EXT_WEB_FORWARDED` payload stashed on the request during `before_routing`.
#[derive(Clone)]
struct EncodedForwarded(Bytes);

/// Encode `ForwardedTransport` directly into a caller-leased regional `BufferLease<'static>`.
///
/// # Errors
/// Propagates `MemoryError` if any field exceeds `u16::MAX` or `lease` cannot fit the encoded payload.
pub fn encode_forwarded_extension_in_lease(
    transport: &ForwardedTransport,
    mut lease: BufferLease<'static>,
) -> Result<Bytes, MemoryError> {
    let parts = ForwardedWireParts::from_transport(transport)?;
    lease.clear();
    parts.write_into_buffer(&mut lease)?;
    Ok(Bytes::from_owner(BufferView::new(lease.share())))
}

/// Encode `ForwardedTransport` directly into a regional `Buffer<'static>` carved from `region`.
///
/// # Errors
/// Propagates `MemoryError` if any field exceeds `u16::MAX` or `region` cannot admit the encoded payload.
pub fn encode_forwarded_extension_in_region(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    transport: &ForwardedTransport,
) -> Result<Bytes, MemoryError> {
    let parts = ForwardedWireParts::from_transport(transport)?;
    let mut buf = memory.buffer(region, MemBytes::new(parts.total_bytes))?;
    parts.write_into_buffer(&mut buf)?;
    Ok(Bytes::from_owner(RegionalBufferOwner(buf)))
}

/// Test-only wire-format oracle for `EXT_WEB_FORWARDED`:
/// - `[0]`: version = `1`
/// - `[1]`: flags (`bit 0`: `is_https`, `bit 1`: `has_scheme`, `bit 2`: `has_authority`)
/// - `[2..4]`: `client_ip_len` (u16 LE)
/// - `[4..6]`: `scheme_len` (u16 LE)
/// - `[6..8]`: `authority_len` (u16 LE)
/// - UTF-8 bytes: `client_ip` || `scheme` || `authority`
///
/// # Errors
/// Propagates `MemoryError::ValueTooLarge` if any field exceeds `u16::MAX`.
#[cfg(test)]
pub fn encode_forwarded_extension(transport: &ForwardedTransport) -> Result<Bytes, MemoryError> {
    let parts = ForwardedWireParts::from_transport(transport)?;
    let mut out = Vec::with_capacity(parts.total_bytes);
    out.extend_from_slice(&parts.header_bytes());
    out.extend_from_slice(parts.client.as_bytes());
    out.extend_from_slice(parts.scheme.as_bytes());
    out.extend_from_slice(parts.authority.as_bytes());
    Ok(Bytes::from(out))
}

/// Owned per-request state threaded cleanly across composed `before_routing_checked` Effect stages.
struct RoutingStageState {
    routing: RoutingRequest,
    request: Request,
    updated: Option<RoutingSnapshotReservation>,
}

/// Stage 2a: Resolve `TrustedForwarding`, update `RoutingRequest` head, and encode
/// `EXT_WEB_FORWARDED` strictly inside `REGION_BRIDGE` (returning typed `MemoryError` refusal
/// on regional exhaustion rather than escaping to the global heap).
fn forwarding_routing_stage(
    forwarding: TrustedForwarding,
    state: RoutingStageState,
) -> Effect<Result<RoutingStageState, MemoryError>, AsgiBridgeError, AsgiBridgeEnv> {
    let state_slot = MetadataLock::new(Some(state));
    effect_try_future! {
        with_env;
        body: move |env: Arc<AsgiBridgeEnv>, _| {
            let result = match state_slot.with(Option::take) {
                None => Err(AsgiBridgeError::Bridge(
                    "web forwarding stage already consumed",
                )),
                Some(mut state) => {
                    let peer = state
                        .request
                        .with_extensions(|ext| ext.get::<SocketAddr>().copied());
                    match peer {
                        None => Err(short_circuit_status(
                            http::StatusCode::BAD_REQUEST,
                            b"Missing transport peer",
                        )),
                        Some(peer) => match forwarding.resolve(peer, state.request.headers()) {
                            Err(_) => Err(short_circuit_status(
                                http::StatusCode::BAD_REQUEST,
                                b"Invalid forwarded metadata",
                            )),
                            Ok(transport) => {
                                if apply_forwarded_head(&mut state.routing, &transport).is_err() {
                                    Err(short_circuit_status(
                                        http::StatusCode::BAD_REQUEST,
                                        b"Invalid forwarded metadata",
                                    ))
                                } else {
                                    match encode_forwarded_extension_in_region(
                                        &env.memory,
                                        REGION_BRIDGE,
                                        &transport,
                                    ) {
                                        Ok(encoded) => {
                                            state
                                                .request
                                                .insert_extension(EncodedForwarded(encoded));
                                            state.request.insert_extension(transport);
                                            Ok(Ok(state))
                                        }
                                        Err(mem_err) => Ok(Err(mem_err)),
                                    }
                                }
                            }
                        },
                    }
                }
            };
            core::future::ready(result)
        },
    }
}

/// Stage 2b: Generate a fresh per-request cryptographic `ResponseNonce` via `Security::nonce`
/// composed directly with `effect! { bind; ... }` (zero nested `run_in_context`).
fn nonce_routing_stage(
    nonce_factory: &NonceFactory<AsgiBridgeError, AsgiBridgeEnv>,
    state: RoutingStageState,
) -> Effect<Result<RoutingStageState, MemoryError>, AsgiBridgeError, AsgiBridgeEnv> {
    let state_slot = MetadataLock::new(Some(state));
    effect! {
        bind;
        program: nonce_factory(),
        body: move |nonce| {
            let Some(state) = state_slot.with(Option::take) else {
                return effect_die! {
                    defect: Defect::new("web nonce stage already consumed"),
                };
            };
            state.request.insert_extension(nonce);
            effect_from_result! {
                once;
                result: Ok(Ok(state)),
            }
        },
    }
}

/// Stage 2c: Resolve `MethodOverride` against the updated routing head and report regional
/// refusals through the typed `Result<RoutingRequest, MemoryError>` channel.
fn method_override_routing_stage(
    override_policy: MethodOverride,
    mut state: RoutingStageState,
) -> Effect<Result<RoutingRequest, MemoryError>, AsgiBridgeError, AsgiBridgeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let effective_req = match state.updated {
                Some(res) => match res.publish(&state.routing) {
                    Ok(r) => r,
                    Err(mem_err) => return Ok(Err(mem_err)),
                },
                None => state.request,
            };
            match override_policy.resolve(&effective_req).await {
                Ok(Some(method)) => {
                    state.routing.parts_mut().method = method;
                    Ok(Ok(state.routing))
                }
                Ok(None) => Ok(Ok(state.routing)),
                Err(err) => {
                    let reported = if let ServerError::SharedInput(shared) = &err {
                        shared.as_ref()
                    } else {
                        &err
                    };
                    if let ServerError::Memory(reason) = reported {
                        return Ok(Err(*reason));
                    }
                    Err(short_circuit_status(
                        http::StatusCode::BAD_REQUEST,
                        b"Invalid method override",
                    ))
                }
            }
        },
    }
}

/// Apply configured response security headers (`Custom` -> `BrowserDefaults` -> `CSP` -> `HSTS`)
/// by delegating directly to untouched `effect_server_web::security::Security::wrap_headers`.
fn apply_response_headers(
    cfg: &ParsedWebSecurityConfig,
    request: &Request,
    response: &mut http::Response<Body>,
    nonce: Option<&ResponseNonce>,
) -> Result<(), WebError> {
    let secure = cfg.security.hsts.is_some()
        && (request.uri().scheme_str() == Some("https")
            || request.with_extensions(|ext| {
                ext.get::<ForwardedTransport>()
                    .is_some_and(|t| t.scheme.as_ref() == Some(&http::uri::Scheme::HTTPS))
            }));
    let headers = response.headers_mut();
    let prior_csp = if cfg.csp_report_only && cfg.security.csp.is_some() {
        headers.get(http::header::CONTENT_SECURITY_POLICY).cloned()
    } else {
        None
    };

    cfg.security.wrap_headers(headers, nonce, secure)?;

    if cfg.csp_report_only
        && cfg.security.csp.is_some()
        && let Some(rendered_csp) = headers.remove(http::header::CONTENT_SECURITY_POLICY)
    {
        headers
            .try_insert(CSP_REPORT_ONLY_HEADER, rendered_csp)
            .map_err(|_| WebError::Memory(MemoryError::CollectionReservationFailed))?;
        if let Some(prev) = prior_csp {
            headers
                .try_insert(http::header::CONTENT_SECURITY_POLICY, prev)
                .map_err(|_| WebError::Memory(MemoryError::CollectionReservationFailed))?;
        }
    }

    Ok(())
}

fn prime_security_headers(
    security: &Security<AsgiBridgeError, AsgiBridgeEnv>,
) -> Result<(), AsgiBridgeError> {
    // Prime `Csp`'s built-in `OnceLock<HeaderValue>` static cache and validate HSTS upfront.
    if let Some(csp) = security.csp.as_ref().filter(|c| !c.needs_nonce()) {
        let _ = csp
            .header(None)
            .map_err(|_| AsgiBridgeError::Configuration("invalid static CSP"))?;
    }
    if let Some(hsts) = security.hsts {
        let _ = hsts
            .header()
            .map_err(|_| AsgiBridgeError::Configuration("invalid HSTS policy"))?;
    }
    Ok(())
}

fn install_native_layers(
    cfg: &Arc<ParsedWebSecurityConfig>,
    srv: Server<AsgiBridgeError, AsgiBridgeEnv>,
) -> Server<AsgiBridgeError, AsgiBridgeEnv> {
    let security = &cfg.security;
    if security.static_files.is_none()
        && security.compression.is_none()
        && security.cors.is_none()
        && security.body_limit.is_none()
    {
        return srv;
    }
    let native_cfg = Arc::clone(cfg);
    server! {
        source: srv,
        configure_builder(move |mut router| {
            let sec = &native_cfg.security;
            if let Some(assets) = &sec.static_files {
                router = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    router.nest_service(&assets.prefix, assets.native())
                }))
                .map_err(|_| {
                    ServerError::Configuration(
                        "native static asset registration conflict".into(),
                    )
                })?;
            }
            if let Some(compression) = &sec.compression {
                router = router.layer(compression.clone());
            }
            if let Some(cors) = &sec.cors {
                router = router.layer(cors.native());
            }
            if let Some(limit) = sec.body_limit {
                router = router
                    .layer(tower_http::limit::RequestBodyLimitLayer::new(limit.bytes()));
            }
            Ok(router)
        }),
    }
}

fn install_routing_hook(
    cfg: &Arc<ParsedWebSecurityConfig>,
    srv: Server<AsgiBridgeError, AsgiBridgeEnv>,
) -> Server<AsgiBridgeError, AsgiBridgeEnv> {
    let security = &cfg.security;
    if security.forwarded_from.is_none()
        && security.nonce.is_none()
        && security.method_override.is_none()
    {
        return srv;
    }
    let routing_cfg = Arc::clone(cfg);
    let needs_updated_head =
        security.method_override.is_some() && security.forwarded_from.is_some();
    srv.before_routing_checked(needs_updated_head, move |routing, request, updated, _| {
        let sec = &routing_cfg.security;
        let initial = RoutingStageState {
            routing,
            request,
            updated,
        };
        let mut pipeline = if let Some(forwarding) = sec.forwarded_from.clone() {
            forwarding_routing_stage(forwarding, initial)
        } else {
            effect_from_result! {
                once;
                result: Ok(Ok(initial)),
            }
        };
        if let Some(nonce_factory) = sec.nonce.clone() {
            pipeline = effect! {
                bind;
                program: pipeline,
                body: move |state_res| match state_res {
                    Ok(state) => nonce_routing_stage(&nonce_factory, state),
                    Err(mem_err) => effect_from_result! {
                        once;
                        result: Ok(Err(mem_err)),
                    },
                },
            };
        }
        if let Some(override_policy) = sec.method_override.clone() {
            effect! {
                bind;
                program: pipeline,
                body: move |state_res| match state_res {
                    Ok(state) => method_override_routing_stage(override_policy.clone(), state),
                    Err(mem_err) => effect_from_result! {
                        once;
                        result: Ok(Err(mem_err)),
                    },
                },
            }
        } else {
            effect_map! {
                program: pipeline,
                map: |state_res| state_res.map(|state| state.routing),
            }
        }
    })
}

fn install_response_hook(
    cfg: &Arc<ParsedWebSecurityConfig>,
    srv: Server<AsgiBridgeError, AsgiBridgeEnv>,
) -> Server<AsgiBridgeError, AsgiBridgeEnv> {
    let security = &cfg.security;
    if security.headers.is_empty()
        && security.browser_defaults.is_none()
        && security.csp.is_none()
        && security.hsts.is_none()
    {
        return srv;
    }
    let resp_cfg = Arc::clone(cfg);
    server! {
        source: srv,
        after_response(move |request, mut response| {
            let cfg = Arc::clone(&resp_cfg);
            effect_try_sync! {
                once;
                body: move || {
                    let existing_nonce = request.with_extensions(|ext| {
                        ext.get::<ResponseNonce>().cloned()
                    });
                    let nonce = if existing_nonce.is_some() {
                        existing_nonce
                    } else if cfg.security.nonce.is_some()
                        && cfg.security.csp.as_ref().is_some_and(Csp::needs_nonce)
                    {
                        let fresh = generate_crypto_nonce()?;
                        request.insert_extension(fresh.clone());
                        Some(fresh)
                    } else {
                        None
                    };
                    apply_response_headers(&cfg, &request, &mut response, nonce.as_ref())?;
                    Ok(response)
                },
                on_error: |err: WebError| match err {
                    WebError::Memory(m) => AsgiBridgeError::Server(ServerError::Memory(m)),
                    WebError::Configuration(_)
                    | WebError::Metadata(_)
                    | WebError::Localization(_)
                    | WebError::Rejected(_)
                    | WebError::Availability(_)
                    | WebError::ResponseLimit { .. } => {
                        AsgiBridgeError::Bridge("web response header policy failure")
                    }
                },
            }
        }),
    }
}

/// ASGI extension hook installing native `crates/effect_server_web` transport security.
///
/// Wires Tower layers, pre-routing forwarding/nonce/method-override stages, and universal
/// `after_response` security header enforcement onto `mpkgs/asgi`.
pub struct WebAsgiHook {
    config: Arc<ParsedWebSecurityConfig>,
}

impl WebAsgiHook {
    /// Wrap a validated `ParsedWebSecurityConfig` into an installable `AsgiExtensionHook`.
    #[must_use]
    pub fn new(config: ParsedWebSecurityConfig) -> Self {
        Self {
            config: Arc::new(config),
        }
    }
}

impl AsgiExtensionHook for WebAsgiHook {
    fn apply_to_server(
        &self,
        srv: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
        prime_security_headers(&self.config.security)?;
        let srv = install_native_layers(&self.config, srv);
        let srv = install_routing_hook(&self.config, srv);
        Ok(install_response_hook(&self.config, srv))
    }

    fn project_scope_extensions(&self, request: &Request, out: &mut Vec<OwnedExtensionEntry>) {
        if let Some(data) =
            request.with_extensions(|ext| ext.get::<EncodedForwarded>().map(|e| e.0.clone()))
        {
            out.push(OwnedExtensionEntry {
                extension_id: EXT_WEB_FORWARDED,
                data,
                opaque_handle: core::ptr::null_mut(),
            });
        }
        if let Some(nonce) = request.with_extensions(|ext| ext.get::<ResponseNonce>().cloned()) {
            out.push(OwnedExtensionEntry {
                extension_id: EXT_WEB_NONCE,
                data: Bytes::from_owner(NonceBytesOwner(nonce)),
                opaque_handle: core::ptr::null_mut(),
            });
        }
    }
}

/// Ensure `extensions` has a properly sized noop `OtelBackend` inside `web.host_ext`,
/// delegating directly to `asgi_server::extension_hooks::build_fallback_otel_env`.
///
/// Preserves any already-installed `OtelBackend` untouched.
///
/// # Errors
/// Propagates `effect::memory::MemoryError` if `web.host_ext` cannot admit the fallback frames.
#[cfg(feature = "otel")]
pub fn ensure_otel_backend(
    memory: &PreparedMemory<'static>,
    extensions: &mut asgi_server::extension_hooks::AsgiExtensionList,
) -> Result<(), MemoryError> {
    if extensions.otel_backend().is_some() {
        return Ok(());
    }
    let (backend, tracer) = asgi_server::extension_hooks::build_fallback_otel_env(
        memory,
        crate::memory::REGION_WEB_HOST_EXT,
    )?;
    extensions.set_otel_backend(backend, tracer);
    Ok(())
}
