//! Thin C-ABI exports for `crates/effect_server` (routes, pipeline, listener, synthetic
//! requests, streaming/SSE, `WebSockets`, and URL/cookie/accept/authority helpers)
//! matching `cl/mandrill_ffi/http.lisp` 1-for-1.

use crate::abi::{
    MandrillBorrowedSlice, MandrillHeaderPair, MandrillHttpRequestHead, MandrillHttpResponseHead,
    MandrillMultipartPolicy, MandrillPipelineStageSpec, MandrillRouteSpec, MandrillRuntime,
    MandrillServerConfig, MandrillSsePolicy, MandrillStatus, MandrillSubsystem, MandrillWsOptions,
};
use crate::ffi::{
    OutBuf, read_bytes, read_slice_utf8, read_utf8, run_ffi, run_ffi_rt, write_out_bytes,
    write_out_scalar, write_out_str, write_two_out_bytes,
};
use crate::http_helpers::{self, MultipartBounds};
use std::fmt::Write as _;

unsafe fn read_header_pairs<'a>(
    ptr: *const MandrillHeaderPair,
    count: usize,
) -> Result<Vec<(&'a str, &'a str)>, MandrillStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr..count` is readable for `'a`.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &pair in raw {
        // SAFETY: slice fields valid for `'a`.
        let k = unsafe { read_slice_utf8(pair.name)? };
        // SAFETY: slice fields valid for `'a`.
        let v = unsafe { read_slice_utf8(pair.value)? };
        out.push((k, v));
    }
    Ok(out)
}

unsafe fn read_borrowed_utf8_list<'a>(
    ptr: *const MandrillBorrowedSlice,
    count: usize,
) -> Result<Vec<&'a str>, MandrillStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr..count` is readable for `'a`.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &sl in raw {
        // SAFETY: slice valid for `'a`.
        out.push(unsafe { read_slice_utf8(sl)? });
    }
    Ok(out)
}

// ===========================================================================
// Route Registration, Reversing, & Pipeline Stages
// ===========================================================================

/// Register a reversible `effect_server::Route` on `runtime`.
///
/// # Safety
/// `runtime` and `spec` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_register_route(
    runtime: *mut MandrillRuntime,
    spec: *const MandrillRouteSpec,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if spec.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillRouteSpec"));
            }
            let s = &*spec;
            let name = read_slice_utf8(s.name).map_err(|st| (st, "invalid route name"))?;
            let pattern = read_slice_utf8(s.pattern).map_err(|st| (st, "invalid route pattern"))?;
            let method = read_slice_utf8(s.method).map_err(|st| (st, "invalid route method"))?;
            rt.server.register_route(s.route_id, s.flags, name, pattern, method)
        })
    }
}

/// Reverse-generate a percent-encoded route path from capture parameters.
///
/// # Safety
/// `runtime`, name slice, params array, and output buffer must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid route name"))?;
            let params =
                read_header_pairs(params_ptr, param_count).map_err(|st| (st, "invalid params"))?;
            let url = rt.server.reverse_route(name, &params)?;
            write_out_str(&url, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "reverse_route output buffer underbudget"))
        })
    }
}

/// Reverse-generate a full RFC 3986 URL (captures + query + anchor + authority).
///
/// # Safety
/// All pointers and slice lengths must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid route name"))?;
            let params =
                read_header_pairs(params_ptr, param_count).map_err(|st| (st, "invalid params"))?;
            let query =
                read_header_pairs(query_ptr, query_count).map_err(|st| (st, "invalid query"))?;
            let anchor = read_utf8(anchor_ptr, anchor_len).map_err(|st| (st, "invalid anchor"))?;
            let scheme = read_utf8(scheme_ptr, scheme_len).map_err(|st| (st, "invalid scheme"))?;
            let host = read_utf8(host_ptr, host_len).map_err(|st| (st, "invalid host"))?;
            let url = rt
                .server
                .reverse_route_full(&crate::http::ReverseUrlTarget {
                    name,
                    params: &params,
                    query: &query,
                    anchor,
                    scheme,
                    host,
                    port,
                })?;
            write_out_str(&url, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "reverse_route_full output buffer underbudget"))
        })
    }
}

/// Register a pipeline `Before` / `After` stage on `effect_server`.
///
/// # Safety
/// `runtime` and `spec` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_register_pipeline_stage(
    runtime: *mut MandrillRuntime,
    spec: *const MandrillPipelineStageSpec,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if spec.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillPipelineStageSpec"));
            }
            let s = &*spec;
            let _name = read_slice_utf8(s.stage_name).map_err(|st| (st, "invalid stage_name"))?;
            let key = read_slice_utf8(s.key).map_err(|st| (st, "invalid stage key"))?;
            let value = read_slice_utf8(s.value).map_err(|st| (st, "invalid stage value"))?;
            rt.server.register_pipeline_stage(s.phase, s.order, key, value)
        })
    }
}

// ===========================================================================
// Stateless HTTP/URL/Cookie/Accept/Authority Helpers (`effect_server`)
// ===========================================================================

