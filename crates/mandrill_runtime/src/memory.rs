//! Pure-Rust root `PreparedMemory`, `ProgramAllocator` activation, AWS-LC + zstd routing,
//! and exact mathematical partition demand accounting.
//!
//! Zero magic numbers, zero silent clamps: every minimum byte count is derived directly from
//! `Layout`, `RegionAllocator::fresh_partition_capacity`, `MemoryPlan::allocation_layout_in`,
//! `PreparedQueue::demand`, `PreparedPanicPool::demand`, `PreparedCleanupPool::storage_bytes`,
//! `PreparedTokioClock::storage_bytes`, `SlotPool::storage_bytes`, and `FramePool::storage_bytes`.

use crate::abi::{MandrillBudgetConfig, MandrillDemandReport, MandrillEvent, MandrillStatus};
use core::mem::align_of;
use core::num::NonZeroUsize;
use effect::memory::{
    Buffer, Bytes, FramePool, Memory, MemoryError, MemoryPlan, MemoryPolicy, Partition,
    PreparedMemory, ProgramAllocator, ProgramAllocatorError, RegionAllocator, RegionId, SlotPool,
    StaticBootstrap,
};
use effect::{
    PanicMessageOverflow, PreparedCleanupConfig, PreparedCleanupPool, PreparedPanicConfig,
    PreparedPanicPool, PreparedQueue, PreparedQueueCapacity, ProviderAdmission, QueueCapacity,
    QueueError,
};
use effect_sql::native_allocator::{
    AWS_LC_REQUIRED_ALIGNMENT, AwsLcAllocator, AwsLcInstallError, install_aws_lc_allocator,
};
use effect_tokio::PreparedTokioClock;
use std::alloc::{Layout, System};
use std::sync::OnceLock;
use tokio::runtime::Runtime as TokioRuntime;
// Intentional feature bridge: pins workspace `zstd` (`with-rust-allocator`) so every native zstd
// allocation flows through `GLOBAL` (`ProgramAllocator`) instead of system C `malloc`.
use zstd as _;

include!(concat!(env!("OUT_DIR"), "/bootstrap_config.rs"));

/// Static bootstrap backing serving bounded pre-activation Rust allocations.
static BOOTSTRAP: StaticBootstrap<BOOTSTRAP_BYTES> = StaticBootstrap::new();

/// Process-wide `ProgramAllocator` owned by the `libmandrill_runtime` native root.
#[global_allocator]
pub(crate) static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);

/// Permanent sealed `Memory<'static>` backing `GLOBAL` after one-time process activation.
static ACTIVATED_PROCESS_MEMORY: OnceLock<Memory<'static>> = OnceLock::new();

/// One-time observation handle for the installed AWS-LC native allocator callback.
static INSTALLED_AWS_LC: OnceLock<AwsLcAllocator> = OnceLock::new();

/// Physically disjoint regional partition identifiers.
pub const REGION_PROCESS: RegionId = RegionId::named("mandrill.process");
/// Root control metadata + event ring partition.
pub const REGION_EVENT_RING: RegionId = RegionId::named("mandrill.event_ring");
/// `effect_tokio` runtime, task/blocking admission, and `PreparedTokioClock` partition.
pub const REGION_TOKIO: RegionId = RegionId::named("mandrill.tokio");
/// `effect_rayon` regional thread pool and admission partition.
pub const REGION_RAYON: RegionId = RegionId::named("mandrill.rayon");
/// `effect_server` HTTP/H2C/WS/SSE/Route/Pipeline partition.
pub const REGION_SERVER: RegionId = RegionId::named("mandrill.server");
/// `effect_html` sink, streaming, DSD Suspense, and Datastar SSE partition.
pub const REGION_HTML: RegionId = RegionId::named("mandrill.html");
/// `effect_cms` resource pages, forms, drafts, and event frames partition.
pub const REGION_CMS: RegionId = RegionId::named("mandrill.cms");
/// `effect_sql` + `sqlx_turso` partition.
pub const REGION_SQL: RegionId = RegionId::named("mandrill.sql");
/// `effect_server_identity` + `identity_rs` partition.
pub const REGION_IDENTITY: RegionId = RegionId::named("mandrill.identity");
/// `effect_server_web` security, localization, Vite, and `OutputCache` partition.
pub const REGION_WEB: RegionId = RegionId::named("mandrill.web");
/// `effect_otel` spans, metrics, and propagation partition.
pub const REGION_OTEL: RegionId = RegionId::named("mandrill.otel");
/// `effect_tracing` span bank and diagnostics partition.
pub const REGION_TRACING: RegionId = RegionId::named("mandrill.tracing");

