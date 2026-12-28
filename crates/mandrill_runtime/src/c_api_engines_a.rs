//! Thin C-ABI exports for Phase R16a opt-in zero-cost `crates/effect` Group A engines:
//! - Status/Zero-cost audit (`mandrill_engines_a_stats`)
//! - STM (`effect::transactional`: `TransactionDomain`, `PreparedTxRef`, `PreparedTxQueue`)
//! - Persistence (`PreparedMemoryKeyValueStore`, `PersistedQueue`, `RateLimiter`)
//! - Workflow (`PreparedMemoryWorkflowEngine`, replay idempotency, LIFO compensation)
//! - Cluster (`MemoryClusterMessageStore`, `PreparedClusterRunnerMemory`, generation fencing).

use crate::abi::{MandrillRuntime, MandrillStatus, MandrillSubsystem};
use crate::engines_a::cluster::ClusterHandle;
use crate::engines_a::persistence::{
    KvHandle, PersistQueueHandle, QueueClaimResult, RateLimitHandle,
};
use crate::engines_a::stm::StmHandle;
use crate::engines_a::workflow::WorkflowHandle;
use crate::engines_a_abi::{
    MandrillEnginesAStats, MandrillPersistKvConfig, MandrillQueueSettleAction,
    MandrillRateLimitSignal, MandrillStmConfig, MandrillStmReadEntry, MandrillStmWriteEntry,
};
use crate::ffi::{
    BridgeResult, read_bytes, read_slice, read_utf8, require_writable_out_buf, run_ffi_rt,
    write_out_bytes, write_out_scalar, write_out_str,
};
use std::sync::Arc;

const fn parse_settle_action(raw: u32) -> BridgeResult<MandrillQueueSettleAction> {
    match raw {
        0 => Ok(MandrillQueueSettleAction::Ack),
        1 => Ok(MandrillQueueSettleAction::Requeue),
        2 => Ok(MandrillQueueSettleAction::DeadLetter),
        _ => Err((MandrillStatus::InvalidArg, "invalid queue settle action")),
    }
}

const fn parse_ratelimit_signal(raw: u32) -> BridgeResult<MandrillRateLimitSignal> {
    match raw {
        0 => Ok(MandrillRateLimitSignal::Healthy),
        1 => Ok(MandrillRateLimitSignal::Overloaded),
        _ => Err((MandrillStatus::InvalidArg, "invalid ratelimit signal")),
    }
}

unsafe fn read_stm_reads(
    ptr: *const MandrillStmReadEntry,
    len: usize,
) -> BridgeResult<Vec<(u64, u64)>> {
    if len == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err((MandrillStatus::InvalidArg, "null STM reads_ptr"));
    }
    // SAFETY: caller guarantees `ptr..len` is readable.
    let slice = unsafe { core::slice::from_raw_parts(ptr, len) };
    let mut out = Vec::with_capacity(len);
    for entry in slice {
        out.push((entry.ref_id, entry.expected_ver));
    }
    Ok(out)
}

unsafe fn read_stm_writes(
    ptr: *const MandrillStmWriteEntry,
    len: usize,
) -> BridgeResult<Vec<(u64, Vec<u8>)>> {
    if len == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err((MandrillStatus::InvalidArg, "null STM writes_ptr"));
    }
    // SAFETY: caller guarantees `ptr..len` is readable.
    let slice = unsafe { core::slice::from_raw_parts(ptr, len) };
    let mut out = Vec::with_capacity(len);
    for entry in slice {
        // SAFETY: caller guarantees borrowed slice in each write entry is readable.
        let bytes =
            unsafe { read_slice(entry.value) }.map_err(|st| (st, "invalid STM write slice"))?;
        out.push((entry.ref_id, bytes.to_vec()));
    }
    Ok(out)
}

// ===========================================================================
// 1. Status & Zero-Cost Audit
// ===========================================================================

/// Snapshot active Group A engine handle counts and total reserved regional bytes.
///
/// # Safety
/// `runtime` must be live and `out_stats` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_engines_a_stats(
    runtime: *mut MandrillRuntime,
    out_stats: *mut MandrillEnginesAStats,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            write_out_scalar(out_stats, rt.engines_a.stats())
                .map_err(|st| (st, "null out_stats pointer"))
        })
    }
}

