//! Layer-1 web security, CSP nonces, Vite manifest + static `FileRange` / `ETag` serving,
//! request-pinned `i18n` localization (`PinnedCatalog` semantics), and Prometheus export.
//!
//! All response payload buffers produced here are charged strictly to [`REGION_WEB`].
//! Validation delegates directly to `crates/effect_server_web` (`Csp`, `ResponseNonce`,
//! `CorsOrigin`, `HstsPolicy`, `CultureId`) and `crates/effect_html` (`HtmlSink`).

use crate::abi::{MandrillStatus, MandrillWebSecurityConfig};
use crate::memory::REGION_WEB;
use core::num::NonZeroU64;
use effect::effect_drop_guard;
use effect::memory::{Buffer, Bytes, Memory, MemoryError};
use effect_html::error::HtmlError;
use effect_html::sink::HtmlSink;
use effect_server_web::csp::{Csp, CspDirective, CspSource, CspSources, ResponseNonce};
use effect_server_web::localization::CultureId;
use effect_server_web::security::{CorsOrigin, HstsPolicy};
use effect_server_web::{WebError, csp};
use http::{StatusCode, Uri};
use prometheus::{Encoder, IntCounter, IntGauge, Registry, TextEncoder};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use uuid::Uuid;

/// Feature flag bit 0: enable per-request `CSP` nonce generation and header injection.
pub const WEB_FLAG_CSP_NONCE: u32 = 1 << 0;
/// Feature flag bit 1: enable `Strict-Transport-Security` (`HSTS`).
pub const WEB_FLAG_HSTS: u32 = 1 << 1;
/// Feature flag bit 2: enable response compression (`zstd`).
pub const WEB_FLAG_COMPRESSION: u32 = 1 << 2;
/// Feature flag bit 3: enable `CORS` response headers.
pub const WEB_FLAG_CORS: u32 = 1 << 3;
/// Feature flag bit 4: enable `ETag` / `If-None-Match` conditional preconditions.
pub const WEB_FLAG_ETAG: u32 = 1 << 4;
/// Feature flag bit 5: enable finite output caching.
pub const WEB_FLAG_OUTPUT_CACHE: u32 = 1 << 5;

/// Mask of all recognized [`MandrillWebSecurityConfig::feature_flags`] bits.
const WEB_KNOWN_FLAGS: u32 = WEB_FLAG_CSP_NONCE
    | WEB_FLAG_HSTS
    | WEB_FLAG_COMPRESSION
    | WEB_FLAG_CORS
    | WEB_FLAG_ETAG
    | WEB_FLAG_OUTPUT_CACHE;

/// Standardized `X-Content-Type-Options` value (Fetch / `effect_server_web::security::BrowserDefaults`).
const CONTENT_TYPE_OPTIONS_NOSNIFF: &str = "nosniff";
/// Standardized W3C `Referrer-Policy` default emitted when browser security headers are configured.
const REFERRER_POLICY_STRICT: &str = "strict-origin-when-cross-origin";
/// Number of raw cryptographic digest bytes encoded into [`ResponseNonce::HEX_NONCE_BYTES`].
const NONCE_RAW_BYTES: usize = ResponseNonce::HEX_NONCE_BYTES / 2;
/// Maximum `Accept-Language` RFC 9110 `qvalue` scaled by `1000` (`1.000`).
const QVALUE_SCALE: u16 = 1000;

/// Extension-to-MIME table consulted case-insensitively for static asset responses.
const MIME_TABLE: &[(&str, &str)] = &[
    ("css", "text/css; charset=utf-8"),
    ("js", "application/javascript; charset=utf-8"),
    ("mjs", "application/javascript; charset=utf-8"),
    ("json", "application/json; charset=utf-8"),
    ("map", "application/json; charset=utf-8"),
    ("svg", "image/svg+xml"),
    ("png", "image/png"),
    ("jpg", "image/jpeg"),
    ("jpeg", "image/jpeg"),
    ("webp", "image/webp"),
    ("woff2", "font/woff2"),
    ("woff", "font/woff"),
    ("ico", "image/x-icon"),
    ("txt", "text/plain; charset=utf-8"),
    ("html", "text/html; charset=utf-8"),
    ("wasm", "application/wasm"),
];

/// Map a regional [`MemoryError`] into a stable [`MandrillStatus`].
#[must_use]
const fn map_memory_error(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. }
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::CapacityExceeded { .. } => MandrillStatus::MemoryUnderbudget,
        MemoryError::NoSlot | MemoryError::OwnerLimit => MandrillStatus::NoSlot,
        MemoryError::Closed => MandrillStatus::Closed,
        MemoryError::UnknownRegion(_) => MandrillStatus::SubsystemDisabled,
        MemoryError::ArithmeticOverflow
        | MemoryError::CollectionReservationFailed
        | MemoryError::Busy
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::InvalidRange
        | MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::InvalidLayout
        | MemoryError::DuplicateRegion(_)
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly => MandrillStatus::InternalDefect,
    }
}

/// Map an `effect_html` [`HtmlError`] into a stable [`MandrillStatus`].
#[must_use]
const fn map_html_error(err: HtmlError) -> MandrillStatus {
    match err {
        HtmlError::Memory(mem) => map_memory_error(mem),
        HtmlError::BudgetExceeded { .. } => MandrillStatus::MemoryUnderbudget,
        HtmlError::InvalidTagName
        | HtmlError::InvalidAttributeName
        | HtmlError::UnsafeUrl
        | HtmlError::RawTextBreakout
        | HtmlError::ScriptJson { .. }
        | HtmlError::CommentBreakout
        | HtmlError::NullByte
        | HtmlError::StreamOutletCount { .. }
        | HtmlError::InvalidSseField
        | HtmlError::Format
        | HtmlError::Localization
        | HtmlError::BoundaryFinalizationFailed => MandrillStatus::ProtocolError,
    }
}

/// Encode a single 4-bit nibble (`0..16`) into a lowercase ASCII hexadecimal digit.
#[must_use]
const fn hex_digit(nibble: u8) -> u8 {
    if nibble < 10 {
        b'0' + nibble
    } else {
        b'a' + (nibble - 10)
    }
}

/// Compute a strong RFC 9110 quoted `SHA-256` `ETag` (`"<64 lowercase hex>"`) over `bytes`.
#[must_use]
pub fn compute_strong_etag(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    let digest = hasher.finalize();
    let mut out = String::with_capacity(digest.len() * 2 + 2);
    out.push('"');
    let digest_bytes: &[u8] = digest.as_ref();
    for &byte in digest_bytes {
        out.push(char::from(hex_digit(byte >> 4)));
        out.push(char::from(hex_digit(byte & 0x0F)));
    }
    out.push('"');
    out
}

/// Strip an optional RFC 9110 weak validator prefix (`W/`) for weak `ETag` comparison.
#[must_use]
fn strip_weak_etag_prefix(tag: &str) -> &str {
    let trimmed = tag.trim();
    trimmed.strip_prefix("W/").unwrap_or(trimmed)
}

/// Evaluate RFC 9110 §13.1.2 `If-None-Match` (weak comparison) against `etag`.
#[must_use]
pub fn if_none_match_matches(header_value: &str, etag: &str) -> bool {
    let trimmed = header_value.trim();
    if trimmed.is_empty() {
        return false;
    }
    if trimmed == "*" {
        return true;
    }
    let target = strip_weak_etag_prefix(etag);
    let bytes = trimmed.as_bytes();
    let mut in_quotes = false;
    let mut start = 0_usize;
    for (idx, &byte) in bytes.iter().enumerate() {
        if byte == b'"' {
            in_quotes = !in_quotes;
        } else if byte == b',' && !in_quotes {
            if let Some(candidate) = trimmed.get(start..idx)
                && strip_weak_etag_prefix(candidate) == target
            {
                return true;
            }
            start = idx + 1;
        }
    }
    if in_quotes {
        return false;
    }
    trimmed
        .get(start..)
        .is_some_and(|candidate| strip_weak_etag_prefix(candidate) == target)
}

/// Parse a `CSP` directive name into a typed [`CspDirective`].
fn parse_csp_directive_name(name: &str) -> Result<CspDirective, MandrillStatus> {
    match name {
        "default-src" => Ok(CspDirective::DefaultSrc),
        "script-src" => Ok(CspDirective::ScriptSrc),
        "style-src" => Ok(CspDirective::StyleSrc),
        "img-src" => Ok(CspDirective::ImgSrc),
        "font-src" => Ok(CspDirective::FontSrc),
        "connect-src" => Ok(CspDirective::ConnectSrc),
        "media-src" => Ok(CspDirective::MediaSrc),
        "object-src" => Ok(CspDirective::ObjectSrc),
        "frame-src" => Ok(CspDirective::FrameSrc),
        "worker-src" => Ok(CspDirective::WorkerSrc),
        "frame-ancestors" => Ok(CspDirective::FrameAncestors),
        "base-uri" => Ok(CspDirective::BaseUri),
        "form-action" => Ok(CspDirective::FormAction),
        "upgrade-insecure-requests" => Ok(CspDirective::UpgradeInsecureRequests),
        "block-all-mixed-content" => Ok(CspDirective::BlockAllMixedContent),
        "sandbox" => Ok(CspDirective::Sandbox),
        "report-uri" => Ok(CspDirective::ReportUri),
        "report-to" => Ok(CspDirective::ReportTo),
        _ => Err(MandrillStatus::InvalidConfig),
    }
}

