//! Rust C-ABI bridge for `mpkgs/effect_server_web` wrapping untouched
//! `crates/effect_server_web`.
//!
//! - ZERO `#[global_allocator]` (`crate-type = ["rlib", "staticlib"]`).
//! - ZERO library-chosen default memory budgets, magic numbers, or silent clamps: every byte
//!   comes from consumer's dedicated `Region[WebSegment]` validated against `effect_web_query_demand`.
//! - Routes `tower_http` zstd compression through pinned `zstd = "=0.14.3"` (`with-rust-allocator`).
//! - Exposes clean `pub` Rust helpers for single-staticlib bundling.

#![allow(clippy::significant_drop_tightening, clippy::missing_const_for_fn)]

// Guarantee pinned `zstd = "=0.14.3"` (`with-rust-allocator`) is retained in every artifact.
use zstd as _;

#[cfg(feature = "otel")]
use effect_otel_bridge as _;
#[cfg(feature = "identity")]
use effect_server_identity_bridge as _;

/// C-ABI structs, status codes, flags, and FNV-1a extension identifiers.
pub mod abi;
/// Optional SQL database readiness and sync observation over regional `RunFrames`.
#[cfg(feature = "sqlx-turso")]
pub mod database;
/// Exact checked minimum byte floor calculator for `Region[WebSegment]`.
pub mod demand;
pub mod diagnostics;
/// Native Web ASGI extension hook wiring `crates/effect_server_web` security stages.
pub mod hook;
/// Dedicated 2-partition `Region[WebSegment]` layout and telemetry snapshotting.
pub mod memory;
/// Isolated loopback Prometheus management host backed by `Region[WebSegment]`.
#[cfg(feature = "prometheus")]
pub mod prometheus_host;

use crate::abi::{
    WebBoundAddr, WebCapacities, WebCspDirective, WebDemand, WebMemoryReport,
    WebProcessDiagnostics, WebPrometheusConfig, WebSecurityConfig, WebSegmentBudget,
    WebSqlSyncObservation, WebStatus,
};
use crate::demand::{compute_web_demand, validate_web_budget};
use crate::diagnostics::DiagExecutionStorage;
use crate::hook::{ParsedWebSecurityConfig, WebAsgiHook, parse_csp_directives};
use crate::memory::{REGION_WEB_HOST_EXT, prepare_web_segment, snapshot_web_memory};
use asgi_server::extension_hooks::AsgiExtensionList;
use effect::memory::{MemoryError, PreparedMemory};
use mojo_effect_bridge::abi::{MojoAllocatorVTable, MojoSlice};
use mojo_effect_bridge::allocator::{
    VTableDropGuard, regional_as_ref, regional_from_raw, regional_into_raw,
};
use mojo_effect_bridge::tokio_runtime::SharedTokioHandle;
use native_interop::catch_ffi;
use std::ffi::c_void;
use std::sync::Arc;

#[cfg(feature = "sqlx-turso")]
use crate::database::SqlProbeStorage;
#[cfg(feature = "prometheus")]
use crate::prometheus_host::{PromHostConfig, WebPrometheusHost};

struct BridgeSymbolKeep(
    #[expect(
        dead_code,
        reason = "retains mojo_effect_bridge C symbols in standalone staticlib"
    )]
    *const (),
);
// SAFETY: Function pointers are immutable process-lifetime code addresses.
unsafe impl Sync for BridgeSymbolKeep {}

/// Retain `mojo_effect_bridge` C-ABI symbols when built as a standalone `staticlib`.
#[used]
static KEEP_SHARED_BRIDGE_SYMBOLS: [BridgeSymbolKeep; 4] = [
    BridgeSymbolKeep(mojo_effect_bridge::mojo_bridge_tokio_create as *const ()),
    BridgeSymbolKeep(mojo_effect_bridge::mojo_bridge_tokio_shared_handle as *const ()),
    BridgeSymbolKeep(mojo_effect_bridge::mojo_bridge_shared_tokio_destroy as *const ()),
    BridgeSymbolKeep(mojo_effect_bridge::mojo_bridge_tokio_destroy as *const ()),
];

/// Regional Web runtime handle owning the consumer's dedicated 2-partition `Region[WebSegment]`
/// along with consumer-budgeted regional `RunFrames` for process diagnostics and SQL probes.
pub struct WebRuntimeHandle {
    capacities: WebCapacities,
    diagnostics: Option<DiagExecutionStorage>,
    #[cfg(feature = "sqlx-turso")]
    sql_probes: Option<SqlProbeStorage>,
    // Declared last so every pool referencing it drops before `memory`.
    memory: Arc<PreparedMemory<'static>>,
}

impl WebRuntimeHandle {
    /// Prepare the dedicated 2-partition `Region[WebSegment]` validated against `compute_web_demand`.
    ///
    /// # Errors
    /// Returns `WebStatus` if `capacities` or `budget` fail validation or consumer allocation fails.
    pub fn create(
        vtable: MojoAllocatorVTable,
        capacities: WebCapacities,
        budget: WebSegmentBudget,
    ) -> Result<Self, WebStatus> {
        let vtable_guard = VTableDropGuard::new(vtable);
        let demand = compute_web_demand(&capacities).map_err(WebStatus::from_memory)?;
        validate_web_budget(&budget, &demand).map_err(WebStatus::from_memory)?;
        let memory =
            prepare_web_segment(vtable_guard.disarm(), &budget).map_err(WebStatus::from_memory)?;
        let diagnostics = if capacities.diagnostics_concurrency > 0 {
            let conc = usize::try_from(capacities.diagnostics_concurrency)
                .map_err(|_| WebStatus::MemoryTooLarge)?;
            Some(DiagExecutionStorage::prepare(&memory, conc).map_err(WebStatus::from_memory)?)
        } else {
            None
        };
        #[cfg(feature = "sqlx-turso")]
        let sql_probes = if capacities.sql_probe_concurrency > 0 {
            let conc = usize::try_from(capacities.sql_probe_concurrency)
                .map_err(|_| WebStatus::MemoryTooLarge)?;
            Some(SqlProbeStorage::prepare(&memory, conc).map_err(WebStatus::from_memory)?)
        } else {
            None
        };
        Ok(Self {
            capacities,
            diagnostics,
            #[cfg(feature = "sqlx-turso")]
            sql_probes,
            memory: Arc::new(memory),
        })
    }

    /// Return the consumer-supplied capacities bound to this runtime handle.
    #[must_use]
    pub const fn capacities(&self) -> WebCapacities {
        self.capacities
    }

    /// Borrow the underlying regional `PreparedMemory<'static>` backing `Region[WebSegment]`.
    #[must_use]
    pub const fn memory(&self) -> &Arc<PreparedMemory<'static>> {
        &self.memory
    }

    /// Snapshot per-partition memory telemetry across `web.host_ext` and `web.prometheus_out`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if a partition id cannot be queried.
    pub fn memory_report(&self) -> Result<WebMemoryReport, MemoryError> {
        snapshot_web_memory(&self.memory)
    }

    /// Sample native process CPU time and peak resident bytes on this runtime's regional
    /// diagnostics `RunFrames`.
    ///
    /// # Errors
    /// Returns `WebStatus::MemoryNoSlot` if `diagnostics_concurrency == 0` or slots are exhausted,
    /// `WebStatus::NativeIo` on OS failure, or `WebStatus::Defect` on unexpected Effect exit.
    pub fn sample_process_diagnostics(&self) -> Result<WebProcessDiagnostics, WebStatus> {
        let storage = self.diagnostics.as_ref().ok_or(WebStatus::MemoryNoSlot)?;
        storage.sample()
    }

    #[cfg(feature = "sqlx-turso")]
    pub(crate) fn sql_probe_storage(&self) -> Option<&SqlProbeStorage> {
        self.sql_probes.as_ref()
    }
}

/// Public Rust helper attaching `WebAsgiHook` directly onto an `AsgiExtensionList`.
pub fn install_web_asgi_hook(config: ParsedWebSecurityConfig, list: &mut AsgiExtensionList) {
    list.push(Arc::new(WebAsgiHook::new(config)));
}

/// Public Rust helper attaching `WebAsgiHook` backed by `runtime`'s `Region[WebSegment]`
/// (required when `config.auth_admission` is enabled to provision `PreparedProviderAdmission`).
///
/// # Errors
/// Returns `WebStatus::Configuration` if `config.auth_admission` exceeds `runtime`'s capacities
/// or `WebStatus::Memory*` if `Region[WebSegment]` lacks space.
pub fn install_web_asgi_hook_with_runtime(
    runtime: &WebRuntimeHandle,
    config: ParsedWebSecurityConfig,
    list: &mut AsgiExtensionList,
) -> Result<(), WebStatus> {
    let hook = WebAsgiHook::with_runtime(runtime, config)?;
    list.push(Arc::new(hook));
    Ok(())
}

const unsafe fn write_status(out_status: *mut i32, st: WebStatus) {
    if !out_status.is_null() {
        // SAFETY: caller supplied writable `out_status`.
        unsafe { out_status.write(st.as_i32()) };
    }
}

// ---------------------------------------------------------------------------
// 1. Demand, Regional Runtime & Memory Telemetry
// ---------------------------------------------------------------------------

/// Compute exact checked minimum byte floors for consumer's `Region[WebSegment]`.
///
/// # Safety
/// `capacities` and `out_demand` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_query_demand(
    capacities: *const WebCapacities,
    out_demand: *mut WebDemand,
) -> i32 {
    catch_ffi(|| {
        if capacities.is_null() || out_demand.is_null() {
            return Ok(WebStatus::Invalid.as_i32());
        }
        // SAFETY: validated non-null pointers.
        let cap = unsafe { *capacities };
        match compute_web_demand(&cap) {
            Ok(demand) => {
                // SAFETY: caller supplied writable `out_demand`.
                unsafe { out_demand.write(demand) };
                Ok(WebStatus::Ok.as_i32())
            }
            Err(err) => Ok(WebStatus::from_memory(err).as_i32()),
        }
    })
    .unwrap_or_else(|| WebStatus::Defect.as_i32())
}