// ===========================================================================
// 2. STM (`effect::transactional`)
// ===========================================================================

/// Create a regional opt-in STM engine (`TransactionDomain` + `PreparedTxQueue`).
///
/// # Safety
/// `runtime` must be live; `cfg_ptr` may be null (defaults) or readable; `out_handle` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_stm_create(
    runtime: *mut MandrillRuntime,
    cfg_ptr: *const MandrillStmConfig,
    out_handle: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_handle.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_handle pointer"));
            }
            let cfg = if cfg_ptr.is_null() {
                MandrillStmConfig::defaults()
            } else {
                *cfg_ptr
            };
            let alloc = crate::memory::clone_region_alloc(
                &rt.engines_a.alloc,
                "stm allocator clone refused",
            )?;
            let handle = Arc::new(StmHandle::create(alloc, cfg)?);
            let id = rt.engines_a.next_handle_id();
            if let Err((st, msg, rejected)) = rt.engines_a.stm.try_insert_in(
                &rt.engines_a.alloc,
                rt.env.handle_capacity(),
                id,
                handle,
                "STM handle table refused",
            ) {
                rejected.close();
                return Err((st, msg));
            }
            write_out_scalar(out_handle, id).map_err(|st| (st, "null out_handle pointer"))
        })
    }
}

/// Destroy an opt-in STM engine handle and seal/release its regional memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_stm_destroy(
    runtime: *mut MandrillRuntime,
    handle: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let removed = rt.engines_a.stm.remove(&handle);
            removed.map_or(Err((MandrillStatus::NotFound, "STM handle not found")), |h| {
                h.close();
                Ok(())
            })
        })
    }
}

/// Allocate a versioned `PreparedTxRef` inside `handle` initialized to version 1.
///
/// # Safety
/// `runtime` must be live; `initial_val_ptr..initial_val_len` readable; `out_ref_id` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_stm_ref_create(
    runtime: *mut MandrillRuntime,
    handle: u64,
    initial_val_ptr: *const u8,
    initial_val_len: usize,
    out_ref_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let initial = read_bytes(initial_val_ptr, initial_val_len)
                .map_err(|st| (st, "invalid STM initial value bytes"))?;
            let stm = rt
                .engines_a
                .stm
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "STM handle not found"))?;
            let ref_id = stm.ref_create(initial)?;
            write_out_scalar(out_ref_id, ref_id).map_err(|st| (st, "null out_ref_id pointer"))
        })
    }
}

/// Atomically read `(version, bytes)` from a registered `PreparedTxRef`.
///
/// # Safety
/// `runtime` must be live; `out_ver` and two-phase output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_stm_ref_get(
    runtime: *mut MandrillRuntime,
    handle: u64,
    ref_id: u64,
    out_ver: *mut u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let stm = rt
                .engines_a
                .stm
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "STM handle not found"))?;
            let (ver, bytes) = stm.ref_get(rt, ref_id)?;
            write_out_scalar(out_ver, ver).map_err(|st| (st, "null out_ver pointer"))?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "STM ref_get output buffer underbudget"))
        })
    }
}

/// Execute an atomic all-or-nothing optimistic read-set validation + version-bumping write commit.
///
/// # Safety
/// `runtime` must be live; `reads_ptr`/`writes_ptr` readable when non-empty; `out_committed` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_stm_tx_commit(
    runtime: *mut MandrillRuntime,
    handle: u64,
    reads_ptr: *const MandrillStmReadEntry,
    reads_len: usize,
    writes_ptr: *const MandrillStmWriteEntry,
    writes_len: usize,
    out_committed: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let reads = read_stm_reads(reads_ptr, reads_len)?;
            let writes = read_stm_writes(writes_ptr, writes_len)?;
            let stm = rt
                .engines_a
                .stm
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "STM handle not found"))?;
            let committed = stm.tx_commit(rt, &reads, &writes)?;
            write_out_scalar(out_committed, u32::from(committed))
                .map_err(|st| (st, "null out_committed pointer"))
        })
    }
}

