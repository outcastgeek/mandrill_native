//! Phase R15 zero-JSON `#[repr(C)]` C-ABI definitions for `crates/effect_html`.
//!
//! Every struct layout, alignment, field offset, and enum discriminant is verified at
//! compile time below to stay 1-for-1 with Common Lisp CFFI and Rust integration tests.

use core::mem::{align_of, offset_of, size_of};
use native_interop::BorrowedSlice;

/// Event flag on `MandrillEventKind::HtmlSuspenseSlotReady`: normal `Ok` resolution.
pub const MANDRILL_HTML_SLOT_FLAG_NONE: u32 = 0;
/// Event flag on `MandrillEventKind::HtmlSuspenseSlotReady`: fault-isolated `err` fallback rendered.
pub const MANDRILL_HTML_SLOT_FLAG_ERR_FALLBACK: u32 = 1;
/// Event flag on `MandrillEventKind::HtmlSuspenseSlotReady`: fault-isolated `timeout` fallback rendered.
pub const MANDRILL_HTML_SLOT_FLAG_TIMEOUT_FALLBACK: u32 = 2;

/// Exact component count exported by `effect_html::ui_sdk`.
pub const MANDRILL_HTML_UI_SDK_COMPONENT_COUNT: u32 = 34;

/// Default regional chunk byte cap (`64 KiB`) used when `HtmlRuntime` has not been configured
/// and caller passes `max_bytes == 0` to `mandrill_html_sink_create`.
pub const MANDRILL_HTML_DEFAULT_CHUNK_BYTES: u32 = 65_536;

/// Declarative Shadow DOM mode (`shadowrootmode="open" | "closed"`).
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillShadowRootMode {
    Open = 0,
    Closed = 1,
}

/// Fault-isolation vs fatal-abort classification for V2 DSD Suspense slots.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MandrillHtmlSlotFaultKind {
    /// Normal slot resolution rendering `ok_markup`.
    Ok = 0,
    /// Expected slot error (fault-isolated into `err_markup`; siblings continue).
    ExpectedError = 1,
    /// Deadline timeout (fault-isolated into `timeout_markup`; siblings continue).
    Timeout = 2,
    /// Unrecoverable defect (immediately aborts the Suspense session with `InternalDefect`).
    Die = 3,
    /// Regional memory refusal (immediately aborts the Suspense session with `MemoryUnderbudget`).
    MemoryError = 4,
    /// Cooperative interruption (immediately aborts the Suspense session with `Cancelled`).
    Interrupted = 5,
}

/// Explicit startup budgets for `effect_html::runtime::HtmlRuntime` in `REGION_HTML`.
///
/// Mirrors `mandrill_comptime::HtmlComptimeDemandInput` (32 bytes, 4-byte aligned).
/// Every field must be `>= 1` (zero silent clamps).
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillHtmlRuntimeConfig {
    pub max_concurrent_streams: u32,
    pub max_concurrent_suspense: u32,
    pub max_boundaries_per_suspense: u32,
    pub max_prefix_bytes: u32,
    pub max_suffix_bytes: u32,
    pub max_chunk_bytes: u32,
    pub max_sse_frame_bytes: u32,
    pub panic_message_bytes: u32,
}

impl MandrillHtmlRuntimeConfig {
    /// Construct canonical default budgets matching `HtmlRuntimeConfig`.
    #[must_use]
    pub const fn defaults() -> Self {
        Self {
            max_concurrent_streams: 4,
            max_concurrent_suspense: 2,
            max_boundaries_per_suspense: 4,
            max_prefix_bytes: 16_384,
            max_suffix_bytes: 4_096,
            max_chunk_bytes: MANDRILL_HTML_DEFAULT_CHUNK_BYTES,
            max_sse_frame_bytes: 16_384,
            panic_message_bytes: 256,
        }
    }
}

impl Default for MandrillHtmlRuntimeConfig {
    fn default() -> Self {
        Self::defaults()
    }
}