/// Join prefix + percent-encoded segments + query + anchor + authority.
///
/// # Safety
/// All pointers and slice lengths must be valid.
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
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let prefix = read_utf8(prefix_ptr, prefix_len)?;
            let segs = read_borrowed_utf8_list(segments_ptr, seg_count)?;
            let query = read_header_pairs(query_ptr, query_count)?;
            let anchor = read_utf8(anchor_ptr, anchor_len)?;
            let scheme = read_utf8(scheme_ptr, scheme_len)?;
            let host = read_utf8(host_ptr, host_len)?;
            let url =
                http_helpers::join_encoded_path(prefix, &segs, &query, anchor, scheme, host, port)?;
            write_out_str(&url, out_ptr, out_cap, out_len)
        }
    })
}

/// Resolve and validate an HTTP authority via `http::uri::Authority`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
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
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let xfh = read_utf8(x_forwarded_host_ptr, x_forwarded_host_len)?;
            let host = read_utf8(host_ptr, host_len)?;
            let xfp = read_utf8(x_forwarded_proto_ptr, x_forwarded_proto_len)?;
            let ov_s = read_utf8(override_scheme_ptr, override_scheme_len)?;
            let ov_h = read_utf8(override_host_ptr, override_host_len)?;
            let auth = http_helpers::resolve_authority(xfh, host, xfp, ov_s, ov_h, override_port)?;
            write_out_str(&auth, out_ptr, out_cap, out_len)
        }
    })
}

/// Extract a decoded form parameter via `effect_server`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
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
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let ct = read_utf8(content_type_ptr, content_type_len)?;
            let body = read_bytes(body_ptr, body_len)?;
            let key = read_utf8(key_ptr, key_len)?;
            let val = http_helpers::form_param(ct, body, key)?;
            write_out_str(&val, out_ptr, out_cap, out_len)
        }
    })
}

/// Check RFC 9110 `Accept` acceptability via `effect_server`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_accept_matches(
    accept_ptr: *const u8,
    accept_len: usize,
    media_type_ptr: *const u8,
    media_type_len: usize,
    out_matched: *mut u8,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let accept = read_utf8(accept_ptr, accept_len)?;
            let media = read_utf8(media_type_ptr, media_type_len)?;
            let matched = http_helpers::accept_matches(accept, media)?;
            write_out_scalar(out_matched, u8::from(matched))
        }
    })
}

/// Extract leading `name=value` pair from `Set-Cookie`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_parse_set_cookie_pair(
    set_cookie_ptr: *const u8,
    set_cookie_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let sc = read_utf8(set_cookie_ptr, set_cookie_len)?;
            let pair = http_helpers::parse_set_cookie_pair(sc)?;
            write_out_str(&pair, out_ptr, out_cap, out_len)
        }
    })
}

/// RFC 3986 percent-encode URL segment/query/fragment.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_encode_url_part(
    mode: u32,
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let input = read_utf8(in_ptr, in_len)?;
            let encoded = http_helpers::encode_url_part(mode, input)?;
            write_out_str(&encoded, out_ptr, out_cap, out_len)
        }
    })
}

/// Format an RFC 3986 URL (`scheme://host[:port] + base + ?query + #anchor`).
///
/// # Safety
/// All pointers and slice lengths must be valid.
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
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let base = read_utf8(base_ptr, base_len)?;
            let query = read_header_pairs(query_ptr, query_count)?;
            let anchor = read_utf8(anchor_ptr, anchor_len)?;
            let scheme = read_utf8(scheme_ptr, scheme_len)?;
            let host = read_utf8(host_ptr, host_len)?;
            let url =
                http_helpers::format_url(base, &query, anchor, scheme, host, port, has_port != 0)?;
            write_out_str(&url, out_ptr, out_cap, out_len)
        }
    })
}

/// Extract a decoded query parameter via `effect_server::decode_url_encoded_pairs`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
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
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let raw = read_utf8(raw_ptr, raw_len)?;
            let key = read_utf8(key_ptr, key_len)?;
            let val = http_helpers::query_param(raw, key)?;
            write_out_str(&val, out_ptr, out_cap, out_len)
        }
    })
}

/// Split and strictly RFC 3986 percent-decode path traversal segments.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_parse_traversal_segments(
    path_ptr: *const u8,
    path_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let path = read_utf8(path_ptr, path_len)?;
            let packed = http_helpers::parse_traversal_segments(path)?;
            write_out_bytes(&packed, out_ptr, out_cap, out_len)
        }
    })
}

/// Extract RFC 6265 cookie by name via `effect_server::FieldSource::Cookie`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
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
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let hdr = read_utf8(header_ptr, header_len)?;
            let name = read_utf8(name_ptr, name_len)?;
            let val = http_helpers::cookie_get(hdr, name)?;
            write_out_str(&val, out_ptr, out_cap, out_len)
        }
    })
}

/// Negotiate winning media offer index via `effect_server::select_representation_from_headers`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_negotiate_accept(
    accept_ptr: *const u8,
    accept_len: usize,
    offered_ptr: *const MandrillHeaderPair,
    offered_len: usize,
    out_index: *mut i64,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let accept = read_utf8(accept_ptr, accept_len)?;
            let offers = read_header_pairs(offered_ptr, offered_len)?;
            let idx = http_helpers::negotiate_accept(accept, &offers)?;
            write_out_scalar(out_index, idx)
        }
    })
}

