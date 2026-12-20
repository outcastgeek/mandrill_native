//! Zero-JSON C-ABI entrypoints for core `crates/effect`, `crates/effect_tokio`,
//! `crates/effect_rayon`, and pinned event payload release.

use crate::abi::{
    MandrillBorrowedSlice, MandrillHttpClientRequest, MandrillRayonJobKind, MandrillRuntime,
    MandrillStatus,
};
use crate::effect_ops::EffectOpsState;
use crate::runtime::MandrillRuntimeInner;
use crate::tokio_ops::TokioOpsState;
use core::future::Future as _;
use native_interop::catch_ffi;

/// Safely borrow a non-null [`MandrillRuntimeInner`] from an opaque `*mut MandrillRuntime`.
///
/// # Safety
/// Caller guarantees `runtime` is either null or a live pointer created by `mandrill_runtime_create`.
pub unsafe fn borrow_runtime<'a>(
    runtime: *mut MandrillRuntime,
) -> Result<&'a MandrillRuntimeInner, MandrillStatus> {
    if runtime.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller upholds live pointer provenance.
    Ok(unsafe { &*runtime.cast::<MandrillRuntimeInner>() })
}

/// Read an immutable byte slice from C `(ptr, len)` pointers.
///
/// # Safety
/// When `len > 0`, `ptr` must be non-null and readable for `len` bytes.
pub const unsafe fn read_bytes<'a>(ptr: *const u8, len: usize) -> Result<&'a [u8], MandrillStatus> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: non-null validated above; caller guarantees readability for `len` bytes.
    Ok(unsafe { core::slice::from_raw_parts(ptr, len) })
}

/// Read a UTF-8 string slice from C `(ptr, len)` pointers.
///
/// # Safety
/// When `len > 0`, `ptr` must be non-null and readable for `len` bytes.
pub unsafe fn read_utf8<'a>(ptr: *const u8, len: usize) -> Result<&'a str, MandrillStatus> {
    // SAFETY: caller upholds readability contract.
    let bytes = unsafe { read_bytes(ptr, len) }?;
    core::str::from_utf8(bytes).map_err(|_| MandrillStatus::InvalidArg)
}