/// Exact single-allocation partition header charge for `align`.
fn alloc_header(align: usize) -> Result<usize, MemoryError> {
    let layout = Layout::from_size_align(1, align.max(align_of::<usize>()))
        .map_err(|_| MemoryError::InvalidLayout)?;
    Ok(RegionAllocator::fresh_partition_capacity(layout)?.get())
}

/// Exact fresh-partition bytes for a single allocation of `layout`.
fn layout_partition_bytes(layout: Layout) -> Result<usize, MemoryError> {
    Ok(RegionAllocator::fresh_partition_capacity(layout)?.get())
}

/// Exact fresh-partition bytes for a `FramePool` holding `count` items of `layout`.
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

/// Exact fresh-partition bytes for `PreparedPanicPool::prepare(config)`.
fn panic_pool_partition_bytes(config: PreparedPanicConfig) -> Result<usize, MemoryError> {
    let payload = PreparedPanicPool::demand(config)?.region_payload.get();
    // 1 registry SlotPool + 1 FixedVector + 2 allocations per slot (slot record + message bytes).
    let allocs = config
        .slots
        .checked_mul(2)
        .and_then(|n| n.checked_add(2))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let overhead = alloc_header(align_of::<usize>())?
        .checked_mul(allocs)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    payload
        .checked_add(overhead)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact fresh-partition bytes for `PreparedCleanupPool<QueueError>` + its frame pool.
fn cleanup_pool_partition_bytes(
    accumulators: usize,
    entries_per_accumulator: usize,
) -> Result<usize, MemoryError> {
    let pool_payload =
        PreparedCleanupPool::<QueueError>::storage_bytes(accumulators, entries_per_accumulator)?
            .get();
    let pool_allocs = accumulators
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let pool_overhead = alloc_header(align_of::<usize>())?
        .checked_mul(pool_allocs)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let frame_bytes = frame_pool_partition_bytes(
        accumulators,
        PreparedCleanupPool::<QueueError>::frame_layout(),
    )?;
    pool_payload
        .checked_add(pool_overhead)
        .and_then(|v| v.checked_add(frame_bytes))
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact fresh-partition bytes for `PreparedQueue<MandrillEvent>` + its cleanup & panic pools
/// + the regional error-detail `Buffer`.
pub(crate) fn compute_event_ring_demand(
    cfg: &MandrillBudgetConfig,
) -> Result<(usize, usize, usize, usize), (MandrillStatus, &'static str)> {
    let cap_payloads = usize::try_from(cfg.event_ring_capacity)
        .map_err(|_| (MandrillStatus::InvalidConfig, "event_ring_capacity overflow"))?;
    let producers = usize::try_from(cfg.event_ring_producers)
        .map_err(|_| (MandrillStatus::InvalidConfig, "event_ring_producers overflow"))?;
    let takers = usize::try_from(cfg.event_ring_takers)
        .map_err(|_| (MandrillStatus::InvalidConfig, "event_ring_takers overflow"))?;
    let panic_msg_bytes = usize::try_from(cfg.panic_message_bytes)
        .map_err(|_| (MandrillStatus::InvalidConfig, "panic_message_bytes overflow"))?;
    let err_detail_bytes = usize::try_from(cfg.error_detail_bytes)
        .map_err(|_| (MandrillStatus::InvalidConfig, "error_detail_bytes overflow"))?;

    let logical_cap = NonZeroUsize::new(cap_payloads).ok_or((
        MandrillStatus::InvalidConfig,
        "event_ring_capacity must be >= 1",
    ))?;
    if producers == 0 {
        return Err((
            MandrillStatus::InvalidConfig,
            "event_ring_producers must be >= 1",
        ));
    }
    if takers == 0 {
        return Err((
            MandrillStatus::InvalidConfig,
            "event_ring_takers must be >= 1",
        ));
    }
    if err_detail_bytes == 0 {
        return Err((
            MandrillStatus::InvalidConfig,
            "error_detail_bytes must be >= 1",
        ));
    }

    let queue_cap = PreparedQueueCapacity {
        payloads: cap_payloads,
        producers,
        takers,
    };
    let q_demand = PreparedQueue::<MandrillEvent>::demand(
        QueueCapacity::Bounded(logical_cap),
        queue_cap,
    )
    .map_err(|_| (MandrillStatus::InvalidConfig, "event ring queue demand invalid"))?;

    let operations = producers
        .checked_add(takers)
        .ok_or((MandrillStatus::InvalidConfig, "event ring operations overflow"))?;
    let peak_panic_slots = q_demand
        .shutdown_panic_slots
        .checked_add(
            producers
                .checked_mul(q_demand.offer_panic_slots)
                .ok_or((MandrillStatus::InvalidConfig, "offer panic slots overflow"))?,
        )
        .and_then(|v| {
            takers
                .checked_mul(q_demand.take_panic_slots)
                .and_then(|t| v.checked_add(t))
        })
        .ok_or((MandrillStatus::InvalidConfig, "event ring panic slots overflow"))?;
    let peak_cleanup_buffers = q_demand
        .shutdown_cleanup_buffers
        .checked_add(operations)
        .ok_or((MandrillStatus::InvalidConfig, "event ring cleanup buffers overflow"))?;
    let entries_per_cleanup = q_demand
        .offer_panic_slots
        .max(q_demand.take_panic_slots)
        .max(q_demand.shutdown_panic_slots)
        .max(1);

    let panic_cfg = PreparedPanicConfig {
        slots: peak_panic_slots,
        bytes_per_message: Bytes::new(panic_msg_bytes),
        overflow: PanicMessageOverflow::Utf8Prefix,
    };
    let panic_bytes = panic_pool_partition_bytes(panic_cfg)
        .map_err(|_| (MandrillStatus::InvalidConfig, "panic pool demand overflow"))?;
    let cleanup_bytes = cleanup_pool_partition_bytes(peak_cleanup_buffers, entries_per_cleanup)
        .map_err(|_| (MandrillStatus::InvalidConfig, "cleanup pool demand overflow"))?;

    // Exact per-allocation header count inside `PreparedQueue::prepare`:
    // scratch SlotPool (1) + (operations+1)*4 FixedVectors + payloads SlotPool (1)
    // + offers SlotPool (1) + producers Events + takers SlotPool (1) + takers Events
    // + buffer FixedRing (1) + offers/takers PreparedWaiting (2 * 2 allocs) + root SlotPool (1).
    let scratch_count = operations
        .checked_add(1)
        .ok_or((MandrillStatus::InvalidConfig, "scratch count overflow"))?;
    let queue_allocs = scratch_count
        .checked_mul(4)
        .and_then(|v| v.checked_add(operations.checked_mul(2)?))
        .and_then(|v| v.checked_add(10))
        .ok_or((MandrillStatus::InvalidConfig, "queue alloc count overflow"))?;
    let queue_overhead = alloc_header(align_of::<MandrillEvent>().max(align_of::<usize>()))
        .and_then(|h| h.checked_mul(queue_allocs).ok_or(MemoryError::ArithmeticOverflow))
        .map_err(|_| (MandrillStatus::InvalidConfig, "queue overhead overflow"))?;

    let err_buf_layout = Layout::array::<u8>(err_detail_bytes)
        .map_err(|_| (MandrillStatus::InvalidConfig, "error_detail_bytes layout invalid"))?;
    let err_buf_bytes = layout_partition_bytes(err_buf_layout)
        .map_err(|_| (MandrillStatus::InvalidConfig, "error_detail_bytes demand overflow"))?;

    let total = q_demand
        .region_bytes
        .get()
        .checked_add(queue_overhead)
        .and_then(|v| v.checked_add(panic_bytes))
        .and_then(|v| v.checked_add(cleanup_bytes))
        .and_then(|v| v.checked_add(err_buf_bytes))
        .ok_or((MandrillStatus::InvalidConfig, "event ring total demand overflow"))?;

    Ok((total, peak_panic_slots, peak_cleanup_buffers, entries_per_cleanup))
}

/// Exact fresh-partition bytes for `REGION_TOKIO` (regional `Runtime`, two `ProviderAdmission`s,
/// and `PreparedTokioClock` timer frames).
fn compute_tokio_demand(cfg: &MandrillBudgetConfig) -> Result<usize, (MandrillStatus, &'static str)> {
    if cfg.tokio_workers < 2 {
        return Err((
            MandrillStatus::InvalidConfig,
            "tokio_workers must be >= 2 (effect_tokio requirement)",
        ));
    }
    if cfg.tokio_task_admission == 0 {
        return Err((
            MandrillStatus::InvalidConfig,
            "tokio_task_admission must be >= 1",
        ));
    }
    if cfg.tokio_blocking_admission == 0 {
        return Err((
            MandrillStatus::InvalidConfig,
            "tokio_blocking_admission must be >= 1",
        ));
    }
    let timers = NonZeroUsize::new(
        usize::try_from(cfg.tokio_timers)
            .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_timers overflow"))?,
    )
    .ok_or((MandrillStatus::InvalidConfig, "tokio_timers must be >= 1"))?;

    let runtime_frame_bytes = frame_pool_partition_bytes(1, Layout::new::<TokioRuntime>())
        .map_err(|_| (MandrillStatus::InvalidConfig, "tokio runtime frame demand overflow"))?;
    let single_admission_bytes = ProviderAdmission::storage_bytes(1)
        .map_err(|_| (MandrillStatus::InvalidConfig, "tokio admission demand overflow"))?
        .get()
        .checked_add(
            alloc_header(align_of::<usize>())
                .and_then(|h| h.checked_mul(4).ok_or(MemoryError::ArithmeticOverflow))
                .map_err(|_| (MandrillStatus::InvalidConfig, "tokio admission overhead overflow"))?,
        )
        .ok_or((MandrillStatus::InvalidConfig, "tokio admission bytes overflow"))?;
    let admission_frame_bytes = single_admission_bytes
        .checked_mul(2)
        .ok_or((MandrillStatus::InvalidConfig, "tokio admissions total overflow"))?;
    let clock_payload = PreparedTokioClock::storage_bytes(timers)
        .map_err(|_| (MandrillStatus::InvalidConfig, "tokio clock storage demand overflow"))?
        .get();
    let clock_allocs = timers
        .get()
        .checked_add(1)
        .ok_or((MandrillStatus::InvalidConfig, "tokio clock alloc count overflow"))?;
    let clock_overhead = alloc_header(align_of::<usize>())
        .and_then(|h| h.checked_mul(clock_allocs).ok_or(MemoryError::ArithmeticOverflow))
        .map_err(|_| (MandrillStatus::InvalidConfig, "tokio clock overhead overflow"))?;

    runtime_frame_bytes
        .checked_add(admission_frame_bytes)
        .and_then(|v| v.checked_add(clock_payload))
        .and_then(|v| v.checked_add(clock_overhead))
        .ok_or((MandrillStatus::InvalidConfig, "tokio demand total overflow"))
}

/// Exact fresh-partition bytes for `REGION_RAYON` (`0` when `rayon_workers == 0`).
fn compute_rayon_demand(cfg: &MandrillBudgetConfig) -> Result<usize, (MandrillStatus, &'static str)> {
    if cfg.rayon_workers == 0 {
        if cfg.rayon_admission != 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "rayon_admission must be 0 when rayon_workers == 0",
            ));
        }
        return Ok(0);
    }
    if cfg.rayon_admission == 0 {
        return Err((
            MandrillStatus::InvalidConfig,
            "rayon_admission must be >= 1 when rayon_workers >= 1",
        ));
    }
    let pool_frame_bytes = frame_pool_partition_bytes(1, Layout::new::<rayon::ThreadPool>())
        .map_err(|_| (MandrillStatus::InvalidConfig, "rayon pool frame demand overflow"))?;
    let admission_frame_bytes = ProviderAdmission::storage_bytes(1)
        .map_err(|_| (MandrillStatus::InvalidConfig, "rayon admission demand overflow"))?
        .get()
        .checked_add(
            alloc_header(align_of::<usize>())
                .and_then(|h| h.checked_mul(4).ok_or(MemoryError::ArithmeticOverflow))
                .map_err(|_| (MandrillStatus::InvalidConfig, "rayon admission overhead overflow"))?,
        )
        .ok_or((MandrillStatus::InvalidConfig, "rayon admission bytes overflow"))?;
    pool_frame_bytes
        .checked_add(admission_frame_bytes)
        .ok_or((MandrillStatus::InvalidConfig, "rayon demand total overflow"))
}

