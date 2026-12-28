//! Opt-in zero-cost Group A engines (`transactional`, `persistence`, `workflow`, `cluster`)
//! standing strictly on `crates/effect`.
//!
//! When a runtime never initializes any Group A engine, `EnginesAState` reserves
//! **0 bytes** across all regional stores and leaks **0 bytes** on `shutdown()`.

pub mod cluster;
pub mod persistence;
pub mod stm;
pub mod workflow;

use crate::engines_a_abi::MandrillEnginesAStats;
use crate::ffi::BridgeResult;
pub use crate::memory::exact_payload_demand;
use crate::memory::prepare_subregion_with_alloc;
use effect::memory::{MemoryPolicy, MetadataLock, PreparedMemory, RegionAllocator, RegionId};
use effect_server::partition_demand::PartitionDemand;
use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

/// Prepare a single-partition regional `PreparedMemory` carved strictly inside `alloc`.
pub fn prepare_engine_region(
    alloc: RegionAllocator<'static>,
    region: RegionId,
    demand: PartitionDemand,
    label: &'static str,
) -> BridgeResult<PreparedMemory<'static>> {
    prepare_subregion_with_alloc(alloc, region, demand, MemoryPolicy::PreparedReuse, label)
}

/// Per-runtime opt-in handle registry for Group A engines.
///
/// Allocates **0 bytes** on `new()` and releases every live handle cleanly on `shutdown()`.
pub struct EnginesAState {
    pub(crate) alloc: RegionAllocator<'static>,
    next_id: AtomicU64,
    pub(crate) stm: MetadataLock<BTreeMap<u64, Arc<stm::StmHandle>>>,
    pub(crate) persist_kv: MetadataLock<BTreeMap<u64, Arc<persistence::KvHandle>>>,
    pub(crate) persist_queue: MetadataLock<BTreeMap<u64, Arc<persistence::PersistQueueHandle>>>,
    pub(crate) ratelimit: MetadataLock<BTreeMap<u64, Arc<persistence::RateLimitHandle>>>,
    pub(crate) workflow: MetadataLock<BTreeMap<u64, Arc<workflow::WorkflowHandle>>>,
    pub(crate) cluster: MetadataLock<BTreeMap<u64, Arc<cluster::ClusterHandle>>>,
}

impl EnginesAState {
    /// Construct an empty zero-cost Group A engine registry (0 allocated bytes).
    #[must_use]
    pub const fn new(alloc: RegionAllocator<'static>) -> Self {
        Self {
            alloc,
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
