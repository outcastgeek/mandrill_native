//! Protocol-neutral C-ABI primitives shared across all Mojo <-> Rust Effect bridges.
//!
//! Layout-identical to `mpkgs/asgi/include/asgi_bridge.h` base types (`AsgiSlice`,
//! `AsgiAllocatorVTable`, `AsgiMojoOwnedBytes`, `AsgiForeignBytes`, `AsgiRegionUsage`,
//! `AsgiTokioConfig`, `AsgiStatus`) so standalone sibling packages (`effect_tracing`,
//! `effect_otel`, `effect_sql`) share exact ABI compatibility without pulling HTTP/Axum.

use core::ffi::c_void;
use core::mem::{align_of, size_of};

/// Unified status codes across Mojo <-> Rust Effect C-ABI boundaries.
#[repr(i32)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum BridgeStatus {
    Ok = 0,
    Pending = 1,
    Invalid = 2,
    MemoryNoSlot = 3,
    MemoryTooLarge = 4,
    MemoryBudget = 5,
    MemoryClosed = 6,
    MemoryBusy = 7,
    Disconnected = 8,
    Protocol = 9,
    OutputLimit = 10,
    Cancelled = 11,
    Defect = 12,
    Config = 13,
    DoneQuickReply = 14,
}

impl BridgeStatus {
    #[must_use]
    pub const fn as_i32(self) -> i32 {
        self as i32
    }

    #[must_use]
    pub const fn from_code(code: i32) -> Self {
        const OK: i32 = BridgeStatus::Ok as i32;
        const PENDING: i32 = BridgeStatus::Pending as i32;
        const INVALID: i32 = BridgeStatus::Invalid as i32;
        const MEMORY_NO_SLOT: i32 = BridgeStatus::MemoryNoSlot as i32;
        const MEMORY_TOO_LARGE: i32 = BridgeStatus::MemoryTooLarge as i32;
        const MEMORY_BUDGET: i32 = BridgeStatus::MemoryBudget as i32;
        const MEMORY_CLOSED: i32 = BridgeStatus::MemoryClosed as i32;
        const MEMORY_BUSY: i32 = BridgeStatus::MemoryBusy as i32;
        const DISCONNECTED: i32 = BridgeStatus::Disconnected as i32;
        const PROTOCOL: i32 = BridgeStatus::Protocol as i32;
        const OUTPUT_LIMIT: i32 = BridgeStatus::OutputLimit as i32;
        const CANCELLED: i32 = BridgeStatus::Cancelled as i32;
        const CONFIG: i32 = BridgeStatus::Config as i32;
        const DONE_QUICK_REPLY: i32 = BridgeStatus::DoneQuickReply as i32;
        match code {
            OK => Self::Ok,
            PENDING => Self::Pending,
            INVALID => Self::Invalid,
            MEMORY_NO_SLOT => Self::MemoryNoSlot,
            MEMORY_TOO_LARGE => Self::MemoryTooLarge,
            MEMORY_BUDGET => Self::MemoryBudget,
            MEMORY_CLOSED => Self::MemoryClosed,
            MEMORY_BUSY => Self::MemoryBusy,
            DISCONNECTED => Self::Disconnected,
            PROTOCOL => Self::Protocol,
            OUTPUT_LIMIT => Self::OutputLimit,
            CANCELLED => Self::Cancelled,
            CONFIG => Self::Config,
            DONE_QUICK_REPLY => Self::DoneQuickReply,
            _ => Self::Defect,
        }
    }