/// Parse a single `CSP` source token into a typed [`CspSource`].
fn parse_csp_source_token(token: &str) -> Result<CspSource, MandrillStatus> {
    match token {
        "'none'" => Ok(CspSource::None),
        "'self'" => Ok(CspSource::SelfOrigin),
        "'nonce'" | "'nonce-{nonce}'" | "{nonce}" => Ok(CspSource::Nonce),
        "'unsafe-inline'" => Ok(CspSource::UnsafeInline),
        "'unsafe-eval'" => Ok(CspSource::UnsafeEval),
        "'strict-dynamic'" => Ok(CspSource::StrictDynamic),
        other => CspSource::native(other).map_err(|_| MandrillStatus::InvalidConfig),
    }
}

/// Generate one `#[inline(never)]` per-arity `csp!` helper for `1..=18` directives so every
/// dynamic `Csp` construction strictly flows through `effect_server_web::csp!`.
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

/// Assemble up to all 18 distinct `CspDirective` variants into a validated `Csp` strictly via `csp!`.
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

/// Parse a semicolon-separated `CSP` policy string into a validated `effect_server_web::csp::Csp`.
fn parse_csp_policy(raw: &str) -> Result<Csp, MandrillStatus> {
    let mut entries = Vec::new();
    for segment in raw.split(';') {
        let trimmed = segment.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut tokens = trimmed.split_ascii_whitespace();
        let Some(name_raw) = tokens.next() else {
            return Err(MandrillStatus::InvalidConfig);
        };
        let directive = parse_csp_directive_name(&name_raw.to_ascii_lowercase())?;
        let mut sources = Vec::new();
        for tok in tokens {
            sources.push(parse_csp_source_token(tok)?);
        }
        let source_list = if sources.is_empty() {
            CspSources::flag()
        } else {
            CspSources::new(sources).map_err(|_| MandrillStatus::InvalidConfig)?
        };
        entries.push((directive, source_list));
    }
    build_csp(entries).map_err(|_| MandrillStatus::InvalidConfig)
}

/// Validated `CORS` origin configuration.
#[derive(Clone)]
enum ConfiguredCorsOrigin {
    /// Explicit wildcard (`*`).
    Any,
    /// Explicit origin validated strictly via [`CorsOrigin::new`].
    Explicit {
        /// Retained validated `effect_server_web` origin witness.
        _validated: CorsOrigin,
        /// Canonical `{scheme}://{authority}` header value string.
        canonical: String,
    },
}

/// Validate a `CORS` origin string via [`CorsOrigin::new`] and retain its canonical wire string.
fn parse_cors_origin(raw: &str) -> Result<ConfiguredCorsOrigin, MandrillStatus> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(MandrillStatus::InvalidConfig);
    }
    if trimmed == "*" {
        return Ok(ConfiguredCorsOrigin::Any);
    }
    let validated = CorsOrigin::new(trimmed).map_err(|_| MandrillStatus::InvalidConfig)?;
    let uri: Uri = trimmed
        .parse()
        .map_err(|_| MandrillStatus::InvalidConfig)?;
    let scheme = uri.scheme_str().ok_or(MandrillStatus::InvalidConfig)?;
    let authority = uri.authority().ok_or(MandrillStatus::InvalidConfig)?;
    Ok(ConfiguredCorsOrigin::Explicit {
        _validated: validated,
        canonical: format!("{scheme}://{authority}"),
    })
}

/// Validated Layer-1 web security policy retained inside [`WebSubsystemState`].
struct ConfiguredSecurity {
    /// Feature bitmask from [`MandrillWebSecurityConfig::feature_flags`].
    feature_flags: u32,
    /// Caller-supplied positive request body limit in bytes.
    max_body_bytes: u64,
    /// Optional validated `Content-Security-Policy`.
    csp: Option<Csp>,
    /// Optional validated `HSTS` policy.
    hsts: Option<HstsPolicy>,
    /// Optional validated `CORS` origin policy.
    cors: Option<ConfiguredCorsOrigin>,
    /// Optional validated default fallback locale culture.
    default_locale: Option<CultureId>,
}

/// Validate that a relative static asset path contains no `..`, `.`, leading/trailing `/`,
/// empty segment, backslash, or NUL byte.
#[must_use]
fn is_safe_relative_path(path: &str) -> bool {
    if path.is_empty()
        || path.starts_with('/')
        || path.ends_with('/')
        || path.contains("..")
        || path.contains('\\')
        || path.contains('\0')
    {
        return false;
    }
    path.split('/')
        .all(|segment| !segment.is_empty() && segment != ".")
}

/// Map a file extension (ASCII case-insensitively) to its HTTP MIME `Content-Type`.
#[must_use]
fn mime_for_path(path: &str) -> &'static str {
    let Some(ext) = Path::new(path).extension().and_then(OsStr::to_str) else {
        return "application/octet-stream";
    };
    MIME_TABLE
        .iter()
        .find(|(candidate, _)| ext.eq_ignore_ascii_case(candidate))
        .map_or("application/octet-stream", |(_, mime)| *mime)
}

/// Parsed Vite `manifest.json` index.
struct ViteManifest {
    /// Primary manifest keys -> relative built output file path.
    primary: BTreeMap<String, String>,
    /// Optional Vite `"name"` aliases -> relative built output file path.
    by_name: BTreeMap<String, String>,
    /// Set of hashed output asset paths (`file` and `css` entries) eligible for immutable caching.
    hashed_files: BTreeSet<String>,
}

/// Parse `<static_dir>/manifest.json` without following symlinks and validating every output path.
fn parse_vite_manifest_file(manifest_path: &Path) -> Result<ViteManifest, MandrillStatus> {
    let meta = fs::symlink_metadata(manifest_path).map_err(|err| {
        if err.kind() == io::ErrorKind::NotFound {
            MandrillStatus::NotFound
        } else {
            MandrillStatus::IoError
        }
    })?;
    let file_type = meta.file_type();
    if file_type.is_symlink() || !file_type.is_file() {
        return Err(MandrillStatus::ProtocolError);
    }
    let raw = fs::read(manifest_path).map_err(|_| MandrillStatus::IoError)?;
    let parsed: Value =
        serde_json::from_slice(&raw).map_err(|_| MandrillStatus::ProtocolError)?;
    let Some(root_obj) = parsed.as_object() else {
        return Err(MandrillStatus::ProtocolError);
    };

    let mut primary = BTreeMap::new();
    let mut by_name = BTreeMap::new();
    let mut hashed_files = BTreeSet::new();

    for (key, value) in root_obj {
        let Some(entry_obj) = value.as_object() else {
            return Err(MandrillStatus::ProtocolError);
        };
        let Some(file_str) = entry_obj.get("file").and_then(Value::as_str) else {
            return Err(MandrillStatus::ProtocolError);
        };
        if !is_safe_relative_path(file_str) {
            return Err(MandrillStatus::ProtocolError);
        }
        primary.insert(key.clone(), file_str.to_owned());
        hashed_files.insert(file_str.to_owned());

        if let Some(name_str) = entry_obj.get("name").and_then(Value::as_str)
            && !name_str.is_empty()
        {
            by_name
                .entry(name_str.to_owned())
                .or_insert_with(|| file_str.to_owned());
        }
        if let Some(css_items) = entry_obj.get("css").and_then(Value::as_array) {
            for css_item in css_items {
                let Some(css_file) = css_item.as_str() else {
                    return Err(MandrillStatus::ProtocolError);
                };
                if !is_safe_relative_path(css_file) {
                    return Err(MandrillStatus::ProtocolError);
                }
                hashed_files.insert(css_file.to_owned());
            }
        }
    }

    Ok(ViteManifest {
        primary,
        by_name,
        hashed_files,
    })
}

/// Outcome of evaluating an HTTP `Range` header against a file of length `total_size`.
enum ByteRangeDecision {
    /// Serve the entire file (`200 OK`).
    Full,
    /// Serve inclusive byte slice `[start..=end]` (`206 Partial Content`).
    Partial { start: u64, end_inclusive: u64 },
    /// Range cannot be satisfied (`416 Range Not Satisfiable`).
    Unsatisfiable,
}