/// Validate CSRF same-origin via `http::Uri` & `http::uri::Authority`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_check_same_origin(
    host_ptr: *const u8,
    host_len: usize,
    origin_ptr: *const u8,
    origin_len: usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let host = read_utf8(host_ptr, host_len)?;
            let origin = read_utf8(origin_ptr, origin_len)?;
            http_helpers::check_same_origin(host, origin)
        }
    })
}

// ===========================================================================
// Live Listener, Synthetic Requests, Request Inspection, Responses, & WS
// ===========================================================================

/// Start a live `effect_server::Server` (`Http1And2` + `WebSockets`) bound to `addr`.
///
/// # Safety
/// `runtime`, `addr_ptr..addr_len`, and `out_bound_port` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_start_listener(
    runtime: *mut MandrillRuntime,
    addr_ptr: *const u8,
    addr_len: usize,
    out_bound_port: *mut u16,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let addr = read_utf8(addr_ptr, addr_len).map_err(|st| (st, "invalid bind address"))?;
            let port = rt.server.start_listener(rt, addr)?;
            write_out_scalar(out_bound_port, port)
                .map_err(|st| (st, "null out_bound_port pointer"))
        })
    }
}

/// Inject a zero-port synthetic HTTP request through `effect_server` routes & hooks.
///
/// # Safety
/// All pointers and slice lengths must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let method = read_utf8(method_ptr, method_len).map_err(|st| (st, "invalid method"))?;
            let path = read_utf8(path_ptr, path_len).map_err(|st| (st, "invalid path"))?;
            let query = read_utf8(query_ptr, query_len).map_err(|st| (st, "invalid query"))?;
            let headers =
                read_header_pairs(headers_ptr, header_count).map_err(|st| (st, "invalid headers"))?;
            let body = read_bytes(body_ptr, body_len).map_err(|st| (st, "invalid body"))?;
            let req_id = rt.server.inject_synthetic_request(
                rt,
                &crate::http::SyntheticHttpRequest {
                    method,
                    path,
                    query,
                    headers: &headers,
                    body,
                },
            )?;
            write_out_scalar(out_request_id, req_id)
                .map_err(|st| (st, "null out_request_id pointer"))
        })
    }
}

/// Read settled synthetic response with text headers (`"name: value\n"`) via two-phase sizing.
///
/// # Safety
/// All pointers and buffer capacities must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let (status, hdrs, body, _consumed) =
                rt.server
                    .read_synthetic_response(request_id, false, out_headers_cap, out_body_cap)?;
            write_out_scalar(out_status, status).map_err(|st| (st, "null out_status"))?;
            write_two_out_bytes(
                &OutBuf {
                    src: &hdrs,
                    ptr: out_headers_ptr,
                    cap: out_headers_cap,
                    len: out_headers_len,
                },
                &OutBuf {
                    src: &body,
                    ptr: out_body_ptr,
                    cap: out_body_cap,
                    len: out_body_len,
                },
            )
            .map_err(|st| (st, "synthetic response buffer underbudget"))
        })
    }
}

/// Read settled synthetic response with binary-packed headers via two-phase sizing.
///
/// # Safety
/// All pointers and buffer capacities must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let (status, hdrs, body, _consumed) =
                rt.server
                    .read_synthetic_response(request_id, true, out_headers_cap, out_body_cap)?;
            write_out_scalar(out_status, status).map_err(|st| (st, "null out_status"))?;
            write_two_out_bytes(
                &OutBuf {
                    src: &hdrs,
                    ptr: out_headers_ptr,
                    cap: out_headers_cap,
                    len: out_headers_len,
                },
                &OutBuf {
                    src: &body,
                    ptr: out_body_ptr,
                    cap: out_body_cap,
                    len: out_body_len,
                },
            )
            .map_err(|st| (st, "packed synthetic response buffer underbudget"))
        })
    }
}

/// Inspect active HTTP request head metadata.
///
/// # Safety
/// `runtime` and `out_head` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_request_head(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    out_head: *mut MandrillHttpRequestHead,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let head = rt.server.request_head(request_id)?;
            write_out_scalar(out_head, head).map_err(|st| (st, "null out_head"))
        })
    }
}

/// Inspect one header of an active HTTP request by 0-based index.
///
/// # Safety
/// `runtime` and `out_pair` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_request_header(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    index: u32,
    out_pair: *mut MandrillHeaderPair,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let pair = rt.server.request_header(request_id, index)?;
            write_out_scalar(out_pair, pair).map_err(|st| (st, "null out_pair"))
        })
    }
}

/// Read one route capture parameter of an active HTTP request.
///
/// # Safety
/// `runtime`, key slice, and output buffer must be valid.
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
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid param key"))?;
            let val = rt.server.request_route_param(request_id, key)?;
            write_out_str(&val, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "route_param buffer underbudget"))
        })
    }
}

/// Read the raw request body bytes of an active HTTP request.
///
/// # Safety
/// `runtime` and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_request_body(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let body = rt.server.request_body(request_id)?;
            write_out_bytes(&body, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "request_body buffer underbudget"))
        })
    }
}