    #[must_use]
    pub const fn from_memory(error: effect::memory::MemoryError) -> Self {
        match error {
            effect::memory::MemoryError::NoSlot
            | effect::memory::MemoryError::CapacityExceeded { .. } => Self::MemoryNoSlot,
            effect::memory::MemoryError::ValueTooLarge { .. }
            | effect::memory::MemoryError::ArithmeticOverflow => Self::MemoryTooLarge,
            effect::memory::MemoryError::BudgetExceeded { .. }
            | effect::memory::MemoryError::BackingAllocationFailed
            | effect::memory::MemoryError::BackingExceedsBudget { .. }
            | effect::memory::MemoryError::CollectionReservationFailed
            | effect::memory::MemoryError::Exhausted { .. } => Self::MemoryBudget,
            effect::memory::MemoryError::Closed
            | effect::memory::MemoryError::PreparedOnly
            | effect::memory::MemoryError::Sealed
            | effect::memory::MemoryError::NotSealed
            | effect::memory::MemoryError::OwnerLimit => Self::MemoryClosed,
            effect::memory::MemoryError::Busy => Self::MemoryBusy,
            effect::memory::MemoryError::InvalidLayout
            | effect::memory::MemoryError::InvalidUtf8Boundary
            | effect::memory::MemoryError::InvalidRange
            | effect::memory::MemoryError::UnsupportedAlignment { .. }
            | effect::memory::MemoryError::UnknownRegion(_)
            | effect::memory::MemoryError::DuplicateRegion(_)
            | effect::memory::MemoryError::UnsupportedRunContract
            | effect::memory::MemoryError::MissingRuntimeStorage
            | effect::memory::MemoryError::ConstructionAlreadyBound
            | effect::memory::MemoryError::ConstructionUnbound
            | effect::memory::MemoryError::ConstructionDuplicateKey(_)
            | effect::memory::MemoryError::ConstructionMissingKey(_)
            | effect::memory::MemoryError::ConstructionTypeMismatch(_)
            | effect::memory::MemoryError::ConstructionAlreadyClaimed(_)
            | effect::memory::MemoryError::ControlPoolAlias => Self::Invalid,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MojoSlice {
    pub data: *const u8,
    pub len: usize,
}

impl MojoSlice {
    #[must_use]
    pub const fn empty() -> Self {
        Self {
            data: core::ptr::null(),
            len: 0,
        }
    }

    #[must_use]
    pub const fn from_bytes(bytes: &[u8]) -> Self {
        Self {
            data: bytes.as_ptr(),
            len: bytes.len(),
        }
    }

    /// Borrow as a Rust byte slice.
    ///
    /// # Safety
    /// Caller must ensure `data` is valid for `len` bytes when `len > 0`.
    #[must_use]
    pub const unsafe fn as_bytes<'a>(self) -> Option<&'a [u8]> {
        if self.len == 0 {
            return Some(&[]);
        }
        if self.data.is_null() {
            return None;
        }
        // SAFETY: caller guarantees `data` points to `len` readable bytes.
        Some(unsafe { core::slice::from_raw_parts(self.data, self.len) })
    }
}

pub type MojoAllocFn = unsafe extern "C" fn(*mut c_void, usize, usize, *mut i32) -> *mut u8;
pub type MojoDeallocFn = unsafe extern "C" fn(*mut c_void, *mut u8, usize, usize);
pub type MojoDropCtxFn = unsafe extern "C" fn(*mut c_void);
pub type MojoWakeFn = unsafe extern "C" fn(*mut c_void);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MojoAllocatorVTable {
    pub ctx: *mut c_void,
    pub allocate: MojoAllocFn,
    pub deallocate: MojoDeallocFn,
    pub drop_ctx: MojoDropCtxFn,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MojoRegionUsage {
    pub capacity_bytes: usize,
    pub active_bytes: usize,
    pub peak_bytes: usize,
    pub refusals: usize,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MojoTokioConfig {
    pub worker_threads: u32,
    pub max_blocking_threads: u32,
    pub task_admission_limit: u32,
    pub blocking_admission_limit: u32,
    pub prepared_timers: u32,
    pub install_os_signal_cancel: u8,
    pub pad: [u8; 3],
    pub diag_entries: u32,
    pub diag_messages: u32,
    pub diag_bytes_per_message: u32,
    pub diag_snapshots: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MojoOwnedBytes {
    pub data: *const u8,
    pub len: usize,
    pub owner_ctx: *mut c_void,
    pub release_fn: MojoDropCtxFn,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MojoForeignBytes {
    pub data: *const u8,
    pub len: usize,
    pub lease_handle: *mut c_void,
}

impl MojoForeignBytes {
    #[must_use]
    pub const fn empty() -> Self {
        Self {
            data: core::ptr::null(),
            len: 0,
            lease_handle: core::ptr::null_mut(),
        }
    }
}

const _: () = {
    assert!(size_of::<MojoSlice>() == 2 * size_of::<usize>());
    assert!(align_of::<MojoSlice>() == align_of::<usize>());
    assert!(size_of::<MojoAllocatorVTable>() == 4 * size_of::<usize>());
    assert!(size_of::<MojoRegionUsage>() == 4 * size_of::<usize>());
    assert!(size_of::<MojoTokioConfig>() == 10 * size_of::<u32>());
    assert!(align_of::<MojoTokioConfig>() == align_of::<u32>());
    assert!(core::mem::offset_of!(MojoTokioConfig, worker_threads) == 0);
    assert!(core::mem::offset_of!(MojoTokioConfig, max_blocking_threads) == 4);
    assert!(core::mem::offset_of!(MojoTokioConfig, task_admission_limit) == 8);
    assert!(core::mem::offset_of!(MojoTokioConfig, blocking_admission_limit) == 12);
    assert!(core::mem::offset_of!(MojoTokioConfig, prepared_timers) == 16);
    assert!(core::mem::offset_of!(MojoTokioConfig, install_os_signal_cancel) == 20);
    assert!(core::mem::offset_of!(MojoTokioConfig, pad) == 21);
    assert!(core::mem::offset_of!(MojoTokioConfig, diag_entries) == 24);
    assert!(core::mem::offset_of!(MojoTokioConfig, diag_messages) == 28);
    assert!(core::mem::offset_of!(MojoTokioConfig, diag_bytes_per_message) == 32);
    assert!(core::mem::offset_of!(MojoTokioConfig, diag_snapshots) == 36);
    assert!(size_of::<MojoOwnedBytes>() == 4 * size_of::<usize>());
    assert!(size_of::<MojoForeignBytes>() == 3 * size_of::<usize>());
};
