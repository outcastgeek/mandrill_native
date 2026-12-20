//! Compile-time exact Rust bridge and subsystem memory demand dispatcher across all 10 workspace
//! calculators (`ASGI`, `TRACING`, `OTEL`, `SQL`, `IDENTITY`, `WEB`, `TOKIO`, `RAYON`, `HTML`,
//! `CMS`).
//!
//! Invokes each crate's authoritative demand validator and calculator directly (zero magic floors,
//! zero silent clamps) and returns `(min_total_segment_bytes, required_alignment)`.

use asgi_server::abi::{AsgiHostCapacities, AsgiTokioConfig};
use asgi_server::demand::compute_rust_demand;
use core::alloc::Layout;
use core::mem::{align_of, offset_of, size_of};
use core::num::NonZeroUsize;
use effect::memory::{Bytes, FramePool, MemoryError, RegionAllocator};
use effect::{Effect, PreparedCleanupPool, PreparedScopeClose, ProviderAdmission};
use effect_cms::forms::MergedFormCapacity;
use effect_cms::localization::LocalizedDraftCapacity;
use effect_cms::memory::{CmsMemoryCapacity, PreparedCmsMemory};
use effect_cms::validation::ValidationResultCapacity;
use effect_html::HtmlError;
use effect_html::runtime::{HtmlRuntimeConfig, HtmlRuntimeDemand};
use effect_otel_bridge::abi::COtelCapacity;
use effect_otel_bridge::demand::compute_otel_demand;
use effect_server_identity_bridge::abi::IdentityCapacities;
use effect_server_identity_bridge::demand::compute_identity_demand;
use effect_server_web_bridge::abi::WebCapacities;
use effect_server_web_bridge::demand::compute_web_demand;
use effect_sql_bridge::abi::SqlCapacities;
use effect_sql_bridge::demand::compute_sql_demand;
use effect_tokio::PreparedTokioClock;
use effect_tracing_bridge::abi::CTracingCapacity;
use effect_tracing_bridge::demand::compute_tracing_demand;
use tokio::runtime::Runtime as TokioRuntime;

/// Bridge selector for `mpkgs/asgi` (`AsgiComptimeDemandInput` -> `AsgiRustDemand`).
pub const BRIDGE_ASGI: u64 = 1;
/// Bridge selector for `mpkgs/effect_tracing` (`CTracingCapacity` -> `CTracingDemand`).
pub const BRIDGE_TRACING: u64 = 2;
/// Bridge selector for `mpkgs/effect_otel` (`COtelCapacity` -> `COtelDemand`).
pub const BRIDGE_OTEL: u64 = 3;
/// Bridge selector for `mpkgs/effect_sql` (`SqlCapacities` -> `SqlDemand`).
pub const BRIDGE_SQL: u64 = 4;
/// Bridge selector for `mpkgs/effect_server_identity` (`IdentityCapacities` -> `IdentityDemand`).
pub const BRIDGE_IDENTITY: u64 = 5;
/// Bridge selector for `mpkgs/effect_server_web` (`WebCapacities` -> `WebDemand`).
pub const BRIDGE_WEB: u64 = 6;
/// Subsystem selector for `effect_tokio` (`TokioComptimeDemandInput` -> regional Tokio demand).
pub const BRIDGE_TOKIO: u64 = 7;
/// Subsystem selector for `effect_rayon` (`RayonComptimeDemandInput` -> regional Rayon demand).
pub const BRIDGE_RAYON: u64 = 8;
/// Subsystem selector for `effect_html` (`HtmlComptimeDemandInput` -> `HtmlRuntimeDemand`).
pub const BRIDGE_HTML: u64 = 9;
/// Subsystem selector for `effect_cms` (`CmsComptimeDemandInput` -> `PreparedCmsMemory` demand).
pub const BRIDGE_CMS: u64 = 10;

