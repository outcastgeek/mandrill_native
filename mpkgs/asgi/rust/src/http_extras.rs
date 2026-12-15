//! HTTP protocol helpers bridged directly over untouched `crates/effect_server`.
//!
//! Covers RFC 9110 conditional validators, content negotiation, validated `Set-Cookie` formatting,
//! RFC 9457 JSON problems, RFC 9110 file range delivery, and SSE cursor + framing.

use crate::abi::{
    ASGI_COND_NOT_MODIFIED, ASGI_COND_PRECONDITION_FAILED, ASGI_COND_PROCEED,
    ASGI_INPUT_ERR_CONFIG, ASGI_INPUT_ERR_INVALID, ASGI_INPUT_ERR_MEMORY, ASGI_INPUT_ERR_NONE,
    ASGI_SAMESITE_LAX, ASGI_SAMESITE_NONE, ASGI_SAMESITE_STRICT, ASGI_SAMESITE_UNSET,
    AsgiHeaderPair, AsgiSlice, AsgiStatus, CAsgiCookieSpec, CAsgiFileRangeSpec, CAsgiMediaOffer,
    CAsgiProblemSpec, CAsgiSsePolicy, CAsgiSseRecord, CAsgiValidationErrorEntry,
    CAsgiValidationProblemSpec, CAsgiValidators,
};
use crate::extension_hooks::{AsgiBridgeEnv, AsgiBridgeError};
use crate::http_bridge::{HttpInvocation, parse_and_validate_headers};
use crate::input_bridge::{classify_input_error, write_detail};
use crate::memory_bridge::REGION_BODIES;
use crate::routing::write_bytes_to_out_buf;
use effect::Cancellation;
use effect::memory::{Allocation, MemoryError};
use effect_server::native::axum::body::Body;
use effect_server::native::bytes::Bytes;
use effect_server::native::headers::ETag;
use effect_server::native::http::{self, HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
use effect_server::{
    ConditionalOutcome, HttpProblem, OutputLimit, ProblemStatus, Reply, ReplyCookie, Request,
    ResourceValidators, SsePolicy, SseRecord, ValidationProblem, media_parts, reply,
    select_representation_from_headers, sse_cursor,
};
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::io::Write;
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::time::{Duration, UNIX_EPOCH};

/// Zero-copy regional byte backing transferring a `REGION_BODIES` [`Allocation`] directly to
/// `bytes::Bytes::from_owner` when SSE output does not fit or cannot acquire a native bytes slot.
struct RegionalSseBytes(Allocation<'static>);

impl AsRef<[u8]> for RegionalSseBytes {
    fn as_ref(&self) -> &[u8] {
        &self.0
    }
}

/// Zero-allocation bounded slice writer used for 2-phase exact RFC 9457 JSON rendering.
///
/// Always counts the exact byte length required even when the caller supplies a null or undersized
/// output buffer so Mojo can allocate the exact byte count from its regional arena.
struct BoundedSliceWriter<'a> {
    out: Option<&'a mut [u8]>,
    written: usize,
    overflowed: bool,
}

impl BoundedSliceWriter<'_> {
    /// Construct a writer targeting `out_ptr[..out_cap]` (or counting-only when null/empty).
    ///
    /// # Safety
    /// When `out_cap > 0` and `!out_ptr.is_null()`, `out_ptr` must be valid for `out_cap`
    /// writable bytes for lifetime `'a`.
    const unsafe fn from_raw(out_ptr: *mut u8, out_cap: usize) -> Self {
        let out = if out_ptr.is_null() || out_cap == 0 {
            None
        } else {
            // SAFETY: caller guarantees `out_ptr` is writable for `out_cap` bytes.
            Some(unsafe { core::slice::from_raw_parts_mut(out_ptr, out_cap) })
        };
        Self {
            out,
            written: 0,
            overflowed: false,
        }
    }
}