/// Query the host OS virtual-memory page alignment without allocating (matching
/// `effect::memory::ProgramAllocator::activate_process_root`), floored at
/// `AWS_LC_REQUIRED_ALIGNMENT`.
#[cfg(unix)]
fn process_root_alignment() -> Result<usize, (MandrillStatus, &'static str)> {
    unsafe extern "C" {
        fn getpagesize() -> std::ffi::c_int;
    }
    // SAFETY: `getpagesize` is an allocation-free, thread-safe POSIX query taking no arguments.
    let page = unsafe { getpagesize() };
    let page_bytes = usize::try_from(page)
        .ok()
        .filter(|value| value.is_power_of_two())
        .ok_or((MandrillStatus::InvalidConfig, "invalid host OS page alignment"))?;
    Ok(page_bytes.max(AWS_LC_REQUIRED_ALIGNMENT))
}

/// Fallback process-root alignment on non-Unix targets without `getpagesize`.
#[cfg(not(unix))]
fn process_root_alignment() -> Result<usize, (MandrillStatus, &'static str)> {
    Ok(align_of::<usize>().max(AWS_LC_REQUIRED_ALIGNMENT))
}

/// Exact minimum bytes for `REGION_PROCESS` matching `ProgramAllocator::activate_process_root_aligned`:
/// static adapter + bootstrap + OS-page-aligned `MemoryPlan` control block + 1-byte usable slot.
fn compute_min_process_bytes() -> Result<usize, (MandrillStatus, &'static str)> {
    let align = process_root_alignment()?;
    let static_bytes = core::mem::size_of::<ProgramAllocator>()
        .checked_add(BOOTSTRAP_BYTES)
        .ok_or((MandrillStatus::InvalidConfig, "process static bytes overflow"))?;
    let dummy_partitions = [Partition {
        id: REGION_PROCESS,
        capacity: Bytes::new(0),
    }];
    let probe = MemoryPlan::new(Bytes::new(0), &dummy_partitions)
        .and_then(|p| p.alignment(align))
        .map_err(|_| (MandrillStatus::InvalidConfig, "process plan probe failed"))?;
    let ctrl = probe
        .control_layout_in::<System>()
        .map_err(|_| (MandrillStatus::InvalidConfig, "process control layout failed"))?;
    let rem = ctrl.size() % align;
    let aligned_ctrl = if rem == 0 {
        ctrl.size()
    } else {
        ctrl.size()
            .checked_add(align - rem)
            .ok_or((MandrillStatus::InvalidConfig, "process control align overflow"))?
    };
    let min_usable = layout_partition_bytes(Layout::new::<u8>())
        .map_err(|_| (MandrillStatus::InvalidConfig, "process usable layout failed"))?;
    static_bytes
        .checked_add(aligned_ctrl)
        .and_then(|v| v.checked_add(min_usable))
        .ok_or((MandrillStatus::InvalidConfig, "process min bytes overflow"))
}