/// Pack head + headers + captures + body of an active HTTP request in ONE FFI call.
///
/// # Safety
/// `runtime` and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_request_snapshot(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let snap = rt.server.request_snapshot(request_id)?;
            write_out_bytes(&snap, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "request_snapshot buffer underbudget"))
        })
    }
}

/// Linearly settle an active HTTP request with a finite byte body (or 101 WebSocket upgrade).
///
/// # Safety
/// `runtime`, `head`, and body slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_respond_bytes(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    head: *const MandrillHttpResponseHead,
    body_ptr: *const u8,
    body_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if head.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillHttpResponseHead"));
            }
            let h = &*head;
            let hdr_cnt = usize::try_from(h.header_count)
                .map_err(|_| (MandrillStatus::InvalidArg, "header_count overflow"))?;
            let headers = read_header_pairs(h.headers_ptr, hdr_cnt)
                .map_err(|st| (st, "invalid response headers"))?
                .into_iter()
                .map(|(k, v)| (k.to_owned(), v.to_owned()))
                .collect();
            let content_type = read_slice_utf8(h.content_type)
                .map_err(|st| (st, "invalid content_type"))?
                .to_owned();
            let body = read_bytes(body_ptr, body_len)
                .map_err(|st| (st, "invalid response body"))?
                .to_vec();
            rt.server
                .respond_bytes(request_id, h.status_code, h.flags, headers, content_type, body)
        })
    }
}

/// Linearly begin a streaming / SSE response backed by `effect_server::stream!`.
///
/// # Safety
/// `runtime` and `head` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_stream_begin(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    head: *const MandrillHttpResponseHead,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if head.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillHttpResponseHead"));
            }
            let h = &*head;
            let hdr_cnt = usize::try_from(h.header_count)
                .map_err(|_| (MandrillStatus::InvalidArg, "header_count overflow"))?;
            let headers = read_header_pairs(h.headers_ptr, hdr_cnt)
                .map_err(|st| (st, "invalid stream headers"))?
                .into_iter()
                .map(|(k, v)| (k.to_owned(), v.to_owned()))
                .collect();
            let content_type = read_slice_utf8(h.content_type)
                .map_err(|st| (st, "invalid stream content_type"))?
                .to_owned();
            rt.server
                .stream_begin(request_id, h.status_code, h.flags, headers, content_type)
        })
    }
}

/// Push one chunk onto an active HTTP/SSE stream.
///
/// # Safety
/// `runtime` and data slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_stream_push_chunk(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let data = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid chunk"))?;
            rt.server.stream_push_chunk(request_id, data)
        })
    }
}

/// Close and finalize an active HTTP/SSE stream.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_stream_finish(
    runtime: *mut MandrillRuntime,
    request_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            rt.server.stream_finish(request_id)
        })
    }
}

/// Send an outbound RFC 6455 UTF-8 text frame on WebSocket `conn_id`.
///
/// # Safety
/// `runtime` and text slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ws_send_text(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    text_ptr: *const u8,
    text_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let text = read_utf8(text_ptr, text_len).map_err(|st| (st, "invalid WS text"))?;
            rt.server.ws_send_text(conn_id, text)
        })
    }
}

/// Send an outbound RFC 6455 binary frame on WebSocket `conn_id`.
///
/// # Safety
/// `runtime` and data slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ws_send_bytes(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let data = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid WS bytes"))?;
            rt.server.ws_send_bytes(conn_id, data)
        })
    }
}

/// Send an outbound RFC 6455 Ping frame (<= 125 bytes) on WebSocket `conn_id`.
///
/// # Safety
/// `runtime` and data slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ws_send_ping(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |_rt| {
            let data = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid WS ping"))?;
            crate::http::ServerState::ws_send_ping(conn_id, data)
        })
    }
}

/// Send an outbound RFC 6455 Pong frame (<= 125 bytes) on WebSocket `conn_id`.
///
/// # Safety
/// `runtime` and data slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ws_send_pong(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |_rt| {
            let data = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid WS pong"))?;
            crate::http::ServerState::ws_send_pong(conn_id, data)
        })
    }
}

/// Send an outbound RFC 6455 Close frame and close WebSocket `conn_id`.
///
/// # Safety
/// `runtime` and reason slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ws_close(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    close_code: u16,
    reason_ptr: *const u8,
    reason_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let reason =
                read_utf8(reason_ptr, reason_len).map_err(|st| (st, "invalid WS close reason"))?;
            rt.server.ws_close(conn_id, close_code, reason)
        })
    }
}

// ===========================================================================
// Phase R11: PreparedServer Config, WebSocketOptions, 4-Phase Pipeline,
// Trailers, File Delivery, Multipart, Validators, Representations, SSE, Problem
// ===========================================================================

/// Configure `PreparedServer` limits, protocols, timeouts, overload, and pools before listen.
///
/// # Safety
/// `runtime` and `config` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_configure(
    runtime: *mut MandrillRuntime,
    config: *const MandrillServerConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillServerConfig"));
            }
            rt.server.configure_server(&*config)
        })
    }
}

