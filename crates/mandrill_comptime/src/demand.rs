//! Compile-time exact Rust bridge memory demand dispatcher across all 6 workspace bridges.
//!
//! Invokes each bridge crate's authoritative `demand::compute_*_demand` validator and
//! calculator directly (zero magic floors, zero silent clamps) and returns
//! `(min_total_segment_bytes, required_alignment)`.

use asgi_server::abi::{AsgiHostCapacities, AsgiTokioConfig};
use asgi_server::demand::compute_rust_demand;
use core::mem::{align_of, offset_of, size_of};
use effect_otel_bridge::abi::COtelCapacity;
use effect_otel_bridge::demand::compute_otel_demand;
use effect_server_identity_bridge::abi::IdentityCapacities;
use effect_server_identity_bridge::demand::compute_identity_demand;
use effect_server_web_bridge::abi::WebCapacities;
use effect_server_web_bridge::demand::compute_web_demand;
use effect_sql_bridge::abi::SqlCapacities;
use effect_sql_bridge::demand::compute_sql_demand;
use effect_tracing_bridge::abi::CTracingCapacity;
use effect_tracing_bridge::demand::compute_tracing_demand;

/// Bridge selector for `mpkgs/asgi` (`AsgiComptimeDemandInput` -> `AsgiRustDemand`).
pub const BRIDGE_ASGI: u64 = 1;
/// Bridge selector for `mpkgs/effect_tracing` (`CTracingCapacity` -> `CTracingDemand`).
pub const BRIDGE_TRACING: u64 = 2;
/// Bridge selector for `mpkgs/effect_otel` (`COtelCapacity` -> `COtelDemand`).
pub const BRIDGE_OTEL: u64 = 3;
/// Bridge selector for `mpkgs/effect_sql` (`SqlCapacities` -> `SqlDemand`).
pub const BRIDGE_SQL: u64 = 4;
/// Bridge selector for `mpkgs/effect_server_identity` (`IdentityCapacities` -> `IdentityDemand`).
pub const BRIDGE_IDENTITY: u64 = 5;
/// Bridge selector for `mpkgs/effect_server_web` (`WebCapacities` -> `WebDemand`).
pub const BRIDGE_WEB: u64 = 6;

/// Combined C-ABI demand input for `BRIDGE_ASGI` (`bridge_id == 1`).
///
/// Packs `AsgiTokioConfig` (`40` bytes) immediately followed by `AsgiHostCapacities`
/// (`84` bytes) with zero inter-field padding (`124` bytes total, 4-byte aligned),
/// preserving consumer authority over every Tokio and ASGI capacity field.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct AsgiComptimeDemandInput {
    /// Caller-supplied Tokio runtime and diagnostic capacities (`40` bytes).
    pub tokio: AsgiTokioConfig,
    /// Caller-supplied ASGI host HTTP, WebSocket, and lifespan capacities (`84` bytes).
    pub host: AsgiHostCapacities,
}

const _: () = {
    assert!(size_of::<AsgiComptimeDemandInput>() == 124);
    assert!(align_of::<AsgiComptimeDemandInput>() == 4);
    assert!(offset_of!(AsgiComptimeDemandInput, tokio) == 0);
    assert!(offset_of!(AsgiComptimeDemandInput, host) == 40);
};

/// Convert `(min_bytes, required_alignment)` from `usize` into `(u64, u64)`.
fn pair_to_u64(min_bytes: usize, required_alignment: usize) -> Result<(u64, u64), String> {
    let bytes_u64 = u64::try_from(min_bytes)
        .map_err(|_| format!("demand min_bytes ({min_bytes}) overflows u64"))?;
    let align_u64 = u64::try_from(required_alignment)
        .map_err(|_| format!("demand required_alignment ({required_alignment}) overflows u64"))?;
    Ok((bytes_u64, align_u64))
}

/// Validate exact byte length and read a `#[repr(C)]` capacity struct via `read_unaligned`.
///
/// # Safety
/// `cap_ptr` must be non-null and readable for `cap_len` bytes.
unsafe fn read_cap_struct<T: Copy>(
    bridge_name: &str,
    cap_ptr: *const u8,
    cap_len: u64,
) -> Result<T, String> {
    let expected = size_of::<T>();
    let actual = usize::try_from(cap_len).map_err(|_| {
        format!("{bridge_name} demand input length ({cap_len}) overflows usize")
    })?;
    if actual != expected {
        return Err(format!(
            "{bridge_name} demand input size mismatch: expected {expected} bytes, got {actual}"
        ));
    }
    // SAFETY: caller validated `cap_ptr` is non-null and readable for `actual == size_of::<T>()` bytes.
    Ok(unsafe { core::ptr::read_unaligned(cap_ptr.cast::<T>()) })
}

/// Evaluate the authoritative Rust bridge demand calculator for `bridge_id`.
///
/// # Safety
/// `cap_ptr` must be valid for reading `cap_len` bytes when non-null.
pub unsafe fn query_bridge_demand(
    bridge_id: u64,
    cap_ptr: *const u8,
    cap_len: u64,
) -> Result<(u64, u64), String> {
    if cap_ptr.is_null() {
        return Err(String::from("demand capacity pointer is null"));
    }
    match bridge_id {
        BRIDGE_ASGI => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let input: AsgiComptimeDemandInput =
                unsafe { read_cap_struct("ASGI", cap_ptr, cap_len) }?;
            let demand = compute_rust_demand(&input.tokio, &input.host)
                .map_err(|err| format!("ASGI demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_bytes, demand.required_alignment)
        }
        BRIDGE_TRACING => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let cap: CTracingCapacity =
                unsafe { read_cap_struct("Tracing", cap_ptr, cap_len) }?;
            let demand = compute_tracing_demand(&cap)
                .map_err(|err| format!("Tracing demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_bytes, demand.required_alignment)
        }
        BRIDGE_OTEL => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let cap: COtelCapacity = unsafe { read_cap_struct("OTel", cap_ptr, cap_len) }?;
            let demand = compute_otel_demand(&cap)
                .map_err(|err| format!("OTel demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_bytes, demand.required_alignment)
        }
        BRIDGE_SQL => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let cap: SqlCapacities = unsafe { read_cap_struct("SQL", cap_ptr, cap_len) }?;
            let demand = compute_sql_demand(&cap)
                .map_err(|err| format!("SQL demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_bytes, demand.required_alignment)
        }
        BRIDGE_IDENTITY => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let cap: IdentityCapacities =
                unsafe { read_cap_struct("Identity", cap_ptr, cap_len) }?;
            let demand = compute_identity_demand(&cap)
                .map_err(|err| format!("Identity demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_segment_bytes, demand.required_alignment)
        }
        BRIDGE_WEB => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let cap: WebCapacities = unsafe { read_cap_struct("Web", cap_ptr, cap_len) }?;
            let demand = compute_web_demand(&cap)
                .map_err(|err| format!("Web demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_segment_bytes, demand.required_alignment)
        }
        other => Err(format!(
            "unknown bridge_id {other} (expected 1=ASGI, 2=TRACING, 3=OTEL, 4=SQL, 5=IDENTITY, 6=WEB)"
        )),
    }
}