impl Write for BoundedSliceWriter<'_> {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        let start = self.written;
        let end = start.checked_add(buf.len()).ok_or_else(|| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "json output length overflow",
            )
        })?;
        self.written = end;
        if buf.is_empty() {
            return Ok(0);
        }
        if !self.overflowed
            && let Some(dst) = self.out.as_mut().and_then(|s| s.get_mut(start..end))
        {
            dst.copy_from_slice(buf);
        } else {
            self.overflowed = true;
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Parse an optional raw `AsgiHeaderPair` array into a `HeaderMap`, preserving repeated headers.
///
/// # Safety
/// When `header_count > 0`, `headers_ptr` must point to `header_count` valid `AsgiHeaderPair`s.
unsafe fn parse_raw_header_map(
    headers_ptr: *const AsgiHeaderPair,
    header_count: usize,
) -> Result<HeaderMap, AsgiStatus> {
    if header_count == 0 {
        return Ok(HeaderMap::new());
    }
    if headers_ptr.is_null() {
        return Err(AsgiStatus::Invalid);
    }
    // SAFETY: validated non-null for `header_count > 0`.
    let pairs = unsafe { core::slice::from_raw_parts(headers_ptr, header_count) };
    let mut map = HeaderMap::with_capacity(header_count);
    for pair in pairs {
        // SAFETY: C-ABI slices valid for synchronous call duration.
        let name_b = unsafe { pair.name.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let val_b = unsafe { pair.value.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let name = HeaderName::from_bytes(name_b).map_err(|_| AsgiStatus::Invalid)?;
        let val = HeaderValue::from_bytes(val_b).map_err(|_| AsgiStatus::Invalid)?;
        map.append(name, val);
    }
    Ok(map)
}

/// Parse and validate a C-ABI `CAsgiValidators` record into `effect_server::ResourceValidators`.
///
/// # Errors
/// Returns `AsgiStatus::Invalid` for malformed `ETag` syntax or unrepresentable timestamp.
///
/// # Safety
/// `raw.etag` must be a valid C-ABI slice when `raw.has_etag != 0`.
pub unsafe fn parse_validators(raw: &CAsgiValidators) -> Result<ResourceValidators, AsgiStatus> {
    let etag = if raw.has_etag != 0 {
        // SAFETY: caller validated C-ABI slice pointer for this synchronous call.
        let bytes = unsafe { raw.etag.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let text = core::str::from_utf8(bytes).map_err(|_| AsgiStatus::Invalid)?;
        let parsed = text.parse::<ETag>().map_err(|_| AsgiStatus::Invalid)?;
        Some(parsed)
    } else {
        None
    };
    let last_modified = if raw.has_last_modified != 0 {
        let dur = Duration::from_secs(raw.last_modified_unix_secs.unsigned_abs());
        let time = if raw.last_modified_unix_secs >= 0 {
            UNIX_EPOCH.checked_add(dur).ok_or(AsgiStatus::Invalid)?
        } else {
            UNIX_EPOCH.checked_sub(dur).ok_or(AsgiStatus::Invalid)?
        };
        Some(time)
    } else {
        None
    };
    Ok(ResourceValidators {
        exists: raw.exists != 0,
        etag,
        last_modified,
    })
}

/// Evaluate RFC 9110 conditional preconditions against a real `effect_server::Request`.
///
/// Checks `If-Match`, `If-Unmodified-Since`, `If-None-Match`, and `If-Modified-Since`, and formats
/// canonical `ETag` and `Last-Modified` header values via `ResourceValidators::write`.
///
/// Always populates `*out_outcome`, `*out_etag_len`, and `*out_last_mod_len` on successful
/// evaluation so 2-phase exact regional sizing works in a single retry.
///
/// # Safety
/// All non-null output pointers must be writable for their declared capacities.
#[allow(clippy::too_many_arguments)]
pub unsafe fn evaluate_validators_on_request(
    request: &Request,
    raw: &CAsgiValidators,
    out_outcome: *mut u8,
    out_etag_ptr: *mut u8,
    out_etag_cap: usize,
    out_etag_len: *mut usize,
    out_last_mod_ptr: *mut u8,
    out_last_mod_cap: usize,
    out_last_mod_len: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    if out_outcome.is_null() {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
        return AsgiStatus::Invalid;
    }
    let validators = match unsafe { parse_validators(raw) } {
        Ok(v) => v,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return st;
        }
    };
    let outcome = match validators.evaluate(request) {
        Ok(out) => out,
        Err(err) => {
            let (st, det) = classify_input_error(&err);
            unsafe { write_detail(out_detail, det) };
            return st;
        }
    };
    let code = match outcome {
        ConditionalOutcome::Proceed => ASGI_COND_PROCEED,
        ConditionalOutcome::NotModified => ASGI_COND_NOT_MODIFIED,
        ConditionalOutcome::PreconditionFailed => ASGI_COND_PRECONDITION_FAILED,
    };
    // SAFETY: validated non-null `out_outcome`.
    unsafe { out_outcome.write(code) };

    let mut formatted = HeaderMap::new();
    validators.write(&mut formatted);
    let etag_bytes = formatted
        .get(http::header::ETAG)
        .map_or(&[][..], HeaderValue::as_bytes);
    let lm_bytes = formatted
        .get(http::header::LAST_MODIFIED)
        .map_or(&[][..], HeaderValue::as_bytes);

    let st_etag =
        unsafe { write_bytes_to_out_buf(etag_bytes, out_etag_ptr, out_etag_cap, out_etag_len) };
    let st_lm = unsafe {
        write_bytes_to_out_buf(
            lm_bytes,
            out_last_mod_ptr,
            out_last_mod_cap,
            out_last_mod_len,
        )
    };
    if st_etag != AsgiStatus::Ok {
        return st_etag;
    }
    st_lm
}

/// Evaluate RFC 9110 conditional preconditions against raw method + header pairs (no live socket
/// required — ideal for Tier-1 unit tests and standalone evaluation).
///
/// # Safety
/// `headers_ptr` (when `header_count > 0`) and all non-null output pointers must be valid.
#[allow(clippy::too_many_arguments)]
pub unsafe fn evaluate_validators_raw(
    method_slice: AsgiSlice,
    headers_ptr: *const AsgiHeaderPair,
    header_count: usize,
    raw: &CAsgiValidators,
    out_outcome: *mut u8,
    out_etag_ptr: *mut u8,
    out_etag_cap: usize,
    out_etag_len: *mut usize,
    out_last_mod_ptr: *mut u8,
    out_last_mod_cap: usize,
    out_last_mod_len: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    let Some(method_bytes) = (unsafe { method_slice.as_bytes() }) else {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
        return AsgiStatus::Invalid;
    };
    let Ok(method) = Method::from_bytes(method_bytes) else {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
        return AsgiStatus::Invalid;
    };
    let headers = match unsafe { parse_raw_header_map(headers_ptr, header_count) } {
        Ok(h) => h,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return st;
        }
    };
    let mut native_req = http::Request::new(Body::empty());
    *native_req.method_mut() = method;
    *native_req.headers_mut() = headers;
    let cancel = match Cancellation::try_new() {
        Ok(c) => c,
        Err(err) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_MEMORY) };
            return AsgiStatus::from_memory(err);
        }
    };
    let req = match Request::from_native(native_req, cancel) {
        Ok(r) => r,
        Err(err) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_MEMORY) };
            return AsgiStatus::from_memory(err);
        }
    };
    unsafe {
        evaluate_validators_on_request(
            &req,
            raw,
            out_outcome,
            out_etag_ptr,
            out_etag_cap,
            out_etag_len,
            out_last_mod_ptr,
            out_last_mod_cap,
            out_last_mod_len,
            out_detail,
        )
    }
}