/// Atomically enqueue an item onto `handle`'s regional `PreparedTxQueue`.
///
/// # Safety
/// `runtime` must be live; `item_ptr..item_len` readable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_stm_queue_offer(
    runtime: *mut MandrillRuntime,
    handle: u64,
    item_ptr: *const u8,
    item_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let item = read_bytes(item_ptr, item_len)
                .map_err(|st| (st, "invalid STM queue item bytes"))?;
            let stm = rt
                .engines_a
                .stm
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "STM handle not found"))?;
            stm.queue_offer(rt, item)
        })
    }
}

/// Atomically dequeue the front item from `handle`'s regional `PreparedTxQueue`.
///
/// # Safety
/// `runtime` must be live; two-phase output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_stm_queue_take(
    runtime: *mut MandrillRuntime,
    handle: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let stm = rt
                .engines_a
                .stm
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "STM handle not found"))?;
            let item = stm.queue_take(rt)?;
            write_out_bytes(&item, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "STM queue_take output buffer underbudget"))
        })
    }
}

// ===========================================================================
// 3. Persistence: `PreparedMemoryKeyValueStore`
// ===========================================================================

/// Create a regional opt-in `PreparedMemoryKeyValueStore`.
///
/// # Safety
/// `runtime` must be live; `cfg_ptr` may be null (defaults) or readable; `out_handle` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_kv_create(
    runtime: *mut MandrillRuntime,
    cfg_ptr: *const MandrillPersistKvConfig,
    out_handle: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_handle.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_handle pointer"));
            }
            let cfg = if cfg_ptr.is_null() {
                MandrillPersistKvConfig::defaults()
            } else {
                *cfg_ptr
            };
            let alloc = crate::memory::clone_region_alloc(
                &rt.engines_a.alloc,
                "persist kv allocator clone refused",
            )?;
            let kv = Arc::new(KvHandle::create(alloc, cfg)?);
            let id = rt.engines_a.next_handle_id();
            if let Err((st, msg, rejected)) = rt.engines_a.persist_kv.try_insert_in(
                &rt.engines_a.alloc,
                rt.env.handle_capacity(),
                id,
                kv,
                "persist KV handle table refused",
            ) {
                drop(rejected);
                return Err((st, msg));
            }
            write_out_scalar(out_handle, id).map_err(|st| (st, "null out_handle pointer"))
        })
    }
}

/// Destroy an opt-in KV store handle and release its regional memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_kv_destroy(
    runtime: *mut MandrillRuntime,
    handle: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let removed = rt.engines_a.persist_kv.remove(&handle);
            if removed.is_some() {
                Ok(())
            } else {
                Err((MandrillStatus::NotFound, "persist KV handle not found"))
            }
        })
    }
}

/// Put a key/value entry with optional TTL (`ttl_ms == 0` => no expiry) and return its revision.
///
/// # Safety
/// `runtime` must be live; `key`/`val` slices readable; `out_rev` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_kv_put(
    runtime: *mut MandrillRuntime,
    handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
    ttl_ms: u64,
    out_rev: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid KV key bytes"))?;
            let val = read_bytes(val_ptr, val_len).map_err(|st| (st, "invalid KV value bytes"))?;
            let kv = rt
                .engines_a
                .persist_kv
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "persist KV handle not found"))?;
            let rev = kv.put(rt, key, val, ttl_ms)?;
            write_out_scalar(out_rev, rev).map_err(|st| (st, "null out_rev pointer"))
        })
    }
}

/// Read an unexpired key/value entry and its authoritative `StoreRevision`.
///
/// # Safety
/// `runtime` must be live; `key` slice readable; `out_rev` and output buffer writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_kv_get(
    runtime: *mut MandrillRuntime,
    handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    out_rev: *mut u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid KV key bytes"))?;
            let kv = rt
                .engines_a
                .persist_kv
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "persist KV handle not found"))?;
            let (rev, bytes) = kv.get(rt, key)?;
            write_out_scalar(out_rev, rev).map_err(|st| (st, "null out_rev pointer"))?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "KV get output buffer underbudget"))
        })
    }
}