/// Create a regional `WebRuntimeHandle` inside consumer's dedicated `Region[WebSegment]`.
///
/// # Safety
/// `vtable`, `capacities`, and `budget` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_runtime_create(
    vtable: *const MojoAllocatorVTable,
    capacities: *const WebCapacities,
    budget: *const WebSegmentBudget,
    out_status: *mut i32,
) -> *mut WebRuntimeHandle {
    catch_ffi(|| {
        if vtable.is_null() {
            // SAFETY: null-checked inside helper.
            unsafe { write_status(out_status, WebStatus::Invalid) };
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: caller transferred vtable ownership; guard ensures `drop_ctx` runs on early error.
        let vtable_guard = VTableDropGuard::new(unsafe { *vtable });
        if capacities.is_null() || budget.is_null() {
            // SAFETY: null-checked inside helper.
            unsafe { write_status(out_status, WebStatus::Invalid) };
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: validated non-null pointers.
        let (cap, bdg) = unsafe { (*capacities, *budget) };
        match WebRuntimeHandle::create(vtable_guard.disarm(), cap, bdg) {
            Ok(handle) => {
                let alloc = match handle.memory().allocator(REGION_WEB_HOST_EXT) {
                    Ok(a) => a,
                    Err(err) => {
                        // SAFETY: null-checked inside helper.
                        unsafe { write_status(out_status, WebStatus::from_memory(err)) };
                        return Ok(core::ptr::null_mut());
                    }
                };
                match regional_into_raw(handle, alloc, REGION_WEB_HOST_EXT) {
                    Ok(raw) => {
                        // SAFETY: null-checked inside helper.
                        unsafe { write_status(out_status, WebStatus::Ok) };
                        Ok(raw.cast::<WebRuntimeHandle>())
                    }
                    Err(err) => {
                        // SAFETY: null-checked inside helper.
                        unsafe { write_status(out_status, WebStatus::from_memory(err)) };
                        Ok(core::ptr::null_mut())
                    }
                }
            }
            Err(st) => {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, st) };
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        // SAFETY: null-checked inside helper.
        unsafe { write_status(out_status, WebStatus::Defect) };
        core::ptr::null_mut()
    })
}

/// Snapshot per-partition memory telemetry across `web.host_ext` and `web.prometheus_out`.
///
/// # Safety
/// `handle` and `out_report` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_memory_report(
    handle: *const WebRuntimeHandle,
    out_report: *mut WebMemoryReport,
) -> i32 {
    catch_ffi(|| {
        if out_report.is_null() {
            return Ok(WebStatus::Invalid.as_i32());
        }
        // SAFETY: validated live regional `WebRuntimeHandle` pointer.
        let Some(rt) = (unsafe { regional_as_ref::<WebRuntimeHandle>(handle.cast()) }) else {
            return Ok(WebStatus::Invalid.as_i32());
        };
        match rt.memory_report() {
            Ok(report) => {
                // SAFETY: caller supplied writable `out_report`.
                unsafe { out_report.write(report) };
                Ok(WebStatus::Ok.as_i32())
            }
            Err(err) => Ok(WebStatus::from_memory(err).as_i32()),
        }
    })
    .unwrap_or_else(|| WebStatus::Defect.as_i32())
}

/// Destroy a `WebRuntimeHandle`, reclaiming 100% of its `Region[WebSegment]` backing.
///
/// # Safety
/// `handle` must be null or a unique pointer returned by `effect_web_runtime_create`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_runtime_destroy(handle: *mut WebRuntimeHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `WebRuntimeHandle`.
        drop(unsafe { regional_from_raw::<WebRuntimeHandle>(handle.cast()) });
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 2. Native Web ASGI Extension Hook Installation
// ---------------------------------------------------------------------------

/// Install `WebAsgiHook` onto a live `AsgiExtensionList` (`AsgiExtensions.raw_handle()`).
///
/// Requires `config.auth_admission.auth_max_in_flight == 0`; when security-stage admission
/// bounding is enabled, use `effect_web_install_asgi_hook_with_runtime` so
/// `PreparedProviderAdmission` is provisioned strictly inside consumer's `Region[WebSegment]`.
///
/// # Safety
/// `extensions_ptr` must be a valid `*mut AsgiExtensionList` and `config` must be valid for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_install_asgi_hook(
    extensions_ptr: *mut c_void,
    config: *const WebSecurityConfig,
) -> i32 {
    catch_ffi(|| {
        if extensions_ptr.is_null() || config.is_null() {
            return Ok(WebStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `config` and its slice pointers are valid during registration.
        let parsed = match unsafe { ParsedWebSecurityConfig::from_abi(&*config) } {
            Ok(p) => p,
            Err(st) => return Ok(st.as_i32()),
        };
        if parsed.auth_admission.is_some() {
            return Ok(WebStatus::Configuration.as_i32());
        }
        // SAFETY: caller passed a live `AsgiExtensionList` from `AsgiExtensions.raw_handle()`.
        let list = unsafe { &mut *extensions_ptr.cast::<AsgiExtensionList>() };
        install_web_asgi_hook(parsed, list);
        Ok(WebStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| WebStatus::Defect.as_i32())
}

/// Install `WebAsgiHook` backed by `runtime`'s `Region[WebSegment]` onto a live `AsgiExtensionList`.
///
/// Provisions `PreparedProviderAdmission` (and optional bounded `PreparedSemaphore` waiter queue)
/// inside `web.host_ext` when `config.auth_admission` is enabled.
///
/// # Safety
/// `runtime` must be a valid live `WebRuntimeHandle`, `extensions_ptr` a valid
/// `*mut AsgiExtensionList`, and `config` (including all referenced slices) valid for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_install_asgi_hook_with_runtime(
    runtime: *const WebRuntimeHandle,
    extensions_ptr: *mut c_void,
    config: *const WebSecurityConfig,
) -> i32 {
    catch_ffi(|| {
        if extensions_ptr.is_null() || config.is_null() {
            return Ok(WebStatus::Invalid.as_i32());
        }
        // SAFETY: validated live regional `WebRuntimeHandle` pointer.
        let Some(rt) = (unsafe { regional_as_ref::<WebRuntimeHandle>(runtime.cast()) }) else {
            return Ok(WebStatus::Invalid.as_i32());
        };
        // SAFETY: caller guarantees `config` and its slice pointers are valid during registration.
        let parsed = match unsafe { ParsedWebSecurityConfig::from_abi(&*config) } {
            Ok(p) => p,
            Err(st) => return Ok(st.as_i32()),
        };
        // SAFETY: caller passed a live `AsgiExtensionList` from `AsgiExtensions.raw_handle()`.
        let list = unsafe { &mut *extensions_ptr.cast::<AsgiExtensionList>() };
        match install_web_asgi_hook_with_runtime(rt, parsed, list) {
            Ok(()) => Ok(WebStatus::Ok.as_i32()),
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| WebStatus::Defect.as_i32())
}

/// Query exact rendered CSP header bytes via untouched `Csp::prepared_header_bytes(nonce_bytes)`
/// for sizing `PreparedEndpointBytePools` response-header buffers (`0` silent clamps).
///
/// # Safety
/// When `directive_count > 0`, `directives` and nested source slices must be readable for this call;
/// `out_bytes` must be a valid writable non-null pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_csp_prepared_header_bytes(
    directives: *const WebCspDirective,
    directive_count: usize,
    nonce_bytes: usize,
    out_bytes: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if out_bytes.is_null() {
            return Ok(WebStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `directives` and nested source slices are valid during this call.
        let csp = match unsafe { parse_csp_directives(directives, directive_count) } {
            Ok(c) => c,
            Err(st) => return Ok(st.as_i32()),
        };
        match csp.prepared_header_bytes(nonce_bytes) {
            Ok(bytes) => {
                // SAFETY: caller supplied writable `out_bytes`.
                unsafe { out_bytes.write(bytes.get()) };
                Ok(WebStatus::Ok.as_i32())
            }
            Err(err) => Ok(WebStatus::from_web_error(&err).as_i32()),
        }
    })
    .unwrap_or_else(|| WebStatus::Defect.as_i32())
}

/// Ensure `AsgiExtensionList` has an `OtelBackend` (noop inside `Region[WebSegment]` if none attached).
///
/// No-op when `feature = "otel"` is disabled or an `OtelBackend` is already installed.
///
/// # Safety
/// `runtime_handle` and `extensions_ptr` must be valid live pointers when `otel` is enabled.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_ensure_otel_backend(
    runtime_handle: *const c_void,
    extensions_ptr: *mut c_void,
) -> i32 {
    catch_ffi(|| {
        #[cfg(feature = "otel")]
        {
            if extensions_ptr.is_null() {
                return Ok(WebStatus::Invalid.as_i32());
            }
            // SAFETY: caller guarantees live regional `WebRuntimeHandle` and `AsgiExtensionList` pointers.
            let Some(rt) = (unsafe { regional_as_ref::<WebRuntimeHandle>(runtime_handle) }) else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            let exts = unsafe { &mut *extensions_ptr.cast::<AsgiExtensionList>() };
            match crate::hook::ensure_otel_backend(rt.memory(), exts) {
                Ok(()) => Ok(WebStatus::Ok.as_i32()),
                Err(err) => Ok(WebStatus::from_memory(err).as_i32()),
            }
        }
        #[cfg(not(feature = "otel"))]
        {
            let _ = (runtime_handle, extensions_ptr);
            Ok(WebStatus::Ok.as_i32())
        }
    })
    .unwrap_or_else(|| WebStatus::Defect.as_i32())
}

// ---------------------------------------------------------------------------
// 3. Regional POSIX Process Diagnostics (`getrusage`)
// ---------------------------------------------------------------------------

/// Collect POSIX process CPU time and peak resident set size via `effect_server_web::diagnostics::process`
/// using the consumer's regional `RunFrames` inside `runtime`.
///
/// # Safety
/// `runtime` must be a valid live `WebRuntimeHandle` and `out_diag` must be a valid writable pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_diagnostics_process(
    runtime: *const WebRuntimeHandle,
    out_diag: *mut WebProcessDiagnostics,
) -> i32 {
    catch_ffi(|| {
        if out_diag.is_null() {
            return Ok(WebStatus::Invalid.as_i32());
        }
        // SAFETY: validated live regional `WebRuntimeHandle` pointer.
        let Some(rt) = (unsafe { regional_as_ref::<WebRuntimeHandle>(runtime.cast()) }) else {
            return Ok(WebStatus::Invalid.as_i32());
        };
        match rt.sample_process_diagnostics() {
            Ok(diag) => {
                // SAFETY: caller supplied writable `out_diag`.
                unsafe { out_diag.write(diag) };
                Ok(WebStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
    .unwrap_or_else(|| WebStatus::Defect.as_i32())
}

// ---------------------------------------------------------------------------
// 4. Isolated Loopback Prometheus Management Host (`#[cfg(feature = "prometheus")]`)
// ---------------------------------------------------------------------------

/// Opaque handle type exported in C-ABI regardless of whether `prometheus` feature is enabled.
#[cfg(not(feature = "prometheus"))]
pub struct WebPrometheusHost {
    _private: (),
}

/// Start an isolated loopback Prometheus `/metrics` host backed by `runtime`'s `Region[WebSegment]`.
///
/// # Safety
/// All non-null pointers must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_prometheus_start(
    runtime: *const WebRuntimeHandle,
    shared_tokio: *const SharedTokioHandle,
    config: *const WebPrometheusConfig,
    out_bound_addr: *mut WebBoundAddr,
    out_status: *mut i32,
) -> *mut WebPrometheusHost {
    #[cfg(not(feature = "prometheus"))]
    {
        let _ = (runtime, shared_tokio, config, out_bound_addr);
        // SAFETY: null-checked inside helper.
        unsafe { write_status(out_status, WebStatus::UnsupportedFeature) };
        core::ptr::null_mut()
    }
    #[cfg(feature = "prometheus")]
    {
        catch_ffi(|| {
            if shared_tokio.is_null() || config.is_null() {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, WebStatus::Invalid) };
                return Ok(core::ptr::null_mut());
            }
            // SAFETY: validated live regional `WebRuntimeHandle` pointer.
            let Some(rt) = (unsafe { regional_as_ref::<WebRuntimeHandle>(runtime.cast()) }) else {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, WebStatus::Invalid) };
                return Ok(core::ptr::null_mut());
            };
            if rt.capacities().prometheus_enabled == 0 {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, WebStatus::Configuration) };
                return Ok(core::ptr::null_mut());
            }
            // SAFETY: validated non-null `SharedTokioHandle` pointer.
            let tokio_ref = unsafe { &*shared_tokio };
            let Ok(tokio) = tokio_ref.try_clone() else {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, WebStatus::MemoryClosed) };
                return Ok(core::ptr::null_mut());
            };
            // SAFETY: caller guarantees `config` and its slice pointers are valid for this call.
            let parsed = match unsafe { PromHostConfig::from_abi(&*config) } {
                Ok(c) => c,
                Err(st) => {
                    // SAFETY: null-checked inside helper.
                    unsafe { write_status(out_status, st) };
                    return Ok(core::ptr::null_mut());
                }
            };
            let handle_alloc = match rt.memory().allocator(REGION_WEB_HOST_EXT) {
                Ok(a) => a,
                Err(err) => {
                    // SAFETY: null-checked inside helper.
                    unsafe { write_status(out_status, WebStatus::from_memory(err)) };
                    return Ok(core::ptr::null_mut());
                }
            };
            match WebPrometheusHost::start(Arc::clone(rt.memory()), tokio, &parsed) {
                Ok(host) => {
                    let bound = host.bound_addr_abi();
                    match regional_into_raw(host, handle_alloc, REGION_WEB_HOST_EXT) {
                        Ok(raw) => {
                            if !out_bound_addr.is_null() {
                                // SAFETY: caller supplied writable `out_bound_addr`.
                                unsafe { out_bound_addr.write(bound) };
                            }
                            // SAFETY: null-checked inside helper.
                            unsafe { write_status(out_status, WebStatus::Ok) };
                            Ok(raw.cast::<WebPrometheusHost>())
                        }
                        Err(err) => {
                            // SAFETY: null-checked inside helper.
                            unsafe { write_status(out_status, WebStatus::from_memory(err)) };
                            Ok(core::ptr::null_mut())
                        }
                    }
                }
                Err(st) => {
                    // SAFETY: null-checked inside helper.
                    unsafe { write_status(out_status, st) };
                    Ok(core::ptr::null_mut())
                }
            }
        })
        .unwrap_or_else(|| {
            // SAFETY: null-checked inside helper.
            unsafe { write_status(out_status, WebStatus::Defect) };
            core::ptr::null_mut()
        })
    }
}

/// Increment (registering on first use) a counter on the isolated Prometheus registry.
///
/// # Safety
/// `host`, `name`, and `help` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_prometheus_inc_counter(
    host: *const WebPrometheusHost,
    name: *const MojoSlice,
    help: *const MojoSlice,
    delta: u64,
) -> i32 {
    #[cfg(not(feature = "prometheus"))]
    {
        let _ = (host, name, help, delta);
        WebStatus::UnsupportedFeature.as_i32()
    }
    #[cfg(feature = "prometheus")]
    {
        catch_ffi(|| {
            if name.is_null() || help.is_null() {
                return Ok(WebStatus::Invalid.as_i32());
            }
            // SAFETY: validated live regional `WebPrometheusHost` pointer.
            let Some(h) = (unsafe { regional_as_ref::<WebPrometheusHost>(host.cast()) }) else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            let (Some(nb), Some(hb)) =
                (unsafe { (*name).as_bytes() }, unsafe { (*help).as_bytes() })
            else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            let (Ok(ns), Ok(hs)) = (core::str::from_utf8(nb), core::str::from_utf8(hb)) else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            match h.inc_counter(ns, hs, delta) {
                Ok(()) => Ok(WebStatus::Ok.as_i32()),
                Err(st) => Ok(st.as_i32()),
            }
        })
        .unwrap_or_else(|| WebStatus::Defect.as_i32())
    }
}

/// Set (registering on first use) a gauge on the isolated Prometheus registry.
///
/// # Safety
/// `host`, `name`, and `help` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_prometheus_set_gauge(
    host: *const WebPrometheusHost,
    name: *const MojoSlice,
    help: *const MojoSlice,
    value: f64,
) -> i32 {
    #[cfg(not(feature = "prometheus"))]
    {
        let _ = (host, name, help, value);
        WebStatus::UnsupportedFeature.as_i32()
    }
    #[cfg(feature = "prometheus")]
    {
        catch_ffi(|| {
            if name.is_null() || help.is_null() {
                return Ok(WebStatus::Invalid.as_i32());
            }
            // SAFETY: validated live regional `WebPrometheusHost` pointer.
            let Some(h) = (unsafe { regional_as_ref::<WebPrometheusHost>(host.cast()) }) else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            let (Some(nb), Some(hb)) =
                (unsafe { (*name).as_bytes() }, unsafe { (*help).as_bytes() })
            else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            let (Ok(ns), Ok(hs)) = (core::str::from_utf8(nb), core::str::from_utf8(hb)) else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            match h.set_gauge(ns, hs, value) {
                Ok(()) => Ok(WebStatus::Ok.as_i32()),
                Err(st) => Ok(st.as_i32()),
            }
        })
        .unwrap_or_else(|| WebStatus::Defect.as_i32())
    }
}

/// Observe (registering on first use) a histogram sample on the isolated Prometheus registry.
///
/// # Safety
/// `host`, `name`, and `help` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_prometheus_observe_histogram(
    host: *const WebPrometheusHost,
    name: *const MojoSlice,
    help: *const MojoSlice,
    value: f64,
) -> i32 {
    #[cfg(not(feature = "prometheus"))]
    {
        let _ = (host, name, help, value);
        WebStatus::UnsupportedFeature.as_i32()
    }
    #[cfg(feature = "prometheus")]
    {
        catch_ffi(|| {
            if name.is_null() || help.is_null() {
                return Ok(WebStatus::Invalid.as_i32());
            }
            // SAFETY: validated live regional `WebPrometheusHost` pointer.
            let Some(h) = (unsafe { regional_as_ref::<WebPrometheusHost>(host.cast()) }) else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            let (Some(nb), Some(hb)) =
                (unsafe { (*name).as_bytes() }, unsafe { (*help).as_bytes() })
            else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            let (Ok(ns), Ok(hs)) = (core::str::from_utf8(nb), core::str::from_utf8(hb)) else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            match h.observe_histogram(ns, hs, value) {
                Ok(()) => Ok(WebStatus::Ok.as_i32()),
                Err(st) => Ok(st.as_i32()),
            }
        })
        .unwrap_or_else(|| WebStatus::Defect.as_i32())
    }
}

/// Stop and drain the isolated loopback Prometheus host (idempotent).
///
/// # Safety
/// `host` must be null or a valid live pointer from `effect_web_prometheus_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_prometheus_stop(host: *mut WebPrometheusHost) {
    #[cfg(not(feature = "prometheus"))]
    {
        let _ = host;
    }
    #[cfg(feature = "prometheus")]
    {
        let _ = catch_ffi(|| {
            // SAFETY: caller guarantees `host` is null or a live regional `WebPrometheusHost`.
            if let Some(h) = unsafe { regional_as_ref::<WebPrometheusHost>(host.cast()) } {
                h.stop_blocking();
            }
            Ok(())
        });
    }
}

/// Stop and destroy the isolated loopback Prometheus host, freeing 100% of its `WebSegment` buffers.
///
/// # Safety
/// `host` must be null or a unique pointer returned by `effect_web_prometheus_start`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_prometheus_destroy(host: *mut WebPrometheusHost) {
    #[cfg(not(feature = "prometheus"))]
    {
        let _ = host;
    }
    #[cfg(feature = "prometheus")]
    {
        let _ = catch_ffi(|| {
            // SAFETY: caller transfers sole ownership of the regional `WebPrometheusHost`.
            drop(unsafe { regional_from_raw::<WebPrometheusHost>(host.cast()) });
            Ok(())
        });
    }
}

// ---------------------------------------------------------------------------
// 5. Optional SQL Database Readiness & Sync Observation (`#[cfg(feature = "sqlx-turso")]`)
// ---------------------------------------------------------------------------

/// Run untouched `effect_server_web::database::readiness_prepared` over a shared `&effect_sql::SqlClient`
/// using regional `RunFrames` owned by `runtime`.
///
/// # Safety
/// `runtime`, `shared_tokio`, `sql_client_ptr`, and `out_ready` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_sql_readiness(
    runtime: *const WebRuntimeHandle,
    shared_tokio: *const SharedTokioHandle,
    sql_client_ptr: *const c_void,
    out_ready: *mut u8,
) -> i32 {
    #[cfg(not(feature = "sqlx-turso"))]
    {
        let _ = (runtime, shared_tokio, sql_client_ptr, out_ready);
        WebStatus::UnsupportedFeature.as_i32()
    }
    #[cfg(feature = "sqlx-turso")]
    {
        catch_ffi(|| {
            if shared_tokio.is_null() || sql_client_ptr.is_null() || out_ready.is_null() {
                return Ok(WebStatus::Invalid.as_i32());
            }
            // SAFETY: validated live regional `WebRuntimeHandle` pointer.
            let Some(rt) = (unsafe { regional_as_ref::<WebRuntimeHandle>(runtime.cast()) }) else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            // SAFETY: caller passes live `SharedTokioHandle` and `&effect_sql::SqlClient`.
            let tokio = unsafe { &*shared_tokio };
            let client = unsafe { &*sql_client_ptr.cast::<effect_sql::SqlClient>() };
            match crate::database::probe_sql_client_readiness(rt, tokio, client) {
                Ok(ready) => {
                    // SAFETY: caller supplied writable `out_ready`.
                    unsafe { out_ready.write(u8::from(ready)) };
                    Ok(WebStatus::Ok.as_i32())
                }
                Err(st) => Ok(st.as_i32()),
            }
        })
        .unwrap_or_else(|| WebStatus::Defect.as_i32())
    }
}

