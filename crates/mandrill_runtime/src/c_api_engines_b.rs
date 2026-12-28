//! Thin C-ABI exports for Phase R16b opt-in zero-cost `crates/effect` Group B engines:
//! - Status/Zero-Cost check (`mandrill_engines_b_stats`)
//! - `EventLog` & Projections (`mandrill_eventlog_*`)
//! - Typed RPC (`mandrill_rpc_*`)
//! - Reactivity (`mandrill_reactivity_*`)
//! - `RequestResolver` / Schedule / Service / Job (`mandrill_schedule_eval`,
//!   `mandrill_resolver_batch_dedup`, `mandrill_service_job_exec`)

use crate::abi::{MandrillRuntime, MandrillStatus, MandrillSubsystem};
use crate::engines_b::batch_sched;
use crate::engines_b_abi::{
    MandrillEnginesBStats, MandrillHydrationPolicy, MandrillRpcEnvelopeKind,
    MandrillRpcEnvelopeMeta, MandrillServiceJobMode,
};
use crate::ffi::{read_bytes, read_utf8, run_ffi_rt, write_out_bytes, write_out_scalar};

// ===========================================================================
// 1. Status / Zero-Cost Check
// ===========================================================================

/// Snapshot active Group B engine handles and total committed regional bytes (`0` before opt-in).
///
/// # Safety
/// `runtime` must be live and `out_stats` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_engines_b_stats(
    runtime: *mut MandrillRuntime,
    out_stats: *mut MandrillEnginesBStats,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            write_out_scalar(out_stats, rt.engines_b.stats())
                .map_err(|st| (st, "null out_stats pointer"))
        })
    }
}

// ===========================================================================
// 2. EventLog & Projections
// ===========================================================================

/// Create a regional `PreparedMemoryEventJournal` + `PreparedMemoryProjectionStore` handle.
///
/// # Safety
/// `runtime` must be live and `out_handle` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_eventlog_create(
    runtime: *mut MandrillRuntime,
    max_events: usize,
    out_handle: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_handle.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_handle pointer"));
            }
            let id = rt
                .engines_b
                .eventlog_create(max_events, rt.env.handle_capacity())?;
            write_out_scalar(out_handle, id).map_err(|st| (st, "null out_handle pointer"))
        })
    }
}

/// Destroy an `EventLog` handle and close its sealed regional `Memory` (0 leaked bytes).
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_eventlog_destroy(
    runtime: *mut MandrillRuntime,
    handle: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            rt.engines_b.eventlog_destroy(handle)
        })
    }
}

/// Append an event idempotently by `event_id` with monotonic sequence assignment.
///
/// # Safety
/// `runtime`, all input slices, `out_seq`, and `out_deduplicated` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_eventlog_append(
    runtime: *mut MandrillRuntime,
    handle: u64,
    event_id_ptr: *const u8,
    event_id_len: usize,
    event_type_ptr: *const u8,
    event_type_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_seq: *mut u64,
    out_deduplicated: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let event_id =
                read_utf8(event_id_ptr, event_id_len).map_err(|st| (st, "invalid event_id"))?;
            let event_type = read_utf8(event_type_ptr, event_type_len)
                .map_err(|st| (st, "invalid event_type"))?;
            let payload =
                read_bytes(payload_ptr, payload_len).map_err(|st| (st, "invalid event payload"))?;
            let (seq, dedup) =
                rt.engines_b
                    .eventlog_append(handle, event_id, event_type, payload)?;
            write_out_scalar(out_seq, seq).map_err(|st| (st, "null out_seq pointer"))?;
            write_out_scalar(out_deduplicated, u32::from(dedup))
                .map_err(|st| (st, "null out_deduplicated pointer"))
        })
    }
}

/// Read up to `max_items` events starting at `from_seq` into packed LE binary:
/// `[count: u32]([seq: u64][tag_len: u32][tag][payload_len: u32][payload])*`.
///
/// # Safety
/// `runtime` and two-phase output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_eventlog_read_from(
    runtime: *mut MandrillRuntime,
    handle: u64,
    from_seq: u64,
    max_items: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let packed = rt.engines_b.eventlog_read_from(handle, from_seq, max_items)?;
            write_out_bytes(&packed, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "eventlog_read_from output buffer underbudget"))
        })
    }
}

