//! `asgi_server` (`rlib` + `staticlib`): Effect-based cross-platform Rust ASGI 3.0 server
//! built purely on top of untouched `crates/effect`, `crates/effect_tokio`, `crates/effect_server`,
//! and `crates/native_interop`.
//!
//! ZERO `#[global_allocator]` lives here. Consumer owns the root memory budget and carves a
//! dedicated Rust segment + disjoint partitions passed via `AsgiAllocatorVTable` and
//! `AsgiRustSegmentBudget`.

pub use mojo_effect_bridge;

pub mod abi;
pub mod bytes_bridge;
pub mod demand;
pub mod driver_future;
pub mod extension_hooks;
pub mod host_runner;
pub mod http_bridge;
pub mod http_extras;
pub mod input_bridge;
pub mod lifespan_bridge;
pub mod memory_bridge;
pub mod routing;
pub mod server;
pub mod tokio_runtime;
pub mod wake_bridge;
pub mod ws_bridge;

use crate::abi::{
    ASGI_INPUT_ERR_INVALID, ASGI_INPUT_ERR_NONE, AsgiAllocatorVTable, AsgiAppVTable,
    AsgiBlockingJobFn, AsgiBoundAddr, AsgiDriverCancelFn, AsgiDriverDestroyFn,
    AsgiDriverInstallWakerFn, AsgiDriverPollFn, AsgiExtensionEntry, AsgiForeignBytes,
    AsgiHeaderPair, AsgiHostCapacities, AsgiMojoOwnedBytes, AsgiReceiveEvent, AsgiRustDemand,
    AsgiRustMemoryReport, AsgiRustSegmentBudget, AsgiScopeHeaderView, AsgiSlice, AsgiStatus,
    AsgiTokioConfig, AsgiWakeFn, CAsgiAccountedMultipartPolicy, CAsgiCookieSpec,
    CAsgiFileRangeSpec, CAsgiFormPolicy, CAsgiMediaOffer, CAsgiMultipartPartInfo,
    CAsgiMultipartPolicy, CAsgiParamPair, CAsgiProblemSpec, CAsgiRouteSpec, CAsgiSsePolicy,
    CAsgiSseRecord, CAsgiValidationProblemSpec, CAsgiValidators,
};
use crate::bytes_bridge::{
    regional_as_mut, regional_as_ref, regional_from_raw, regional_into_raw, release_foreign_bytes,
};
use crate::demand::{compute_rust_demand, map_config_or_memory};
use crate::extension_hooks::{AsgiExtensionList, DemoHeaderTagHook};
use crate::host_runner::{AsgiRustHost, run_mojo_effect_blocking};
use crate::http_bridge::{
    AsgiInvocation, HttpInvocation, InvocationBody, InvocationTag, SyncFastInvocation,
};
use crate::http_extras::{
    encode_sse_record_to_buf, evaluate_validators_on_request, evaluate_validators_raw,
    format_cookie_to_buf, negotiate_accept_on_headers, negotiate_accept_raw,
    read_sse_cursor_to_buf, render_problem_to_buf, render_validation_problem_to_buf,
    send_file_range_on_http, send_http_sse_event, validate_media_type_slice,
};
use crate::input_bridge::{
    MultipartStreamHandle, compute_form_prepared_storage_bytes, decode_url_encoded_to_buf,
    extract_request_field, poll_read_accounted_multipart_fields, poll_read_form, write_detail,
};
use crate::memory_bridge::{REGION_BRIDGE, REGION_TOKIO, snapshot_rust_memory};
use crate::routing::{
    AsgiRouteTable, copy_path_capture_to_buffer, decode_param_pairs, write_bytes_to_out_buf,
};
use crate::tokio_runtime::{AsgiRustBlocking, AsgiRustRuntime, AsgiRustTimer};
use effect_server::Request;
use native_interop::catch_ffi;
use std::ffi::c_void;
use std::net::SocketAddr;
use std::sync::Arc;

// ---------------------------------------------------------------------------
// 1. Checked demand query
// ---------------------------------------------------------------------------