/// Linearizable compare-and-swap on `key` guarded by `expected_rev` (`0` => absent).
///
/// # Safety
/// `runtime` must be live; `key`/`new_val` slices readable; `out_new_rev`/`out_swapped` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_kv_cas(
    runtime: *mut MandrillRuntime,
    handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    expected_rev: u64,
    new_val_ptr: *const u8,
    new_val_len: usize,
    ttl_ms: u64,
    out_new_rev: *mut u64,
    out_swapped: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid KV key bytes"))?;
            let val = read_bytes(new_val_ptr, new_val_len)
                .map_err(|st| (st, "invalid KV new_val bytes"))?;
            let kv = rt
                .engines_a
                .persist_kv
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "persist KV handle not found"))?;
            let (new_rev, swapped) = kv.cas(rt, key, expected_rev, val, ttl_ms)?;
            write_out_scalar(out_new_rev, new_rev).map_err(|st| (st, "null out_new_rev"))?;
            write_out_scalar(out_swapped, u32::from(swapped))
                .map_err(|st| (st, "null out_swapped"))
        })
    }
}

/// Remove an entry by key from a regional KV store.
///
/// # Safety
/// `runtime` must be live; `key` slice readable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_kv_remove(
    runtime: *mut MandrillRuntime,
    handle: u64,
    key_ptr: *const u8,
    key_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid KV key bytes"))?;
            let kv = rt
                .engines_a
                .persist_kv
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "persist KV handle not found"))?;
            kv.remove(key)
        })
    }
}

/// Reclaim all expired KV entries against the runtime wall clock.
///
/// # Safety
/// `runtime` must be live and `out_removed` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_kv_cleanup_expired(
    runtime: *mut MandrillRuntime,
    handle: u64,
    out_removed: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let kv = rt
                .engines_a
                .persist_kv
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "persist KV handle not found"))?;
            let removed = kv.cleanup_expired(rt);
            write_out_scalar(out_removed, removed).map_err(|st| (st, "null out_removed pointer"))
        })
    }
}

// ===========================================================================
// 4. Persistence: `PersistedQueue` (Generation-Fenced)
// ===========================================================================

/// Create a bounded generation-fenced `PersistedQueue` engine handle.
///
/// # Safety
/// `runtime` must be live and `out_handle` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_queue_create(
    runtime: *mut MandrillRuntime,
    capacity: usize,
    out_handle: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_handle.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_handle pointer"));
            }
            let q = Arc::new(PersistQueueHandle::create(capacity)?);
            let id = rt.engines_a.next_handle_id();
            if let Err((st, msg, rejected)) = rt.engines_a.persist_queue.try_insert_in(
                &rt.engines_a.alloc,
                rt.env.handle_capacity(),
                id,
                q,
                "persist queue handle table refused",
            ) {
                rejected.close();
                return Err((st, msg));
            }
            write_out_scalar(out_handle, id).map_err(|st| (st, "null out_handle pointer"))
        })
    }
}

/// Destroy an opt-in `PersistedQueue` handle.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_queue_destroy(
    runtime: *mut MandrillRuntime,
    handle: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let removed = rt.engines_a.persist_queue.remove(&handle);
            removed.map_or(
                Err((MandrillStatus::NotFound, "persist queue handle not found")),
                |q| {
                    q.close();
                    Ok(())
                },
            )
        })
    }
}

/// Offer a payload onto a `PersistedQueue`, returning its assigned `message_id`.
///
/// # Safety
/// `runtime` must be live; `payload` slice readable; `out_id` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_queue_offer(
    runtime: *mut MandrillRuntime,
    handle: u64,
    payload_ptr: *const u8,
    payload_len: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let payload = read_bytes(payload_ptr, payload_len)
                .map_err(|st| (st, "invalid queue payload bytes"))?;
            let q = rt
                .engines_a
                .persist_queue
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "persist queue handle not found"))?;
            let id = q.offer(rt, payload)?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Claim one ready message with a fenced `(claim_id, generation)` token and payload bytes.