/// Atomically advance a named projection checkpoint monotonically (`<= head`).
///
/// # Safety
/// `runtime`, `proj_name_ptr..proj_name_len`, and `out_checkpoint` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_eventlog_projection_advance(
    runtime: *mut MandrillRuntime,
    handle: u64,
    proj_name_ptr: *const u8,
    proj_name_len: usize,
    target_seq: u64,
    out_checkpoint: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let proj_name =
                read_utf8(proj_name_ptr, proj_name_len).map_err(|st| (st, "invalid proj_name"))?;
            let cp = rt
                .engines_b
                .eventlog_projection_advance(handle, proj_name, target_seq)?;
            write_out_scalar(out_checkpoint, cp)
                .map_err(|st| (st, "null out_checkpoint pointer"))
        })
    }
}

/// Compact journal entries through `compact_up_to`, enforcing `has_permit != 0` and
/// `compact_up_to <= min_retained_seq` through `MemoryRetentionAuthority` + `CompactionPermit`.
///
/// # Safety
/// `runtime` must be live and `out_compacted` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_eventlog_compact(
    runtime: *mut MandrillRuntime,
    handle: u64,
    compact_up_to: u64,
    min_retained_seq: u64,
    has_permit: u32,
    out_compacted: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let removed = rt.engines_b.eventlog_compact(
                handle,
                compact_up_to,
                min_retained_seq,
                has_permit != 0,
            )?;
            write_out_scalar(out_compacted, removed)
                .map_err(|st| (st, "null out_compacted pointer"))
        })
    }
}

// ===========================================================================
// 3. Typed RPC
// ===========================================================================

/// Create a regional `PreparedRpcMemory` + `PreparedRpcWire` handle.
///
/// # Safety
/// `runtime` must be live and `out_handle` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rpc_create(
    runtime: *mut MandrillRuntime,
    max_payload_bytes: usize,
    max_inflight: usize,
    out_handle: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_handle.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_handle pointer"));
            }
            let id = rt.engines_b.rpc_create(
                max_payload_bytes,
                max_inflight,
                rt.env.handle_capacity(),
            )?;
            write_out_scalar(out_handle, id).map_err(|st| (st, "null out_handle pointer"))
        })
    }
}

/// Destroy an RPC handle and close its sealed regional `Memory` (0 leaked bytes).
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rpc_destroy(
    runtime: *mut MandrillRuntime,
    handle: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            rt.engines_b.rpc_destroy(handle)
        })
    }
}

/// Encode a bounded framed RPC envelope through `PreparedRpcWire`.
///
/// # Safety
/// `runtime`, input slices, and two-phase output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rpc_encode_envelope(
    runtime: *mut MandrillRuntime,
    handle: u64,
    kind: u32,
    version: u32,
    call_id_ptr: *const u8,
    call_id_len: usize,
    op_name_ptr: *const u8,
    op_name_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let env_kind = MandrillRpcEnvelopeKind::from_u32(kind)
                .ok_or((MandrillStatus::InvalidArg, "invalid rpc envelope kind"))?;
            let call_id =
                read_utf8(call_id_ptr, call_id_len).map_err(|st| (st, "invalid rpc call_id"))?;
            let op_name =
                read_utf8(op_name_ptr, op_name_len).map_err(|st| (st, "invalid rpc op_name"))?;
            let payload =
                read_bytes(payload_ptr, payload_len).map_err(|st| (st, "invalid rpc payload"))?;
            let wire = rt.engines_b.rpc_encode_envelope(
                handle, env_kind, version, call_id, op_name, payload,
            )?;
            write_out_bytes(&wire, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "rpc_encode_envelope output buffer underbudget"))
        })
    }
}

/// Decode a framed RPC envelope through `PreparedRpcWire` into `out_meta` and payload bytes.
///
/// # Safety
/// `runtime`, `wire_ptr..wire_len`, `out_meta`, and two-phase output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rpc_decode_envelope(
    runtime: *mut MandrillRuntime,
    handle: u64,
    wire_ptr: *const u8,
    wire_len: usize,
    out_meta: *mut MandrillRpcEnvelopeMeta,
    out_payload_ptr: *mut u8,
    out_payload_cap: usize,
    out_payload_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let wire =
                read_bytes(wire_ptr, wire_len).map_err(|st| (st, "invalid rpc wire slice"))?;
            let (meta, payload) = rt.engines_b.rpc_decode_envelope(handle, wire)?;
            write_out_scalar(out_meta, meta).map_err(|st| (st, "null out_meta pointer"))?;
            write_out_bytes(&payload, out_payload_ptr, out_payload_cap, out_payload_len)
                .map_err(|st| (st, "rpc_decode_envelope payload buffer underbudget"))
        })
    }
}