/// Build the ordered slice of active runtime partitions from `cfg` (excluding `REGION_PROCESS`,
/// which lives in its dedicated process-lifetime `Memory<'static>` backing `GLOBAL`).
pub(crate) fn collect_runtime_partitions(
    cfg: &MandrillBudgetConfig,
    root_control_bytes: usize,
) -> Result<(Vec<Partition>, usize), (MandrillStatus, &'static str)> {
    let mut parts = Vec::with_capacity(11);
    let ring_cap = usize::try_from(cfg.event_ring_bytes)
        .map_err(|_| (MandrillStatus::InvalidConfig, "event_ring_bytes overflow"))?
        .checked_add(root_control_bytes)
        .ok_or((MandrillStatus::InvalidConfig, "event_ring + control overflow"))?;
    parts.push(Partition {
        id: REGION_EVENT_RING,
        capacity: Bytes::new(ring_cap),
    });

    let tokio_cap = usize::try_from(cfg.tokio_bytes)
        .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_bytes overflow"))?;
    parts.push(Partition {
        id: REGION_TOKIO,
        capacity: Bytes::new(tokio_cap),
    });

    let optional: [(RegionId, u64); 9] = [
        (REGION_RAYON, cfg.rayon_bytes),
        (REGION_SERVER, cfg.server_bytes),
        (REGION_HTML, cfg.html_bytes),
        (REGION_CMS, cfg.cms_bytes),
        (REGION_SQL, cfg.sql_bytes),
        (REGION_IDENTITY, cfg.identity_bytes),
        (REGION_WEB, cfg.web_bytes),
        (REGION_OTEL, cfg.otel_bytes),
        (REGION_TRACING, cfg.tracing_bytes),
    ];

    for (id, raw_bytes) in optional {
        if raw_bytes > 0 {
            let cap = usize::try_from(raw_bytes)
                .map_err(|_| (MandrillStatus::InvalidConfig, "partition bytes overflow"))?;
            parts.push(Partition {
                id,
                capacity: Bytes::new(cap),
            });
        }
    }

    let mut total: usize = 0;
    for part in &parts {
        total = total
            .checked_add(part.capacity.get())
            .ok_or((MandrillStatus::InvalidConfig, "root total bytes overflow"))?;
    }
    Ok((parts, total))
}

