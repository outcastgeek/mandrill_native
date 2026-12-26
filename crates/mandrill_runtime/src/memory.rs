//! Root `ProgramAllocator` activation, AWS-LC + zstd allocator routing, and
//! mathematical foundation demand backed strictly by `effect_server::partition_demand`.

use crate::abi::{MandrillBudgetConfig, MandrillDemandReport, MandrillEvent, MandrillStatus};
use crate::event_ring::InFlightOp;
use crate::ffi::{BridgeResult, map_memory_status};
use effect::memory::{
    Allocation, Bytes, Memory, MemoryError, MemoryPlan, MemoryPolicy, Partition, PreparedMemory,
    ProgramAllocator, ProgramAllocatorError, ProgramAllocatorUsage, RegionAllocator, RegionId,
    StaticBootstrap,
};
use effect::{
    Cache, PanicMessageOverflow, PreparedPanicConfig, PreparedQueue, PreparedQueueCapacity,
    QueueCapacity, QueueError,
};
use effect_otel::Otel;
use effect_server::partition_demand::{
    PartitionDemand, fixed_index_demand, frame_pool_demand, layout_envelope,
    prepared_cleanup_pool_demand, prepared_panic_pool_demand, prepared_queue_demand,
    provider_admission_demand, run_frames_demand,
};
use effect_sql::native_allocator::{
    AWS_LC_REQUIRED_ALIGNMENT, AwsLcAllocator, AwsLcInstallError, install_aws_lc_allocator,
};
use effect_tokio::{PreparedTokioClock, TokioClock};
use std::alloc::{Layout, System};
use std::mem::size_of;
use std::num::NonZeroUsize;
use std::sync::OnceLock;
// Pin workspace `zstd` (`with-rust-allocator`) so zstd flows through `GLOBAL`.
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
pub const REGION_EVENT_RING: RegionId = RegionId::named("mandrill.event_ring");
pub const REGION_TOKIO: RegionId = RegionId::named("mandrill.tokio");
pub const REGION_RAYON: RegionId = RegionId::named("mandrill.rayon");
pub const REGION_SERVER: RegionId = RegionId::named("mandrill.server");
pub const REGION_HTML: RegionId = RegionId::named("mandrill.html");
pub const REGION_CMS: RegionId = RegionId::named("mandrill.cms");
pub const REGION_SQL: RegionId = RegionId::named("mandrill.sql");
pub const REGION_IDENTITY: RegionId = RegionId::named("mandrill.identity");
pub const REGION_WEB: RegionId = RegionId::named("mandrill.web");
pub const REGION_OTEL: RegionId = RegionId::named("mandrill.otel");
pub const REGION_TRACING: RegionId = RegionId::named("mandrill.tracing");

/// Standard 64-byte cache-line alignment baseline (or higher if AWS-LC requires it).
pub(crate) const BASE_ALIGNMENT: usize = if AWS_LC_REQUIRED_ALIGNMENT > 64 {
    AWS_LC_REQUIRED_ALIGNMENT
} else {
    64
};

/// Drain observer slots per provider admission bank (`stop()` + runtime shutdown).
pub(crate) const PROVIDER_DRAIN_OBSERVERS: usize = 2;

/// Retained cleanup failure entries per `EventRing` cleanup accumulator.
pub(crate) const EVENT_RING_CLEANUP_ENTRIES: usize = 4;

/// Cancellation listeners per detached cancellation slot in `MandrillRuntimeEnv`'s `RunFrames`.
pub(crate) const RUN_FRAMES_CANCELLATION_LISTENERS: usize = 4;

/// Number of linked child cancellation parent groups provisioned in `REGION_TOKIO`'s `RunFrames`.
#[must_use]
pub(crate) const fn run_frames_child_groups(task_adm: usize) -> usize {
    if task_adm == 0 {
        1
    } else if task_adm > 16 {
        16
    } else {
        task_adm
    }
}

/// Work-frame multiplier per admitted concurrent `Effect` run (`evaluate_frames` + `dispatch_stored`).
pub(crate) const RUN_FRAMES_WORK_MULTIPLIER: usize = 3;

