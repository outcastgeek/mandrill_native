//! Phase R16a zero-JSON `#[repr(C)]` C-ABI definitions for opt-in zero-cost
//! `crates/effect` Group A engines (`transactional`, `persistence`, `workflow`, `cluster`).
//!
//! Every enum discriminant, struct size, alignment, and field offset is verified
//! at compile time below so Common Lisp CFFI (`cl/mandrill_ffi/structs.lisp`) and
//! Rust tests share a single verified wire layout.

use core::mem::{align_of, offset_of, size_of};
use native_interop::BorrowedSlice;

/// Settlement action discriminant for `mandrill_persist_queue_settle`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillQueueSettleAction {
    Ack = 0,
    Requeue = 1,
    DeadLetter = 2,
}

/// Adaptive feedback signal discriminant for `mandrill_ratelimit_feedback`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillRateLimitSignal {
    Healthy = 0,
    Overloaded = 1,
}

/// Terminal or intermediate status discriminant returned by `mandrill_workflow_run`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillWorkflowRunStatus {
    CompletedOk = 0,
    CompletedErr = 1,
    Suspended = 2,
    Cancelled = 3,
    Busy = 4,
    Ready = 5,
    Abandoned = 6,
}

/// Live handle and regional reservation snapshot for `mandrill_engines_a_stats`.
///
/// Strictly all-zero until the first Group A engine handle is explicitly created.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillEnginesAStats {
    pub active_handles: u64,
    pub total_reserved_bytes: u64,
    pub stm_handles: u32,
    pub persist_kv_handles: u32,
    pub persist_queue_handles: u32,
    pub ratelimit_handles: u32,
    pub workflow_handles: u32,
    pub cluster_handles: u32,
}

/// Explicit capacity configuration for `mandrill_stm_create`.
///
/// Any zero field falls back to its bounded default in `MandrillStmConfig::defaults()`.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillStmConfig {
    pub max_cells: u32,
    pub max_reads: u32,
    pub max_writes: u32,
    pub max_journals: u32,
    pub max_retry_waiters: u32,
    pub value_slots: u32,
    pub queue_items: u32,
    pub queue_snapshots: u32,
    pub queue_items_per_snapshot: u32,
    pub max_conflicts: u32,
}

impl MandrillStmConfig {
    /// Construct a bounded STM configuration with canonical defaults.
    #[must_use]
    pub const fn defaults() -> Self {
        Self {
            max_cells: 64,
            max_reads: 32,
            max_writes: 32,
            max_journals: 8,
            max_retry_waiters: 4,
            value_slots: 256,
            queue_items: 64,
            queue_snapshots: 8,
            queue_items_per_snapshot: 64,
            max_conflicts: 8,
        }
    }
}

impl Default for MandrillStmConfig {
    fn default() -> Self {
        Self::defaults()
    }
}

/// Optimistic read-set assertion passed to `mandrill_stm_tx_commit`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillStmReadEntry {
    pub ref_id: u64,
    pub expected_ver: u64,
}

/// Atomic staged write passed to `mandrill_stm_tx_commit`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillStmWriteEntry {
    pub ref_id: u64,
    pub value: BorrowedSlice<u8>,
}

/// Explicit capacity configuration for `mandrill_persist_kv_create`.
///
/// Any zero field falls back to its bounded default in `MandrillPersistKvConfig::defaults()`.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillPersistKvConfig {
    pub entries: u32,
    pub key_slots: u32,
    pub key_bytes: u32,
    pub value_slots: u32,
    pub value_bytes: u32,
    pub batches: u32,
    pub keys_per_batch: u32,
    pub pad: u32,
}

impl MandrillPersistKvConfig {
    /// Construct a bounded regional KV store configuration with canonical defaults.
    #[must_use]
    pub const fn defaults() -> Self {
        Self {
            entries: 128,
            key_slots: 160,
            key_bytes: 256,
            value_slots: 192,
            value_bytes: 4096,
            batches: 4,
            keys_per_batch: 16,
            pad: 0,
        }
    }
}