/// Exact root-control metadata bytes for `partition_count` partitions at `alignment`.
fn root_control_overhead(
    partition_count: usize,
    alignment: usize,
) -> Result<usize, (MandrillStatus, &'static str)> {
    let mut dummy = Vec::with_capacity(partition_count);
    for idx in 0..partition_count {
        let id = u32::try_from(idx)
            .map_err(|_| (MandrillStatus::InvalidConfig, "partition count overflow"))?;
        dummy.push(Partition {
            id: RegionId(id),
            capacity: Bytes::new(0),
        });
    }
    let probe = MemoryPlan::new(Bytes::new(0), &dummy)
        .and_then(|p| p.alignment(alignment))
        .map_err(|_| (MandrillStatus::InvalidConfig, "root plan probe failed"))?;
    let ctrl = probe
        .control_layout_in::<System>()
        .map_err(|_| (MandrillStatus::InvalidConfig, "root control layout failed"))?;
    // Account for alignment padding between control block and first partition span.
    ctrl.size()
        .checked_add(alignment)
        .ok_or((MandrillStatus::InvalidConfig, "root control overhead overflow"))
}

/// Compute exact mathematical minimum budgets for `cfg` without allocating any runtime.
pub(crate) fn compute_foundation_demand(
    cfg: &MandrillBudgetConfig,
) -> Result<MandrillDemandReport, (MandrillStatus, &'static str)> {
    if cfg.diagnostic_capacity == 0 {
        return Err((
            MandrillStatus::InvalidConfig,
            "diagnostic_capacity must be >= 1",
        ));
    }
    let min_process = compute_min_process_bytes()?;
    let (min_event_ring, _, _, _) = compute_event_ring_demand(cfg)?;
    let min_tokio = compute_tokio_demand(cfg)?;
    let min_rayon = compute_rayon_demand(cfg)?;
    let alignment = align_of::<MandrillEvent>()
        .max(align_of::<TokioRuntime>())
        .max(align_of::<rayon::ThreadPool>())
        .max(align_of::<usize>());

    let active_optional = usize::from(cfg.rayon_workers > 0)
        + usize::from(cfg.server_bytes > 0)
        + usize::from(cfg.html_bytes > 0)
        + usize::from(cfg.cms_bytes > 0)
        + usize::from(cfg.sql_bytes > 0)
        + usize::from(cfg.identity_bytes > 0)
        + usize::from(cfg.web_bytes > 0)
        + usize::from(cfg.otel_bytes > 0)
        + usize::from(cfg.tracing_bytes > 0);
    let partition_count = 2usize
        .checked_add(active_optional)
        .ok_or((MandrillStatus::InvalidConfig, "partition count overflow"))?;
    let ctrl_overhead = root_control_overhead(partition_count, alignment)?;

    let optional_sum = cfg
        .server_bytes
        .checked_add(cfg.html_bytes)
        .and_then(|v| v.checked_add(cfg.cms_bytes))
        .and_then(|v| v.checked_add(cfg.sql_bytes))
        .and_then(|v| v.checked_add(cfg.identity_bytes))
        .and_then(|v| v.checked_add(cfg.web_bytes))
        .and_then(|v| v.checked_add(cfg.otel_bytes))
        .and_then(|v| v.checked_add(cfg.tracing_bytes))
        .ok_or((MandrillStatus::InvalidConfig, "optional partition sum overflow"))?;

    let min_ring_u64 = u64::try_from(min_event_ring)
        .map_err(|_| (MandrillStatus::InvalidConfig, "min_event_ring u64 overflow"))?;
    let min_tokio_u64 = u64::try_from(min_tokio)
        .map_err(|_| (MandrillStatus::InvalidConfig, "min_tokio u64 overflow"))?;
    let min_rayon_u64 = u64::try_from(min_rayon)
        .map_err(|_| (MandrillStatus::InvalidConfig, "min_rayon u64 overflow"))?;
    let ctrl_u64 = u64::try_from(ctrl_overhead)
        .map_err(|_| (MandrillStatus::InvalidConfig, "ctrl_overhead u64 overflow"))?;
    let min_total_root = min_ring_u64
        .checked_add(ctrl_u64)
        .and_then(|v| v.checked_add(min_tokio_u64))
        .and_then(|v| v.checked_add(min_rayon_u64))
        .and_then(|v| v.checked_add(optional_sum))
        .ok_or((MandrillStatus::InvalidConfig, "min_total_root overflow"))?;

    Ok(MandrillDemandReport {
        min_process_bytes: u64::try_from(min_process)
            .map_err(|_| (MandrillStatus::InvalidConfig, "min_process u64 overflow"))?,
        min_event_ring_bytes: min_ring_u64,
        min_tokio_bytes: min_tokio_u64,
        min_rayon_bytes: min_rayon_u64,
        min_total_root_bytes: min_total_root,
        required_alignment: u64::try_from(alignment)
            .map_err(|_| (MandrillStatus::InvalidConfig, "alignment u64 overflow"))?,
    })
}