/// Compute regional `RunFrames` work-frame count for `task_adm` admitted runs.
pub(crate) fn run_frames_work_count(task_adm: usize) -> BridgeResult<usize> {
    task_adm
        .checked_mul(RUN_FRAMES_WORK_MULTIPLIER)
        .ok_or((MandrillStatus::InvalidConfig, "tokio work frames overflow"))
}

/// Minimum envelope for `MandrillRuntimeEnv`'s regional `RunFrames` work/cleanup frames,
/// computed strictly from the real `crates/effect*` async frame layouts.
pub(crate) fn run_frames_work_layout() -> Result<Layout, MemoryError> {
    let base_async = Layout::from_size_align(1536, 64).map_err(|_| MemoryError::InvalidLayout)?;
    layout_envelope(&[
        TokioClock::sleep_frame_layout(),
        Cache::<u64, u64, MemoryError>::work_frame_layout()?,
        Otel::span_hook_frame_layout(),
        base_async,
    ])
}

/// Round `bytes` up to a multiple of power-of-two `align`.
pub(crate) fn align_up_usize(bytes: usize, align: usize) -> Result<usize, MemoryError> {
    if !align.is_power_of_two() {
        return Err(MemoryError::InvalidLayout);
    }
    bytes
        .checked_add(align - 1)
        .map(|v| v & !(align - 1))
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact `PreparedQueue` logical/physical capacities and panic/cleanup counts derived from `cfg`.
pub(crate) struct EventRingShape {
    pub(crate) logical: QueueCapacity,
    pub(crate) capacity: PreparedQueueCapacity,
    pub(crate) panic_config: PreparedPanicConfig,
    pub(crate) cleanup_accumulators: usize,
    pub(crate) inflight_capacity: usize,
    pub(crate) payload_slots: usize,
    pub(crate) error_detail_bytes: usize,
}

impl EventRingShape {
    pub(crate) fn from_config(cfg: &MandrillBudgetConfig) -> BridgeResult<Self> {
        let cap = usize::try_from(cfg.event_ring_capacity)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "event_ring_capacity must be > 0"))?;
        let producers = usize::try_from(cfg.event_ring_producers)
            .map_err(|_| (MandrillStatus::InvalidConfig, "event_ring_producers overflow"))?;
        let takers = usize::try_from(cfg.event_ring_takers)
            .map_err(|_| (MandrillStatus::InvalidConfig, "event_ring_takers overflow"))?;
        let panic_bytes = usize::try_from(cfg.panic_message_bytes)
            .map_err(|_| (MandrillStatus::InvalidConfig, "panic_message_bytes overflow"))?;
        let error_detail_bytes = usize::try_from(cfg.error_detail_bytes)
            .map_err(|_| (MandrillStatus::InvalidConfig, "error_detail_bytes overflow"))?;
        if producers == 0 || takers == 0 || panic_bytes == 0 || error_detail_bytes == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "event_ring producers, takers, panic_message_bytes, and error_detail_bytes must be > 0",
            ));
        }
        let logical = QueueCapacity::Bounded(cap);
        let capacity = PreparedQueueCapacity {
            payloads: cap.get(),
            producers,
            takers,
        };
        let q = PreparedQueue::<MandrillEvent>::demand(logical, capacity)
            .map_err(|e| (map_memory_status(e), "invalid EventRing queue shape"))?;
        let panic_slots = q
            .offer_panic_slots
            .checked_mul(producers)
            .and_then(|a| {
                q.take_panic_slots
                    .checked_mul(takers)
                    .and_then(|b| a.checked_add(b))
            })
            .and_then(|a| a.checked_add(q.shutdown_panic_slots))
            .ok_or((MandrillStatus::InvalidConfig, "EventRing panic slots overflow"))?;
        let cleanup_accumulators = producers
            .checked_add(takers)
            .and_then(|n| n.checked_add(q.shutdown_cleanup_buffers))
            .ok_or((MandrillStatus::InvalidConfig, "EventRing cleanup count overflow"))?;
        Ok(Self {
            logical,
            capacity,
            panic_config: PreparedPanicConfig {
                slots: panic_slots,
                bytes_per_message: Bytes::new(panic_bytes),
                overflow: PanicMessageOverflow::Utf8Prefix,
            },
            cleanup_accumulators,
            inflight_capacity: cap.get(),
            payload_slots: cap.get(),
            error_detail_bytes,
        })
    }
}

