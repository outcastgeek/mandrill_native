//! Opt-in zero-cost Group B `crates/effect` engines:
//! - [`eventlog`]: `PreparedMemoryEventJournal`, `PreparedMemoryProjectionStore`, `MemoryRetentionAuthority` / `CompactionPermit`
//! - [`rpc`]: `PreparedRpcMemory`, `PreparedRpcWire`, `PreparedInProcessRpcChannel`, `PreparedRpcClient`
//! - [`reactivity`]: `PreparedInvalidationRegistry`, `PreparedAtomRegistry`, `PreparedHydrationSchema`
//! - [`batch_sched`]: `request_resolver!` + `PreparedResolverIndex`, `schedule!`, `service!`, and `effect::job`
//!
//! Zero-cost guarantee: [`EnginesBState::new`] allocates **0 bytes** until an engine handle is
//! explicitly created. Every live handle owns its own sealed regional `Memory<'static>` funded via
//! `effect::memory::MemoryPlan`, and [`EnginesBState::shutdown`] seals and closes all handles with
//! **0 leaked bytes**.

pub mod batch_sched;
mod eventlog;
mod reactivity;
mod rpc;

use crate::abi::MandrillStatus;
use crate::engines_b_abi::{
    MandrillEnginesBStats, MandrillHydrationPolicy, MandrillRpcEnvelopeKind,
    MandrillRpcEnvelopeMeta,
};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{BASE_ALIGNMENT, align_up_usize, root_control_bytes};
use crate::runtime::MandrillRuntimeInner;
use effect::memory::{
    Bytes, MemoryError, MemoryPlan, MemoryPolicy, MetadataLock, Partition, PreparedMemory,
    RegionId,
};
use effect_server::partition_demand::{PartitionDemand, sequential_allocation_charge};
use std::alloc::{Layout, System};
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};

const HEX_DIGITS: &[u8; 16] = b"0123456789abcdef";

/// Encode arbitrary binary bytes as lowercase ASCII hex without slice indexing.
#[must_use]
pub fn encode_hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    for &b in bytes {
        let hi = HEX_DIGITS.get(usize::from(b >> 4)).copied().unwrap_or(b'0');
        let lo = HEX_DIGITS
            .get(usize::from(b & 0x0f))
            .copied()
            .unwrap_or(b'0');
        out.push(char::from(hi));
        out.push(char::from(lo));
    }
    out
}

const fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Decode ASCII hex into raw bytes without slice indexing.
pub fn decode_hex(s: &str) -> Result<Vec<u8>, MandrillStatus> {
    let (chunks, remainder) = s.as_bytes().as_chunks::<2>();
    if !remainder.is_empty() {
        return Err(MandrillStatus::ProtocolError);
    }
    let mut out = Vec::with_capacity(chunks.len());
    for &[hi_b, lo_b] in chunks {
        let hi = hex_nibble(hi_b).ok_or(MandrillStatus::ProtocolError)?;
        let lo = hex_nibble(lo_b).ok_or(MandrillStatus::ProtocolError)?;
        out.push((hi << 4) | lo);
    }
    Ok(out)
}

/// Compute exact worst-case regional partition demand from `crates/effect` payload bytes
/// and regional allocation count using `effect_server::partition_demand::sequential_allocation_charge`.
pub fn exact_region_demand(
    payload: Bytes,
    allocs: usize,
    max_align: usize,
) -> Result<PartitionDemand, MemoryError> {
    let align = max_align.max(BASE_ALIGNMENT);
    let unit_layout =
        Layout::from_size_align(align, align).map_err(|_| MemoryError::InvalidLayout)?;
    let per_alloc_overhead = sequential_allocation_charge(unit_layout)?.get();
    let overhead = per_alloc_overhead
        .checked_mul(allocs)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let bytes = payload.checked_add(Bytes::new(overhead))?;
    Ok(PartitionDemand {
        bytes,
        alignment: align,
        allocations: allocs,
    })
}

/// Prepare a single-partition regional `PreparedMemory<'static>` under `MemoryPolicy::PreparedReuse`.
pub fn prepare_engine_region(
    region: RegionId,
    demand: PartitionDemand,
) -> BridgeResult<PreparedMemory<'static>> {
    let map_err = |e| (map_memory_status(e), "engines_b regional memory plan refused");
    let align = demand.alignment.max(BASE_ALIGNMENT);
    let part_bytes = align_up_usize(demand.bytes.get().max(align), align).map_err(map_err)?;
    let ctrl = root_control_bytes(1, align).map_err(map_err)?;
    let total = ctrl
        .checked_add(part_bytes)
        .and_then(|n| align_up_usize(n, align).ok())
        .ok_or((MandrillStatus::InvalidConfig, "engines_b region total overflow"))?;
    let parts = [Partition {
        id: region,
        capacity: Bytes::new(part_bytes),
    }];
    MemoryPlan::new(Bytes::new(total), &parts)
        .and_then(|p| p.policy(MemoryPolicy::PreparedReuse).alignment(align))
        .and_then(|p| p.prepare_in(System))
        .map_err(map_err)
}