/// Validate a BCP 47 language tag using the exact rule enforced by `Representation::language`.
#[must_use]
fn is_valid_language_tag(text: &str) -> bool {
    !text.is_empty()
        && text
            .split('-')
            .all(|part| !part.is_empty() && part.chars().all(|ch| ch.is_ascii_alphanumeric()))
}

/// Validate concrete media type + parameters matching `effect_server::Representation` + `media_parts`.
fn validate_concrete_media_type(text: &str) -> Result<(), effect_server::ServerError> {
    let base = text.split(';').next().unwrap_or("");
    if !base.contains('/') || base.contains('*') {
        return Err(effect_server::ServerError::Invalid(
            "concrete media type".into(),
        ));
    }
    let _ = media_parts(text)?;
    Ok(())
}

/// Validate concrete media type + parameters via `effect_server::media_parts`.
///
/// # Safety
/// `media_slice` must reference readable bytes for the duration of the call.
pub unsafe fn validate_media_type_slice(media_slice: AsgiSlice, out_detail: *mut u8) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    let Some(bytes) = (unsafe { media_slice.as_bytes() }) else {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
        return AsgiStatus::Invalid;
    };
    let Ok(text) = core::str::from_utf8(bytes) else {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
        return AsgiStatus::Invalid;
    };
    match validate_concrete_media_type(text) {
        Ok(()) => AsgiStatus::Ok,
        Err(err) => {
            let (st, det) = classify_input_error(&err);
            unsafe { write_detail(out_detail, det) };
            st
        }
    }
}