/// Exact regional allocation slabs reserved by `ProviderAdmission::reserve(..., 1)`
/// (`SlotPool<State>` + `PreparedLatch` slot + 2 notification `Event` slabs).
const PROVIDER_ADMISSION_ALLOC_SLABS: usize = 4;
/// Independent admission pools provisioned for Tokio (task spawner + blocking executor).
const TOKIO_ADMISSION_POOLS: usize = 2;

/// Combined C-ABI demand input for `BRIDGE_ASGI` (`bridge_id == 1`).
///
/// Packs `AsgiTokioConfig` (`40` bytes) immediately followed by `AsgiHostCapacities`
/// (`84` bytes) with zero inter-field padding (`124` bytes total, 4-byte aligned),
/// preserving consumer authority over every Tokio and ASGI capacity field.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct AsgiComptimeDemandInput {
    /// Caller-supplied Tokio runtime and diagnostic capacities (`40` bytes).
    pub tokio: AsgiTokioConfig,
    /// Caller-supplied ASGI host HTTP, WebSocket, and lifespan capacities (`84` bytes).
    pub host: AsgiHostCapacities,
}

/// C-ABI demand input for `BRIDGE_TOKIO` (`bridge_id == 7`).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct TokioComptimeDemandInput {
    /// Multithreaded Tokio worker threads (must be `>= 2` per `effect_tokio`).
    pub tokio_workers: u32,
    /// Maximum admitted concurrent Tokio tasks (must be `>= 1`).
    pub task_admission: u32,
    /// Maximum admitted concurrent Tokio blocking jobs (must be `>= 1`).
    pub blocking_admission: u32,
    /// Prepared timer slots in `PreparedTokioClock` (must be `>= 1`).
    pub timers: u32,
}

/// C-ABI demand input for `BRIDGE_RAYON` (`bridge_id == 8`).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct RayonComptimeDemandInput {
    /// Rayon worker threads (`0` disables Rayon with `0` bytes; requires `admission == 0`).
    pub workers: u32,
    /// Maximum admitted concurrent Rayon CPU jobs (`>= 1` when `workers >= 1`).
    pub admission: u32,
}

/// C-ABI demand input for `BRIDGE_HTML` (`bridge_id == 9`).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct HtmlComptimeDemandInput {
    /// Maximum concurrent progressive HTML or Datastar SSE streams (must be `>= 1`).
    pub max_concurrent_streams: u32,
    /// Maximum concurrent out-of-order DSD Suspense requests (must be `>= 1`).
    pub max_concurrent_suspense: u32,
    /// Maximum concurrent Suspense boundaries per Suspense response (must be `>= 1`).
    pub max_boundaries_per_suspense: u32,
    /// Maximum pre-commit prefix byte budget per streamed/Suspense page (must be `>= 1`).
    pub max_prefix_bytes: u32,
    /// Maximum balanced closing suffix byte budget per streamed/Suspense page (must be `>= 1`).
    pub max_suffix_bytes: u32,
    /// Maximum byte budget per progressive stream or Suspense boundary chunk (must be `>= 1`).
    pub max_chunk_bytes: u32,
    /// Maximum byte budget per Datastar v1 SSE frame (must be `>= 1`).
    pub max_sse_frame_bytes: u32,
    /// Per-slot diagnostic byte budget for prepared panic capture (must be `>= 1`).
    pub panic_message_bytes: u32,
}

/// C-ABI demand input for `BRIDGE_CMS` (`bridge_id == 10`).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct CmsComptimeDemandInput {
    /// Maximum simultaneously retained merged form snapshots (must be `>= 1`).
    pub forms: u32,
    /// Maximum stored query and body field pairs per form snapshot (must be `>= 1`).
    pub form_fields: u32,
    /// Combined decoded key/value byte capacity per form snapshot (must be `>= 1`).
    pub form_bytes: u32,
    /// Maximum concurrently retained validation results (must be `>= 1`).
    pub validation_results: u32,
    /// Maximum validation issue records per result (must be `>= 1`).
    pub validation_issues: u32,
    /// Combined text and dotted-path byte capacity per validation result (must be `>= 1`).
    pub validation_bytes: u32,
    /// Maximum concurrently retained localized draft snapshots and language drafts (must be `>= 1`).
    pub localized_drafts: u32,
    /// Combined language and authoring byte capacity per localized draft snapshot (must be `>= 1`).
    pub localized_draft_bytes: u32,
    /// Maximum concurrently retained Datastar CMS event frames (must be `>= 1`).
    pub event_frames: u32,
    /// Byte capacity per retained Datastar CMS event frame (must be `>= 1`).
    pub event_frame_bytes: u32,
}