/// Snapshot the currently active `MandrillServerConfig`.
///
/// # Safety
/// `runtime` and `out_config` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_current_config(
    runtime: *mut MandrillRuntime,
    out_config: *mut MandrillServerConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let cfg = rt.server.current_server_config();
            write_out_scalar(out_config, cfg).map_err(|st| (st, "null out_config"))
        })
    }
}

/// Configure bounded `WebSocketOptions` and offered subprotocols before listen.
///
/// # Safety
/// `runtime` and `opts` (including `protocols_ptr..protocol_count`) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_configure_ws_options(
    runtime: *mut MandrillRuntime,
    opts: *const MandrillWsOptions,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if opts.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillWsOptions"));
            }
            let raw = &*opts;
            let count = usize::try_from(raw.protocol_count)
                .map_err(|_| (MandrillStatus::InvalidArg, "protocol_count overflow"))?;
            let protos = read_borrowed_utf8_list(raw.protocols_ptr, count)
                .map_err(|st| (st, "invalid ws subprotocol list"))?;
            rt.server.configure_ws_options(raw, &protos)
        })
    }
}

/// Configure active `MultipartPolicy` bounds on `runtime`.
///
/// # Safety
/// `runtime` and `policy` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_configure_multipart_policy(
    runtime: *mut MandrillRuntime,
    policy: *const MandrillMultipartPolicy,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if policy.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillMultipartPolicy"));
            }
            rt.server.configure_multipart_policy(&*policy)
        })
    }
}

/// Configure active `SsePolicy` bounds on `runtime`.
///
/// # Safety
/// `runtime` and `policy` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_configure_sse_policy(
    runtime: *mut MandrillRuntime,
    policy: *const MandrillSsePolicy,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if policy.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillSsePolicy"));
            }
            rt.server.configure_sse_policy(&*policy)
        })
    }
}

/// Register RFC 9110 §13.2.2 `ResourceValidators` for `route_id` (`0` = global default).
///
/// # Safety
/// `runtime` and optional `etag_ptr..etag_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_register_route_validators(
    runtime: *mut MandrillRuntime,
    route_id: u32,
    exists: u32,
    etag_ptr: *const u8,
    etag_len: usize,
    has_last_modified: u32,
    last_modified_unix_secs: i64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let etag_raw =
                read_utf8(etag_ptr, etag_len).map_err(|st| (st, "invalid UTF-8 ETag"))?;
            let etag = (!etag_raw.is_empty()).then_some(etag_raw);
            let lm = (has_last_modified != 0).then_some(last_modified_unix_secs);
            rt.server
                .register_route_validators(route_id, exists != 0, etag, lm)
        })
    }
}

/// Read total `OnExit` completions observed by `ServerPolicy::on_exit`.
///
/// # Safety
/// `runtime` and `out_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_on_exit_count(
    runtime: *mut MandrillRuntime,
    out_count: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            write_out_scalar(out_count, rt.server.on_exit_count())
                .map_err(|st| (st, "null out_count"))
        })
    }
}

/// Drain recorded `OnExit` completions as newline-delimited TSV lines.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_drain_on_exit_log(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let entries = rt.server.drain_on_exit_log();
            let mut text = String::new();
            for rec in &entries {
                let committed = u8::from(rec.committed);
                let stages = rec.stage_keys.join(",");
                let _ = writeln!(
                    text,
                    "{}\t{}\t{}\t{}\t{committed}\t{stages}",
                    rec.method, rec.path, rec.outcome, rec.body_outcome
                );
            }
            write_out_str(&text, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "on_exit_log buffer underbudget"))
        })
    }
}

/// Linearly settle an active HTTP request with finite bytes and HTTP trailers.
///
/// # Safety
/// `runtime`, `head`, body slice, and trailer header pairs must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_respond_with_trailers(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    head: *const MandrillHttpResponseHead,
    body_ptr: *const u8,
    body_len: usize,
    trailers_ptr: *const MandrillHeaderPair,
    trailer_count: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if head.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillHttpResponseHead"));
            }
            let h = &*head;
            let hdr_cnt = usize::try_from(h.header_count)
                .map_err(|_| (MandrillStatus::InvalidArg, "header_count overflow"))?;
            let headers = read_header_pairs(h.headers_ptr, hdr_cnt)
                .map_err(|st| (st, "invalid response headers"))?
                .into_iter()
                .map(|(k, v)| (k.to_owned(), v.to_owned()))
                .collect();
            let content_type = read_slice_utf8(h.content_type)
                .map_err(|st| (st, "invalid content_type"))?
                .to_owned();
            let body = read_bytes(body_ptr, body_len)
                .map_err(|st| (st, "invalid response body"))?
                .to_vec();
            let trailers: Vec<(String, String)> = read_header_pairs(trailers_ptr, trailer_count)
                .map_err(|st| (st, "invalid response trailers"))?
                .into_iter()
                .map(|(k, v)| (k.to_owned(), v.to_owned()))
                .collect();
            rt.server.respond_with_trailers(
                request_id,
                crate::http::ResponsePayload {
                    status_code: h.status_code,
                    flags: h.flags,
                    headers,
                    content_type,
                    body,
                },
                &trailers,
            )
        })
    }
}