/// Perform RFC 9110 `Accept` and `Accept-Language` negotiation over `headers` against C-ABI
/// offered `(media_type, optional_language)` representations via
/// `effect_server::select_representation_from_headers`.
///
/// # Safety
/// `offers_ptr` (`offers_len > 0`) and writable `out_matched`/`out_selected_idx` must be valid.
pub unsafe fn negotiate_accept_on_headers(
    headers: &HeaderMap,
    offers_ptr: *const CAsgiMediaOffer,
    offers_len: usize,
    out_matched: *mut u8,
    out_selected_idx: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    if offers_len == 0
        || offers_ptr.is_null()
        || out_matched.is_null()
        || out_selected_idx.is_null()
    {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
        return AsgiStatus::Invalid;
    }
    // SAFETY: validated non-null for `offers_len > 0`.
    let raw_offers = unsafe { core::slice::from_raw_parts(offers_ptr, offers_len) };
    let mut offers: Vec<(HeaderValue, Option<HeaderValue>)> = Vec::with_capacity(offers_len);
    for offer in raw_offers {
        // SAFETY: C-ABI slices valid for synchronous call duration.
        let Some(media_bytes) = (unsafe { offer.media.as_bytes() }) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return AsgiStatus::Invalid;
        };
        let Ok(media_str) = core::str::from_utf8(media_bytes) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return AsgiStatus::Invalid;
        };
        if let Err(err) = validate_concrete_media_type(media_str) {
            let (st, det) = classify_input_error(&err);
            unsafe { write_detail(out_detail, det) };
            return st;
        }
        let Ok(media_hv) = HeaderValue::from_bytes(media_bytes) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return AsgiStatus::Invalid;
        };
        let Some(lang_bytes) = (unsafe { offer.language.as_bytes() }) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return AsgiStatus::Invalid;
        };
        let lang_hv = if lang_bytes.is_empty() {
            None
        } else {
            let Ok(lang_str) = core::str::from_utf8(lang_bytes) else {
                unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
                return AsgiStatus::Invalid;
            };
            if !is_valid_language_tag(lang_str) {
                unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
                return AsgiStatus::Invalid;
            }
            let Ok(hv) = HeaderValue::from_bytes(lang_bytes) else {
                unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
                return AsgiStatus::Invalid;
            };
            Some(hv)
        };
        offers.push((media_hv, lang_hv));
    }

    match select_representation_from_headers(&offers, headers) {
        Ok(Some(idx)) => {
            // SAFETY: caller supplied writable pointers.
            unsafe {
                out_matched.write(1);
                out_selected_idx.write(idx);
            }
            AsgiStatus::Ok
        }
        Ok(None) => {
            // SAFETY: caller supplied writable pointers.
            unsafe {
                out_matched.write(0);
                out_selected_idx.write(0);
            }
            AsgiStatus::Ok
        }
        Err(err) => {
            let (st, det) = classify_input_error(&err);
            unsafe { write_detail(out_detail, det) };
            st
        }
    }
}

/// Perform RFC 9110 content negotiation against raw `AsgiHeaderPair` slices (Tier-1 unit testing).
///
/// # Safety
/// `headers_ptr` (when `header_count > 0`), `offers_ptr` (`offers_len > 0`), and output pointers
/// must be valid.
pub unsafe fn negotiate_accept_raw(
    headers_ptr: *const AsgiHeaderPair,
    header_count: usize,
    offers_ptr: *const CAsgiMediaOffer,
    offers_len: usize,
    out_matched: *mut u8,
    out_selected_idx: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    let headers = match unsafe { parse_raw_header_map(headers_ptr, header_count) } {
        Ok(h) => h,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return st;
        }
    };
    unsafe {
        negotiate_accept_on_headers(
            &headers,
            offers_ptr,
            offers_len,
            out_matched,
            out_selected_idx,
            out_detail,
        )
    }
}