/// Parse an RFC 9110 §14.1.2 single `bytes=...` range specification.
#[must_use]
fn parse_single_byte_range(range_header: &str, total_size: u64) -> ByteRangeDecision {
    let trimmed = range_header.trim();
    let Some(spec) = trimmed.strip_prefix("bytes=") else {
        return ByteRangeDecision::Full;
    };
    let spec = spec.trim();
    if spec.is_empty() || spec.contains(',') {
        return ByteRangeDecision::Full;
    }
    let Some((start_raw, end_raw)) = spec.split_once('-') else {
        return ByteRangeDecision::Full;
    };
    let start_str = start_raw.trim();
    let end_str = end_raw.trim();

    if total_size == 0 {
        return ByteRangeDecision::Unsatisfiable;
    }

    if start_str.is_empty() {
        let Ok(suffix_len) = end_str.parse::<u64>() else {
            return ByteRangeDecision::Full;
        };
        if suffix_len == 0 {
            return ByteRangeDecision::Unsatisfiable;
        }
        let start = total_size.saturating_sub(suffix_len);
        return ByteRangeDecision::Partial {
            start,
            end_inclusive: total_size - 1,
        };
    }

    let Ok(start) = start_str.parse::<u64>() else {
        return ByteRangeDecision::Full;
    };
    if start >= total_size {
        return ByteRangeDecision::Unsatisfiable;
    }

    if end_str.is_empty() {
        return ByteRangeDecision::Partial {
            start,
            end_inclusive: total_size - 1,
        };
    }

    let Ok(raw_end) = end_str.parse::<u64>() else {
        return ByteRangeDecision::Full;
    };
    if raw_end < start {
        return ByteRangeDecision::Unsatisfiable;
    }
    // RFC 9110 §14.1.2: last-pos >= total_size selects up to total_size - 1.
    let end_inclusive = raw_end.min(total_size - 1);
    ByteRangeDecision::Partial {
        start,
        end_inclusive,
    }
}

/// Resolved static asset response payload backed strictly by [`REGION_WEB`].
pub struct StaticFileResult {
    /// HTTP status code (`200`, `206`, `304`, or `416`).
    pub(crate) status_code: u16,
    /// HTTP `Content-Type` media string.
    pub(crate) content_type: &'static str,
    /// Strong quoted `SHA-256` `ETag`.
    pub(crate) etag: String,
    /// Total uncompressed file size in bytes.
    pub(crate) total_size: u64,
    /// Optional `Content-Range` header value (`206` or `416`).
    pub(crate) content_range: Option<String>,
    /// Whether this asset is a hashed Vite build artifact eligible for `immutable` caching.
    pub(crate) is_immutable: bool,
    /// Regional response payload bytes inside [`REGION_WEB`] (`None` for `304`/`416`/empty).
    pub(crate) body: Option<Buffer<'static>>,
}

impl StaticFileResult {
    /// Format standard RFC 9110 response headers (`content-type`, `etag`, `cache-control`,
    /// optional `content-range`) as newline-delimited `name: value\n` lines.
    #[must_use]
    pub(crate) fn format_response_headers(&self) -> String {
        let cache_control = if self.is_immutable {
            "public, max-age=31536000, immutable"
        } else {
            "no-cache"
        };
        let mut out = format!(
            "content-type: {}\netag: {}\ncache-control: {}\n",
            self.content_type, self.etag, cache_control
        );
        if let Some(ref range) = self.content_range {
            out.push_str("content-range: ");
            out.push_str(range);
            out.push('\n');
        }
        out
    }

    /// Binary-pack RFC 9110 static file response headers (`Content-Type`, `Cache-Control`,
    /// `Accept-Ranges`, `ETag` if present, `Content-Range` if present) as
    /// `[count:u32_le]([klen:u32_le][k][vlen:u32_le][v])...`.
    pub(crate) fn pack_response_headers(
        &self,
        max_age_secs: u32,
        immutable_override: bool,
    ) -> Result<Vec<u8>, MandrillStatus> {
        let eff_immutable = immutable_override || self.is_immutable;
        let cache_control = if eff_immutable {
            if max_age_secs > 0 {
                format!("public, max-age={max_age_secs}, immutable")
            } else {
                "public, max-age=31536000, immutable".to_owned()
            }
        } else if max_age_secs > 0 {
            format!("public, max-age={max_age_secs}")
        } else {
            "no-cache".to_owned()
        };
        let mut pairs: Vec<(&str, &str)> = Vec::with_capacity(5);
        pairs.push(("Content-Type", self.content_type));
        pairs.push(("Cache-Control", cache_control.as_str()));
        pairs.push(("Accept-Ranges", "bytes"));
        if !self.etag.is_empty() {
            pairs.push(("ETag", self.etag.as_str()));
        }
        if let Some(ref range) = self.content_range {
            pairs.push(("Content-Range", range.as_str()));
        }
        crate::http::pack_header_pairs(pairs.iter().copied(), pairs.len())
    }
}

/// Validated template segment for `i18n` message formatting.
#[derive(Clone, Debug, PartialEq, Eq)]
enum TemplatePart {
    /// Literal UTF-8 text (with `{{`/`}}` escapes resolved).
    Literal(String),
    /// Named placeholder `{field}` restricted to `[A-Za-z0-9_]+`.
    Field(String),
}

/// Parsed, validated localization message template.
#[derive(Clone, Debug)]
struct ParsedTemplate {
    parts: Vec<TemplatePart>,
}

/// Parse and validate a message template (`{{`, `}}`, `{field_name}`), rejecting unmatched braces,
/// empty placeholders, invalid field characters, and interior NUL bytes.
fn parse_template(source: &str) -> Result<ParsedTemplate, MandrillStatus> {
    if source.as_bytes().contains(&0) {
        return Err(MandrillStatus::ProtocolError);
    }
    let mut parts = Vec::new();
    let mut literal = String::new();
    let mut offset = 0_usize;

    while let Some(remainder) = source.get(offset..) {
        let Some(rel) = remainder.find(['{', '}']) else {
            literal.push_str(remainder);
            break;
        };
        let brace_pos = offset
            .checked_add(rel)
            .ok_or(MandrillStatus::ProtocolError)?;
        if let Some(prefix) = source.get(offset..brace_pos) {
            literal.push_str(prefix);
        }
        let Some(tail) = source.get(brace_pos..) else {
            return Err(MandrillStatus::ProtocolError);
        };
        if tail.starts_with("{{") {
            literal.push('{');
            offset = brace_pos
                .checked_add(2)
                .ok_or(MandrillStatus::ProtocolError)?;
        } else if tail.starts_with("}}") {
            literal.push('}');
            offset = brace_pos
                .checked_add(2)
                .ok_or(MandrillStatus::ProtocolError)?;
        } else if let Some(after_open) = tail.strip_prefix('{') {
            let Some((field, _)) = after_open.split_once('}') else {
                return Err(MandrillStatus::ProtocolError);
            };
            if field.is_empty()
                || !field
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_')
            {
                return Err(MandrillStatus::ProtocolError);
            }
            if !literal.is_empty() {
                parts.push(TemplatePart::Literal(std::mem::take(&mut literal)));
            }
            parts.push(TemplatePart::Field(field.to_owned()));
            offset = brace_pos
                .checked_add(1)
                .and_then(|v| v.checked_add(field.len()))
                .and_then(|v| v.checked_add(1))
                .ok_or(MandrillStatus::ProtocolError)?;
        } else {
            return Err(MandrillStatus::ProtocolError);
        }
    }

    if !literal.is_empty() {
        parts.push(TemplatePart::Literal(literal));
    }
    Ok(ParsedTemplate { parts })
}

/// Parse an RFC 9110 `qvalue` (`0`, `1`, `0.xxx`, `1.000`) into scaled integer `0..=1000`.
#[must_use]
fn parse_qvalue(raw: &str) -> Option<u16> {
    let trimmed = raw.trim();
    if trimmed == "1" || trimmed == "1.0" || trimmed == "1.00" || trimmed == "1.000" {
        return Some(QVALUE_SCALE);
    }
    if trimmed == "0" {
        return Some(0);
    }
    let frac = trimmed.strip_prefix("0.")?;
    if frac.is_empty() || frac.len() > 3 || !frac.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let mut val = 0_u16;
    let mut factor = 100_u16;
    for byte in frac.bytes() {
        let digit = u16::from(byte - b'0');
        val = val.saturating_add(digit.saturating_mul(factor));
        factor /= 10;
    }
    Some(val)
}

/// Parse an HTTP `Accept-Language` header into lowercase language ranges ordered by descending weight.
#[must_use]
fn parse_accept_language(header: &str) -> Vec<(String, u16)> {
    let mut parsed: Vec<(String, u16, usize)> = Vec::new();
    for (idx, item) in header.split(',').enumerate() {
        let mut segments = item.split(';');
        let Some(tag_raw) = segments.next().map(str::trim) else {
            continue;
        };
        if tag_raw.is_empty() || tag_raw == "*" {
            continue;
        }
        let mut weight = QVALUE_SCALE;
        let mut valid = true;
        for param in segments {
            let trimmed = param.trim();
            if let Some(q_raw) = trimmed
                .strip_prefix("q=")
                .or_else(|| trimmed.strip_prefix("Q="))
            {
                if let Some(parsed_q) = parse_qvalue(q_raw) {
                    weight = parsed_q;
                } else {
                    valid = false;
                    break;
                }
            }
        }
        if valid && weight > 0 {
            parsed.push((tag_raw.to_ascii_lowercase(), weight, idx));
        }
    }
    parsed.sort_by(|left, right| right.1.cmp(&left.1).then_with(|| left.2.cmp(&right.2)));
    parsed.into_iter().map(|(tag, q, _)| (tag, q)).collect()
}

