//! Rust C-ABI bridge for `mpkgs/effect_server_identity` wrapping untouched
//! `crates/effect_server_identity`.
//!
//! - ZERO `#[global_allocator]` (`crate-type = ["rlib"]`).
//! - ZERO library-chosen default memory budgets: every byte comes from consumer's dedicated
//!   `Region[IdentitySegment]` validated against `effect_identity_query_demand`.
//! - Supports both store-agnostic (`--no-default-features`, in-memory) and `sqlx-turso`
//!   (sharing `mpkgs/effect_sql`'s `SqlKernel` via `SqlxIdentityStore::from_kernel`).
//! - Exposes clean Rust `pub` accessors on `IdentityBridgeHandle` & `IdentityAsgiHook` so
//!   Phase 6 (`mpkgs/effect_server_web`) and Phase 7 (`full_stack_cafe`) compose in ONE bundle.

#![allow(clippy::significant_drop_tightening)]

pub mod abi;
pub mod asgi_hook;
pub mod backend;
pub mod demand;
pub mod endpoints_bridge;
pub mod grants;
pub mod keyring;
pub mod memory;
pub mod ops;
pub mod service;

use crate::abi::{
    IdentityAsgiHookConfig, IdentityAuthRequirement, IdentityBootstrapPlan, IdentityCapacities,
    IdentityConfig, IdentityDemand, IdentityEndpointBudget, IdentityEndpointConfig,
    IdentityEndpointDemand, IdentityHeaderPair, IdentityMemoryReport, IdentityOpOutcome,
    IdentitySegmentBudget, IdentityStatus,
};
use crate::asgi_hook::{
    IdentityAsgiHook, ParsedAsgiHookConfig, compile_policy_from_requirements,
    parse_abi_requirement,
};
use crate::demand::{compute_identity_demand, compute_identity_endpoint_demand};
use crate::endpoints_bridge::IdentityEndpointsHandle;
use crate::keyring::BridgeExternalEvidence;
use crate::memory::{REGION_ID_META, volatile_zero_bytes};
use crate::ops::{IdentityOpHandle, IdentityResultBuf};
use crate::service::{
    IdentityBridgeHandle, IdentityEffect, ParsedBootstrapPlan, ParsedIdentityConfig,
};
use asgi_server::extension_hooks::AsgiExtensionList;
use effect_server_identity::native::http;
use effect_server_identity::native::identity::models::UserId;
use mojo_effect_bridge::abi::{MojoAllocatorVTable, MojoSlice, MojoWakeFn};
use mojo_effect_bridge::allocator::{VTableDropGuard, regional_as_ref, regional_from_raw};
use mojo_effect_bridge::tokio_runtime::SharedTokioHandle;
use native_interop::catch_ffi;
use std::ffi::c_void;
use std::sync::Arc;
use uuid::Uuid;

// Retain `identity_rs` feature unification (`memory` store feature); all identity types
// are imported exclusively via `effect_server_identity::native::identity::*`.
use identity_rs as _;

// ---------------------------------------------------------------------------
// Public Rust Helpers for Sibling Bundles (Phase 6 / Phase 7)
// ---------------------------------------------------------------------------

/// Expose untouched `SqlxIdentityStore::migration_step()` for composing Identity tables
/// alongside application tables in ONE `_sqlx_migrations` `MigrationCatalog`.
#[cfg(feature = "sqlx-turso")]
pub fn sqlx_migration_step() -> effect_sql::MigrationStep {
    effect_server_identity::SqlxIdentityStore::migration_step()
}

/// Attach `IdentityAsgiHook` to a live `AsgiExtensionList` directly from Rust.
///
/// # Errors
/// Returns `IdentityStatus` if retaining regional recipe construction storage fails.
pub fn install_identity_asgi_hook(
    handle: &IdentityBridgeHandle,
    list: &mut AsgiExtensionList,
    config: &ParsedAsgiHookConfig,
) -> Result<(), IdentityStatus> {
    let hook = IdentityAsgiHook::new(Arc::clone(handle.inner()), config)?;
    list.push(Arc::new(hook));
    Ok(())
}

/// Attach a pre-assembled D19 `IdentityEndpointsHandle` to a live `AsgiExtensionList` from Rust.
pub fn install_identity_endpoints_hook(
    endpoints: &IdentityEndpointsHandle,
    list: &mut AsgiExtensionList,
) {
    endpoints.install_onto(list);
}

// ---------------------------------------------------------------------------
// Internal FFI Slice / Header Helpers
// ---------------------------------------------------------------------------

unsafe fn slice_to_string(s: *const MojoSlice) -> Result<String, IdentityStatus> {
    if s.is_null() {
        return Ok(String::new());
    }
    // SAFETY: caller guarantees `s` is readable.
    let bytes = unsafe { (*s).as_bytes() }.ok_or(IdentityStatus::Invalid)?;
    core::str::from_utf8(bytes)
        .map(str::to_owned)
        .map_err(|_| IdentityStatus::Invalid)
}

unsafe fn slice_to_bytes(s: *const MojoSlice) -> Result<Vec<u8>, IdentityStatus> {
    if s.is_null() {
        return Ok(Vec::new());
    }
    // SAFETY: caller guarantees `s` is readable.
    let bytes = unsafe { (*s).as_bytes() }.ok_or(IdentityStatus::Invalid)?;
    Ok(bytes.to_vec())
}

unsafe fn headers_from_ffi(
    pairs: *const IdentityHeaderPair,
    count: usize,
) -> Result<http::HeaderMap, IdentityStatus> {
    let mut map = http::HeaderMap::new();
    if count == 0 {
        return Ok(map);
    }
    if pairs.is_null() {
        return Err(IdentityStatus::Invalid);
    }
    // SAFETY: caller guarantees `pairs` holds `count` valid header pairs.
    let slice = unsafe { core::slice::from_raw_parts(pairs, count) };
    for pair in slice {
        // SAFETY: caller guarantees slice backing memory is readable.
        let name_bytes = unsafe { pair.name.as_bytes() }.ok_or(IdentityStatus::Invalid)?;
        // SAFETY: caller guarantees slice backing memory is readable.
        let val_bytes = unsafe { pair.value.as_bytes() }.ok_or(IdentityStatus::Invalid)?;
        let name = http::HeaderName::from_bytes(name_bytes).map_err(|_| IdentityStatus::Invalid)?;
        let val = http::HeaderValue::from_bytes(val_bytes).map_err(|_| IdentityStatus::Invalid)?;
        map.append(name, val);
    }
    Ok(map)
}

