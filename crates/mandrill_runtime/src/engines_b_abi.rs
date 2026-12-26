//! Phase R16b zero-JSON `#[repr(C)]` C-ABI definitions for opt-in `crates/effect` Group B engines:
//! `eventlog`, `rpc`, `reactivity`, and `request_resolver`/`schedule`/`service`/`job`.
//!
//! Every struct layout, alignment, field offset, and enum discriminant is verified at
//! compile time below to remain 1-for-1 with Common Lisp CFFI and Rust integration tests.

use core::mem::{align_of, offset_of, size_of};
use native_interop::BorrowedSlice;

/// Fixed inline UTF-8 metadata buffer capacity (bytes) for decoded RPC call/operation names.
pub const MANDRILL_RPC_META_BUF_LEN: usize = 64;

/// Borrowed byte slice alias matching `native_interop::BorrowedSlice<u8>`.
pub type MandrillEnginesBSlice = BorrowedSlice<u8>;

/// RPC wire envelope role discriminator matching `effect::rpc::RpcEnvelopeKind`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillRpcEnvelopeKind {
    Request = 0,
    Success = 1,
    DomainError = 2,
    StreamChunk = 3,
    StreamEnd = 4,
    Acknowledge = 5,
    Cancel = 6,
}

impl MandrillRpcEnvelopeKind {
    /// Convert a raw `u32` wire discriminant into a typed [`MandrillRpcEnvelopeKind`].
    #[must_use]
    pub const fn from_u32(raw: u32) -> Option<Self> {
        match raw {
            0 => Some(Self::Request),
            1 => Some(Self::Success),
            2 => Some(Self::DomainError),
            3 => Some(Self::StreamChunk),
            4 => Some(Self::StreamEnd),
            5 => Some(Self::Acknowledge),
            6 => Some(Self::Cancel),
            _ => None,
        }
    }
}

/// Hydration conflict resolution policy for `mandrill_reactivity_hydrate`.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillHydrationPolicy {
    /// Keep the existing local atom value when a local value is already present.
    KeepLocal = 0,
    /// Overwrite with the hydrated value and monotonically advance the local revision.
    PreferHydrated = 1,
    /// Reject with `MandrillStatus::Conflict` when a conflicting local value is already present.
    FailOnConflict = 2,
}

impl MandrillHydrationPolicy {
    /// Convert a raw `u32` policy discriminant into a typed [`MandrillHydrationPolicy`].
    #[must_use]
    pub const fn from_u32(raw: u32) -> Option<Self> {
        match raw {
            0 => Some(Self::KeepLocal),
            1 => Some(Self::PreferHydrated),
            2 => Some(Self::FailOnConflict),
            _ => None,
        }
    }
}

/// Execution mode for `mandrill_service_job_exec` (`service!`, `effect_try_blocking!`, `effect_try_cpu!`).
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillServiceJobMode {
    /// Execute a typed `service!` projection synchronously through framed regional `RunFrames`.
    ServiceSync = 0,
    /// Execute a blocking `effect::job` (`effect_try_blocking!`) via `HasBlockingExecutor`.
    BlockingJob = 1,
    /// Execute a CPU `effect::job` (`effect_try_cpu!`) via `HasCpuExecutor` (Rayon).
    CpuJob = 2,
}

impl MandrillServiceJobMode {
    /// Convert a raw `u32` mode discriminant into a typed [`MandrillServiceJobMode`].
    #[must_use]
    pub const fn from_u32(raw: u32) -> Option<Self> {
        match raw {
            0 => Some(Self::ServiceSync),
            1 => Some(Self::BlockingJob),
            2 => Some(Self::CpuJob),
            _ => None,
        }
    }
}

/// Zero-cost opt-in live resource accounting for Group B engines (`0` before any engine is created).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillEnginesBStats {
    pub active_handles: u64,
    pub total_reserved_bytes: u64,
    pub eventlog_handles: u64,
    pub rpc_handles: u64,
    pub reactivity_handles: u64,
}

/// Decoded RPC wire envelope metadata returned by `mandrill_rpc_decode_envelope`.
///
/// Inline fixed-width byte buffers guarantee zero dangling pointers after decode returns.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillRpcEnvelopeMeta {
    pub kind: u32,
    pub version: u32,
    pub sequence: u64,
    pub call_id_len: u32,
    pub op_name_len: u32,
    pub payload_len: u32,
    pub pad: u32,
    pub call_id_buf: [u8; MANDRILL_RPC_META_BUF_LEN],
    pub op_name_buf: [u8; MANDRILL_RPC_META_BUF_LEN],
}