/// Validate and canonicalize a BCP-47 / RFC 5646 locale tag (`CultureId`):
/// primary language lowercase, 4-letter script Titlecase, 2-letter or 3-digit region UPPERCASE.
pub fn canonicalize_locale(raw: &str) -> Result<String, MandrillStatus> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    let hyphenated = trimmed.replace('_', "-");
    let culture = CultureId::new(&hyphenated).map_err(|_| MandrillStatus::InvalidArg)?;
    let mut out = String::with_capacity(culture.as_str().len());
    let mut in_ext_or_private = false;
    let mut seen_script = false;
    let mut seen_region = false;
    for (idx, subtag) in culture.as_str().split('-').enumerate() {
        if idx > 0 {
            out.push('-');
        }
        if idx == 0 {
            out.push_str(subtag);
            if subtag.len() == 1 {
                in_ext_or_private = true;
            }
        } else if in_ext_or_private {
            out.push_str(subtag);
        } else if subtag.len() == 1 {
            in_ext_or_private = true;
            out.push_str(subtag);
        } else if !seen_script
            && !seen_region
            && subtag.len() == 4
            && subtag.bytes().all(|b| b.is_ascii_alphabetic())
        {
            seen_script = true;
            let mut bytes = subtag.bytes();
            if let Some(first) = bytes.next() {
                out.push(char::from(first.to_ascii_uppercase()));
            }
            for b in bytes {
                out.push(char::from(b));
            }
        } else if !seen_region
            && ((subtag.len() == 2 && subtag.bytes().all(|b| b.is_ascii_alphabetic()))
                || (subtag.len() == 3 && subtag.bytes().all(|b| b.is_ascii_digit())))
        {
            seen_region = true;
            for b in subtag.bytes() {
                out.push(char::from(b.to_ascii_uppercase()));
            }
        } else {
            out.push_str(subtag);
        }
    }
    Ok(out)
}

/// Extract the validated lowercase primary language subtag from a BCP-47 locale tag
/// (e.g., `"fr-CA"` -> `"fr"`, `"zh-Hant-TW"` -> `"zh"`).
pub fn culture_primary_subtag(raw: &str) -> Result<String, MandrillStatus> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    let hyphenated = trimmed.replace('_', "-");
    let culture = CultureId::new(&hyphenated).map_err(|_| MandrillStatus::InvalidArg)?;
    let primary = culture
        .as_str()
        .split('-')
        .next()
        .unwrap_or(culture.as_str());
    Ok(primary.to_owned())
}

/// Negotiate the winning canonical locale from an RFC 9110 `Accept-Language` header (honoring
/// descending `q=` quality weights) against caller-supplied `(candidate_tag, canonical_locale)`
/// pairs, matching exact tag first then primary subtag, and falling back to `default_locale`.
#[must_use]
pub fn negotiate_locale(
    accept_header: &str,
    supported_pairs: &[(&str, &str)],
    default_locale: &str,
) -> String {
    let normalized_supported: Vec<(String, &str)> = supported_pairs
        .iter()
        .map(|&(cand, target)| (cand.trim().replace('_', "-").to_ascii_lowercase(), target))
        .collect();

    for (raw_candidate, _q) in parse_accept_language(accept_header) {
        let candidate = raw_candidate.replace('_', "-");
        if CultureId::new(&candidate).is_err() {
            continue;
        }
        if normalized_supported.is_empty() {
            if let Ok(canon) = canonicalize_locale(&candidate) {
                return canon;
            }
            return candidate;
        }
        // 1. Exact candidate match.
        if let Some((_, target)) = normalized_supported
            .iter()
            .find(|(cand_key, _)| *cand_key == candidate)
        {
            return (*target).to_owned();
        }
        // 2. Primary subtag exact match (e.g. `("fr", "fr-FR")` for `"fr-CA"`).
        let primary = candidate.split('-').next().unwrap_or(&candidate);
        if let Some((_, target)) = normalized_supported
            .iter()
            .find(|(cand_key, _)| *cand_key == primary)
        {
            return (*target).to_owned();
        }
        // 3. Primary subtag prefix match (e.g. `("fr-FR", "fr-FR")` for `"fr-CA"` or `"fr"`).
        if let Some((_, target)) = normalized_supported
            .iter()
            .find(|(cand_key, _)| cand_key.split('-').next() == Some(primary))
        {
            return (*target).to_owned();
        }
    }

    default_locale.to_owned()
}

/// Immutable published `i18n` catalog generation retained for request-pinned lookups.
struct CatalogGeneration {
    /// Monotonically increasing positive generation ID.
    id: u64,
    /// Fallback culture used when no requested locale matches.
    default_culture: CultureId,
    /// Caller-registered BCP-47 tag casing per canonical [`CultureId`].
    display_tags: BTreeMap<CultureId, String>,
    /// Validated per-culture message templates.
    entries: BTreeMap<CultureId, BTreeMap<String, ParsedTemplate>>,
}

impl CatalogGeneration {
    /// Return the registered BCP-47 tag casing for `id` (or canonical lowercase fallback).
    fn display_tag<'a>(&'a self, id: &'a CultureId) -> &'a str {
        self.display_tags.get(id).map_or_else(|| id.as_str(), String::as_str)
    }
    /// Select the best matching culture for `candidate` (exact match first, then primary subtag).
    fn match_culture(&self, candidate: &str) -> Option<&CultureId> {
        let normalized = CultureId::new(candidate).ok()?;
        if let Some((exact, _)) = self.entries.get_key_value(&normalized) {
            return Some(exact);
        }
        let primary = normalized
            .as_str()
            .split('-')
            .next()
            .unwrap_or(normalized.as_str());
        if let Ok(primary_id) = CultureId::new(primary)
            && let Some((exact_primary, _)) = self.entries.get_key_value(&primary_id)
        {
            return Some(exact_primary);
        }
        self.entries.keys().find(|supported| {
            supported
                .as_str()
                .split('-')
                .next()
                .is_some_and(|p| p == primary)
        })
    }

    /// Resolve a message template for `(culture, key)`, falling back via primary subtag and default culture.
    fn lookup_template(&self, culture: &CultureId, key: &str) -> Option<&ParsedTemplate> {
        if let Some(tpl) = self.entries.get(culture).and_then(|map| map.get(key)) {
            return Some(tpl);
        }
        if let Some(primary) = culture.as_str().split('-').next()
            && let Ok(primary_id) = CultureId::new(primary)
            && let Some(tpl) = self.entries.get(&primary_id).and_then(|map| map.get(key))
        {
            return Some(tpl);
        }
        self.entries
            .get(&self.default_culture)
            .and_then(|map| map.get(key))
    }
}

/// Mutable state guarded inside [`WebSubsystemState`].
struct WebSubsystemInner {
    security: Option<ConfiguredSecurity>,
    static_root: Option<PathBuf>,
    vite_manifest: Option<ViteManifest>,
    published_raw_catalog: BTreeMap<CultureId, BTreeMap<String, String>>,
    staged_catalog: BTreeMap<CultureId, BTreeMap<String, String>>,
    published_display_tags: BTreeMap<CultureId, String>,
    staged_display_tags: BTreeMap<CultureId, String>,
    first_staged_locale: Option<CultureId>,
    next_generation_id: u64,
    active_generation_id: Option<u64>,
    generations: BTreeMap<u64, Arc<CatalogGeneration>>,
    custom_counters: BTreeMap<String, IntCounter>,
}

/// Layer-1 web subsystem state funded by [`REGION_WEB`].
///
/// Owns validated security/CSP/HSTS/CORS configuration, Vite manifest + path-safe static
/// file range/ETag serving, immutable request-pinned `i18n` catalog generations, and a
/// dedicated `prometheus::Registry`.
pub struct WebSubsystemState {
    /// Cloned sealed root `Memory` handle used strictly with [`REGION_WEB`].
    memory: Memory<'static>,
    /// Synchronized policy, manifest, and catalog generation store.
    inner: Mutex<WebSubsystemInner>,
    /// Dedicated non-global `Prometheus` metrics registry.
    prometheus_registry: Registry,
    /// Monotonic counter mixed alongside OS CSPRNG entropy into per-request `CSP` nonces.
    nonce_counter: AtomicU64,
    /// Total inbound HTTP requests observed.
    http_requests_total: IntCounter,
    /// Currently in-flight HTTP requests.
    http_active_requests: IntGauge,
    /// Total HTTP responses committed or finished.
    http_responses_total: IntCounter,
}