/// Linearly settle an active HTTP request with finite bytes plus validated `Set-Cookie` and
/// deletion `Set-Cookie` headers (one uncoalesced `Set-Cookie` field per cookie).
///
/// # Safety
/// `runtime`, `head`, body slice, `set_cookies_ptr..set_cookie_count`, and
/// `delete_cookies_ptr..delete_cookie_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_respond_with_cookies(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    head: *const MandrillHttpResponseHead,
    body_ptr: *const u8,
    body_len: usize,
    set_cookies_ptr: *const MandrillBorrowedSlice,
    set_cookie_count: usize,
    delete_cookies_ptr: *const MandrillBorrowedSlice,
    delete_cookie_count: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if head.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillHttpResponseHead"));
            }
            let h = &*head;
            let hdr_cnt = usize::try_from(h.header_count)
                .map_err(|_| (MandrillStatus::InvalidArg, "header_count overflow"))?;
            let headers = read_header_pairs(h.headers_ptr, hdr_cnt)
                .map_err(|st| (st, "invalid response headers"))?
                .into_iter()
                .map(|(k, v)| (k.to_owned(), v.to_owned()))
                .collect();
            let content_type = read_slice_utf8(h.content_type)
                .map_err(|st| (st, "invalid content_type"))?
                .to_owned();
            let body = read_bytes(body_ptr, body_len)
                .map_err(|st| (st, "invalid response body"))?
                .to_vec();
            let set_cookies = read_borrowed_utf8_list(set_cookies_ptr, set_cookie_count)
                .map_err(|st| (st, "invalid set_cookies list"))?;
            let delete_cookies = read_borrowed_utf8_list(delete_cookies_ptr, delete_cookie_count)
                .map_err(|st| (st, "invalid delete_cookies list"))?;
            rt.server.respond_with_cookies(
                request_id,
                crate::http::ResponsePayload {
                    status_code: h.status_code,
                    flags: h.flags,
                    headers,
                    content_type,
                    body,
                },
                &set_cookies,
                &delete_cookies,
            )
        })
    }
}

/// Linearly settle an active HTTP request with file delivery (`reply! { file_path(...) }`).
///
/// # Safety
/// `runtime`, path, `content_type`, and headers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_respond_file_path(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    path_ptr: *const u8,
    path_len: usize,
    content_type_ptr: *const u8,
    content_type_len: usize,
    headers_ptr: *const MandrillHeaderPair,
    header_count: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let path = read_utf8(path_ptr, path_len).map_err(|st| (st, "invalid file path"))?;
            let ct = read_utf8(content_type_ptr, content_type_len)
                .map_err(|st| (st, "invalid file content_type"))?;
            let headers = read_header_pairs(headers_ptr, header_count)
                .map_err(|st| (st, "invalid file headers"))?
                .into_iter()
                .map(|(k, v)| (k.to_owned(), v.to_owned()))
                .collect();
            rt.server.respond_file_path(request_id, path, ct, headers)
        })
    }
}

/// Emit optional HTTP trailers and finish a streaming response.
///
/// # Safety
/// `runtime` and trailer pairs must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_http_stream_finish_with_trailers(
    runtime: *mut MandrillRuntime,
    request_id: u64,
    trailers_ptr: *const MandrillHeaderPair,
    trailer_count: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            let trailers: Vec<(String, String)> = read_header_pairs(trailers_ptr, trailer_count)
                .map_err(|st| (st, "invalid stream trailers"))?
                .into_iter()
                .map(|(k, v)| (k.to_owned(), v.to_owned()))
                .collect();
            rt.server.stream_finish_with_trailers(request_id, &trailers)
        })
    }
}

/// Validate `BodyStatus` (`0`), `ProblemStatus` (`1`), or `RedirectStatus` (`2`).
#[unsafe(no_mangle)]
pub extern "C" fn mandrill_server_validate_status(kind: u32, code: u16) -> i32 {
    run_ffi(|| match kind {
        0 => http_helpers::validate_body_status(code).map(|_| ()),
        1 => http_helpers::validate_problem_status(code).map(|_| ()),
        2 => http_helpers::validate_redirect_status(code).map(|_| ()),
        _ => Err(MandrillStatus::InvalidArg),
    })
}

/// Evaluate RFC 9110 §13.2.2 `ResourceValidators` precedence against request headers.
///
/// # Safety
/// All slices, header pairs, and output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_evaluate_validators(
    method_ptr: *const u8,
    method_len: usize,
    exists: u32,
    etag_ptr: *const u8,
    etag_len: usize,
    has_last_modified: u32,
    last_modified_secs: i64,
    req_headers_ptr: *const MandrillHeaderPair,
    req_header_count: usize,
    out_decision: *mut u32,
    out_status: *mut u16,
    out_headers_ptr: *mut u8,
    out_headers_cap: usize,
    out_headers_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let method = read_utf8(method_ptr, method_len)?;
            let etag_s = read_utf8(etag_ptr, etag_len)?;
            let etag = (!etag_s.is_empty()).then_some(etag_s);
            let lm = (has_last_modified != 0).then_some(last_modified_secs);
            let headers = read_header_pairs(req_headers_ptr, req_header_count)?;
            let res = http_helpers::evaluate_resource_validators(
                method,
                exists != 0,
                etag,
                lm,
                &headers,
            )?;
            write_out_scalar(out_decision, res.decision)?;
            write_out_scalar(out_status, res.status_code)?;
            write_out_str(&res.headers_text, out_headers_ptr, out_headers_cap, out_headers_len)
        }
    })
}