/// Runtime-owned registry for opt-in Group B `crates/effect` engine handles.
pub struct EnginesBState {
    next_handle: AtomicU64,
    total_reserved_bytes: AtomicU64,
    eventlogs: MetadataLock<BTreeMap<u64, eventlog::LiveEventLog>>,
    rpcs: MetadataLock<BTreeMap<u64, rpc::LiveRpc>>,
    reactivities: MetadataLock<BTreeMap<u64, reactivity::LiveReactivity>>,
}

impl Default for EnginesBState {
    fn default() -> Self {
        Self::new()
    }
}

impl EnginesBState {
    /// Construct an empty zero-cost Group B state (allocates 0 bytes).
    #[must_use]
    pub const fn new() -> Self {
        Self {
            next_handle: AtomicU64::new(1),
            total_reserved_bytes: AtomicU64::new(0),
            eventlogs: MetadataLock::new(BTreeMap::new()),
            rpcs: MetadataLock::new(BTreeMap::new()),
            reactivities: MetadataLock::new(BTreeMap::new()),
        }
    }

    /// Snapshot active handle counts and total committed regional bytes (`0` when unused).
    #[must_use]
    pub fn stats(&self) -> MandrillEnginesBStats {
        let ev = u64::try_from(self.eventlogs.with(|m| m.len())).unwrap_or(u64::MAX);
        let rp = u64::try_from(self.rpcs.with(|m| m.len())).unwrap_or(u64::MAX);
        let re = u64::try_from(self.reactivities.with(|m| m.len())).unwrap_or(u64::MAX);
        MandrillEnginesBStats {
            active_handles: ev.saturating_add(rp).saturating_add(re),
            total_reserved_bytes: self.total_reserved_bytes.load(Ordering::Acquire),
            eventlog_handles: ev,
            rpc_handles: rp,
            reactivity_handles: re,
        }
    }

    /// Deterministically close and release all live Group B engine handles and their sealed regions.
    pub fn shutdown(&self) {
        let evs = self.eventlogs.with(core::mem::take);
        for (_, live) in evs {
            live.close();
        }
        let rpcs = self.rpcs.with(core::mem::take);
        for (_, live) in rpcs {
            live.close();
        }
        let reacts = self.reactivities.with(core::mem::take);
        for (_, live) in reacts {
            live.close();
        }
        self.total_reserved_bytes.store(0, Ordering::Release);
    }

    fn alloc_handle(&self) -> u64 {
        self.next_handle.fetch_add(1, Ordering::Relaxed)
    }

    fn add_reserved(&self, bytes: u64) {
        self.total_reserved_bytes.fetch_add(bytes, Ordering::AcqRel);
    }

    fn sub_reserved(&self, bytes: u64) {
        let _ = self
            .total_reserved_bytes
            .try_update(Ordering::AcqRel, Ordering::Acquire, |cur| {
                Some(cur.saturating_sub(bytes))
            });
    }

    // -----------------------------------------------------------------------
    // EventLog & Projections
    // -----------------------------------------------------------------------

    pub(crate) fn eventlog_create(&self, max_events: usize) -> BridgeResult<u64> {
        let live = eventlog::LiveEventLog::create(max_events)?;
        let reserved = live.reserved_bytes();
        let id = self.alloc_handle();
        self.eventlogs.with(|m| {
            let _ = m.insert(id, live);
        });
        self.add_reserved(reserved);
        Ok(id)
    }

    pub(crate) fn eventlog_destroy(&self, handle: u64) -> BridgeResult<()> {
        let live = self
            .eventlogs
            .with(|m| m.remove(&handle))
            .ok_or((MandrillStatus::NotFound, "eventlog handle not found"))?;
        let reserved = live.reserved_bytes();
        live.close();
        self.sub_reserved(reserved);
        Ok(())
    }