/// Execute an in-process unary RPC via `rpc_operation!` + `PreparedInProcessRpcChannel`.
///
/// # Safety
/// `runtime`, input slices, and two-phase output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rpc_call_inprocess(
    runtime: *mut MandrillRuntime,
    handle: u64,
    op_name_ptr: *const u8,
    op_name_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let op_name =
                read_utf8(op_name_ptr, op_name_len).map_err(|st| (st, "invalid rpc op_name"))?;
            let payload =
                read_bytes(payload_ptr, payload_len).map_err(|st| (st, "invalid rpc payload"))?;
            let reply = rt.engines_b.rpc_call_inprocess(rt, handle, op_name, payload)?;
            write_out_bytes(&reply, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "rpc_call_inprocess output buffer underbudget"))
        })
    }
}

/// Linearly cancel an RPC stream `call_id` (`*out_cancelled = 1` once, `0` on duplicate cancel).
///
/// # Safety
/// `runtime`, `call_id_ptr..call_id_len`, and `out_cancelled` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rpc_stream_cancel(
    runtime: *mut MandrillRuntime,
    handle: u64,
    call_id_ptr: *const u8,
    call_id_len: usize,
    out_cancelled: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let call_id =
                read_utf8(call_id_ptr, call_id_len).map_err(|st| (st, "invalid rpc call_id"))?;
            let cancelled = rt.engines_b.rpc_stream_cancel(handle, call_id)?;
            write_out_scalar(out_cancelled, u32::from(cancelled))
                .map_err(|st| (st, "null out_cancelled pointer"))
        })
    }
}

// ===========================================================================
// 4. Reactivity
// ===========================================================================

/// Create a regional `PreparedAtomRegistry` + `PreparedInvalidationRegistry` + hydration handle.
///
/// # Safety
/// `runtime` must be live and `out_handle` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_reactivity_create(
    runtime: *mut MandrillRuntime,
    max_keys: usize,
    max_depth: usize,
    out_handle: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_handle.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_handle pointer"));
            }
            let id = rt.engines_b.reactivity_create(
                max_keys,
                max_depth,
                rt.env.handle_capacity(),
            )?;
            write_out_scalar(out_handle, id).map_err(|st| (st, "null out_handle pointer"))
        })
    }
}

/// Destroy a Reactivity handle and close its sealed regional `Memory` (0 leaked bytes).
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_reactivity_destroy(
    runtime: *mut MandrillRuntime,
    handle: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            rt.engines_b.reactivity_destroy(handle)
        })
    }
}

/// Set an atom value and return its committed monotonic revision from `PreparedInvalidationRegistry`.
///
/// # Safety
/// `runtime`, input slices, and `out_rev` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_reactivity_atom_set(
    runtime: *mut MandrillRuntime,
    handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
    out_rev: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid atom key"))?;
            let val = read_bytes(val_ptr, val_len).map_err(|st| (st, "invalid atom value"))?;
            let rev = rt.engines_b.reactivity_atom_set(handle, key, val)?;
            write_out_scalar(out_rev, rev).map_err(|st| (st, "null out_rev pointer"))
        })
    }
}

/// Read an atom's committed revision and current value bytes.
///
/// # Safety
/// `runtime`, `key_ptr..key_len`, `out_rev`, and two-phase output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_reactivity_atom_get(
    runtime: *mut MandrillRuntime,
    handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    out_rev: *mut u64,
    out_val_ptr: *mut u8,
    out_val_cap: usize,
    out_val_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid atom key"))?;
            let (rev, val) = rt.engines_b.reactivity_atom_get(handle, key)?;
            write_out_scalar(out_rev, rev).map_err(|st| (st, "null out_rev pointer"))?;
            write_out_bytes(&val, out_val_ptr, out_val_cap, out_val_len)
                .map_err(|st| (st, "reactivity_atom_get output buffer underbudget"))
        })
    }
}