/// Copy `src` into caller-provided C `(out_ptr, out_cap, out_len)` buffer.
///
/// # Safety
/// `out_len` must be non-null and writable; when `src.len() > 0`, `out_ptr` must be writable
/// for `out_cap` bytes.
pub const unsafe fn write_out_bytes(
    src: &[u8],
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> MandrillStatus {
    if out_len.is_null() {
        return MandrillStatus::InvalidArg;
    }
    if src.len() > out_cap {
        // SAFETY: `out_len` validated non-null.
        unsafe {
            out_len.write(src.len());
        }
        return MandrillStatus::MemoryUnderbudget;
    }
    if !src.is_empty() {
        if out_ptr.is_null() {
            return MandrillStatus::InvalidArg;
        }
        // SAFETY: `out_ptr` non-null and `out_cap >= src.len()`.
        unsafe {
            core::ptr::copy_nonoverlapping(src.as_ptr(), out_ptr, src.len());
        }
    }
    // SAFETY: `out_len` validated non-null.
    unsafe {
        out_len.write(src.len());
    }
    MandrillStatus::Ok
}

/// Atomically copy two byte slices into caller-provided C buffers with non-destructive two-phase
/// sizing: if either buffer is too small, BOTH exact required lengths are written and
/// [`MandrillStatus::MemoryUnderbudget`] is returned without mutating either output buffer.
///
/// # Safety
/// `first_len` and `second_len` must be non-null and writable; when both capacities fit, non-empty
/// output buffer pointers must be non-null and writable for their declared capacities.
#[allow(clippy::too_many_arguments)]
pub const unsafe fn write_two_out_bytes(
    first: &[u8],
    first_ptr: *mut u8,
    first_cap: usize,
    first_len: *mut usize,
    second: &[u8],
    second_ptr: *mut u8,
    second_cap: usize,
    second_len: *mut usize,
) -> MandrillStatus {
    if first_len.is_null() || second_len.is_null() {
        return MandrillStatus::InvalidArg;
    }
    if first.len() > first_cap || second.len() > second_cap {
        // SAFETY: both length pointers validated non-null above.
        unsafe {
            first_len.write(first.len());
            second_len.write(second.len());
        }
        return MandrillStatus::MemoryUnderbudget;
    }
    if (!first.is_empty() && first_ptr.is_null()) || (!second.is_empty() && second_ptr.is_null()) {
        return MandrillStatus::InvalidArg;
    }
    // SAFETY: capacities and non-null pointers verified above.
    let st1 = unsafe { write_out_bytes(first, first_ptr, first_cap, first_len) };
    if !matches!(st1, MandrillStatus::Ok) {
        return st1;
    }
    // SAFETY: capacities and non-null pointers verified above.
    unsafe { write_out_bytes(second, second_ptr, second_cap, second_len) }
}

/// Release a pinned event payload handle (`RayonCpuComplete`, `CmsReplyComplete`, etc.).
///
/// # Safety
/// `runtime` must be a live pointer returned by `mandrill_runtime_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_event_release_payload(
    runtime: *mut MandrillRuntime,
    resource_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees live runtime pointer.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if inner.event_payloads.release(resource_id) {
            return Ok(MandrillStatus::Ok.as_i32());
        }
        if inner.tokio_ops.release_blocking_result(resource_id) == MandrillStatus::Ok {
            return Ok(MandrillStatus::Ok.as_i32());
        }
        let rayon_st = inner.rayon_ops.release_cpu_result(resource_id);
        if rayon_st == MandrillStatus::Ok {
            return Ok(MandrillStatus::Ok.as_i32());
        }
        if let Some(ops) = inner.effect_ops.as_ref()
            && ops.http_client_release(resource_id) == MandrillStatus::Ok
        {
            return Ok(MandrillStatus::Ok.as_i32());
        }
        Ok(rayon_st.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Parse a `crates/effect::Cron` expression and compute the next UTC occurrence after `after_epoch_ms`.
///
/// # Safety
/// `runtime`, `expr_ptr`, and `out_next_epoch_ms` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cron_next_utc(
    runtime: *mut MandrillRuntime,
    expr_ptr: *const u8,
    expr_len: usize,
    after_epoch_ms: i64,
    out_next_epoch_ms: *mut i64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates live runtime and readable expression slice.
        if unsafe { borrow_runtime(runtime) }.is_err() || out_next_epoch_ms.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Ok(expr) = (unsafe { read_utf8(expr_ptr, expr_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match EffectOpsState::cron_parse_and_next_utc_ms(expr, after_epoch_ms) {
            Ok(next_ms) => {
                // SAFETY: `out_next_epoch_ms` checked non-null.
                unsafe {
                    out_next_epoch_ms.write(next_ms);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Explicitly configure the regional TTL cache capacity (entries & total bytes).
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_configure(
    runtime: *mut MandrillRuntime,
    max_entries: usize,
    max_total_bytes: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates live runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.cache_configure(max_entries, max_total_bytes).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Insert or replace an entry inside the regional TTL cache.
///
/// # Safety
/// `runtime`, `key_ptr`, and `val_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_put(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
    ttl_ms: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(key) = (unsafe { read_bytes(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(val) = (unsafe { read_bytes(val_ptr, val_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(ops.cache_put(key, val, ttl_ms).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Look up an entry in the regional TTL cache and copy bytes into `out_ptr..out_cap`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_get(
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
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(key) = (unsafe { read_bytes(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match ops.cache_get(key) {
            Ok(borrowed) => {
                // SAFETY: slice backed by live regional cache buffer during this call.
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

/// Invalidate a single key inside the regional TTL cache.
///
/// # Safety
/// `runtime` and `key_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_invalidate(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(key) = (unsafe { read_bytes(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(ops.cache_invalidate(key).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Fill `out_ptr..out_len` with cryptographically strong random bytes (zero CL `ironclad`).
///
/// # Safety
/// `runtime` must be live; `out_ptr` must be writable for `out_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_random_bytes(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates live runtime.
        if unsafe { borrow_runtime(runtime) }.is_err() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        if out_len == 0 {
            return Ok(MandrillStatus::Ok.as_i32());
        }
        if out_ptr.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: caller guarantees `out_ptr` is writable for `out_len` bytes.
        let slice = unsafe { core::slice::from_raw_parts_mut(out_ptr, out_len) };
        Ok(EffectOpsState::random_bytes(slice).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Generate a cryptographically uniform `u64` from OS CSPRNG entropy.
///
/// # Safety
/// `runtime` must be live; `out` must be non-null and writable for one `u64`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_random_u64(
    runtime: *mut MandrillRuntime,
    out: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates live runtime and output pointer.
        if unsafe { borrow_runtime(runtime) }.is_err() || out.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        match EffectOpsState::random_u64() {
            Ok(val) => {
                // SAFETY: `out` checked non-null above.
                unsafe {
                    out.write(val);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Generate a cryptographically uniform `u64` in `[lo, hi)` using unbiased rejection sampling.
///
/// Rejects `lo >= hi` with `MandrillStatus::InvalidArg`.
///
/// # Safety
/// `runtime` must be live; `out` must be non-null and writable for one `u64`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_random_range(
    runtime: *mut MandrillRuntime,
    lo: u64,
    hi: u64,
    out: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates live runtime and output pointer.
        if unsafe { borrow_runtime(runtime) }.is_err() || out.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        match EffectOpsState::random_range(lo, hi) {
            Ok(val) => {
                // SAFETY: `out` checked non-null above.
                unsafe {
                    out.write(val);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Read an environment variable through Rust `Config` into caller's output buffer.
///
/// Supports non-destructive two-phase sizing (`out_cap == 0` probes required length).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_config_env_get(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates live runtime and key slice.
        if unsafe { borrow_runtime(runtime) }.is_err() || out_len.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match EffectOpsState::config_env_get(key) {
            Ok(val) => {
                // SAFETY: caller guarantees `out_ptr`/`out_len` valid for `out_cap`.
                Ok(unsafe { write_out_bytes(val.as_bytes(), out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Begin a bounded regional JSON writer inside `REGION_SERVER` (or `process_bytes`).
///
/// When `max_bytes == 0`, derives the per-slot regional ceiling from verified
/// `MandrillBudgetConfig` inside `R`; explicit `max_bytes > 0` is honored verbatim.
///
/// # Safety
/// `runtime` and `out_writer_id` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_begin(
    runtime: *mut MandrillRuntime,
    max_bytes: usize,
    out_writer_id: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_writer_id.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let effective_max = if max_bytes == 0 {
            let source_bytes = if inner.budget.server_bytes > 0 {
                inner.budget.server_bytes
            } else {
                inner.budget.process_bytes
            };
            match inner.default_region_slot_cap(source_bytes) {
                Ok(cap) => cap,
                Err(status) => return Ok(status.as_i32()),
            }
        } else {
            max_bytes
        };
        match ops.json_begin(effective_max) {
            Ok(id) => {
                // SAFETY: `out_writer_id` validated non-null.
                unsafe {
                    out_writer_id.write(id);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Open a JSON object (`{`) inside a regional JSON writer.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_begin_object(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.json_begin_object(writer_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Close a JSON object (`}`) inside a regional JSON writer.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_end_object(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.json_end_object(writer_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Open a JSON array (`[`) inside a regional JSON writer.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_begin_array(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.json_begin_array(writer_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Close a JSON array (`]`) inside a regional JSON writer.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_end_array(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.json_end_array(writer_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write a `"key": "value"` string field inside an open JSON object.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_str(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(val) = (unsafe { read_utf8(val_ptr, val_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let st = ops.json_write_key(writer_id, key);
        if st != MandrillStatus::Ok {
            return Ok(st.as_i32());
        }
        Ok(ops.json_write_str(writer_id, val).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write a `"key": 123` integer field inside an open JSON object.
///
/// # Safety
/// `runtime` and `key_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_i64(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    value: i64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let st = ops.json_write_key(writer_id, key);
        if st != MandrillStatus::Ok {
            return Ok(st.as_i32());
        }
        Ok(ops.json_write_i64(writer_id, value).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write a `"key": true/false` boolean field inside an open JSON object.
///
/// # Safety
/// `runtime` and `key_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_bool(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    value: u32,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let st = ops.json_write_key(writer_id, key);
        if st != MandrillStatus::Ok {
            return Ok(st.as_i32());
        }
        Ok(ops.json_write_bool(writer_id, value != 0).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Finalize a regional JSON writer, copying encoded UTF-8 JSON into `out_ptr` and releasing regional backing
/// only when `write_out_bytes` succeeds (supporting non-destructive two-phase sizing).
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_finish(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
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
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let status = ops.json_finish_with(writer_id, |slice| {
            // SAFETY: caller guarantees `out_ptr`/`out_len` valid for `out_cap`.
            unsafe { write_out_bytes(slice, out_ptr, out_cap, out_len) }
        });
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit an async outbound HTTP/1.1 request routed through Rust `tokio` onto `EventRing`.
///
/// # Safety
/// `runtime` and `req` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_client_submit(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    req: *const MandrillHttpClientRequest,
    max_response_bytes: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if req.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let (Some(ops), Some(env), Some(rt)) = (
            inner.effect_ops.as_ref(),
            inner.env.as_ref(),
            inner.tokio_owner.as_ref(),
        ) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        // SAFETY: `req` non-null; caller guarantees valid borrowed fields during submit.
        Ok(unsafe { ops.http_client_submit(env, rt, op_id, &*req, max_response_bytes) }.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Query monotonic nanoseconds elapsed on `PreparedTokioClock`.
///
/// # Safety
/// `runtime` and `out_ns` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_clock_now_ns(
    runtime: *mut MandrillRuntime,
    out_ns: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_ns.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let Some(env) = inner.env.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        // SAFETY: `out_ns` validated non-null.
        unsafe {
            out_ns.write(TokioOpsState::clock_now_ns(env));
        }
        Ok(MandrillStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a regional `PreparedTokioClock` async timer completing as `MandrillEventKind::TimerFired`.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_submit_timer(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    delay_ms: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(TokioOpsState::submit_timer(env, rt, op_id, delay_ms).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a bounded `TokioBlocking` file read completing as `MandrillEventKind::BlockingOpComplete`.
///
/// # Safety
/// `runtime` and `path_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_submit_blocking_file_read(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    path_ptr: *const u8,
    path_len: usize,
    max_bytes: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(path) = (unsafe { read_utf8(path_ptr, path_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(inner
            .tokio_ops
            .submit_blocking_file_read(env, rt, op_id, path, max_bytes)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a parallel Rust CPU job onto `crates/effect_rayon` (`RayonCpu`) completing on `EventRing`.
///
/// # Safety
/// `runtime` and `input_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_submit_job(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    job_kind: u32,
    input_ptr: *const u8,
    input_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Ok(input) = (unsafe { read_bytes(input_ptr, input_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let kind = match job_kind {
            0 => MandrillRayonJobKind::Sha256,
            1 => MandrillRayonJobKind::ZstdCompress,
            2 => MandrillRayonJobKind::ZstdDecompress,
            3 => MandrillRayonJobKind::ParallelHashBatch,
            _ => return Ok(MandrillStatus::InvalidArg.as_i32()),
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        // Explicit default compression/size parameter: `0` selects zstd library default level on compress
        // and RFC 8878 `Frame_Content_Size` header on decompress (zero magic constants).
        Ok(inner
            .rayon_ops
            .submit_cpu_job(env, rt, op_id, kind, input, 0)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit a parallel SHA-256 hash batch directly from borrowed C slices onto `RayonCpu`.
///
/// Avoids host binary framing and delivers contiguous `slice_count * 32` digest bytes
/// in the `RayonCpuComplete` event payload.
///
/// # Safety
/// `runtime` must be live; when `slice_count > 0`, `slices_ptr` must be readable for `slice_count`
/// [`MandrillBorrowedSlice`] descriptors whose backing bytes are readable for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_submit_hash_batch(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    slices_ptr: *const MandrillBorrowedSlice,
    slice_count: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates live runtime pointer.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let (Some(env), Some(rt)) = (inner.env.as_ref(), inner.tokio_owner.as_ref()) else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let mut slices: Vec<&[u8]> = Vec::new();
        if slice_count > 0 {
            if slices_ptr.is_null() {
                return Ok(MandrillStatus::InvalidArg.as_i32());
            }
            if slices.try_reserve_exact(slice_count).is_err() {
                return Ok(MandrillStatus::MemoryUnderbudget.as_i32());
            }
            // SAFETY: `slices_ptr` non-null and caller guarantees `slice_count` initialized descriptors.
            let raw = unsafe { core::slice::from_raw_parts(slices_ptr, slice_count) };
            for desc in raw {
                // SAFETY: caller guarantees each slice descriptor is readable for this call.
                let Ok(bytes) = (unsafe { desc.as_slice() }) else {
                    return Ok(MandrillStatus::InvalidArg.as_i32());
                };
                slices.push(bytes);
            }
        }
        Ok(inner
            .rayon_ops
            .submit_hash_batch(env, rt, op_id, &slices)
            .as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write a `"key": 3.14` finite IEEE-754 float field inside an open JSON object.
///
/// # Safety
/// `runtime` and `key_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_f64(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    value: f64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let st = ops.json_write_key(writer_id, key);
        if st != MandrillStatus::Ok {
            return Ok(st.as_i32());
        }
        Ok(ops.json_write_f64(writer_id, value).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write a `"key": null` field inside an open JSON object.
///
/// # Safety
/// `runtime` and `key_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_null(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let st = ops.json_write_key(writer_id, key);
        if st != MandrillStatus::Ok {
            return Ok(st.as_i32());
        }
        Ok(ops.json_write_null(writer_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write an escaped JSON object member key (`"key":`) inside an open JSON object so the
/// caller may follow with a nested object, array, or scalar value.
///
/// # Safety
/// `runtime` and `key_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_key(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(key) = (unsafe { read_utf8(key_ptr, key_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(ops.json_write_key(writer_id, key).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write an escaped UTF-8 string value (for array elements, root values, or after `_key`).
///
/// # Safety
/// `runtime` and `val_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_str(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    val_ptr: *const u8,
    val_len: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(val) = (unsafe { read_utf8(val_ptr, val_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(ops.json_write_str(writer_id, val).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write a signed 64-bit integer value (for array elements, root values, or after `_key`).
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_i64(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    value: i64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.json_write_i64(writer_id, value).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write a finite IEEE-754 64-bit float value (for array elements, root values, or after `_key`).
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_f64(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    value: f64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.json_write_f64(writer_id, value).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write a boolean value (`0` = `false`, non-zero = `true`) for array/root/keyed slots.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_bool(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    value: u8,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.json_write_bool(writer_id, value != 0).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Write a JSON `null` value for array/root/keyed slots.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_null(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.json_write_null(writer_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Strictly parse RFC 8259 UTF-8 JSON into a compact little-endian binary TLV AST buffer.
///
/// Supports two-phase buffer sizing via `write_out_bytes`.
///
/// # Safety
/// All pointers must be valid for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_parse(
    json_ptr: *const u8,
    json_len: usize,
    max_depth: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates input pointer and length.
        let Ok(input) = (unsafe { read_bytes(json_ptr, json_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        match crate::effect_ops::parse_json_to_tlv(input, max_depth) {
            Ok(encoded) => {
                // SAFETY: caller guarantees `out_ptr`/`out_len` valid for declared capacity.
                Ok(unsafe { write_out_bytes(&encoded, out_ptr, out_cap, out_len) }.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Explicitly release an open or abandoned regional JSON writer without finalizing.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_release(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.json_release(writer_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Evict every entry from the regional TTL cache and return 100% of its buffers.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_clear(runtime: *mut MandrillRuntime) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.cache_clear().as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Increment a counter metric via `effect::MemoryMetricRecorder`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_counter_inc(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    delta: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(ops.metric_counter_inc(name, delta).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Set a finite floating-point gauge metric via `effect::MemoryMetricRecorder`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_gauge_set(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    value: f64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(ops.metric_gauge_set(name, value).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Observe a finite floating-point histogram sample via `EffectOpsState`.
///
/// # Safety
/// `runtime` and `name_ptr` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_histogram_observe(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    value: f64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let Ok(name) = (unsafe { read_utf8(name_ptr, name_len) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        Ok(ops.metric_histogram_observe(name, value).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Take a completed outbound HTTP/1.1 client response (`status`, formatted `headers`, `body`).
///
/// Peeks non-destructively and removes the stored response ONLY when BOTH headers and body fit;
/// on `MemoryUnderbudget`, writes both required lengths without dropping the response.
///
/// # Safety
/// All pointers must be valid for their declared capacities.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_client_take_response(
    runtime: *mut MandrillRuntime,
    handle_id: u64,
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
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        let status = ops.with_http_client_response(handle_id, |resp| {
            // SAFETY: `out_status` validated non-null.
            unsafe {
                out_status.write(resp.status_code);
            }
            let mut hdr_bytes = Vec::new();
            for (name, value) in &resp.headers {
                hdr_bytes.extend_from_slice(name.as_bytes());
                hdr_bytes.extend_from_slice(b": ");
                hdr_bytes.extend_from_slice(value);
                hdr_bytes.push(b'\n');
            }
            // SAFETY: caller guarantees output buffers valid for declared capacities.
            unsafe {
                write_two_out_bytes(
                    &hdr_bytes,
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

/// Release a completed outbound HTTP/1.1 client response handle without consuming it.
///
/// # Safety
/// `runtime` must be a live pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_client_release(
    runtime: *mut MandrillRuntime,
    handle_id: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates runtime.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        let Some(ops) = inner.effect_ops.as_ref() else {
            return Ok(MandrillStatus::Closed.as_i32());
        };
        Ok(ops.http_client_release(handle_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Query current wall-clock UTC time in signed Unix epoch milliseconds.
///
/// # Safety
/// `runtime` and `out_utc_ms` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_clock_utc_ms(
    runtime: *mut MandrillRuntime,
    out_utc_ms: *mut i64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        if unsafe { borrow_runtime(runtime) }.is_err() || out_utc_ms.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: `out_utc_ms` validated non-null.
        unsafe {
            out_utc_ms.write(TokioOpsState::clock_utc_ms());
        }
        Ok(MandrillStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Copy a completed `RayonCpu` job output payload by `handle_id` into caller's output buffer.
///
/// # Safety
/// All pointers must be valid for their declared capacities.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_read_result(
    runtime: *mut MandrillRuntime,
    handle_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: validates pointers.
        let Ok(inner) = (unsafe { borrow_runtime(runtime) }) else {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        };
        if out_len.is_null() || (out_cap > 0 && out_ptr.is_null()) {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: validated non-null when `out_cap > 0`.
        let out_slice = if out_cap == 0 {
            &mut [][..]
        } else {
            unsafe { core::slice::from_raw_parts_mut(out_ptr, out_cap) }
        };
        match inner.rayon_ops.read_cpu_result(handle_id, out_slice) {
            Ok(written) => {
                // SAFETY: `out_len` validated non-null.
                unsafe {
                    out_len.write(written);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Synchronous `effect::BlockingExecutor` running one diagnostic syscall job in-place
/// for `crates/effect_server_web::diagnostics::process` without spawning OS threads.
struct InlineProcessStatsExecutor;

impl effect::BlockingExecutor for InlineProcessStatsExecutor {
    fn submit(&self, job: effect::ScheduledJob) -> Result<(), effect::Defect> {
        job.run()
    }
}

/// Minimal `EffectEnvironment` supplying [`InlineProcessStatsExecutor`] to
/// `crates/effect_server_web::diagnostics::process`.
struct ProcessStatsEnv;

impl effect::HasBlockingExecutor for ProcessStatsEnv {
    type Executor = InlineProcessStatsExecutor;

    fn blocking_executor(&self) -> &Self::Executor {
        &InlineProcessStatsExecutor
    }
}

/// Cooperative self-wake flag used to drive `effect! { run; ... }` trampoline yields to completion.
struct SelfWakeFlag(std::sync::atomic::AtomicBool);

impl std::task::Wake for SelfWakeFlag {
    fn wake(self: std::sync::Arc<Self>) {
        self.0.store(true, std::sync::atomic::Ordering::Release);
    }

    fn wake_by_ref(self: &std::sync::Arc<Self>) {
        self.0.store(true, std::sync::atomic::Ordering::Release);
    }
}

/// Query real OS process telemetry (PID, peak resident RSS bytes, cumulative user+sys CPU µs)
/// strictly through `crates/effect_server_web::diagnostics::process`.
///
/// # Safety
/// Any non-null output pointer must be properly aligned and writable for its target type.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_process_stats(
    out_pid: *mut u32,
    out_rss_bytes: *mut u64,
    out_cpu_us: *mut u64,
) -> i32 {
    catch_ffi(|| {
        if out_pid.is_null() && out_rss_bytes.is_null() && out_cpu_us.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        let program = effect_server_web::diagnostics::process::<ProcessStatsEnv>(
            effect_server_web::diagnostics::OperationTracker::new(),
        );
        let env = std::sync::Arc::new(ProcessStatsEnv);
        let fut = effect::effect! { run; program: program, environment: env, };
        let flag = std::sync::Arc::new(SelfWakeFlag(std::sync::atomic::AtomicBool::new(false)));
        let waker = std::task::Waker::from(std::sync::Arc::clone(&flag));
        let mut cx = core::task::Context::from_waker(&waker);
        let mut pinned = core::pin::pin!(fut);
        let outcome = loop {
            flag.0.store(false, std::sync::atomic::Ordering::Relaxed);
            match pinned.as_mut().poll(&mut cx) {
                core::task::Poll::Ready(exit) => break exit,
                core::task::Poll::Pending => {
                    if !flag.0.load(std::sync::atomic::Ordering::Acquire) {
                        return Ok(MandrillStatus::InternalDefect.as_i32());
                    }
                }
            }
        };
        let snapshot = match outcome {
            effect::Exit::Success(snap) => snap,
            effect::Exit::Fail(_) => return Ok(MandrillStatus::IoError.as_i32()),
            effect::Exit::Interrupted => return Ok(MandrillStatus::Cancelled.as_i32()),
            effect::Exit::Die(_) | effect::Exit::FinalizationFailed(_) => {
                return Ok(MandrillStatus::InternalDefect.as_i32());
            }
        };
        let rss_bytes = match snapshot.peak_resident_bytes {
            effect_server_web::diagnostics::Measurement::Available(bytes) => bytes,
            effect_server_web::diagnostics::Measurement::Unavailable(_) => 0,
        };
        let cpu_us = match snapshot.cpu {
            effect_server_web::diagnostics::Measurement::Available(dur) => {
                u64::try_from(dur.as_micros()).unwrap_or(u64::MAX)
            }
            effect_server_web::diagnostics::Measurement::Unavailable(_) => 0,
        };
        if !out_pid.is_null() {
            // SAFETY: checked non-null above.
            unsafe {
                out_pid.write(snapshot.process_id);
            }
        }
        if !out_rss_bytes.is_null() {
            // SAFETY: checked non-null above.
            unsafe {
                out_rss_bytes.write(rss_bytes);
            }
        }
        if !out_cpu_us.is_null() {
            // SAFETY: checked non-null above.
            unsafe {
                out_cpu_us.write(cpu_us);
            }
        }
        Ok(MandrillStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}