/// Activate the process-wide `ProgramAllocator` (once per process) on a dedicated sealed
/// `Memory<'static>` sized strictly by `process_bytes`, and install the pinned AWS-LC native
/// allocator callback when supported on this target.
pub(crate) fn ensure_process_allocator_activated(
    process_bytes: u64,
    min_process_bytes: u64,
) -> Result<(), (MandrillStatus, &'static str)> {
    if process_bytes < min_process_bytes {
        return Err((
            MandrillStatus::MemoryUnderbudget,
            "process_bytes is below minimum process region demand",
        ));
    }
    if ACTIVATED_PROCESS_MEMORY.get().is_some() {
        return Ok(());
    }
    let total = usize::try_from(process_bytes)
        .map_err(|_| (MandrillStatus::InvalidConfig, "process_bytes overflow"))?;
    let align = process_root_alignment()?;
    match GLOBAL.activate_process_root_aligned(Bytes::new(total), align) {
        Ok(sealed) => {
            let _ = ACTIVATED_PROCESS_MEMORY.set(sealed);
        }
        Err(ProgramAllocatorError::AlreadyActivated) => {
            // Another thread raced activation cleanly.
        }
        Err(ProgramAllocatorError::Memory(
            MemoryError::BudgetExceeded { .. } | MemoryError::BackingExceedsBudget { .. },
        )) => {
            return Err((
                MandrillStatus::MemoryUnderbudget,
                "process_bytes exceeded during process root activation",
            ));
        }
        Err(ProgramAllocatorError::Memory(_)) => {
            return Err((
                MandrillStatus::InternalDefect,
                "ProgramAllocator activation refused process root",
            ));
        }
    }

    // Install pinned AWS-LC native allocator callback once when supported on this target.
    if INSTALLED_AWS_LC.get().is_none() {
        // SAFETY: `GLOBAL` is activated with `AWS_LC_REQUIRED_ALIGNMENT` prior to AWS-LC use.
        match unsafe { install_aws_lc_allocator(&GLOBAL) } {
            Ok(cap) => {
                let _ = INSTALLED_AWS_LC.set(cap);
            }
            Err(AwsLcInstallError::UnsupportedTarget | AwsLcInstallError::AlreadyAttempted) => {}
            Err(
                AwsLcInstallError::NotActivated
                | AwsLcInstallError::InsufficientAlignment { .. }
                | AwsLcInstallError::NativeRefused,
            ) => {
                return Err((
                    MandrillStatus::InternalDefect,
                    "failed to install AWS-LC native allocator on ProgramAllocator",
                ));
            }
        }
    }

    Ok(())
}