/// Publish a key invalidation through `PreparedInvalidationRegistry` and return its new revision.
///
/// # Safety
/// `runtime`, `key_ptr..key_len`, and `out_new_rev` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_reactivity_invalidate(
    runtime: *mut MandrillRuntime,
    handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    out_new_rev: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid invalidation key"))?;
            let rev = rt.engines_b.reactivity_invalidate(handle, key)?;
            write_out_scalar(out_new_rev, rev).map_err(|st| (st, "null out_new_rev pointer"))
        })
    }
}

/// Hydrate an atom key under `policy` (`0=KeepLocal, 1=PreferHydrated, 2=FailOnConflict`)
/// via `PreparedHydrationSchema` + `PreparedSchemaMemory`.
///
/// # Safety
/// `runtime`, input slices, and two-phase output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_reactivity_hydrate(
    runtime: *mut MandrillRuntime,
    handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    hydrated_ptr: *const u8,
    hydrated_len: usize,
    policy: u32,
    out_final_ptr: *mut u8,
    out_final_cap: usize,
    out_final_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid hydration key"))?;
            let val = read_bytes(hydrated_ptr, hydrated_len)
                .map_err(|st| (st, "invalid hydrated value"))?;
            let parsed_policy = MandrillHydrationPolicy::from_u32(policy)
                .ok_or((MandrillStatus::InvalidArg, "invalid hydration policy"))?;
            let final_val = rt
                .engines_b
                .reactivity_hydrate(handle, key, val, parsed_policy)?;
            write_out_bytes(&final_val, out_final_ptr, out_final_cap, out_final_len)
                .map_err(|st| (st, "reactivity_hydrate output buffer underbudget"))
        })
    }
}

// ===========================================================================
// 5. RequestResolver / Schedule / Service / Job
// ===========================================================================

/// Evaluate one retry schedule step strictly via `effect::schedule` (`schedule!` + `Schedule::step`).
///
/// # Safety
/// `runtime`, `out_allowed`, and `out_delay_ms` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_schedule_eval(
    runtime: *mut MandrillRuntime,
    attempt: u32,
    max_attempts: u32,
    base_delay_ms: u64,
    out_allowed: *mut u32,
    out_delay_ms: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |_rt| {
            let (allowed, delay_ms) =
                batch_sched::schedule_eval(attempt, max_attempts, base_delay_ms)?;
            write_out_scalar(out_allowed, u32::from(allowed))
                .map_err(|st| (st, "null out_allowed pointer"))?;
            write_out_scalar(out_delay_ms, delay_ms)
                .map_err(|st| (st, "null out_delay_ms pointer"))
        })
    }
}

/// Deduplicate a packed LE key batch (`[count: u32]([len: u32][bytes])*`) strictly via
/// `effect::RequestResolver` (`request_resolver!` + `PreparedResolverIndex`).
///
/// # Safety
/// `runtime`, input slice, `out_unique_count`, and two-phase output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_resolver_batch_dedup(
    runtime: *mut MandrillRuntime,
    keys_packed_ptr: *const u8,
    keys_packed_len: usize,
    out_unique_count: *mut usize,
    out_dedup_ptr: *mut u8,
    out_dedup_cap: usize,
    out_dedup_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let packed = read_bytes(keys_packed_ptr, keys_packed_len)
                .map_err(|st| (st, "invalid keys_packed slice"))?;
            let (unique_count, dedup_packed) = batch_sched::resolver_batch_dedup(rt, packed)?;
            write_out_scalar(out_unique_count, unique_count)
                .map_err(|st| (st, "null out_unique_count pointer"))?;
            write_out_bytes(&dedup_packed, out_dedup_ptr, out_dedup_cap, out_dedup_len)
                .map_err(|st| (st, "resolver_batch_dedup output buffer underbudget"))
        })
    }
}

/// Execute a typed `service!` projection or `effect::job` (`0=ServiceSync, 1=BlockingJob, 2=CpuJob`).
///
/// # Safety
/// `runtime`, input slice, and two-phase output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_service_job_exec(
    runtime: *mut MandrillRuntime,
    mode: u32,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let parsed_mode = MandrillServiceJobMode::from_u32(mode)
                .ok_or((MandrillStatus::InvalidArg, "invalid service_job mode"))?;
            let payload =
                read_bytes(payload_ptr, payload_len).map_err(|st| (st, "invalid job payload"))?;
            let result = batch_sched::service_job_exec(rt, parsed_mode, payload)?;
            write_out_bytes(&result, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "service_job_exec output buffer underbudget"))
        })
    }
}