/// Compute exact lower-bound Rust partition floors for caller capacities.
///
/// # Safety
/// All pointer arguments must be non-null and properly aligned for their respective C structs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_rust_demand(
    tokio_cfg: *const AsgiTokioConfig,
    cap: *const AsgiHostCapacities,
    out_demand: *mut AsgiRustDemand,
) -> i32 {
    catch_ffi(|| {
        if tokio_cfg.is_null() || cap.is_null() || out_demand.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        // SAFETY: validated non-null C-ABI pointers.
        let (tcfg, hcap) = unsafe { (&*tokio_cfg, &*cap) };
        match compute_rust_demand(tcfg, hcap) {
            Ok(demand) => {
                // SAFETY: caller supplied writable `out_demand`.
                unsafe { out_demand.write(demand) };
                Ok(AsgiStatus::Ok.as_i32())
            }
            Err(err) => Ok(map_config_or_memory(err).as_i32()),
        }
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

// ---------------------------------------------------------------------------
// 2. Caller-owned regional effect_tokio runtime + dedicated Rust memory root
// ---------------------------------------------------------------------------

/// Create a caller-owned regional Tokio runtime inside the consumer's dedicated Rust segment.
///
/// # Safety
/// `rust_segment_allocator`, `budget`, and `tokio_cfg` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_runtime_create(
    rust_segment_allocator: *const AsgiAllocatorVTable,
    budget: *const AsgiRustSegmentBudget,
    tokio_cfg: *const AsgiTokioConfig,
    out_status: *mut i32,
) -> *mut AsgiRustRuntime {
    let write_status = |st: AsgiStatus| {
        if !out_status.is_null() {
            // SAFETY: caller supplied writable `out_status`.
            unsafe { out_status.write(st.as_i32()) };
        }
    };
    catch_ffi(|| {
        if rust_segment_allocator.is_null() || budget.is_null() || tokio_cfg.is_null() {
            write_status(AsgiStatus::Invalid);
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: validated non-null pointers.
        let (vtable, seg_budget, tcfg) = unsafe { (*rust_segment_allocator, *budget, *tokio_cfg) };
        match AsgiRustRuntime::create_raw(vtable, seg_budget, tcfg) {
            Ok(rt) => {
                write_status(AsgiStatus::Ok);
                Ok(rt)
            }
            Err(status) => {
                write_status(status);
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        write_status(AsgiStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Snapshot unified per-partition memory usage for the Rust segment.
///
/// # Safety
/// `rt` and `out_report` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_runtime_memory_report(
    rt: *const AsgiRustRuntime,
    out_report: *mut AsgiRustMemoryReport,
) -> i32 {
    catch_ffi(|| {
        if rt.is_null() || out_report.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        // SAFETY: validated non-null regional handle pointer.
        let Some(runtime) = (unsafe { regional_as_ref::<AsgiRustRuntime>(rt.cast()) }) else {
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        match snapshot_rust_memory(&runtime.memory) {
            Ok(report) => {
                // SAFETY: caller supplied writable `out_report`.
                unsafe { out_report.write(report) };
                Ok(AsgiStatus::Ok.as_i32())
            }
            Err(err) => Ok(AsgiStatus::from_memory(err).as_i32()),
        }
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Request host-wide cooperative cancellation on `rt`.
///
/// # Safety
/// `rt` must be null or a live pointer returned by `asgi_tokio_runtime_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_runtime_request_cancel(rt: *mut AsgiRustRuntime) {
    let _ = catch_ffi(|| {
        // SAFETY: caller guarantees `rt` is live when non-null.
        if let Some(runtime) = unsafe { regional_as_ref::<AsgiRustRuntime>(rt.cast()) } {
            runtime.request_cancel();
        }
        Ok(())
    });
}

/// Query whether host cancellation has been requested (`1` = yes, `0` = no).
///
/// # Safety
/// `rt` must be null or a live pointer returned by `asgi_tokio_runtime_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_runtime_is_cancelled(rt: *const AsgiRustRuntime) -> i32 {
    let Some(val) = catch_ffi(|| {
        // SAFETY: caller guarantees `rt` is live when non-null.
        let Some(runtime) = (unsafe { regional_as_ref::<AsgiRustRuntime>(rt.cast()) }) else {
            return Ok(0);
        };
        Ok(i32::from(runtime.is_cancelled()))
    }) else {
        return 0;
    };
    val
}

/// Drain `effect_tokio` providers and destroy `AsgiRustRuntime`.
///
/// # Safety
/// `rt` must be null or a unique pointer returned by `asgi_tokio_runtime_create`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_runtime_destroy(rt: *mut AsgiRustRuntime) {
    let _ = catch_ffi(|| {
        if !rt.is_null() {
            // SAFETY: caller transfers sole ownership of the regional `AsgiRustRuntime`.
            drop(unsafe { regional_from_raw::<AsgiRustRuntime>(rt.cast()) });
        }
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 3. Outer Mojo Effect blocking runner on effect_tokio (0% idle CPU)
// ---------------------------------------------------------------------------

/// Drive an outer Mojo `Effect` driver to settlement on `rt`'s Tokio reactor at 0% idle CPU.
///
/// # Safety
/// `rt` and `mojo_driver` must be valid non-null pointers paired with the supplied callbacks.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_run_mojo_effect_blocking(
    rt: *mut AsgiRustRuntime,
    mojo_driver: *mut c_void,
    poll_fn: AsgiDriverPollFn,
    cancel_fn: AsgiDriverCancelFn,
    destroy_fn: AsgiDriverDestroyFn,
    install_waker_fn: AsgiDriverInstallWakerFn,
) -> i32 {
    catch_ffi(|| {
        if rt.is_null() || mojo_driver.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `rt` is live for the duration of `block_on`.
        let Some(runtime) = (unsafe { regional_as_ref::<AsgiRustRuntime>(rt.cast()) }) else {
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        Ok(run_mojo_effect_blocking(
            runtime,
            mojo_driver,
            poll_fn,
            cancel_fn,
            destroy_fn,
            install_waker_fn,
        )
        .as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

// ---------------------------------------------------------------------------
// 4. effect_tokio timer & blocking pool bridges
// ---------------------------------------------------------------------------

/// Start a non-blocking regional `TokioClock` timer waking Mojo via `mojo_wake_fn(mojo_wake_ctx)`.
///
/// # Safety
/// `rt` must be valid and non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_sleep_start(
    rt: *mut AsgiRustRuntime,
    duration_ms: u64,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: AsgiWakeFn,
    out_status: *mut i32,
) -> *mut AsgiRustTimer {
    let write_status = |st: AsgiStatus| {
        if !out_status.is_null() {
            // SAFETY: caller supplied writable `out_status`.
            unsafe { out_status.write(st.as_i32()) };
        }
    };
    catch_ffi(|| {
        // SAFETY: caller guarantees `rt` is live when non-null.
        let Some(runtime) = (unsafe { regional_as_ref::<AsgiRustRuntime>(rt.cast()) }) else {
            write_status(AsgiStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let timer = match AsgiRustTimer::start(runtime, duration_ms, mojo_wake_ctx, mojo_wake_fn) {
            Ok(t) => t,
            Err(status) => {
                write_status(status);
                return Ok(core::ptr::null_mut());
            }
        };
        let alloc = match runtime.memory.allocator(REGION_TOKIO) {
            Ok(a) => a,
            Err(err) => {
                write_status(AsgiStatus::from_memory(err));
                return Ok(core::ptr::null_mut());
            }
        };
        match regional_into_raw(timer, alloc, REGION_TOKIO) {
            Ok(raw) => {
                write_status(AsgiStatus::Ok);
                Ok(raw.cast::<AsgiRustTimer>())
            }
            Err(err) => {
                write_status(AsgiStatus::from_memory(err));
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        write_status(AsgiStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Poll an `AsgiRustTimer` (`Ok` = elapsed, `Pending`, `Cancelled`).
///
/// # Safety
/// `timer` must be non-null and live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_sleep_poll(timer: *mut AsgiRustTimer) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `timer` is live when non-null.
        let Some(timer_ref) = (unsafe { regional_as_ref::<AsgiRustTimer>(timer.cast()) }) else {
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        Ok(timer_ref.poll_status().as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Cancel an in-flight `AsgiRustTimer`.
///
/// # Safety
/// `timer` must be null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_sleep_cancel(timer: *mut AsgiRustTimer) {
    let _ = catch_ffi(|| {
        // SAFETY: caller guarantees exclusive access to `timer` when non-null.
        if let Some(timer_mut) = unsafe { regional_as_mut::<AsgiRustTimer>(timer.cast()) } {
            timer_mut.cancel();
        }
        Ok(())
    });
}

/// Destroy an `AsgiRustTimer`.
///
/// # Safety
/// `timer` must be null or a unique pointer returned by `asgi_tokio_sleep_start`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_sleep_destroy(timer: *mut AsgiRustTimer) {
    let _ = catch_ffi(|| {
        if !timer.is_null() {
            // SAFETY: caller transfers sole ownership of the regional `AsgiRustTimer`.
            drop(unsafe { regional_from_raw::<AsgiRustTimer>(timer.cast()) });
        }
        Ok(())
    });
}

/// Spawn a blocking callback under `TokioBlocking` admission on the runtime's blocking pool.
///
/// # Safety
/// `rt` must be valid and non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_blocking_start(
    rt: *mut AsgiRustRuntime,
    job_ctx: *mut c_void,
    job_fn: AsgiBlockingJobFn,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: AsgiWakeFn,
    out_status: *mut i32,
) -> *mut AsgiRustBlocking {
    let write_status = |st: AsgiStatus| {
        if !out_status.is_null() {
            // SAFETY: caller supplied writable `out_status`.
            unsafe { out_status.write(st.as_i32()) };
        }
    };
    catch_ffi(|| {
        // SAFETY: caller guarantees `rt` is live when non-null.
        let Some(runtime) = (unsafe { regional_as_ref::<AsgiRustRuntime>(rt.cast()) }) else {
            write_status(AsgiStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let job =
            match AsgiRustBlocking::start(runtime, job_ctx, job_fn, mojo_wake_ctx, mojo_wake_fn) {
                Ok(j) => j,
                Err(status) => {
                    write_status(status);
                    return Ok(core::ptr::null_mut());
                }
            };
        let alloc = match runtime.memory.allocator(REGION_TOKIO) {
            Ok(a) => a,
            Err(err) => {
                write_status(AsgiStatus::from_memory(err));
                return Ok(core::ptr::null_mut());
            }
        };
        match regional_into_raw(job, alloc, REGION_TOKIO) {
            Ok(raw) => {
                write_status(AsgiStatus::Ok);
                Ok(raw.cast::<AsgiRustBlocking>())
            }
            Err(err) => {
                write_status(AsgiStatus::from_memory(err));
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        write_status(AsgiStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Poll an `AsgiRustBlocking` job (`Ok` writes `*out_job_result`, or `Pending`).
///
/// # Safety
/// `job` and `out_job_result` must be non-null and valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_blocking_poll(
    job: *mut AsgiRustBlocking,
    out_job_result: *mut i32,
) -> i32 {
    catch_ffi(|| {
        if out_job_result.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `job` is live when non-null.
        let Some(job_ref) = (unsafe { regional_as_ref::<AsgiRustBlocking>(job.cast()) }) else {
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        job_ref.poll_result().map_or_else(
            || Ok(AsgiStatus::Pending.as_i32()),
            |val| {
                // SAFETY: caller supplied writable `out_job_result`.
                unsafe { out_job_result.write(val) };
                Ok(AsgiStatus::Ok.as_i32())
            },
        )
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Destroy an `AsgiRustBlocking` handle.
///
/// # Safety
/// `job` must be null or a unique pointer returned by `asgi_tokio_blocking_start`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_blocking_destroy(job: *mut AsgiRustBlocking) {
    let _ = catch_ffi(|| {
        if !job.is_null() {
            // SAFETY: caller transfers sole ownership of the regional `AsgiRustBlocking`.
            drop(unsafe { regional_from_raw::<AsgiRustBlocking>(job.cast()) });
        }
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 5. Extension hook registry
// ---------------------------------------------------------------------------

/// Create an empty `AsgiExtensionList` handle.
#[unsafe(no_mangle)]
pub extern "C" fn asgi_extensions_new() -> *mut AsgiExtensionList {
    let Some(ptr) = catch_ffi(|| Ok(Box::into_raw(Box::new(AsgiExtensionList::new())))) else {
        return core::ptr::null_mut();
    };
    ptr
}

/// Attach a demo response-header + scope-extension hook for testing/exercising the extension seam.
///
/// # Safety
/// `list` must be null or a valid mutable pointer returned by `asgi_extensions_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_extensions_add_demo_tag(
    list: *mut AsgiExtensionList,
    extension_id: u64,
    header_name: *const AsgiSlice,
    static_tag: *const AsgiSlice,
) {
    let _ = catch_ffi(|| {
        if list.is_null() || header_name.is_null() || static_tag.is_null() {
            return Ok(());
        }
        // SAFETY: caller passed valid non-null pointers to slices and `list`.
        let (Some(name), Some(tag)) = (unsafe { (*header_name).as_bytes() }, unsafe {
            (*static_tag).as_bytes()
        }) else {
            return Ok(());
        };
        if let Some(hook) = DemoHeaderTagHook::new(extension_id, name, tag) {
            // SAFETY: exclusive mutable access to `list`.
            unsafe { (*list).push(Arc::new(hook)) };
        }
        Ok(())
    });
}

/// Borrow a cloneable `SharedTokioHandle` from `AsgiRustRuntime`.
///
/// Allocated directly inside the runtime's consumer-owned `REGION_TOKIO` partition via
/// `regional_into_raw` so `mojo_bridge_shared_tokio_destroy` reclaims it via `regional_from_raw`.
///
/// # Safety
/// `rt` must be a valid pointer returned by `asgi_tokio_runtime_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_tokio_runtime_shared_handle(
    rt: *const AsgiRustRuntime,
) -> *mut mojo_effect_bridge::tokio_runtime::SharedTokioHandle {
    let Some(ptr) = catch_ffi(|| {
        // SAFETY: caller guarantees `rt` is a live regional handle from `asgi_tokio_runtime_create`.
        let Some(runtime) = (unsafe { regional_as_ref::<AsgiRustRuntime>(rt.cast()) }) else {
            return Ok(core::ptr::null_mut());
        };
        let Ok(handle) = runtime.shared_tokio_handle() else {
            return Ok(core::ptr::null_mut());
        };
        let Ok(alloc) = runtime.memory.allocator(REGION_TOKIO) else {
            return Ok(core::ptr::null_mut());
        };
        Ok(regional_into_raw(handle, alloc, REGION_TOKIO).map_or(
            core::ptr::null_mut(),
            <*mut c_void>::cast::<mojo_effect_bridge::tokio_runtime::SharedTokioHandle>,
        ))
    }) else {
        return core::ptr::null_mut();
    };
    ptr
}

/// Enable opt-in `PreparedEndpointBytePools` inside `REGION_BODIES` for sibling extensions
/// (`Csp::header_prepared`, `PreparedWorkflowGroup`, etc.) without breaking `AsgiHostCapacities`.
///
/// # Safety
/// `list` must be a valid mutable pointer returned by `asgi_extensions_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_extensions_enable_endpoint_byte_pools(
    list: *mut AsgiExtensionList,
    encoded_buffers: usize,
    encoded_bytes: usize,
    decoded_buffers: usize,
    decoded_bytes: usize,
    output_buffers: usize,
    output_bytes: usize,
    response_header_buffers: usize,
    response_header_bytes: usize,
) {
    let _ = catch_ffi(|| {
        if list.is_null() {
            return Ok(());
        }
        // SAFETY: caller holds exclusive mutable access to `list` before `asgi_host_start`.
        unsafe {
            (*list).set_endpoint_byte_pools(crate::extension_hooks::EndpointBytePoolConfig {
                encoded_buffers,
                encoded_bytes,
                decoded_buffers,
                decoded_bytes,
                output_buffers,
                output_bytes,
                response_header_buffers,
                response_header_bytes,
            });
        }
        Ok(())
    });
}

/// Destroy an `AsgiExtensionList`.
///
/// # Safety
/// `list` must be null or a unique pointer returned by `asgi_extensions_new`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_extensions_destroy(list: *mut AsgiExtensionList) {
    let _ = catch_ffi(|| {
        if !list.is_null() {
            // SAFETY: caller transfers sole ownership.
            drop(unsafe { Box::from_raw(list) });
        }
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 6. Non-blocking AsgiRustHost lifecycle
// ---------------------------------------------------------------------------

/// Start an `AsgiRustHost` asynchronously on `rt`.
///
/// # Safety
/// `rt`, `capacities`, `app`, and `bind_addr` must be valid non-null pointers.
/// `root_path` and `extensions` may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_host_start(
    rt: *mut AsgiRustRuntime,
    capacities: *const AsgiHostCapacities,
    app: *const AsgiAppVTable,
    bind_addr: *const AsgiSlice,
    root_path: *const AsgiSlice,
    extensions: *const AsgiExtensionList,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: AsgiWakeFn,
    out_status: *mut i32,
) -> *mut AsgiRustHost {
    let write_status = |st: AsgiStatus| {
        if !out_status.is_null() {
            // SAFETY: caller supplied writable `out_status`.
            unsafe { out_status.write(st.as_i32()) };
        }
    };
    catch_ffi(|| {
        if rt.is_null() || capacities.is_null() || app.is_null() || bind_addr.is_null() {
            write_status(AsgiStatus::Invalid);
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: validated non-null pointers and slice.
        let Some(runtime) = (unsafe { regional_as_ref::<AsgiRustRuntime>(rt.cast()) }) else {
            write_status(AsgiStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let (cap, vtable, addr_bytes) = unsafe { (*capacities, *app, (*bind_addr).as_bytes()) };
        let Some(addr_bytes) = addr_bytes else {
            write_status(AsgiStatus::Invalid);
            return Ok(core::ptr::null_mut());
        };
        let Ok(addr_str) = core::str::from_utf8(addr_bytes) else {
            write_status(AsgiStatus::Config);
            return Ok(core::ptr::null_mut());
        };
        let Ok(parsed_addr) = addr_str.parse::<SocketAddr>() else {
            write_status(AsgiStatus::Config);
            return Ok(core::ptr::null_mut());
        };
        let root_path_arc: Arc<[u8]> = if root_path.is_null() {
            Arc::from([])
        } else {
            // SAFETY: caller supplied valid `root_path` slice pointer.
            let Some(bytes) = (unsafe { (*root_path).as_bytes() }) else {
                write_status(AsgiStatus::Invalid);
                return Ok(core::ptr::null_mut());
            };
            Arc::from(bytes)
        };
        let ext_list = if extensions.is_null() {
            AsgiExtensionList::new()
        } else {
            // SAFETY: caller supplied valid `AsgiExtensionList`.
            unsafe { (*extensions).clone() }
        };

        let host = match AsgiRustHost::start(
            runtime,
            cap,
            vtable,
            parsed_addr,
            root_path_arc,
            &ext_list,
            mojo_wake_ctx,
            mojo_wake_fn,
        ) {
            Ok(host) => host,
            Err(status) => {
                write_status(status);
                return Ok(core::ptr::null_mut());
            }
        };
        let alloc = match runtime.memory.allocator(REGION_BRIDGE) {
            Ok(a) => a,
            Err(err) => {
                write_status(AsgiStatus::from_memory(err));
                return Ok(core::ptr::null_mut());
            }
        };
        match regional_into_raw(host, alloc, REGION_BRIDGE) {
            Ok(raw) => {
                write_status(AsgiStatus::Ok);
                Ok(raw.cast::<AsgiRustHost>())
            }
            Err(err) => {
                write_status(AsgiStatus::from_memory(err));
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        write_status(AsgiStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Poll whether `AsgiRustHost` has bound its listener (and completed lifespan startup).
///
/// # Safety
/// `host` and `out_addr` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_host_poll_ready(
    host: *mut AsgiRustHost,
    out_addr: *mut AsgiBoundAddr,
) -> i32 {
    catch_ffi(|| {
        if out_addr.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        // SAFETY: validated non-null regional handle pointer.
        let Some(host_ref) = (unsafe { regional_as_ref::<AsgiRustHost>(host.cast()) }) else {
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        let mut addr = AsgiBoundAddr::default();
        let status = host_ref.poll_ready(&mut addr);
        if status == AsgiStatus::Ok {
            // SAFETY: caller supplied writable `out_addr`.
            unsafe { out_addr.write(addr) };
        }
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Initiate graceful drain + lifespan shutdown on `host`.
///
/// # Safety
/// `host` must be null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_host_request_shutdown(host: *mut AsgiRustHost) {
    let _ = catch_ffi(|| {
        // SAFETY: caller guarantees `host` is live when non-null.
        if let Some(host_ref) = unsafe { regional_as_ref::<AsgiRustHost>(host.cast()) } {
            host_ref.request_shutdown();
        }
        Ok(())
    });
}

/// Poll whether graceful drain + lifespan shutdown has finished.
///
/// # Safety
/// `host` must be valid and non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_host_poll_shutdown(
    host: *mut AsgiRustHost,
    mojo_wake_ctx: *mut c_void,
    mojo_wake_fn: AsgiWakeFn,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `host` is live when non-null.
        let Some(host_ref) = (unsafe { regional_as_ref::<AsgiRustHost>(host.cast()) }) else {
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        Ok(host_ref.poll_shutdown(mojo_wake_ctx, mojo_wake_fn).as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Destroy an `AsgiRustHost`.
///
/// # Safety
/// `host` must be null or a unique pointer returned by `asgi_host_start`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_host_destroy(host: *mut AsgiRustHost) {
    let _ = catch_ffi(|| {
        if !host.is_null() {
            // SAFETY: caller transfers sole ownership of the regional `AsgiRustHost`.
            drop(unsafe { regional_from_raw::<AsgiRustHost>(host.cast()) });
        }
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 7. Request-lifetime zero-copy Scope inspection
// ---------------------------------------------------------------------------

/// Borrow a live `&AsgiInvocation` after verifying its offset-0 tag.
///
/// # Safety
/// `rust_invocation` must be non-null and point to a valid `AsgiInvocation` or `SyncFastInvocation`.
#[inline]
unsafe fn as_live_invocation<'a>(rust_invocation: *mut c_void) -> Option<&'a AsgiInvocation> {
    if unsafe { AsgiInvocation::read_tag(rust_invocation) } == InvocationTag::Live {
        Some(unsafe { &*rust_invocation.cast::<AsgiInvocation>() })
    } else {
        None
    }
}

/// Borrow a live `&HttpInvocation` when `rust_invocation` is a live HTTP invocation.
///
/// # Safety
/// `rust_invocation` must be non-null and point to a valid `AsgiInvocation` or `SyncFastInvocation`.
#[inline]
unsafe fn as_live_http<'a>(rust_invocation: *mut c_void) -> Option<&'a HttpInvocation> {
    unsafe { as_live_invocation(rust_invocation) }.and_then(AsgiInvocation::http)
}

/// Borrow the real `&effect_server::Request` from either a live HTTP invocation or a stack-local
/// `SyncFastInvocation`.
///
/// # Safety
/// `rust_invocation` must be non-null and point to a valid `AsgiInvocation` or `SyncFastInvocation`.
#[inline]
unsafe fn as_invocation_request<'a>(rust_invocation: *mut c_void) -> Option<&'a Request> {
    match unsafe { AsgiInvocation::read_tag(rust_invocation) } {
        InvocationTag::Live => unsafe { &*rust_invocation.cast::<AsgiInvocation>() }.request(),
        InvocationTag::SyncFast => {
            Some(unsafe { &*rust_invocation.cast::<SyncFastInvocation<'_>>() }.request())
        }
    }
}

/// Read immutable scope metadata for a live or fast-sync invocation.
///
/// # Safety
/// `rust_invocation` and `out_info` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_invocation_scope_info(
    rust_invocation: *mut c_void,
    out_info: *mut AsgiScopeHeaderView,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || out_info.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let view = match unsafe { AsgiInvocation::read_tag(rust_invocation) } {
            InvocationTag::Live => {
                let inv = unsafe { &*rust_invocation.cast::<AsgiInvocation>() };
                inv.scope.header_view()
            }
            InvocationTag::SyncFast => {
                let sync_inv = unsafe { &*rust_invocation.cast::<SyncFastInvocation<'_>>() };
                sync_inv.header_view()
            }
        };
        // SAFETY: caller supplied writable `out_info`.
        unsafe { out_info.write(view) };
        Ok(AsgiStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Read the `idx`-th request header pair zero-copy.
///
/// # Safety
/// `rust_invocation` and `out_pair` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_invocation_header_at(
    rust_invocation: *mut c_void,
    idx: usize,
    out_pair: *mut AsgiHeaderPair,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || out_pair.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let pair = match unsafe { AsgiInvocation::read_tag(rust_invocation) } {
            InvocationTag::Live => {
                let inv = unsafe { &*rust_invocation.cast::<AsgiInvocation>() };
                inv.scope.header_at(idx)
            }
            InvocationTag::SyncFast => {
                let sync_inv = unsafe { &*rust_invocation.cast::<SyncFastInvocation<'_>>() };
                sync_inv.header_at(idx)
            }
        };
        pair.map_or_else(
            || Ok(AsgiStatus::Invalid.as_i32()),
            |pair| {
                // SAFETY: caller supplied writable `out_pair`.
                unsafe { out_pair.write(pair) };
                Ok(AsgiStatus::Ok.as_i32())
            },
        )
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Look up a projected `AsgiExtensionHook` entry by `extension_id`.
///
/// # Safety
/// `rust_invocation` and `out_entry` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_invocation_extension_find(
    rust_invocation: *mut c_void,
    extension_id: u64,
    out_entry: *mut AsgiExtensionEntry,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || out_entry.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let entry = match unsafe { AsgiInvocation::read_tag(rust_invocation) } {
            InvocationTag::Live => {
                let inv = unsafe { &*rust_invocation.cast::<AsgiInvocation>() };
                inv.scope.extension_find(extension_id)
            }
            InvocationTag::SyncFast => {
                let sync_inv = unsafe { &*rust_invocation.cast::<SyncFastInvocation<'_>>() };
                sync_inv.extension_find(extension_id)
            }
        };
        entry.map_or_else(
            || Ok(AsgiStatus::Invalid.as_i32()),
            |entry| {
                // SAFETY: caller supplied writable `out_entry`.
                unsafe { out_entry.write(entry) };
                Ok(AsgiStatus::Ok.as_i32())
            },
        )
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Query whether response head / accept / startup has already been committed (`1` = yes, `0` = no).
///
/// # Safety
/// `rust_invocation` must be null or a live `&AsgiInvocation` / `&SyncFastInvocation`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_invocation_is_committed(rust_invocation: *mut c_void) -> i32 {
    let Some(val) = catch_ffi(|| {
        if rust_invocation.is_null() {
            return Ok(0);
        }
        let committed = match unsafe { AsgiInvocation::read_tag(rust_invocation) } {
            InvocationTag::Live => {
                let inv = unsafe { &*rust_invocation.cast::<AsgiInvocation>() };
                inv.is_committed()
            }
            InvocationTag::SyncFast => false,
        };
        Ok(i32::from(committed))
    }) else {
        return 0;
    };
    val
}

// ---------------------------------------------------------------------------
// 8. ASGI receive/send & zero-copy fast-path operations
// ---------------------------------------------------------------------------

/// Non-blocking pull of the next ASGI event.
///
/// # Safety
/// `rust_invocation` and `out_event` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_try_receive(
    rust_invocation: *mut c_void,
    out_event: *mut AsgiReceiveEvent,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || out_event.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let mut event = AsgiReceiveEvent::default();
        let status = inv.try_receive(&mut event);
        if status == AsgiStatus::Ok {
            // SAFETY: caller supplied writable `out_event`.
            unsafe { out_event.write(event) };
        }
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Send `http.response.start`.
///
/// # Safety
/// `rust_invocation` must be valid; `headers` must be valid for `header_count` entries when > 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_http_start(
    rust_invocation: *mut c_void,
    status: u16,
    headers: *const AsgiHeaderPair,
    header_count: usize,
    has_trailers: u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let st = match &inv.body {
            InvocationBody::Http(h) => unsafe {
                h.send_http_start(status, headers, header_count, has_trailers != 0)
            },
            InvocationBody::WebSocket(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Send an HTTP body chunk owned by Mojo (`AsgiPayloadSegment` -> `Bytes::from_owner`).
/// On `ASGI_PENDING`, ownership of `bytes` is NOT taken — Mojo keeps it and retries on wakeup.
///
/// # Safety
/// `rust_invocation` must be valid; `bytes` must contain a valid Mojo release callback.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_http_body_owned(
    rust_invocation: *mut c_void,
    bytes: *const AsgiMojoOwnedBytes,
    more_body: u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || bytes.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let raw_bytes = unsafe { *bytes };
        let st = match &inv.body {
            InvocationBody::Http(h) => h.send_http_body_owned(raw_bytes, more_body != 0),
            InvocationBody::WebSocket(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Send a `'static` HTTP body chunk zero-copy (`Bytes::from_static`).
///
/// # Safety
/// `rust_invocation` must be valid; `static_bytes` must reference `'static` immutable memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_http_body_static(
    rust_invocation: *mut c_void,
    static_bytes: *const AsgiSlice,
    more_body: u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || static_bytes.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let slice = unsafe { *static_bytes };
        let st = match &inv.body {
            InvocationBody::Http(h) => unsafe { h.send_http_body_static(slice, more_body != 0) },
            InvocationBody::WebSocket(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Send a Rust-leased `AsgiForeignBytes` HTTP body chunk zero-copy passthrough (e.g. `/echo`).
/// On `ASGI_PENDING`, ownership of `foreign_bytes` is NOT taken.
///
/// # Safety
/// `rust_invocation` and `foreign_bytes.lease_handle` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_http_body_foreign(
    rust_invocation: *mut c_void,
    foreign_bytes: *const AsgiForeignBytes,
    more_body: u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || foreign_bytes.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let raw_foreign = unsafe { *foreign_bytes };
        let st = match &inv.body {
            InvocationBody::Http(h) => unsafe {
                h.send_http_body_foreign(raw_foreign, more_body != 0)
            },
            InvocationBody::WebSocket(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Send HTTP trailers after body completion when `has_trailers == 1`.
///
/// # Safety
/// `rust_invocation` must be valid; `headers` valid for `header_count` entries when > 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_http_trailers(
    rust_invocation: *mut c_void,
    headers: *const AsgiHeaderPair,
    header_count: usize,
    more_trailers: u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let st = match &inv.body {
            InvocationBody::Http(h) => unsafe {
                h.send_http_trailers(headers, header_count, more_trailers != 0)
            },
            InvocationBody::WebSocket(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Atomic single-shot fast-path committing status + headers + owned Mojo body in 1 FFI call.
///
/// # Safety
/// `rust_invocation`, `headers` (when `header_count > 0`), and `bytes` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_http_complete_owned(
    rust_invocation: *mut c_void,
    status: u16,
    headers: *const AsgiHeaderPair,
    header_count: usize,
    bytes: *const AsgiMojoOwnedBytes,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || bytes.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let raw_bytes = unsafe { *bytes };
        let st = match &inv.body {
            InvocationBody::Http(h) => unsafe {
                h.send_http_complete_owned(status, headers, header_count, raw_bytes)
            },
            InvocationBody::WebSocket(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Atomic single-shot fast-path committing status + headers + static body in 1 FFI call.
///
/// # Safety
/// `rust_invocation`, `headers` (when `header_count > 0`), and `'static` `static_bytes` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_http_complete_static(
    rust_invocation: *mut c_void,
    status: u16,
    headers: *const AsgiHeaderPair,
    header_count: usize,
    static_bytes: *const AsgiSlice,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || static_bytes.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let slice = unsafe { *static_bytes };
        let st = match &inv.body {
            InvocationBody::Http(h) => unsafe {
                h.send_http_complete_static(status, headers, header_count, slice)
            },
            InvocationBody::WebSocket(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Accept a WebSocket upgrade with optional subprotocol and extra headers.
///
/// # Safety
/// `rust_invocation`, `subprotocol`, and `headers` (when `header_count > 0`) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_ws_accept(
    rust_invocation: *mut c_void,
    subprotocol: *const AsgiSlice,
    headers: *const AsgiHeaderPair,
    header_count: usize,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let sub_slice = if subprotocol.is_null() {
            AsgiSlice::empty()
        } else {
            // SAFETY: caller supplied non-null `subprotocol`.
            unsafe { *subprotocol }
        };
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let st = match &inv.body {
            InvocationBody::WebSocket(ws) => unsafe {
                ws.send_ws_accept(sub_slice, headers, header_count)
            },
            InvocationBody::Http(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Send a WebSocket text or binary frame from Mojo-owned bytes.
///
/// # Safety
/// `rust_invocation` and `bytes` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_ws_frame_owned(
    rust_invocation: *mut c_void,
    is_text: u8,
    bytes: *const AsgiMojoOwnedBytes,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || bytes.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let raw_bytes = unsafe { *bytes };
        let st = match &inv.body {
            InvocationBody::WebSocket(ws) => ws.send_ws_frame_owned(is_text != 0, raw_bytes),
            InvocationBody::Http(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Send a WebSocket text or binary frame from `'static` bytes.
///
/// # Safety
/// `rust_invocation` and `'static` `static_bytes` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_ws_frame_static(
    rust_invocation: *mut c_void,
    is_text: u8,
    static_bytes: *const AsgiSlice,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || static_bytes.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let slice = unsafe { *static_bytes };
        let st = match &inv.body {
            InvocationBody::WebSocket(ws) => unsafe {
                ws.send_ws_frame_static(is_text != 0, slice)
            },
            InvocationBody::Http(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Send a WebSocket text or binary frame from a Rust-leased `AsgiForeignBytes` passthrough.
///
/// # Safety
/// `rust_invocation` and `foreign_bytes` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_ws_frame_foreign(
    rust_invocation: *mut c_void,
    is_text: u8,
    foreign_bytes: *const AsgiForeignBytes,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || foreign_bytes.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let raw_foreign = unsafe { *foreign_bytes };
        let st = match &inv.body {
            InvocationBody::WebSocket(ws) => unsafe {
                ws.send_ws_frame_foreign(is_text != 0, raw_foreign)
            },
            InvocationBody::Http(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Close (or deny before accept) a WebSocket session.
///
/// # Safety
/// `rust_invocation` and `reason` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_ws_close(
    rust_invocation: *mut c_void,
    code: u16,
    reason: *const AsgiSlice,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let reason_slice = if reason.is_null() {
            AsgiSlice::empty()
        } else {
            // SAFETY: caller supplied non-null `reason`.
            unsafe { *reason }
        };
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let st = match &inv.body {
            InvocationBody::WebSocket(ws) => ws.send_ws_close(code, reason_slice),
            InvocationBody::Http(_) | InvocationBody::Lifespan(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Send a Lifespan reply (`startup.complete`, `startup.failed`, `shutdown.complete`, `shutdown.failed`).
///
/// # Safety
/// `rust_invocation` and `message` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_lifespan(
    rust_invocation: *mut c_void,
    event_kind: u8,
    message: *const AsgiSlice,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let msg_slice = if message.is_null() {
            AsgiSlice::empty()
        } else {
            // SAFETY: caller supplied non-null `message`.
            unsafe { *message }
        };
        let Some(inv) = (unsafe { as_live_invocation(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let st = match &inv.body {
            InvocationBody::Lifespan(ls) => ls.send_lifespan(event_kind, msg_slice),
            InvocationBody::Http(_) | InvocationBody::WebSocket(_) => AsgiStatus::Protocol,
        };
        Ok(st.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Release a leased `AsgiForeignBytes` handle back to the consumer's `asgi.bridge` partition.
///
/// # Safety
/// `lease_handle` must be null or a unique live handle returned by `asgi_bridge_try_receive`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_foreign_bytes_release(lease_handle: *mut c_void) {
    let _ = catch_ffi(|| {
        // SAFETY: caller releases sole remaining handle.
        unsafe { release_foreign_bytes(lease_handle) };
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 9. Typed Reversible Routing (effect_server::Route / Router)
// ---------------------------------------------------------------------------

/// Create a new empty typed reversible route table (`AsgiRouteTable`).
#[unsafe(no_mangle)]
pub extern "C" fn asgi_route_table_new(enable_asgi_fallback: u8) -> *mut AsgiRouteTable {
    let Some(ptr) = catch_ffi(|| {
        Ok(Box::into_raw(Box::new(AsgiRouteTable::new(
            enable_asgi_fallback != 0,
        ))))
    }) else {
        return core::ptr::null_mut();
    };
    ptr
}

/// Compile and append one `CAsgiRouteSpec` backed by a real `effect_server::Route`.
///
/// # Safety
/// `table` and `spec` (plus all inner segment/method slices) must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_route_table_add(
    table: *mut AsgiRouteTable,
    spec: *const CAsgiRouteSpec,
) -> i32 {
    catch_ffi(|| {
        if table.is_null() || spec.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        // SAFETY: caller holds exclusive mutable access to `table` and readable `spec`.
        let status = match unsafe { (*table).add_spec(&*spec) } {
            Ok(()) => AsgiStatus::Ok,
            Err(st) => st,
        };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Return the number of compiled routes in `table` (or `0` if null).
///
/// # Safety
/// `table` must be null or a live `AsgiRouteTable` pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_route_table_count(table: *const AsgiRouteTable) -> usize {
    catch_ffi(|| {
        if table.is_null() {
            return Ok(0);
        }
        // SAFETY: caller guarantees `table` is live while non-null.
        Ok(unsafe { (*table).len() })
    })
    .unwrap_or(0)
}

/// Destroy an `AsgiRouteTable`.
///
/// # Safety
/// `table` must be null or a unique pointer returned by `asgi_route_table_new`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_route_table_destroy(table: *mut AsgiRouteTable) {
    let _ = catch_ffi(|| {
        if !table.is_null() {
            // SAFETY: caller transfers sole ownership.
            drop(unsafe { Box::from_raw(table) });
        }
        Ok(())
    });
}

/// Attach a snapshot of `table` to `list` so `asgi_host_start` mounts all routes on
/// `effect_server::Router`. Passing a null `table` clears any attached table.
///
/// # Safety
/// `list` must be a valid mutable `AsgiExtensionList` pointer; `table` must be null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_extensions_set_route_table(
    list: *mut AsgiExtensionList,
    table: *const AsgiRouteTable,
) -> i32 {
    catch_ffi(|| {
        if list.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        if table.is_null() {
            // SAFETY: caller holds exclusive mutable access to `list` before `asgi_host_start`.
            unsafe { (*list).clear_route_table() };
        } else {
            // SAFETY: caller guarantees `table` is live while non-null and holds exclusive
            // mutable access to `list` before `asgi_host_start`.
            let cloned = Arc::new(unsafe { (*table).clone() });
            unsafe { (*list).set_route_table(cloned) };
        }
        Ok(AsgiStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Build a reverse URL path for `route_id` via `effect_server::Route::path` (RFC 3986 escaping).
///
/// Always writes exact required byte length to `*out_len`; returns `ASGI_MEMORY_TOO_LARGE` when
/// `out_ptr` is null or `out_cap < needed` (2-phase exact regional sizing).
///
/// # Safety
/// `table`, `params_ptr` (when `params_len > 0`), `out_ptr` (when `out_cap > 0`), and `out_len`
/// must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_route_build_path(
    table: *const AsgiRouteTable,
    route_id: u32,
    params_ptr: *const CAsgiParamPair,
    params_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if table.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let params = match unsafe { decode_param_pairs(params_ptr, params_len) } {
            Ok(p) => p,
            Err(st) => return Ok(st.as_i32()),
        };
        // SAFETY: caller guarantees `table` is live for this synchronous call.
        let path = match unsafe { (*table).build_path(route_id, &params) } {
            Ok(p) => p,
            Err(st) => return Ok(st.as_i32()),
        };
        let status = unsafe { write_bytes_to_out_buf(path.as_bytes(), out_ptr, out_cap, out_len) };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Read a named percent-decoded path capture from `rust_invocation` via `effect_server::path_capture`.
///
/// # Safety
/// `rust_invocation`, `name`, `out_ptr` (when `out_cap > 0`), and `out_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_invocation_path_capture(
    rust_invocation: *mut c_void,
    name: *const AsgiSlice,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || name.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(request) = (unsafe { as_invocation_request(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        // SAFETY: caller supplied readable `AsgiSlice`.
        let Some(name_b) = (unsafe { (*name).as_bytes() }) else {
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        let Ok(name_str) = core::str::from_utf8(name_b) else {
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        let status =
            unsafe { copy_path_capture_to_buffer(request, name_str, out_ptr, out_cap, out_len) };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

// ---------------------------------------------------------------------------
// 10. Structured Form, Field & Streaming Multipart
// ---------------------------------------------------------------------------

/// Compute exact prepared text-form regional storage bytes via `FormPolicy::prepared_storage_bytes`.
///
/// # Safety
/// `policy` and `out_bytes` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_form_prepared_storage_bytes(
    policy: *const CAsgiFormPolicy,
    out_bytes: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if policy.is_null() || out_bytes.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        // SAFETY: validated non-null pointers.
        match compute_form_prepared_storage_bytes(unsafe { &*policy }) {
            Ok(bytes) => {
                unsafe { out_bytes.write(bytes) };
                Ok(AsgiStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Pure URL-encoded form/query decoder delegating directly to `effect_server::decode_url_encoded_pairs`.
///
/// # Safety
/// `encoded`, `out_ptr` (when `out_cap > 0`), `out_len`, and `out_detail` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_decode_url_encoded(
    encoded: *const AsgiSlice,
    reject_raw_semicolons: u8,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if encoded.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let status = unsafe {
            decode_url_encoded_to_buf(
                *encoded,
                reject_raw_semicolons != 0,
                out_ptr,
                out_cap,
                out_len,
                out_detail,
            )
        };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Extract a strict typed `Field` from Query, Header, or Cookie on `rust_invocation`.
///
/// # Safety
/// `rust_invocation`, `name`, and writable output pointers must be valid.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn asgi_bridge_extract_field(
    rust_invocation: *mut c_void,
    source_code: u8,
    cardinality_code: u8,
    name: *const AsgiSlice,
    max_count: usize,
    max_len: usize,
    text_unit_code: u8,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_present: *mut u8,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || name.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(request) = (unsafe { as_invocation_request(rust_invocation) }) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let status = unsafe {
            extract_request_field(
                request,
                source_code,
                cardinality_code,
                *name,
                max_count,
                max_len,
                text_unit_code,
                out_ptr,
                out_cap,
                out_len,
                out_present,
                out_detail,
            )
        };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Non-blocking structured URL-encoded form read delegating to
/// `Request::read_byte_form[_rejecting_raw_semicolons]` inside a scoped child `Effect` task.
///
/// # Safety
/// `rust_invocation`, `policy`, `out_ptr` (when `out_cap > 0`), `out_len`, and `out_detail` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_read_form(
    rust_invocation: *mut c_void,
    policy: *const CAsgiFormPolicy,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || policy.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(http) = (unsafe { as_live_http(rust_invocation) }) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let status =
            unsafe { poll_read_form(http, &*policy, out_ptr, out_cap, out_len, out_detail) };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Non-blocking accounted multipart field collector delegating directly to
/// `Request::read_accounted_multipart_into` inside a scoped child `Effect` task.
///
/// # Safety
/// `rust_invocation`, `policy`, `out_ptr` (when `out_cap > 0`), `out_len`, and `out_detail` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_read_accounted_multipart_fields(
    rust_invocation: *mut c_void,
    policy: *const CAsgiAccountedMultipartPolicy,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || policy.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(http) = (unsafe { as_live_http(rust_invocation) }) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let status = unsafe {
            poll_read_accounted_multipart_fields(
                http, &*policy, out_ptr, out_cap, out_len, out_detail,
            )
        };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Open a streaming multipart reader backed by a scoped child `Effect` task running untouched
/// `Request::with_multipart` with 1-slot backpressure channels. Allocated in `REGION_BRIDGE`.
///
/// # Safety
/// `rust_invocation`, `policy`, and optional `out_status`/`out_detail` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_multipart_open(
    rust_invocation: *mut c_void,
    policy: *const CAsgiMultipartPolicy,
    out_status: *mut i32,
    out_detail: *mut u8,
) -> *mut MultipartStreamHandle {
    let write_status = |st: AsgiStatus, det: u8| {
        if !out_status.is_null() {
            unsafe { out_status.write(st.as_i32()) };
        }
        unsafe { write_detail(out_detail, det) };
    };
    catch_ffi(|| {
        if rust_invocation.is_null() || policy.is_null() {
            write_status(AsgiStatus::Invalid, ASGI_INPUT_ERR_INVALID);
            return Ok(core::ptr::null_mut());
        }
        let Some(http) = (unsafe { as_live_http(rust_invocation) }) else {
            write_status(AsgiStatus::Protocol, ASGI_INPUT_ERR_INVALID);
            return Ok(core::ptr::null_mut());
        };
        match MultipartStreamHandle::open_raw(http, unsafe { &*policy }) {
            Ok(ptr) => {
                write_status(AsgiStatus::Ok, ASGI_INPUT_ERR_NONE);
                Ok(ptr)
            }
            Err((st, det)) => {
                write_status(st, det);
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        write_status(AsgiStatus::Defect, ASGI_INPUT_ERR_INVALID);
        core::ptr::null_mut()
    })
}

/// Poll until the streaming multipart reader validates headers/boundary and claims the body.
///
/// # Safety
/// `reader` must be a live handle returned by `asgi_bridge_multipart_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_multipart_poll_open(
    reader: *mut MultipartStreamHandle,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
        let Some(handle) = (unsafe { regional_as_mut::<MultipartStreamHandle>(reader.cast()) })
        else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        match handle.poll_open() {
            Ok(st) => Ok(st.as_i32()),
            Err((st, det)) => {
                unsafe { write_detail(out_detail, det) };
                Ok(st.as_i32())
            }
        }
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Non-blocking advance to the next multipart part (draining any unread tail of the active part).
///
/// # Safety
/// `reader`, `out_has_part`, and `out_info` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_multipart_next_part(
    reader: *mut MultipartStreamHandle,
    out_has_part: *mut u8,
    out_info: *mut CAsgiMultipartPartInfo,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
        if out_has_part.is_null() || out_info.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(handle) = (unsafe { regional_as_mut::<MultipartStreamHandle>(reader.cast()) })
        else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        match handle.poll_next_part() {
            Ok(None) => Ok(AsgiStatus::Pending.as_i32()),
            Ok(Some(None)) => {
                unsafe {
                    out_has_part.write(0);
                    out_info.write(CAsgiMultipartPartInfo::empty());
                }
                Ok(AsgiStatus::Ok.as_i32())
            }
            Ok(Some(Some(info))) => {
                unsafe {
                    out_has_part.write(1);
                    out_info.write(info);
                }
                Ok(AsgiStatus::Ok.as_i32())
            }
            Err((st, det)) => {
                unsafe { write_detail(out_detail, det) };
                Ok(st.as_i32())
            }
        }
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Non-blocking read of the next zero-copy chunk from the active multipart part.
///
/// # Safety
/// `reader`, `out_has_chunk`, and `out_chunk` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_multipart_read_chunk(
    reader: *mut MultipartStreamHandle,
    out_has_chunk: *mut u8,
    out_chunk: *mut AsgiForeignBytes,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
        if out_has_chunk.is_null() || out_chunk.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(handle) = (unsafe { regional_as_mut::<MultipartStreamHandle>(reader.cast()) })
        else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        match handle.poll_read_chunk() {
            Ok(None) => Ok(AsgiStatus::Pending.as_i32()),
            Ok(Some(None)) => {
                unsafe {
                    out_has_chunk.write(0);
                    out_chunk.write(AsgiForeignBytes::empty());
                }
                Ok(AsgiStatus::Ok.as_i32())
            }
            Ok(Some(Some(foreign))) => {
                unsafe {
                    out_has_chunk.write(1);
                    out_chunk.write(foreign);
                }
                Ok(AsgiStatus::Ok.as_i32())
            }
            Err((st, det)) => {
                unsafe { write_detail(out_detail, det) };
                Ok(st.as_i32())
            }
        }
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Non-blocking drain of any remaining unread bytes in the active multipart part.
///
/// # Safety
/// `reader` must be a live handle returned by `asgi_bridge_multipart_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_multipart_finish_part(
    reader: *mut MultipartStreamHandle,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
        let Some(handle) = (unsafe { regional_as_mut::<MultipartStreamHandle>(reader.cast()) })
        else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        };
        match handle.poll_finish_part() {
            Ok(st) => Ok(st.as_i32()),
            Err((st, det)) => {
                unsafe { write_detail(out_detail, det) };
                Ok(st.as_i32())
            }
        }
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Close and reclaim a regional `MultipartStreamHandle` back to `REGION_BRIDGE`.
///
/// # Safety
/// `reader` must be null or a unique handle returned by `asgi_bridge_multipart_open`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_multipart_close(reader: *mut MultipartStreamHandle) {
    let _ = catch_ffi(|| {
        if !reader.is_null() {
            // SAFETY: caller transfers sole ownership of the regional handle.
            drop(unsafe { regional_from_raw::<MultipartStreamHandle>(reader.cast()) });
        }
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 11. Validators, Negotiation, Cookies, RFC 9457 Problems, File Range & SSE
// ---------------------------------------------------------------------------

/// Evaluate RFC 9110 conditional validators on `rust_invocation` via `ResourceValidators::{evaluate, write}`.
///
/// # Safety
/// `rust_invocation`, `validators`, `out_outcome`, and writable buffers must be valid.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn asgi_bridge_evaluate_validators(
    rust_invocation: *mut c_void,
    validators: *const CAsgiValidators,
    out_outcome: *mut u8,
    out_etag_ptr: *mut u8,
    out_etag_cap: usize,
    out_etag_len: *mut usize,
    out_last_mod_ptr: *mut u8,
    out_last_mod_cap: usize,
    out_last_mod_len: *mut usize,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || validators.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(request) = (unsafe { as_invocation_request(rust_invocation) }) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let status = unsafe {
            evaluate_validators_on_request(
                request,
                &*validators,
                out_outcome,
                out_etag_ptr,
                out_etag_cap,
                out_etag_len,
                out_last_mod_ptr,
                out_last_mod_cap,
                out_last_mod_len,
                out_detail,
            )
        };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Evaluate RFC 9110 conditional validators against raw method and header arrays (no socket).
///
/// # Safety
/// `method`, `headers` (when `header_count > 0`), `validators`, and output pointers must be valid.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn asgi_bridge_evaluate_validators_raw(
    method: *const AsgiSlice,
    headers: *const AsgiHeaderPair,
    header_count: usize,
    validators: *const CAsgiValidators,
    out_outcome: *mut u8,
    out_etag_ptr: *mut u8,
    out_etag_cap: usize,
    out_etag_len: *mut usize,
    out_last_mod_ptr: *mut u8,
    out_last_mod_cap: usize,
    out_last_mod_len: *mut usize,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if method.is_null() || validators.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let status = unsafe {
            evaluate_validators_raw(
                *method,
                headers,
                header_count,
                &*validators,
                out_outcome,
                out_etag_ptr,
                out_etag_cap,
                out_etag_len,
                out_last_mod_ptr,
                out_last_mod_cap,
                out_last_mod_len,
                out_detail,
            )
        };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Negotiate `Accept` / `Accept-Language` on `rust_invocation` via `select_representation_from_headers`.
///
/// # Safety
/// `rust_invocation`, `offers` (`offers_len > 0`), `out_matched`, and `out_selected_idx` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_negotiate_accept(
    rust_invocation: *mut c_void,
    offers: *const CAsgiMediaOffer,
    offers_len: usize,
    out_matched: *mut u8,
    out_selected_idx: *mut usize,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(request) = (unsafe { as_invocation_request(rust_invocation) }) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let status = unsafe {
            negotiate_accept_on_headers(
                request.headers(),
                offers,
                offers_len,
                out_matched,
                out_selected_idx,
                out_detail,
            )
        };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Negotiate `Accept` / `Accept-Language` against raw header pairs (Tier-1 unit testing).
///
/// # Safety
/// `headers` (when `header_count > 0`), `offers` (`offers_len > 0`), and output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_negotiate_accept_headers(
    headers: *const AsgiHeaderPair,
    header_count: usize,
    offers: *const CAsgiMediaOffer,
    offers_len: usize,
    out_matched: *mut u8,
    out_selected_idx: *mut usize,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        let status = unsafe {
            negotiate_accept_raw(
                headers,
                header_count,
                offers,
                offers_len,
                out_matched,
                out_selected_idx,
                out_detail,
            )
        };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Validate a concrete MIME media type and parameters via `effect_server::media_parts`.
///
/// # Safety
/// `media` must be a valid non-null `AsgiSlice` pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_validate_media_type(
    media: *const AsgiSlice,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if media.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let status = unsafe { validate_media_type_slice(*media, out_detail) };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Format a validated `Set-Cookie` header value via `ReplyCookie::{new, deletion}`.
///
/// # Safety
/// `spec`, `out_ptr` (when `out_cap > 0`), and `out_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_format_cookie(
    spec: *const CAsgiCookieSpec,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if spec.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let status = unsafe { format_cookie_to_buf(&*spec, out_ptr, out_cap, out_len) };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Render an RFC 9457 JSON problem payload via `ProblemStatus::new` + `HttpProblem::write_json`.
///
/// # Safety
/// `spec`, `out_ptr` (when `out_cap > 0`), and `out_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_render_problem(
    spec: *const CAsgiProblemSpec,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if spec.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let status = unsafe { render_problem_to_buf(&*spec, out_ptr, out_cap, out_len) };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Render an RFC 9457 validation problem JSON payload via `ValidationProblem::write_json`.
///
/// # Safety
/// `spec`, `out_ptr` (when `out_cap > 0`), and `out_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_render_validation_problem(
    spec: *const CAsgiValidationProblemSpec,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if spec.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let status = unsafe { render_validation_problem_to_buf(&*spec, out_ptr, out_cap, out_len) };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Serve a file with RFC 9110 `Range` / `If-Range` / `206` / `416` / `HEAD` suppression /
/// optional `ResourceValidators` directly via untouched `effect_server::Reply::file_path`.
///
/// # Safety
/// `rust_invocation` and `spec` (plus inner slices/arrays/validators) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_file_range(
    rust_invocation: *mut c_void,
    spec: *const CAsgiFileRangeSpec,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || spec.is_null() {
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(http) = (unsafe { as_live_http(rust_invocation) }) else {
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let status = unsafe { send_file_range_on_http(http, &*spec) };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Read and validate `Last-Event-ID` on `rust_invocation` via `effect_server::sse_cursor`.
///
/// # Safety
/// `rust_invocation`, `policy`, and writable output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_sse_cursor(
    rust_invocation: *mut c_void,
    policy: *const CAsgiSsePolicy,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_present: *mut u8,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || policy.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(request) = (unsafe { as_invocation_request(rust_invocation) }) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let status = unsafe {
            read_sse_cursor_to_buf(
                request,
                &*policy,
                out_ptr,
                out_cap,
                out_len,
                out_present,
                out_detail,
            )
        };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Encode an SSE record directly into caller's regional buffer via `SseRecord::{prepared_len, prepared_encode}`.
///
/// # Safety
/// `record`, `policy`, `out_ptr` (when `out_cap > 0`), `out_len`, and `out_detail` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_encode_sse_record(
    record: *const CAsgiSseRecord,
    policy: *const CAsgiSsePolicy,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if record.is_null() || policy.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let status = unsafe {
            encode_sse_record_to_buf(&*record, &*policy, out_ptr, out_cap, out_len, out_detail)
        };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}

/// Encode and send one SSE event over a streaming HTTP response via `SseRecord::{prepared_len, prepared_encode}`
/// into consumer's `REGION_BODIES` / `PreparedNativeBytesPool`.
///
/// # Safety
/// `rust_invocation`, `record`, `policy`, and optional `out_detail` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_bridge_send_http_sse(
    rust_invocation: *mut c_void,
    record: *const CAsgiSseRecord,
    policy: *const CAsgiSsePolicy,
    more_body: u8,
    out_detail: *mut u8,
) -> i32 {
    catch_ffi(|| {
        if rust_invocation.is_null() || record.is_null() || policy.is_null() {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Invalid.as_i32());
        }
        let Some(http) = (unsafe { as_live_http(rust_invocation) }) else {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
            return Ok(AsgiStatus::Protocol.as_i32());
        };
        let status =
            unsafe { send_http_sse_event(http, &*record, &*policy, more_body != 0, out_detail) };
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| AsgiStatus::Defect.as_i32())
}