/// Live regional demand, chunk-pool, Suspense-lane, and stream counters for `HtmlRuntime`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MandrillHtmlRuntimeStats {
    pub configured: u32,
    pub required_alignment: u32,
    pub total_partition_bytes: u64,
    pub suspense_run_frames: u64,
    pub chunk_pool_capacity: u64,
    pub chunk_pool_active: u64,
    pub chunk_pool_high_water: u64,
    pub suspense_lanes_capacity: u64,
    pub suspense_lanes_active: u64,
    pub active_progressive_streams: u64,
    pub active_suspense_sessions: u64,
    pub active_http_suspense_sessions: u64,
}

/// Declarative Shadow DOM and fault-isolation configuration for V2 Suspense sessions.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MandrillHtmlSuspenseConfig {
    pub shadow_mode: u32,
    pub delegates_focus: u32,
    pub clonable: u32,
    pub serializable: u32,
    pub timeout_ms: u64,
    pub max_boundaries: u32,
    pub pad: u32,
}

impl MandrillHtmlSuspenseConfig {
    /// Construct canonical default Suspense configuration (`ShadowRootMode::Open`, no shadow flags).
    #[must_use]
    pub const fn defaults() -> Self {
        Self {
            shadow_mode: MandrillShadowRootMode::Open as u32,
            delegates_focus: 0,
            clonable: 0,
            serializable: 0,
            timeout_ms: 0,
            max_boundaries: 0,
            pad: 0,
        }
    }
}

impl Default for MandrillHtmlSuspenseConfig {
    fn default() -> Self {
        Self::defaults()
    }
}

/// Per-slot submission specification for `mandrill_html_suspense_submit_slot_v2`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillHtmlSuspenseSlotV2 {
    pub slot_index: u32,
    pub fault_kind: u32,
    pub delay_ms: u64,
    pub timeout_ms: u64,
    pub slot_name: BorrowedSlice<u8>,
    pub ok_markup: BorrowedSlice<u8>,
    pub err_markup: BorrowedSlice<u8>,
    pub timeout_markup: BorrowedSlice<u8>,
}

/// Configurable Datastar v1 SSE patch options for `mandrill_html_datastar_patch_elements_v2`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MandrillDatastarPatchOptions {
    pub mode: u32,
    pub use_view_transition: u32,
    pub only_if_missing: u32,
    pub pad: u32,
    pub selector: BorrowedSlice<u8>,
    pub event_id: BorrowedSlice<u8>,
    pub if_missing_policy: BorrowedSlice<u8>,
}

impl MandrillDatastarPatchOptions {
    /// Construct canonical default Datastar patch options (`mode = Outer`, all flags off).
    #[must_use]
    pub const fn defaults() -> Self {
        Self {
            mode: 0,
            use_view_transition: 0,
            only_if_missing: 0,
            pad: 0,
            selector: BorrowedSlice::from_slice(&[]),
            event_id: BorrowedSlice::from_slice(&[]),
            if_missing_policy: BorrowedSlice::from_slice(&[]),
        }
    }
}

impl Default for MandrillDatastarPatchOptions {
    fn default() -> Self {
        Self::defaults()
    }
}