/// Validate `cfg` against exact mathematical demand and prepare ONE contiguous pure-Rust
/// `PreparedMemory<'static>` with physically disjoint partitions (zero silent clamps).
pub(crate) fn prepare_runtime_memory(
    cfg: &MandrillBudgetConfig,
) -> Result<(PreparedMemory<'static>, Vec<RegionId>), (MandrillStatus, &'static str)> {
    let demand = compute_foundation_demand(cfg)?;
    if cfg.event_ring_bytes < demand.min_event_ring_bytes {
        return Err((
            MandrillStatus::MemoryUnderbudget,
            "event_ring_bytes is below exact event-ring demand",
        ));
    }
    if cfg.tokio_bytes < demand.min_tokio_bytes {
        return Err((
            MandrillStatus::MemoryUnderbudget,
            "tokio_bytes is below exact tokio partition demand",
        ));
    }
    if cfg.rayon_workers > 0 && cfg.rayon_bytes < demand.min_rayon_bytes {
        return Err((
            MandrillStatus::MemoryUnderbudget,
            "rayon_bytes is below exact rayon partition demand",
        ));
    }

    ensure_process_allocator_activated(cfg.process_bytes, demand.min_process_bytes)?;

    let alignment = usize::try_from(demand.required_alignment)
        .map_err(|_| (MandrillStatus::InvalidConfig, "alignment overflow"))?;
    let active_optional = usize::from(cfg.rayon_bytes > 0)
        + usize::from(cfg.server_bytes > 0)
        + usize::from(cfg.html_bytes > 0)
        + usize::from(cfg.cms_bytes > 0)
        + usize::from(cfg.sql_bytes > 0)
        + usize::from(cfg.identity_bytes > 0)
        + usize::from(cfg.web_bytes > 0)
        + usize::from(cfg.otel_bytes > 0)
        + usize::from(cfg.tracing_bytes > 0);
    let partition_count = 2usize
        .checked_add(active_optional)
        .ok_or((MandrillStatus::InvalidConfig, "partition count overflow"))?;
    let ctrl_overhead = root_control_overhead(partition_count, alignment)?;
    let (partitions, total_bytes) = collect_runtime_partitions(cfg, ctrl_overhead)?;
    let region_ids: Vec<RegionId> = partitions.iter().map(|p| p.id).collect();

    let prepared = MemoryPlan::new(Bytes::new(total_bytes), &partitions)
        .and_then(|plan| {
            plan.policy(MemoryPolicy::BoundedAllocation)
                .alignment(alignment)
        })
        .and_then(|plan| plan.metadata(REGION_EVENT_RING))
        .and_then(MemoryPlan::prepare)
        .map_err(|err| match err {
            MemoryError::BudgetExceeded { .. } => (
                MandrillStatus::MemoryUnderbudget,
                "root PreparedMemory budget exceeded",
            ),
            MemoryError::ArithmeticOverflow
            | MemoryError::OwnerLimit
            | MemoryError::NoSlot
            | MemoryError::CollectionReservationFailed
            | MemoryError::Busy
            | MemoryError::InvalidUtf8Boundary
            | MemoryError::InvalidRange
            | MemoryError::MissingRuntimeStorage
            | MemoryError::UnsupportedRunContract
            | MemoryError::ConstructionAlreadyBound
            | MemoryError::ConstructionUnbound
            | MemoryError::ConstructionDuplicateKey(_)
            | MemoryError::ConstructionMissingKey(_)
            | MemoryError::ConstructionTypeMismatch(_)
            | MemoryError::ConstructionAlreadyClaimed(_)
            | MemoryError::ControlPoolAlias
            | MemoryError::ValueTooLarge { .. }
            | MemoryError::CapacityExceeded { .. }
            | MemoryError::InvalidLayout
            | MemoryError::DuplicateRegion(_)
            | MemoryError::UnknownRegion(_)
            | MemoryError::BackingAllocationFailed
            | MemoryError::BackingExceedsBudget { .. }
            | MemoryError::UnsupportedAlignment { .. }
            | MemoryError::Sealed
            | MemoryError::NotSealed
            | MemoryError::PreparedOnly
            | MemoryError::Closed
            | MemoryError::Exhausted { .. } => (
                MandrillStatus::InternalDefect,
                "root PreparedMemory preparation failed",
            ),
        })?;

    Ok((prepared, region_ids))
}