/// Run a `SELECT 1` readiness probe directly over a shared `&effect_sql::kernel::SqlKernel`
/// (`effect_sql_client_kernel_ptr`) using regional `RunFrames` owned by `runtime`.
///
/// # Safety
/// `runtime`, `shared_tokio`, `sql_kernel_ptr`, and `out_ready` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_sql_readiness_kernel(
    runtime: *const WebRuntimeHandle,
    shared_tokio: *const SharedTokioHandle,
    sql_kernel_ptr: *const c_void,
    out_ready: *mut u8,
) -> i32 {
    #[cfg(not(feature = "sqlx-turso"))]
    {
        let _ = (runtime, shared_tokio, sql_kernel_ptr, out_ready);
        WebStatus::UnsupportedFeature.as_i32()
    }
    #[cfg(feature = "sqlx-turso")]
    {
        catch_ffi(|| {
            if shared_tokio.is_null() || sql_kernel_ptr.is_null() || out_ready.is_null() {
                return Ok(WebStatus::Invalid.as_i32());
            }
            // SAFETY: validated live regional `WebRuntimeHandle` pointer.
            let Some(rt) = (unsafe { regional_as_ref::<WebRuntimeHandle>(runtime.cast()) }) else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            // SAFETY: caller passes live `SharedTokioHandle` and `&SqlKernel`.
            let tokio = unsafe { &*shared_tokio };
            let kernel = unsafe { &*sql_kernel_ptr.cast::<effect_sql::kernel::SqlKernel>() };
            match crate::database::probe_sql_kernel_readiness(rt, tokio, kernel) {
                Ok(ready) => {
                    // SAFETY: caller supplied writable `out_ready`.
                    unsafe { out_ready.write(u8::from(ready)) };
                    Ok(WebStatus::Ok.as_i32())
                }
                Err(st) => Ok(st.as_i32()),
            }
        })
        .unwrap_or_else(|| WebStatus::Defect.as_i32())
    }
}

/// Run untouched `effect_server_web::database::sync` over a shared `&effect_sql::SqlClient`
/// using regional `RunFrames` owned by `runtime`.
///
/// # Safety
/// `runtime`, `shared_tokio`, `sql_client_ptr`, and `out_obs` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_web_sql_sync_observation(
    runtime: *const WebRuntimeHandle,
    shared_tokio: *const SharedTokioHandle,
    sql_client_ptr: *const c_void,
    out_obs: *mut WebSqlSyncObservation,
) -> i32 {
    #[cfg(not(feature = "sqlx-turso"))]
    {
        let _ = (runtime, shared_tokio, sql_client_ptr, out_obs);
        WebStatus::UnsupportedFeature.as_i32()
    }
    #[cfg(feature = "sqlx-turso")]
    {
        catch_ffi(|| {
            if shared_tokio.is_null() || sql_client_ptr.is_null() || out_obs.is_null() {
                return Ok(WebStatus::Invalid.as_i32());
            }
            // SAFETY: validated live regional `WebRuntimeHandle` pointer.
            let Some(rt) = (unsafe { regional_as_ref::<WebRuntimeHandle>(runtime.cast()) }) else {
                return Ok(WebStatus::Invalid.as_i32());
            };
            // SAFETY: caller passes live `SharedTokioHandle` and `&effect_sql::SqlClient`.
            let tokio = unsafe { &*shared_tokio };
            let client = unsafe { &*sql_client_ptr.cast::<effect_sql::SqlClient>() };
            match crate::database::query_sql_sync_observation(rt, tokio, client) {
                Ok(obs) => {
                    // SAFETY: caller supplied writable `out_obs`.
                    unsafe { out_obs.write(obs) };
                    Ok(WebStatus::Ok.as_i32())
                }
                Err(st) => Ok(st.as_i32()),
            }
        })
        .unwrap_or_else(|| WebStatus::Defect.as_i32())
    }
}