impl Default for MandrillRpcEnvelopeMeta {
    fn default() -> Self {
        Self {
            kind: 0,
            version: 0,
            sequence: 0,
            call_id_len: 0,
            op_name_len: 0,
            payload_len: 0,
            pad: 0,
            call_id_buf: [0; MANDRILL_RPC_META_BUF_LEN],
            op_name_buf: [0; MANDRILL_RPC_META_BUF_LEN],
        }
    }
}

/// Evaluated schedule transition result matching `effect::ScheduleDecision`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillScheduleDecision {
    pub allowed: u32,
    pub pad: u32,
    pub delay_ms: u64,
}

/// Structured input descriptor for `EventLog` append operations using `BorrowedSlice<u8>`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillEventLogAppendSpec {
    pub event_id: BorrowedSlice<u8>,
    pub event_type: BorrowedSlice<u8>,
    pub payload: BorrowedSlice<u8>,
}

const _: () = {
    assert!(MandrillRpcEnvelopeKind::Request as u32 == 0);
    assert!(MandrillRpcEnvelopeKind::Success as u32 == 1);
    assert!(MandrillRpcEnvelopeKind::DomainError as u32 == 2);
    assert!(MandrillRpcEnvelopeKind::StreamChunk as u32 == 3);
    assert!(MandrillRpcEnvelopeKind::StreamEnd as u32 == 4);
    assert!(MandrillRpcEnvelopeKind::Acknowledge as u32 == 5);
    assert!(MandrillRpcEnvelopeKind::Cancel as u32 == 6);

    assert!(MandrillHydrationPolicy::KeepLocal as u32 == 0);
    assert!(MandrillHydrationPolicy::PreferHydrated as u32 == 1);
    assert!(MandrillHydrationPolicy::FailOnConflict as u32 == 2);

    assert!(MandrillServiceJobMode::ServiceSync as u32 == 0);
    assert!(MandrillServiceJobMode::BlockingJob as u32 == 1);
    assert!(MandrillServiceJobMode::CpuJob as u32 == 2);

    assert!(size_of::<MandrillEnginesBStats>() == 40);
    assert!(align_of::<MandrillEnginesBStats>() == 8);
    assert!(offset_of!(MandrillEnginesBStats, active_handles) == 0);
    assert!(offset_of!(MandrillEnginesBStats, total_reserved_bytes) == 8);
    assert!(offset_of!(MandrillEnginesBStats, eventlog_handles) == 16);
    assert!(offset_of!(MandrillEnginesBStats, rpc_handles) == 24);
    assert!(offset_of!(MandrillEnginesBStats, reactivity_handles) == 32);

    assert!(size_of::<MandrillRpcEnvelopeMeta>() == 160);
    assert!(align_of::<MandrillRpcEnvelopeMeta>() == 8);
    assert!(offset_of!(MandrillRpcEnvelopeMeta, kind) == 0);
    assert!(offset_of!(MandrillRpcEnvelopeMeta, version) == 4);
    assert!(offset_of!(MandrillRpcEnvelopeMeta, sequence) == 8);
    assert!(offset_of!(MandrillRpcEnvelopeMeta, call_id_len) == 16);
    assert!(offset_of!(MandrillRpcEnvelopeMeta, op_name_len) == 20);
    assert!(offset_of!(MandrillRpcEnvelopeMeta, payload_len) == 24);
    assert!(offset_of!(MandrillRpcEnvelopeMeta, pad) == 28);
    assert!(offset_of!(MandrillRpcEnvelopeMeta, call_id_buf) == 32);
    assert!(offset_of!(MandrillRpcEnvelopeMeta, op_name_buf) == 96);

    assert!(size_of::<MandrillScheduleDecision>() == 16);
    assert!(align_of::<MandrillScheduleDecision>() == 8);
    assert!(offset_of!(MandrillScheduleDecision, allowed) == 0);
    assert!(offset_of!(MandrillScheduleDecision, pad) == 4);
    assert!(offset_of!(MandrillScheduleDecision, delay_ms) == 8);

    assert!(size_of::<MandrillEventLogAppendSpec>() == 48);
    assert!(align_of::<MandrillEventLogAppendSpec>() == 8);
    assert!(offset_of!(MandrillEventLogAppendSpec, event_id) == 0);
    assert!(offset_of!(MandrillEventLogAppendSpec, event_type) == 16);
    assert!(offset_of!(MandrillEventLogAppendSpec, payload) == 32);
};