/// Validate all non-byte capacity fields in `cfg` without any silent clamping.
pub(crate) fn validate_capacities(cfg: &MandrillBudgetConfig) -> BridgeResult<()> {
    if cfg.tokio_workers < 2 {
        return Err((
            MandrillStatus::InvalidConfig,
            "tokio_workers must be >= 2 for independent Effect child tasks",
        ));
    }
    if cfg.tokio_task_admission == 0
        || cfg.tokio_blocking_admission == 0
        || cfg.tokio_timers == 0
        || cfg.diagnostic_capacity == 0
    {
        return Err((
            MandrillStatus::InvalidConfig,
            "tokio admission, timers, and diagnostic_capacity must be > 0",
        ));
    }
    if (cfg.rayon_workers > 0) != (cfg.rayon_admission > 0) {
        return Err((
            MandrillStatus::InvalidConfig,
            "rayon_workers and rayon_admission must both be 0 or both > 0",
        ));
    }
    let _ = EventRingShape::from_config(cfg)?;
    Ok(())
}

fn compute_event_ring_demand(ring: &EventRingShape) -> BridgeResult<PartitionDemand> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "demand calculation overflow");
    let err_layout = Layout::from_size_align(ring.error_detail_bytes, 1)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid error_detail_bytes"))?;
    prepared_queue_demand::<MandrillEvent>(ring.logical, ring.capacity)
        .map_err(map_mem)?
        .checked_add(prepared_panic_pool_demand(ring.panic_config).map_err(map_mem)?)
        .map_err(map_mem)?
        .checked_add(
            prepared_cleanup_pool_demand::<QueueError>(
                ring.cleanup_accumulators,
                EVENT_RING_CLEANUP_ENTRIES,
            )
            .map_err(map_mem)?,
        )
        .map_err(map_mem)?
        .checked_add(PartitionDemand::for_layout(err_layout).map_err(map_mem)?)
        .map_err(map_mem)?
        .checked_add(fixed_index_demand::<u64, InFlightOp>(ring.inflight_capacity).map_err(map_mem)?)
        .map_err(map_mem)?
        .checked_add(
            fixed_index_demand::<u64, Allocation<'static>>(ring.payload_slots).map_err(map_mem)?,
        )
        .map_err(map_mem)?
        .checked_add(
            PartitionDemand::for_repeated_layout(err_layout, ring.payload_slots)
                .map_err(map_mem)?,
        )
        .map_err(map_mem)
}

fn compute_tokio_demand(cfg: &MandrillBudgetConfig) -> BridgeResult<PartitionDemand> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "demand calculation overflow");
    let timers = usize::try_from(cfg.tokio_timers)
        .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_timers overflow"))?;
    let task_adm = usize::try_from(cfg.tokio_task_admission)
        .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_task_admission overflow"))?;
    let work_layout = run_frames_work_layout().map_err(map_mem)?;
    frame_pool_demand(1, Layout::new::<tokio::runtime::Runtime>())
        .map_err(map_mem)?
        .checked_add(provider_admission_demand(PROVIDER_DRAIN_OBSERVERS).map_err(map_mem)?)
        .map_err(map_mem)?
        .checked_add(provider_admission_demand(PROVIDER_DRAIN_OBSERVERS).map_err(map_mem)?)
        .map_err(map_mem)?
        .checked_add(
            frame_pool_demand(timers, PreparedTokioClock::frame_layout()).map_err(map_mem)?,
        )
        .map_err(map_mem)?
        .checked_add(
            run_frames_demand(
                run_frames_work_count(task_adm)?,
                work_layout,
                task_adm,
                work_layout,
                task_adm,
                RUN_FRAMES_CANCELLATION_LISTENERS,
                task_adm,
                run_frames_child_groups(task_adm),
            )
            .map_err(map_mem)?,
        )
        .map_err(map_mem)
}