impl WebSubsystemState {
    /// Create a new [`WebSubsystemState`] backed by [`REGION_WEB`] with a dedicated `Prometheus` registry.
    pub(crate) fn new(memory: Memory<'static>) -> Result<Self, MandrillStatus> {
        let prometheus_registry = Registry::new();
        let http_requests_total = IntCounter::new(
            "mandrill_http_requests_total",
            "Total HTTP requests admitted by mandrill_runtime",
        )
        .map_err(|_| MandrillStatus::InternalDefect)?;
        let http_active_requests = IntGauge::new(
            "mandrill_http_active_requests",
            "Currently in-flight HTTP requests in mandrill_runtime",
        )
        .map_err(|_| MandrillStatus::InternalDefect)?;
        let http_responses_total = IntCounter::new(
            "mandrill_http_responses_total",
            "Total HTTP responses completed by mandrill_runtime",
        )
        .map_err(|_| MandrillStatus::InternalDefect)?;

        prometheus_registry
            .register(Box::new(http_requests_total.clone()))
            .map_err(|_| MandrillStatus::InternalDefect)?;
        prometheus_registry
            .register(Box::new(http_active_requests.clone()))
            .map_err(|_| MandrillStatus::InternalDefect)?;
        prometheus_registry
            .register(Box::new(http_responses_total.clone()))
            .map_err(|_| MandrillStatus::InternalDefect)?;

        Ok(Self {
            memory,
            inner: Mutex::new(WebSubsystemInner {
                security: None,
                static_root: None,
                vite_manifest: None,
                published_raw_catalog: BTreeMap::new(),
                staged_catalog: BTreeMap::new(),
                published_display_tags: BTreeMap::new(),
                staged_display_tags: BTreeMap::new(),
                first_staged_locale: None,
                next_generation_id: 1,
                active_generation_id: None,
                generations: BTreeMap::new(),
                custom_counters: BTreeMap::new(),
            }),
            prometheus_registry,
            nonce_counter: AtomicU64::new(1),
            http_requests_total,
            http_active_requests,
            http_responses_total,
        })
    }

    /// Configure declarative Layer-1 security, `CSP`, `HSTS`, `CORS`, static root, and default locale.
    ///
    /// # Safety
    /// Every [`native_interop::BorrowedSlice`] inside `cfg` must refer to valid immutable bytes
    /// for the duration of this call.
    pub(crate) unsafe fn configure_security(
        &self,
        cfg: &MandrillWebSecurityConfig,
    ) -> Result<(), MandrillStatus> {
        if (cfg.feature_flags & !WEB_KNOWN_FLAGS) != 0 || cfg.max_body_bytes == 0 {
            return Err(MandrillStatus::InvalidConfig);
        }
        // SAFETY: caller guarantees `cfg` slices are readable for their declared lengths.
        let csp_raw = unsafe { cfg.csp_policy.as_slice() }
            .map_err(|_| MandrillStatus::InvalidArg)
            .and_then(|b| std::str::from_utf8(b).map_err(|_| MandrillStatus::InvalidArg))?;
        // SAFETY: caller guarantees `cfg` slices are readable for their declared lengths.
        let cors_raw = unsafe { cfg.cors_origin.as_slice() }
            .map_err(|_| MandrillStatus::InvalidArg)
            .and_then(|b| std::str::from_utf8(b).map_err(|_| MandrillStatus::InvalidArg))?;
        // SAFETY: caller guarantees `cfg` slices are readable for their declared lengths.
        let static_raw = unsafe { cfg.static_dir.as_slice() }
            .map_err(|_| MandrillStatus::InvalidArg)
            .and_then(|b| std::str::from_utf8(b).map_err(|_| MandrillStatus::InvalidArg))?;
        // SAFETY: caller guarantees `cfg` slices are readable for their declared lengths.
        let locale_raw = unsafe { cfg.default_locale.as_slice() }
            .map_err(|_| MandrillStatus::InvalidArg)
            .and_then(|b| std::str::from_utf8(b).map_err(|_| MandrillStatus::InvalidArg))?;

        let nonce_enabled = (cfg.feature_flags & WEB_FLAG_CSP_NONCE) != 0;
        let hsts_enabled = (cfg.feature_flags & WEB_FLAG_HSTS) != 0;
        let cors_enabled = (cfg.feature_flags & WEB_FLAG_CORS) != 0;

        let csp = if csp_raw.trim().is_empty() {
            if nonce_enabled {
                return Err(MandrillStatus::InvalidConfig);
            }
            None
        } else {
            let parsed = parse_csp_policy(csp_raw)?;
            if parsed.needs_nonce() && !nonce_enabled {
                return Err(MandrillStatus::InvalidConfig);
            }
            Some(parsed)
        };

        let hsts = if hsts_enabled {
            let secs = NonZeroU64::new(u64::from(cfg.hsts_max_age_secs))
                .ok_or(MandrillStatus::InvalidConfig)?;
            let policy =
                HstsPolicy::new(secs, false, false).map_err(|_| MandrillStatus::InvalidConfig)?;
            let _ = policy.header().map_err(|_| MandrillStatus::InvalidConfig)?;
            Some(policy)
        } else {
            None
        };

        let cors = if cors_enabled {
            Some(parse_cors_origin(cors_raw)?)
        } else {
            None
        };

        let default_locale = if locale_raw.trim().is_empty() {
            None
        } else {
            Some(CultureId::new(locale_raw.trim()).map_err(|_| MandrillStatus::InvalidConfig)?)
        };

        let static_root = if static_raw.trim().is_empty() {
            None
        } else {
            let root_path = Path::new(static_raw.trim());
            let meta = fs::metadata(root_path).map_err(|_| MandrillStatus::InvalidConfig)?;
            if !meta.is_dir() {
                return Err(MandrillStatus::InvalidConfig);
            }
            Some(fs::canonicalize(root_path).map_err(|_| MandrillStatus::IoError)?)
        };

        let configured = ConfiguredSecurity {
            feature_flags: cfg.feature_flags,
            max_body_bytes: cfg.max_body_bytes,
            csp,
            hsts,
            cors,
            default_locale,
        };

        {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.security = Some(configured);
            if let Some(root) = static_root {
                guard.static_root = Some(root);
            }
        }
        Ok(())
    }

    /// Generate a cryptographically random 128-bit `CSP` [`ResponseNonce`] using OS CSPRNG
    /// entropy (`Uuid::new_v4` x 2 + monotonic runtime counter mixed via `SHA-256`) encoded as
    /// 32 lowercase hex digits.
    pub(crate) fn generate_csp_nonce(&self) -> Result<ResponseNonce, MandrillStatus> {
        let a = Uuid::new_v4();
        let b = Uuid::new_v4();
        let seq = self.nonce_counter.fetch_add(1, Ordering::Relaxed);
        let mut hasher = Sha256::new();
        hasher.update(a.as_bytes());
        hasher.update(b.as_bytes());
        hasher.update(seq.to_le_bytes());
        let digest = hasher.finalize();

        let mut hex = [0_u8; ResponseNonce::HEX_NONCE_BYTES];
        let digest_bytes: &[u8] = digest.as_ref();
        for (idx, &byte) in digest_bytes.iter().take(NONCE_RAW_BYTES).enumerate() {
            let hi = idx * 2;
            let lo = hi + 1;
            if let Some(slot) = hex.get_mut(hi) {
                *slot = hex_digit(byte >> 4);
            }
            if let Some(slot) = hex.get_mut(lo) {
                *slot = hex_digit(byte & 0x0F);
            }
        }
        ResponseNonce::from_hex_bytes(hex).map_err(|_| MandrillStatus::InternalDefect)
    }

    /// Compute Layer-1 response security headers (`Content-Security-Policy`,
    /// `Strict-Transport-Security`, `X-Content-Type-Options`, `Referrer-Policy`,
    /// `Access-Control-Allow-Origin`) from the active security configuration.
    pub(crate) fn security_response_headers(
        &self,
        nonce: Option<&ResponseNonce>,
        request_origin: Option<&str>,
        secure_transport: bool,
    ) -> Result<Vec<(String, String)>, MandrillStatus> {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(sec) = &guard.security else {
            return Ok(Vec::new());
        };
        let mut headers = Vec::new();

        headers.push((
            "x-content-type-options".to_owned(),
            CONTENT_TYPE_OPTIONS_NOSNIFF.to_owned(),
        ));
        headers.push((
            "referrer-policy".to_owned(),
            REFERRER_POLICY_STRICT.to_owned(),
        ));

        if let Some(csp) = &sec.csp {
            let val = csp.header(nonce).map_err(|_| MandrillStatus::InvalidConfig)?;
            let text = val.to_str().map_err(|_| MandrillStatus::ProtocolError)?;
            headers.push(("content-security-policy".to_owned(), text.to_owned()));
        }

        if secure_transport && let Some(hsts) = sec.hsts {
            let val = hsts.header().map_err(|_| MandrillStatus::InvalidConfig)?;
            let text = val.to_str().map_err(|_| MandrillStatus::ProtocolError)?;
            headers.push(("strict-transport-security".to_owned(), text.to_owned()));
        }

        if let Some(cors) = &sec.cors {
            match cors {
                ConfiguredCorsOrigin::Any => {
                    headers.push(("access-control-allow-origin".to_owned(), "*".to_owned()));
                }
                ConfiguredCorsOrigin::Explicit { canonical, .. } => {
                    let allowed =
                        request_origin.is_none_or(|req_orig| req_orig.trim() == canonical);
                    if allowed {
                        headers.push(("access-control-allow-origin".to_owned(), canonical.clone()));
                        headers.push(("vary".to_owned(), "Origin".to_owned()));
                    }
                }
            }
        }
        drop(guard);
        Ok(headers)
    }