const unsafe fn uuid_from_ptr(ptr: *const u8) -> Result<Uuid, IdentityStatus> {
    if ptr.is_null() {
        return Err(IdentityStatus::Invalid);
    }
    // SAFETY: caller guarantees `ptr` points to 16 readable bytes.
    let bytes: [u8; 16] = unsafe { core::ptr::read(ptr.cast::<[u8; 16]>()) };
    Ok(Uuid::from_bytes(bytes))
}

unsafe fn user_id_from_ptr(ptr: *const u8) -> Result<UserId, IdentityStatus> {
    let uid = unsafe { uuid_from_ptr(ptr) }?;
    UserId::parse(uid.to_string()).map_err(|_| IdentityStatus::Invalid)
}

const unsafe fn opt_uuid_from_ptr(ptr: *const u8) -> Option<Uuid> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: caller guarantees `ptr` points to 16 readable bytes when non-null.
    let bytes: [u8; 16] = unsafe { core::ptr::read(ptr.cast::<[u8; 16]>()) };
    let u = Uuid::from_bytes(bytes);
    if u.is_nil() { None } else { Some(u) }
}

const unsafe fn write_status(out_status: *mut i32, st: IdentityStatus) {
    if !out_status.is_null() {
        // SAFETY: caller guarantees `out_status` is writable.
        unsafe { out_status.write(st.as_i32()) };
    }
}

fn catch_ffi_status(body: impl FnOnce() -> Result<i32, &'static str>) -> i32 {
    if let Some(status) = catch_ffi(body) {
        return status;
    }
    IdentityStatus::Defect.as_i32()
}

fn catch_ffi_ptr<T>(
    out_status: *mut i32,
    body: impl FnOnce() -> Result<*mut T, &'static str>,
) -> *mut T {
    if let Some(ptr) = catch_ffi(body) {
        return ptr;
    }
    // SAFETY: null-checked inside helper.
    unsafe { write_status(out_status, IdentityStatus::Defect) };
    core::ptr::null_mut()
}

fn spawn_effect_op(
    handle: *const IdentityBridgeHandle,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
    build: impl FnOnce(&service::IdentityBridgeInner) -> IdentityEffect,
) -> *mut IdentityOpHandle {
    catch_ffi_ptr(out_status, || {
        // SAFETY: caller guarantees `handle` is null or a live regional `IdentityBridgeHandle`.
        let Some(bridge) = (unsafe { regional_as_ref::<IdentityBridgeHandle>(handle.cast()) })
        else {
            // SAFETY: null-checked inside helper.
            unsafe { write_status(out_status, IdentityStatus::Invalid) };
            return Ok(core::ptr::null_mut());
        };
        let inner = Arc::clone(bridge.inner());
        let program = build(&inner);
        let op = match IdentityOpHandle::spawn_effect(&inner, wake_ctx, wake_fn, program) {
            Ok(op) => op,
            Err(st) => {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, st) };
                return Ok(core::ptr::null_mut());
            }
        };
        match inner.into_regional(op, REGION_ID_META) {
            Ok(raw) => {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, IdentityStatus::Ok) };
                Ok(raw)
            }
            Err(st) => {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, st) };
                Ok(core::ptr::null_mut())
            }
        }
    })
}

// ---------------------------------------------------------------------------
// 1. Demand Calculator & Cryptographic Byte Zeroing
// ---------------------------------------------------------------------------

/// Compute exact checked minimum physical byte floors for all 6 Identity partitions.
///
/// # Safety
/// `capacities` and `out_demand` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_query_demand(
    capacities: *const IdentityCapacities,
    out_demand: *mut IdentityDemand,
) -> i32 {
    catch_ffi_status(|| {
        if capacities.is_null() || out_demand.is_null() {
            return Ok(IdentityStatus::Invalid.as_i32());
        }
        // SAFETY: validated non-null pointers.
        let cap = unsafe { *capacities };
        match compute_identity_demand(&cap) {
            Ok(demand) => {
                // SAFETY: caller supplied writable `out_demand`.
                unsafe { out_demand.write(demand) };
                Ok(IdentityStatus::Ok.as_i32())
            }
            Err(err) => Ok(IdentityStatus::from_memory(err).as_i32()),
        }
    })
}