    pub(crate) fn eventlog_append(
        &self,
        handle: u64,
        event_id: &str,
        event_type: &str,
        payload: &[u8],
    ) -> BridgeResult<(u64, bool)> {
        self.eventlogs.with(|m| {
            let live = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "eventlog handle not found"))?;
            live.append(event_id, event_type, payload)
        })
    }

    pub(crate) fn eventlog_read_from(
        &self,
        handle: u64,
        from_seq: u64,
        max_items: usize,
    ) -> BridgeResult<Vec<u8>> {
        self.eventlogs.with(|m| {
            let live = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "eventlog handle not found"))?;
            live.read_from_packed(from_seq, max_items)
        })
    }

    pub(crate) fn eventlog_projection_advance(
        &self,
        handle: u64,
        proj_name: &str,
        target_seq: u64,
    ) -> BridgeResult<u64> {
        self.eventlogs.with(|m| {
            let live = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "eventlog handle not found"))?;
            live.projection_advance(proj_name, target_seq)
        })
    }

    pub(crate) fn eventlog_compact(
        &self,
        handle: u64,
        compact_up_to: u64,
        min_retained_seq: u64,
        has_permit: bool,
    ) -> BridgeResult<usize> {
        self.eventlogs.with(|m| {
            let live = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "eventlog handle not found"))?;
            live.compact(compact_up_to, min_retained_seq, has_permit)
        })
    }

    // -----------------------------------------------------------------------
    // Typed RPC
    // -----------------------------------------------------------------------

    pub(crate) fn rpc_create(
        &self,
        max_payload_bytes: usize,
        max_inflight: usize,
    ) -> BridgeResult<u64> {
        let live = rpc::LiveRpc::create(max_payload_bytes, max_inflight)?;
        let reserved = live.reserved_bytes();
        let id = self.alloc_handle();
        self.rpcs.with(|m| {
            let _ = m.insert(id, live);
        });
        self.add_reserved(reserved);
        Ok(id)
    }

    pub(crate) fn rpc_destroy(&self, handle: u64) -> BridgeResult<()> {
        let live = self
            .rpcs
            .with(|m| m.remove(&handle))
            .ok_or((MandrillStatus::NotFound, "rpc handle not found"))?;
        let reserved = live.reserved_bytes();
        live.close();
        self.sub_reserved(reserved);
        Ok(())
    }

    pub(crate) fn rpc_encode_envelope(
        &self,
        handle: u64,
        kind: MandrillRpcEnvelopeKind,
        version: u32,
        call_id: &str,
        op_name: &str,
        payload: &[u8],
    ) -> BridgeResult<Vec<u8>> {
        self.rpcs.with(|m| {
            let live = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "rpc handle not found"))?;
            live.encode_envelope(kind, version, call_id, op_name, payload)
        })
    }

    pub(crate) fn rpc_decode_envelope(
        &self,
        handle: u64,
        wire_bytes: &[u8],
    ) -> BridgeResult<(MandrillRpcEnvelopeMeta, Vec<u8>)> {
        self.rpcs.with(|m| {
            let live = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "rpc handle not found"))?;
            live.decode_envelope(wire_bytes)
        })
    }

    pub(crate) fn rpc_call_inprocess(
        &self,
        rt: &MandrillRuntimeInner,
        handle: u64,
        op_name: &str,
        payload: &[u8],
    ) -> BridgeResult<Vec<u8>> {
        let snapshot = self.rpcs.with(|m| {
            let live = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "rpc handle not found"))?;
            live.snapshot_for_call()
        })?;
        snapshot.call_inprocess(rt, op_name, payload)
    }

    pub(crate) fn rpc_stream_cancel(&self, handle: u64, call_id: &str) -> BridgeResult<bool> {
        self.rpcs.with(|m| {
            let live = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "rpc handle not found"))?;
            live.stream_cancel(call_id)
        })
    }

    // -----------------------------------------------------------------------
    // Reactivity
    // -----------------------------------------------------------------------

    pub(crate) fn reactivity_create(&self, max_keys: usize, max_depth: usize) -> BridgeResult<u64> {
        let live = reactivity::LiveReactivity::create(max_keys, max_depth)?;
        let reserved = live.reserved_bytes();
        let id = self.alloc_handle();
        self.reactivities.with(|m| {
            let _ = m.insert(id, live);
        });
        self.add_reserved(reserved);
        Ok(id)
    }

    pub(crate) fn reactivity_destroy(&self, handle: u64) -> BridgeResult<()> {
        let live = self
            .reactivities
            .with(|m| m.remove(&handle))
            .ok_or((MandrillStatus::NotFound, "reactivity handle not found"))?;
        let reserved = live.reserved_bytes();
        live.close();
        self.sub_reserved(reserved);
        Ok(())
    }

    pub(crate) fn reactivity_atom_set(
        &self,
        handle: u64,
        key: &str,
        val: &[u8],
    ) -> BridgeResult<u64> {
        self.reactivities.with(|m| {
            let live = m
                .get_mut(&handle)
                .ok_or((MandrillStatus::NotFound, "reactivity handle not found"))?;
            live.atom_set(key, val)
        })
    }

    pub(crate) fn reactivity_atom_get(&self, handle: u64, key: &str) -> BridgeResult<(u64, Vec<u8>)> {
        self.reactivities.with(|m| {
            let live = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "reactivity handle not found"))?;
            live.atom_get(key)
        })
    }

    pub(crate) fn reactivity_invalidate(&self, handle: u64, key: &str) -> BridgeResult<u64> {
        self.reactivities.with(|m| {
            let live = m
                .get(&handle)
                .ok_or((MandrillStatus::NotFound, "reactivity handle not found"))?;
            live.invalidate(key)
        })
    }

    pub(crate) fn reactivity_hydrate(
        &self,
        handle: u64,
        key: &str,
        hydrated_val: &[u8],
        policy: MandrillHydrationPolicy,
    ) -> BridgeResult<Vec<u8>> {
        self.reactivities.with(|m| {
            let live = m
                .get_mut(&handle)
                .ok_or((MandrillStatus::NotFound, "reactivity handle not found"))?;
            live.hydrate(key, hydrated_val, policy)
        })
    }
}