    /// Return whether Layer-1 security has been configured.
    #[must_use]
    pub(crate) fn is_security_configured(&self) -> bool {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard.security.is_some()
    }

    /// Return whether per-request `CSP` nonce generation is enabled.
    #[must_use]
    pub(crate) fn csp_nonce_enabled(&self) -> bool {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard
            .security
            .as_ref()
            .is_some_and(|sec| (sec.feature_flags & WEB_FLAG_CSP_NONCE) != 0)
    }

    /// Return whether Layer-1 `zstd` response compression is enabled.
    #[must_use]
    pub(crate) fn compression_enabled(&self) -> bool {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard
            .security
            .as_ref()
            .is_some_and(|sec| (sec.feature_flags & WEB_FLAG_COMPRESSION) != 0)
    }

    /// Return whether Layer-1 `ETag` / `If-None-Match` preconditions are enabled.
    #[must_use]
    pub(crate) fn etag_enabled(&self) -> bool {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard
            .security
            .as_ref()
            .is_some_and(|sec| (sec.feature_flags & WEB_FLAG_ETAG) != 0)
    }

    /// Return the configured maximum request body size in bytes, if configured.
    #[must_use]
    pub(crate) fn max_body_bytes(&self) -> Option<u64> {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard.security.as_ref().map(|sec| sec.max_body_bytes)
    }

    /// Increment active and total HTTP request `Prometheus` counters.
    pub(crate) fn record_http_request_started(&self) {
        self.http_requests_total.inc();
        self.http_active_requests.inc();
    }

    /// Decrement active HTTP requests and increment completed responses counter.
    pub(crate) fn record_http_request_finished(&self) {
        self.http_active_requests.dec();
        self.http_responses_total.inc();
    }

    /// Load and validate `<static_dir>/manifest.json`, retaining `static_dir` for static serving.
    ///
    /// Returns the number of primary manifest entries loaded.
    pub(crate) fn load_vite_manifest(&self, static_dir: &str) -> Result<usize, MandrillStatus> {
        let trimmed = static_dir.trim();
        if trimmed.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let dir_path = Path::new(trimmed);
        let meta = fs::metadata(dir_path).map_err(|err| {
            if err.kind() == io::ErrorKind::NotFound {
                MandrillStatus::NotFound
            } else {
                MandrillStatus::IoError
            }
        })?;
        if !meta.is_dir() {
            return Err(MandrillStatus::InvalidArg);
        }
        let canonical_root = fs::canonicalize(dir_path).map_err(|_| MandrillStatus::IoError)?;
        let manifest = parse_vite_manifest_file(&canonical_root.join("manifest.json"))?;
        let count = manifest.primary.len();
        {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.static_root = Some(canonical_root);
            guard.vite_manifest = Some(manifest);
        }
        Ok(count)
    }

    /// Resolve a logical Vite asset key (primary entry key or `"name"` alias) to its hashed path.
    pub(crate) fn resolve_vite_asset(&self, logical_key: &str) -> Result<String, MandrillStatus> {
        if logical_key.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let resolved = {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.vite_manifest.as_ref().and_then(|manifest| {
                manifest
                    .primary
                    .get(logical_key)
                    .or_else(|| manifest.by_name.get(logical_key))
                    .cloned()
            })
        };
        resolved.ok_or(MandrillStatus::NotFound)
    }

    /// Resolve `clean_rel_path` strictly inside `static_root`, rejecting symlinks and traversal escapes.
    fn resolve_safe_static_path(
        &self,
        clean_rel_path: &str,
        override_root: Option<&str>,
    ) -> Result<(PathBuf, bool), MandrillStatus> {
        let (canonical_root, is_immutable) = if let Some(raw_root) = override_root
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let root_path = Path::new(raw_root);
            let meta = fs::metadata(root_path).map_err(|err| {
                if err.kind() == io::ErrorKind::NotFound {
                    MandrillStatus::NotFound
                } else {
                    MandrillStatus::IoError
                }
            })?;
            if !meta.is_dir() {
                return Err(MandrillStatus::InvalidConfig);
            }
            let canonical = fs::canonicalize(root_path).map_err(|_| MandrillStatus::IoError)?;
            let immutable = {
                let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
                let res = guard.static_root.as_ref() == Some(&canonical)
                    && guard
                        .vite_manifest
                        .as_ref()
                        .is_some_and(|manifest| manifest.hashed_files.contains(clean_rel_path));
                drop(guard);
                res
            };
            (canonical, immutable)
        } else {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            let pair = guard.static_root.clone().map_or(
                Err(MandrillStatus::SubsystemDisabled),
                |root| {
                    let immutable = guard
                        .vite_manifest
                        .as_ref()
                        .is_some_and(|manifest| manifest.hashed_files.contains(clean_rel_path));
                    Ok((root, immutable))
                },
            );
            drop(guard);
            pair?
        };