/// Negotiate `Representations` (`Vary: Accept, Accept-Language`, `HEAD` skip, `406`).
///
/// # Safety
/// All slices, pairs, and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_negotiate_representation(
    method_ptr: *const u8,
    method_len: usize,
    offers_ptr: *const MandrillHeaderPair,
    offer_count: usize,
    req_headers_ptr: *const MandrillHeaderPair,
    req_header_count: usize,
    out_matched: *mut u32,
    out_index: *mut usize,
    out_suppress_body: *mut u32,
    out_ct_ptr: *mut u8,
    out_ct_cap: usize,
    out_ct_len: *mut usize,
    out_lang_ptr: *mut u8,
    out_lang_cap: usize,
    out_lang_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let method = read_utf8(method_ptr, method_len)?;
            let raw_offers = read_header_pairs(offers_ptr, offer_count)?;
            let offers: Vec<(&str, Option<&str>)> = raw_offers
                .iter()
                .map(|&(media, lang)| (media, (!lang.is_empty()).then_some(lang)))
                .collect();
            let req_hdrs = read_header_pairs(req_headers_ptr, req_header_count)?;
            let res = http_helpers::negotiate_representation(method, &offers, &req_hdrs)?;
            write_out_scalar(out_matched, u32::from(res.matched))?;
            write_out_scalar(out_index, res.index)?;
            write_out_scalar(out_suppress_body, u32::from(res.suppress_body))?;
            write_two_out_bytes(
                &OutBuf {
                    src: res.content_type.as_bytes(),
                    ptr: out_ct_ptr,
                    cap: out_ct_cap,
                    len: out_ct_len,
                },
                &OutBuf {
                    src: res.content_language.as_bytes(),
                    ptr: out_lang_ptr,
                    cap: out_lang_cap,
                    len: out_lang_len,
                },
            )
        }
    })
}

/// Encode a bounded `SseRecord` strictly via `effect_server::SsePolicy` & `SseRecord`.
///
/// # Safety
/// `policy`, optional field slices, `data`, and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_encode_sse_record(
    policy: *const MandrillSsePolicy,
    has_event: u32,
    event_ptr: *const u8,
    event_len: usize,
    has_id: u32,
    id_ptr: *const u8,
    id_len: usize,
    has_retry: u32,
    retry_ms: u64,
    data_ptr: *const u8,
    data_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            if policy.is_null() {
                return Err(MandrillStatus::InvalidArg);
            }
            let p = &*policy;
            let event = if has_event != 0 {
                Some(read_utf8(event_ptr, event_len)?)
            } else {
                None
            };
            let id = if has_id != 0 {
                Some(read_utf8(id_ptr, id_len)?)
            } else {
                None
            };
            let retry = (has_retry != 0).then_some(retry_ms);
            let data = read_utf8(data_ptr, data_len)?;
            let encoded = http_helpers::encode_sse_record(
                p.frame_bytes,
                p.cursor_bytes,
                event,
                id,
                retry,
                data,
            )?;
            write_out_bytes(&encoded, out_ptr, out_cap, out_len)
        }
    })
}

/// Extract bounded `Last-Event-ID` cursor via `effect_server::sse_cursor`.
///
/// # Safety
/// `policy`, request headers, and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_extract_sse_cursor(
    policy: *const MandrillSsePolicy,
    req_headers_ptr: *const MandrillHeaderPair,
    req_header_count: usize,
    out_found: *mut u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            if policy.is_null() {
                return Err(MandrillStatus::InvalidArg);
            }
            let p = &*policy;
            let hdrs = read_header_pairs(req_headers_ptr, req_header_count)?;
            let cursor = http_helpers::extract_sse_cursor(&hdrs, p.frame_bytes, p.cursor_bytes)?;
            cursor.map_or_else(
                || {
                    write_out_scalar(out_found, 0)?;
                    write_out_scalar(out_len, 0)
                },
                |val| {
                    write_out_scalar(out_found, 1)?;
                    write_out_str(&val, out_ptr, out_cap, out_len)
                },
            )
        }
    })
}

/// Encode an RFC 9457 `HttpProblem` JSON document via `effect_server::HttpProblem::write_json`.
///
/// # Safety
/// All slices and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_format_http_problem(
    status: u16,
    type_ptr: *const u8,
    type_len: usize,
    title_ptr: *const u8,
    title_len: usize,
    has_detail: u32,
    detail_ptr: *const u8,
    detail_len: usize,
    has_instance: u32,
    instance_ptr: *const u8,
    instance_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let type_uri = read_utf8(type_ptr, type_len)?;
            let title = read_utf8(title_ptr, title_len)?;
            let detail = if has_detail != 0 {
                Some(read_utf8(detail_ptr, detail_len)?)
            } else {
                None
            };
            let instance = if has_instance != 0 {
                Some(read_utf8(instance_ptr, instance_len)?)
            } else {
                None
            };
            let json =
                http_helpers::format_http_problem_json(status, type_uri, title, detail, instance)?;
            write_out_bytes(&json, out_ptr, out_cap, out_len)
        }
    })
}