/// Compute exact minimum foundation byte budgets using `effect_server::partition_demand`.
pub(crate) fn compute_foundation_demand(
    cfg: &MandrillBudgetConfig,
) -> BridgeResult<MandrillDemandReport> {
    validate_capacities(cfg)?;
    let map_mem = |e: MemoryError| (map_memory_status(e), "demand calculation overflow");
    let ring = EventRingShape::from_config(cfg)?;
    let event_ring_demand = compute_event_ring_demand(&ring)?;
    let tokio_demand = compute_tokio_demand(cfg)?;

    // 3. `REGION_RAYON` exact demand (0 when Rayon is disabled).
    let rayon_demand = if cfg.rayon_workers > 0 {
        frame_pool_demand(1, Layout::new::<rayon::ThreadPool>())
            .map_err(map_mem)?
            .checked_add(provider_admission_demand(PROVIDER_DRAIN_OBSERVERS).map_err(map_mem)?)
            .map_err(map_mem)?
    } else {
        PartitionDemand::ZERO
    };

    let alignment = BASE_ALIGNMENT
        .max(event_ring_demand.alignment)
        .max(tokio_demand.alignment)
        .max(rayon_demand.alignment)
        .next_power_of_two();

    let min_event_ring = align_up_usize(event_ring_demand.bytes.get(), alignment).map_err(map_mem)?;
    let min_tokio = align_up_usize(tokio_demand.bytes.get(), alignment).map_err(map_mem)?;
    let min_rayon = if rayon_demand.bytes.get() == 0 {
        0
    } else {
        align_up_usize(rayon_demand.bytes.get(), alignment).map_err(map_mem)?
    };

    let proc_align = process_root_alignment().map_err(map_mem)?;
    let min_process = min_process_root_bytes(proc_align).map_err(map_mem)?;

    let (active_optional, optional_sum) = optional_partition_summary(cfg, min_rayon > 0)?;
    let root_control = root_control_bytes(2 + active_optional, alignment).map_err(map_mem)?;
    let foundation_total = root_control
        .checked_add(min_event_ring)
        .and_then(|n| n.checked_add(min_tokio))
        .and_then(|n| n.checked_add(min_rayon))
        .ok_or((MandrillStatus::InvalidConfig, "min_total_root_bytes overflow"))?;
    let min_total = u64::try_from(foundation_total)
        .ok()
        .and_then(|n| n.checked_add(optional_sum))
        .ok_or((MandrillStatus::InvalidConfig, "min_total_root_bytes overflow"))?;

    Ok(MandrillDemandReport {
        min_process_bytes: u64::try_from(min_process).unwrap_or(u64::MAX),
        min_event_ring_bytes: u64::try_from(min_event_ring).unwrap_or(u64::MAX),
        min_tokio_bytes: u64::try_from(min_tokio).unwrap_or(u64::MAX),
        min_rayon_bytes: u64::try_from(min_rayon).unwrap_or(u64::MAX),
        min_total_root_bytes: min_total,
        required_alignment: u64::try_from(alignment).unwrap_or(u64::MAX),
    })
}

fn optional_partition_summary(
    cfg: &MandrillBudgetConfig,
    has_rayon: bool,
) -> BridgeResult<(usize, u64)> {
    let specs = [
        cfg.server_bytes,
        cfg.html_bytes,
        cfg.cms_bytes,
        cfg.sql_bytes,
        cfg.identity_bytes,
        cfg.web_bytes,
        cfg.otel_bytes,
        cfg.tracing_bytes,
    ];
    let count = usize::from(has_rayon) + specs.iter().filter(|&&b| b > 0).count();
    let sum = specs
        .iter()
        .try_fold(0u64, |acc, &b| acc.checked_add(b))
        .ok_or((MandrillStatus::InvalidConfig, "optional partition sum overflow"))?;
    Ok((count, sum))
}