        let mut cursor = canonical_root.clone();
        for segment in clean_rel_path.split('/') {
            cursor.push(segment);
            let meta = fs::symlink_metadata(&cursor).map_err(|err| {
                if err.kind() == io::ErrorKind::NotFound {
                    MandrillStatus::NotFound
                } else {
                    MandrillStatus::IoError
                }
            })?;
            if meta.file_type().is_symlink() {
                return Err(MandrillStatus::Forbidden);
            }
        }
        let resolved = fs::canonicalize(&cursor).map_err(|_| MandrillStatus::IoError)?;
        if !resolved.starts_with(&canonical_root) {
            return Err(MandrillStatus::Forbidden);
        }
        let file_meta = fs::metadata(&resolved).map_err(|_| MandrillStatus::IoError)?;
        if !file_meta.is_file() {
            return Err(MandrillStatus::NotFound);
        }
        Ok((resolved, is_immutable))
    }

    /// Read a static asset safely under the configured static root with path-traversal and
    /// symlink protection, strong `SHA-256` `ETag`, `304 Not Modified`, and `206`/`416` byte ranges.
    pub(crate) fn read_static_file_range(
        &self,
        rel_path: &str,
        range_header: Option<&str>,
        if_none_match: Option<&str>,
    ) -> Result<StaticFileResult, MandrillStatus> {
        self.read_static_file_full(None, None, rel_path, range_header, if_none_match)
    }

    /// Read a static asset safely with optional URL `prefix` stripping (rejecting paths outside
    /// `prefix` with `NotFound`), optional `root_dir` override, `manifest.json` & traversal/symlink
    /// guards, strong `SHA-256` `ETag`, `304 Not Modified`, and `206`/`416` byte ranges.
    pub(crate) fn read_static_file_full(
        &self,
        prefix: Option<&str>,
        root_dir: Option<&str>,
        req_path: &str,
        range_header: Option<&str>,
        if_none_match: Option<&str>,
    ) -> Result<StaticFileResult, MandrillStatus> {
        let clean = strip_static_prefix(prefix, req_path)?;
        if !is_safe_relative_path(clean) || clean == "manifest.json" {
            return Err(MandrillStatus::Forbidden);
        }

        let (resolved, is_immutable) = self.resolve_safe_static_path(clean, root_dir)?;
        let content_type = mime_for_path(clean);
        let raw_bytes = fs::read(&resolved).map_err(|_| MandrillStatus::IoError)?;
        let total_size =
            u64::try_from(raw_bytes.len()).map_err(|_| MandrillStatus::InternalDefect)?;
        let etag = compute_strong_etag(&raw_bytes);

        if let Some(inm) = if_none_match
            && if_none_match_matches(inm, &etag)
        {
            return Ok(StaticFileResult {
                status_code: StatusCode::NOT_MODIFIED.as_u16(),
                content_type,
                etag,
                total_size,
                content_range: None,
                is_immutable,
                body: None,
            });
        }

        let decision = range_header.map_or(ByteRangeDecision::Full, |hdr| {
            parse_single_byte_range(hdr, total_size)
        });

        match decision {
            ByteRangeDecision::Unsatisfiable => Ok(StaticFileResult {
                status_code: StatusCode::RANGE_NOT_SATISFIABLE.as_u16(),
                content_type,
                etag,
                total_size,
                content_range: Some(format!("bytes */{total_size}")),
                is_immutable,
                body: None,
            }),
            ByteRangeDecision::Partial {
                start,
                end_inclusive,
            } => {
                let start_idx =
                    usize::try_from(start).map_err(|_| MandrillStatus::InternalDefect)?;
                let end_exclusive = usize::try_from(end_inclusive)
                    .ok()
                    .and_then(|end| end.checked_add(1))
                    .ok_or(MandrillStatus::InternalDefect)?;
                let slice = raw_bytes
                    .get(start_idx..end_exclusive)
                    .ok_or(MandrillStatus::InternalDefect)?;
                let body = self.copy_into_web_buffer(slice)?;
                Ok(StaticFileResult {
                    status_code: StatusCode::PARTIAL_CONTENT.as_u16(),
                    content_type,
                    etag,
                    total_size,
                    content_range: Some(format!("bytes {start}-{end_inclusive}/{total_size}")),
                    is_immutable,
                    body,
                })
            }
            ByteRangeDecision::Full => {
                let body = self.copy_into_web_buffer(&raw_bytes)?;
                Ok(StaticFileResult {
                    status_code: StatusCode::OK.as_u16(),
                    content_type,
                    etag,
                    total_size,
                    content_range: None,
                    is_immutable,
                    body,
                })
            }
        }
    }

    /// Load all `<locale>.json` files from `dir_path`, validate every template, and atomically
    /// publish ONE immutable catalog generation (supports flat and nested JSON objects).
    pub(crate) fn load_i18n_directory(
        &self,
        dir_path: &str,
    ) -> Result<(u64, usize), MandrillStatus> {
        if dir_path.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let dir = Path::new(dir_path);
        let meta = fs::metadata(dir).map_err(|err| {
            if err.kind() == io::ErrorKind::NotFound {
                MandrillStatus::NotFound
            } else {
                MandrillStatus::IoError
            }
        })?;
        if !meta.is_dir() {
            return Err(MandrillStatus::InvalidArg);
        }
        let mut locale_files: Vec<(String, PathBuf)> = Vec::new();
        let read_dir = fs::read_dir(dir).map_err(|_| MandrillStatus::IoError)?;
        for entry_res in read_dir {
            let entry = entry_res.map_err(|_| MandrillStatus::IoError)?;
            let path = entry.path();
            if path.extension().and_then(OsStr::to_str) != Some("json") {
                continue;
            }
            let fmeta = fs::symlink_metadata(&path).map_err(|_| MandrillStatus::IoError)?;
            if fmeta.file_type().is_symlink() || !fmeta.is_file() {
                return Err(MandrillStatus::Forbidden);
            }
            let Some(stem) = path.file_stem().and_then(OsStr::to_str) else {
                return Err(MandrillStatus::InvalidConfig);
            };
            let _ = CultureId::new(stem).map_err(|_| MandrillStatus::InvalidConfig)?;
            locale_files.push((stem.to_owned(), path));
        }
        if locale_files.is_empty() {
            return Err(MandrillStatus::InvalidConfig);
        }
        locale_files.sort_by(|a, b| a.0.cmp(&b.0));

        let mut total_entries: usize = 0;
        for (locale_tag, path) in locale_files {
            let raw = fs::read(&path).map_err(|_| MandrillStatus::IoError)?;
            let parsed: Value =
                serde_json::from_slice(&raw).map_err(|_| MandrillStatus::InvalidConfig)?;
            let mut flat = BTreeMap::new();
            flatten_i18n_json("", &parsed, &mut flat)?;
            for (key, tpl) in flat {
                self.register_catalog_entry(&locale_tag, &key, &tpl)?;
                total_entries = total_entries
                    .checked_add(1)
                    .ok_or(MandrillStatus::InternalDefect)?;
            }
        }
        let gen_id = self.publish_catalog_generation()?;
        Ok((gen_id, total_entries))
    }

    /// Stage a catalog entry `(locale, key, template)` for the next atomic generation publish.
    pub(crate) fn register_catalog_entry(
        &self,
        locale: &str,
        key: &str,
        template: &str,
    ) -> Result<(), MandrillStatus> {
        if key.is_empty() || key.as_bytes().contains(&0) {
            return Err(MandrillStatus::InvalidArg);
        }
        let trimmed_locale = locale.trim();
        let culture = CultureId::new(trimmed_locale).map_err(|_| MandrillStatus::InvalidArg)?;
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        if guard.first_staged_locale.is_none() {
            guard.first_staged_locale = Some(culture.clone());
        }
        guard
            .staged_display_tags
            .insert(culture.clone(), trimmed_locale.to_owned());
        guard
            .staged_catalog
            .entry(culture)
            .or_default()
            .insert(key.to_owned(), template.to_owned());
        drop(guard);
        Ok(())
    }

    /// Validate all staged `i18n` catalog entries and atomically publish a new immutable generation.
    ///
    /// On any validation or empty-catalog error, the failed staging batch is cleared and the
    /// previously active immutable generation remains intact (last-known-good retention).
    pub(crate) fn publish_catalog_generation(&self) -> Result<u64, MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let staged = std::mem::take(&mut guard.staged_catalog);
        let staged_tags = std::mem::take(&mut guard.staged_display_tags);
        let first_staged = guard.first_staged_locale.take();
        if staged.is_empty() {
            return Err(MandrillStatus::InvalidConfig);
        }

        let mut merged = guard.published_raw_catalog.clone();
        for (culture, keys) in staged {
            let entry = merged.entry(culture).or_default();
            for (key, raw_tpl) in keys {
                entry.insert(key, raw_tpl);
            }
        }
        let mut merged_tags = guard.published_display_tags.clone();
        for (culture, tag) in staged_tags {
            merged_tags.insert(culture, tag);
        }

        let mut validated: BTreeMap<CultureId, BTreeMap<String, ParsedTemplate>> = BTreeMap::new();
        for (culture, keys) in &merged {
            let mut parsed_keys = BTreeMap::new();
            for (key, raw_tpl) in keys {
                let parsed = parse_template(raw_tpl)?;
                parsed_keys.insert(key.clone(), parsed);
            }
            validated.insert(culture.clone(), parsed_keys);
        }

        let default_culture = guard
            .security
            .as_ref()
            .and_then(|sec| sec.default_locale.as_ref())
            .filter(|def| validated.contains_key(*def))
            .cloned()
            .or(first_staged)
            .or_else(|| validated.keys().next().cloned())
            .ok_or(MandrillStatus::InvalidConfig)?;

        let id = guard.next_generation_id;
        guard.next_generation_id = guard
            .next_generation_id
            .checked_add(1)
            .ok_or(MandrillStatus::InternalDefect)?;
        let generation = Arc::new(CatalogGeneration {
            id,
            default_culture,
            display_tags: merged_tags.clone(),
            entries: validated,
        });
        guard.published_raw_catalog = merged;
        guard.published_display_tags = merged_tags;
        guard.generations.insert(id, generation);
        guard.active_generation_id = Some(id);
        drop(guard);
        Ok(id)
    }

    /// Pin an inbound request to the currently active immutable catalog generation and negotiate
    /// its effective locale tag (`explicit_locale` -> `Accept-Language` -> default culture).
    pub(crate) fn pin_request_locale(
        &self,
        accept_language: Option<&str>,
        explicit_locale: Option<&str>,
    ) -> Result<(u64, String), MandrillStatus> {
        let generation = {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            let active_id = guard.active_generation_id.ok_or(MandrillStatus::NotFound)?;
            guard
                .generations
                .get(&active_id)
                .cloned()
                .ok_or(MandrillStatus::NotFound)?
        };

        if let Some(explicit) = explicit_locale
            && !explicit.trim().is_empty()
            && let Some(matched) = generation.match_culture(explicit.trim())
        {
            return Ok((generation.id, generation.display_tag(matched).to_owned()));
        }

        if let Some(header) = accept_language {
            for (candidate, _) in parse_accept_language(header) {
                if let Some(matched) = generation.match_culture(&candidate) {
                    return Ok((generation.id, generation.display_tag(matched).to_owned()));
                }
            }
        }

        Ok((
            generation.id,
            generation.display_tag(&generation.default_culture).to_owned(),
        ))
    }

    /// Format a localized message from an immutable pinned catalog generation.
    pub(crate) fn format_localized(
        &self,
        generation_id: u64,
        locale: &str,
        key: &str,
        args: &[(&str, &str)],
    ) -> Result<String, MandrillStatus> {
        let (generation, culture) = self.resolve_generation_and_culture(generation_id, locale)?;
        let template = generation
            .lookup_template(&culture, key)
            .ok_or(MandrillStatus::NotFound)?;

        let mut output = String::new();
        for part in &template.parts {
            match part {
                TemplatePart::Literal(lit) => output.push_str(lit),
                TemplatePart::Field(name) => {
                    let value = find_arg(args, name).ok_or(MandrillStatus::InvalidArg)?;
                    output.push_str(value);
                }
            }
        }
        Ok(output)
    }

    /// Write escaped localized message text directly into an `effect_html` [`HtmlSink`] with
    /// atomic `checkpoint` / `rollback` matching `crates/effect_server_web/src/html.rs`.
    pub(crate) fn write_localized_into_html_sink(
        &self,
        generation_id: u64,
        locale: &str,
        key: &str,
        args: &[(&str, &str)],
        html_sink: &mut HtmlSink<'_>,
    ) -> Result<(), MandrillStatus> {
        if html_sink.has_error() {
            return Err(html_sink
                .error()
                .map_or(MandrillStatus::ProtocolError, map_html_error));
        }

        let (generation, culture) = self.resolve_generation_and_culture(generation_id, locale)?;
        let template = generation
            .lookup_template(&culture, key)
            .ok_or(MandrillStatus::NotFound)?;

        let checkpoint = html_sink.checkpoint();
        let mut guard = effect_drop_guard! {
            value: html_sink,
            cleanup: |sink: &mut HtmlSink<'_>| sink.rollback(checkpoint),
        };

        for part in &template.parts {
            let fragment = match part {
                TemplatePart::Literal(lit) => lit.as_str(),
                TemplatePart::Field(name) => {
                    let Some(val) = find_arg(args, name) else {
                        guard.record_error(HtmlError::Localization);
                        drop(guard);
                        return Err(MandrillStatus::InvalidArg);
                    };
                    val
                }
            };
            guard.write_escaped_text(fragment);
            if let Some(err) = guard.error() {
                drop(guard);
                return Err(map_html_error(err));
            }
        }

        let _ = core::mem::DropGuard::dismiss(guard);
        Ok(())
    }

    /// Render the dedicated `prometheus::Registry` in Prometheus text exposition format.
    pub(crate) fn render_prometheus_text(&self) -> Result<String, MandrillStatus> {
        let encoder = TextEncoder::new();
        let families = self.prometheus_registry.gather();
        let mut output_buf = Vec::new();
        encoder
            .encode(&families, &mut output_buf)
            .map_err(|_| MandrillStatus::InternalDefect)?;
        String::from_utf8(output_buf).map_err(|_| MandrillStatus::ProtocolError)
    }

    /// Increment (or lazily register) a named `IntCounter` inside the dedicated `Prometheus` registry.
    pub(crate) fn inc_custom_counter(
        &self,
        name: &str,
        help: &str,
        delta: u64,
    ) -> Result<(), MandrillStatus> {
        if name.is_empty() || help.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(counter) = guard.custom_counters.get(name) {
            counter.inc_by(delta);
            drop(guard);
            return Ok(());
        }
        let counter = IntCounter::new(name, help).map_err(|_| MandrillStatus::InvalidArg)?;
        self.prometheus_registry
            .register(Box::new(counter.clone()))
            .map_err(|_| MandrillStatus::Conflict)?;
        counter.inc_by(delta);
        guard.custom_counters.insert(name.to_owned(), counter);
        drop(guard);
        Ok(())
    }

    /// Check whether `origin` is permitted by the configured `CORS` policy.
    pub(crate) fn check_cors_origin(&self, origin: &str) -> MandrillStatus {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let status = guard
            .security
            .as_ref()
            .map_or(MandrillStatus::SubsystemDisabled, |sec| match sec.cors.as_ref() {
                None => MandrillStatus::Forbidden,
                Some(ConfiguredCorsOrigin::Any) => MandrillStatus::Ok,
                Some(ConfiguredCorsOrigin::Explicit { canonical, .. }) => {
                    if canonical == origin.trim() {
                        MandrillStatus::Ok
                    } else {
                        MandrillStatus::Forbidden
                    }
                }
            });
        drop(guard);
        status
    }

    /// Generate a fresh per-request `CSP` nonce and rendered `Content-Security-Policy` header string.
    pub(crate) fn generate_csp_nonce_and_header(&self) -> Result<(String, String), MandrillStatus> {
        let nonce = self.generate_csp_nonce()?;
        let nonce_str = nonce.as_str().to_owned();
        let hdrs = self.security_response_headers(Some(&nonce), None, false)?;
        let mut csp_val = hdrs
            .into_iter()
            .find(|(name, _)| name.eq_ignore_ascii_case("content-security-policy"))
            .map(|(_, val)| val)
            .ok_or(MandrillStatus::SubsystemDisabled)?;
        let expected_nonce_tok = format!("'nonce-{nonce_str}'");
        if self.csp_nonce_enabled() && !csp_val.contains(&expected_nonce_tok) {
            csp_val.push_str("; script-src 'self' ");
            csp_val.push_str(&expected_nonce_tok);
        }
        Ok((nonce_str, csp_val))
    }

    /// Release all retained policy, manifest, and localization generation state on teardown.
    pub(crate) fn clear_all(&self) {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard.security = None;
        guard.static_root = None;
        guard.vite_manifest = None;
        guard.published_raw_catalog.clear();
        guard.staged_catalog.clear();
        guard.published_display_tags.clear();
        guard.staged_display_tags.clear();
        guard.first_staged_locale = None;
        guard.active_generation_id = None;
        guard.generations.clear();
        guard.custom_counters.clear();
    }

    /// Copy `slice` into an exact-fit [`Buffer`] allocated inside [`REGION_WEB`].
    fn copy_into_web_buffer(&self, slice: &[u8]) -> Result<Option<Buffer<'static>>, MandrillStatus> {
        if slice.is_empty() {
            return Ok(None);
        }
        let mut buffer = self
            .memory
            .buffer(REGION_WEB, Bytes::new(slice.len()))
            .map_err(map_memory_error)?;
        buffer.extend_from_slice(slice).map_err(map_memory_error)?;
        Ok(Some(buffer))
    }

    /// Resolve a pinned generation handle and validated [`CultureId`].
    fn resolve_generation_and_culture(
        &self,
        generation_id: u64,
        locale: &str,
    ) -> Result<(Arc<CatalogGeneration>, CultureId), MandrillStatus> {
        let culture = CultureId::new(locale.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let generation = {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard
                .generations
                .get(&generation_id)
                .cloned()
                .ok_or(MandrillStatus::NotFound)?
        };
        Ok((generation, culture))
    }
}