/// Format a validated `Set-Cookie` header value delegating directly to
/// `effect_server::ReplyCookie::{new, deletion}` and `ReplyCookie::as_header_value`.
///
/// # Safety
/// All slices inside `spec` and writable `out_ptr` (`out_cap` bytes) / `out_len` must be valid.
pub unsafe fn format_cookie_to_buf(
    spec: &CAsgiCookieSpec,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> AsgiStatus {
    let Some(name_b) = (unsafe { spec.name.as_bytes() }) else {
        return AsgiStatus::Invalid;
    };
    let Some(val_b) = (unsafe { spec.value.as_bytes() }) else {
        return AsgiStatus::Invalid;
    };
    let Some(path_b) = (unsafe { spec.path.as_bytes() }) else {
        return AsgiStatus::Invalid;
    };
    let Some(domain_b) = (unsafe { spec.domain.as_bytes() }) else {
        return AsgiStatus::Invalid;
    };
    let Ok(name) = core::str::from_utf8(name_b) else {
        return AsgiStatus::Invalid;
    };
    if name.is_empty() {
        return AsgiStatus::Invalid;
    }
    let Ok(value) = core::str::from_utf8(val_b) else {
        return AsgiStatus::Invalid;
    };
    let Ok(path) = core::str::from_utf8(path_b) else {
        return AsgiStatus::Invalid;
    };
    let Ok(domain) = core::str::from_utf8(domain_b) else {
        return AsgiStatus::Invalid;
    };

    let mut builder = cookie::Cookie::build((name.to_owned(), value.to_owned()));
    if !path.is_empty() {
        builder = builder.path(path.to_owned());
    }
    if !domain.is_empty() {
        builder = builder.domain(domain.to_owned());
    }
    if spec.has_max_age != 0 {
        builder = builder.max_age(cookie::time::Duration::seconds(spec.max_age_secs));
    }
    if spec.has_expires != 0 {
        let Ok(dt) = cookie::time::OffsetDateTime::from_unix_timestamp(spec.expires_unix_secs)
        else {
            return AsgiStatus::Invalid;
        };
        builder = builder.expires(dt);
    }
    if spec.secure != 0 {
        builder = builder.secure(true);
    }
    if spec.http_only != 0 {
        builder = builder.http_only(true);
    }
    if spec.partitioned != 0 {
        builder = builder.partitioned(true);
    }
    builder = match spec.same_site {
        ASGI_SAMESITE_UNSET => builder,
        ASGI_SAMESITE_LAX => builder.same_site(cookie::SameSite::Lax),
        ASGI_SAMESITE_STRICT => builder.same_site(cookie::SameSite::Strict),
        ASGI_SAMESITE_NONE => builder.same_site(cookie::SameSite::None),
        _ => return AsgiStatus::Config,
    };
    let built = builder.build();
    let reply_cookie = if spec.is_deletion != 0 {
        ReplyCookie::deletion(built)
    } else {
        ReplyCookie::new(built)
    };
    let Ok(reply_cookie) = reply_cookie else {
        return AsgiStatus::Invalid;
    };
    unsafe {
        write_bytes_to_out_buf(
            reply_cookie.as_header_value().as_bytes(),
            out_ptr,
            out_cap,
            out_len,
        )
    }
}

/// Render an RFC 9457 JSON problem payload directly into `out_ptr[..out_cap]` via
/// `ProblemStatus::new` and `HttpProblem::write_json` (2-phase exact regional sizing).
///
/// # Safety
/// All slices inside `spec` and writable `out_ptr` (`out_cap` bytes) / `out_len` must be valid.
pub unsafe fn render_problem_to_buf(
    spec: &CAsgiProblemSpec,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> AsgiStatus {
    let Ok(code) = StatusCode::from_u16(spec.status) else {
        return AsgiStatus::Invalid;
    };
    let Ok(status) = ProblemStatus::new(code) else {
        return AsgiStatus::Invalid;
    };
    let Some(type_b) = (unsafe { spec.type_uri.as_bytes() }) else {
        return AsgiStatus::Invalid;
    };
    let Some(title_b) = (unsafe { spec.title.as_bytes() }) else {
        return AsgiStatus::Invalid;
    };
    let Ok(type_uri) = core::str::from_utf8(type_b) else {
        return AsgiStatus::Invalid;
    };
    let Ok(title) = core::str::from_utf8(title_b) else {
        return AsgiStatus::Invalid;
    };
    let detail = if spec.has_detail != 0 {
        let Some(b) = (unsafe { spec.detail.as_bytes() }) else {
            return AsgiStatus::Invalid;
        };
        let Ok(s) = core::str::from_utf8(b) else {
            return AsgiStatus::Invalid;
        };
        Some(s.to_owned())
    } else {
        None
    };
    let instance = if spec.has_instance != 0 {
        let Some(b) = (unsafe { spec.instance.as_bytes() }) else {
            return AsgiStatus::Invalid;
        };
        let Ok(s) = core::str::from_utf8(b) else {
            return AsgiStatus::Invalid;
        };
        Some(s.to_owned())
    } else {
        None
    };
    let problem = HttpProblem {
        type_uri: type_uri.to_owned(),
        title: title.to_owned(),
        status,
        detail,
        instance,
    };
    let mut writer = unsafe { BoundedSliceWriter::from_raw(out_ptr, out_cap) };
    if problem.write_json(&mut writer).is_err() {
        return AsgiStatus::Invalid;
    }
    if !out_len.is_null() {
        // SAFETY: caller supplied writable `out_len`.
        unsafe { out_len.write(writer.written) };
    }
    if writer.overflowed {
        AsgiStatus::MemoryTooLarge
    } else {
        AsgiStatus::Ok
    }
}

/// Render an RFC 9457 JSON validation problem directly into `out_ptr[..out_cap]` via
/// `ProblemStatus::new` and `ValidationProblem::write_json` (2-phase exact regional sizing).
///
/// # Safety
/// `spec.entries` (when `entry_count > 0`) and writable `out_ptr`/`out_len` must be valid.
pub unsafe fn render_validation_problem_to_buf(
    spec: &CAsgiValidationProblemSpec,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> AsgiStatus {
    let Ok(code) = StatusCode::from_u16(spec.status) else {
        return AsgiStatus::Invalid;
    };
    let Ok(status) = ProblemStatus::new(code) else {
        return AsgiStatus::Invalid;
    };
    let Some(title_b) = (unsafe { spec.title.as_bytes() }) else {
        return AsgiStatus::Invalid;
    };
    let Ok(title) = core::str::from_utf8(title_b) else {
        return AsgiStatus::Invalid;
    };
    if spec.entry_count > 0 && spec.entries.is_null() {
        return AsgiStatus::Invalid;
    }
    let mut errors: BTreeMap<String, Vec<String>> = BTreeMap::new();
    if spec.entry_count > 0 {
        // SAFETY: validated non-null for `spec.entry_count > 0`.
        let entries: &[CAsgiValidationErrorEntry] =
            unsafe { core::slice::from_raw_parts(spec.entries, spec.entry_count) };
        for entry in entries {
            let Some(field_b) = (unsafe { entry.field.as_bytes() }) else {
                return AsgiStatus::Invalid;
            };
            let Some(msg_b) = (unsafe { entry.message.as_bytes() }) else {
                return AsgiStatus::Invalid;
            };
            let Ok(field) = core::str::from_utf8(field_b) else {
                return AsgiStatus::Invalid;
            };
            let Ok(msg) = core::str::from_utf8(msg_b) else {
                return AsgiStatus::Invalid;
            };
            errors
                .entry(field.to_owned())
                .or_default()
                .push(msg.to_owned());
        }
    }
    let problem = ValidationProblem {
        status,
        title: title.to_owned(),
        errors,
    };
    let mut writer = unsafe { BoundedSliceWriter::from_raw(out_ptr, out_cap) };
    if problem.write_json(&mut writer).is_err() {
        return AsgiStatus::Invalid;
    }
    if !out_len.is_null() {
        // SAFETY: caller supplied writable `out_len`.
        unsafe { out_len.write(writer.written) };
    }
    if writer.overflowed {
        AsgiStatus::MemoryTooLarge
    } else {
        AsgiStatus::Ok
    }
}

/// Commit a file-range response directly via untouched `effect_server::Reply::file_path`.
///
/// Delegates RFC 9110 `Range`, `If-Range`, `206 Partial Content`, `416 Range Not Satisfiable`,
/// `Content-Range`, `Accept-Ranges: bytes`, optional `ResourceValidators` (`304`/`412`), `HEAD`
/// suppression, and bounded streaming to `effect_server`.
///
/// # Safety
/// All slices, `spec.headers` (when `header_count > 0`), and optional `spec.validators` must be valid.
pub unsafe fn send_file_range_on_http(
    http: &HttpInvocation,
    spec: &CAsgiFileRangeSpec,
) -> AsgiStatus {
    let Some(path_b) = (unsafe { spec.path.as_bytes() }) else {
        return AsgiStatus::Invalid;
    };
    let Ok(path_str) = core::str::from_utf8(path_b) else {
        return AsgiStatus::Invalid;
    };
    if path_str.is_empty() {
        return AsgiStatus::Invalid;
    }
    let Some(ct_b) = (unsafe { spec.content_type.as_bytes() }) else {
        return AsgiStatus::Invalid;
    };
    let Ok(ct_str) = core::str::from_utf8(ct_b) else {
        return AsgiStatus::Invalid;
    };
    if media_parts(ct_str).is_err() {
        return AsgiStatus::Invalid;
    }
    let Ok(media) = HeaderValue::from_bytes(ct_b) else {
        return AsgiStatus::Invalid;
    };
    let Ok(max_fields) = usize::try_from(http.capacities().max_response_header_fields) else {
        return AsgiStatus::Config;
    };
    let Ok(max_bytes) = usize::try_from(http.capacities().max_response_header_bytes) else {
        return AsgiStatus::Config;
    };
    let extra_headers = match unsafe {
        parse_and_validate_headers(
            spec.headers,
            spec.header_count,
            max_fields,
            max_bytes,
            OutputLimit::HeadFields,
            OutputLimit::HeadBytes,
        )
    } {
        Ok(h) => h,
        Err(st) => return st,
    };
    let validators = if spec.validators.is_null() {
        None
    } else {
        // SAFETY: validated non-null pointer to `CAsgiValidators`.
        match unsafe { parse_validators(&*spec.validators) } {
            Ok(v) => Some(v),
            Err(st) => return st,
        }
    };

    let mut file_reply: Reply<AsgiBridgeError, AsgiBridgeEnv> =
        reply! { file_path(PathBuf::from(path_str), media), };
    let mut current_name: Option<HeaderName> = None;
    for (maybe_name, value) in extra_headers {
        if let Some(name) = maybe_name {
            current_name = Some(name);
        }
        if let Some(name) = current_name.as_ref() {
            file_reply = reply! {
                append_header(name.clone(), value),
                source(file_reply),
            };
        }
    }
    if let Some(v) = validators {
        file_reply = reply! {
            validators(v),
            source(file_reply),
        };
    }
    http.commit_reply(file_reply)
}

/// Parse and validate `CAsgiSsePolicy` into `effect_server::SsePolicy` (zero silent clamps).
///
/// # Errors
/// Returns `AsgiStatus::Config` if `frame_bytes` or `cursor_bytes` is zero.
pub fn parse_sse_policy(raw: &CAsgiSsePolicy) -> Result<SsePolicy, AsgiStatus> {
    Ok(SsePolicy {
        frame_bytes: NonZeroUsize::new(raw.frame_bytes).ok_or(AsgiStatus::Config)?,
        cursor_bytes: NonZeroUsize::new(raw.cursor_bytes).ok_or(AsgiStatus::Config)?,
    })
}

/// Parse a `CAsgiSseRecord` into `effect_server::SseRecord`.
///
/// # Errors
/// Returns `AsgiStatus::Invalid` for null slice data or invalid UTF-8.
///
/// # Safety
/// All slices inside `raw` must reference readable bytes for the duration of the call.
pub unsafe fn parse_sse_record(raw: &CAsgiSseRecord) -> Result<SseRecord, AsgiStatus> {
    let event = if raw.has_event != 0 {
        let b = unsafe { raw.event.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        Some(
            core::str::from_utf8(b)
                .map_err(|_| AsgiStatus::Invalid)?
                .to_owned(),
        )
    } else {
        None
    };
    let id = if raw.has_id != 0 {
        let b = unsafe { raw.id.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        Some(
            core::str::from_utf8(b)
                .map_err(|_| AsgiStatus::Invalid)?
                .to_owned(),
        )
    } else {
        None
    };
    let retry = if raw.has_retry != 0 {
        Some(Duration::from_millis(raw.retry_ms))
    } else {
        None
    };
    let data_b = unsafe { raw.data.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
    let data = core::str::from_utf8(data_b)
        .map_err(|_| AsgiStatus::Invalid)?
        .to_owned();
    Ok(SseRecord {
        event,
        id,
        retry,
        data,
    })
}

/// Extract and validate `Last-Event-ID` from `request` delegating directly to
/// `effect_server::sse_cursor`.
///
/// # Safety
/// Writable `out_ptr` (`out_cap` bytes), `out_len`, `out_present`, and `out_detail` must be valid.
pub unsafe fn read_sse_cursor_to_buf(
    request: &Request,
    raw_policy: &CAsgiSsePolicy,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_present: *mut u8,
    out_detail: *mut u8,
) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    if !out_present.is_null() {
        // SAFETY: caller supplied writable `out_present`.
        unsafe { out_present.write(0) };
    }
    let policy = match parse_sse_policy(raw_policy) {
        Ok(p) => p,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_CONFIG) };
            return st;
        }
    };
    match sse_cursor(request, policy) {
        Ok(Some(cursor)) => {
            if !out_present.is_null() {
                unsafe { out_present.write(1) };
            }
            unsafe { write_bytes_to_out_buf(cursor.as_bytes(), out_ptr, out_cap, out_len) }
        }
        Ok(None) => {
            if !out_len.is_null() {
                unsafe { out_len.write(0) };
            }
            AsgiStatus::Ok
        }
        Err(err) => {
            let (st, det) = classify_input_error(&err);
            unsafe { write_detail(out_detail, det) };
            st
        }
    }
}

/// Encode an SSE record directly into caller's regional buffer via
/// `SseRecord::{prepared_len, prepared_encode}` (zero intermediate heap allocation).
///
/// # Safety
/// All slices inside `raw_record` and writable `out_ptr`/`out_len`/`out_detail` must be valid.
pub unsafe fn encode_sse_record_to_buf(
    raw_record: &CAsgiSseRecord,
    raw_policy: &CAsgiSsePolicy,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    let policy = match parse_sse_policy(raw_policy) {
        Ok(p) => p,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_CONFIG) };
            return st;
        }
    };
    let record = match unsafe { parse_sse_record(raw_record) } {
        Ok(r) => r,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return st;
        }
    };
    let len = match record.prepared_len(policy) {
        Ok(n) => n,
        Err(err) => {
            let (st, det) = classify_input_error(&err);
            unsafe { write_detail(out_detail, det) };
            return st;
        }
    };
    if !out_len.is_null() {
        // SAFETY: caller supplied writable `out_len`.
        unsafe { out_len.write(len) };
    }
    if len == 0 {
        return AsgiStatus::Ok;
    }
    if out_ptr.is_null() || out_cap < len {
        return AsgiStatus::MemoryTooLarge;
    }
    // SAFETY: validated non-null and `out_cap >= len`.
    let dst = unsafe { core::slice::from_raw_parts_mut(out_ptr, len) };
    match record.prepared_encode(dst) {
        Ok(()) => AsgiStatus::Ok,
        Err(err) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_MEMORY) };
            AsgiStatus::from_memory(err)
        }
    }
}