const _: () = {
    assert!(size_of::<MandrillHtmlRuntimeConfig>() == 32);
    assert!(align_of::<MandrillHtmlRuntimeConfig>() == 4);
    assert!(offset_of!(MandrillHtmlRuntimeConfig, max_concurrent_streams) == 0);
    assert!(offset_of!(MandrillHtmlRuntimeConfig, max_concurrent_suspense) == 4);
    assert!(offset_of!(MandrillHtmlRuntimeConfig, max_boundaries_per_suspense) == 8);
    assert!(offset_of!(MandrillHtmlRuntimeConfig, max_prefix_bytes) == 12);
    assert!(offset_of!(MandrillHtmlRuntimeConfig, max_suffix_bytes) == 16);
    assert!(offset_of!(MandrillHtmlRuntimeConfig, max_chunk_bytes) == 20);
    assert!(offset_of!(MandrillHtmlRuntimeConfig, max_sse_frame_bytes) == 24);
    assert!(offset_of!(MandrillHtmlRuntimeConfig, panic_message_bytes) == 28);

    assert!(size_of::<MandrillHtmlRuntimeStats>() == 88);
    assert!(align_of::<MandrillHtmlRuntimeStats>() == 8);
    assert!(offset_of!(MandrillHtmlRuntimeStats, configured) == 0);
    assert!(offset_of!(MandrillHtmlRuntimeStats, required_alignment) == 4);
    assert!(offset_of!(MandrillHtmlRuntimeStats, total_partition_bytes) == 8);
    assert!(offset_of!(MandrillHtmlRuntimeStats, suspense_run_frames) == 16);
    assert!(offset_of!(MandrillHtmlRuntimeStats, chunk_pool_capacity) == 24);
    assert!(offset_of!(MandrillHtmlRuntimeStats, chunk_pool_active) == 32);
    assert!(offset_of!(MandrillHtmlRuntimeStats, chunk_pool_high_water) == 40);
    assert!(offset_of!(MandrillHtmlRuntimeStats, suspense_lanes_capacity) == 48);
    assert!(offset_of!(MandrillHtmlRuntimeStats, suspense_lanes_active) == 56);
    assert!(offset_of!(MandrillHtmlRuntimeStats, active_progressive_streams) == 64);
    assert!(offset_of!(MandrillHtmlRuntimeStats, active_suspense_sessions) == 72);
    assert!(offset_of!(MandrillHtmlRuntimeStats, active_http_suspense_sessions) == 80);

    assert!(size_of::<MandrillHtmlSuspenseConfig>() == 32);
    assert!(align_of::<MandrillHtmlSuspenseConfig>() == 8);
    assert!(offset_of!(MandrillHtmlSuspenseConfig, shadow_mode) == 0);
    assert!(offset_of!(MandrillHtmlSuspenseConfig, delegates_focus) == 4);
    assert!(offset_of!(MandrillHtmlSuspenseConfig, clonable) == 8);
    assert!(offset_of!(MandrillHtmlSuspenseConfig, serializable) == 12);
    assert!(offset_of!(MandrillHtmlSuspenseConfig, timeout_ms) == 16);
    assert!(offset_of!(MandrillHtmlSuspenseConfig, max_boundaries) == 24);
    assert!(offset_of!(MandrillHtmlSuspenseConfig, pad) == 28);

    assert!(size_of::<MandrillHtmlSuspenseSlotV2>() == 88);
    assert!(align_of::<MandrillHtmlSuspenseSlotV2>() == 8);
    assert!(offset_of!(MandrillHtmlSuspenseSlotV2, slot_index) == 0);
    assert!(offset_of!(MandrillHtmlSuspenseSlotV2, fault_kind) == 4);
    assert!(offset_of!(MandrillHtmlSuspenseSlotV2, delay_ms) == 8);
    assert!(offset_of!(MandrillHtmlSuspenseSlotV2, timeout_ms) == 16);
    assert!(offset_of!(MandrillHtmlSuspenseSlotV2, slot_name) == 24);
    assert!(offset_of!(MandrillHtmlSuspenseSlotV2, ok_markup) == 40);
    assert!(offset_of!(MandrillHtmlSuspenseSlotV2, err_markup) == 56);
    assert!(offset_of!(MandrillHtmlSuspenseSlotV2, timeout_markup) == 72);

    assert!(size_of::<MandrillDatastarPatchOptions>() == 64);
    assert!(align_of::<MandrillDatastarPatchOptions>() == 8);
    assert!(offset_of!(MandrillDatastarPatchOptions, mode) == 0);
    assert!(offset_of!(MandrillDatastarPatchOptions, use_view_transition) == 4);
    assert!(offset_of!(MandrillDatastarPatchOptions, only_if_missing) == 8);
    assert!(offset_of!(MandrillDatastarPatchOptions, pad) == 12);
    assert!(offset_of!(MandrillDatastarPatchOptions, selector) == 16);
    assert!(offset_of!(MandrillDatastarPatchOptions, event_id) == 32);
    assert!(offset_of!(MandrillDatastarPatchOptions, if_missing_policy) == 48);
};