/// Flatten a JSON object of localization messages (`{"k": "v"}` or nested `{"ns": {"k": "v"}}`).
fn flatten_i18n_json(
    prefix: &str,
    value: &Value,
    out: &mut BTreeMap<String, String>,
) -> Result<(), MandrillStatus> {
    let Some(map) = value.as_object() else {
        return Err(MandrillStatus::InvalidConfig);
    };
    for (k, v) in map {
        if k.is_empty() || k.as_bytes().contains(&0) {
            return Err(MandrillStatus::InvalidConfig);
        }
        let full_key = if prefix.is_empty() {
            k.clone()
        } else {
            format!("{prefix}.{k}")
        };
        match v {
            Value::String(text) => {
                if text.as_bytes().contains(&0) {
                    return Err(MandrillStatus::InvalidConfig);
                }
                out.insert(full_key, text.clone());
            }
            Value::Object(_) => flatten_i18n_json(&full_key, v, out)?,
            Value::Null | Value::Bool(_) | Value::Number(_) | Value::Array(_) => {
                return Err(MandrillStatus::InvalidConfig);
            }
        }
    }
    Ok(())
}

/// Strip an optional static URL mount `prefix` safely on segment boundaries, rejecting paths
/// outside `prefix` with `MandrillStatus::NotFound`.
fn strip_static_prefix<'a>(
    prefix: Option<&str>,
    req_path: &'a str,
) -> Result<&'a str, MandrillStatus> {
    let Some(raw_prefix) = prefix.filter(|p| !p.is_empty()) else {
        return Ok(req_path.strip_prefix('/').unwrap_or(req_path));
    };
    let norm_prefix = raw_prefix.trim_matches('/');
    if norm_prefix.is_empty() {
        return req_path.strip_prefix('/').ok_or(MandrillStatus::NotFound);
    }
    let after_lead = req_path.strip_prefix('/').ok_or(MandrillStatus::NotFound)?;
    let after_prefix = after_lead
        .strip_prefix(norm_prefix)
        .ok_or(MandrillStatus::NotFound)?;
    let rel = after_prefix
        .strip_prefix('/')
        .ok_or(MandrillStatus::NotFound)?;
    if rel.is_empty() {
        return Err(MandrillStatus::NotFound);
    }
    Ok(rel)
}

/// Find a named localization argument value in `args`.
#[must_use]
fn find_arg<'a>(args: &[(&str, &'a str)], name: &str) -> Option<&'a str> {
    args.iter()
        .find(|(candidate, _)| *candidate == name)
        .map(|(_, val)| *val)
}