///
/// # Safety
/// `runtime` must be live; `out_claim_id`, `out_generation`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_queue_claim(
    runtime: *mut MandrillRuntime,
    handle: u64,
    out_claim_id: *mut u64,
    out_generation: *mut u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_claim_id.is_null() || out_generation.is_null() || out_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null output pointer in queue claim"));
            }
            let q = rt
                .engines_a
                .persist_queue
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "persist queue handle not found"))?;
            match q.claim(rt, out_cap)? {
                QueueClaimResult::Underbudget(needed) => {
                    write_out_scalar(out_len, needed).map_err(|st| (st, "null out_len"))?;
                    Err((
                        MandrillStatus::MemoryUnderbudget,
                        "persist queue claim output buffer underbudget",
                    ))
                }
                QueueClaimResult::Claimed {
                    claim_id,
                    generation,
                    payload,
                } => {
                    write_out_scalar(out_claim_id, claim_id)
                        .map_err(|st| (st, "null out_claim_id"))?;
                    write_out_scalar(out_generation, generation)
                        .map_err(|st| (st, "null out_generation"))?;
                    write_out_bytes(&payload, out_ptr, out_cap, out_len)
                        .map_err(|st| (st, "persist queue claim write failed"))
                }
            }
        })
    }
}

/// Settle a claimed message (`0=Ack, 1=Requeue, 2=DeadLetter`), fenced by `claim_gen`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_persist_queue_settle(
    runtime: *mut MandrillRuntime,
    handle: u64,
    claim_id: u64,
    claim_gen: u64,
    action: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let parsed = parse_settle_action(action)?;
            let q = rt
                .engines_a
                .persist_queue
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "persist queue handle not found"))?;
            q.settle(rt, claim_id, claim_gen, parsed)
        })
    }
}

// ===========================================================================
// 5. Persistence: `RateLimiter` (`FixedWindow` / `AdaptiveWindowPolicy`)
// ===========================================================================

/// Create a `RateLimiter` handle (`min_limit == 0 && max_limit == 0` => fixed window, else adaptive).
///
/// # Safety
/// `runtime` must be live and `out_handle` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ratelimit_create(
    runtime: *mut MandrillRuntime,
    limit: u64,
    window_ms: u64,
    min_limit: u64,
    max_limit: u64,
    out_handle: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_handle.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_handle pointer"));
            }
            let rl = Arc::new(RateLimitHandle::create(
                limit, window_ms, min_limit, max_limit,
            )?);
            let id = rt.engines_a.next_handle_id();
            if let Err((st, msg, rejected)) = rt.engines_a.ratelimit.try_insert_in(
                &rt.engines_a.alloc,
                rt.env.handle_capacity(),
                id,
                rl,
                "ratelimit handle table refused",
            ) {
                drop(rejected);
                return Err((st, msg));
            }
            write_out_scalar(out_handle, id).map_err(|st| (st, "null out_handle pointer"))
        })
    }
}

/// Destroy an opt-in `RateLimiter` handle.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ratelimit_destroy(
    runtime: *mut MandrillRuntime,
    handle: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let removed = rt.engines_a.ratelimit.remove(&handle);
            if removed.is_some() {
                Ok(())
            } else {
                Err((MandrillStatus::NotFound, "ratelimit handle not found"))
            }
        })
    }
}

/// Check rate-limit admission for `key`, writing `out_allowed` (`0`/`1`) and `out_remaining`.
///
/// # Safety
/// `runtime` must be live; `key` slice readable; `out_allowed` and `out_remaining` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ratelimit_check(
    runtime: *mut MandrillRuntime,
    handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    out_allowed: *mut u32,
    out_remaining: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let key = read_bytes(key_ptr, key_len)
                .map_err(|st| (st, "invalid ratelimit key bytes"))?;
            let rl = rt
                .engines_a
                .ratelimit
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "ratelimit handle not found"))?;
            let (allowed, remaining) = rl.check(rt, key)?;
            write_out_scalar(out_allowed, u32::from(allowed))
                .map_err(|st| (st, "null out_allowed"))?;
            write_out_scalar(out_remaining, remaining)
                .map_err(|st| (st, "null out_remaining"))
        })
    }
}

/// Record adaptive feedback (`0=Healthy, 1=Overloaded`) and return the updated window limit.
///
/// # Safety
/// `runtime` must be live; `key` slice readable; `out_new_limit` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_ratelimit_feedback(
    runtime: *mut MandrillRuntime,
    handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    signal: u32,
    out_new_limit: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let key = read_bytes(key_ptr, key_len)
                .map_err(|st| (st, "invalid ratelimit key bytes"))?;
            let parsed = parse_ratelimit_signal(signal)?;
            let rl = rt
                .engines_a
                .ratelimit
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "ratelimit handle not found"))?;
            let new_limit = rl.feedback(rt, key, parsed)?;
            write_out_scalar(out_new_limit, new_limit)
                .map_err(|st| (st, "null out_new_limit pointer"))
        })
    }
}