/// Encode an RFC 9457 `ValidationProblem` JSON document via `ValidationProblem::write_json`.
///
/// # Safety
/// All slices, pairs, and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_format_validation_problem(
    status: u16,
    title_ptr: *const u8,
    title_len: usize,
    errors_ptr: *const MandrillHeaderPair,
    error_count: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let title = read_utf8(title_ptr, title_len)?;
            let errs = read_header_pairs(errors_ptr, error_count)?;
            let json = http_helpers::format_validation_problem_json(status, title, &errs)?;
            write_out_bytes(&json, out_ptr, out_cap, out_len)
        }
    })
}

/// Strictly validate an RFC 6265 `Set-Cookie` header value.
///
/// # Safety
/// Input and output slices must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_validate_set_cookie(
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let raw = read_utf8(raw_ptr, raw_len)?;
            let valid = http_helpers::validate_set_cookie_header(raw)?;
            write_out_str(&valid, out_ptr, out_cap, out_len)
        }
    })
}

/// Format a validated RFC 6265 deletion `Set-Cookie` header value.
///
/// # Safety
/// All slices and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_format_deletion_cookie(
    name_ptr: *const u8,
    name_len: usize,
    path_ptr: *const u8,
    path_len: usize,
    has_domain: u32,
    domain_ptr: *const u8,
    domain_len: usize,
    secure: u32,
    http_only: u32,
    has_same_site: u32,
    same_site_ptr: *const u8,
    same_site_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let name = read_utf8(name_ptr, name_len)?;
            let path = read_utf8(path_ptr, path_len)?;
            let domain = if has_domain != 0 {
                Some(read_utf8(domain_ptr, domain_len)?)
            } else {
                None
            };
            let same_site = if has_same_site != 0 {
                Some(read_utf8(same_site_ptr, same_site_len)?)
            } else {
                None
            };
            let formatted = http_helpers::format_deletion_cookie(
                name,
                path,
                domain,
                secure != 0,
                http_only != 0,
                same_site,
            )?;
            write_out_str(&formatted, out_ptr, out_cap, out_len)
        }
    })
}

/// Resolve an RFC 9110 single byte-range (`Range` + `If-Range`) via `effect_server`.
///
/// # Safety
/// All slices and output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_resolve_byte_range(
    has_range: u32,
    range_ptr: *const u8,
    range_len: usize,
    has_if_range: u32,
    if_range_ptr: *const u8,
    if_range_len: usize,
    has_etag: u32,
    etag_ptr: *const u8,
    etag_len: usize,
    has_last_modified: u32,
    last_modified_secs: i64,
    total_len: u64,
    out_kind: *mut u32,
    out_start: *mut u64,
    out_end: *mut u64,
    out_cr_ptr: *mut u8,
    out_cr_cap: usize,
    out_cr_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        unsafe {
            let range = if has_range != 0 {
                Some(read_utf8(range_ptr, range_len)?)
            } else {
                None
            };
            let if_range = if has_if_range != 0 {
                Some(read_utf8(if_range_ptr, if_range_len)?)
            } else {
                None
            };
            let etag = if has_etag != 0 {
                Some(read_utf8(etag_ptr, etag_len)?)
            } else {
                None
            };
            let lm = (has_last_modified != 0).then_some(last_modified_secs);
            let res =
                http_helpers::resolve_file_byte_range(range, if_range, etag, lm, total_len)?;
            write_out_scalar(out_kind, res.kind)?;
            write_out_scalar(out_start, res.start)?;
            write_out_scalar(out_end, res.end)?;
            write_out_str(&res.content_range, out_cr_ptr, out_cr_cap, out_cr_len)
        }
    })
}

/// Parse a `multipart/form-data` payload under `MultipartPolicy` via `effect_server`.
///
/// # Safety
/// `runtime`, `policy`, content-type, body, and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_server_parse_multipart(
    runtime: *mut MandrillRuntime,
    policy: *const MandrillMultipartPolicy,
    content_type_ptr: *const u8,
    content_type_len: usize,
    body_ptr: *const u8,
    body_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Server, |rt| {
            if policy.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillMultipartPolicy"));
            }
            let p = &*policy;
            let ct = read_utf8(content_type_ptr, content_type_len)
                .map_err(|st| (st, "invalid multipart content_type"))?;
            let body = read_bytes(body_ptr, body_len)
                .map_err(|st| (st, "invalid multipart body"))?;
            let packed = http_helpers::parse_multipart_packed(
                rt,
                ct,
                body,
                MultipartBounds {
                    body_bytes: p.body_bytes,
                    part_bytes: p.part_bytes,
                    header_bytes: p.header_bytes,
                    max_headers: p.max_headers,
                    parts: p.parts,
                    field_bytes: p.field_bytes,
                    memory_bytes: p.memory_bytes,
                },
            )
            .map_err(|st| (st, "multipart parse rejected"))?;
            write_out_bytes(&packed, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "multipart output buffer underbudget"))
        })
    }
}