impl Default for MandrillPersistKvConfig {
    fn default() -> Self {
        Self::defaults()
    }
}

const _: () = {
    assert!(
        size_of::<MandrillQueueSettleAction>() == 4
            && align_of::<MandrillQueueSettleAction>() == 4
    );
    assert!(
        size_of::<MandrillRateLimitSignal>() == 4
            && align_of::<MandrillRateLimitSignal>() == 4
    );
    assert!(
        size_of::<MandrillWorkflowRunStatus>() == 4
            && align_of::<MandrillWorkflowRunStatus>() == 4
    );

    assert!(
        size_of::<MandrillEnginesAStats>() == 40 && align_of::<MandrillEnginesAStats>() == 8
    );
    assert!(offset_of!(MandrillEnginesAStats, active_handles) == 0);
    assert!(offset_of!(MandrillEnginesAStats, total_reserved_bytes) == 8);
    assert!(offset_of!(MandrillEnginesAStats, stm_handles) == 16);
    assert!(offset_of!(MandrillEnginesAStats, persist_kv_handles) == 20);
    assert!(offset_of!(MandrillEnginesAStats, persist_queue_handles) == 24);
    assert!(offset_of!(MandrillEnginesAStats, ratelimit_handles) == 28);
    assert!(offset_of!(MandrillEnginesAStats, workflow_handles) == 32);
    assert!(offset_of!(MandrillEnginesAStats, cluster_handles) == 36);

    assert!(size_of::<MandrillStmConfig>() == 40 && align_of::<MandrillStmConfig>() == 4);
    assert!(offset_of!(MandrillStmConfig, max_cells) == 0);
    assert!(offset_of!(MandrillStmConfig, max_reads) == 4);
    assert!(offset_of!(MandrillStmConfig, max_writes) == 8);
    assert!(offset_of!(MandrillStmConfig, max_journals) == 12);
    assert!(offset_of!(MandrillStmConfig, max_retry_waiters) == 16);
    assert!(offset_of!(MandrillStmConfig, value_slots) == 20);
    assert!(offset_of!(MandrillStmConfig, queue_items) == 24);
    assert!(offset_of!(MandrillStmConfig, queue_snapshots) == 28);
    assert!(offset_of!(MandrillStmConfig, queue_items_per_snapshot) == 32);
    assert!(offset_of!(MandrillStmConfig, max_conflicts) == 36);

    assert!(
        size_of::<MandrillStmReadEntry>() == 16 && align_of::<MandrillStmReadEntry>() == 8
    );
    assert!(offset_of!(MandrillStmReadEntry, ref_id) == 0);
    assert!(offset_of!(MandrillStmReadEntry, expected_ver) == 8);

    assert!(
        size_of::<MandrillStmWriteEntry>() == 24 && align_of::<MandrillStmWriteEntry>() == 8
    );
    assert!(offset_of!(MandrillStmWriteEntry, ref_id) == 0);
    assert!(offset_of!(MandrillStmWriteEntry, value) == 8);

    assert!(
        size_of::<MandrillPersistKvConfig>() == 32 && align_of::<MandrillPersistKvConfig>() == 4
    );
    assert!(offset_of!(MandrillPersistKvConfig, entries) == 0);
    assert!(offset_of!(MandrillPersistKvConfig, key_slots) == 4);
    assert!(offset_of!(MandrillPersistKvConfig, key_bytes) == 8);
    assert!(offset_of!(MandrillPersistKvConfig, value_slots) == 12);
    assert!(offset_of!(MandrillPersistKvConfig, value_bytes) == 16);
    assert!(offset_of!(MandrillPersistKvConfig, batches) == 20);
    assert!(offset_of!(MandrillPersistKvConfig, keys_per_batch) == 24);
    assert!(offset_of!(MandrillPersistKvConfig, pad) == 28);
};