// ===========================================================================
// 6. Workflow (`PreparedMemoryWorkflowEngine`)
// ===========================================================================

/// Create a regional opt-in `PreparedMemoryWorkflowEngine` handle.
///
/// # Safety
/// `runtime` must be live and `out_handle` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_workflow_engine_create(
    runtime: *mut MandrillRuntime,
    max_steps: u32,
    max_history: u32,
    out_handle: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_handle.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_handle pointer"));
            }
            let alloc = crate::memory::clone_region_alloc(
                &rt.engines_a.alloc,
                "workflow allocator clone refused",
            )?;
            let wf = Arc::new(WorkflowHandle::create(
                alloc,
                max_steps,
                max_history,
            )?);
            let id = rt.engines_a.next_handle_id();
            if let Err((st, msg, rejected)) = rt.engines_a.workflow.try_insert_in(
                &rt.engines_a.alloc,
                rt.env.handle_capacity(),
                id,
                wf,
                "workflow handle table refused",
            ) {
                rejected.shutdown();
                return Err((st, msg));
            }
            write_out_scalar(out_handle, id).map_err(|st| (st, "null out_handle pointer"))
        })
    }
}

/// Shut down and destroy an opt-in `PreparedMemoryWorkflowEngine` handle.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_workflow_engine_destroy(
    runtime: *mut MandrillRuntime,
    handle: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let removed = rt.engines_a.workflow.remove(&handle);
            removed.map_or(
                Err((MandrillStatus::NotFound, "workflow engine handle not found")),
                |wf| {
                    wf.shutdown();
                    Ok(())
                },
            )
        })
    }
}

/// Execute or replay a durable workflow run with LIFO compensation when `fail_step > 0`.
///
/// # Safety
/// `runtime` must be live; `run_id`/`payload` UTF-8 slices readable; all output pointers writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_workflow_run(
    runtime: *mut MandrillRuntime,
    handle: u64,
    run_id_ptr: *const u8,
    run_id_len: usize,
    payload_ptr: *const u8,
    payload_len: usize,
    fail_step: u32,
    out_status: *mut u32,
    out_exec_count: *mut u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            require_writable_out_buf(out_ptr, out_cap, out_len)
                .map_err(|st| (st, "workflow run requires writable output buffer"))?;
            let run_id = read_utf8(run_id_ptr, run_id_len)
                .map_err(|st| (st, "invalid UTF-8 workflow run_id"))?;
            let payload = read_utf8(payload_ptr, payload_len)
                .map_err(|st| (st, "invalid UTF-8 workflow payload"))?;
            let wf = rt
                .engines_a
                .workflow
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "workflow engine handle not found"))?;
            let outcome = wf.run(rt, run_id, payload, fail_step)?;
            write_out_scalar(out_status, outcome.status as u32)
                .map_err(|st| (st, "null out_status pointer"))?;
            write_out_scalar(out_exec_count, outcome.exec_count)
                .map_err(|st| (st, "null out_exec_count pointer"))?;
            write_out_str(&outcome.result, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "workflow run output buffer underbudget"))
        })
    }
}

// ===========================================================================
// 7. Cluster (`MemoryClusterMessageStore` + `PreparedClusterRunnerMemory`)
// ===========================================================================

/// Create a regional opt-in Cluster engine handle with `shard_count` logical shards.
///
/// # Safety
/// `runtime` must be live and `out_handle` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cluster_create(
    runtime: *mut MandrillRuntime,
    shard_count: u32,
    out_handle: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_handle.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_handle pointer"));
            }
            let alloc = crate::memory::clone_region_alloc(
                &rt.engines_a.alloc,
                "cluster allocator clone refused",
            )?;
            let cl = Arc::new(ClusterHandle::create(alloc, shard_count)?);
            let id = rt.engines_a.next_handle_id();
            if let Err((st, msg, rejected)) = rt.engines_a.cluster.try_insert_in(
                &rt.engines_a.alloc,
                rt.env.handle_capacity(),
                id,
                cl,
                "cluster handle table refused",
            ) {
                drop(rejected);
                return Err((st, msg));
            }
            write_out_scalar(out_handle, id).map_err(|st| (st, "null out_handle pointer"))
        })
    }
}