/// Snapshot process-wide `ProgramAllocator` live payload bytes and AWS-LC native allocation calls.
#[must_use]
pub(crate) fn program_allocator_counters() -> (u64, u64) {
    let usage = GLOBAL.usage();
    let live = u64::try_from(usage.live_payload.get()).unwrap_or(u64::MAX);
    let aws_lc = INSTALLED_AWS_LC
        .get()
        .map_or(0, |cap| u64::try_from(cap.native_allocation_calls()).unwrap_or(u64::MAX));
    (live, aws_lc)
}

/// Prepare a regional UTF-8 error-detail buffer inside `REGION_EVENT_RING`.
pub(crate) fn prepare_error_buffer(
    memory: &PreparedMemory<'static>,
    bytes: usize,
) -> Result<Buffer<'static>, MemoryError> {
    memory.buffer(REGION_EVENT_RING, Bytes::new(bytes))
}

/// Allocate a bounded regional `Buffer<'static>` from the activated process-root `Memory`
/// (`process_bytes` partition inside `ProgramAllocator`).
pub(crate) fn allocate_process_buffer(capacity_bytes: usize) -> Result<Buffer<'static>, MemoryError> {
    let mem = ACTIVATED_PROCESS_MEMORY
        .get()
        .ok_or(MemoryError::MissingRuntimeStorage)?;
    mem.buffer(RegionId::named("program.process"), Bytes::new(capacity_bytes))
}

/// Helper to prepare a `SlotPool` of `PreparedCleanupPool` + `PreparedPanicPool` cleanly in `REGION_EVENT_RING`.
pub(crate) fn prepare_ring_diagnostics(
    memory: &PreparedMemory<'static>,
    peak_panic_slots: usize,
    panic_message_bytes: usize,
    peak_cleanup_buffers: usize,
    entries_per_cleanup: usize,
) -> Result<(PreparedPanicPool, PreparedCleanupConfig<QueueError>), MemoryError> {
    let panics = PreparedPanicPool::prepare(
        memory,
        REGION_EVENT_RING,
        PreparedPanicConfig {
            slots: peak_panic_slots,
            bytes_per_message: Bytes::new(panic_message_bytes),
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
    )?;
    let cleanup_pool = PreparedCleanupPool::<QueueError>::prepare(
        memory,
        REGION_EVENT_RING,
        peak_cleanup_buffers,
        entries_per_cleanup,
    )?;
    let cleanup_frames = memory.frames(
        REGION_EVENT_RING,
        peak_cleanup_buffers,
        PreparedCleanupPool::<QueueError>::frame_layout(),
    )?;
    let cleanup = PreparedCleanupConfig::new(cleanup_pool, cleanup_frames);
    Ok((panics, cleanup))
}

/// Verify that `SlotPool::storage_bytes` stays reachable for callers computing auxiliary slot budgets.
#[allow(dead_code)]
pub(crate) fn slot_pool_exact_bytes<T>(slots: usize) -> Result<Bytes, MemoryError> {
    SlotPool::<T>::storage_bytes(slots)
}