const _: () = {
    assert!(size_of::<AsgiComptimeDemandInput>() == 124);
    assert!(align_of::<AsgiComptimeDemandInput>() == 4);
    assert!(offset_of!(AsgiComptimeDemandInput, tokio) == 0);
    assert!(offset_of!(AsgiComptimeDemandInput, host) == 40);

    assert!(size_of::<TokioComptimeDemandInput>() == 16);
    assert!(align_of::<TokioComptimeDemandInput>() == 4);
    assert!(offset_of!(TokioComptimeDemandInput, tokio_workers) == 0);
    assert!(offset_of!(TokioComptimeDemandInput, task_admission) == 4);
    assert!(offset_of!(TokioComptimeDemandInput, blocking_admission) == 8);
    assert!(offset_of!(TokioComptimeDemandInput, timers) == 12);

    assert!(size_of::<RayonComptimeDemandInput>() == 8);
    assert!(align_of::<RayonComptimeDemandInput>() == 4);
    assert!(offset_of!(RayonComptimeDemandInput, workers) == 0);
    assert!(offset_of!(RayonComptimeDemandInput, admission) == 4);

    assert!(size_of::<HtmlComptimeDemandInput>() == 32);
    assert!(align_of::<HtmlComptimeDemandInput>() == 4);
    assert!(offset_of!(HtmlComptimeDemandInput, max_concurrent_streams) == 0);
    assert!(offset_of!(HtmlComptimeDemandInput, max_concurrent_suspense) == 4);
    assert!(offset_of!(HtmlComptimeDemandInput, max_boundaries_per_suspense) == 8);
    assert!(offset_of!(HtmlComptimeDemandInput, max_prefix_bytes) == 12);
    assert!(offset_of!(HtmlComptimeDemandInput, max_suffix_bytes) == 16);
    assert!(offset_of!(HtmlComptimeDemandInput, max_chunk_bytes) == 20);
    assert!(offset_of!(HtmlComptimeDemandInput, max_sse_frame_bytes) == 24);
    assert!(offset_of!(HtmlComptimeDemandInput, panic_message_bytes) == 28);

    assert!(size_of::<CmsComptimeDemandInput>() == 40);
    assert!(align_of::<CmsComptimeDemandInput>() == 4);
    assert!(offset_of!(CmsComptimeDemandInput, forms) == 0);
    assert!(offset_of!(CmsComptimeDemandInput, form_fields) == 4);
    assert!(offset_of!(CmsComptimeDemandInput, form_bytes) == 8);
    assert!(offset_of!(CmsComptimeDemandInput, validation_results) == 12);
    assert!(offset_of!(CmsComptimeDemandInput, validation_issues) == 16);
    assert!(offset_of!(CmsComptimeDemandInput, validation_bytes) == 20);
    assert!(offset_of!(CmsComptimeDemandInput, localized_drafts) == 24);
    assert!(offset_of!(CmsComptimeDemandInput, localized_draft_bytes) == 28);
    assert!(offset_of!(CmsComptimeDemandInput, event_frames) == 32);
    assert!(offset_of!(CmsComptimeDemandInput, event_frame_bytes) == 36);
};

/// Convert `(min_bytes, required_alignment)` from `usize` into `(u64, u64)`.
fn pair_to_u64(min_bytes: usize, required_alignment: usize) -> Result<(u64, u64), String> {
    let bytes_u64 = u64::try_from(min_bytes)
        .map_err(|_| format!("demand min_bytes ({min_bytes}) overflows u64"))?;
    let align_u64 = u64::try_from(required_alignment)
        .map_err(|_| format!("demand required_alignment ({required_alignment}) overflows u64"))?;
    Ok((bytes_u64, align_u64))
}