/// Destroy an opt-in Cluster engine handle and release its regional memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cluster_destroy(
    runtime: *mut MandrillRuntime,
    handle: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let removed = rt.engines_a.cluster.remove(&handle);
            if removed.is_some() {
                Ok(())
            } else {
                Err((MandrillStatus::NotFound, "cluster handle not found"))
            }
        })
    }
}

/// Acquire or renew a fenced activation lease for `(entity_type, entity_id)` owned by `owner`.
///
/// # Safety
/// `runtime` must be live; UTF-8 input slices readable; `out_gen` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cluster_lease_acquire(
    runtime: *mut MandrillRuntime,
    handle: u64,
    entity_type_ptr: *const u8,
    entity_type_len: usize,
    entity_id_ptr: *const u8,
    entity_id_len: usize,
    owner_ptr: *const u8,
    owner_len: usize,
    ttl_ms: u64,
    out_gen: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let entity_type = read_utf8(entity_type_ptr, entity_type_len)
                .map_err(|st| (st, "invalid UTF-8 entity_type"))?;
            let entity_id = read_utf8(entity_id_ptr, entity_id_len)
                .map_err(|st| (st, "invalid UTF-8 entity_id"))?;
            let owner =
                read_utf8(owner_ptr, owner_len).map_err(|st| (st, "invalid UTF-8 owner"))?;
            let cl = rt
                .engines_a
                .cluster
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "cluster handle not found"))?;
            let generation = cl.lease_acquire(rt, entity_type, entity_id, owner, ttl_ms)?;
            write_out_scalar(out_gen, generation).map_err(|st| (st, "null out_gen pointer"))
        })
    }
}

/// Check whether `generation` holds an active unexpired lease at `now_ms` (`0` => runtime wall clock).
///
/// # Safety
/// `runtime` must be live; UTF-8 input slices readable; `out_valid` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cluster_lease_check(
    runtime: *mut MandrillRuntime,
    handle: u64,
    entity_type_ptr: *const u8,
    entity_type_len: usize,
    entity_id_ptr: *const u8,
    entity_id_len: usize,
    generation: u64,
    now_ms: i64,
    out_valid: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let entity_type = read_utf8(entity_type_ptr, entity_type_len)
                .map_err(|st| (st, "invalid UTF-8 entity_type"))?;
            let entity_id = read_utf8(entity_id_ptr, entity_id_len)
                .map_err(|st| (st, "invalid UTF-8 entity_id"))?;
            let cl = rt
                .engines_a
                .cluster
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "cluster handle not found"))?;
            let valid = cl.lease_check(rt, entity_type, entity_id, generation, now_ms)?;
            write_out_scalar(out_valid, u32::from(valid))
                .map_err(|st| (st, "null out_valid pointer"))
        })
    }
}

/// Dispatch a generation-fenced message through `ClusterRunner::run_next_prepared` and return reply bytes.
///
/// # Safety
/// `runtime` must be live; input slices readable; two-phase output buffer pointers writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_cluster_dispatch(
    runtime: *mut MandrillRuntime,
    handle: u64,
    entity_type_ptr: *const u8,
    entity_type_len: usize,
    entity_id_ptr: *const u8,
    entity_id_len: usize,
    generation: u64,
    payload_ptr: *const u8,
    payload_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            let entity_type = read_utf8(entity_type_ptr, entity_type_len)
                .map_err(|st| (st, "invalid UTF-8 entity_type"))?;
            let entity_id = read_utf8(entity_id_ptr, entity_id_len)
                .map_err(|st| (st, "invalid UTF-8 entity_id"))?;
            let payload = read_bytes(payload_ptr, payload_len)
                .map_err(|st| (st, "invalid cluster payload bytes"))?;
            let cl = rt
                .engines_a
                .cluster
                .get_with(&handle, Arc::clone)
                .ok_or((MandrillStatus::NotFound, "cluster handle not found"))?;
            let reply = cl.dispatch(rt, entity_type, entity_id, generation, payload)?;
            write_out_bytes(&reply, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "cluster dispatch output buffer underbudget"))
        })
    }
}
