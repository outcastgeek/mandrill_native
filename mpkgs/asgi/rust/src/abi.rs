//! C-ABI structs and status codes mirroring `mpkgs/asgi/include/asgi_bridge.h`.
//!
//! Every struct carries compile-time `size_of` / `align_of` assertions paired with
//! Mojo `comptime assert` checks in `mpkgs/asgi/asgi/ffi.mojo` so ABI drift cannot compile.

use core::ffi::c_void;
use core::mem::{align_of, size_of};

/// Unified status codes across the Mojo <-> Rust ASGI C-ABI boundary.
#[repr(i32)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AsgiStatus {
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

impl AsgiStatus {
    #[must_use]
    pub const fn as_i32(self) -> i32 {
        self as i32
    }

    #[must_use]
    pub const fn from_code(code: i32) -> Self {
        match code {
            0 => Self::Ok,
            1 => Self::Pending,
            2 => Self::Invalid,
            3 => Self::MemoryNoSlot,
            4 => Self::MemoryTooLarge,
            5 => Self::MemoryBudget,
            6 => Self::MemoryClosed,
            7 => Self::MemoryBusy,
            8 => Self::Disconnected,
            9 => Self::Protocol,
            10 => Self::OutputLimit,
            11 => Self::Cancelled,
            13 => Self::Config,
            14 => Self::DoneQuickReply,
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

pub const ASGI_SCOPE_HTTP: u8 = 1;
pub const ASGI_SCOPE_WEBSOCKET: u8 = 2;
pub const ASGI_SCOPE_LIFESPAN: u8 = 3;

pub const ASGI_EVENT_NONE: u8 = 0;
pub const ASGI_EVENT_HTTP_REQUEST: u8 = 1;
pub const ASGI_EVENT_HTTP_DISCONNECT: u8 = 2;
pub const ASGI_EVENT_WS_CONNECT: u8 = 3;
pub const ASGI_EVENT_WS_RECEIVE_BYTES: u8 = 4;
pub const ASGI_EVENT_WS_RECEIVE_TEXT: u8 = 5;
pub const ASGI_EVENT_WS_DISCONNECT: u8 = 6;
pub const ASGI_EVENT_LIFESPAN_STARTUP: u8 = 7;
pub const ASGI_EVENT_LIFESPAN_SHUTDOWN: u8 = 8;

pub const ASGI_LIFESPAN_STARTUP_COMPLETE: u8 = 1;
pub const ASGI_LIFESPAN_STARTUP_FAILED: u8 = 2;
pub const ASGI_LIFESPAN_SHUTDOWN_COMPLETE: u8 = 3;
pub const ASGI_LIFESPAN_SHUTDOWN_FAILED: u8 = 4;

pub const ASGI_QUICK_BODY_NONE: u8 = 0;
pub const ASGI_QUICK_BODY_STATIC: u8 = 1;
pub const ASGI_QUICK_BODY_MOJO_OWNED: u8 = 2;
pub const ASGI_QUICK_MAX_HEADERS: usize = 16;

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct AsgiSlice {
    pub data: *const u8,
    pub len: usize,
}

impl AsgiSlice {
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
        Some(unsafe { core::slice::from_raw_parts(self.data, self.len) })
    }
}

pub type AsgiAllocFn = unsafe extern "C" fn(*mut c_void, usize, usize, *mut i32) -> *mut u8;
pub type AsgiDeallocFn = unsafe extern "C" fn(*mut c_void, *mut u8, usize, usize);
pub type AsgiDropCtxFn = unsafe extern "C" fn(*mut c_void);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiAllocatorVTable {
    pub ctx: *mut c_void,
    pub allocate: AsgiAllocFn,
    pub deallocate: AsgiDeallocFn,
    pub drop_ctx: AsgiDropCtxFn,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct AsgiTokioConfig {
    pub worker_threads: u32,
    pub max_blocking_threads: u32,
    pub task_admission_limit: u32,
    pub blocking_admission_limit: u32,
    pub prepared_timers: u32,
    pub install_os_signal_cancel: u8,
    pub pad: [u8; 3],
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct AsgiHostCapacities {
    pub max_connections: u32,
    pub max_concurrent_requests: u32,
    pub max_queued_requests: u32,
    pub queue_wait_ms: u32,
    pub body_frames_per_request: u32,
    pub max_body_chunk_bytes: u32,
    pub native_byte_buffers: u32,
    pub native_bytes_per_buffer: u32,
    pub max_response_header_fields: u32,
    pub max_response_header_bytes: u32,
    pub max_ws_connections: u32,
    pub ws_max_message_bytes: u32,
    pub ws_read_buffer_bytes: u32,
    pub ws_write_buffer_bytes: u32,
    pub ws_max_write_buffer_bytes: u32,
    pub ws_max_frame_bytes: u32,
    pub max_scope_extensions: u32,
    pub drain_timeout_ms: u32,
    pub http1_header_timeout_ms: u32,
    pub idle_timeout_ms: u32,
    pub protocols: u8,
    pub enable_websockets: u8,
    pub enable_lifespan: u8,
    pub pad: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct AsgiRustDemand {
    pub min_total_bytes: usize,
    pub required_alignment: usize,
    pub min_host_meta_bytes: usize,
    pub min_tokio_bytes: usize,
    pub min_requests_bytes: usize,
    pub min_bodies_bytes: usize,
    pub min_websocket_bytes: usize,
    pub min_bridge_bytes: usize,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct AsgiRustSegmentBudget {
    pub total_segment_bytes: usize,
    pub alignment: usize,
    pub host_meta_bytes: usize,
    pub tokio_bytes: usize,
    pub requests_bytes: usize,
    pub bodies_bytes: usize,
    pub websocket_bytes: usize,
    pub bridge_bytes: usize,
    pub optional_process_bytes: usize,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct AsgiRegionUsage {
    pub capacity_bytes: usize,
    pub active_bytes: usize,
    pub peak_bytes: usize,
    pub refusals: usize,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct AsgiRustMemoryReport {
    pub committed_bytes: usize,
    pub root_control_bytes: usize,
    pub partition_storage_bytes: usize,
    pub host_meta: AsgiRegionUsage,
    pub tokio: AsgiRegionUsage,
    pub requests: AsgiRegionUsage,
    pub bodies: AsgiRegionUsage,
    pub websocket: AsgiRegionUsage,
    pub bridge: AsgiRegionUsage,
    pub process: AsgiRegionUsage,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiMojoOwnedBytes {
    pub data: *const u8,
    pub len: usize,
    pub owner_ctx: *mut c_void,
    pub release_fn: AsgiDropCtxFn,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiForeignBytes {
    pub data: *const u8,
    pub len: usize,
    pub lease_handle: *mut c_void,
}

impl AsgiForeignBytes {
    #[must_use]
    pub const fn empty() -> Self {
        Self {
            data: core::ptr::null(),
            len: 0,
            lease_handle: core::ptr::null_mut(),
        }
    }
}

pub type AsgiWakeFn = unsafe extern "C" fn(*mut c_void);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiHeaderPair {
    pub name: AsgiSlice,
    pub value: AsgiSlice,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiExtensionEntry {
    pub extension_id: u64,
    pub data: AsgiSlice,
    pub opaque_handle: *mut c_void,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiQuickReply {
    pub status: u16,
    pub body_kind: u8,
    pub header_count: u8,
    pub pad: u32,
    pub headers: [AsgiHeaderPair; ASGI_QUICK_MAX_HEADERS],
    pub static_body: AsgiSlice,
    pub owned_body: AsgiMojoOwnedBytes,
}

const unsafe extern "C" fn noop_release(_ctx: *mut c_void) {}

impl AsgiQuickReply {
    #[must_use]
    pub const fn empty() -> Self {
        let empty_pair = AsgiHeaderPair {
            name: AsgiSlice::empty(),
            value: AsgiSlice::empty(),
        };
        Self {
            status: 200,
            body_kind: ASGI_QUICK_BODY_NONE,
            header_count: 0,
            pad: 0,
            headers: [empty_pair; ASGI_QUICK_MAX_HEADERS],
            static_body: AsgiSlice::empty(),
            owned_body: AsgiMojoOwnedBytes {
                data: core::ptr::null(),
                len: 0,
                owner_ctx: core::ptr::null_mut(),
                release_fn: noop_release,
            },
        }
    }
}

pub type AsgiAppStartFn = unsafe extern "C" fn(
    *mut c_void,
    *mut c_void,
    u8,
    *const AsgiScopeHeaderView,
    *mut c_void,
    AsgiWakeFn,
    *mut AsgiQuickReply,
    *mut *mut c_void,
) -> i32;
pub type AsgiAppFastSyncFn = unsafe extern "C" fn(
    *mut c_void,
    *mut c_void,
    *const AsgiScopeHeaderView,
    *mut AsgiQuickReply,
) -> i32;
pub type AsgiDriverPollFn = unsafe extern "C" fn(*mut c_void) -> i32;
pub type AsgiDriverCancelFn = unsafe extern "C" fn(*mut c_void);
pub type AsgiDriverDestroyFn = unsafe extern "C" fn(*mut c_void);
pub type AsgiDriverInstallWakerFn = unsafe extern "C" fn(*mut c_void, *mut c_void, AsgiWakeFn);
pub type AsgiBlockingJobFn = unsafe extern "C" fn(*mut c_void) -> i32;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiAppVTable {
    pub app_ctx: *mut c_void,
    pub start: AsgiAppStartFn,
    pub poll: AsgiDriverPollFn,
    pub cancel: AsgiDriverCancelFn,
    pub destroy: AsgiDriverDestroyFn,
    pub fast_sync: Option<AsgiAppFastSyncFn>,
}

// SAFETY: Mojo's AppVTable carries an immutable SharedSlot host-services pointer + thin fn ptrs.
unsafe impl Send for AsgiAppVTable {}
unsafe impl Sync for AsgiAppVTable {}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiBoundAddr {
    pub ip_bytes: [u8; 64],
    pub ip_len: usize,
    pub port: u16,
    pub pad: [u16; 3],
}

impl Default for AsgiBoundAddr {
    fn default() -> Self {
        Self {
            ip_bytes: [0; 64],
            ip_len: 0,
            port: 0,
            pad: [0; 3],
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiScopeHeaderView {
    pub kind: u8,
    pub http_version_code: u8,
    pub is_tls: u8,
    pub pad: u8,
    pub client_port: u16,
    pub server_port: u16,
    pub method: AsgiSlice,
    pub scheme: AsgiSlice,
    pub path: AsgiSlice,
    pub raw_path: AsgiSlice,
    pub root_path: AsgiSlice,
    pub query_string: AsgiSlice,
    pub client_host: AsgiSlice,
    pub server_host: AsgiSlice,
    pub header_count: usize,
    pub extension_count: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AsgiReceiveEvent {
    pub kind: u8,
    pub more_body: u8,
    pub close_code: u16,
    pub pad: u32,
    pub payload: AsgiForeignBytes,
}

impl Default for AsgiReceiveEvent {
    fn default() -> Self {
        Self {
            kind: ASGI_EVENT_NONE,
            more_body: 0,
            close_code: 0,
            pad: 0,
            payload: AsgiForeignBytes::empty(),
        }
    }
}

// Compile-time C-ABI layout locks — mirrored verbatim by Mojo `comptime assert` in `ffi.mojo`.
const PTR: usize = size_of::<usize>();
const _: () = {
    assert!(size_of::<AsgiSlice>() == 2 * PTR);
    assert!(align_of::<AsgiSlice>() == align_of::<usize>());
    assert!(size_of::<AsgiAllocatorVTable>() == 4 * PTR);
    assert!(size_of::<AsgiTokioConfig>() == 24);
    assert!(align_of::<AsgiTokioConfig>() == 4);
    assert!(size_of::<AsgiHostCapacities>() == 84);
    assert!(align_of::<AsgiHostCapacities>() == 4);
    assert!(size_of::<AsgiRustDemand>() == 8 * PTR);
    assert!(size_of::<AsgiRustSegmentBudget>() == 9 * PTR);
    assert!(size_of::<AsgiRegionUsage>() == 4 * PTR);
    assert!(size_of::<AsgiRustMemoryReport>() == 31 * PTR);
    assert!(size_of::<AsgiMojoOwnedBytes>() == 4 * PTR);
    assert!(size_of::<AsgiForeignBytes>() == 3 * PTR);
    assert!(size_of::<AsgiHeaderPair>() == 4 * PTR);
    assert!(size_of::<AsgiExtensionEntry>() == size_of::<u64>() + 3 * PTR);
    assert!(size_of::<AsgiQuickReply>() == 8 + 70 * PTR);
    assert!(align_of::<AsgiQuickReply>() == align_of::<usize>());
    assert!(size_of::<AsgiAppVTable>() == 6 * PTR);
    assert!(size_of::<AsgiBoundAddr>() == 64 + PTR + 8);
    assert!(size_of::<AsgiScopeHeaderView>() == 8 + 18 * PTR);
    assert!(size_of::<AsgiReceiveEvent>() == 8 + 3 * PTR);
};