/// Convert a required `u32` capacity field into `NonZeroUsize` with explicit diagnostics (zero clamps).
fn non_zero_u32(bridge: &str, field: &str, value: u32) -> Result<NonZeroUsize, String> {
    let as_usize = usize::try_from(value).map_err(|_| {
        format!("{bridge} demand validation failed: {field} ({value}) overflows usize")
    })?;
    NonZeroUsize::new(as_usize)
        .ok_or_else(|| format!("{bridge} demand validation failed: {field} must be >= 1"))
}

/// Exact single-allocation `RegionAllocator` partition header charge for `align`.
fn alloc_header(align: usize) -> Result<usize, MemoryError> {
    let layout = Layout::from_size_align(1, align.max(align_of::<usize>()))
        .map_err(|_| MemoryError::InvalidLayout)?;
    Ok(RegionAllocator::fresh_partition_capacity(layout)?.get())
}

/// Exact fresh-partition bytes for a `FramePool` holding `count` frames of `layout`.
fn frame_pool_partition_bytes(count: usize, layout: Layout) -> Result<usize, MemoryError> {
    let payload = FramePool::storage_bytes(count, layout)?.get();
    let slot_hdr = alloc_header(align_of::<usize>())?;
    let frame_hdr = alloc_header(layout.align())?
        .checked_mul(count)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    payload
        .checked_add(slot_hdr)
        .and_then(|v| v.checked_add(frame_hdr))
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact fresh-partition bytes for one regional `ProviderAdmission` reservation.
fn provider_admission_partition_bytes() -> Result<usize, MemoryError> {
    let payload = ProviderAdmission::storage_bytes(1)?.get();
    let overhead = alloc_header(align_of::<usize>())?
        .checked_mul(PROVIDER_ADMISSION_ALLOC_SLABS)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    payload
        .checked_add(overhead)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Derive the exact callback `FramePool` layout required by `HtmlRuntimeDemand::demand::<HtmlError>`
/// directly from `effect` frame layout calculators (zero magic sizes).
fn html_callback_frame_layout() -> Result<Layout, MemoryError> {
    let sync_layout = Effect::<(), HtmlError, ()>::sync_execution_layout()?;
    let scope_close = PreparedScopeClose::<(), HtmlError, ()>::demand(0)?;
    let cleanup_layout = PreparedCleanupPool::<HtmlError>::frame_layout();
    let owned_run = Effect::<(), HtmlError, ()>::owned_run_frame_layout();
    let layouts = [
        sync_layout,
        scope_close.frame_layout,
        cleanup_layout,
        owned_run,
    ];
    let mut max_size: usize = 0;
    let mut max_align: usize = align_of::<usize>();
    for layout in layouts {
        max_size = max_size.max(layout.size());
        max_align = max_align.max(layout.align());
    }
    Layout::from_size_align(max_size, max_align)
        .map(|layout| layout.pad_to_align())
        .map_err(|_| MemoryError::InvalidLayout)
}

/// Compute exact regional partition demand for `BRIDGE_TOKIO`.
fn compute_tokio_comptime_demand(input: TokioComptimeDemandInput) -> Result<(u64, u64), String> {
    if input.tokio_workers < 2 {
        return Err(String::from(
            "Tokio demand validation failed: tokio_workers must be >= 2 (effect_tokio requirement)",
        ));
    }
    let _ = non_zero_u32("Tokio", "task_admission", input.task_admission)?;
    let _ = non_zero_u32("Tokio", "blocking_admission", input.blocking_admission)?;
    let timers = non_zero_u32("Tokio", "timers", input.timers)?;

    let runtime_frame_bytes = frame_pool_partition_bytes(1, Layout::new::<TokioRuntime>())
        .map_err(|err| format!("Tokio runtime frame demand failed: {err:?}"))?;
    let single_admission_bytes = provider_admission_partition_bytes()
        .map_err(|err| format!("Tokio admission demand failed: {err:?}"))?;
    let admission_frame_bytes = single_admission_bytes
        .checked_mul(TOKIO_ADMISSION_POOLS)
        .ok_or_else(|| String::from("Tokio admission demand overflow"))?;
    let clock_payload = PreparedTokioClock::storage_bytes(timers)
        .map_err(|err| format!("Tokio clock storage demand failed: {err:?}"))?
        .get();
    let clock_allocs = timers
        .get()
        .checked_add(1)
        .ok_or_else(|| String::from("Tokio clock allocation count overflow"))?;
    let clock_overhead = alloc_header(align_of::<usize>())
        .and_then(|h| h.checked_mul(clock_allocs).ok_or(MemoryError::ArithmeticOverflow))
        .map_err(|err| format!("Tokio clock overhead demand failed: {err:?}"))?;

    let total_bytes = runtime_frame_bytes
        .checked_add(admission_frame_bytes)
        .and_then(|v| v.checked_add(clock_payload))
        .and_then(|v| v.checked_add(clock_overhead))
        .ok_or_else(|| String::from("Tokio total demand overflow"))?;
    let required_align = align_of::<TokioRuntime>().max(align_of::<usize>());
    pair_to_u64(total_bytes, required_align)
}

/// Compute exact regional partition demand for `BRIDGE_RAYON`.
fn compute_rayon_comptime_demand(input: RayonComptimeDemandInput) -> Result<(u64, u64), String> {
    let required_align = align_of::<rayon::ThreadPool>().max(align_of::<usize>());
    if input.workers == 0 {
        if input.admission != 0 {
            return Err(String::from(
                "Rayon demand validation failed: admission must be 0 when workers == 0",
            ));
        }
        return pair_to_u64(0, required_align);
    }
    let _ = non_zero_u32("Rayon", "admission", input.admission)?;

    let pool_frame_bytes = frame_pool_partition_bytes(1, Layout::new::<rayon::ThreadPool>())
        .map_err(|err| format!("Rayon thread pool frame demand failed: {err:?}"))?;
    let admission_frame_bytes = provider_admission_partition_bytes()
        .map_err(|err| format!("Rayon admission demand failed: {err:?}"))?;
    let total_bytes = pool_frame_bytes
        .checked_add(admission_frame_bytes)
        .ok_or_else(|| String::from("Rayon total demand overflow"))?;
    pair_to_u64(total_bytes, required_align)
}

/// Compute exact regional partition demand for `BRIDGE_HTML` via `HtmlRuntimeDemand::demand`.
fn compute_html_comptime_demand(input: HtmlComptimeDemandInput) -> Result<(u64, u64), String> {
    let config = HtmlRuntimeConfig {
        max_concurrent_streams: non_zero_u32(
            "HTML",
            "max_concurrent_streams",
            input.max_concurrent_streams,
        )?,
        max_concurrent_suspense: non_zero_u32(
            "HTML",
            "max_concurrent_suspense",
            input.max_concurrent_suspense,
        )?,
        max_boundaries_per_suspense: non_zero_u32(
            "HTML",
            "max_boundaries_per_suspense",
            input.max_boundaries_per_suspense,
        )?,
        max_prefix_bytes: non_zero_u32("HTML", "max_prefix_bytes", input.max_prefix_bytes)?,
        max_suffix_bytes: non_zero_u32("HTML", "max_suffix_bytes", input.max_suffix_bytes)?,
        max_chunk_bytes: non_zero_u32("HTML", "max_chunk_bytes", input.max_chunk_bytes)?,
        max_sse_frame_bytes: non_zero_u32(
            "HTML",
            "max_sse_frame_bytes",
            input.max_sse_frame_bytes,
        )?,
        panic_message_bytes: Bytes::new(
            non_zero_u32("HTML", "panic_message_bytes", input.panic_message_bytes)?.get(),
        ),
    };
    let frame_layout = html_callback_frame_layout()
        .map_err(|err| format!("HTML callback frame layout failed: {err:?}"))?;
    let demand = HtmlRuntimeDemand::demand::<HtmlError>(&config, frame_layout)
        .map_err(|err| format!("HTML demand validation failed: {err:?}"))?;
    pair_to_u64(demand.total_partition_bytes.get(), demand.required_alignment)
}

/// Compute exact regional partition demand for `BRIDGE_CMS` via `PreparedCmsMemory::partition_demand`.
fn compute_cms_comptime_demand(input: CmsComptimeDemandInput) -> Result<(u64, u64), String> {
    let forms = non_zero_u32("CMS", "forms", input.forms)?;
    let form_fields = non_zero_u32("CMS", "form_fields", input.form_fields)?;
    let form_bytes = Bytes::new(non_zero_u32("CMS", "form_bytes", input.form_bytes)?.get());
    let validation_results =
        non_zero_u32("CMS", "validation_results", input.validation_results)?;
    let validation_issues = non_zero_u32("CMS", "validation_issues", input.validation_issues)?;
    let validation_bytes =
        Bytes::new(non_zero_u32("CMS", "validation_bytes", input.validation_bytes)?.get());
    let localized_drafts = non_zero_u32("CMS", "localized_drafts", input.localized_drafts)?;
    let localized_draft_bytes = Bytes::new(
        non_zero_u32("CMS", "localized_draft_bytes", input.localized_draft_bytes)?.get(),
    );
    let event_frames = non_zero_u32("CMS", "event_frames", input.event_frames)?;
    let event_frame_bytes =
        Bytes::new(non_zero_u32("CMS", "event_frame_bytes", input.event_frame_bytes)?.get());

    let capacity = CmsMemoryCapacity {
        forms: MergedFormCapacity {
            forms,
            pairs: form_fields,
            bytes: form_bytes,
            query_segments: form_fields,
            body_segments: form_fields,
        },
        validation_results: ValidationResultCapacity {
            results: validation_results,
            issues: validation_issues,
            arguments: 0,
            path_bytes: validation_bytes,
            text_bytes: validation_bytes,
        },
        localized_drafts: LocalizedDraftCapacity {
            snapshots: localized_drafts,
            drafts: localized_drafts,
            bytes: localized_draft_bytes,
        },
        event_frames,
        event_frame_bytes,
    };
    let demand = PreparedCmsMemory::partition_demand(capacity)
        .map_err(|err| format!("CMS demand validation failed: {err:?}"))?;
    pair_to_u64(demand.bytes.get(), demand.alignment)
}

/// Validate exact byte length and read a `#[repr(C)]` capacity struct via `read_unaligned`.
///
/// # Safety
/// `cap_ptr` must be non-null and readable for `cap_len` bytes.
unsafe fn read_cap_struct<T: Copy>(
    bridge_name: &str,
    cap_ptr: *const u8,
    cap_len: u64,
) -> Result<T, String> {
    let expected = size_of::<T>();
    let actual = usize::try_from(cap_len).map_err(|_| {
        format!("{bridge_name} demand input length ({cap_len}) overflows usize")
    })?;
    if actual != expected {
        return Err(format!(
            "{bridge_name} demand input size mismatch: expected {expected} bytes, got {actual}"
        ));
    }
    // SAFETY: caller validated `cap_ptr` is non-null and readable for `actual == size_of::<T>()` bytes.
    Ok(unsafe { core::ptr::read_unaligned(cap_ptr.cast::<T>()) })
}

/// Evaluate the authoritative Rust bridge or subsystem demand calculator for `bridge_id`.
///
/// # Safety
/// `cap_ptr` must be valid for reading `cap_len` bytes when non-null.
///
/// # Errors
/// Returns a descriptive diagnostic string when `cap_ptr` is null, `bridge_id` is unknown,
/// `cap_len` mismatches the expected `#[repr(C)]` struct size, or any capacity fails validation.
pub unsafe fn query_bridge_demand(
    bridge_id: u64,
    cap_ptr: *const u8,
    cap_len: u64,
) -> Result<(u64, u64), String> {
    if cap_ptr.is_null() {
        return Err(String::from("demand capacity pointer is null"));
    }
    match bridge_id {
        BRIDGE_ASGI => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let input: AsgiComptimeDemandInput =
                unsafe { read_cap_struct("ASGI", cap_ptr, cap_len) }?;
            let demand = compute_rust_demand(&input.tokio, &input.host)
                .map_err(|err| format!("ASGI demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_bytes, demand.required_alignment)
        }
        BRIDGE_TRACING => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let cap: CTracingCapacity =
                unsafe { read_cap_struct("Tracing", cap_ptr, cap_len) }?;
            let demand = compute_tracing_demand(&cap)
                .map_err(|err| format!("Tracing demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_bytes, demand.required_alignment)
        }
        BRIDGE_OTEL => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let cap: COtelCapacity = unsafe { read_cap_struct("OTel", cap_ptr, cap_len) }?;
            let demand = compute_otel_demand(&cap)
                .map_err(|err| format!("OTel demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_bytes, demand.required_alignment)
        }
        BRIDGE_SQL => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let cap: SqlCapacities = unsafe { read_cap_struct("SQL", cap_ptr, cap_len) }?;
            let demand = compute_sql_demand(&cap)
                .map_err(|err| format!("SQL demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_bytes, demand.required_alignment)
        }
        BRIDGE_IDENTITY => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let cap: IdentityCapacities =
                unsafe { read_cap_struct("Identity", cap_ptr, cap_len) }?;
            let demand = compute_identity_demand(&cap)
                .map_err(|err| format!("Identity demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_segment_bytes, demand.required_alignment)
        }
        BRIDGE_WEB => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let cap: WebCapacities = unsafe { read_cap_struct("Web", cap_ptr, cap_len) }?;
            let demand = compute_web_demand(&cap)
                .map_err(|err| format!("Web demand validation failed: {err:?}"))?;
            pair_to_u64(demand.min_total_segment_bytes, demand.required_alignment)
        }
        BRIDGE_TOKIO => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let input: TokioComptimeDemandInput =
                unsafe { read_cap_struct("Tokio", cap_ptr, cap_len) }?;
            compute_tokio_comptime_demand(input)
        }
        BRIDGE_RAYON => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let input: RayonComptimeDemandInput =
                unsafe { read_cap_struct("Rayon", cap_ptr, cap_len) }?;
            compute_rayon_comptime_demand(input)
        }
        BRIDGE_HTML => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let input: HtmlComptimeDemandInput =
                unsafe { read_cap_struct("HTML", cap_ptr, cap_len) }?;
            compute_html_comptime_demand(input)
        }
        BRIDGE_CMS => {
            // SAFETY: non-null `cap_ptr` validated above; size verified inside `read_cap_struct`.
            let input: CmsComptimeDemandInput =
                unsafe { read_cap_struct("CMS", cap_ptr, cap_len) }?;
            compute_cms_comptime_demand(input)
        }
        other => Err(format!(
            "unknown bridge_id {other} (expected 1=ASGI, 2=TRACING, 3=OTEL, 4=SQL, 5=IDENTITY, 6=WEB, 7=TOKIO, 8=RAYON, 9=HTML, 10=CMS)"
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn query<T: Copy>(bridge_id: u64, input: &T) -> Result<(u64, u64), String> {
        let len = u64::try_from(size_of::<T>()).map_err(|_| String::from("size overflow"))?;
        // SAFETY: `input` is a valid stack reference for `size_of::<T>()` bytes.
        unsafe { query_bridge_demand(bridge_id, core::ptr::from_ref(input).cast::<u8>(), len) }
    }

    const fn valid_tokio() -> TokioComptimeDemandInput {
        TokioComptimeDemandInput {
            tokio_workers: 2,
            task_admission: 64,
            blocking_admission: 16,
            timers: 32,
        }
    }

    const fn valid_rayon() -> RayonComptimeDemandInput {
        RayonComptimeDemandInput {
            workers: 2,
            admission: 16,
        }
    }

    const fn valid_html() -> HtmlComptimeDemandInput {
        HtmlComptimeDemandInput {
            max_concurrent_streams: 4,
            max_concurrent_suspense: 2,
            max_boundaries_per_suspense: 4,
            max_prefix_bytes: 4096,
            max_suffix_bytes: 1024,
            max_chunk_bytes: 2048,
            max_sse_frame_bytes: 1024,
            panic_message_bytes: 256,
        }
    }

    const fn valid_cms() -> CmsComptimeDemandInput {
        CmsComptimeDemandInput {
            forms: 4,
            form_fields: 32,
            form_bytes: 4096,
            validation_results: 4,
            validation_issues: 16,
            validation_bytes: 2048,
            localized_drafts: 4,
            localized_draft_bytes: 4096,
            event_frames: 8,
            event_frame_bytes: 2048,
        }
    }

    #[test]
    fn phase2_bridges_compute_exact_demand() -> Result<(), String> {
        let (tokio_bytes, tokio_align) = query(BRIDGE_TOKIO, &valid_tokio())?;
        assert!(tokio_bytes > 0);
        assert!(tokio_align.is_power_of_two() && tokio_align >= 8);

        let (rayon_bytes, rayon_align) = query(BRIDGE_RAYON, &valid_rayon())?;
        assert!(rayon_bytes > 0);
        assert!(rayon_align.is_power_of_two() && rayon_align >= 8);

        let disabled_rayon = RayonComptimeDemandInput {
            workers: 0,
            admission: 0,
        };
        let (zero_rayon_bytes, zero_rayon_align) = query(BRIDGE_RAYON, &disabled_rayon)?;
        assert_eq!(zero_rayon_bytes, 0);
        assert!(zero_rayon_align.is_power_of_two() && zero_rayon_align >= 8);

        let (html_bytes, html_align) = query(BRIDGE_HTML, &valid_html())?;
        assert!(html_bytes > 0);
        assert!(html_align.is_power_of_two() && html_align >= 8);

        let (cms_bytes, cms_align) = query(BRIDGE_CMS, &valid_cms())?;
        assert!(cms_bytes > 0);
        assert!(cms_align.is_power_of_two() && cms_align >= 8);
        Ok(())
    }

    #[test]
    fn phase2_bridges_reject_zero_and_invalid_capacities_without_clamping() {
        let mut bad_tokio = valid_tokio();
        bad_tokio.tokio_workers = 1;
        assert!(query(BRIDGE_TOKIO, &bad_tokio).is_err());

        let mut bad_tokio_timers = valid_tokio();
        bad_tokio_timers.timers = 0;
        assert!(query(BRIDGE_TOKIO, &bad_tokio_timers).is_err());

        let bad_rayon_disabled_with_adm = RayonComptimeDemandInput {
            workers: 0,
            admission: 4,
        };
        assert!(query(BRIDGE_RAYON, &bad_rayon_disabled_with_adm).is_err());

        let bad_rayon_zero_adm = RayonComptimeDemandInput {
            workers: 2,
            admission: 0,
        };
        assert!(query(BRIDGE_RAYON, &bad_rayon_zero_adm).is_err());

        let mut bad_html = valid_html();
        bad_html.max_concurrent_suspense = 0;
        assert!(query(BRIDGE_HTML, &bad_html).is_err());

        let mut bad_html_panic = valid_html();
        bad_html_panic.panic_message_bytes = 0;
        assert!(query(BRIDGE_HTML, &bad_html_panic).is_err());

        let mut bad_cms = valid_cms();
        bad_cms.event_frame_bytes = 0;
        assert!(query(BRIDGE_CMS, &bad_cms).is_err());

        let mut bad_cms_forms = valid_cms();
        bad_cms_forms.forms = 0;
        assert!(query(BRIDGE_CMS, &bad_cms_forms).is_err());
    }
}
