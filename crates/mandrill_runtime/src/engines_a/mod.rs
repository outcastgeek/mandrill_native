//! Opt-in zero-cost Group A engines (`transactional`, `persistence`, `workflow`, `cluster`)
//! standing strictly on `crates/effect`.
//!
//! When a runtime never initializes any Group A engine, `EnginesAState` reserves
//! **0 bytes** across all regional stores and leaks **0 bytes** on `shutdown()`.

pub mod cluster;
pub mod persistence;
pub mod stm;
pub mod workflow;

use crate::abi::MandrillStatus;
use crate::engines_a_abi::MandrillEnginesAStats;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{BASE_ALIGNMENT, align_up_usize, root_control_bytes};
use effect::memory::{
    Bytes, MemoryError, MemoryPlan, MemoryPolicy, MetadataLock, Partition, PreparedMemory,
    RegionAllocator, RegionId,
};
use effect_server::partition_demand::PartitionDemand;
use std::alloc::{Layout, System};
use std::collections::BTreeMap;
use std::mem::{align_of, size_of};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

/// Compute exact partition demand from payload bytes and bounded allocation count.
pub fn exact_payload_demand(
    payload: Bytes,
    allocs: usize,
    max_align: usize,
) -> Result<PartitionDemand, MemoryError> {
    let word_charge = RegionAllocator::fresh_partition_capacity(Layout::new::<usize>())?.get();
    let header = word_charge
        .checked_sub(size_of::<usize>())
        .ok_or(MemoryError::InvalidLayout)?;
    let align = max_align.max(align_of::<usize>());
    let per_alloc = header
        .checked_add(align.saturating_sub(1))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let overhead = per_alloc
        .checked_mul(allocs)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let bytes = payload.checked_add(Bytes::new(overhead))?;
    Ok(PartitionDemand {
        bytes,
        alignment: align,
        allocations: allocs,
    })
}

/// Prepare a dedicated single-partition regional `PreparedMemory` for one opt-in engine handle.
pub fn prepare_engine_region(
    region: RegionId,
    demand: PartitionDemand,
    label: &'static str,
) -> BridgeResult<PreparedMemory<'static>> {
    let map_err = |e| (map_memory_status(e), label);
    let align = demand.alignment.max(BASE_ALIGNMENT);
    let part_bytes = align_up_usize(demand.bytes.get().max(align), align).map_err(map_err)?;
    let ctrl = root_control_bytes(1, align).map_err(map_err)?;
    let total = ctrl
        .checked_add(part_bytes)
        .and_then(|n| align_up_usize(n, align).ok())
        .ok_or((MandrillStatus::InvalidConfig, "engine region size overflow"))?;
    let parts = [Partition {
        id: region,
        capacity: Bytes::new(part_bytes),
    }];
    MemoryPlan::new(Bytes::new(total), &parts)
        .and_then(|p| p.policy(MemoryPolicy::PreparedReuse).alignment(align))
        .and_then(|p| p.prepare_in(System))
        .map_err(map_err)
}

/// Per-runtime opt-in handle registry for Group A engines.
///
/// Allocates **0 bytes** on `new()` and releases every live handle cleanly on `shutdown()`.
pub struct EnginesAState {
    next_id: AtomicU64,
    pub(crate) stm: MetadataLock<BTreeMap<u64, Arc<stm::StmHandle>>>,
    pub(crate) persist_kv: MetadataLock<BTreeMap<u64, Arc<persistence::KvHandle>>>,
    pub(crate) persist_queue: MetadataLock<BTreeMap<u64, Arc<persistence::PersistQueueHandle>>>,
    pub(crate) ratelimit: MetadataLock<BTreeMap<u64, Arc<persistence::RateLimitHandle>>>,
    pub(crate) workflow: MetadataLock<BTreeMap<u64, Arc<workflow::WorkflowHandle>>>,
    pub(crate) cluster: MetadataLock<BTreeMap<u64, Arc<cluster::ClusterHandle>>>,
}

impl Default for EnginesAState {
    fn default() -> Self {
        Self::new()
    }
}

impl EnginesAState {
    /// Construct an empty zero-cost Group A engine registry (0 allocated bytes).
    #[must_use]
    pub const fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            stm: MetadataLock::new(BTreeMap::new()),
            persist_kv: MetadataLock::new(BTreeMap::new()),
            persist_queue: MetadataLock::new(BTreeMap::new()),
            ratelimit: MetadataLock::new(BTreeMap::new()),
            workflow: MetadataLock::new(BTreeMap::new()),
            cluster: MetadataLock::new(BTreeMap::new()),
        }
    }

    pub(crate) fn next_handle_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    /// Snapshot live handle counts and total reserved regional bytes across all Group A engines.
    #[must_use]
    pub fn stats(&self) -> MandrillEnginesAStats {
        let (stm_count, stm_bytes) = self.stm.with(|m| {
            let bytes = m
                .values()
                .fold(0_u64, |acc, h| acc.saturating_add(h.reserved_bytes()));
            (u32::try_from(m.len()).unwrap_or(u32::MAX), bytes)
        });
        let (kv_count, kv_bytes) = self.persist_kv.with(|m| {
            let bytes = m
                .values()
                .fold(0_u64, |acc, h| acc.saturating_add(h.reserved_bytes()));
            (u32::try_from(m.len()).unwrap_or(u32::MAX), bytes)
        });
        let pq_count = self
            .persist_queue
            .with(|m| u32::try_from(m.len()).unwrap_or(u32::MAX));
        let rl_count = self
            .ratelimit
            .with(|m| u32::try_from(m.len()).unwrap_or(u32::MAX));
        let (wf_count, wf_bytes) = self.workflow.with(|m| {
            let bytes = m
                .values()
                .fold(0_u64, |acc, h| acc.saturating_add(h.reserved_bytes()));
            (u32::try_from(m.len()).unwrap_or(u32::MAX), bytes)
        });
        let (cl_count, cl_bytes) = self.cluster.with(|m| {
            let bytes = m
                .values()
                .fold(0_u64, |acc, h| acc.saturating_add(h.reserved_bytes()));
            (u32::try_from(m.len()).unwrap_or(u32::MAX), bytes)
        });
        let active = u64::from(stm_count)
            .saturating_add(u64::from(kv_count))
            .saturating_add(u64::from(pq_count))
            .saturating_add(u64::from(rl_count))
            .saturating_add(u64::from(wf_count))
            .saturating_add(u64::from(cl_count));
        let total_bytes = stm_bytes
            .saturating_add(kv_bytes)
            .saturating_add(wf_bytes)
            .saturating_add(cl_bytes);
        MandrillEnginesAStats {
            active_handles: active,
            total_reserved_bytes: total_bytes,
            stm_handles: stm_count,
            persist_kv_handles: kv_count,
            persist_queue_handles: pq_count,
            ratelimit_handles: rl_count,
            workflow_handles: wf_count,
            cluster_handles: cl_count,
        }
    }

    /// Deterministically shut down and release every live Group A handle (0 leaked bytes).
    pub fn shutdown(&self) {
        let workflows = self.workflow.with(core::mem::take);
        for (_, handle) in workflows {
            handle.shutdown();
        }
        let clusters = self.cluster.with(core::mem::take);
        drop(clusters);
        let stms = self.stm.with(core::mem::take);
        drop(stms);
        let kvs = self.persist_kv.with(core::mem::take);
        drop(kvs);
        let queues = self.persist_queue.with(core::mem::take);
        drop(queues);
        let limiters = self.ratelimit.with(core::mem::take);
        drop(limiters);
    }
}
