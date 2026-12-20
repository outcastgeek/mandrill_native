//! Zero-JSON C-ABI entrypoints for `crates/effect_server` (`http`), `crates/effect_html` (`html`),
//! and `crates/effect_server_web` (`web`).

use crate::abi::{
    MandrillBorrowedSlice, MandrillDatastarMode, MandrillEvent, MandrillEventKind,
    MandrillHeaderPair, MandrillHttpRequestHead, MandrillHttpResponseHead,
    MandrillPipelineStageSpec, MandrillRouteSpec, MandrillRuntime, MandrillStatus,
    MandrillWebSecurityConfig,
};
use crate::c_api_core::{
    borrow_runtime, read_bytes, read_utf8, write_out_bytes, write_two_out_bytes,
};
use crate::event_ring::EventRing;
use core::time::Duration;
use native_interop::catch_ffi;
use std::net::SocketAddr;
use std::sync::Arc;

/// Parse a C-ABI `u32` discriminant into [`MandrillDatastarMode`].
const fn parse_datastar_mode(raw: u32) -> Result<MandrillDatastarMode, MandrillStatus> {
    match raw {
        0 => Ok(MandrillDatastarMode::Outer),
        1 => Ok(MandrillDatastarMode::Inner),
        2 => Ok(MandrillDatastarMode::Replace),
        3 => Ok(MandrillDatastarMode::Prepend),
        4 => Ok(MandrillDatastarMode::Append),
        5 => Ok(MandrillDatastarMode::Before),
        6 => Ok(MandrillDatastarMode::After),
        7 => Ok(MandrillDatastarMode::Remove),
        _ => Err(MandrillStatus::InvalidArg),
    }
}