/// Host OS virtual-memory page alignment (floored at `AWS_LC_REQUIRED_ALIGNMENT`) matching
/// `ProgramAllocator::activate_process_root_aligned`.
#[cfg(unix)]
fn process_root_alignment() -> Result<usize, MemoryError> {
    unsafe extern "C" {
        fn getpagesize() -> std::ffi::c_int;
    }
    // SAFETY: `getpagesize` is an allocation-free, thread-safe POSIX query.
    let page = unsafe { getpagesize() };
    let page_bytes = usize::try_from(page)
        .ok()
        .filter(|v| v.is_power_of_two())
        .ok_or(MemoryError::InvalidLayout)?;
    Ok(page_bytes.max(AWS_LC_REQUIRED_ALIGNMENT))
}

#[cfg(not(unix))]
fn process_root_alignment() -> Result<usize, MemoryError> {
    Ok(BASE_ALIGNMENT.max(AWS_LC_REQUIRED_ALIGNMENT))
}

/// Minimum `process_bytes` matching `ProgramAllocator::prepare_process_root`.
fn min_process_root_bytes(alignment: usize) -> Result<usize, MemoryError> {
    let single_partition = [Partition {
        id: REGION_PROCESS,
        capacity: Bytes::new(alignment),
    }];
    let probe_plan = MemoryPlan::new(Bytes::new(alignment), &single_partition)?.alignment(alignment)?;
    let proc_control = align_up_usize(probe_plan.control_layout_in::<System>()?.size(), alignment)?;
    let min_payload = RegionAllocator::fresh_partition_capacity(Layout::new::<u8>())?.get();
    let raw = size_of::<ProgramAllocator>()
        .checked_add(BOOTSTRAP_BYTES)
        .and_then(|n| n.checked_add(proc_control))
        .and_then(|n| n.checked_add(min_payload))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    align_up_usize(raw, alignment)
}

/// Exact aligned `MemoryPlan` control-header bytes for `partition_count` partitions.
pub(crate) fn root_control_bytes(
    partition_count: usize,
    alignment: usize,
) -> Result<usize, MemoryError> {
    let mut dummy = [Partition {
        id: RegionId(0),
        capacity: Bytes::new(alignment),
    }; 12];
    if partition_count > dummy.len() {
        return Err(MemoryError::InvalidLayout);
    }
    for (idx, part) in dummy.iter_mut().take(partition_count).enumerate() {
        part.id = RegionId(u32::try_from(idx).map_err(|_| MemoryError::ArithmeticOverflow)?);
    }
    let slice = dummy
        .get(..partition_count)
        .ok_or(MemoryError::InvalidLayout)?;
    let total = alignment
        .checked_mul(partition_count)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let plan = MemoryPlan::new(Bytes::new(total), slice)?.alignment(alignment)?;
    let ctrl = plan.control_layout_in::<System>()?.size();
    align_up_usize(ctrl, alignment)
}

/// Activate process-wide `ProgramAllocator` + AWS-LC allocator routing strictly once.
pub(crate) fn activate_process_root(process_bytes: usize) -> BridgeResult<()> {
    if ACTIVATED_PROCESS_MEMORY.get().is_none() {
        let align = process_root_alignment()
            .map_err(|e| (map_memory_status(e), "invalid OS process root page alignment"))?;
        match GLOBAL.activate_process_root_aligned(Bytes::new(process_bytes), align) {
            Ok(mem) => {
                let _ = ACTIVATED_PROCESS_MEMORY.set(mem);
            }
            Err(ProgramAllocatorError::AlreadyActivated) => {}
            Err(_) => {
                return Err((
                    MandrillStatus::MemoryUnderbudget,
                    "process_bytes insufficient for ProgramAllocator root",
                ));
            }
        }
    }
    if INSTALLED_AWS_LC.get().is_none() {
        // SAFETY: invoked at runtime composition root immediately after activating `GLOBAL`.
        match unsafe { install_aws_lc_allocator(&GLOBAL) } {
            Ok(handle) => {
                let _ = INSTALLED_AWS_LC.set(handle);
            }
            Err(AwsLcInstallError::AlreadyAttempted | AwsLcInstallError::UnsupportedTarget) => {}
            Err(_) => {
                return Err((
                    MandrillStatus::InternalDefect,
                    "failed to install AWS-LC native allocator",
                ));
            }
        }
    }
    Ok(())
}