/// Volatile-zero `len` bytes starting at `ptr` (immune to LLVM `-O3` DSE).
///
/// # Safety
/// `ptr` must be valid for `len` writable bytes (or `len == 0`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_zeroize_bytes(ptr: *mut u8, len: usize) {
    let _ = catch_ffi(|| {
        // SAFETY: forwarded to volatile zeroing helper.
        unsafe { volatile_zero_bytes(ptr, len) };
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 2. Lifecycle, SQLx Migration Info & Memory Telemetry
// ---------------------------------------------------------------------------

/// Create a store-agnostic in-memory `IdentityBridgeHandle` inside consumer's `Region[IdentitySegment]`.
///
/// # Safety
/// All pointer arguments must be valid and non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_create_memory(
    vtable: *const MojoAllocatorVTable,
    shared_tokio: *const SharedTokioHandle,
    capacities: *const IdentityCapacities,
    budget: *const IdentitySegmentBudget,
    config: *const IdentityConfig,
    out_status: *mut i32,
) -> *mut IdentityBridgeHandle {
    catch_ffi_ptr(out_status, || {
        if vtable.is_null() {
            // SAFETY: null-checked inside helper.
            unsafe { write_status(out_status, IdentityStatus::Invalid) };
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: caller transferred vtable ownership; guard runs `drop_ctx` on every early error.
        let vtable_guard = VTableDropGuard::new(unsafe { *vtable });
        if shared_tokio.is_null() || capacities.is_null() || budget.is_null() || config.is_null() {
            // SAFETY: null-checked inside helper.
            unsafe { write_status(out_status, IdentityStatus::Invalid) };
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: validated non-null pointers.
        let (cap, bdg, raw_cfg) = unsafe { (*capacities, *budget, *config) };
        // SAFETY: caller guarantees `shared_tokio` is live.
        let Ok(tokio) = (unsafe { &*shared_tokio }).try_clone() else {
            // SAFETY: null-checked inside helper.
            unsafe { write_status(out_status, IdentityStatus::MemoryClosed) };
            return Ok(core::ptr::null_mut());
        };
        let parsed = match ParsedIdentityConfig::from_abi(&raw_cfg) {
            Ok(p) => p,
            Err(st) => {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, st) };
                return Ok(core::ptr::null_mut());
            }
        };
        match IdentityBridgeHandle::create_memory(vtable_guard.disarm(), tokio, cap, bdg, parsed) {
            Ok(h) => {
                let inner = Arc::clone(h.inner());
                match inner.into_regional(h, REGION_ID_META) {
                    Ok(raw) => {
                        // SAFETY: null-checked inside helper.
                        unsafe { write_status(out_status, IdentityStatus::Ok) };
                        Ok(raw)
                    }
                    Err(st) => {
                        // SAFETY: null-checked inside helper.
                        unsafe { write_status(out_status, st) };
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
}

/// Create a SQLx-backed `IdentityBridgeHandle` sharing an existing `effect_sql::SqlKernel`
/// (`sql_kernel_ptr` returned by `effect_sql_client_kernel_ptr`).
///
/// # Safety
/// All pointer arguments must be valid; `sql_kernel_ptr` must be a live `*const SqlKernel`.
#[unsafe(no_mangle)]
#[allow(clippy::missing_const_for_fn)]
pub unsafe extern "C" fn effect_identity_create_from_sql_kernel(
    vtable: *const MojoAllocatorVTable,
    shared_tokio: *const SharedTokioHandle,
    sql_kernel_ptr: *const c_void,
    capacities: *const IdentityCapacities,
    budget: *const IdentitySegmentBudget,
    config: *const IdentityConfig,
    out_status: *mut i32,
) -> *mut IdentityBridgeHandle {
    #[cfg(not(feature = "sqlx-turso"))]
    {
        if !vtable.is_null() {
            // SAFETY: caller transferred vtable ownership; release its bridge ctx cleanly.
            let _guard = VTableDropGuard::new(unsafe { *vtable });
        }
        let _ = (shared_tokio, sql_kernel_ptr, capacities, budget, config);
        // SAFETY: null-checked inside helper.
        unsafe { write_status(out_status, IdentityStatus::UnsupportedFeature) };
        core::ptr::null_mut()
    }
    #[cfg(feature = "sqlx-turso")]
    {
        catch_ffi_ptr(out_status, || {
            if vtable.is_null() {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, IdentityStatus::Invalid) };
                return Ok(core::ptr::null_mut());
            }
            // SAFETY: caller transferred vtable ownership; guard runs `drop_ctx` on every early error.
            let vtable_guard = VTableDropGuard::new(unsafe { *vtable });
            if shared_tokio.is_null()
                || sql_kernel_ptr.is_null()
                || capacities.is_null()
                || budget.is_null()
                || config.is_null()
            {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, IdentityStatus::Invalid) };
                return Ok(core::ptr::null_mut());
            }
            // SAFETY: validated non-null pointers.
            let (cap, bdg, raw_cfg) = unsafe { (*capacities, *budget, *config) };
            // SAFETY: caller guarantees `shared_tokio` is live.
            let Ok(tokio) = (unsafe { &*shared_tokio }).try_clone() else {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, IdentityStatus::MemoryClosed) };
                return Ok(core::ptr::null_mut());
            };
            // SAFETY: caller passes the exact `&effect_sql::kernel::SqlKernel` pointer from
            // `effect_sql_client_kernel_ptr` within the unified Rust bundle.
            let kernel =
                unsafe { &*sql_kernel_ptr.cast::<effect_sql::kernel::SqlKernel>() }.clone();
            let parsed = match ParsedIdentityConfig::from_abi(&raw_cfg) {
                Ok(p) => p,
                Err(st) => {
                    // SAFETY: null-checked inside helper.
                    unsafe { write_status(out_status, st) };
                    return Ok(core::ptr::null_mut());
                }
            };
            match IdentityBridgeHandle::create_from_sql_kernel(
                vtable_guard.disarm(),
                tokio,
                kernel,
                cap,
                bdg,
                parsed,
            ) {
                Ok(h) => {
                    let inner = Arc::clone(h.inner());
                    match inner.into_regional(h, REGION_ID_META) {
                        Ok(raw) => {
                            // SAFETY: null-checked inside helper.
                            unsafe { write_status(out_status, IdentityStatus::Ok) };
                            Ok(raw)
                        }
                        Err(st) => {
                            // SAFETY: null-checked inside helper.
                            unsafe { write_status(out_status, st) };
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
    }
}

/// Export untouched `SqlxIdentityStore::migration_step()` metadata (`version`, `name`, `up_sql`).
///
/// Returns `'static` read-only slices so Mojo consumers compose Identity tables with business
/// tables in ONE `_sqlx_migrations` `SqlMigrator`.
///
/// # Safety
/// Non-null output pointers must be writable.
#[unsafe(no_mangle)]
#[allow(clippy::missing_const_for_fn)]
pub unsafe extern "C" fn effect_identity_sqlx_migration_info(
    out_version: *mut i64,
    out_name: *mut MojoSlice,
    out_up_sql: *mut MojoSlice,
) -> i32 {
    #[cfg(not(feature = "sqlx-turso"))]
    {
        let _ = (out_version, out_name, out_up_sql);
        IdentityStatus::UnsupportedFeature.as_i32()
    }
    #[cfg(feature = "sqlx-turso")]
    {
        catch_ffi_status(|| {
            let version = effect_server_identity::store::schema::SCHEMA_MIGRATION_VERSION;
            let name = "effect identity security schema v1";
            let sql = effect_server_identity::store::schema::SCHEMA_UP;
            if !out_version.is_null() {
                // SAFETY: caller supplied writable pointer.
                unsafe { out_version.write(version) };
            }
            if !out_name.is_null() {
                // SAFETY: `name` is `'static`.
                unsafe { out_name.write(MojoSlice::from_bytes(name.as_bytes())) };
            }
            if !out_up_sql.is_null() {
                // SAFETY: `SCHEMA_UP` is `'static`.
                unsafe { out_up_sql.write(MojoSlice::from_bytes(sql.as_bytes())) };
            }
            Ok(IdentityStatus::Ok.as_i32())
        })
    }
}

/// Destroy an `IdentityBridgeHandle`, releasing 100% of all 6 Identity partitions.
///
/// # Safety
/// `handle` must be null or a unique pointer returned by `effect_identity_create_*`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_destroy(handle: *mut IdentityBridgeHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `IdentityBridgeHandle`.
        drop(unsafe { regional_from_raw::<IdentityBridgeHandle>(handle.cast()) });
        Ok(())
    });
}

/// Snapshot per-partition memory report across all 6 Identity partitions.
///
/// # Safety
/// `handle` and `out_report` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_memory_report(
    handle: *const IdentityBridgeHandle,
    out_report: *mut IdentityMemoryReport,
) -> i32 {
    catch_ffi_status(|| {
        if out_report.is_null() {
            return Ok(IdentityStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `handle` is null or a live regional `IdentityBridgeHandle`.
        let Some(bridge) = (unsafe { regional_as_ref::<IdentityBridgeHandle>(handle.cast()) })
        else {
            return Ok(IdentityStatus::Invalid.as_i32());
        };
        match bridge.memory_report() {
            Ok(report) => {
                // SAFETY: caller supplied writable `out_report`.
                unsafe { out_report.write(report) };
                Ok(IdentityStatus::Ok.as_i32())
            }
            Err(err) => Ok(IdentityStatus::from_memory(err).as_i32()),
        }
    })
}

// ---------------------------------------------------------------------------
// 3. Grant Table, CompletedLogin Split & KeyRing Inspection
// ---------------------------------------------------------------------------

/// Release an opaque grant handle from `GrantTable` (called from Mojo `__deinit__`).
///
/// # Safety
/// `handle` must be null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_grant_release(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
) {
    let _ = catch_ffi(|| {
        if grant_id != 0
            && let Some(bridge) =
                // SAFETY: caller guarantees `handle` is null or a live regional `IdentityBridgeHandle`.
                unsafe { regional_as_ref::<IdentityBridgeHandle>(handle.cast()) }
        {
            let _ = bridge.grants().release(grant_id);
        }
        Ok(())
    });
}

/// Query count of live opaque grant handles retained in `GrantTable` (for leak verification).
///
/// # Safety
/// `handle` must be null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_grant_active_count(
    handle: *const IdentityBridgeHandle,
) -> usize {
    if let Some(count) = catch_ffi(|| {
        // SAFETY: caller guarantees `handle` is null or a live regional `IdentityBridgeHandle`.
        let Some(bridge) = (unsafe { regional_as_ref::<IdentityBridgeHandle>(handle.cast()) })
        else {
            return Ok(0);
        };
        Ok(bridge.grants().active_count())
    }) {
        return count;
    }
    0
}

/// Linearly split a `CompletedLogin` handle into `(SelfGrant, RecentSelfGrant)`.
///
/// # Safety
/// `handle` and `out_outcome` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_split_completed_login(
    handle: *const IdentityBridgeHandle,
    completed_grant_id: u64,
    out_outcome: *mut IdentityOpOutcome,
) -> i32 {
    catch_ffi_status(|| {
        if out_outcome.is_null() {
            return Ok(IdentityStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `handle` is null or a live regional `IdentityBridgeHandle`.
        let Some(bridge) = (unsafe { regional_as_ref::<IdentityBridgeHandle>(handle.cast()) })
        else {
            return Ok(IdentityStatus::Invalid.as_i32());
        };
        let outcome = bridge.inner().split_completed_login(completed_grant_id);
        let status = outcome.status;
        // SAFETY: caller supplied writable `out_outcome`.
        unsafe { out_outcome.write(outcome) };
        Ok(status)
    })
}

/// Acquire the single-use startup bootstrap grant handle (`IdentityBootstrapHandle`).
///
/// Succeeds at most once per `IdentityBridgeHandle` before `effect_identity_bootstrap_seal`.
///
/// # Safety
/// `handle` and `out_grant_id` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_bootstrap_acquire(
    handle: *const IdentityBridgeHandle,
    out_grant_id: *mut u64,
) -> i32 {
    catch_ffi_status(|| {
        if out_grant_id.is_null() {
            return Ok(IdentityStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `handle` is null or a live regional `IdentityBridgeHandle`.
        let Some(bridge) = (unsafe { regional_as_ref::<IdentityBridgeHandle>(handle.cast()) })
        else {
            return Ok(IdentityStatus::Invalid.as_i32());
        };
        match bridge.inner().acquire_bootstrap_grant() {
            Ok(id) => {
                // SAFETY: caller supplied writable `out_grant_id`.
                unsafe { out_grant_id.write(id) };
                Ok(IdentityStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
}

/// Permanently seal the startup bootstrap gate so no future bootstrap handle can be acquired.
///
/// # Safety
/// `handle` must be null or a live regional `IdentityBridgeHandle`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_bootstrap_seal(handle: *const IdentityBridgeHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller guarantees `handle` is null or a live regional `IdentityBridgeHandle`.
        if let Some(bridge) = unsafe { regional_as_ref::<IdentityBridgeHandle>(handle.cast()) } {
            bridge.inner().seal_bootstrap();
        }
        Ok(())
    });
}

/// Read the current published keyring revision UUID (16 bytes).
///
/// # Safety
/// `handle` and `out_revision_16` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_keyring_revision(
    handle: *const IdentityBridgeHandle,
    out_revision_16: *mut u8,
) -> i32 {
    catch_ffi_status(|| {
        if out_revision_16.is_null() {
            return Ok(IdentityStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `handle` is null or a live regional `IdentityBridgeHandle`.
        let Some(bridge) = (unsafe { regional_as_ref::<IdentityBridgeHandle>(handle.cast()) })
        else {
            return Ok(IdentityStatus::Invalid.as_i32());
        };
        let Some(rev) = bridge.inner().keyring.revision() else {
            return Ok(IdentityStatus::RecordConflict.as_i32());
        };
        // SAFETY: caller supplied 16 writable bytes.
        unsafe { core::ptr::copy_nonoverlapping(rev.as_bytes().as_ptr(), out_revision_16, 16) };
        Ok(IdentityStatus::Ok.as_i32())
    })
}

// ---------------------------------------------------------------------------
// 4. Async Operation Polling, Cancellation & Result Buffer Accessors
// ---------------------------------------------------------------------------

/// Poll an in-flight Identity operation without blocking.
///
/// Returns `IdentityStatus::Pending` while running, or writes `out_outcome` and returns
/// `out_outcome.status` once settled.
///
/// # Safety
/// `op` and `out_outcome` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_op_poll(
    op: *const IdentityOpHandle,
    out_outcome: *mut IdentityOpOutcome,
) -> i32 {
    catch_ffi_status(|| {
        if out_outcome.is_null() {
            return Ok(IdentityStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `op` is null or a live regional `IdentityOpHandle`.
        let Some(handle) = (unsafe { regional_as_ref::<IdentityOpHandle>(op.cast()) }) else {
            return Ok(IdentityStatus::Invalid.as_i32());
        };
        handle.poll().map_or_else(
            || Ok(IdentityStatus::Pending.as_i32()),
            |outcome| {
                let st = outcome.status;
                // SAFETY: caller supplied writable `out_outcome`.
                unsafe { out_outcome.write(outcome) };
                Ok(st)
            },
        )
    })
}

/// Request cancellation of an in-flight Identity operation.
///
/// # Safety
/// `op` must be null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_op_cancel(op: *const IdentityOpHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller guarantees `op` is null or a live regional `IdentityOpHandle`.
        if let Some(handle) = unsafe { regional_as_ref::<IdentityOpHandle>(op.cast()) } {
            handle.cancel();
        }
        Ok(())
    });
}

/// Destroy an `IdentityOpHandle` after settlement or cancellation.
///
/// # Safety
/// `op` must be null or a unique pointer returned by `effect_identity_*_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_op_destroy(op: *mut IdentityOpHandle) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `IdentityOpHandle`.
        drop(unsafe { regional_from_raw::<IdentityOpHandle>(op.cast()) });
        Ok(())
    });
}

/// Borrow field `index` (`0..4`) from an `IdentityResultBuf`.
///
/// # Safety
/// `result_handle` must be null or a live pointer from `IdentityOpOutcome.result_handle`;
/// `out_slice` must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_result_field(
    result_handle: *const c_void,
    index: usize,
    out_slice: *mut MojoSlice,
) -> i32 {
    catch_ffi_status(|| {
        if out_slice.is_null() {
            return Ok(IdentityStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `result_handle` is null or a live regional `IdentityResultBuf`.
        let Some(buf) = (unsafe { regional_as_ref::<IdentityResultBuf>(result_handle) }) else {
            // SAFETY: validated non-null `out_slice`.
            unsafe { out_slice.write(MojoSlice::empty()) };
            return Ok(IdentityStatus::Ok.as_i32());
        };
        // SAFETY: validated non-null `out_slice`.
        unsafe { out_slice.write(buf.field_slice(index)) };
        Ok(IdentityStatus::Ok.as_i32())
    })
}

/// Destroy (and zeroize if sensitive) an `IdentityResultBuf`.
///
/// # Safety
/// `result_handle` must be null or a unique pointer from `IdentityOpOutcome.result_handle`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_result_destroy(result_handle: *mut c_void) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `IdentityResultBuf`.
        drop(unsafe { regional_from_raw::<IdentityResultBuf>(result_handle) });
        Ok(())
    });
}

// ---------------------------------------------------------------------------
// 5. Async Workflow C-ABI Starters
// ---------------------------------------------------------------------------

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_register_start(
    handle: *const IdentityBridgeHandle,
    username: *const MojoSlice,
    password: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(u) = (unsafe { slice_to_string(username) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(p) = (unsafe { slice_to_string(password) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_register(u, p)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_login_start(
    handle: *const IdentityBridgeHandle,
    username: *const MojoSlice,
    password: *const MojoSlice,
    persistent: u8,
    lockout_on_failure: u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(u) = (unsafe { slice_to_string(username) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(p) = (unsafe { slice_to_string(password) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_login(u, p, persistent != 0, lockout_on_failure != 0)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_account_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_account(grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_change_password_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    current_password: *const MojoSlice,
    new_password: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(cur) = (unsafe { slice_to_string(current_password) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(next) = (unsafe { slice_to_string(new_password) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_change_password(recent_grant_id, cur, next)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_remove_password_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_remove_password(recent_grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_password_recovery_token_start(
    handle: *const IdentityBridgeHandle,
    user_id_16: *const u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(uid) = (unsafe { user_id_from_ptr(user_id_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_password_recovery_token(uid)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_recover_password_start(
    handle: *const IdentityBridgeHandle,
    user_id_16: *const u8,
    token: *const MojoSlice,
    new_password: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(uid) = (unsafe { user_id_from_ptr(user_id_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(tok) = (unsafe { slice_to_string(token) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(pw) = (unsafe { slice_to_string(new_password) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_recover_password(uid, tok, pw)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_sign_in_cookie_start(
    handle: *const IdentityBridgeHandle,
    completed_grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_sign_in_cookie(completed_grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_authenticate_cookie_start(
    handle: *const IdentityBridgeHandle,
    headers: *const IdentityHeaderPair,
    header_count: usize,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(map) = (unsafe { headers_from_ffi(headers, header_count) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_authenticate_cookie(map)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_logout_cookie_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    headers: *const IdentityHeaderPair,
    header_count: usize,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(map) = (unsafe { headers_from_ffi(headers, header_count) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_logout_cookie(grant_id, map)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_sign_in_bearer_start(
    handle: *const IdentityBridgeHandle,
    completed_grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_sign_in_bearer(completed_grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_refresh_bearer_start(
    handle: *const IdentityBridgeHandle,
    refresh_token: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(tok) = (unsafe { slice_to_string(refresh_token) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_refresh_bearer(tok)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_logout_bearer_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_logout_bearer(grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_authenticate_bearer_start(
    handle: *const IdentityBridgeHandle,
    access_token: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(tok) = (unsafe { slice_to_string(access_token) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_authenticate_bearer(tok)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_store_session_start(
    handle: *const IdentityBridgeHandle,
    completed_grant_id: u64,
    session_id_16: *const u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(sid) = (unsafe { uuid_from_ptr(session_id_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_store_session(completed_grant_id, sid)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_authenticate_stored_session_start(
    handle: *const IdentityBridgeHandle,
    owner_id_16: *const u8,
    session_id_16: *const u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(uid) = (unsafe { user_id_from_ptr(owner_id_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(sid) = (unsafe { uuid_from_ptr(session_id_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_authenticate_stored_session(uid, sid)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_revoke_session_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    session_id_16: *const u8,
    expected_rev_16: *const u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(sid) = (unsafe { uuid_from_ptr(session_id_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(rev) = (unsafe { uuid_from_ptr(expected_rev_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_revoke_session(grant_id, sid, rev)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_issue_antiforgery_start(
    handle: *const IdentityBridgeHandle,
    headers: *const IdentityHeaderPair,
    header_count: usize,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(map) = (unsafe { headers_from_ffi(headers, header_count) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_issue_antiforgery(map)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_validate_antiforgery_start(
    handle: *const IdentityBridgeHandle,
    headers: *const IdentityHeaderPair,
    header_count: usize,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(map) = (unsafe { headers_from_ffi(headers, header_count) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_validate_antiforgery(map)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn effect_identity_authorize_once_start(
    handle: *const IdentityBridgeHandle,
    actor_grant_id: u64,
    action: *const MojoSlice,
    resource: *const MojoSlice,
    target_kind: u8,
    target_id_16: *const u8,
    op_kind: u8,
    make_scope: u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(act) = (unsafe { slice_to_string(action) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(res) = (unsafe { slice_to_string(resource) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let target_bytes = if target_id_16.is_null() {
        [0u8; 16]
    } else {
        // SAFETY: caller supplied 16 readable bytes when non-null.
        unsafe { core::ptr::read(target_id_16.cast::<[u8; 16]>()) }
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_authorize_once(
            actor_grant_id,
            act,
            res,
            target_kind,
            target_bytes,
            op_kind,
            make_scope != 0,
        )
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn effect_identity_authorize_once_recent_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    action: *const MojoSlice,
    resource: *const MojoSlice,
    target_kind: u8,
    target_id_16: *const u8,
    op_kind: u8,
    make_scope: u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(act) = (unsafe { slice_to_string(action) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(res) = (unsafe { slice_to_string(resource) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let target_bytes = if target_id_16.is_null() {
        [0u8; 16]
    } else {
        // SAFETY: caller supplied 16 readable bytes when non-null.
        unsafe { core::ptr::read(target_id_16.cast::<[u8; 16]>()) }
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_authorize_once_recent(
            recent_grant_id,
            act,
            res,
            target_kind,
            target_bytes,
            op_kind,
            make_scope != 0,
        )
    })
}

/// Evaluate a live DB `RoleClaimAuthorizationPolicy` (including `effect_identity_role_claims`)
/// for `actor_grant_id` without trusting stale session/cookie snapshots.
///
/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_authorize_policy_start(
    handle: *const IdentityBridgeHandle,
    actor_grant_id: u64,
    requirements: *const IdentityAuthRequirement,
    requirement_count: usize,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    if requirement_count == 0 {
        unsafe { write_status(out_status, IdentityStatus::Configuration) };
        return core::ptr::null_mut();
    }
    if requirements.is_null() {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    }
    // SAFETY: caller guarantees `requirements` holds `requirement_count` valid entries.
    let raw_slice = unsafe { core::slice::from_raw_parts(requirements, requirement_count) };
    let mut parsed = Vec::with_capacity(requirement_count);
    for item in raw_slice {
        match parse_abi_requirement(item) {
            Ok(req) => parsed.push(req),
            Err(st) => {
                unsafe { write_status(out_status, st) };
                return core::ptr::null_mut();
            }
        }
    }
    let policy = match compile_policy_from_requirements(&parsed) {
        Ok(p) => p,
        Err(st) => {
            unsafe { write_status(out_status, st) };
            return core::ptr::null_mut();
        }
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_authorize_policy(actor_grant_id, policy)
    })
}

/// Execute an idempotent startup bootstrap plan consuming a single-use `Bootstrap` grant.
///
/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_bootstrap_apply_start(
    handle: *const IdentityBridgeHandle,
    bootstrap_grant_id: u64,
    plan: *const IdentityBootstrapPlan,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    if plan.is_null() {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    }
    // SAFETY: validated non-null `plan`.
    let parsed = match ParsedBootstrapPlan::from_abi(unsafe { &*plan }) {
        Ok(p) => p,
        Err(st) => {
            unsafe { write_status(out_status, st) };
            return core::ptr::null_mut();
        }
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_bootstrap_apply(bootstrap_grant_id, parsed)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_create_role_start(
    handle: *const IdentityBridgeHandle,
    perm_grant_id: u64,
    role_name: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(name) = (unsafe { slice_to_string(role_name) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_create_role(perm_grant_id, name)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_rename_role_start(
    handle: *const IdentityBridgeHandle,
    role_grant_id: u64,
    new_name: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(name) = (unsafe { slice_to_string(new_name) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_rename_role(role_grant_id, name)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_delete_role_start(
    handle: *const IdentityBridgeHandle,
    role_grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_delete_role(role_grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_mutate_role_claim_start(
    handle: *const IdentityBridgeHandle,
    role_grant_id: u64,
    claim_type: *const MojoSlice,
    claim_value: *const MojoSlice,
    add: u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(ct) = (unsafe { slice_to_string(claim_type) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(cv) = (unsafe { slice_to_string(claim_value) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_mutate_role_claim(role_grant_id, ct, cv, add != 0)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_mutate_account_role_start(
    handle: *const IdentityBridgeHandle,
    perm_grant_id: u64,
    target_user_16: *const u8,
    role_name: *const MojoSlice,
    add: u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(uid) = (unsafe { user_id_from_ptr(target_user_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(name) = (unsafe { slice_to_string(role_name) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_mutate_account_role(perm_grant_id, uid, name, add != 0)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_mutate_user_claim_start(
    handle: *const IdentityBridgeHandle,
    perm_grant_id: u64,
    target_user_16: *const u8,
    claim_type: *const MojoSlice,
    claim_value: *const MojoSlice,
    add: u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(uid) = (unsafe { user_id_from_ptr(target_user_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(ct) = (unsafe { slice_to_string(claim_type) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(cv) = (unsafe { slice_to_string(claim_value) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_mutate_user_claim(perm_grant_id, uid, ct, cv, add != 0)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_accounts_page_start(
    handle: *const IdentityBridgeHandle,
    scope_grant_id: u64,
    limit: u16,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_accounts_page(scope_grant_id, limit)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_roles_page_start(
    handle: *const IdentityBridgeHandle,
    scope_grant_id: u64,
    limit: u16,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_roles_page(scope_grant_id, limit)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_reset_authenticator_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_reset_authenticator(recent_grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_enable_authenticator_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    code: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(c) = (unsafe { slice_to_string(code) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_enable_authenticator(recent_grant_id, c)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_disable_two_factor_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_disable_two_factor(recent_grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_regenerate_recovery_codes_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    count: usize,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_regenerate_recovery_codes(recent_grant_id, count)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_complete_authenticator_start(
    handle: *const IdentityBridgeHandle,
    pending_grant_id: u64,
    code: *const MojoSlice,
    persistent: u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(c) = (unsafe { slice_to_string(code) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_complete_authenticator(pending_grant_id, c, persistent != 0)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_complete_recovery_code_start(
    handle: *const IdentityBridgeHandle,
    pending_grant_id: u64,
    recovery_code: *const MojoSlice,
    persistent: u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(c) = (unsafe { slice_to_string(recovery_code) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_complete_recovery_code(pending_grant_id, c, persistent != 0)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_retain_pending_browser_start(
    handle: *const IdentityBridgeHandle,
    pending_grant_id: u64,
    headers: *const IdentityHeaderPair,
    header_count: usize,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(map) = (unsafe { headers_from_ffi(headers, header_count) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_retain_pending_browser(pending_grant_id, map)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_resume_pending_browser_start(
    handle: *const IdentityBridgeHandle,
    headers: *const IdentityHeaderPair,
    header_count: usize,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(map) = (unsafe { headers_from_ffi(headers, header_count) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_resume_pending_browser(map)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_begin_passkey_enrollment_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    origin: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(orig) = (unsafe { slice_to_string(origin) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let opt = if orig.is_empty() { None } else { Some(orig) };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_begin_passkey_enrollment(recent_grant_id, opt)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_enroll_passkey_start(
    handle: *const IdentityBridgeHandle,
    enrollment_grant_id: u64,
    response_json: *const MojoSlice,
    name: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(resp) = (unsafe { slice_to_string(response_json) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(nm) = (unsafe { slice_to_string(name) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let opt_name = if nm.is_empty() { None } else { Some(nm) };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_enroll_passkey(enrollment_grant_id, resp, opt_name)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_passkey_login_options_start(
    handle: *const IdentityBridgeHandle,
    origin: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(orig) = (unsafe { slice_to_string(origin) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let opt = if orig.is_empty() { None } else { Some(orig) };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_passkey_login_options(opt)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_passkey_login_start(
    handle: *const IdentityBridgeHandle,
    response_json: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(resp) = (unsafe { slice_to_string(response_json) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_passkey_login(resp)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_remove_passkey_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    credential_id: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(cred) = (unsafe { slice_to_bytes(credential_id) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_remove_passkey(recent_grant_id, cred)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn effect_identity_verify_external_start(
    handle: *const IdentityBridgeHandle,
    provider: *const MojoSlice,
    provider_key: *const MojoSlice,
    display_name: *const MojoSlice,
    proof_secret: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(prov) = (unsafe { slice_to_string(provider) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(pk) = (unsafe { slice_to_string(provider_key) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(dn) = (unsafe { slice_to_string(display_name) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(sec) = (unsafe { slice_to_string(proof_secret) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let ev = BridgeExternalEvidence {
        provider: prov,
        provider_key: pk,
        display_name: dn,
        proof_secret: sec,
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_verify_external(ev)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_external_login_start(
    handle: *const IdentityBridgeHandle,
    external_grant_id: u64,
    persistent: u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_external_login(external_grant_id, persistent != 0)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_link_external_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    external_grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_link_external(recent_grant_id, external_grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_unlink_external_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    provider: *const MojoSlice,
    provider_key: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(prov) = (unsafe { slice_to_string(provider) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(pk) = (unsafe { slice_to_string(provider_key) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_unlink_external(recent_grant_id, prov, pk)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_set_email_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    email: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(e) = (unsafe { slice_to_string(email) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let opt = if e.is_empty() { None } else { Some(e) };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_set_email(recent_grant_id, opt)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_email_confirmation_token_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_email_confirmation_token(grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_confirm_email_start(
    handle: *const IdentityBridgeHandle,
    user_id_16: *const u8,
    token: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(uid) = (unsafe { user_id_from_ptr(user_id_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(tok) = (unsafe { slice_to_string(token) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_confirm_email(uid, tok)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_set_phone_number_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    phone: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(p) = (unsafe { slice_to_string(phone) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let opt = if p.is_empty() { None } else { Some(p) };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_set_phone_number(recent_grant_id, opt)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn effect_identity_update_preferences_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    key_16: *const u8,
    expected_rev_16: *const u8,
    payload: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(key) = (unsafe { uuid_from_ptr(key_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let expected = unsafe { opt_uuid_from_ptr(expected_rev_16) };
    let Ok(bytes) = (unsafe { slice_to_bytes(payload) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_update_preferences(grant_id, key, expected, bytes)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_preferences_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    key_16: *const u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(key) = (unsafe { uuid_from_ptr(key_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_preferences(grant_id, key)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_account_snapshot_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_account_snapshot(grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_delete_account_start(
    handle: *const IdentityBridgeHandle,
    recent_grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_delete_account(recent_grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn effect_identity_durable_request_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    kind: u8,
    req_id_16: *const u8,
    payload: *const MojoSlice,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(rid) = (unsafe { uuid_from_ptr(req_id_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let Ok(bytes) = (unsafe { slice_to_bytes(payload) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_durable_request(grant_id, kind, rid, bytes)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_personal_data_job_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    req_id_16: *const u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(rid) = (unsafe { uuid_from_ptr(req_id_16) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_personal_data_job(grant_id, rid)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_update_security_stamp_start(
    handle: *const IdentityBridgeHandle,
    grant_id: u64,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_update_security_stamp(grant_id)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_rotate_keyring_start(
    handle: *const IdentityBridgeHandle,
    xml: *const MojoSlice,
    expected_rev_16: *const u8,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    let Ok(doc) = (unsafe { slice_to_string(xml) }) else {
        unsafe { write_status(out_status, IdentityStatus::Invalid) };
        return core::ptr::null_mut();
    };
    let expected = unsafe { opt_uuid_from_ptr(expected_rev_16) };
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_rotate_keyring(doc, expected)
    })
}

/// # Safety
/// Pointer arguments must be valid for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_reload_keyring_start(
    handle: *const IdentityBridgeHandle,
    wake_ctx: *mut c_void,
    wake_fn: Option<MojoWakeFn>,
    out_status: *mut i32,
) -> *mut IdentityOpHandle {
    spawn_effect_op(handle, wake_ctx, wake_fn, out_status, move |inner| {
        inner.effect_reload_keyring()
    })
}

// ---------------------------------------------------------------------------
// 6. ASGI Extension Hook Installation
// ---------------------------------------------------------------------------

/// Install `IdentityAsgiHook` onto a live `AsgiExtensionList` (`extensions.raw_handle()`).
///
/// # Safety
/// `handle`, `asgi_extensions_ptr`, and `hook_config` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_install_asgi_hook(
    handle: *const IdentityBridgeHandle,
    asgi_extensions_ptr: *mut c_void,
    hook_config: *const IdentityAsgiHookConfig,
) -> i32 {
    catch_ffi_status(|| {
        if asgi_extensions_ptr.is_null() || hook_config.is_null() {
            return Ok(IdentityStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `handle` is null or a live regional `IdentityBridgeHandle`.
        let Some(bridge) = (unsafe { regional_as_ref::<IdentityBridgeHandle>(handle.cast()) })
        else {
            return Ok(IdentityStatus::Invalid.as_i32());
        };
        // SAFETY: `asgi_extensions_ptr` is the live `*mut AsgiExtensionList` from `mpkgs/asgi`.
        let list = unsafe { &mut *asgi_extensions_ptr.cast::<AsgiExtensionList>() };
        // SAFETY: validated non-null `hook_config`.
        let parsed = match ParsedAsgiHookConfig::from_abi(unsafe { &*hook_config }) {
            Ok(p) => p,
            Err(st) => return Ok(st.as_i32()),
        };
        match install_identity_asgi_hook(bridge, list, &parsed) {
            Ok(()) => Ok(IdentityStatus::Ok.as_i32()),
            Err(st) => Ok(st.as_i32()),
        }
    })
}

// ---------------------------------------------------------------------------
// 7. D19 IdentityEndpoints Semantic Group Demand & Mounting
// ---------------------------------------------------------------------------

/// Compute exact checked demand for mounting D19 `IdentityEndpoints` semantic groups
/// via `PreparedWorkflowGroup::frame_demand`, `authorization_stage_demand`, and `cookie_stage_demand`.
///
/// # Safety
/// `config` and `out_demand` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_query_endpoint_demand(
    config: *const IdentityEndpointConfig,
    out_demand: *mut IdentityEndpointDemand,
) -> i32 {
    catch_ffi_status(|| {
        if config.is_null() || out_demand.is_null() {
            return Ok(IdentityStatus::Invalid.as_i32());
        }
        // SAFETY: validated non-null `config`.
        let raw_cfg = unsafe { *config };
        match compute_identity_endpoint_demand(&raw_cfg) {
            Ok(demand) => {
                // SAFETY: caller supplied writable `out_demand`.
                unsafe { out_demand.write(demand) };
                Ok(IdentityStatus::Ok.as_i32())
            }
            Err(st) => Ok(st.as_i32()),
        }
    })
}

/// Assemble and regionally allocate a D19 `IdentityEndpointsHandle` inside consumer's `vtable`.
///
/// # Safety
/// All pointer arguments must be valid non-null pointers; `vtable` ownership transfers to Rust.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_endpoints_create(
    handle: *const IdentityBridgeHandle,
    vtable: *const MojoAllocatorVTable,
    config: *const IdentityEndpointConfig,
    budget: *const IdentityEndpointBudget,
    out_status: *mut i32,
) -> *mut IdentityEndpointsHandle {
    catch_ffi_ptr(out_status, || {
        if vtable.is_null() {
            // SAFETY: null-checked inside helper.
            unsafe { write_status(out_status, IdentityStatus::Invalid) };
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: caller transferred vtable ownership; guard runs `drop_ctx` on every early error.
        let vtable_guard = VTableDropGuard::new(unsafe { *vtable });
        if config.is_null() || budget.is_null() {
            // SAFETY: null-checked inside helper.
            unsafe { write_status(out_status, IdentityStatus::Invalid) };
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: caller guarantees `handle` is null or a live regional `IdentityBridgeHandle`.
        let Some(bridge) = (unsafe { regional_as_ref::<IdentityBridgeHandle>(handle.cast()) })
        else {
            // SAFETY: null-checked inside helper.
            unsafe { write_status(out_status, IdentityStatus::Invalid) };
            return Ok(core::ptr::null_mut());
        };
        // SAFETY: validated non-null pointers.
        let (raw_cfg, raw_budget) = unsafe { (*config, *budget) };
        match IdentityEndpointsHandle::create(
            Arc::clone(bridge.inner()),
            vtable_guard.disarm(),
            &raw_cfg,
            &raw_budget,
        ) {
            Ok(endpoints) => match endpoints.into_regional_raw() {
                Ok(raw) => {
                    // SAFETY: null-checked inside helper.
                    unsafe { write_status(out_status, IdentityStatus::Ok) };
                    Ok(raw)
                }
                Err(st) => {
                    // SAFETY: null-checked inside helper.
                    unsafe { write_status(out_status, st) };
                    Ok(core::ptr::null_mut())
                }
            },
            Err(st) => {
                // SAFETY: null-checked inside helper.
                unsafe { write_status(out_status, st) };
                Ok(core::ptr::null_mut())
            }
        }
    })
}

/// Mount a created `IdentityEndpointsHandle` onto a live `AsgiExtensionList`.
///
/// # Safety
/// `endpoints` and `asgi_extensions_ptr` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_endpoints_install_asgi_hook(
    endpoints: *const IdentityEndpointsHandle,
    asgi_extensions_ptr: *mut c_void,
) -> i32 {
    catch_ffi_status(|| {
        if asgi_extensions_ptr.is_null() {
            return Ok(IdentityStatus::Invalid.as_i32());
        }
        // SAFETY: caller guarantees `endpoints` is null or a live regional `IdentityEndpointsHandle`.
        let Some(mounted) =
            (unsafe { regional_as_ref::<IdentityEndpointsHandle>(endpoints.cast()) })
        else {
            return Ok(IdentityStatus::Invalid.as_i32());
        };
        // SAFETY: `asgi_extensions_ptr` is the live `*mut AsgiExtensionList` from `mpkgs/asgi`.
        let list = unsafe { &mut *asgi_extensions_ptr.cast::<AsgiExtensionList>() };
        install_identity_endpoints_hook(mounted, list);
        Ok(IdentityStatus::Ok.as_i32())
    })
}

/// Query the number of mounted D19 HTTP routes owned by `endpoints`.
///
/// # Safety
/// `endpoints` must be null or a live pointer returned by `effect_identity_endpoints_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_endpoints_route_count(
    endpoints: *const IdentityEndpointsHandle,
) -> usize {
    if let Some(count) = catch_ffi(|| {
        // SAFETY: caller guarantees `endpoints` is null or a live regional `IdentityEndpointsHandle`.
        let Some(mounted) =
            (unsafe { regional_as_ref::<IdentityEndpointsHandle>(endpoints.cast()) })
        else {
            return Ok(0);
        };
        Ok(mounted.route_count())
    }) {
        return count;
    }
    0
}

/// Destroy an `IdentityEndpointsHandle`, releasing 100% of `REGION_ID_ENDPOINTS` back to consumer.
///
/// # Safety
/// `endpoints` must be null or a unique pointer returned by `effect_identity_endpoints_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_identity_endpoints_destroy(
    endpoints: *mut IdentityEndpointsHandle,
) {
    let _ = catch_ffi(|| {
        // SAFETY: caller transfers sole ownership of the regional `IdentityEndpointsHandle`.
        drop(unsafe { regional_from_raw::<IdentityEndpointsHandle>(endpoints.cast()) });
        Ok(())
    });
}