/// Register a reversible `crates/effect_server::Route` on the HTTP server state.
///
/// # Safety
/// `runtime` and `spec` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_register_route(
    runtime: *mut MandrillRuntime,
    spec: *const MandrillRouteSpec,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if spec.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        // SAFETY: `spec` non-null; caller guarantees valid borrowed slices during call.
        Ok(match unsafe { http.register_route(&*spec) } {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Generate an RFC 3986 percent-encoded reverse URL for a named route.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_reverse_route(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    params_ptr: *const MandrillHeaderPair,
    param_count: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let mut owned_params: Vec<(String, String)> = Vec::with_capacity(param_count);
        if param_count > 0 {
            if params_ptr.is_null() {
                return Ok(MandrillStatus::InvalidArg.as_i32());
            }
            // SAFETY: caller guarantees `params_ptr` readable for `param_count` entries.
            let slice = unsafe { core::slice::from_raw_parts(params_ptr, param_count) };
            for pair in slice {
                // SAFETY: caller guarantees valid borrowed slices.
                let Ok(kb) = (unsafe { pair.name.as_slice() }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                let Ok(vb) = (unsafe { pair.value.as_slice() }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                let (Ok(k), Ok(v)) = (core::str::from_utf8(kb), core::str::from_utf8(vb)) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                owned_params.push((k.to_owned(), v.to_owned()));
            }
        }
        let param_refs: Vec<(&str, &str)> = owned_params
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        match http.reverse_url(name, &param_refs, &[], None, None) {
            Ok(url) => Ok(unsafe { write_out_bytes(url.as_bytes(), out_ptr, out_cap, out_len) }.as_i32()),
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Register a Layer-1 `crates/effect_server::Pipeline` stage (`Before`/`Preconditions`/`After`/`OnExit`).
///
/// # Safety
/// `runtime` and `spec` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_register_pipeline_stage(
    runtime: *mut MandrillRuntime,
    spec: *const MandrillPipelineStageSpec,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if spec.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        // SAFETY: `spec` non-null; caller guarantees valid slices during call.
        Ok(match unsafe { http.register_pipeline_stage(&*spec) } {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Bind and start the Tokio HTTP/1.1 + WebSocket listener (pushing requests onto `EventRing`).
///
/// # Safety
/// `runtime`, `addr_ptr`, and `out_bound_port` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_start_listener(
    runtime: *mut MandrillRuntime,
    addr_ptr: *const u8,
    addr_len: usize,
    out_bound_port: *mut u16,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(raw_addr) = (unsafe { read_utf8(addr_ptr, addr_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(addr) = raw_addr.parse::<SocketAddr>() else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(http), Some(env), Some(rt)) = (
            inner.http.as_ref(),
            inner.env.as_ref(),
            inner.tokio_owner.as_ref(),
        ) else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        match http.start_listener(Arc::clone(env), rt, addr) {
            Ok(bound) => {
                if !out_bound_port.is_null() {
                    // SAFETY: checked non-null above.
                    unsafe {
                        out_bound_port.write(bound.port());
                    }
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Inject an in-process synthetic HTTP request through Layer-1 `Pipeline` onto `EventRing`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_inject_synthetic_request(
    runtime: *mut MandrillRuntime,
    method_ptr: *const u8,
    method_len: usize,
    path_ptr: *const u8,
    path_len: usize,
    query_ptr: *const u8,
    query_len: usize,
    headers_ptr: *const MandrillHeaderPair,
    header_count: usize,
    body_ptr: *const u8,
    body_len: usize,
    out_request_id: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_request_id.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let (Some(http), Some(env)) = (inner.http.as_ref(), inner.env.as_ref()) else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(method) = (unsafe { read_utf8(method_ptr, method_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(path) = (unsafe { read_utf8(path_ptr, path_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(query) = (unsafe { read_utf8(query_ptr, query_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(body) = (unsafe { read_bytes(body_ptr, body_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let mut hdrs: Vec<(String, String)> = Vec::with_capacity(header_count);
        if header_count > 0 {
            if headers_ptr.is_null() {
                return Ok(MandrillStatus::InvalidArg.as_i32());
            }
            // SAFETY: caller guarantees `headers_ptr` readable for `header_count` entries.
            let slice = unsafe { core::slice::from_raw_parts(headers_ptr, header_count) };
            for pair in slice {
                // SAFETY: caller guarantees valid slices.
                let Ok(kb) = (unsafe { pair.name.as_slice() }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                let Ok(vb) = (unsafe { pair.value.as_slice() }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                let Ok(k) = core::str::from_utf8(kb) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                let Ok(v) = core::str::from_utf8(vb) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                hdrs.push((k.to_owned(), v.to_owned()));
            }
        }
        let hdr_refs: Vec<(&str, &str)> = hdrs
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        match http.inject_synthetic_request(env, method, path, query, &hdr_refs, body) {
            Ok(req_id) => {
                // SAFETY: `out_request_id` checked non-null.
                unsafe {
                    out_request_id.write(req_id);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Borrow zero-JSON [`MandrillHttpRequestHead`] for an active `request_id`.
///
/// # Safety
/// `runtime` and `out_head` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_request_head(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    out_head: *mut MandrillHttpRequestHead,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_head.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        match http.request_head(request_id) {
            Ok(head) => {
                // SAFETY: `out_head` validated non-null.
                unsafe {
                    out_head.write(head);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Borrow header at `index` for an active `request_id`.
///
/// # Safety
/// `runtime` and `out_pair` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_request_header(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    index: u32,
    out_pair: *mut MandrillHeaderPair,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_pair.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        match http.request_header(request_id, index) {
            Ok(pair) => {
                // SAFETY: `out_pair` validated non-null.
                unsafe {
                    out_pair.write(pair);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Copy a matched route capture parameter (`{param}`) for `request_id` into `out_ptr`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_request_route_param(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match http.request_capture(request_id, key) {
            Ok(borrowed) => {
                // SAFETY: capture backed by active request entry.
                let Ok(slice) = (unsafe { borrowed.as_slice() }) else {
                    return Ok(MandrillStatus::InternalDefect.as_i32());
                };
                Ok(unsafe { write_out_bytes(slice, out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Copy the inbound HTTP request body for `request_id` into `out_ptr`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_request_body(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        match http.request_body(request_id) {
            Ok(borrowed) => {
                // SAFETY: body backed by active request entry.
                let Ok(slice) = (unsafe { borrowed.as_slice() }) else {
                    return Ok(MandrillStatus::InternalDefect.as_i32());
                };
                Ok(unsafe { write_out_bytes(slice, out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// RFC 3986 percent-encode one URL component (`0` = segment, `1` = query part, `2` = fragment).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_encode_url_part(
    mode: u32,
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates input pointer and length.
        let Ok(input) = (unsafe { read_utf8(in_ptr, in_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match crate::http::encode_url_part(mode, input) {
            Ok(encoded) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(encoded.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Assemble an RFC 3986 URL from optional validated authority (`scheme://host[:port]`),
/// `base_path`, optional query pairs, and optional `#anchor`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_format_url(
    base_ptr: *const u8,
    base_len: usize,
    query_ptr: *const MandrillHeaderPair,
    query_count: usize,
    anchor_ptr: *const u8,
    anchor_len: usize,
    scheme_ptr: *const u8,
    scheme_len: usize,
    host_ptr: *const u8,
    host_len: usize,
    port: u16,
    has_port: u8,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates string pointers and declared lengths.
        let Ok(base_path) = (unsafe { read_utf8(base_ptr, base_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(anchor_raw) = (unsafe { read_utf8(anchor_ptr, anchor_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(scheme_raw) = (unsafe { read_utf8(scheme_ptr, scheme_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(host_raw) = (unsafe { read_utf8(host_ptr, host_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let mut owned_query: Vec<(String, String)> = Vec::with_capacity(query_count);
        if query_count > 0 {
            if query_ptr.is_null() {
                return Ok(MandrillStatus::InvalidArg.as_i32());
            }
            // SAFETY: caller guarantees `query_ptr` readable for `query_count` entries.
            let slice = unsafe { core::slice::from_raw_parts(query_ptr, query_count) };
            for pair in slice {
                // SAFETY: caller guarantees valid borrowed slices.
                let Ok(kb) = (unsafe { pair.name.as_slice() }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                let Ok(vb) = (unsafe { pair.value.as_slice() }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                let (Ok(k), Ok(v)) = (core::str::from_utf8(kb), core::str::from_utf8(vb)) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                owned_query.push((k.to_owned(), v.to_owned()));
            }
        }
        let query_refs: Vec<(&str, &str)> = owned_query
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        let anchor = (!anchor_raw.is_empty()).then_some(anchor_raw);
        let auth = if scheme_raw.is_empty() && host_raw.is_empty() && has_port == 0 {
            None
        } else {
            Some(crate::http::ReverseUrlAuthority {
                scheme: (!scheme_raw.is_empty()).then_some(scheme_raw),
                host: (!host_raw.is_empty()).then_some(host_raw),
                port: (has_port != 0).then_some(port),
            })
        };
        match crate::http::format_url(base_path, &query_refs, anchor, auth.as_ref()) {
            Ok(url) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(url.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Look up the first matching decoded parameter value from an RFC 3986 query string or
/// `application/x-www-form-urlencoded` body. Returns `MandrillStatus::NotFound` if absent.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_query_param(
    raw_ptr: *const u8,
    raw_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates string pointers and lengths.
        let Ok(raw) = (unsafe { read_utf8(raw_ptr, raw_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match crate::http::find_query_param(raw, key) {
            Ok(Some(val)) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(val.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Ok(None) => Ok(MandrillStatus::NotFound.as_i32()),
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Split and strictly percent-decode an RFC 3986 traversal path in Rust, returning a packed
/// `[count: u32 LE]([len: u32 LE][utf8 bytes])...` payload (supporting two-phase sizing).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_parse_traversal_segments(
    path_ptr: *const u8,
    path_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates string pointer and length.
        let Ok(path) = (unsafe { read_utf8(path_ptr, path_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match crate::http::parse_traversal_segments(path) {
            Ok(bytes) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(&bytes, out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Extract a named RFC 6265 cookie value from a raw `Cookie` header string in Rust.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_cookie_get(
    header_ptr: *const u8,
    header_len: usize,
    name_ptr: *const u8,
    name_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates string pointers and lengths.
        let Ok(header) = (unsafe { read_utf8(header_ptr, header_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(crate::http::find_cookie(header, name).map_or_else(
            || MandrillStatus::NotFound.as_i32(),
            // SAFETY: caller guarantees output buffer validity.
            |val| unsafe { write_out_bytes(val.as_bytes(), out_ptr, out_cap, out_len) }.as_i32(),
        ))
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Negotiate the winning offered `(media_type, media_subtype)` index per RFC 9110 §12.5.1.
/// Writes the winning 0-based index into `*out_index`, or `-1` when no offer is acceptable.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_negotiate_accept(
    accept_ptr: *const u8,
    accept_len: usize,
    offered_ptr: *const MandrillHeaderPair,
    offered_len: usize,
    out_index: *mut i64,
) -> i32 {
    catch_ffi(|| {
        if out_index.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: validates string slice.
        let Ok(accept) = (unsafe { read_utf8(accept_ptr, accept_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let mut offered: Vec<(&str, &str)> = Vec::with_capacity(offered_len);
        if offered_len > 0 {
            if offered_ptr.is_null() {
                return Ok(MandrillStatus::InvalidArg.as_i32());
            }
            // SAFETY: caller guarantees `offered_ptr` points to `offered_len` pairs.
            let slice = unsafe { core::slice::from_raw_parts(offered_ptr, offered_len) };
            for pair in slice {
                // SAFETY: validates slice pointers.
                let Ok(mt) = (unsafe { read_utf8(pair.name.data, pair.name.length) }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                let Ok(ms) = (unsafe { read_utf8(pair.value.data, pair.value.length) }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                offered.push((mt, ms));
            }
        }
        let winner = crate::http::negotiate_accept(accept, &offered)
            .and_then(|idx| i64::try_from(idx).ok())
            .unwrap_or(-1);
        // SAFETY: `out_index` validated non-null above.
        unsafe {
            out_index.write(winner);
        }
        Ok(MandrillStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Copy a single-call packed binary snapshot (`head` + `headers` + `captures` including `*traverse`
/// + `body`) for active `request_id` into `out_ptr` (supporting two-phase sizing).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_request_snapshot(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime pointer.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        match http.request_snapshot(request_id) {
            Ok(bytes) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(&bytes, out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Commit a linear HTTP response (`head` + `body`) for `request_id`, applying Layer-1 `After` stages.
///
/// # Safety
/// `runtime`, `head`, and `body_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_respond_bytes(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    head: *const MandrillHttpResponseHead,
    body_ptr: *const u8,
    body_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if head.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(body) = (unsafe { read_bytes(body_ptr, body_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        // SAFETY: `head` validated non-null; caller guarantees valid slices during call.
        Ok(match unsafe { http.commit_response(request_id, &*head, body) } {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Read the settled response produced for an in-process synthetic request.
///
/// Peeks non-destructively and removes the response ONLY when BOTH headers and body fit;
/// on `MemoryUnderbudget`, writes exact required lengths to `*out_headers_len` and `*out_body_len`
/// without dropping the response.
///
/// # Safety
/// All output pointers must be valid for their declared capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_read_synthetic_response(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    out_status: *mut u16,
    out_headers_ptr: *mut u8,
    out_headers_cap: usize,
    out_headers_len: *mut usize,
    out_body_ptr: *mut u8,
    out_body_cap: usize,
    out_body_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_status.is_null() || out_headers_len.is_null() || out_body_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let status = http.with_synthetic_response(request_id, |resp| {
            // SAFETY: `out_status` checked non-null.
            unsafe {
                out_status.write(resp.status_code);
            }
            let mut hdr_text = String::new();
            for (name, val) in &resp.headers {
                hdr_text.push_str(name);
                hdr_text.push_str(": ");
                hdr_text.push_str(val);
                hdr_text.push('\n');
            }
            // SAFETY: caller guarantees output buffers valid for declared capacities.
            unsafe {
                write_two_out_bytes(
                    hdr_text.as_bytes(),
                    out_headers_ptr,
                    out_headers_cap,
                    out_headers_len,
                    &resp.body,
                    out_body_ptr,
                    out_body_cap,
                    out_body_len,
                )
            }
        });
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Non-destructively peek and read a settled synthetic HTTP response with packed headers.
///
/// Writes binary-packed headers (`[count:u32_le]([klen:u32_le][k][vlen:u32_le][v])...`)
/// and body bytes, removing the response ONLY when BOTH headers and body fit.
///
/// # Safety
/// All output pointers must be valid for their declared capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_read_synthetic_response_packed(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    out_status: *mut u16,
    out_headers_ptr: *mut u8,
    out_headers_cap: usize,
    out_headers_len: *mut usize,
    out_body_ptr: *mut u8,
    out_body_cap: usize,
    out_body_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_status.is_null() || out_headers_len.is_null() || out_body_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let status = http.with_synthetic_response(request_id, |resp| {
            let Ok(packed_hdrs) = crate::http::pack_header_pairs(
                resp.headers.iter().map(|(k, v)| (k.as_str(), v.as_str())),
                resp.headers.len(),
            ) else {
                return MandrillStatus::InternalDefect;
            };
            // SAFETY: `out_status` checked non-null.
            unsafe {
                out_status.write(resp.status_code);
            }
            // SAFETY: caller guarantees output buffers valid for declared capacities.
            unsafe {
                write_two_out_bytes(
                    &packed_hdrs,
                    out_headers_ptr,
                    out_headers_cap,
                    out_headers_len,
                    &resp.body,
                    out_body_ptr,
                    out_body_cap,
                    out_body_len,
                )
            }
        });
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// `crates/effect_html` C-ABI Entrypoints
// ---------------------------------------------------------------------------

/// Acquire a bounded regional `HtmlSink` handle inside `REGION_HTML`.
///
/// When `max_bytes == 0`, derives the per-slot regional ceiling from verified
/// `inner.budget.html_bytes`; explicit `max_bytes > 0` is honored verbatim.
///
/// # Safety
/// `runtime` and `out_sink_id` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_create(
    runtime: *mut MandrillRuntime,
    max_bytes: usize,
    out_sink_id: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_sink_id.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let effective_max = if max_bytes == 0 {
            match inner.default_region_slot_cap(inner.budget.html_bytes) {
                Ok(cap) => cap,
                Err(status) => return Ok(status.as_i32()),
            }
        } else {
            max_bytes
        };
        match html.sink_acquire(effective_max) {
            Ok(id) => {
                // SAFETY: `out_sink_id` validated non-null.
                unsafe {
                    out_sink_id.write(id);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Open a validated HTML5/SVG start tag on `sink_id` (auto-closing any pending parent start tag).
///
/// # Safety
/// `runtime` and `tag_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_open_tag(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    tag_ptr: *const u8,
    tag_len: usize,
    is_void: u32,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(tag) = (unsafe { read_utf8(tag_ptr, tag_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if let Err(st) = html.sink_close_pending_open_tag(sink_id) {
            return Ok(st.as_i32());
        }
        if let Err(st) = html.sink_open_tag(sink_id, tag) {
            return Ok(st.as_i32());
        }
        if is_void != 0 {
            let _ = html.sink_finish_open_tag(sink_id, false);
        }
        Ok(MandrillStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Emit a validated, escaped HTML attribute onto the active start tag of `sink_id`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_attr(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    val_ptr: *const u8,
    val_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(val) = (unsafe { read_utf8(val_ptr, val_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(match html.sink_write_attr_escaped(sink_id, name, val) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Emit a URL-sanitized attribute (`href`/`src`/`action`) via `effect_html::security::is_safe_url`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_url_attr(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    url_ptr: *const u8,
    url_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(url) = (unsafe { read_utf8(url_ptr, url_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(match html.sink_write_safe_url_attr(sink_id, name, url) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Emit HTML-escaped text into `sink_id` via `effect_html::sink::HtmlSink::write_escaped_text`.
///
/// # Safety
/// `runtime` and `text_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_text(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    text_ptr: *const u8,
    text_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(text) = (unsafe { read_utf8(text_ptr, text_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if let Err(st) = html.sink_close_pending_open_tag(sink_id) {
            return Ok(st.as_i32());
        }
        Ok(match html.sink_write_text_escaped(sink_id, text) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Emit a validated closing HTML tag (`</tag>`) into `sink_id`.
///
/// # Safety
/// `runtime` and `tag_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_close_tag(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    tag_ptr: *const u8,
    tag_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(tag) = (unsafe { read_utf8(tag_ptr, tag_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if let Err(st) = html.sink_close_pending_open_tag(sink_id) {
            return Ok(st.as_i32());
        }
        Ok(match html.sink_close_tag(sink_id, tag) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Copy finalized HTML bytes from `sink_id` into `out_ptr` and release the regional sink.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_finish(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        if let Err(st) = html.sink_close_pending_open_tag(sink_id) {
            return Ok(st.as_i32());
        }
        let copied = match html.sink_bytes(sink_id) {
            Ok(borrowed) => {
                // SAFETY: backed by live regional sink during this call.
                let Ok(slice) = (unsafe { borrowed.as_slice() }) else {
                    return Ok(MandrillStatus::InternalDefect.as_i32());
                };
                unsafe { write_out_bytes(slice, out_ptr, out_cap, out_len) }
            }
            Err(status) => status,
        };
        if copied == MandrillStatus::Ok {
            let _ = html.sink_release(sink_id);
        }
        Ok(copied.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Begin an out-of-order HTML5 DSD Suspense stream with `boundary_count` slots.
///
/// # Safety
/// `runtime` and `out_stream_id` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_suspense_begin(
    runtime: *mut MandrillRuntime,
    boundary_count: u32,
    out_stream_id: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_stream_id.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        if inner.html.is_none() {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        }
        match inner.suspense_sessions.begin(boundary_count) {
            Ok(id) => {
                // SAFETY: `out_stream_id` validated non-null.
                unsafe {
                    out_stream_id.write(id);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit an async Suspense slot resolving on Tokio and posting `HtmlSuspenseSlotReady` onto `EventRing`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_suspense_submit_slot(
    runtime: *mut MandrillRuntime,
    stream_id: u64,
    op_id: u64,
    slot_index: u32,
    slot_name_ptr: *const u8,
    slot_name_len: usize,
    delay_ms: u64,
    body_text_ptr: *const u8,
    body_text_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(slot_name) = (unsafe { read_utf8(slot_name_ptr, slot_name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(body_text) = (unsafe { read_utf8(body_text_ptr, body_text_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(queue) = env.event_ring.try_clone_queue() else {
            return Ok(MandrillStatus::NoSlot.as_i32());
        };
        let Ok(cancel) = env.cancellation.try_clone() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let sessions = Arc::clone(&inner.suspense_sessions);
        let slot_owned = slot_name.to_owned();
        let body_owned = body_text.to_owned();
        let spawn_st = env.spawn_tracked(rt, async move {
            if delay_ms > 0 {
                let sleep_fut = core::pin::pin!(tokio::time::sleep(Duration::from_millis(delay_ms)));
                let cancel_fut = core::pin::pin!(cancel.cancelled());
                if matches!(
                    futures_util::future::select(cancel_fut, sleep_fut).await,
                    futures_util::future::Either::Left(_)
                ) {
                    return;
                }
            }
            let st = sessions.record_slot(stream_id, slot_index, slot_owned, body_owned);
            let ev = MandrillEvent {
                kind: MandrillEventKind::HtmlSuspenseSlotReady as u32,
                status: st.as_i32(),
                op_id,
                resource_id: stream_id,
                aux_id: u64::from(slot_index),
                flags: 0,
                payload_len: 0,
                payload_ptr: core::ptr::null(),
                trace_id_hi: 0,
                trace_id_lo: 0,
            };
            let _ = EventRing::push_async(queue, ev).await;
        });
        Ok(spawn_st.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Render all settled DSD Suspense slots strictly through `crates/effect_html::HtmlSink` & `shadow_root`.
///
/// Supports non-destructive two-phase sizing: removes `stream_id` ONLY when `write_out_bytes`
/// succeeds (`MandrillStatus::Ok`).
///
/// # Safety
/// All output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_suspense_finish(
    runtime: *mut MandrillRuntime,
    stream_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let entries = match inner.suspense_sessions.peek_slots(stream_id) {
            Ok(list) => list,
            Err(st) => return Ok(st.as_i32()),
        };
        let status = match html.render_standalone_suspense(&entries, out_cap) {
            Ok(Ok(buf)) => {
                // SAFETY: caller guarantees output buffer valid for `out_cap`.
                let st = unsafe { write_out_bytes(buf.as_slice(), out_ptr, out_cap, out_len) };
                drop(buf);
                st
            }
            Ok(Err(needed)) => {
                // SAFETY: `out_len` validated non-null above.
                unsafe {
                    out_len.write(needed);
                }
                MandrillStatus::MemoryUnderbudget
            }
            Err(st) => st,
        };
        if status == MandrillStatus::Ok
            && let Ok(session) = inner.suspense_sessions.take_session(stream_id)
        {
            let _ = session.expected_boundaries;
        }
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Format a Datastar v1 `datastar-patch-elements` SSE frame from `sink_id` into `out_ptr`.
///
/// Supports non-destructive two-phase sizing: releases `sink_id` ONLY when `write_out_bytes`
/// succeeds (`MandrillStatus::Ok`), matching `mandrill_html_sink_finish`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_datastar_patch_elements(
    runtime: *mut MandrillRuntime,
    selector_ptr: *const u8,
    selector_len: usize,
    mode: u32,
    sink_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(parsed_mode) = parse_datastar_mode(mode) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(sel) = (unsafe { read_utf8(selector_ptr, selector_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if parsed_mode != MandrillDatastarMode::Remove
            && let Err(st) = html.sink_close_pending_open_tag(sink_id)
        {
            return Ok(st.as_i32());
        }
        let selector_opt = if sel.is_empty() { None } else { Some(sel) };
        let st = match html.datastar_render_patch_elements(
            parsed_mode,
            selector_opt,
            0,
            sink_id,
            out_cap,
        ) {
            Ok(Ok(buf)) => {
                // SAFETY: caller guarantees output buffer valid for `out_cap`.
                let write_st =
                    unsafe { write_out_bytes(buf.as_slice(), out_ptr, out_cap, out_len) };
                drop(buf);
                write_st
            }
            Ok(Err(needed)) => {
                // SAFETY: `out_len` validated non-null above.
                unsafe {
                    out_len.write(needed);
                }
                MandrillStatus::MemoryUnderbudget
            }
            Err(err) => err,
        };
        if st == MandrillStatus::Ok && sink_id != 0 {
            let _ = html.sink_release(sink_id);
        }
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Format a Datastar v1 `datastar-patch-signals` SSE frame from verified JSON bytes into `out_ptr`.
///
/// Supports non-destructive two-phase sizing via `write_out_bytes`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_datastar_patch_signals(
    runtime: *mut MandrillRuntime,
    json_ptr: *const u8,
    json_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(json_bytes) = (unsafe { read_bytes(json_ptr, json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let st = match html.datastar_render_patch_signals(json_bytes, false, out_cap) {
            Ok(Ok(buf)) => {
                // SAFETY: caller guarantees output buffer valid for `out_cap`.
                let write_st =
                    unsafe { write_out_bytes(buf.as_slice(), out_ptr, out_cap, out_len) };
                drop(buf);
                write_st
            }
            Ok(Err(needed)) => {
                // SAFETY: `out_len` validated non-null above.
                unsafe {
                    out_len.write(needed);
                }
                MandrillStatus::MemoryUnderbudget
            }
            Err(err) => err,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// `crates/effect_server_web` C-ABI Entrypoints
// ---------------------------------------------------------------------------

/// Configure declarative Layer-1 web security (`CSP`, `HSTS`, `CORS`, static root, default locale).
///
/// # Safety
/// `runtime` and `config` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_configure(
    runtime: *mut MandrillRuntime,
    config: *const MandrillWebSecurityConfig,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if config.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        // SAFETY: `config` non-null; caller guarantees valid borrowed slices during call.
        Ok(match unsafe { web.configure_security(&*config) } {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Generate a fresh CSPRNG per-request CSP nonce and rendered `Content-Security-Policy` header.
///
/// Supports atomic two-phase sizing: if either output buffer is too small, sets BOTH
/// `*out_nonce_len` and `*out_header_len` and returns `MemoryUnderbudget` without mutating either
/// output buffer.
///
/// # Safety
/// All output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_generate_csp_header(
    runtime: *mut MandrillRuntime,
    out_nonce_ptr: *mut u8,
    out_nonce_cap: usize,
    out_nonce_len: *mut usize,
    out_header_ptr: *mut u8,
    out_header_cap: usize,
    out_header_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_nonce_len.is_null() || out_header_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        match web.generate_csp_nonce_and_header() {
            Ok((nonce, header)) => Ok(unsafe {
                write_two_out_bytes(
                    nonce.as_bytes(),
                    out_nonce_ptr,
                    out_nonce_cap,
                    out_nonce_len,
                    header.as_bytes(),
                    out_header_ptr,
                    out_header_cap,
                    out_header_len,
                )
            }
            .as_i32()),
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Verify whether `origin` is permitted by the configured Layer-1 `CORS` policy.
///
/// # Safety
/// `runtime` and `origin_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_check_cors_origin(
    runtime: *mut MandrillRuntime,
    origin_ptr: *const u8,
    origin_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(origin) = (unsafe { read_utf8(origin_ptr, origin_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(web.check_cors_origin(origin).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Register a localized message entry and atomically publish a new immutable `PinnedCatalog` generation.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_register(
    runtime: *mut MandrillRuntime,
    locale_ptr: *const u8,
    locale_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    message_ptr: *const u8,
    message_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(locale) = (unsafe { read_utf8(locale_ptr, locale_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(msg) = (unsafe { read_utf8(message_ptr, message_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if let Err(st) = web.register_catalog_entry(locale, key, msg) {
            return Ok(st.as_i32());
        }
        Ok(match web.publish_catalog_generation() {
            Ok(_) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Negotiate locale from `Accept-Language` against the active `PinnedCatalog` and format `key`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_translate(
    runtime: *mut MandrillRuntime,
    accept_language_ptr: *const u8,
    accept_language_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    out_locale_ptr: *mut u8,
    out_locale_cap: usize,
    out_locale_len: *mut usize,
    out_text_ptr: *mut u8,
    out_text_cap: usize,
    out_text_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(accept_lang) = (unsafe { read_utf8(accept_language_ptr, accept_language_len) })
        else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let accept_opt = if accept_lang.is_empty() {
            None
        } else {
            Some(accept_lang)
        };
        let (gen_id, resolved_locale) = match web.pin_request_locale(accept_opt, None) {
            Ok(pair) => pair,
            Err(st) => return Ok(st.as_i32()),
        };
        let text = match web.format_localized(gen_id, &resolved_locale, key, &[]) {
            Ok(t) => t,
            Err(st) => return Ok(st.as_i32()),
        };
        let st_loc = unsafe {
            write_out_bytes(
                resolved_locale.as_bytes(),
                out_locale_ptr,
                out_locale_cap,
                out_locale_len,
            )
        };
        if st_loc != MandrillStatus::Ok {
            return Ok(st_loc.as_i32());
        }
        Ok(unsafe {
            write_out_bytes(text.as_bytes(), out_text_ptr, out_text_cap, out_text_len)
        }
        .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Increment a named counter inside `WebSubsystemState`'s dedicated `prometheus::Registry`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_prometheus_inc_counter(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    help_ptr: *const u8,
    help_len: usize,
    delta: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(help) = (unsafe { read_utf8(help_ptr, help_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(match web.inc_custom_counter(name, help, delta) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Render the dedicated `prometheus::Registry` in Prometheus text exposition format.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_prometheus_scrape(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        match web.render_prometheus_text() {
            Ok(text) => {
                Ok(unsafe { write_out_bytes(text.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Begin a chunked streaming HTTP/SSE response for `request_id`.
///
/// # Safety
/// `runtime` and `head` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_stream_begin(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    head: *const MandrillHttpResponseHead,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if head.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        // SAFETY: `head` checked non-null; caller guarantees valid slices during call.
        Ok(match unsafe { http.stream_begin(request_id, &*head) } {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Push a body/SSE chunk onto an open streaming response for `request_id`.
///
/// # Safety
/// `runtime` and `data_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_stream_push_chunk(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(bytes) = (unsafe { read_bytes(data_ptr, data_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(match http.stream_push_chunk(request_id, bytes) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Finish an open streaming HTTP/SSE response for `request_id`.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_stream_finish(
    runtime: *mut MandrillRuntime,
    request_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointer.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        Ok(match http.stream_finish(request_id) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Emit a validated HTML5 boolean attribute onto the active open tag of `sink_id`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_bool_attr(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    name_ptr: *const u8,
    name_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(match html.sink_write_bool_attr(sink_id, name) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Emit breakout-escaped JSON bytes inside `<script type="application/json">` on `sink_id`.
///
/// # Safety
/// `runtime` and `json_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_raw_script_json(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    json_ptr: *const u8,
    json_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(json_bytes) = (unsafe { read_bytes(json_ptr, json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if let Err(st) = html.sink_close_pending_open_tag(sink_id) {
            return Ok(st.as_i32());
        }
        Ok(match html.sink_write_raw_script_json(sink_id, json_bytes) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Capture an atomic rollback checkpoint on `sink_id`.
///
/// # Safety
/// `runtime` and `out_cp` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_checkpoint(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    out_cp: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_cp.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        match html.sink_checkpoint(sink_id) {
            Ok(cp) => {
                // SAFETY: `out_cp` validated non-null.
                unsafe {
                    out_cp.write(cp);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Roll back `sink_id` to an earlier checkpoint `cp`.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_rollback(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    cp: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointer.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        Ok(match html.sink_rollback(sink_id, cp) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Explicitly release `sink_id` (e.g., on error unwinding without finishing).
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_release(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointer.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        Ok(match html.sink_release(sink_id) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Load a Vite `manifest.json` from `static_dir`.
///
/// # Safety
/// `runtime`, `dir_ptr`, and `out_count` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_load_vite_manifest(
    runtime: *mut MandrillRuntime,
    dir_ptr: *const u8,
    dir_len: usize,
    out_count: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(dir) = (unsafe { read_utf8(dir_ptr, dir_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match web.load_vite_manifest(dir) {
            Ok(cnt) => {
                if !out_count.is_null() {
                    // SAFETY: checked non-null.
                    unsafe {
                        out_count.write(cnt);
                    }
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Resolve a logical Vite entry key into its hashed asset path.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_resolve_vite_asset(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match web.resolve_vite_asset(key) {
            Ok(asset) => {
                Ok(unsafe { write_out_bytes(asset.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Read a path-safe static file with optional HTTP `Range` & `If-None-Match` (`ETag`) handling.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_read_static_file(
    runtime: *mut MandrillRuntime,
    rel_ptr: *const u8,
    rel_len: usize,
    range_ptr: *const u8,
    range_len: usize,
    inm_ptr: *const u8,
    inm_len: usize,
    out_status: *mut u16,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_status.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(rel) = (unsafe { read_utf8(rel_ptr, rel_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(range_raw) = (unsafe { read_utf8(range_ptr, range_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(inm_raw) = (unsafe { read_utf8(inm_ptr, inm_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let range_opt = (!range_raw.is_empty()).then_some(range_raw);
        let inm_opt = (!inm_raw.is_empty()).then_some(inm_raw);
        match web.read_static_file_range(rel, range_opt, inm_opt) {
            Ok(res) => {
                // SAFETY: `out_status` validated non-null.
                unsafe {
                    out_status.write(res.status_code);
                }
                let body_bytes = res.body.as_ref().map_or(&[][..], |buf| buf.as_slice());
                Ok(unsafe { write_out_bytes(body_bytes, out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write an escaped localized message directly from `PinnedCatalog` into an `effect_html` `HtmlSink`
/// with atomic `checkpoint`/`rollback` (zero intermediate Lisp string!).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_write_html_sink(
    runtime: *mut MandrillRuntime,
    accept_language_ptr: *const u8,
    accept_language_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    sink_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(web), Some(html)) = (inner.web.as_ref(), inner.html.as_ref()) else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(accept_lang) = (unsafe { read_utf8(accept_language_ptr, accept_language_len) })
        else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let accept_opt = (!accept_lang.is_empty()).then_some(accept_lang);
        let (gen_id, resolved_locale) = match web.pin_request_locale(accept_opt, None) {
            Ok(pair) => pair,
            Err(st) => return Ok(st.as_i32()),
        };
        if let Err(st) = html.sink_close_pending_open_tag(sink_id) {
            return Ok(st.as_i32());
        }
        Ok(match html.with_sink_mut(sink_id, |sink| {
            web.write_localized_into_html_sink(gen_id, &resolved_locale, key, &[], sink)
        }) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Emit explicitly attested trusted HTML markup into `sink_id` via `TrustedHtml::new`.
///
/// # Safety
/// `runtime` and `markup_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_sink_trusted(
    runtime: *mut MandrillRuntime,
    sink_id: u64,
    markup_ptr: *const u8,
    markup_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(markup) = (unsafe { read_utf8(markup_ptr, markup_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if let Err(st) = html.sink_close_pending_open_tag(sink_id) {
            return Ok(st.as_i32());
        }
        Ok(match html.sink_write_trusted(sink_id, markup) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Begin an HTTP-streamed out-of-order HTML5 DSD Suspense response on `request_id`.
///
/// Validates balanced `prefix_sink_id + suffix_sink_id` HTML5 markup, flushes `prefix` over
/// `HttpServerState`, and retains `suffix` in `REGION_HTML` until all `boundary_count` slots settle.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_http_suspense_begin(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    prefix_sink_id: u64,
    suffix_sink_id: u64,
    boundary_count: u32,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(html), Some(http)) = (inner.html.as_ref(), inner.http.as_ref()) else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        Ok(
            match html.suspense_begin(http, request_id, prefix_sink_id, suffix_sink_id, boundary_count) {
                Ok(()) => MandrillStatus::Ok.as_i32(),
                Err(st) => st.as_i32(),
            },
        )
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Resolve one slot on an HTTP-streamed HTML5 DSD Suspense response on `request_id`.
///
/// Writes `1` to `*out_finished` (when non-null) if all boundaries settled and the stream closed.
///
/// # Safety
/// `runtime`, `slot_name_ptr`, and optional `out_finished` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_http_suspense_resolve_slot(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    slot_name_ptr: *const u8,
    slot_name_len: usize,
    chunk_sink_id: u64,
    out_finished: *mut u32,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(html), Some(http)) = (inner.html.as_ref(), inner.http.as_ref()) else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(slot_name) = (unsafe { read_utf8(slot_name_ptr, slot_name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match html.suspense_resolve_slot(http, request_id, slot_name, chunk_sink_id) {
            Ok(finished) => {
                if !out_finished.is_null() {
                    // SAFETY: `out_finished` checked non-null.
                    unsafe {
                        out_finished.write(u32::from(finished));
                    }
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Abort an in-flight HTTP-streamed HTML5 DSD Suspense session on `request_id`.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_html_http_suspense_abort(
    runtime: *mut MandrillRuntime,
    request_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(html) = inner.html.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        html.suspense_abort(request_id);
        Ok(MandrillStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Read a path-safe static file with full RFC 9110 response metadata (`status`, `total_size`,
/// formatted `content-type`/`etag`/`cache-control`/`content-range` headers, and `body`).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_read_static_file_meta(
    runtime: *mut MandrillRuntime,
    rel_ptr: *const u8,
    rel_len: usize,
    range_ptr: *const u8,
    range_len: usize,
    inm_ptr: *const u8,
    inm_len: usize,
    out_status: *mut u16,
    out_total_size: *mut u64,
    out_headers_ptr: *mut u8,
    out_headers_cap: usize,
    out_headers_len: *mut usize,
    out_body_ptr: *mut u8,
    out_body_cap: usize,
    out_body_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_status.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(rel) = (unsafe { read_utf8(rel_ptr, rel_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(range_raw) = (unsafe { read_utf8(range_ptr, range_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(inm_raw) = (unsafe { read_utf8(inm_ptr, inm_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let range_opt = (!range_raw.is_empty()).then_some(range_raw);
        let inm_opt = (!inm_raw.is_empty()).then_some(inm_raw);
        match web.read_static_file_range(rel, range_opt, inm_opt) {
            Ok(res) => {
                // SAFETY: `out_status` validated non-null.
                unsafe {
                    out_status.write(res.status_code);
                }
                if !out_total_size.is_null() {
                    // SAFETY: `out_total_size` validated non-null.
                    unsafe {
                        out_total_size.write(res.total_size);
                    }
                }
                let hdr_text = res.format_response_headers();
                let body_bytes = res.body.as_ref().map_or(&[][..], |buf| buf.as_slice());
                let st_h = unsafe {
                    write_out_bytes(
                        hdr_text.as_bytes(),
                        out_headers_ptr,
                        out_headers_cap,
                        out_headers_len,
                    )
                };
                let st_b = unsafe {
                    write_out_bytes(body_bytes, out_body_ptr, out_body_cap, out_body_len)
                };
                if st_h != MandrillStatus::Ok {
                    return Ok(st_h.as_i32());
                }
                Ok(st_b.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Read an array of `MandrillHeaderPair` key/value pairs as borrowed UTF-8 tuples.
///
/// # Safety
/// If `len > 0`, `ptr` must point to `len` initialized [`MandrillHeaderPair`] structs with valid UTF-8 slices.
unsafe fn read_header_pair_args<'a>(
    ptr: *const MandrillHeaderPair,
    len: usize,
) -> Result<Vec<(&'a str, &'a str)>, MandrillStatus> {
    if len == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr` is valid for `len` entries.
    let pairs = unsafe { core::slice::from_raw_parts(ptr, len) };
    let mut out = Vec::with_capacity(len);
    for p in pairs {
        // SAFETY: validates slice pointers.
        let k = unsafe { read_utf8(p.name.data, p.name.length) }?;
        // SAFETY: validates slice pointers.
        let v = unsafe { read_utf8(p.value.data, p.value.length) }?;
        out.push((k, v));
    }
    Ok(out)
}

/// Validate CSRF same-origin (`Origin`/`Referer` URL authority matches `Host` header authority).
///
/// Returns `MandrillStatus::Ok` (0) on match or `MandrillStatus::Forbidden` (11) on mismatch.
///
/// # Safety
/// `host_ptr` and `origin_ptr` must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_check_same_origin(
    host_ptr: *const u8,
    host_len: usize,
    origin_ptr: *const u8,
    origin_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(host) = (unsafe { read_utf8(host_ptr, host_len) }) else {
            return Ok(MandrillStatus::Forbidden.as_i32());
        };
        // SAFETY: validates pointers.
        let Ok(origin) = (unsafe { read_utf8(origin_ptr, origin_len) }) else {
            return Ok(MandrillStatus::Forbidden.as_i32());
        };
        Ok(if crate::http::check_same_origin(host, origin) {
            MandrillStatus::Ok.as_i32()
        } else {
            MandrillStatus::Forbidden.as_i32()
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Stage one `(locale, key, message)` entry into the pending i18n batch without publishing yet.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_stage(
    runtime: *mut MandrillRuntime,
    locale_ptr: *const u8,
    locale_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    message_ptr: *const u8,
    message_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(locale) = (unsafe { read_utf8(locale_ptr, locale_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(msg) = (unsafe { read_utf8(message_ptr, message_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(match web.register_catalog_entry(locale, key, msg) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Atomically validate and publish all staged i18n catalog entries as ONE immutable generation.
///
/// # Safety
/// `out_generation_id` may be null or writable for one `u64`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_publish(
    runtime: *mut MandrillRuntime,
    out_generation_id: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        match web.publish_catalog_generation() {
            Ok(gen_id) => {
                if !out_generation_id.is_null() {
                    // SAFETY: checked non-null above.
                    unsafe {
                        out_generation_id.write(gen_id);
                    }
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Load all `<locale>.json` files from `dir_ptr` and atomically publish ONE immutable generation.
///
/// # Safety
/// `dir_ptr` must be valid for `dir_len`; output pointers may be null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_load_dir(
    runtime: *mut MandrillRuntime,
    dir_ptr: *const u8,
    dir_len: usize,
    out_generation_id: *mut u64,
    out_entry_count: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(dir) = (unsafe { read_utf8(dir_ptr, dir_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match web.load_i18n_directory(dir) {
            Ok((gen_id, count)) => {
                if !out_generation_id.is_null() {
                    // SAFETY: checked non-null above.
                    unsafe {
                        out_generation_id.write(gen_id);
                    }
                }
                if !out_entry_count.is_null() {
                    // SAFETY: checked non-null above.
                    unsafe {
                        out_entry_count.write(count);
                    }
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Pin a request ONCE to the active immutable i18n catalog generation and negotiate its locale tag.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_pin_request(
    runtime: *mut MandrillRuntime,
    accept_language_ptr: *const u8,
    accept_language_len: usize,
    explicit_locale_ptr: *const u8,
    explicit_locale_len: usize,
    out_generation_id: *mut u64,
    out_locale_ptr: *mut u8,
    out_locale_cap: usize,
    out_locale_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(accept_lang) = (unsafe { read_utf8(accept_language_ptr, accept_language_len) })
        else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(explicit_loc) = (unsafe { read_utf8(explicit_locale_ptr, explicit_locale_len) })
        else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let accept_opt = (!accept_lang.is_empty()).then_some(accept_lang);
        let explicit_opt = (!explicit_loc.is_empty()).then_some(explicit_loc);
        match web.pin_request_locale(accept_opt, explicit_opt) {
            Ok((gen_id, resolved_locale)) => {
                if !out_generation_id.is_null() {
                    // SAFETY: checked non-null above.
                    unsafe {
                        out_generation_id.write(gen_id);
                    }
                }
                Ok(unsafe {
                    write_out_bytes(
                        resolved_locale.as_bytes(),
                        out_locale_ptr,
                        out_locale_cap,
                        out_locale_len,
                    )
                }
                .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Format a localized message with named `{placeholder}` arguments against a pinned generation
/// (or active generation when `generation_id == 0`).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_translate_args(
    runtime: *mut MandrillRuntime,
    generation_id: u64,
    locale_or_accept_ptr: *const u8,
    locale_or_accept_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    args_ptr: *const MandrillHeaderPair,
    args_len: usize,
    out_locale_ptr: *mut u8,
    out_locale_cap: usize,
    out_locale_len: *mut usize,
    out_text_ptr: *mut u8,
    out_text_cap: usize,
    out_text_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(loc_raw) = (unsafe { read_utf8(locale_or_accept_ptr, locale_or_accept_len) })
        else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let args = match unsafe { read_header_pair_args(args_ptr, args_len) } {
            Ok(v) => v,
            Err(st) => return Ok(st.as_i32()),
        };
        let (eff_gen, resolved_locale) = if generation_id == 0 {
            let accept_opt = (!loc_raw.is_empty()).then_some(loc_raw);
            match web.pin_request_locale(accept_opt, None) {
                Ok(pair) => pair,
                Err(st) => return Ok(st.as_i32()),
            }
        } else {
            (generation_id, loc_raw.to_owned())
        };
        let text = match web.format_localized(eff_gen, &resolved_locale, key, &args) {
            Ok(t) => t,
            Err(st) => return Ok(st.as_i32()),
        };
        let st_loc = unsafe {
            write_out_bytes(
                resolved_locale.as_bytes(),
                out_locale_ptr,
                out_locale_cap,
                out_locale_len,
            )
        };
        let st_txt = unsafe {
            write_out_bytes(text.as_bytes(), out_text_ptr, out_text_cap, out_text_len)
        };
        if st_loc != MandrillStatus::Ok {
            return Ok(st_loc.as_i32());
        }
        Ok(st_txt.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write an HTML-escaped localized message with named `{placeholder}` arguments directly into
/// `sink_id` with atomic `checkpoint`/`rollback` (pins active generation when `generation_id == 0`).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_i18n_write_html_sink_args(
    runtime: *mut MandrillRuntime,
    generation_id: u64,
    locale_or_accept_ptr: *const u8,
    locale_or_accept_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    args_ptr: *const MandrillHeaderPair,
    args_len: usize,
    sink_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(web), Some(html)) = (inner.web.as_ref(), inner.html.as_ref()) else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(loc_raw) = (unsafe { read_utf8(locale_or_accept_ptr, locale_or_accept_len) })
        else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let args = match unsafe { read_header_pair_args(args_ptr, args_len) } {
            Ok(v) => v,
            Err(st) => return Ok(st.as_i32()),
        };
        let (eff_gen, resolved_locale) = if generation_id == 0 {
            let accept_opt = (!loc_raw.is_empty()).then_some(loc_raw);
            match web.pin_request_locale(accept_opt, None) {
                Ok(pair) => pair,
                Err(st) => return Ok(st.as_i32()),
            }
        } else {
            (generation_id, loc_raw.to_owned())
        };
        if let Err(st) = html.sink_close_pending_open_tag(sink_id) {
            return Ok(st.as_i32());
        }
        Ok(match html.with_sink_mut(sink_id, |sink| {
            web.write_localized_into_html_sink(eff_gen, &resolved_locale, key, &args, sink)
        }) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// Feature 1A HTTP / URL / Cookie / Form / Accept & Web / Locale / Static Pushdowns
// ---------------------------------------------------------------------------

/// Read an array of [`MandrillBorrowedSlice`] descriptors as borrowed UTF-8 string slices.
///
/// # Safety
/// If `len > 0`, `ptr` must point to `len` initialized [`MandrillBorrowedSlice`] structs whose
/// backing bytes are valid UTF-8 for the duration of this call.
unsafe fn read_borrowed_utf8_slices<'a>(
    ptr: *const MandrillBorrowedSlice,
    len: usize,
) -> Result<Vec<&'a str>, MandrillStatus> {
    if len == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr` is valid for `len` entries.
    let raw = unsafe { core::slice::from_raw_parts(ptr, len) };
    let mut out = Vec::with_capacity(len);
    for slice in raw {
        // SAFETY: validates slice pointer and UTF-8.
        let text = unsafe { read_utf8(slice.data, slice.length) }?;
        out.push(text);
    }
    Ok(out)
}

/// Generate a complete RFC 3986 reverse URL for a registered route (path captures + query pairs +
/// optional `#anchor` + optional `scheme://host[:port]`) in ONE FFI call.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_reverse_route_full(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    params_ptr: *const MandrillHeaderPair,
    param_count: usize,
    query_ptr: *const MandrillHeaderPair,
    query_count: usize,
    anchor_ptr: *const u8,
    anchor_len: usize,
    scheme_ptr: *const u8,
    scheme_len: usize,
    host_ptr: *const u8,
    host_len: usize,
    port: u16,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime pointer.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        // SAFETY: validates string pointers and lengths.
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let params = match unsafe { read_header_pair_args(params_ptr, param_count) } {
            Ok(v) => v,
            Err(st) => return Ok(st.as_i32()),
        };
        let query = match unsafe { read_header_pair_args(query_ptr, query_count) } {
            Ok(v) => v,
            Err(st) => return Ok(st.as_i32()),
        };
        let Ok(anchor_raw) = (unsafe { read_utf8(anchor_ptr, anchor_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(scheme_raw) = (unsafe { read_utf8(scheme_ptr, scheme_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(host_raw) = (unsafe { read_utf8(host_ptr, host_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let anchor = (!anchor_raw.is_empty()).then_some(anchor_raw);
        let auth = if scheme_raw.is_empty() && host_raw.is_empty() && port == 0 {
            None
        } else {
            Some(crate::http::ReverseUrlAuthority {
                scheme: (!scheme_raw.is_empty()).then_some(scheme_raw),
                host: (!host_raw.is_empty()).then_some(host_raw),
                port: (port != 0).then_some(port),
            })
        };
        match http.reverse_url(name, &params, &query, anchor, auth.as_ref()) {
            Ok(url) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(url.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Split `prefix` on `'/'`, append non-empty `segments`, RFC 3986 percent-encode each segment
/// with `SEGMENT`, and assemble the full URL (query + anchor + optional authority) in ONE FFI call.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_join_encoded_path(
    prefix_ptr: *const u8,
    prefix_len: usize,
    segments_ptr: *const MandrillBorrowedSlice,
    seg_count: usize,
    query_ptr: *const MandrillHeaderPair,
    query_count: usize,
    anchor_ptr: *const u8,
    anchor_len: usize,
    scheme_ptr: *const u8,
    scheme_len: usize,
    host_ptr: *const u8,
    host_len: usize,
    port: u16,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates string pointers and lengths.
        let Ok(prefix) = (unsafe { read_utf8(prefix_ptr, prefix_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let segments = match unsafe { read_borrowed_utf8_slices(segments_ptr, seg_count) } {
            Ok(v) => v,
            Err(st) => return Ok(st.as_i32()),
        };
        let query = match unsafe { read_header_pair_args(query_ptr, query_count) } {
            Ok(v) => v,
            Err(st) => return Ok(st.as_i32()),
        };
        let Ok(anchor_raw) = (unsafe { read_utf8(anchor_ptr, anchor_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(scheme_raw) = (unsafe { read_utf8(scheme_ptr, scheme_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(host_raw) = (unsafe { read_utf8(host_ptr, host_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let anchor = (!anchor_raw.is_empty()).then_some(anchor_raw);
        let auth = if scheme_raw.is_empty() && host_raw.is_empty() && port == 0 {
            None
        } else {
            Some(crate::http::ReverseUrlAuthority {
                scheme: (!scheme_raw.is_empty()).then_some(scheme_raw),
                host: (!host_raw.is_empty()).then_some(host_raw),
                port: (port != 0).then_some(port),
            })
        };
        match crate::http::join_encoded_path(prefix, &segments, &query, anchor, auth.as_ref()) {
            Ok(url) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(url.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Resolve and validate an HTTP authority (`"scheme://host[:port]"`) via `http::uri::Authority`.
///
/// Writes an empty string if no host and no explicit overrides are present; returns `InvalidArg`
/// if explicit scheme/port overrides are provided without any host or if host/scheme is invalid.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_resolve_authority(
    x_forwarded_host_ptr: *const u8,
    x_forwarded_host_len: usize,
    host_ptr: *const u8,
    host_len: usize,
    x_forwarded_proto_ptr: *const u8,
    x_forwarded_proto_len: usize,
    override_scheme_ptr: *const u8,
    override_scheme_len: usize,
    override_host_ptr: *const u8,
    override_host_len: usize,
    override_port: u16,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates input string pointers and lengths.
        let Ok(xf_host) = (unsafe { read_utf8(x_forwarded_host_ptr, x_forwarded_host_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(host) = (unsafe { read_utf8(host_ptr, host_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(xf_proto) = (unsafe { read_utf8(x_forwarded_proto_ptr, x_forwarded_proto_len) })
        else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(ov_scheme) = (unsafe { read_utf8(override_scheme_ptr, override_scheme_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(ov_host) = (unsafe { read_utf8(override_host_ptr, override_host_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match crate::http::resolve_authority(
            xf_host,
            host,
            xf_proto,
            ov_scheme,
            ov_host,
            override_port,
        ) {
            Ok(resolved) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(
                    unsafe { write_out_bytes(resolved.as_bytes(), out_ptr, out_cap, out_len) }
                        .as_i32(),
                )
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Extract a decoded form parameter from an `application/x-www-form-urlencoded` body after
/// checking RFC 9110 media type essence (case-insensitive, ignoring `; charset=...`).
///
/// Returns `MandrillStatus::NotFound` if the media type does not match or the key is absent.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_form_param(
    content_type_ptr: *const u8,
    content_type_len: usize,
    body_ptr: *const u8,
    body_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates input pointers and lengths.
        let Ok(content_type) = (unsafe { read_utf8(content_type_ptr, content_type_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(body_bytes) = (unsafe { read_bytes(body_ptr, body_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match crate::http::find_form_param(content_type, body_bytes, key) {
            Ok(Some(val)) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(val.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Ok(None) => Ok(MandrillStatus::NotFound.as_i32()),
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Check whether `media_type_str` (e.g., `"text/html; charset=utf-8"`) is acceptable under RFC 9110
/// `accept_header` using `negotiate_accept`, writing `1` (matched) or `0` (not matched) into
/// `*out_matched`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_accept_matches(
    accept_ptr: *const u8,
    accept_len: usize,
    media_type_ptr: *const u8,
    media_type_len: usize,
    out_matched: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if out_matched.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: validates string pointers and lengths.
        let Ok(accept) = (unsafe { read_utf8(accept_ptr, accept_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(media_type) = (unsafe { read_utf8(media_type_ptr, media_type_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match crate::http::accept_matches(accept, media_type) {
            Ok(matched) => {
                // SAFETY: `out_matched` validated non-null above.
                unsafe {
                    out_matched.write(u8::from(matched));
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Parse an RFC 6265 `Set-Cookie` header via `cookie::Cookie::parse` and write `"name=value"`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_parse_set_cookie_pair(
    set_cookie_ptr: *const u8,
    set_cookie_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates string pointer and length.
        let Ok(raw) = (unsafe { read_utf8(set_cookie_ptr, set_cookie_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match crate::http::parse_set_cookie_pair(raw) {
            Ok(pair) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(pair.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Canonicalize a BCP-47 / RFC 5646 locale tag (`language` lowercase, 4-char `Script` Titlecase,
/// 2-char / 3-digit `REGION` UPPERCASE, validated via `CultureId`).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_canonicalize_locale(
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates string pointer and length.
        let Ok(raw) = (unsafe { read_utf8(raw_ptr, raw_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match crate::web::canonicalize_locale(raw) {
            Ok(canon) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(unsafe { write_out_bytes(canon.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Extract the validated lowercase primary language subtag from a BCP-47 locale tag
/// (e.g., `"fr-CA"` -> `"fr"`, `"zh-Hant-TW"` -> `"zh"`).
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_culture_primary_subtag(
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates string pointer and length.
        let Ok(raw) = (unsafe { read_utf8(raw_ptr, raw_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match crate::web::culture_primary_subtag(raw) {
            Ok(primary) => {
                // SAFETY: caller guarantees output buffer validity.
                Ok(
                    unsafe { write_out_bytes(primary.as_bytes(), out_ptr, out_cap, out_len) }
                        .as_i32(),
                )
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Negotiate the winning canonical locale from an RFC 9110 `Accept-Language` header.
///
/// Honors descending `q=` quality weights against caller-provided `(candidate, canonical)` pairs,
/// matching exact tag first then primary subtag and falling back to `default_locale`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_negotiate_locale(
    accept_ptr: *const u8,
    accept_len: usize,
    supported_ptr: *const MandrillHeaderPair,
    supported_count: usize,
    default_ptr: *const u8,
    default_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates input pointers and lengths.
        let Ok(accept) = (unsafe { read_utf8(accept_ptr, accept_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let supported = match unsafe { read_header_pair_args(supported_ptr, supported_count) } {
            Ok(v) => v,
            Err(st) => return Ok(st.as_i32()),
        };
        let Ok(default_locale) = (unsafe { read_utf8(default_ptr, default_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let resolved = crate::web::negotiate_locale(accept, &supported, default_locale);
        // SAFETY: caller guarantees output buffer validity.
        Ok(unsafe { write_out_bytes(resolved.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Compute a strong RFC 9110 quoted `SHA-256` `ETag` (`"<64 hex>"`) over `body_ptr..body_len`.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_compute_etag(
    body_ptr: *const u8,
    body_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates input slice pointer and length.
        let Ok(body) = (unsafe { read_bytes(body_ptr, body_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let etag = crate::web::compute_strong_etag(body);
        // SAFETY: caller guarantees output buffer validity.
        Ok(unsafe { write_out_bytes(etag.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Evaluate RFC 9110 §13.1.2 `If-None-Match` (weak comparison) against `etag`, writing `1`
/// (matched) or `0` (not matched) into `*out_matched`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_if_none_match(
    header_ptr: *const u8,
    header_len: usize,
    etag_ptr: *const u8,
    etag_len: usize,
    out_matched: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if out_matched.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: validates string pointers and lengths.
        let Ok(header) = (unsafe { read_utf8(header_ptr, header_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(etag) = (unsafe { read_utf8(etag_ptr, etag_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let matched = crate::web::if_none_match_matches(header, etag);
        // SAFETY: `out_matched` validated non-null above.
        unsafe {
            out_matched.write(u8::from(matched));
        }
        Ok(MandrillStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Read a path-safe static file with binary-packed RFC 9110 response headers and body.
///
/// Supports optional URL `prefix` stripping, optional `root_dir` override, `manifest.json` &
/// traversal/symlink guards, `ETag` / `If-None-Match` (`304`), byte `Range` (`206`/`416`),
/// packed headers (`Content-Type`, `Cache-Control`, `Accept-Ranges`, `ETag`, `Content-Range`),
/// and non-destructive two-phase sizing.
///
/// # Safety
/// All pointers must be valid for their declared lengths and capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_web_read_static_file_full(
    runtime: *mut MandrillRuntime,
    prefix_ptr: *const u8,
    prefix_len: usize,
    root_dir_ptr: *const u8,
    root_dir_len: usize,
    req_path_ptr: *const u8,
    req_path_len: usize,
    range_ptr: *const u8,
    range_len: usize,
    inm_ptr: *const u8,
    inm_len: usize,
    max_age_secs: u32,
    immutable: u8,
    out_status: *mut u16,
    out_headers_ptr: *mut u8,
    out_headers_cap: usize,
    out_headers_len: *mut usize,
    out_body_ptr: *mut u8,
    out_body_cap: usize,
    out_body_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_status.is_null() || out_headers_len.is_null() || out_body_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(web) = inner.web.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(prefix_raw) = (unsafe { read_utf8(prefix_ptr, prefix_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(root_raw) = (unsafe { read_utf8(root_dir_ptr, root_dir_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(req_path) = (unsafe { read_utf8(req_path_ptr, req_path_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(range_raw) = (unsafe { read_utf8(range_ptr, range_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(inm_raw) = (unsafe { read_utf8(inm_ptr, inm_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let prefix_opt = (!prefix_raw.is_empty()).then_some(prefix_raw);
        let root_opt = (!root_raw.is_empty()).then_some(root_raw);
        let range_opt = (!range_raw.is_empty()).then_some(range_raw);
        let inm_opt = (!inm_raw.is_empty()).then_some(inm_raw);
        match web.read_static_file_full(prefix_opt, root_opt, req_path, range_opt, inm_opt) {
            Ok(res) => {
                let packed_hdrs = match res.pack_response_headers(max_age_secs, immutable != 0) {
                    Ok(bytes) => bytes,
                    Err(st) => return Ok(st.as_i32()),
                };
                // SAFETY: `out_status` validated non-null above.
                unsafe {
                    out_status.write(res.status_code);
                }
                let body_bytes = res.body.as_ref().map_or(&[][..], |buf| buf.as_slice());
                // SAFETY: caller guarantees output buffers valid for declared capacities.
                Ok(unsafe {
                    write_two_out_bytes(
                        &packed_hdrs,
                        out_headers_ptr,
                        out_headers_cap,
                        out_headers_len,
                        body_bytes,
                        out_body_ptr,
                        out_body_cap,
                        out_body_len,
                    )
                }
                .as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

// ---------------------------------------------------------------------------
// Full-Duplex RFC 6455 WebSocket C-ABI Entrypoints
// ---------------------------------------------------------------------------

/// Queue an outbound RFC 6455 UTF-8 text frame on an upgraded `WebSocket` session `conn_id`.
///
/// # Safety
/// `runtime` must be a live pointer; when `text_len > 0`, `text_ptr` must be valid UTF-8 for `text_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ws_send_text(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    text_ptr: *const u8,
    text_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(text) = (unsafe { read_utf8(text_ptr, text_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(match http.ws_send_text(conn_id, text) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Queue an outbound RFC 6455 Close control frame (`close_code` + UTF-8 reason) on `conn_id`.
///
/// # Safety
/// `runtime` must be a live pointer; when `reason_len > 0`, `reason_ptr` must be valid UTF-8 for `reason_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ws_close(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    close_code: u16,
    reason_ptr: *const u8,
    reason_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(http) = inner.http.as_ref() else {
            return Ok(MandrillStatus::SubsystemDisabled.as_i32());
        };
        let Ok(reason) = (unsafe { read_utf8(reason_ptr, reason_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(match http.ws_close(conn_id, close_code, reason) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(status) => status.as_i32(),
        })
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}