/// Frame and send one SSE event over `http`'s backpressured response body channel.
///
/// Uses `SseRecord::{prepared_len, prepared_encode}` directly into consumer's `REGION_BODIES` /
/// `PreparedNativeBytesPool` (zero global-heap SSE frame allocation).
///
/// # Safety
/// All slices inside `raw_record` and optional `out_detail` must be valid.
pub unsafe fn send_http_sse_event(
    http: &HttpInvocation,
    raw_record: &CAsgiSseRecord,
    raw_policy: &CAsgiSsePolicy,
    more_body: bool,
    out_detail: *mut u8,
) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    let policy = match parse_sse_policy(raw_policy) {
        Ok(p) => p,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_CONFIG) };
            return st;
        }
    };
    let record = match unsafe { parse_sse_record(raw_record) } {
        Ok(r) => r,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return st;
        }
    };
    let len = match record.prepared_len(policy) {
        Ok(n) => n,
        Err(err) => {
            let (st, det) = classify_input_error(&err);
            unsafe { write_detail(out_detail, det) };
            return st;
        }
    };
    let mut failure_detail = ASGI_INPUT_ERR_NONE;
    let status = http.send_encoded_body_chunk(more_body, || {
        if len == 0 {
            return Ok(Bytes::new());
        }
        let Ok(layout) = Layout::array::<u8>(len) else {
            failure_detail = ASGI_INPUT_ERR_INVALID;
            return Err(AsgiStatus::Invalid);
        };
        let allocator = http.memory().allocator(REGION_BODIES).map_err(|err| {
            failure_detail = ASGI_INPUT_ERR_MEMORY;
            AsgiStatus::from_memory(err)
        })?;
        let mut scratch = allocator.allocate_bytes(layout).map_err(|err| {
            failure_detail = ASGI_INPUT_ERR_MEMORY;
            AsgiStatus::from_memory(err)
        })?;
        record.prepared_encode(&mut scratch).map_err(|err| {
            failure_detail = ASGI_INPUT_ERR_MEMORY;
            AsgiStatus::from_memory(err)
        })?;
        if let Some(pool) = http.native_bytes_pool()
            && usize::try_from(http.capacities().native_bytes_per_buffer)
                .is_ok_and(|cap| len <= cap)
        {
            match pool.try_copy(&scratch) {
                Ok(bytes) => return Ok(bytes),
                Err(err) => {
                    if !matches!(
                        err,
                        MemoryError::Busy | MemoryError::NoSlot | MemoryError::ValueTooLarge { .. }
                    ) {
                        failure_detail = ASGI_INPUT_ERR_MEMORY;
                        return Err(AsgiStatus::from_memory(err));
                    }
                }
            }
        }
        Ok(Bytes::from_owner(RegionalSseBytes(scratch)))
    });
    if failure_detail != ASGI_INPUT_ERR_NONE {
        unsafe { write_detail(out_detail, failure_detail) };
    }
    status
}
