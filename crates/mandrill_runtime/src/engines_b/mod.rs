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
use crate::ffi::{BridgeResult, RegionalHandleTable};
pub use crate::memory::exact_payload_demand as exact_region_demand;
use crate::memory::prepare_subregion_with_alloc;
use crate::runtime::{
    MandrillRuntimeEnv, MandrillRuntimeInner, status_name, u64_to_i64_sat, usize_to_i64_sat,
};
use effect::LogLevel;
use effect::memory::{MemoryPolicy, PreparedMemory, RegionAllocator, RegionId};
use effect_tracing::SinkFieldValue;
use effect_server::partition_demand::PartitionDemand;
use std::sync::Arc;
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

/// Prepare a single-partition regional `PreparedMemory<'static>` carved strictly inside `alloc`.
pub fn prepare_engine_region(
    alloc: RegionAllocator<'static>,
    region: RegionId,
    demand: PartitionDemand,
) -> BridgeResult<PreparedMemory<'static>> {
    prepare_subregion_with_alloc(
        alloc,
        region,
        demand,
        MemoryPolicy::PreparedReuse,
        "engines_b regional memory plan refused",
    )
}

/// Runtime-owned registry for opt-in Group B `crates/effect` engine handles.
pub struct EnginesBState {
    env: Arc<MandrillRuntimeEnv>,
    pub(crate) alloc: RegionAllocator<'static>,
    next_handle: AtomicU64,
    total_reserved_bytes: AtomicU64,
    eventlogs: RegionalHandleTable<eventlog::LiveEventLog>,
    rpcs: RegionalHandleTable<rpc::LiveRpc>,
    reactivities: RegionalHandleTable<reactivity::LiveReactivity>,
}