// ---------------------------------------------------------------------------
// Comprehensive Rust Unit & Live HTTP/1.1 Wire Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use crate::abi::{
        COMPRESS_ZSTD, CSP_DIR_DEFAULT_SRC, CSP_DIR_SCRIPT_SRC, CSP_SRC_NONCE, CSP_SRC_SELF,
        EXT_WEB_FORWARDED, EXT_WEB_NONCE, WebCspDirective, WebCspSource, WebHeaderPair,
    };
    use asgi_server::abi::{
        ASGI_QUICK_BODY_MOJO_OWNED, AsgiAllocatorVTable, AsgiAppVTable, AsgiBoundAddr,
        AsgiExtensionEntry, AsgiHeaderPair, AsgiHostCapacities, AsgiMojoOwnedBytes, AsgiQuickReply,
        AsgiRustSegmentBudget, AsgiScopeHeaderView, AsgiSlice, AsgiStatus, AsgiTokioConfig,
    };
    use asgi_server::demand::compute_rust_demand;
    use asgi_server::host_runner::AsgiRustHost;
    use asgi_server::tokio_runtime::AsgiRustRuntime;
    use mojo_effect_bridge::abi::MojoAllocatorVTable;
    #[cfg(any(feature = "prometheus", feature = "sqlx-turso"))]
    use mojo_effect_bridge::tokio_runtime::StandaloneTokioRuntime;
    use std::alloc::Layout;
    use std::net::{IpAddr, Ipv4Addr, SocketAddr};
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpStream;

    type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

    struct TrackedAlloc {
        active_bytes: AtomicUsize,
        limit_bytes: usize,
        drops: AtomicUsize,
    }

    unsafe extern "C" fn test_alloc(
        ctx: *mut c_void,
        size: usize,
        align: usize,
        out_status: *mut i32,
    ) -> *mut u8 {
        let st = unsafe { &*ctx.cast::<TrackedAlloc>() };
        if size == 0 || align == 0 {
            if !out_status.is_null() {
                unsafe { out_status.write(1) };
            }
            return core::ptr::null_mut();
        }
        let prev = st.active_bytes.fetch_add(size, Ordering::AcqRel);
        if prev.saturating_add(size) > st.limit_bytes {
            st.active_bytes.fetch_sub(size, Ordering::AcqRel);
            if !out_status.is_null() {
                unsafe { out_status.write(1) };
            }
            return core::ptr::null_mut();
        }
        let Ok(layout) = Layout::from_size_align(size, align) else {
            st.active_bytes.fetch_sub(size, Ordering::AcqRel);
            if !out_status.is_null() {
                unsafe { out_status.write(1) };
            }
            return core::ptr::null_mut();
        };
        let ptr = unsafe { std::alloc::alloc(layout) };
        if ptr.is_null() {
            st.active_bytes.fetch_sub(size, Ordering::AcqRel);
            if !out_status.is_null() {
                unsafe { out_status.write(1) };
            }
        } else if !out_status.is_null() {
            unsafe { out_status.write(0) };
        }
        ptr
    }

    unsafe extern "C" fn test_dealloc(ctx: *mut c_void, ptr: *mut u8, size: usize, align: usize) {
        let st = unsafe { &*ctx.cast::<TrackedAlloc>() };
        if size > 0
            && align > 0
            && let Ok(layout) = Layout::from_size_align(size, align)
        {
            unsafe { std::alloc::dealloc(ptr, layout) };
        }
        st.active_bytes.fetch_sub(size, Ordering::AcqRel);
    }

    unsafe extern "C" fn test_drop_ctx(ctx: *mut c_void) {
        let st = unsafe { &*ctx.cast::<TrackedAlloc>() };
        st.drops.fetch_add(1, Ordering::AcqRel);
    }

    unsafe extern "C" fn noop_wake(_ctx: *mut c_void) {}

    fn make_vtable(state: &Arc<TrackedAlloc>) -> MojoAllocatorVTable {
        MojoAllocatorVTable {
            ctx: Arc::as_ptr(state).cast_mut().cast::<c_void>(),
            allocate: test_alloc,
            deallocate: test_dealloc,
            drop_ctx: test_drop_ctx,
        }
    }

    const fn test_tokio_config() -> AsgiTokioConfig {
        AsgiTokioConfig {
            worker_threads: 2,
            max_blocking_threads: 4,
            task_admission_limit: 32,
            blocking_admission_limit: 4,
            prepared_timers: 32,
            install_os_signal_cancel: 0,
            pad: [0; 3],
            diag_entries: 16,
            diag_messages: 16,
            diag_bytes_per_message: 128,
            diag_snapshots: 2,
        }
    }

    const fn test_prom_capacities(
        scrapes: u32,
        output_bytes: u32,
        collector_capacity: u32,
        metric_name_bytes: u32,
    ) -> WebCapacities {
        WebCapacities {
            method_override_form_bytes: 0,
            method_override_form_fields: 0,
            prometheus_max_scrapes: scrapes,
            prometheus_output_bytes: output_bytes,
            prometheus_collector_capacity: collector_capacity,
            prometheus_metric_name_bytes: metric_name_bytes,
            prometheus_body_frames: 4,
            prometheus_body_chunk_bytes: 4096,
            prometheus_host_drain_timeout_ms: 2000,
            prometheus_panic_message_bytes: 256,
            max_csp_header_bytes: 0,
            max_concurrent_requests: 8,
            diagnostics_concurrency: 0,
            sql_probe_concurrency: 0,
            prometheus_enabled: 1,
            pad0: [0; 3],
            reserved_flags: 0,
            auth_max_in_flight: 0,
            auth_queue_limit: 0,
        }
    }

    #[cfg(feature = "prometheus")]
    fn test_prom_host_config(
        bind_addr: SocketAddr,
        scrape_path: &str,
        cap: &WebCapacities,
    ) -> TestResult<PromHostConfig> {
        let params = crate::demand::PromHostParams::from_capacities(cap)?
            .ok_or("prometheus must be enabled in test capacities")?;
        Ok(PromHostConfig {
            bind_addr,
            scrape_path: scrape_path.to_owned(),
            params,
        })
    }

    #[cfg(feature = "prometheus")]
    fn test_prom_abi_config(cap: &WebCapacities) -> TestResult<WebPrometheusConfig> {
        Ok(WebPrometheusConfig {
            bind_addr: MojoSlice::from_bytes(b"127.0.0.1:0"),
            scrape_path: MojoSlice::from_bytes(b"/metrics"),
            max_scrapes: usize::try_from(cap.prometheus_max_scrapes)?,
            max_output_bytes: usize::try_from(cap.prometheus_output_bytes)?,
            collector_capacity: usize::try_from(cap.prometheus_collector_capacity)?,
            max_metric_name_bytes: usize::try_from(cap.prometheus_metric_name_bytes)?,
            body_frames: usize::try_from(cap.prometheus_body_frames)?,
            body_chunk_bytes: usize::try_from(cap.prometheus_body_chunk_bytes)?,
            host_drain_timeout_ms: u64::from(cap.prometheus_host_drain_timeout_ms),
            panic_message_bytes: usize::try_from(cap.prometheus_panic_message_bytes)?,
        })
    }

    #[cfg(any(feature = "prometheus", feature = "sqlx-turso"))]
    fn create_standalone_tokio(alloc: &Arc<TrackedAlloc>) -> TestResult<StandaloneTokioRuntime> {
        let cfg = test_tokio_config();
        let align = 64;
        let min_bytes = StandaloneTokioRuntime::min_segment_bytes(&cfg, align)?;
        StandaloneTokioRuntime::create(make_vtable(alloc), min_bytes, align, cfg)
            .map_err(|st| format!("StandaloneTokioRuntime::create failed: {st:?}").into())
    }

    fn decode_chunked_body(raw: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut pos = 0usize;
        while let Some(rest) = raw.get(pos..) {
            if rest.is_empty() {
                break;
            }
            let Some(rel_end) = rest.windows(2).position(|w| w == b"\r\n") else {
                break;
            };
            let Some(size_bytes) = rest.get(..rel_end) else {
                break;
            };
            let Ok(size_line) = core::str::from_utf8(size_bytes) else {
                break;
            };
            let Some(size_hex) = size_line.split(';').next() else {
                break;
            };
            let Ok(chunk_len) = usize::from_str_radix(size_hex.trim(), 16) else {
                break;
            };
            let Some(data_start) = pos.checked_add(rel_end).and_then(|v| v.checked_add(2)) else {
                break;
            };
            if chunk_len == 0 {
                break;
            }
            let Some(data_end) = data_start.checked_add(chunk_len) else {
                break;
            };
            let Some(chunk) = raw.get(data_start..data_end) else {
                break;
            };
            out.extend_from_slice(chunk);
            let Some(next_pos) = data_end.checked_add(2) else {
                break;
            };
            pos = next_pos;
        }
        out
    }

    async fn raw_http_request(
        addr: SocketAddr,
        req_bytes: &[u8],
    ) -> TestResult<(u16, Vec<(String, String)>, Vec<u8>)> {
        let mut stream = TcpStream::connect(addr).await?;
        stream.write_all(req_bytes).await?;
        let mut raw = Vec::new();
        stream.read_to_end(&mut raw).await?;
        let split = raw
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .ok_or("Missing HTTP header separator in raw response")?;
        let head_bytes = raw.get(..split).ok_or("Invalid header slice")?;
        let head_str = std::str::from_utf8(head_bytes)?;
        let raw_body = raw.get(split + 4..).ok_or("Invalid body slice")?;
        let mut lines = head_str.split("\r\n");
        let status_line = lines.next().ok_or("Missing HTTP status line")?;
        let status: u16 = status_line
            .split_whitespace()
            .nth(1)
            .ok_or("Missing HTTP status code")?
            .parse()?;
        let mut headers = Vec::new();
        for line in lines {
            if let Some((k, v)) = line.split_once(':') {
                headers.push((k.trim().to_ascii_lowercase(), v.trim().to_owned()));
            }
        }
        let is_chunked = headers
            .iter()
            .any(|(k, v)| k == "transfer-encoding" && v.to_ascii_lowercase().contains("chunked"));
        let body = if is_chunked {
            decode_chunked_body(raw_body)
        } else {
            raw_body.to_vec()
        };
        Ok((status, headers, body))
    }

    #[test]
    fn test_demand_and_undersized_segment_refusal() -> TestResult {
        let mut cap = test_prom_capacities(4, 16 * 1024, 32, 64);
        cap.method_override_form_bytes = 1024;
        cap.method_override_form_fields = 8;
        cap.max_csp_header_bytes = 1024;
        cap.max_concurrent_requests = 16;

        let demand = compute_web_demand(&cap)?;
        assert!(demand.min_total_segment_bytes > 0);
        assert!(demand.required_alignment.is_power_of_two());
        assert!(demand.required_alignment >= core::mem::align_of::<usize>());
        assert!(demand.method_override_form_bytes > 0);
        assert!(demand.prometheus_metrics_bytes > 0);

        let alloc_state = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: demand.min_total_segment_bytes + 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let bad_budget = WebSegmentBudget {
            total_segment_bytes: demand.min_total_segment_bytes / 2,
            alignment: demand.required_alignment,
            host_ext_bytes: demand.min_host_ext_bytes / 2,
            prometheus_out_bytes: demand.min_prometheus_out_bytes / 2,
        };
        let err = WebRuntimeHandle::create(make_vtable(&alloc_state), cap, bad_budget);
        assert!(matches!(err, Err(WebStatus::MemoryBudget)));
        assert_eq!(alloc_state.active_bytes.load(Ordering::Acquire), 0);

        let good_budget = WebSegmentBudget {
            total_segment_bytes: demand.min_total_segment_bytes,
            alignment: demand.required_alignment,
            host_ext_bytes: demand.min_host_ext_bytes,
            prometheus_out_bytes: demand.min_prometheus_out_bytes,
        };
        let handle = WebRuntimeHandle::create(make_vtable(&alloc_state), cap, good_budget)
            .map_err(|st| format!("WebRuntimeHandle::create failed: {st:?}"))?;
        let report = handle.memory_report()?;
        assert!(report.committed_bytes > 0);
        assert_eq!(report.host_ext.active_bytes, 0);
        assert_eq!(report.prometheus_out.active_bytes, 0);
        drop(handle);
        assert_eq!(alloc_state.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }

    #[test]
    fn test_process_diagnostics_regional_getrusage() -> TestResult {
        // 1. Zero `diagnostics_concurrency` refuses cleanly with `MemoryNoSlot`.
        let zero_cap = WebCapacities {
            diagnostics_concurrency: 0,
            ..WebCapacities::default()
        };
        let zero_demand = compute_web_demand(&zero_cap)?;
        let alloc_zero = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: zero_demand.min_total_segment_bytes + 4096,
            drops: AtomicUsize::new(0),
        });
        let zero_budget = WebSegmentBudget {
            total_segment_bytes: zero_demand.min_total_segment_bytes,
            alignment: zero_demand.required_alignment,
            host_ext_bytes: zero_demand.min_host_ext_bytes,
            prometheus_out_bytes: zero_demand.min_prometheus_out_bytes,
        };
        let zero_rt = WebRuntimeHandle::create(make_vtable(&alloc_zero), zero_cap, zero_budget)
            .map_err(|st| format!("create failed: {st:?}"))?;
        assert!(matches!(
            zero_rt.sample_process_diagnostics(),
            Err(WebStatus::MemoryNoSlot)
        ));
        drop(zero_rt);
        assert_eq!(alloc_zero.active_bytes.load(Ordering::Acquire), 0);

        // 2. Exact floor with `diagnostics_concurrency == 1` executes via FFI and reclaims 100%.
        let cap = WebCapacities {
            diagnostics_concurrency: 1,
            ..WebCapacities::default()
        };
        let demand = compute_web_demand(&cap)?;
        let alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: demand.min_total_segment_bytes + 4096,
            drops: AtomicUsize::new(0),
        });
        let budget = WebSegmentBudget {
            total_segment_bytes: demand.min_total_segment_bytes,
            alignment: demand.required_alignment,
            host_ext_bytes: demand.min_host_ext_bytes,
            prometheus_out_bytes: demand.min_prometheus_out_bytes,
        };
        let vtable = make_vtable(&alloc);
        let mut status: i32 = -1;
        let rt_guard = effect::effect_drop_guard! {
            value: unsafe {
                effect_web_runtime_create(
                    &raw const vtable,
                    &raw const cap,
                    &raw const budget,
                    &raw mut status,
                )
            },
            cleanup: |ptr: *mut WebRuntimeHandle| {
                unsafe { effect_web_runtime_destroy(ptr) };
            },
        };
        assert_eq!(status, WebStatus::Ok.as_i32());
        let mut diag = WebProcessDiagnostics::default();
        assert_eq!(
            unsafe { effect_web_diagnostics_process(*rt_guard, &raw mut diag) },
            WebStatus::Ok.as_i32()
        );
        assert_eq!(diag.process_id, std::process::id());
        #[cfg(unix)]
        {
            assert_eq!(diag.cpu_available, 1);
            assert_eq!(diag.rss_available, 1);
            assert!(diag.peak_resident_bytes > 0);
        }
        drop(rt_guard);
        assert_eq!(alloc.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }

    #[test]
    fn test_cors_wildcard_with_credentials_rejected() {
        let methods = [MojoSlice::from_bytes(b"GET")];
        let cfg = WebSecurityConfig {
            cors_enabled: 1,
            cors_allow_any_origin: 1,
            cors_allow_credentials: 1,
            cors_methods: methods.as_ptr(),
            cors_method_count: methods.len(),
            ..WebSecurityConfig::default()
        };
        let parsed = unsafe { ParsedWebSecurityConfig::from_abi(&cfg) };
        assert!(matches!(parsed, Err(WebStatus::Configuration)));
    }

    struct OwnedTestPayload {
        bytes: Vec<u8>,
    }

    unsafe extern "C" fn release_test_payload(ctx: *mut c_void) {
        if !ctx.is_null() {
            drop(unsafe { Box::from_raw(ctx.cast::<OwnedTestPayload>()) });
        }
    }

    unsafe extern "C" fn test_fast_sync_handler(
        _app_ctx: *mut c_void,
        inv: *mut c_void,
        scope: *const AsgiScopeHeaderView,
        out_reply: *mut AsgiQuickReply,
    ) -> i32 {
        let sc = unsafe { &*scope };
        let method = match unsafe { sc.method.as_bytes() } {
            Some(b) => b,
            None => b"",
        };
        let path = match unsafe { sc.path.as_bytes() } {
            Some(b) => b,
            None => b"",
        };
        let mut nonce_str = String::new();
        let mut fwd_client = String::new();
        let mut fwd_https = 0u8;

        let mut ext_entry = AsgiExtensionEntry {
            extension_id: 0,
            data: AsgiSlice::empty(),
            opaque_handle: core::ptr::null_mut(),
        };
        if unsafe {
            asgi_server::asgi_invocation_extension_find(inv, EXT_WEB_NONCE, &raw mut ext_entry)
        } == AsgiStatus::Ok.as_i32()
            && let Some(data) = unsafe { ext_entry.data.as_bytes() }
        {
            nonce_str = String::from_utf8_lossy(data).into_owned();
        }
        if unsafe {
            asgi_server::asgi_invocation_extension_find(inv, EXT_WEB_FORWARDED, &raw mut ext_entry)
        } == AsgiStatus::Ok.as_i32()
            && let Some(data) = unsafe { ext_entry.data.as_bytes() }
            && let (Some(&flags), Some(&c0), Some(&c1)) = (data.get(1), data.get(2), data.get(3))
        {
            fwd_https = flags & 1;
            let c_len = usize::from(u16::from_le_bytes([c0, c1]));
            if let Some(client_slice) = data.get(8..8 + c_len) {
                fwd_client = String::from_utf8_lossy(client_slice).into_owned();
            }
        }

        let payload = format!(
            "method={} path={} nonce={} fwd_client={} fwd_https={} padding=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            String::from_utf8_lossy(method),
            String::from_utf8_lossy(path),
            nonce_str,
            fwd_client,
            fwd_https,
        );
        let owner = Box::new(OwnedTestPayload {
            bytes: payload.into_bytes(),
        });
        let data_ptr = owner.bytes.as_ptr();
        let data_len = owner.bytes.len();
        let owner_ptr = Box::into_raw(owner).cast::<c_void>();

        let reply = unsafe { &mut *out_reply };
        *reply = AsgiQuickReply::empty();
        reply.status = 200;
        reply.body_kind = ASGI_QUICK_BODY_MOJO_OWNED;
        reply.header_count = 1;
        if let Some(slot) = reply.headers.get_mut(0) {
            *slot = AsgiHeaderPair {
                name: AsgiSlice::from_bytes(b"content-type"),
                value: AsgiSlice::from_bytes(b"text/plain; charset=utf-8"),
            };
        }
        reply.owned_body = AsgiMojoOwnedBytes {
            data: data_ptr,
            len: data_len,
            owner_ctx: owner_ptr,
            release_fn: release_test_payload,
        };
        AsgiStatus::DoneQuickReply.as_i32()
    }

    unsafe extern "C" fn dummy_start(
        _app_ctx: *mut c_void,
        _inv: *mut c_void,
        _kind: u8,
        _scope: *const AsgiScopeHeaderView,
        _wake_ctx: *mut c_void,
        _wake_fn: asgi_server::abi::AsgiWakeFn,
        _quick: *mut AsgiQuickReply,
        _out_driver: *mut *mut c_void,
    ) -> i32 {
        AsgiStatus::Invalid.as_i32()
    }
    unsafe extern "C" fn dummy_poll(_d: *mut c_void) -> i32 {
        AsgiStatus::Ok.as_i32()
    }
    unsafe extern "C" fn dummy_cancel(_d: *mut c_void) {}
    unsafe extern "C" fn dummy_destroy(_d: *mut c_void) {}

    fn test_asgi_capacities() -> AsgiHostCapacities {
        AsgiHostCapacities {
            max_connections: 8,
            max_concurrent_requests: 8,
            max_queued_requests: 8,
            queue_wait_ms: 1000,
            body_frames_per_request: 4,
            max_body_chunk_bytes: 8192,
            native_byte_buffers: 8,
            native_bytes_per_buffer: 4096,
            max_response_header_fields: 32,
            max_response_header_bytes: 4096,
            max_ws_connections: 0,
            ws_max_message_bytes: 0,
            ws_read_buffer_bytes: 0,
            ws_write_buffer_bytes: 0,
            ws_max_write_buffer_bytes: 0,
            ws_max_frame_bytes: 0,
            max_scope_extensions: 8,
            drain_timeout_ms: 2000,
            http1_header_timeout_ms: 5000,
            idle_timeout_ms: 5000,
            protocols: 1,
            enable_websockets: 0,
            enable_lifespan: 0,
            pad: 0,
        }
    }

    fn extract_nonce_from_body(text: &str) -> TestResult<String> {
        let after = text.split("nonce=").nth(1).ok_or("missing nonce=")?;
        let token = after
            .split_whitespace()
            .next()
            .ok_or("missing nonce token")?;
        Ok(token.to_owned())
    }

    async fn verify_all_security_wire_cases(bound: SocketAddr) -> TestResult {
        // 1. Plain HTTP GET + Accept-Encoding: zstd -> zstd body + CSP nonce + NO HSTS + repeated headers
        let (st1, h1, b1) = raw_http_request(
            bound,
            b"GET /hello HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: zstd\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if st1 != 200 {
            return Err(format!(
                "expected 200 got {st1} headers={h1:?} body={}",
                String::from_utf8_lossy(&b1)
            )
            .into());
        }
        assert!(
            h1.iter()
                .any(|(k, v)| k == "content-encoding" && v == "zstd")
        );
        assert!(
            h1.iter()
                .any(|(k, v)| k == "x-content-type-options" && v == "nosniff")
        );
        assert!(
            h1.iter()
                .any(|(k, v)| k == "x-frame-options" && v == "DENY")
        );
        assert!(!h1.iter().any(|(k, _)| k == "strict-transport-security"));
        let custom_vals: Vec<&str> = h1
            .iter()
            .filter(|(k, _)| k == "x-custom-tag")
            .map(|(_, v)| v.as_str())
            .collect();
        assert_eq!(custom_vals, vec!["one", "two"]);

        let decompressed1 = zstd::stream::decode_all(b1.as_slice())?;
        let text1 = String::from_utf8(decompressed1)?;
        let csp1 = h1
            .iter()
            .find(|(k, _)| k == "content-security-policy")
            .map(|(_, v)| v.clone())
            .ok_or("CSP header missing")?;
        let nonce1 = extract_nonce_from_body(&text1)?;
        assert_eq!(nonce1.len(), 32);
        assert!(csp1.contains(&format!("'nonce-{nonce1}'")));

        // 2. Trusted X-Forwarded-Proto: https + X-Forwarded-For -> HSTS + distinct nonce + EXT_WEB_FORWARDED
        let (st2, h2, b2) = raw_http_request(
            bound,
            b"GET /secure HTTP/1.1\r\nHost: localhost\r\nX-Forwarded-For: 203.0.113.42\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: cafe.example\r\nConnection: close\r\n\r\n",
        )
        .await?;
        assert_eq!(st2, 200);
        assert!(h2.iter().any(|(k, v)| {
            k == "strict-transport-security" && v == "max-age=31536000; includeSubDomains"
        }));
        let text2 = String::from_utf8(b2)?;
        assert!(text2.contains("fwd_client=203.0.113.42"));
        assert!(text2.contains("fwd_https=1"));
        assert_ne!(nonce1, extract_nonce_from_body(&text2)?);

        // 3. StaticAssets ServeDir at /static/hello.txt + outer BrowserDefaults & CSP
        let (st3, h3, b3) = raw_http_request(
            bound,
            b"GET /static/hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        )
        .await?;
        assert_eq!(st3, 200);
        assert_eq!(b3, b"static-asset-hello-world-content");
        assert!(
            h3.iter()
                .any(|(k, v)| k == "x-content-type-options" && v == "nosniff")
        );
        assert!(h3.iter().any(|(k, _)| k == "content-security-policy"));

        // 4. CORS preflight OPTIONS
        let (st4, h4, _) = raw_http_request(
            bound,
            b"OPTIONS /hello HTTP/1.1\r\nHost: localhost\r\nOrigin: https://cafe.example\r\nAccess-Control-Request-Method: PATCH\r\nConnection: close\r\n\r\n",
        )
        .await?;
        assert_eq!(st4, 200);
        assert!(
            h4.iter().any(|(k, v)| {
                k == "access-control-allow-origin" && v == "https://cafe.example"
            })
        );
        assert!(
            h4.iter()
                .any(|(k, v)| k == "access-control-allow-credentials" && v == "true")
        );

        // 5. MethodOverride POST + X-HTTP-Method-Override: PATCH -> routes as PATCH
        let (st5, _, b5) = raw_http_request(
            bound,
            b"POST /order HTTP/1.1\r\nHost: localhost\r\nX-HTTP-Method-Override: PATCH\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
        )
        .await?;
        assert_eq!(st5, 200);
        assert!(String::from_utf8(b5)?.contains("method=PATCH"));

        // 6. BodyLimit (64 bytes) rejects oversized POST with 413 Payload Too Large
        let big_body = "x".repeat(128);
        let req6 = format!(
            "POST /order HTTP/1.1\r\nHost: localhost\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            big_body.len(),
            big_body
        );
        let (st6, _, _) = raw_http_request(bound, req6.as_bytes()).await?;
        assert_eq!(st6, 413);
        Ok(())
    }

    fn install_full_test_security_hook(static_dir_str: &str, ext_list: &mut AsgiExtensionList) {
        let origins = [MojoSlice::from_bytes(b"https://cafe.example")];
        let cors_methods = [
            MojoSlice::from_bytes(b"GET"),
            MojoSlice::from_bytes(b"POST"),
            MojoSlice::from_bytes(b"PATCH"),
        ];
        let cors_headers = [MojoSlice::from_bytes(b"content-type")];
        let peers = [MojoSlice::from_bytes(b"127.0.0.1")];
        let override_methods = [
            MojoSlice::from_bytes(b"PATCH"),
            MojoSlice::from_bytes(b"DELETE"),
        ];
        let self_src = WebCspSource {
            value: MojoSlice::empty(),
            kind: CSP_SRC_SELF,
            pad0: [0; 7],
        };
        let nonce_src = WebCspSource {
            value: MojoSlice::empty(),
            kind: CSP_SRC_NONCE,
            pad0: [0; 7],
        };
        let default_srcs = [self_src];
        let script_srcs = [self_src, nonce_src];
        let csp_dirs = [
            WebCspDirective {
                sources: default_srcs.as_ptr(),
                source_count: default_srcs.len(),
                directive_id: CSP_DIR_DEFAULT_SRC,
                pad0: [0; 7],
            },
            WebCspDirective {
                sources: script_srcs.as_ptr(),
                source_count: script_srcs.len(),
                directive_id: CSP_DIR_SCRIPT_SRC,
                pad0: [0; 7],
            },
        ];
        let custom_hdrs = [
            WebHeaderPair {
                name: MojoSlice::from_bytes(b"x-custom-tag"),
                value: MojoSlice::from_bytes(b"one"),
            },
            WebHeaderPair {
                name: MojoSlice::from_bytes(b"x-custom-tag"),
                value: MojoSlice::from_bytes(b"two"),
            },
        ];
        let sec_cfg = WebSecurityConfig {
            static_prefix: MojoSlice::from_bytes(b"/static"),
            static_directory: MojoSlice::from_bytes(static_dir_str.as_bytes()),
            cors_origins: origins.as_ptr(),
            cors_origin_count: origins.len(),
            cors_methods: cors_methods.as_ptr(),
            cors_method_count: cors_methods.len(),
            cors_headers: cors_headers.as_ptr(),
            cors_header_count: cors_headers.len(),
            cors_max_age_seconds: 600,
            body_limit_bytes: 64,
            trusted_peers: peers.as_ptr(),
            trusted_peer_count: peers.len(),
            trusted_max_hops: 2,
            method_override_header: MojoSlice::from_bytes(b"x-http-method-override"),
            method_override_form_field: MojoSlice::from_bytes(b"_method"),
            method_override_allowed: override_methods.as_ptr(),
            method_override_allowed_count: override_methods.len(),
            referrer_policy: MojoSlice::from_bytes(b"strict-origin-when-cross-origin"),
            frame_options: MojoSlice::from_bytes(b"DENY"),
            csp_directives: csp_dirs.as_ptr(),
            csp_directive_count: csp_dirs.len(),
            hsts_max_age_seconds: 31_536_000,
            custom_headers: custom_hdrs.as_ptr(),
            custom_header_count: custom_hdrs.len(),
            static_enabled: 1,
            compression_flags: COMPRESS_ZSTD,
            cors_enabled: 1,
            cors_allow_credentials: 1,
            forwarding_enabled: 1,
            nonce_enabled: 1,
            method_override_enabled: 1,
            browser_defaults_enabled: 1,
            csp_enabled: 1,
            hsts_enabled: 1,
            hsts_include_subdomains: 1,
            ..WebSecurityConfig::default()
        };
        let rc = unsafe {
            effect_web_install_asgi_hook(
                core::ptr::from_mut(ext_list).cast::<c_void>(),
                &raw const sec_cfg,
            )
        };
        assert_eq!(rc, WebStatus::Ok.as_i32());
    }

    fn create_test_asgi_runtime(
        alloc_state: &Arc<TrackedAlloc>,
        asgi_cap: &AsgiHostCapacities,
    ) -> TestResult<AsgiRustRuntime> {
        let asgi_tokio = test_tokio_config();
        let asgi_demand = compute_rust_demand(&asgi_tokio, asgi_cap)?;
        let asgi_budget = AsgiRustSegmentBudget {
            total_segment_bytes: asgi_demand.min_total_bytes + 4 * 1024 * 1024,
            alignment: asgi_demand.required_alignment,
            host_meta_bytes: asgi_demand.min_host_meta_bytes + 1024 * 1024,
            tokio_bytes: asgi_demand.min_tokio_bytes + 512 * 1024,
            requests_bytes: asgi_demand.min_requests_bytes + 512 * 1024,
            bodies_bytes: asgi_demand.min_bodies_bytes + 512 * 1024,
            websocket_bytes: asgi_demand.min_websocket_bytes + 64 * 1024,
            bridge_bytes: asgi_demand.min_bridge_bytes + 512 * 1024,
            optional_process_bytes: 0,
        };
        let asgi_vtable = AsgiAllocatorVTable {
            ctx: Arc::as_ptr(alloc_state).cast_mut().cast::<c_void>(),
            allocate: test_alloc,
            deallocate: test_dealloc,
            drop_ctx: test_drop_ctx,
        };
        AsgiRustRuntime::create(asgi_vtable, asgi_budget, asgi_tokio)
            .map_err(|st| format!("AsgiRustRuntime::create failed: {st:?}").into())
    }

    #[test]
    fn test_live_web_asgi_hook_wire_all_security_layers() -> TestResult {
        let static_dir_guard = effect::effect_drop_guard! {
            value: std::env::temp_dir().join(format!("effect-web-static-test-{}", std::process::id())),
            cleanup: |dir: std::path::PathBuf| {
                let _ = std::fs::remove_dir_all(dir);
            },
        };
        let static_dir = &*static_dir_guard;
        std::fs::create_dir_all(static_dir)?;
        std::fs::write(
            static_dir.join("hello.txt"),
            b"static-asset-hello-world-content",
        )?;

        let alloc_state = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 64 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let asgi_cap = test_asgi_capacities();
        let asgi_rt = create_test_asgi_runtime(&alloc_state, &asgi_cap)?;

        #[cfg(feature = "otel")]
        let otel_web_rt = {
            let wcap = WebCapacities {
                max_csp_header_bytes: 1024,
                max_concurrent_requests: 8,
                ..WebCapacities::default()
            };
            let wd = compute_web_demand(&wcap)?;
            let wb = WebSegmentBudget {
                total_segment_bytes: wd.min_total_segment_bytes,
                alignment: wd.required_alignment,
                host_ext_bytes: wd.min_host_ext_bytes,
                prometheus_out_bytes: wd.min_prometheus_out_bytes,
            };
            WebRuntimeHandle::create(make_vtable(&alloc_state), wcap, wb)
                .map_err(|st| format!("otel WebRuntimeHandle::create failed: {st:?}"))?
        };
        let mut ext_list = AsgiExtensionList::new();
        #[cfg(feature = "otel")]
        crate::hook::ensure_otel_backend(otel_web_rt.memory(), &mut ext_list)?;
        let static_dir_str = static_dir.to_string_lossy().into_owned();
        install_full_test_security_hook(&static_dir_str, &mut ext_list);

        let app_vtable = AsgiAppVTable {
            app_ctx: core::ptr::null_mut(),
            start: dummy_start,
            poll: dummy_poll,
            cancel: dummy_cancel,
            destroy: dummy_destroy,
            fast_sync: Some(test_fast_sync_handler),
        };
        let bind_addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0);
        let host = AsgiRustHost::start(
            &asgi_rt,
            asgi_cap,
            app_vtable,
            bind_addr,
            Arc::from([]),
            &ext_list,
            core::ptr::null_mut(),
            noop_wake,
        )
        .map_err(|st| format!("AsgiRustHost::start failed: {st:?}"))?;

        let mut bound_abi = AsgiBoundAddr::default();
        loop {
            let st = host.poll_ready(&mut bound_abi);
            if st == AsgiStatus::Ok {
                break;
            }
            assert_eq!(st, AsgiStatus::Pending);
            std::thread::sleep(Duration::from_millis(5));
        }
        let ip_slice = bound_abi
            .ip_bytes
            .get(..bound_abi.ip_len)
            .ok_or("invalid bound ip_len")?;
        let bound = SocketAddr::new(
            core::str::from_utf8(ip_slice)?.parse::<IpAddr>()?,
            bound_abi.port,
        );

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        let res = rt.block_on(verify_all_security_wire_cases(bound));
        if let Err(err) = res {
            return Err(format!("{err}; host.last_error={:?}", host.last_error()).into());
        }

        host.request_shutdown();
        while host.poll_shutdown(core::ptr::null_mut(), noop_wake) == AsgiStatus::Pending {
            std::thread::sleep(Duration::from_millis(5));
        }
        drop(host);
        drop(ext_list);
        drop(asgi_rt);
        #[cfg(feature = "otel")]
        drop(otel_web_rt);
        drop(static_dir_guard);
        assert_eq!(alloc_state.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }

    #[cfg(feature = "prometheus")]
    #[test]
    fn test_isolated_loopback_prometheus_host() -> TestResult {
        let tokio_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 16 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let web_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 16 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let tokio_rt = create_standalone_tokio(&tokio_alloc)?;

        let cap = test_prom_capacities(4, 32 * 1024, 32, 64);
        let demand = compute_web_demand(&cap)?;
        let budget = WebSegmentBudget {
            total_segment_bytes: demand.min_total_segment_bytes,
            alignment: demand.required_alignment,
            host_ext_bytes: demand.min_host_ext_bytes,
            prometheus_out_bytes: demand.min_prometheus_out_bytes,
        };
        let web_rt = WebRuntimeHandle::create(make_vtable(&web_alloc), cap, budget)
            .map_err(|st| format!("WebRuntimeHandle::create failed: {st:?}"))?;

        // Non-loopback address MUST be rejected.
        let bad_cfg = test_prom_host_config("0.0.0.0:0".parse()?, "/metrics", &cap)?;
        let bad = WebPrometheusHost::start(
            Arc::clone(web_rt.memory()),
            tokio_rt
                .shared
                .try_clone()
                .map_err(|st| format!("try_clone failed: {st:?}"))?,
            &bad_cfg,
        );
        assert!(matches!(bad, Err(WebStatus::Configuration)));

        // Loopback ephemeral address succeeds at exact floor.
        let good_cfg = test_prom_host_config("127.0.0.1:0".parse()?, "/metrics", &cap)?;
        let prom = WebPrometheusHost::start(
            Arc::clone(web_rt.memory()),
            tokio_rt
                .shared
                .try_clone()
                .map_err(|st| format!("try_clone failed: {st:?}"))?,
            &good_cfg,
        )
        .map_err(|st| format!("WebPrometheusHost::start failed: {st:?}"))?;
        prom.inc_counter("cafe_orders_total", "Total cafe orders", 7)
            .map_err(|st| format!("inc_counter failed: {st:?}"))?;
        prom.set_gauge("cafe_active_baristas", "Active baristas", 3.5)
            .map_err(|st| format!("set_gauge failed: {st:?}"))?;
        prom.observe_histogram("cafe_brew_seconds", "Brew latency", 0.25)
            .map_err(|st| format!("observe_histogram failed: {st:?}"))?;

        let bound = prom.bound_addr();
        let scrape_rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        scrape_rt.block_on(async {
            let (st, hdrs, body) = raw_http_request(
                bound,
                b"GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            )
            .await?;
            assert_eq!(st, 200);
            assert!(
                hdrs.iter()
                    .any(|(k, v)| k == "cache-control" && v == "no-store")
            );
            let text = String::from_utf8(body)?;
            assert!(text.contains("cafe_orders_total 7"));
            assert!(text.contains("cafe_active_baristas 3.5"));
            assert!(text.contains("cafe_brew_seconds_count 1"));
            Ok::<(), Box<dyn std::error::Error>>(())
        })?;

        prom.stop_blocking();
        drop(prom);
        let report = web_rt.memory_report()?;
        assert_eq!(report.host_ext.active_bytes, 0);
        assert_eq!(report.prometheus_out.active_bytes, 0);
        drop(web_rt);
        drop(tokio_rt);
        assert_eq!(web_alloc.active_bytes.load(Ordering::Acquire), 0);
        assert_eq!(tokio_alloc.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }

    #[cfg(feature = "sqlx-turso")]
    fn test_sql_capacities_and_options() -> (
        effect_sql_bridge::abi::SqlCapacities,
        effect_sql_bridge::abi::SqlConnectOptions,
    ) {
        use effect_sql_bridge::abi::{SqlCapacities, SqlConnectOptions};
        let cap = SqlCapacities {
            max_connections: 2,
            sessions: 2,
            frames_per_session: 4,
            row_lanes: 2,
            rows_per_lane: 8,
            max_columns_per_row: 8,
            bytes_per_row: 1024,
            column_name_bytes: 64,
            column_type_bytes: 32,
            prepared_statements: 4,
            statement_sql_bytes: 1024,
            statement_bindings: 8,
            statement_binding_bytes: 512,
            prepared_batches: 2,
            statements_per_batch: 4,
            result_outputs: 2,
            rows_per_output: 16,
            cleanup_buffers: 8,
            cleanup_retained_entries: 8,
            panic_slots: 8,
            panic_bytes_per_message: 256,
            recipe_frames: 16,
        };
        let opts = SqlConnectOptions {
            url_or_path: MojoSlice::from_bytes(b":memory:"),
            sync_remote_url: MojoSlice::empty(),
            sync_auth_token: MojoSlice::empty(),
            statement_cache_capacity: 16,
            busy_timeout_ms: 5000,
            foreign_keys: 1,
            create_if_missing: 1,
            read_only: 0,
            experimental_fts: 0,
            acknowledge_native_turso_memory: 1,
            in_memory: 1,
            pad: [0; 2],
        };
        (cap, opts)
    }

    #[cfg(feature = "sqlx-turso")]
    #[test]
    fn test_shared_sql_kernel_readiness_probe() -> TestResult {
        use effect_sql_bridge::abi::SqlSegmentBudget;
        use effect_sql_bridge::client::SqlBridgeClient;
        use effect_sql_bridge::demand::compute_sql_demand;

        let tokio_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 16 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let sql_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 32 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let web_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 16 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let tokio_rt = create_standalone_tokio(&tokio_alloc)?;

        let web_cap = WebCapacities {
            sql_probe_concurrency: 1,
            ..WebCapacities::default()
        };
        let web_demand = compute_web_demand(&web_cap)?;
        let web_budget = WebSegmentBudget {
            total_segment_bytes: web_demand.min_total_segment_bytes,
            alignment: web_demand.required_alignment,
            host_ext_bytes: web_demand.min_host_ext_bytes,
            prometheus_out_bytes: web_demand.min_prometheus_out_bytes,
        };
        let web_rt = WebRuntimeHandle::create(make_vtable(&web_alloc), web_cap, web_budget)
            .map_err(|st| format!("WebRuntimeHandle::create failed: {st:?}"))?;

        let (sql_cap, opts) = test_sql_capacities_and_options();
        let sql_demand = compute_sql_demand(&sql_cap)?;
        let sql_budget = SqlSegmentBudget {
            total_segment_bytes: sql_demand.min_total_bytes + 1024 * 1024,
            alignment: sql_demand.required_alignment,
            meta_bytes: sql_demand.min_meta_bytes + 128 * 1024,
            sessions_bytes: sql_demand.min_sessions_bytes + 64 * 1024,
            row_lanes_bytes: sql_demand.min_row_lanes_bytes + 64 * 1024,
            statements_bytes: sql_demand.min_statements_bytes + 64 * 1024,
            batches_bytes: sql_demand.min_batches_bytes + 64 * 1024,
            rows_bytes: sql_demand.min_rows_bytes + 64 * 1024,
            cleanup_bytes: sql_demand.min_cleanup_bytes + 64 * 1024,
        };
        let sql_client = SqlBridgeClient::open(
            make_vtable(&sql_alloc),
            tokio_rt
                .shared
                .try_clone()
                .map_err(|st| format!("try_clone failed: {st:?}"))?,
            sql_cap,
            sql_budget,
            &opts,
        )
        .map_err(|e| format!("SqlBridgeClient::open failed: {e:?}"))?;

        for _ in 0..8 {
            let ready1 = crate::database::probe_sql_client_readiness(
                &web_rt,
                &tokio_rt.shared,
                sql_client.client(),
            )
            .map_err(|st| format!("probe_sql_client_readiness failed: {st:?}"))?;
            assert!(ready1);
            let ready2 = crate::database::probe_sql_kernel_readiness(
                &web_rt,
                &tokio_rt.shared,
                sql_client.kernel(),
            )
            .map_err(|st| format!("probe_sql_kernel_readiness failed: {st:?}"))?;
            assert!(ready2);
        }

        sql_client.close();
        drop(sql_client);
        drop(web_rt);
        drop(tokio_rt);
        assert_eq!(sql_alloc.active_bytes.load(Ordering::Acquire), 0);
        assert_eq!(web_alloc.active_bytes.load(Ordering::Acquire), 0);
        assert_eq!(tokio_alloc.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }

    #[test]
    fn test_security_validate_rejects_invalid_configs() {
        // 1. Method override form exceeding body limit is rejected by untouched `security!`.
        let override_methods = [MojoSlice::from_bytes(b"PATCH")];
        let bad_form_cfg = WebSecurityConfig {
            body_limit_bytes: 128,
            method_override_enabled: 1,
            method_override_header: MojoSlice::from_bytes(b"x-http-method-override"),
            method_override_form_field: MojoSlice::from_bytes(b"_method"),
            method_override_allowed: override_methods.as_ptr(),
            method_override_allowed_count: override_methods.len(),
            method_override_form_body_bytes: 256,
            method_override_form_max_fields: 4,
            ..WebSecurityConfig::default()
        };
        assert!(matches!(
            unsafe { ParsedWebSecurityConfig::from_abi(&bad_form_cfg) },
            Err(WebStatus::Configuration)
        ));

        // 2. Static prefix "/" is rejected by untouched `security!`.
        let bad_static_cfg = WebSecurityConfig {
            static_enabled: 1,
            static_prefix: MojoSlice::from_bytes(b"/"),
            static_directory: MojoSlice::from_bytes(b"/tmp"),
            ..WebSecurityConfig::default()
        };
        assert!(matches!(
            unsafe { ParsedWebSecurityConfig::from_abi(&bad_static_cfg) },
            Err(WebStatus::Configuration)
        ));

        // 3. Duplicate CSP directive is rejected by untouched `csp!`.
        let self_src = [WebCspSource {
            value: MojoSlice::empty(),
            kind: CSP_SRC_SELF,
            pad0: [0; 7],
        }];
        let dup_dirs = [
            WebCspDirective {
                sources: self_src.as_ptr(),
                source_count: self_src.len(),
                directive_id: CSP_DIR_DEFAULT_SRC,
                pad0: [0; 7],
            },
            WebCspDirective {
                sources: self_src.as_ptr(),
                source_count: self_src.len(),
                directive_id: CSP_DIR_DEFAULT_SRC,
                pad0: [0; 7],
            },
        ];
        let dup_csp_cfg = WebSecurityConfig {
            csp_enabled: 1,
            csp_directives: dup_dirs.as_ptr(),
            csp_directive_count: dup_dirs.len(),
            ..WebSecurityConfig::default()
        };
        assert!(matches!(
            unsafe { ParsedWebSecurityConfig::from_abi(&dup_csp_cfg) },
            Err(WebStatus::Configuration)
        ));
    }

    #[test]
    fn test_security_csp_report_only_and_missing_nonce() -> TestResult {
        // 1. CSP requiring nonce with `nonce_enabled == 0` is rejected (zero silent override).
        let nonce_src = [WebCspSource {
            value: MojoSlice::empty(),
            kind: CSP_SRC_NONCE,
            pad0: [0; 7],
        }];
        let nonce_dirs = [WebCspDirective {
            sources: nonce_src.as_ptr(),
            source_count: nonce_src.len(),
            directive_id: CSP_DIR_SCRIPT_SRC,
            pad0: [0; 7],
        }];
        let missing_nonce_cfg = WebSecurityConfig {
            csp_enabled: 1,
            nonce_enabled: 0,
            csp_directives: nonce_dirs.as_ptr(),
            csp_directive_count: nonce_dirs.len(),
            ..WebSecurityConfig::default()
        };
        assert!(matches!(
            unsafe { ParsedWebSecurityConfig::from_abi(&missing_nonce_cfg) },
            Err(WebStatus::Configuration)
        ));

        // 2. `csp_report_only` parses cleanly into `Security` + `Csp` with static `OnceLock` cache.
        let self_src = [WebCspSource {
            value: MojoSlice::empty(),
            kind: CSP_SRC_SELF,
            pad0: [0; 7],
        }];
        let report_only_dirs = [WebCspDirective {
            sources: self_src.as_ptr(),
            source_count: self_src.len(),
            directive_id: CSP_DIR_DEFAULT_SRC,
            pad0: [0; 7],
        }];
        let ro_cfg = WebSecurityConfig {
            csp_enabled: 1,
            csp_report_only: 1,
            csp_directives: report_only_dirs.as_ptr(),
            csp_directive_count: report_only_dirs.len(),
            ..WebSecurityConfig::default()
        };
        let parsed = unsafe { ParsedWebSecurityConfig::from_abi(&ro_cfg) }
            .map_err(|st| format!("from_abi failed: {st:?}"))?;
        assert!(parsed.csp_report_only);
        let csp = parsed.security.csp.as_ref().ok_or("missing CSP")?;
        assert!(!csp.needs_nonce());
        assert_eq!(csp.header(None)?.to_str()?, "default-src 'self'");
        Ok(())
    }

    #[test]
    fn test_forwarded_extension_regional_buffer_parity() -> TestResult {
        use effect::memory::Bytes as MemBytes;
        use effect_server_web::security::ForwardedTransport;

        let cap = WebCapacities {
            max_concurrent_requests: 4,
            ..WebCapacities::default()
        };
        let demand = compute_web_demand(&cap)?;
        let alloc_state = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 2 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let budget = WebSegmentBudget {
            total_segment_bytes: demand.min_total_segment_bytes + 65536,
            alignment: demand.required_alignment,
            host_ext_bytes: demand.min_host_ext_bytes + 65536,
            prometheus_out_bytes: demand.min_prometheus_out_bytes,
        };
        let web_rt = WebRuntimeHandle::create(make_vtable(&alloc_state), cap, budget)
            .map_err(|st| format!("create failed: {st:?}"))?;

        let transport = ForwardedTransport {
            client: IpAddr::V4(Ipv4Addr::new(203, 0, 113, 42)),
            scheme: Some(effect_server::native::http::uri::Scheme::HTTPS),
            authority: Some("cafe.example".parse()?),
        };
        let expected = crate::hook::encode_forwarded_extension(&transport)?;

        let regional = crate::hook::encode_forwarded_extension_in_region(
            web_rt.memory(),
            REGION_WEB_HOST_EXT,
            &transport,
        )?;
        assert_eq!(regional.as_ref(), expected.as_ref());
        drop(regional);

        let pool = web_rt
            .memory()
            .buffers(REGION_WEB_HOST_EXT, 1, MemBytes::new(256))?;
        let leased =
            crate::hook::encode_forwarded_extension_in_lease(&transport, pool.checkout()?)?;
        assert_eq!(leased.as_ref(), expected.as_ref());
        drop(leased);
        drop(pool);

        let oversized_host = "a".repeat(usize::from(u16::MAX) + 1);
        let oversized = ForwardedTransport {
            client: IpAddr::V4(Ipv4Addr::new(203, 0, 113, 42)),
            scheme: Some(effect_server::native::http::uri::Scheme::HTTPS),
            authority: Some(oversized_host.parse()?),
        };
        assert!(matches!(
            crate::hook::encode_forwarded_extension_in_region(
                web_rt.memory(),
                REGION_WEB_HOST_EXT,
                &oversized,
            ),
            Err(MemoryError::ValueTooLarge { .. })
        ));

        let report = web_rt.memory_report()?;
        assert_eq!(report.host_ext.active_bytes, 0);
        drop(web_rt);
        assert_eq!(alloc_state.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }

    #[test]
    fn test_zero_silent_clamps_in_demand() {
        let base_prom = test_prom_capacities(2, 4096, 16, 64);

        let bad_cases = [
            WebCapacities {
                method_override_form_bytes: 1024,
                method_override_form_fields: 0,
                ..WebCapacities::default()
            },
            WebCapacities {
                prometheus_max_scrapes: 0,
                ..base_prom
            },
            WebCapacities {
                prometheus_output_bytes: 0,
                ..base_prom
            },
            WebCapacities {
                prometheus_collector_capacity: 0,
                ..base_prom
            },
            WebCapacities {
                prometheus_metric_name_bytes: 0,
                ..base_prom
            },
            WebCapacities {
                prometheus_body_frames: 0,
                ..base_prom
            },
            WebCapacities {
                prometheus_body_chunk_bytes: 0,
                ..base_prom
            },
            WebCapacities {
                prometheus_host_drain_timeout_ms: 0,
                ..base_prom
            },
            WebCapacities {
                prometheus_panic_message_bytes: 0,
                ..base_prom
            },
            WebCapacities {
                reserved_flags: 1,
                ..WebCapacities::default()
            },
        ];
        for bad_cap in bad_cases {
            assert!(matches!(
                compute_web_demand(&bad_cap),
                Err(MemoryError::InvalidLayout)
            ));
        }
    }

    #[test]
    #[cfg_attr(not(feature = "prometheus"), allow(clippy::unnecessary_wraps))]
    fn test_zero_silent_clamps_in_hook_and_prometheus() -> TestResult {
        let override_methods = [MojoSlice::from_bytes(b"PATCH")];
        let empty_field_cfg = WebSecurityConfig {
            method_override_enabled: 1,
            method_override_header: MojoSlice::from_bytes(b"x-http-method-override"),
            method_override_form_field: MojoSlice::empty(),
            method_override_allowed: override_methods.as_ptr(),
            method_override_allowed_count: override_methods.len(),
            method_override_form_body_bytes: 256,
            method_override_form_max_fields: 4,
            ..WebSecurityConfig::default()
        };
        assert!(matches!(
            unsafe { ParsedWebSecurityConfig::from_abi(&empty_field_cfg) },
            Err(WebStatus::Configuration)
        ));

        let zero_fields_cfg = WebSecurityConfig {
            method_override_enabled: 1,
            method_override_header: MojoSlice::from_bytes(b"x-http-method-override"),
            method_override_form_field: MojoSlice::from_bytes(b"_method"),
            method_override_allowed: override_methods.as_ptr(),
            method_override_allowed_count: override_methods.len(),
            method_override_form_body_bytes: 256,
            method_override_form_max_fields: 0,
            ..WebSecurityConfig::default()
        };
        assert!(matches!(
            unsafe { ParsedWebSecurityConfig::from_abi(&zero_fields_cfg) },
            Err(WebStatus::Configuration)
        ));

        #[cfg(feature = "prometheus")]
        {
            let cap = test_prom_capacities(1, 1024, 4, 32);
            let mut bad_abi = test_prom_abi_config(&cap)?;
            bad_abi.max_scrapes = 0;
            assert!(matches!(
                unsafe { PromHostConfig::from_abi(&bad_abi) },
                Err(WebStatus::Configuration)
            ));
            bad_abi.max_scrapes = 1;
            bad_abi.host_drain_timeout_ms = 0;
            assert!(matches!(
                unsafe { PromHostConfig::from_abi(&bad_abi) },
                Err(WebStatus::Configuration)
            ));
        }
        Ok(())
    }

    #[cfg(feature = "prometheus")]
    fn run_exact_floor_prometheus_ffi_check(
        rt_ptr: *mut WebRuntimeHandle,
        cap: &WebCapacities,
    ) -> TestResult {
        let tokio_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 16 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let tokio_rt = create_standalone_tokio(&tokio_alloc)?;
        let prom_cfg = test_prom_abi_config(cap)?;
        let mut bound = WebBoundAddr::default();
        let mut pstatus: i32 = -1;
        let prom_guard = effect::effect_drop_guard! {
            value: unsafe {
                effect_web_prometheus_start(
                    rt_ptr,
                    &raw const tokio_rt.shared,
                    &raw const prom_cfg,
                    &raw mut bound,
                    &raw mut pstatus,
                )
            },
            cleanup: |ptr: *mut WebPrometheusHost| {
                unsafe { effect_web_prometheus_stop(ptr) };
                unsafe { effect_web_prometheus_destroy(ptr) };
            },
        };
        let prom_ptr = *prom_guard;
        assert_eq!(pstatus, WebStatus::Ok.as_i32());
        assert!(!prom_ptr.is_null());
        assert!(bound.port > 0);

        let cname = MojoSlice::from_bytes(b"exact_floor_hits_total");
        let chelp = MojoSlice::from_bytes(b"Exact floor counter");
        assert_eq!(
            unsafe {
                effect_web_prometheus_inc_counter(prom_ptr, &raw const cname, &raw const chelp, 5)
            },
            WebStatus::Ok.as_i32()
        );

        let [b0, b1, b2, b3, ..] = bound.ip_bytes;
        let sock = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(b0, b1, b2, b3)), bound.port);
        let scrape_rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        scrape_rt.block_on(async {
            let (st, _, body) = raw_http_request(
                sock,
                b"GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            )
            .await?;
            assert_eq!(st, 200);
            assert!(String::from_utf8(body)?.contains("exact_floor_hits_total 5"));
            Ok::<(), Box<dyn std::error::Error>>(())
        })?;

        drop(prom_guard);
        drop(tokio_rt);
        assert_eq!(tokio_alloc.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }

    #[test]
    #[cfg_attr(not(feature = "prometheus"), allow(clippy::unnecessary_wraps))]
    fn test_exact_floor_ffi_regional_handles_and_zero_leak() -> TestResult {
        let mut cap = test_prom_capacities(4, 32 * 1024, 32, 64);
        cap.method_override_form_bytes = 4096;
        cap.method_override_form_fields = 16;
        cap.max_csp_header_bytes = 2048;
        cap.max_concurrent_requests = 16;
        cap.diagnostics_concurrency = 1;

        let mut demand = WebDemand::default();
        assert_eq!(
            unsafe { effect_web_query_demand(&raw const cap, &raw mut demand) },
            WebStatus::Ok.as_i32()
        );

        let exact_budget = WebSegmentBudget {
            total_segment_bytes: demand.min_total_segment_bytes,
            alignment: demand.required_alignment,
            host_ext_bytes: demand.min_host_ext_bytes,
            prometheus_out_bytes: demand.min_prometheus_out_bytes,
        };
        let web_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: demand.min_total_segment_bytes + 4096,
            drops: AtomicUsize::new(0),
        });
        let vtable = make_vtable(&web_alloc);
        let mut status: i32 = -1;
        let rt_guard = effect::effect_drop_guard! {
            value: unsafe {
                effect_web_runtime_create(
                    &raw const vtable,
                    &raw const cap,
                    &raw const exact_budget,
                    &raw mut status,
                )
            },
            cleanup: |ptr: *mut WebRuntimeHandle| {
                unsafe { effect_web_runtime_destroy(ptr) };
            },
        };
        let rt_ptr = *rt_guard;
        assert_eq!(status, WebStatus::Ok.as_i32());
        assert!(!rt_ptr.is_null());

        let mut report = WebMemoryReport::default();
        assert_eq!(
            unsafe { effect_web_memory_report(rt_ptr, &raw mut report) },
            WebStatus::Ok.as_i32()
        );
        assert!(report.host_ext.active_bytes > 0);
        let baseline_active = report.host_ext.active_bytes;

        let mut diag = WebProcessDiagnostics::default();
        assert_eq!(
            unsafe { effect_web_diagnostics_process(rt_ptr, &raw mut diag) },
            WebStatus::Ok.as_i32()
        );
        assert_eq!(diag.process_id, std::process::id());

        #[cfg(feature = "otel")]
        let mut ext_list = AsgiExtensionList::new();
        #[cfg(feature = "otel")]
        {
            let otel_rc = unsafe {
                effect_web_ensure_otel_backend(
                    rt_ptr.cast::<c_void>(),
                    core::ptr::from_mut(&mut ext_list).cast::<c_void>(),
                )
            };
            assert_eq!(otel_rc, WebStatus::Ok.as_i32());
            assert!(ext_list.otel_backend().is_some());
        }

        #[cfg(feature = "prometheus")]
        run_exact_floor_prometheus_ffi_check(rt_ptr, &cap)?;

        #[cfg(feature = "otel")]
        drop(ext_list);

        assert_eq!(
            unsafe { effect_web_memory_report(rt_ptr, &raw mut report) },
            WebStatus::Ok.as_i32()
        );
        assert_eq!(report.host_ext.active_bytes, baseline_active);
        assert_eq!(report.prometheus_out.active_bytes, 0);

        drop(rt_guard);
        assert_eq!(web_alloc.active_bytes.load(Ordering::Acquire), 0);
        assert_eq!(web_alloc.drops.load(Ordering::Acquire), 1);
        Ok(())
    }

    #[cfg(feature = "prometheus")]
    #[test]
    fn test_prometheus_bounded_collector_table_enforcement() -> TestResult {
        let tokio_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 16 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let web_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 16 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let tokio_rt = create_standalone_tokio(&tokio_alloc)?;

        let collector_limit = 8u32;
        let max_name_bytes = 32u32;
        let cap = test_prom_capacities(2, 4096, collector_limit, max_name_bytes);
        let demand = compute_web_demand(&cap)?;
        let budget = WebSegmentBudget {
            total_segment_bytes: demand.min_total_segment_bytes,
            alignment: demand.required_alignment,
            host_ext_bytes: demand.min_host_ext_bytes,
            prometheus_out_bytes: demand.min_prometheus_out_bytes,
        };
        let web_rt = WebRuntimeHandle::create(make_vtable(&web_alloc), cap, budget)
            .map_err(|st| format!("create failed: {st:?}"))?;
        let prom_cfg = test_prom_host_config("127.0.0.1:0".parse()?, "/metrics", &cap)?;
        let prom = WebPrometheusHost::start(
            Arc::clone(web_rt.memory()),
            tokio_rt
                .shared
                .try_clone()
                .map_err(|st| format!("try_clone failed: {st:?}"))?,
            &prom_cfg,
        )
        .map_err(|st| format!("start failed: {st:?}"))?;

        // Oversized metric name exceeding `max_metric_name_bytes` returns `MemoryTooLarge`.
        let too_long = "m".repeat(usize::try_from(max_name_bytes)? + 1);
        assert!(matches!(
            prom.inc_counter(&too_long, "Too long", 1),
            Err(WebStatus::MemoryTooLarge)
        ));

        for i in 0..collector_limit {
            let name = format!("bounded_counter_{i}");
            prom.inc_counter(&name, "Bounded test counter", 1)
                .map_err(|st| format!("inc_counter failed: {st:?}"))?;
        }
        prom.inc_counter("bounded_counter_0", "Bounded test counter", 2)
            .map_err(|st| format!("inc_counter existing failed: {st:?}"))?;
        assert!(matches!(
            prom.inc_counter("bounded_counter_overflow", "Overflow", 1),
            Err(WebStatus::MemoryNoSlot)
        ));

        prom.stop_blocking();
        drop(prom);
        assert_eq!(web_rt.memory_report()?.host_ext.active_bytes, 0);
        drop(web_rt);
        drop(tokio_rt);
        assert_eq!(web_alloc.active_bytes.load(Ordering::Acquire), 0);
        assert_eq!(tokio_alloc.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }

    #[cfg(feature = "prometheus")]
    #[test]
    fn test_prometheus_host_drains_on_host_cancellation_and_unwind() -> TestResult {
        let tokio_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 16 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let web_alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 16 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let cap = test_prom_capacities(2, 4096, 8, 32);
        let demand = compute_web_demand(&cap)?;
        let budget = WebSegmentBudget {
            total_segment_bytes: demand.min_total_segment_bytes,
            alignment: demand.required_alignment,
            host_ext_bytes: demand.min_host_ext_bytes,
            prometheus_out_bytes: demand.min_prometheus_out_bytes,
        };

        // 1. Triggering `tokio.cancellation.request()` WITHOUT `stop_blocking()` drains cleanly.
        {
            let tokio_rt = create_standalone_tokio(&tokio_alloc)?;
            let web_rt = WebRuntimeHandle::create(make_vtable(&web_alloc), cap, budget)
                .map_err(|st| format!("create failed: {st:?}"))?;
            let prom_cfg = test_prom_host_config("127.0.0.1:0".parse()?, "/metrics", &cap)?;
            let prom = WebPrometheusHost::start(
                Arc::clone(web_rt.memory()),
                tokio_rt
                    .shared
                    .try_clone()
                    .map_err(|st| format!("try_clone failed: {st:?}"))?,
                &prom_cfg,
            )
            .map_err(|st| format!("start failed: {st:?}"))?;

            let _ = tokio_rt.shared.cancellation.request();
            drop(tokio_rt);
            drop(prom);
            assert_eq!(web_rt.memory_report()?.host_ext.active_bytes, 0);
            drop(web_rt);
        }
        assert_eq!(web_alloc.active_bytes.load(Ordering::Acquire), 0);
        assert_eq!(tokio_alloc.active_bytes.load(Ordering::Acquire), 0);

        // 2. Unwinding mid-test before manual `effect_web_prometheus_stop` drains cleanly via guard.
        let prom_cfg = test_prom_abi_config(&cap)?;
        let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let vtable = make_vtable(&web_alloc);
            let mut status: i32 = -1;
            let rt_guard = effect::effect_drop_guard! {
                value: unsafe {
                    effect_web_runtime_create(
                        &raw const vtable,
                        &raw const cap,
                        &raw const budget,
                        &raw mut status,
                    )
                },
                cleanup: |ptr: *mut WebRuntimeHandle| {
                    unsafe { effect_web_runtime_destroy(ptr) };
                },
            };
            assert_eq!(status, WebStatus::Ok.as_i32());

            let Ok(tokio_rt) = create_standalone_tokio(&tokio_alloc) else {
                assert_eq!(0usize, 1usize, "failed to create standalone tokio");
                return;
            };
            let mut bound = WebBoundAddr::default();
            let mut pstatus: i32 = -1;
            let _prom_guard = effect::effect_drop_guard! {
                value: unsafe {
                    effect_web_prometheus_start(
                        *rt_guard,
                        &raw const tokio_rt.shared,
                        &raw const prom_cfg,
                        &raw mut bound,
                        &raw mut pstatus,
                    )
                },
                cleanup: |ptr: *mut WebPrometheusHost| {
                    unsafe { effect_web_prometheus_stop(ptr) };
                    unsafe { effect_web_prometheus_destroy(ptr) };
                },
            };
            assert_eq!(pstatus, WebStatus::Ok.as_i32());
            assert_eq!(0usize, 1usize, "simulated assertion failure before stop");
        }));
        assert!(unwound.is_err());
        assert_eq!(web_alloc.active_bytes.load(Ordering::Acquire), 0);
        assert_eq!(tokio_alloc.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }

    fn build_nonced_csp_directives() -> ([WebCspSource; 1], [WebCspSource; 2], [WebCspDirective; 2])
    {
        let self_src = WebCspSource {
            value: MojoSlice::empty(),
            kind: CSP_SRC_SELF,
            pad0: [0; 7],
        };
        let nonce_src = WebCspSource {
            value: MojoSlice::empty(),
            kind: CSP_SRC_NONCE,
            pad0: [0; 7],
        };
        let default_srcs = [self_src];
        let script_srcs = [self_src, nonce_src];
        let dirs = [
            WebCspDirective {
                sources: core::ptr::null(),
                source_count: default_srcs.len(),
                directive_id: CSP_DIR_DEFAULT_SRC,
                pad0: [0; 7],
            },
            WebCspDirective {
                sources: core::ptr::null(),
                source_count: script_srcs.len(),
                directive_id: CSP_DIR_SCRIPT_SRC,
                pad0: [0; 7],
            },
        ];
        (default_srcs, script_srcs, dirs)
    }

    fn start_test_host_and_bound(
        asgi_rt: &AsgiRustRuntime,
        asgi_cap: AsgiHostCapacities,
        ext_list: &AsgiExtensionList,
    ) -> TestResult<(AsgiRustHost, SocketAddr)> {
        let app_vtable = AsgiAppVTable {
            app_ctx: core::ptr::null_mut(),
            start: dummy_start,
            poll: dummy_poll,
            cancel: dummy_cancel,
            destroy: dummy_destroy,
            fast_sync: Some(test_fast_sync_handler),
        };
        let bind_addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0);
        let host = AsgiRustHost::start(
            asgi_rt,
            asgi_cap,
            app_vtable,
            bind_addr,
            Arc::from([]),
            ext_list,
            core::ptr::null_mut(),
            noop_wake,
        )
        .map_err(|st| format!("AsgiRustHost::start failed: {st:?}"))?;
        let mut bound_abi = AsgiBoundAddr::default();
        loop {
            let st = host.poll_ready(&mut bound_abi);
            if st == AsgiStatus::Ok {
                break;
            }
            assert_eq!(st, AsgiStatus::Pending);
            std::thread::sleep(Duration::from_millis(5));
        }
        let ip_slice = bound_abi
            .ip_bytes
            .get(..bound_abi.ip_len)
            .ok_or("invalid bound ip_len")?;
        let bound = SocketAddr::new(
            core::str::from_utf8(ip_slice)?.parse::<IpAddr>()?,
            bound_abi.port,
        );
        Ok((host, bound))
    }

    fn shutdown_test_host(host: AsgiRustHost) {
        host.request_shutdown();
        while host.poll_shutdown(core::ptr::null_mut(), noop_wake) == AsgiStatus::Pending {
            std::thread::sleep(Duration::from_millis(5));
        }
        drop(host);
    }

    fn create_exact_floor_web_runtime(
        alloc_state: &Arc<TrackedAlloc>,
        cap: WebCapacities,
    ) -> TestResult<WebRuntimeHandle> {
        let demand = compute_web_demand(&cap)?;
        let budget = WebSegmentBudget {
            total_segment_bytes: demand.min_total_segment_bytes,
            alignment: demand.required_alignment,
            host_ext_bytes: demand.min_host_ext_bytes,
            prometheus_out_bytes: demand.min_prometheus_out_bytes,
        };
        WebRuntimeHandle::create(make_vtable(alloc_state), cap, budget)
            .map_err(|st| format!("WebRuntimeHandle::create failed: {st:?}").into())
    }

    fn verify_exact_floor_auth_admission_runtime_ffi(
        queued_cap: WebCapacities,
        queued_demand: WebDemand,
    ) {
        use crate::abi::WebAuthAdmissionConfig;

        let alloc = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: queued_demand.min_total_segment_bytes + 4096,
            drops: AtomicUsize::new(0),
        });
        let budget = WebSegmentBudget {
            total_segment_bytes: queued_demand.min_total_segment_bytes,
            alignment: queued_demand.required_alignment,
            host_ext_bytes: queued_demand.min_host_ext_bytes,
            prometheus_out_bytes: queued_demand.min_prometheus_out_bytes,
        };
        let vtable = make_vtable(&alloc);
        let mut status: i32 = -1;
        let rt_guard = effect::effect_drop_guard! {
            value: unsafe {
                effect_web_runtime_create(
                    &raw const vtable,
                    &raw const queued_cap,
                    &raw const budget,
                    &raw mut status,
                )
            },
            cleanup: |ptr: *mut WebRuntimeHandle| {
                unsafe { effect_web_runtime_destroy(ptr) };
            },
        };
        assert_eq!(status, WebStatus::Ok.as_i32());

        let mut ext_list = AsgiExtensionList::new();
        let adm_sec_cfg = WebSecurityConfig {
            auth_admission: WebAuthAdmissionConfig {
                auth_max_in_flight: 4,
                auth_queue_limit: 2,
            },
            ..WebSecurityConfig::default()
        };
        assert_eq!(
            unsafe {
                effect_web_install_asgi_hook(
                    core::ptr::from_mut(&mut ext_list).cast::<c_void>(),
                    &raw const adm_sec_cfg,
                )
            },
            WebStatus::Configuration.as_i32()
        );
        assert_eq!(
            unsafe {
                effect_web_install_asgi_hook_with_runtime(
                    *rt_guard,
                    core::ptr::from_mut(&mut ext_list).cast::<c_void>(),
                    &raw const adm_sec_cfg,
                )
            },
            WebStatus::Ok.as_i32()
        );

        drop(ext_list);
        drop(rt_guard);
        assert_eq!(alloc.active_bytes.load(Ordering::Acquire), 0);
    }

    #[test]
    fn test_web_demand_exports_hook_csp_method_override_and_auth_admission() -> TestResult {
        use asgi_server::extension_hooks::{AsgiBridgeEnv, AsgiBridgeError};
        use effect_server_web::application::Web;

        let expected_hook = Web::<(), AsgiBridgeError, AsgiBridgeEnv>::prepared_hook_demand()?;
        let base_cap = WebCapacities {
            method_override_form_bytes: 2048,
            method_override_form_fields: 8,
            max_csp_header_bytes: 192,
            max_concurrent_requests: 16,
            diagnostics_concurrency: 1,
            ..WebCapacities::default()
        };
        let base_demand = compute_web_demand(&base_cap)?;
        assert_eq!(
            base_demand.hook_startup_recipe_frames,
            expected_hook.startup_recipe_frames
        );
        assert_eq!(
            base_demand.hook_per_request_recipe_frames,
            expected_hook.per_request_recipe_frames
        );
        assert_eq!(
            base_demand.hook_recipe_frame_bytes,
            expected_hook.recipe_frame_layout.size()
        );
        assert_eq!(
            base_demand.hook_recipe_frame_align,
            expected_hook.recipe_frame_layout.align()
        );
        assert_eq!(
            base_demand.hook_work_frame_bytes,
            expected_hook.work_frame_layout.size()
        );
        assert_eq!(
            base_demand.hook_work_frame_align,
            expected_hook.work_frame_layout.align()
        );
        assert!(base_demand.method_override_form_bytes > 0);
        assert_eq!(base_demand.csp_response_header_bytes, 192);
        assert!(base_demand.csp_response_header_pool_bytes > 16 * 192);
        assert_eq!(base_demand.auth_admission_bytes, 0);

        let admitted_cap = WebCapacities {
            auth_max_in_flight: 4,
            auth_queue_limit: 0,
            ..base_cap
        };
        let admitted_demand = compute_web_demand(&admitted_cap)?;
        assert!(admitted_demand.auth_admission_bytes > 0);
        assert!(admitted_demand.min_host_ext_bytes > base_demand.min_host_ext_bytes);

        let queued_cap = WebCapacities {
            auth_max_in_flight: 4,
            auth_queue_limit: 2,
            ..base_cap
        };
        let mut queued_demand = WebDemand::default();
        assert_eq!(
            unsafe { effect_web_query_demand(&raw const queued_cap, &raw mut queued_demand) },
            WebStatus::Ok.as_i32()
        );
        assert!(queued_demand.auth_admission_bytes > admitted_demand.auth_admission_bytes);
        assert!(queued_demand.min_host_ext_bytes > admitted_demand.min_host_ext_bytes);

        let bad_queue_cap = WebCapacities {
            auth_max_in_flight: 0,
            auth_queue_limit: 2,
            ..WebCapacities::default()
        };
        assert!(matches!(
            compute_web_demand(&bad_queue_cap),
            Err(MemoryError::InvalidLayout)
        ));
        let bad_csp_cap = WebCapacities {
            max_csp_header_bytes: 128,
            max_concurrent_requests: 0,
            ..WebCapacities::default()
        };
        assert!(matches!(
            compute_web_demand(&bad_csp_cap),
            Err(MemoryError::InvalidLayout)
        ));

        verify_exact_floor_auth_admission_runtime_ffi(queued_cap, queued_demand);
        Ok(())
    }

    type HttpWireResponse = (u16, Vec<(String, String)>, Vec<u8>);

    fn run_prepared_csp_wire_probe(
        rt: &tokio::runtime::Runtime,
        alloc_state: &Arc<TrackedAlloc>,
        asgi_cap: AsgiHostCapacities,
        sec_cfg: &WebSecurityConfig,
        response_header_bytes: usize,
        raw_req: &[u8],
    ) -> TestResult<HttpWireResponse> {
        use asgi_server::extension_hooks::EndpointBytePoolConfig;

        let asgi_rt = create_test_asgi_runtime(alloc_state, &asgi_cap)?;
        #[cfg(feature = "otel")]
        let otel_web_rt = create_exact_floor_web_runtime(alloc_state, WebCapacities::default())?;
        let mut ext_list = AsgiExtensionList::new();
        #[cfg(feature = "otel")]
        crate::hook::ensure_otel_backend(otel_web_rt.memory(), &mut ext_list)?;
        ext_list.set_endpoint_byte_pools(EndpointBytePoolConfig {
            response_header_buffers: 8,
            response_header_bytes,
            ..EndpointBytePoolConfig::default()
        });
        assert_eq!(
            unsafe {
                effect_web_install_asgi_hook(
                    core::ptr::from_mut(&mut ext_list).cast::<c_void>(),
                    sec_cfg,
                )
            },
            WebStatus::Ok.as_i32()
        );
        let (host, bound) = start_test_host_and_bound(&asgi_rt, asgi_cap, &ext_list)?;
        let response = rt.block_on(raw_http_request(bound, raw_req))?;
        shutdown_test_host(host);
        drop(ext_list);
        drop(asgi_rt);
        #[cfg(feature = "otel")]
        drop(otel_web_rt);
        Ok(response)
    }

    fn verify_csp_sizing_and_pool_validation(
        dirs: &[WebCspDirective],
        sec_cfg: &WebSecurityConfig,
    ) -> TestResult<usize> {
        use crate::abi::WEB_HEX_NONCE_BYTES;
        use asgi_server::extension_hooks::EndpointBytePoolConfig;

        let mut exact_csp_bytes: usize = 0;
        assert_eq!(
            unsafe {
                effect_web_csp_prepared_header_bytes(
                    dirs.as_ptr(),
                    dirs.len(),
                    WEB_HEX_NONCE_BYTES,
                    &raw mut exact_csp_bytes,
                )
            },
            WebStatus::Ok.as_i32()
        );
        let expected_len =
            "default-src 'self'; script-src 'self' 'nonce-'".len() + WEB_HEX_NONCE_BYTES;
        assert_eq!(exact_csp_bytes, expected_len);

        let mut bad_bytes: usize = 0;
        assert_eq!(
            unsafe {
                effect_web_csp_prepared_header_bytes(
                    dirs.as_ptr(),
                    dirs.len(),
                    0,
                    &raw mut bad_bytes,
                )
            },
            WebStatus::Configuration.as_i32()
        );

        let parsed = unsafe { ParsedWebSecurityConfig::from_abi(sec_cfg) }
            .map_err(|st| format!("from_abi failed: {st:?}"))?;
        assert_eq!(parsed.csp_prepared_header_bytes()?, exact_csp_bytes);

        parsed.validate_endpoint_byte_pools(None)?;
        parsed.validate_endpoint_byte_pools(Some(EndpointBytePoolConfig {
            response_header_buffers: 8,
            response_header_bytes: exact_csp_bytes,
            ..EndpointBytePoolConfig::default()
        }))?;
        assert!(matches!(
            parsed.validate_endpoint_byte_pools(Some(EndpointBytePoolConfig {
                response_header_buffers: 8,
                response_header_bytes: exact_csp_bytes - 1,
                ..EndpointBytePoolConfig::default()
            })),
            Err(effect_server_web::WebError::Memory(
                MemoryError::ValueTooLarge { .. }
            ))
        ));
        assert!(matches!(
            parsed.validate_endpoint_byte_pools(Some(EndpointBytePoolConfig {
                response_header_buffers: 8,
                response_header_bytes: 0,
                ..EndpointBytePoolConfig::default()
            })),
            Err(effect_server_web::WebError::Configuration(_))
        ));
        Ok(exact_csp_bytes)
    }

    #[test]
    fn test_prepared_csp_header_zero_heap_and_undersized_503() -> TestResult {
        let (default_srcs, script_srcs, mut dirs) = build_nonced_csp_directives();
        if let Some(d0) = dirs.get_mut(0) {
            d0.sources = default_srcs.as_ptr();
        }
        if let Some(d1) = dirs.get_mut(1) {
            d1.sources = script_srcs.as_ptr();
        }
        let sec_cfg = WebSecurityConfig {
            nonce_enabled: 1,
            csp_enabled: 1,
            csp_directives: dirs.as_ptr(),
            csp_directive_count: dirs.len(),
            ..WebSecurityConfig::default()
        };
        let exact_csp_bytes = verify_csp_sizing_and_pool_validation(&dirs, &sec_cfg)?;

        let alloc_state = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 64 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let asgi_cap = test_asgi_capacities();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;

        let (st_ok, hdrs_ok, body_ok) = run_prepared_csp_wire_probe(
            &rt,
            &alloc_state,
            asgi_cap,
            &sec_cfg,
            exact_csp_bytes,
            b"GET /prepared-csp HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        )?;
        assert_eq!(st_ok, 200);
        let nonce = extract_nonce_from_body(&String::from_utf8(body_ok)?)?;
        let csp = hdrs_ok
            .iter()
            .find(|(k, _)| k == "content-security-policy")
            .map(|(_, v)| v.clone())
            .ok_or("missing content-security-policy")?;
        assert_eq!(csp.len(), exact_csp_bytes);
        assert!(csp.contains(&format!("'nonce-{nonce}'")));

        let (st_503, hdrs_503, _) = run_prepared_csp_wire_probe(
            &rt,
            &alloc_state,
            asgi_cap,
            &sec_cfg,
            exact_csp_bytes - 1,
            b"GET /undersized-csp HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        )?;
        assert_eq!(st_503, 503);
        assert!(
            hdrs_503
                .iter()
                .any(|(k, v)| k == "cache-control" && v == "no-store")
        );

        assert_eq!(alloc_state.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }

    fn build_admitted_security_config(
        auth_max_in_flight: u32,
        auth_queue_limit: u32,
        hold_path: &'static str,
        with_authz_csrf: bool,
        entered: &Arc<tokio::sync::Notify>,
        release: &Arc<tokio::sync::Notify>,
    ) -> TestResult<ParsedWebSecurityConfig> {
        use crate::abi::WebAuthAdmissionConfig;
        use asgi_server::extension_hooks::AsgiBridgeError;
        use effect::{effect_sync, effect_try_future};

        let sec_cfg = WebSecurityConfig {
            auth_admission: WebAuthAdmissionConfig {
                auth_max_in_flight,
                auth_queue_limit,
            },
            ..WebSecurityConfig::default()
        };
        let mut parsed = unsafe { ParsedWebSecurityConfig::from_abi(&sec_cfg) }
            .map_err(|st| format!("from_abi failed: {st:?}"))?;
        let entered_cb = Arc::clone(entered);
        let release_cb = Arc::clone(release);
        parsed.security.authentication = Some(Arc::new(move |req: effect_server::Request| {
            let path = req.uri().path().to_owned();
            let entered = Arc::clone(&entered_cb);
            let release = Arc::clone(&release_cb);
            effect_try_future! {
                once;
                body: move |_cancel| async move {
                    if path == hold_path {
                        entered.notify_one();
                        release.notified().await;
                    }
                    Ok::<bool, AsgiBridgeError>(path != "/unauth")
                },
            }
        }));
        if with_authz_csrf {
            parsed.security.authorization = Some(Arc::new(|req: effect_server::Request| {
                let allowed = req.uri().path() != "/forbidden";
                effect_sync! { body: move || allowed, }
            }));
            parsed.security.antiforgery = Some(Arc::new(|req: effect_server::Request| {
                let allowed = req.uri().path() != "/bad-csrf";
                effect_sync! { body: move || allowed, }
            }));
        }
        Ok(parsed)
    }

    fn verify_immediate_admitted_security_stages(
        rt: &tokio::runtime::Runtime,
        alloc_state: &Arc<TrackedAlloc>,
        asgi_cap: AsgiHostCapacities,
    ) -> TestResult {
        use crate::abi::WebAuthAdmissionConfig;
        use tokio::sync::Notify;

        let wcap = WebCapacities {
            max_concurrent_requests: asgi_cap.max_concurrent_requests,
            auth_max_in_flight: 1,
            auth_queue_limit: 0,
            ..WebCapacities::default()
        };
        let web_rt = create_exact_floor_web_runtime(alloc_state, wcap)?;
        let baseline_active = web_rt.memory_report()?.host_ext.active_bytes;

        let over_cfg = WebSecurityConfig {
            auth_admission: WebAuthAdmissionConfig {
                auth_max_in_flight: 2,
                auth_queue_limit: 0,
            },
            ..WebSecurityConfig::default()
        };
        let over_parsed = unsafe { ParsedWebSecurityConfig::from_abi(&over_cfg) }
            .map_err(|st| format!("from_abi failed: {st:?}"))?;
        let mut dummy_exts = AsgiExtensionList::new();
        assert!(matches!(
            install_web_asgi_hook_with_runtime(&web_rt, over_parsed, &mut dummy_exts),
            Err(WebStatus::Configuration)
        ));

        let entered = Arc::new(Notify::new());
        let release = Arc::new(Notify::new());
        let parsed = build_admitted_security_config(1, 0, "/slow", true, &entered, &release)?;
        let asgi_rt = create_test_asgi_runtime(alloc_state, &asgi_cap)?;
        let mut ext_list = AsgiExtensionList::new();
        #[cfg(feature = "otel")]
        crate::hook::ensure_otel_backend(web_rt.memory(), &mut ext_list)?;
        install_web_asgi_hook_with_runtime(&web_rt, parsed, &mut ext_list)
            .map_err(|st| format!("install_web_asgi_hook_with_runtime failed: {st:?}"))?;

        let (host, bound) = start_test_host_and_bound(&asgi_rt, asgi_cap, &ext_list)?;
        rt.block_on(async {
            let req1 = tokio::spawn(async move {
                raw_http_request(
                    bound,
                    b"GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                )
                .await
                .map(|(st, _, _)| st)
                .map_err(|e| e.to_string())
            });
            entered.notified().await;

            let (st2, h2, _) = raw_http_request(
                bound,
                b"GET /overflow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            )
            .await?;
            assert_eq!(st2, 503);
            assert!(h2.iter().any(|(k, v)| k == "cache-control" && v == "no-store"));

            release.notify_one();
            assert_eq!(req1.await??, 200);
            for (raw, expected) in [
                (
                    &b"GET /unauth HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"[..],
                    401u16,
                ),
                (
                    &b"GET /forbidden HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"[..],
                    403u16,
                ),
                (
                    &b"POST /bad-csrf HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"[..],
                    403u16,
                ),
            ] {
                assert_eq!(raw_http_request(bound, raw).await?.0, expected);
            }
            Ok::<(), Box<dyn std::error::Error>>(())
        })?;

        shutdown_test_host(host);
        drop(ext_list);
        drop(asgi_rt);
        assert_eq!(
            web_rt.memory_report()?.host_ext.active_bytes,
            baseline_active
        );
        drop(web_rt);
        Ok(())
    }

    fn verify_bounded_queue_admitted_security_stages(
        rt: &tokio::runtime::Runtime,
        alloc_state: &Arc<TrackedAlloc>,
        asgi_cap: AsgiHostCapacities,
    ) -> TestResult {
        use tokio::sync::Notify;

        let wcap = WebCapacities {
            max_concurrent_requests: asgi_cap.max_concurrent_requests,
            auth_max_in_flight: 1,
            auth_queue_limit: 1,
            ..WebCapacities::default()
        };
        let web_rt = create_exact_floor_web_runtime(alloc_state, wcap)?;
        let baseline_active = web_rt.memory_report()?.host_ext.active_bytes;

        let entered = Arc::new(Notify::new());
        let release = Arc::new(Notify::new());
        let parsed = build_admitted_security_config(1, 1, "/hold", false, &entered, &release)?;
        let asgi_rt = create_test_asgi_runtime(alloc_state, &asgi_cap)?;
        let mut ext_list = AsgiExtensionList::new();
        #[cfg(feature = "otel")]
        crate::hook::ensure_otel_backend(web_rt.memory(), &mut ext_list)?;
        install_web_asgi_hook_with_runtime(&web_rt, parsed, &mut ext_list)
            .map_err(|st| format!("install_web_asgi_hook_with_runtime failed: {st:?}"))?;

        let (host, bound) = start_test_host_and_bound(&asgi_rt, asgi_cap, &ext_list)?;
        rt.block_on(async {
            let req1 = tokio::spawn(async move {
                raw_http_request(
                    bound,
                    b"GET /hold HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                )
                .await
                .map(|(st, _, _)| st)
                .map_err(|e| e.to_string())
            });
            entered.notified().await;

            let req2 = tokio::spawn(async move {
                raw_http_request(
                    bound,
                    b"GET /queued HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                )
                .await
                .map(|(st, _, _)| st)
                .map_err(|e| e.to_string())
            });
            let mut saw_503 = false;
            for _ in 0..20 {
                tokio::time::sleep(Duration::from_millis(5)).await;
                let (st, _, _) = raw_http_request(
                    bound,
                    b"GET /overflow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                )
                .await?;
                if st == 503 {
                    saw_503 = true;
                    break;
                }
            }
            assert!(
                saw_503,
                "expected 503 once in-flight + bounded queue saturated"
            );

            release.notify_one();
            assert_eq!(req1.await??, 200);
            assert_eq!(req2.await??, 200);
            Ok::<(), Box<dyn std::error::Error>>(())
        })?;

        shutdown_test_host(host);
        drop(ext_list);
        drop(asgi_rt);
        assert_eq!(
            web_rt.memory_report()?.host_ext.active_bytes,
            baseline_active
        );
        drop(web_rt);
        Ok(())
    }

    #[test]
    fn test_admitted_security_stages_overload_503_and_queue_bounds() -> TestResult {
        use crate::abi::WebAuthAdmissionConfig;

        let bad_cfg = WebSecurityConfig {
            auth_admission: WebAuthAdmissionConfig {
                auth_max_in_flight: 0,
                auth_queue_limit: 1,
            },
            ..WebSecurityConfig::default()
        };
        assert!(matches!(
            unsafe { ParsedWebSecurityConfig::from_abi(&bad_cfg) },
            Err(WebStatus::Configuration)
        ));

        let alloc_state = Arc::new(TrackedAlloc {
            active_bytes: AtomicUsize::new(0),
            limit_bytes: 64 * 1024 * 1024,
            drops: AtomicUsize::new(0),
        });
        let asgi_cap = test_asgi_capacities();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;

        verify_immediate_admitted_security_stages(&rt, &alloc_state, asgi_cap)?;
        verify_bounded_queue_admitted_security_stages(&rt, &alloc_state, asgi_cap)?;
        assert_eq!(alloc_state.active_bytes.load(Ordering::Acquire), 0);
        Ok(())
    }
}