/// Sample `ProgramAllocator` counters.
#[must_use]
pub(crate) fn program_allocator_usage() -> ProgramAllocatorUsage {
    GLOBAL.usage()
}

/// Sample AWS-LC native allocation calls routed through `GLOBAL`.
#[must_use]
pub(crate) fn aws_lc_allocation_calls() -> u64 {
    INSTALLED_AWS_LC
        .get()
        .map_or(0, |a| u64::try_from(a.native_allocation_calls()).unwrap_or(u64::MAX))
}

/// Build the single root `PreparedMemory<'static>` containing all configured partitions.
pub(crate) fn prepare_runtime_memory(
    cfg: &MandrillBudgetConfig,
    demand: &MandrillDemandReport,
) -> BridgeResult<(PreparedMemory<'static>, Vec<RegionId>)> {
    if cfg.process_bytes < demand.min_process_bytes
        || cfg.event_ring_bytes < demand.min_event_ring_bytes
        || cfg.tokio_bytes < demand.min_tokio_bytes
        || (cfg.rayon_workers > 0 && cfg.rayon_bytes < demand.min_rayon_bytes)
    {
        return Err((
            MandrillStatus::MemoryUnderbudget,
            "configured budget below exact foundation demand",
        ));
    }
    let alignment = usize::try_from(demand.required_alignment)
        .map_err(|_| (MandrillStatus::InvalidConfig, "required_alignment overflow"))?;
    let process_bytes = usize::try_from(cfg.process_bytes)
        .map_err(|_| (MandrillStatus::InvalidConfig, "process_bytes overflow"))?;
    activate_process_root(process_bytes)?;

    let mut partitions: Vec<Partition> = Vec::with_capacity(11);
    let mut regions: Vec<RegionId> = Vec::with_capacity(11);
    let mut push_region = |id: RegionId, raw: u64| -> BridgeResult<()> {
        if raw == 0 {
            return Ok(());
        }
        let cap = usize::try_from(raw)
            .map_err(|_| (MandrillStatus::InvalidConfig, "region byte budget overflow"))?;
        let aligned = align_up_usize(cap, alignment)
            .map_err(|e| (map_memory_status(e), "region capacity alignment overflow"))?;
        partitions.push(Partition {
            id,
            capacity: Bytes::new(aligned),
        });
        regions.push(id);
        Ok(())
    };

    push_region(REGION_EVENT_RING, cfg.event_ring_bytes)?;
    push_region(REGION_TOKIO, cfg.tokio_bytes)?;
    if cfg.rayon_workers > 0 {
        push_region(REGION_RAYON, cfg.rayon_bytes)?;
    }
    push_region(REGION_SERVER, cfg.server_bytes)?;
    push_region(REGION_HTML, cfg.html_bytes)?;
    push_region(REGION_CMS, cfg.cms_bytes)?;
    push_region(REGION_SQL, cfg.sql_bytes)?;
    push_region(REGION_IDENTITY, cfg.identity_bytes)?;
    push_region(REGION_WEB, cfg.web_bytes)?;
    push_region(REGION_OTEL, cfg.otel_bytes)?;
    push_region(REGION_TRACING, cfg.tracing_bytes)?;

    let control = root_control_bytes(partitions.len(), alignment)
        .map_err(|e| (map_memory_status(e), "root control layout overflow"))?;
    let part_sum = partitions
        .iter()
        .try_fold(0usize, |acc, p| acc.checked_add(p.capacity.get()))
        .ok_or((MandrillStatus::InvalidConfig, "partition sum overflow"))?;
    let total = control
        .checked_add(part_sum)
        .and_then(|n| align_up_usize(n, alignment).ok())
        .ok_or((MandrillStatus::InvalidConfig, "root total overflow"))?;

    let plan = MemoryPlan::new(Bytes::new(total), &partitions)
        .and_then(|p| p.policy(MemoryPolicy::BoundedAllocation).alignment(alignment))
        .map_err(|e| (map_memory_status(e), "MemoryPlan construction refused"))?;
    let prepared = plan
        .prepare_in(System)
        .map_err(|e| (map_memory_status(e), "PreparedMemory allocation refused"))?;
    Ok((prepared, regions))
}