impl EnginesBState {
    /// Construct an empty zero-cost Group B state (allocates 0 bytes).
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>, alloc: RegionAllocator<'static>) -> Self {
        Self {
            env,
            alloc,
            next_handle: AtomicU64::new(1),
            total_reserved_bytes: AtomicU64::new(0),
            eventlogs: RegionalHandleTable::new(),
            rpcs: RegionalHandleTable::new(),
            reactivities: RegionalHandleTable::new(),
        }
    }

    /// Snapshot active handle counts and total committed regional bytes (`0` when unused).
    #[must_use]
    pub fn stats(&self) -> MandrillEnginesBStats {
        let ev = u64::try_from(self.eventlogs.len()).unwrap_or(u64::MAX);
        let rp = u64::try_from(self.rpcs.len()).unwrap_or(u64::MAX);
        let re = u64::try_from(self.reactivities.len()).unwrap_or(u64::MAX);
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
        self.eventlogs.drain_each(|_, live| live.close());
        self.rpcs.drain_each(|_, live| live.close());
        self.reactivities.drain_each(|_, live| live.close());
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

    pub(crate) fn eventlog_create(
        &self,
        max_events: usize,
        handle_capacity: usize,
    ) -> BridgeResult<u64> {
        let alloc = crate::memory::clone_region_alloc(
            &self.alloc,
            "eventlog allocator clone refused",
        )?;
        let live = eventlog::LiveEventLog::create(alloc, max_events)?;
        let reserved = live.reserved_bytes();
        let id = self.alloc_handle();
        if let Err((st, msg, rejected)) = self.eventlogs.try_insert_in(
            &self.alloc,
            handle_capacity,
            id,
            live,
            "eventlog handle table refused",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        self.add_reserved(reserved);
        Ok(id)
    }

    pub(crate) fn eventlog_destroy(&self, handle: u64) -> BridgeResult<()> {
        let live = self
            .eventlogs
            .remove(&handle)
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
        self.eventlogs
            .get_with(&handle, |live| live.append(event_id, event_type, payload))
            .ok_or((MandrillStatus::NotFound, "eventlog handle not found"))?
    }

    pub(crate) fn eventlog_read_from(
        &self,
        handle: u64,
        from_seq: u64,
        max_items: usize,
    ) -> BridgeResult<Vec<u8>> {
        self.eventlogs
            .get_with(&handle, |live| live.read_from_packed(from_seq, max_items))
            .ok_or((MandrillStatus::NotFound, "eventlog handle not found"))?
    }

    pub(crate) fn eventlog_projection_advance(
        &self,
        handle: u64,
        proj_name: &str,
        target_seq: u64,
    ) -> BridgeResult<u64> {
        self.eventlogs
            .get_with(&handle, |live| live.projection_advance(proj_name, target_seq))
            .ok_or((MandrillStatus::NotFound, "eventlog handle not found"))?
    }

    pub(crate) fn eventlog_compact(
        &self,
        handle: u64,
        compact_up_to: u64,
        min_retained_seq: u64,
        has_permit: bool,
    ) -> BridgeResult<usize> {
        let removed = self
            .eventlogs
            .get_with(&handle, |live| {
                live.compact(compact_up_to, min_retained_seq, has_permit)
            })
            .ok_or((MandrillStatus::NotFound, "eventlog handle not found"))??;
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "effect::eventlog",
            "eventlog.compacted",
            &[
                ("handle", SinkFieldValue::I64(u64_to_i64_sat(handle))),
                (
                    "compact_up_to",
                    SinkFieldValue::I64(u64_to_i64_sat(compact_up_to)),
                ),
                ("removed", SinkFieldValue::I64(usize_to_i64_sat(removed))),
            ],
        );
        Ok(removed)
    }

    // -----------------------------------------------------------------------
    // Typed RPC
    // -----------------------------------------------------------------------

    pub(crate) fn rpc_create(
        &self,
        max_payload_bytes: usize,
        max_inflight: usize,
        handle_capacity: usize,
    ) -> BridgeResult<u64> {
        let alloc = crate::memory::clone_region_alloc(
            &self.alloc,
            "rpc allocator clone refused",
        )?;
        let live = rpc::LiveRpc::create(alloc, max_payload_bytes, max_inflight)?;
        let reserved = live.reserved_bytes();
        let id = self.alloc_handle();
        if let Err((st, msg, rejected)) = self.rpcs.try_insert_in(
            &self.alloc,
            handle_capacity,
            id,
            live,
            "rpc handle table refused",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        self.add_reserved(reserved);
        Ok(id)
    }

    pub(crate) fn rpc_destroy(&self, handle: u64) -> BridgeResult<()> {
        let live = self
            .rpcs
            .remove(&handle)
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
        self.rpcs
            .get_with(&handle, |live| {
                live.encode_envelope(kind, version, call_id, op_name, payload)
            })
            .ok_or((MandrillStatus::NotFound, "rpc handle not found"))?
    }

    pub(crate) fn rpc_decode_envelope(
        &self,
        handle: u64,
        wire_bytes: &[u8],
    ) -> BridgeResult<(MandrillRpcEnvelopeMeta, Vec<u8>)> {
        let res = self
            .rpcs
            .get_with(&handle, |live| live.decode_envelope(wire_bytes))
            .ok_or((MandrillStatus::NotFound, "rpc handle not found"))?;
        if let Err((st, _)) = &res {
            self.env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect::rpc",
                "rpc.call.failed",
                &[
                    ("handle", SinkFieldValue::I64(u64_to_i64_sat(handle))),
                    ("op", SinkFieldValue::Str("decode_envelope")),
                    ("status", SinkFieldValue::Str(status_name(*st))),
                ],
            );
        }
        res
    }

    pub(crate) fn rpc_call_inprocess(
        &self,
        rt: &MandrillRuntimeInner,
        handle: u64,
        op_name: &str,
        payload: &[u8],
    ) -> BridgeResult<Vec<u8>> {
        let snapshot = self
            .rpcs
            .get_with(&handle, rpc::LiveRpc::snapshot_for_call)
            .ok_or((MandrillStatus::NotFound, "rpc handle not found"))??;
        snapshot.call_inprocess(rt, op_name, payload)
    }

    pub(crate) fn rpc_stream_cancel(&self, handle: u64, call_id: &str) -> BridgeResult<bool> {
        self.rpcs
            .get_with(&handle, |live| live.stream_cancel(call_id))
            .ok_or((MandrillStatus::NotFound, "rpc handle not found"))?
    }

    // -----------------------------------------------------------------------
    // Reactivity
    // -----------------------------------------------------------------------

    pub(crate) fn reactivity_create(
        &self,
        max_keys: usize,
        max_depth: usize,
        handle_capacity: usize,
    ) -> BridgeResult<u64> {
        let alloc = crate::memory::clone_region_alloc(
            &self.alloc,
            "reactivity allocator clone refused",
        )?;
        let live = reactivity::LiveReactivity::create(alloc, max_keys, max_depth)?;
        let reserved = live.reserved_bytes();
        let id = self.alloc_handle();
        if let Err((st, msg, rejected)) = self.reactivities.try_insert_in(
            &self.alloc,
            handle_capacity,
            id,
            live,
            "reactivity handle table refused",
        ) {
            rejected.close();
            return Err((st, msg));
        }
        self.add_reserved(reserved);
        Ok(id)
    }

    pub(crate) fn reactivity_destroy(&self, handle: u64) -> BridgeResult<()> {
        let live = self
            .reactivities
            .remove(&handle)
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
        let rev = self
            .reactivities
            .get_mut_with(&handle, |live| live.atom_set(key, val))
            .ok_or((MandrillStatus::NotFound, "reactivity handle not found"))??;
        self.env.otel_emit_borrowed(
            LogLevel::Debug,
            "effect::reactivity",
            "reactivity.invalidation.propagated",
            &[
                ("handle", SinkFieldValue::I64(u64_to_i64_sat(handle))),
                ("revision", SinkFieldValue::I64(u64_to_i64_sat(rev))),
                ("kind", SinkFieldValue::Str("atom_set")),
            ],
        );
        Ok(rev)
    }

    pub(crate) fn reactivity_atom_get(&self, handle: u64, key: &str) -> BridgeResult<(u64, Vec<u8>)> {
        self.reactivities
            .get_with(&handle, |live| live.atom_get(key))
            .ok_or((MandrillStatus::NotFound, "reactivity handle not found"))?
    }

    pub(crate) fn reactivity_invalidate(&self, handle: u64, key: &str) -> BridgeResult<u64> {
        let rev = self
            .reactivities
            .get_with(&handle, |live| live.invalidate(key))
            .ok_or((MandrillStatus::NotFound, "reactivity handle not found"))??;
        self.env.otel_emit_borrowed(
            LogLevel::Debug,
            "effect::reactivity",
            "reactivity.invalidation.propagated",
            &[
                ("handle", SinkFieldValue::I64(u64_to_i64_sat(handle))),
                ("revision", SinkFieldValue::I64(u64_to_i64_sat(rev))),
                ("kind", SinkFieldValue::Str("invalidate")),
            ],
        );
        Ok(rev)
    }

    pub(crate) fn reactivity_hydrate(
        &self,
        handle: u64,
        key: &str,
        hydrated_val: &[u8],
        policy: MandrillHydrationPolicy,
    ) -> BridgeResult<Vec<u8>> {
        self.reactivities
            .get_mut_with(&handle, |live| live.hydrate(key, hydrated_val, policy))
            .ok_or((MandrillStatus::NotFound, "reactivity handle not found"))?
    }
}
