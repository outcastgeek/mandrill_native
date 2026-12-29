//! Root `ProgramAllocator` activation, AWS-LC + zstd allocator routing,
//! validated `RuntimePolicy`, and mathematical foundation demand backed strictly
//! by `effect_server::partition_demand`.

use crate::abi::{
    MANDRILL_REGION_CMS, MANDRILL_REGION_EVENT_RING, MANDRILL_REGION_HTML,
    MANDRILL_REGION_IDENTITY, MANDRILL_REGION_OTEL, MANDRILL_REGION_RAYON,
    MANDRILL_REGION_SERVER, MANDRILL_REGION_SQL, MANDRILL_REGION_TOKIO,
    MANDRILL_REGION_TRACING, MANDRILL_REGION_WEB, MandrillBudgetConfig, MandrillDemandReport,
    MandrillEvent, MandrillMemoryReportFull, MandrillProgramAllocatorUsage, MandrillRegionUsage,
    MandrillRunFramesUsage, MandrillRuntimePolicyConfig, MandrillSlotPoolUsage, MandrillStatus,
};
use crate::event_ring::InFlightOp;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::runtime::{MandrillRuntimeEnv, usize_to_i64_sat};
use effect::memory::{
    Allocation, Bytes, Memory, MemoryError, MemoryPlan, MemoryPolicy, MemoryReport, MemoryUsage,
    Partition, PreparedMemory, ProgramAllocator, ProgramAllocatorError, ProgramAllocatorUsage,
    RegionAllocator, RegionId, RunFramesUsage, SlotPoolUsage, StaticBootstrap, Text,
};
use effect::{
    Cache, Cancellation, DiagnosticOverflow, GaugeValue, LogLevel, MetricKind, MetricValue,
    PanicMessageOverflow, PreparedConsole, PreparedPanicConfig, PreparedQueue,
    PreparedQueueCapacity, QueueCapacity, QueueError,
};
use effect_otel::{Otel, PreparedOtelMetricCapacity, PreparedOwnedProviders};
use effect_rayon::native::ThreadPool as RayonThreadPool;
use effect_server::partition_demand::{
    PartitionDemand, fixed_index_demand, frame_pool_demand, layout_envelope,
    prepared_cancellation_pool_demand, prepared_cleanup_pool_demand, prepared_panic_pool_demand,
    prepared_queue_demand, provider_admission_demand, run_frames_demand, slot_pool_demand,
};
use effect_sql::native_allocator::{
    AWS_LC_REQUIRED_ALIGNMENT, AwsLcAllocator, AwsLcInstallError, install_aws_lc_allocator,
};
use effect_tokio::native::Runtime as TokioRuntime;
use effect_tokio::{PreparedTokioClock, PreparedTokioDeadline, TokioClock};
use effect_tracing::{PreparedFilterLogSinkCapacity, SinkFieldValue};
use std::alloc::{Layout, System};
use std::mem::size_of;
use std::num::NonZeroUsize;
use std::sync::OnceLock;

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

/// Minimum valid OS worker thread stack size when explicitly configured (64 KiB).
const MIN_EXPLICIT_STACK_BYTES: usize = 65_536;

/// Default drain observer slots per provider admission bank (`stop()` + runtime shutdown).
pub(crate) const PROVIDER_DRAIN_OBSERVERS: usize = 2;

/// Default retained cleanup failure entries per `EventRing` cleanup accumulator.
pub(crate) const EVENT_RING_CLEANUP_ENTRIES: usize = 4;

/// Default cancellation listeners per detached cancellation slot in `RunFrames`.
pub(crate) const RUN_FRAMES_CANCELLATION_LISTENERS: usize = 4;

/// Default task abort wait during runtime teardown (milliseconds).
pub(crate) const DEFAULT_TEARDOWN_TASK_ABORT_MS: u32 = 250;

/// Default provider drain wait during runtime teardown (milliseconds).
pub(crate) const DEFAULT_TEARDOWN_DRAIN_TIMEOUT_MS: u32 = 5_000;

/// Work-frame multiplier per admitted concurrent `Effect` run (`evaluate_frames` + `dispatch_stored`).
pub(crate) const RUN_FRAMES_WORK_MULTIPLIER: usize = 3;

/// Per-line UTF-8 capacity for regional `FilterLogSink` log/span ring buffers in `REGION_TRACING`.
pub(crate) const FILTER_SINK_LINE_BYTES: usize = 1024;

/// Maximum per-target filter rules retained in regional `FilterLogSink` rule storage.
pub(crate) const FILTER_SINK_MAX_RULES: usize = 64;

/// Maximum independently retained label series per metric descriptor in `REGION_OTEL`.
pub(crate) const OTEL_METRIC_SERIES_PER_DESCRIPTOR: NonZeroUsize =
    NonZeroUsize::MIN.saturating_add(7);

/// Concurrent staging drafts reserved in `OtelMetricRecorder::new_prepared`.
const OTEL_METRIC_DRAFTS: NonZeroUsize = NonZeroUsize::MIN.saturating_add(3);

/// Maximum labels per metric series in `OtelMetricRecorder::new_prepared`.
const OTEL_METRIC_LABELS_PER_SERIES: NonZeroUsize = NonZeroUsize::MIN.saturating_add(7);

/// Maximum UTF-8 label bytes per metric series in `OtelMetricRecorder::new_prepared`.
const OTEL_METRIC_LABEL_BYTES_PER_SERIES: NonZeroUsize = NonZeroUsize::MIN.saturating_add(255);

/// Single-source regional `PreparedOtelMetricCapacity` shared by demand checks and `otel.rs`.
#[must_use]
pub(crate) const fn otel_metric_capacity() -> PreparedOtelMetricCapacity {
    PreparedOtelMetricCapacity {
        drafts: OTEL_METRIC_DRAFTS,
        labels_per_series: OTEL_METRIC_LABELS_PER_SERIES,
        label_bytes_per_series: OTEL_METRIC_LABEL_BYTES_PER_SERIES,
    }
}

/// Single-source regional `FilterLogSink` capacity derived fail-closed from `diagnostic_capacity`.
pub(crate) fn filter_log_sink_capacity(
    diagnostic_capacity: u32,
) -> BridgeResult<PreparedFilterLogSinkCapacity> {
    let slots = usize::try_from(diagnostic_capacity)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((
            MandrillStatus::InvalidConfig,
            "diagnostic_capacity must be > 0 for FilterLogSink",
        ))?
        .get();
    Ok(PreparedFilterLogSinkCapacity {
        max_logs: slots,
        max_protected_logs: slots,
        max_spans: slots,
        line_bytes: Bytes::new(FILTER_SINK_LINE_BYTES),
        max_rules: FILTER_SINK_MAX_RULES,
    })
}

/// Exact regional demand floors for `REGION_OTEL` and `REGION_TRACING` when enabled.
#[derive(Clone, Copy)]
pub(crate) struct OtelPartitionDemand {
    pub(crate) min_otel_bytes: usize,
    pub(crate) min_tracing_bytes: usize,
    pub(crate) alignment: usize,
}

/// Compute exact `FilterLogSink::partition_demand` + `PreparedOtelMetricCapacity::partition_demand`
/// floors for the configured `REGION_OTEL` / `REGION_TRACING` partitions.
pub(crate) fn compute_otel_demand(cfg: &MandrillBudgetConfig) -> BridgeResult<OtelPartitionDemand> {
    if cfg.otel_bytes == 0 && cfg.tracing_bytes == 0 {
        return Ok(OtelPartitionDemand {
            min_otel_bytes: 0,
            min_tracing_bytes: 0,
            alignment: BASE_ALIGNMENT,
        });
    }
    let map_mem = |e: MemoryError| (map_memory_status(e), "otel/tracing demand calculation failed");
    let sink_demand = filter_log_sink_capacity(cfg.diagnostic_capacity)?
        .partition_demand()
        .map_err(map_mem)?;
    let metric_cap = usize::try_from(cfg.diagnostic_capacity)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((
            MandrillStatus::InvalidConfig,
            "diagnostic_capacity must be > 0 for OtelMetricRecorder",
        ))?;
    let metric_policy = crate::otel::build_otel_metric_policy(metric_cap);
    let metric_demand = otel_metric_capacity()
        .partition_demand(&metric_policy)
        .map_err(map_mem)?;
    let sink_bytes = sink_demand.partition_bytes.get();
    let metric_bytes = metric_demand.partition_bytes.get();
    let (min_otel_bytes, min_tracing_bytes) = if cfg.otel_bytes > 0 && cfg.tracing_bytes > 0 {
        (metric_bytes, sink_bytes)
    } else if cfg.otel_bytes > 0 {
        (
            metric_bytes
                .checked_add(sink_bytes)
                .ok_or((MandrillStatus::InvalidConfig, "otel demand overflow"))?,
            0,
        )
    } else {
        (
            0,
            metric_bytes
                .checked_add(sink_bytes)
                .ok_or((MandrillStatus::InvalidConfig, "tracing demand overflow"))?,
        )
    };
    Ok(OtelPartitionDemand {
        min_otel_bytes,
        min_tracing_bytes,
        alignment: BASE_ALIGNMENT.max(metric_demand.alignment),
    })
}

/// Validated extended runtime policy parsed fail-closed from [`MandrillRuntimePolicyConfig`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct RuntimePolicy {
    pub(crate) memory_policy: MemoryPolicy,
    pub(crate) custom_alignment: Option<usize>,
    pub(crate) provider_drain_observers: usize,
    pub(crate) event_ring_cleanup_entries: usize,
    pub(crate) run_frames_cancellation_listeners: usize,
    pub(crate) run_frames_child_groups: usize,
    pub(crate) panic_message_overflow: PanicMessageOverflow,
    pub(crate) inflight_capacity: usize,
    pub(crate) teardown_task_abort_ms: u32,
    pub(crate) teardown_drain_timeout_ms: u32,
    pub(crate) diagnostic_overflow: DiagnosticOverflow,
    pub(crate) tokio_max_blocking_threads: usize,
    pub(crate) tokio_worker_stack_bytes: usize,
    pub(crate) tokio_thread_keep_alive_ms: u32,
    pub(crate) install_os_signal_cancel: bool,
    pub(crate) rayon_stack_bytes: usize,
    pub(crate) rayon_thread_name_prefix: String,
}

impl Default for RuntimePolicy {
    fn default() -> Self {
        Self {
            memory_policy: MemoryPolicy::BoundedAllocation,
            custom_alignment: None,
            provider_drain_observers: PROVIDER_DRAIN_OBSERVERS,
            event_ring_cleanup_entries: EVENT_RING_CLEANUP_ENTRIES,
            run_frames_cancellation_listeners: RUN_FRAMES_CANCELLATION_LISTENERS,
            run_frames_child_groups: 0,
            panic_message_overflow: PanicMessageOverflow::Utf8Prefix,
            inflight_capacity: 0,
            teardown_task_abort_ms: DEFAULT_TEARDOWN_TASK_ABORT_MS,
            teardown_drain_timeout_ms: DEFAULT_TEARDOWN_DRAIN_TIMEOUT_MS,
            diagnostic_overflow: DiagnosticOverflow::DiscardOldest,
            tokio_max_blocking_threads: 0,
            tokio_worker_stack_bytes: 0,
            tokio_thread_keep_alive_ms: 0,
            install_os_signal_cancel: false,
            rayon_stack_bytes: 0,
            rayon_thread_name_prefix: String::new(),
        }
    }
}

fn parse_optional_stack_bytes(raw: u64, label: &'static str) -> BridgeResult<usize> {
    if raw == 0 {
        return Ok(0);
    }
    let val = usize::try_from(raw).map_err(|_| (MandrillStatus::InvalidConfig, label))?;
    if val < MIN_EXPLICIT_STACK_BYTES {
        return Err((MandrillStatus::InvalidConfig, label));
    }
    Ok(val)
}

fn parse_custom_alignment(raw: u64) -> BridgeResult<Option<usize>> {
    if raw == 0 {
        return Ok(None);
    }
    let align = usize::try_from(raw)
        .map_err(|_| (MandrillStatus::InvalidConfig, "custom_alignment overflow"))?;
    if !align.is_power_of_two() || align < BASE_ALIGNMENT {
        return Err((
            MandrillStatus::InvalidConfig,
            "custom_alignment must be power-of-two and >= BASE_ALIGNMENT",
        ));
    }
    Ok(Some(align))
}

impl RuntimePolicy {
    /// Parse and validate an ABI policy struct fail-closed with zero silent clamping.
    pub(crate) fn from_abi(
        raw: &MandrillRuntimePolicyConfig,
        rayon_prefix: &str,
    ) -> BridgeResult<Self> {
        let memory_policy = match raw.memory_policy {
            0 => MemoryPolicy::BoundedAllocation,
            1 => MemoryPolicy::PreparedReuse,
            _ => return Err((MandrillStatus::InvalidConfig, "invalid memory_policy discriminant")),
        };
        let panic_message_overflow = match raw.panic_message_overflow {
            0 => PanicMessageOverflow::Utf8Prefix,
            1 => PanicMessageOverflow::Summary,
            _ => {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "invalid panic_message_overflow discriminant",
                ));
            }
        };
        let diagnostic_overflow = match raw.diagnostic_overflow {
            0 => DiagnosticOverflow::DiscardOldest,
            1 => DiagnosticOverflow::DiscardNewest,
            _ => {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "invalid diagnostic_overflow discriminant",
                ));
            }
        };
        let install_os_signal_cancel = match raw.install_os_signal_cancel {
            0 => false,
            1 => true,
            _ => {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "install_os_signal_cancel must be 0 or 1",
                ));
            }
        };
        if raw.provider_drain_observers == 0
            || raw.event_ring_cleanup_entries == 0
            || raw.run_frames_cancellation_listeners == 0
            || raw.teardown_task_abort_ms == 0
            || raw.teardown_drain_timeout_ms == 0
        {
            return Err((
                MandrillStatus::InvalidConfig,
                "policy observers, cleanup_entries, cancellation_listeners, and teardown timeouts must be > 0",
            ));
        }
        if rayon_prefix.bytes().any(|b| b == 0) {
            return Err((
                MandrillStatus::InvalidConfig,
                "rayon_thread_name_prefix must not contain NUL bytes",
            ));
        }
        Ok(Self {
            memory_policy,
            custom_alignment: parse_custom_alignment(raw.custom_alignment)?,
            provider_drain_observers: usize::try_from(raw.provider_drain_observers)
                .map_err(|_| (MandrillStatus::InvalidConfig, "provider_drain_observers overflow"))?,
            event_ring_cleanup_entries: usize::try_from(raw.event_ring_cleanup_entries).map_err(
                |_| (MandrillStatus::InvalidConfig, "event_ring_cleanup_entries overflow"),
            )?,
            run_frames_cancellation_listeners: usize::try_from(
                raw.run_frames_cancellation_listeners,
            )
            .map_err(|_| {
                (MandrillStatus::InvalidConfig, "run_frames_cancellation_listeners overflow")
            })?,
            run_frames_child_groups: usize::try_from(raw.run_frames_child_groups)
                .map_err(|_| (MandrillStatus::InvalidConfig, "run_frames_child_groups overflow"))?,
            panic_message_overflow,
            inflight_capacity: usize::try_from(raw.inflight_capacity)
                .map_err(|_| (MandrillStatus::InvalidConfig, "inflight_capacity overflow"))?,
            teardown_task_abort_ms: raw.teardown_task_abort_ms,
            teardown_drain_timeout_ms: raw.teardown_drain_timeout_ms,
            diagnostic_overflow,
            tokio_max_blocking_threads: usize::try_from(raw.tokio_max_blocking_threads).map_err(
                |_| (MandrillStatus::InvalidConfig, "tokio_max_blocking_threads overflow"),
            )?,
            tokio_worker_stack_bytes: parse_optional_stack_bytes(
                raw.tokio_worker_stack_bytes,
                "tokio_worker_stack_bytes must be 0 or >= 65536",
            )?,
            tokio_thread_keep_alive_ms: raw.tokio_thread_keep_alive_ms,
            install_os_signal_cancel,
            rayon_stack_bytes: parse_optional_stack_bytes(
                raw.rayon_stack_bytes,
                "rayon_stack_bytes must be 0 or >= 65536",
            )?,
            rayon_thread_name_prefix: rayon_prefix.to_owned(),
        })
    }

    /// Resolve effective child cancellation groups for `task_adm` (`0` means auto).
    #[must_use]
    pub(crate) const fn effective_child_groups(&self, task_adm: usize) -> usize {
        if self.run_frames_child_groups == 0 {
            run_frames_child_groups(task_adm)
        } else {
            self.run_frames_child_groups
        }
    }

    /// Resolve listener slots per per-op cancellation token (at least 4 for run + wait + native link).
    #[must_use]
    pub(crate) const fn effective_op_cancel_listeners(&self) -> usize {
        if self.run_frames_cancellation_listeners < 4 {
            4
        } else {
            self.run_frames_cancellation_listeners
        }
    }
}

/// Number of linked child cancellation parent groups provisioned by default.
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

/// Compute regional `RunFrames` work-frame count for `task_adm` admitted runs.
pub(crate) fn run_frames_work_count(task_adm: usize) -> BridgeResult<usize> {
    task_adm
        .checked_mul(RUN_FRAMES_WORK_MULTIPLIER)
        .ok_or((MandrillStatus::InvalidConfig, "tokio work frames overflow"))
}

/// Map a canonical ABI region index (`0..=10`) to its runtime `RegionId`.
#[must_use]
pub(crate) const fn runtime_region_from_index(idx: u32) -> Option<RegionId> {
    match idx {
        MANDRILL_REGION_EVENT_RING => Some(REGION_EVENT_RING),
        MANDRILL_REGION_TOKIO => Some(REGION_TOKIO),
        MANDRILL_REGION_RAYON => Some(REGION_RAYON),
        MANDRILL_REGION_SERVER => Some(REGION_SERVER),
        MANDRILL_REGION_HTML => Some(REGION_HTML),
        MANDRILL_REGION_CMS => Some(REGION_CMS),
        MANDRILL_REGION_SQL => Some(REGION_SQL),
        MANDRILL_REGION_IDENTITY => Some(REGION_IDENTITY),
        MANDRILL_REGION_WEB => Some(REGION_WEB),
        MANDRILL_REGION_OTEL => Some(REGION_OTEL),
        MANDRILL_REGION_TRACING => Some(REGION_TRACING),
        _ => None,
    }
}

/// Low-cardinality static region label for `mandrill_runtime::memory` metrics and logs.
#[must_use]
pub(crate) const fn region_label(idx: u32) -> &'static str {
    match idx {
        MANDRILL_REGION_EVENT_RING => "event_ring",
        MANDRILL_REGION_TOKIO => "tokio",
        MANDRILL_REGION_RAYON => "rayon",
        MANDRILL_REGION_SERVER => "server",
        MANDRILL_REGION_HTML => "html",
        MANDRILL_REGION_CMS => "cms",
        MANDRILL_REGION_SQL => "sql",
        MANDRILL_REGION_IDENTITY => "identity",
        MANDRILL_REGION_WEB => "web",
        MANDRILL_REGION_OTEL => "otel",
        MANDRILL_REGION_TRACING => "tracing",
        _ => "process",
    }
}

/// Record regional active/peak byte gauges and emit `memory.high_watermark` (`WARN`) when `>= 85%`.
pub(crate) fn observe_region_usage(
    env: &MandrillRuntimeEnv,
    region: &'static str,
    usage: MemoryUsage,
) {
    let active = usage.active_backing.get();
    let peak = usage.high_water_backing.get();
    let committed = usage.committed.get();
    env.otel_record_metric_once(
        "mandrill_memory_active_bytes",
        MetricKind::Gauge,
        &[("region", region)],
        MetricValue::Gauge(GaugeValue::Integer(i128::from(usize_to_u64(active)))),
    );
    env.otel_record_metric_once(
        "mandrill_memory_peak_bytes",
        MetricKind::Gauge,
        &[("region", region)],
        MetricValue::Gauge(GaugeValue::Integer(i128::from(usize_to_u64(peak)))),
    );
    if committed > 0 && active.saturating_mul(100) >= committed.saturating_mul(85) {
        let pct = active.saturating_mul(100) / committed;
        env.otel_emit_borrowed(
            LogLevel::Warn,
            "mandrill_runtime::memory",
            "memory.high_watermark",
            &[
                ("region", SinkFieldValue::Str(region)),
                ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
                ("committed", SinkFieldValue::I64(usize_to_i64_sat(committed))),
                ("peak", SinkFieldValue::I64(usize_to_i64_sat(peak))),
                ("pct", SinkFieldValue::I64(usize_to_i64_sat(pct))),
            ],
        );
    }
}

/// Emit `memory.partition.exhausted` (`ERROR`) and increment `mandrill_memory_exhausted_total`.
pub(crate) fn observe_partition_exhausted(
    env: &MandrillRuntimeEnv,
    region: &'static str,
    requested: usize,
    usage: Option<MemoryUsage>,
) {
    let (committed, active, cap) = usage.map_or((0, 0, 0), |u| {
        (u.committed.get(), u.active_backing.get(), u.reserved.get())
    });
    env.otel_emit_borrowed(
        LogLevel::Error,
        "mandrill_runtime::memory",
        "memory.partition.exhausted",
        &[
            ("region", SinkFieldValue::Str(region)),
            ("requested", SinkFieldValue::I64(usize_to_i64_sat(requested))),
            ("committed", SinkFieldValue::I64(usize_to_i64_sat(committed))),
            ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
            ("cap", SinkFieldValue::I64(usize_to_i64_sat(cap))),
        ],
    );
    env.otel_record_metric_once(
        "mandrill_memory_exhausted_total",
        MetricKind::Counter,
        &[("region", region)],
        MetricValue::Counter(1),
    );
}

/// Snapshot `REGION_PROCESS` usage once `GLOBAL` has been activated.
#[must_use]
pub(crate) fn process_region_usage() -> Option<MemoryUsage> {
    ACTIVATED_PROCESS_MEMORY
        .get()
        .and_then(|mem| mem.usage(REGION_PROCESS).ok())
}

const fn usize_to_u64(val: usize) -> u64 {
    val as u64
}

/// Convert `effect::memory::MemoryUsage` to `MandrillRegionUsage`.
#[must_use]
pub(crate) const fn memory_usage_to_abi(u: MemoryUsage) -> MandrillRegionUsage {
    MandrillRegionUsage {
        reserved: usize_to_u64(u.reserved.get()),
        committed: usize_to_u64(u.committed.get()),
        retained_backing: usize_to_u64(u.retained_backing.get()),
        high_water_retained: usize_to_u64(u.high_water_retained.get()),
        active_payload: usize_to_u64(u.active_payload.get()),
        active_backing: usize_to_u64(u.active_backing.get()),
        high_water_backing: usize_to_u64(u.high_water_backing.get()),
        active_allocations: usize_to_u64(u.active_allocations),
        rejected_allocations: usize_to_u64(u.rejected_allocations),
    }
}

/// Convert `effect::memory::MemoryReport` to `MandrillMemoryReportFull`.
#[must_use]
pub(crate) const fn memory_report_to_abi(r: MemoryReport) -> MandrillMemoryReportFull {
    MandrillMemoryReportFull {
        reserved: usize_to_u64(r.reserved.get()),
        committed: usize_to_u64(r.committed.get()),
        backing: usize_to_u64(r.backing.get()),
        control: usize_to_u64(r.control.get()),
        partition_storage: usize_to_u64(r.partition_storage.get()),
        padding: usize_to_u64(r.padding.get()),
        unassigned: usize_to_u64(r.unassigned.get()),
        alignment: usize_to_u64(r.alignment),
    }
}

/// Convert `effect::memory::SlotPoolUsage` to `MandrillSlotPoolUsage`.
#[must_use]
pub(crate) const fn slot_pool_usage_to_abi(u: SlotPoolUsage) -> MandrillSlotPoolUsage {
    MandrillSlotPoolUsage {
        capacity: usize_to_u64(u.capacity),
        active: usize_to_u64(u.active),
        high_water_active: usize_to_u64(u.high_water_active),
        retired: usize_to_u64(u.retired),
        closed: if u.closed { 1 } else { 0 },
        attempts: usize_to_u64(u.attempts),
        refusals: usize_to_u64(u.refusals),
    }
}

/// Convert `effect::memory::RunFramesUsage` to `MandrillRunFramesUsage`.
#[must_use]
pub(crate) const fn run_frames_usage_to_abi(u: RunFramesUsage) -> MandrillRunFramesUsage {
    let (cancellations, has_cancellations) = match u.cancellations {
        Some(c) => (slot_pool_usage_to_abi(c), 1),
        None => (
            MandrillSlotPoolUsage {
                capacity: 0,
                active: 0,
                high_water_active: 0,
                retired: 0,
                closed: 0,
                attempts: 0,
                refusals: 0,
            },
            0,
        ),
    };
    let (child_cancellations, has_child_cancellations) = match u.child_cancellations {
        Some(c) => (slot_pool_usage_to_abi(c), 1),
        None => (
            MandrillSlotPoolUsage {
                capacity: 0,
                active: 0,
                high_water_active: 0,
                retired: 0,
                closed: 0,
                attempts: 0,
                refusals: 0,
            },
            0,
        ),
    };
    MandrillRunFramesUsage {
        work: slot_pool_usage_to_abi(u.work),
        cleanup: slot_pool_usage_to_abi(u.cleanup),
        cancellations,
        child_cancellations,
        has_cancellations,
        has_child_cancellations,
    }
}

/// Convert `ProgramAllocatorUsage` to `MandrillProgramAllocatorUsage`.
#[must_use]
pub(crate) const fn program_allocator_usage_to_abi(
    u: ProgramAllocatorUsage,
) -> MandrillProgramAllocatorUsage {
    MandrillProgramAllocatorUsage {
        allocation_calls: usize_to_u64(u.allocation_calls),
        refused_calls: usize_to_u64(u.refused_calls),
        deallocation_calls: usize_to_u64(u.deallocation_calls),
        live_payload: usize_to_u64(u.live_payload.get()),
        high_water_payload: usize_to_u64(u.high_water_payload.get()),
        bootstrap_reserved: usize_to_u64(u.bootstrap_reserved.get()),
        process_reserved: usize_to_u64(u.process_reserved.get()),
        bootstrap_allocation_calls: usize_to_u64(u.bootstrap.allocation_calls),
        bootstrap_refused_calls: usize_to_u64(u.bootstrap.refused_calls),
        bootstrap_live_payload: usize_to_u64(u.bootstrap.live_payload.get()),
        process_allocation_calls: usize_to_u64(u.process.allocation_calls),
        process_refused_calls: usize_to_u64(u.process.refused_calls),
        process_live_payload: usize_to_u64(u.process.live_payload.get()),
    }
}

/// Minimum envelope for `MandrillRuntimeEnv`'s regional `RunFrames` work/cleanup frames
/// (and shared `otel_frames`), computed strictly from the real `crates/effect*` async frame layouts.
pub(crate) fn run_frames_work_layout() -> Result<Layout, MemoryError> {
    let base_async = Layout::from_size_align(1536, 64).map_err(|_| MemoryError::InvalidLayout)?;
    layout_envelope(&[
        TokioClock::sleep_frame_layout(),
        Cache::<u64, u64, MemoryError>::work_frame_layout()?,
        Otel::span_hook_frame_layout(),
        PreparedOwnedProviders::<crate::otel::OtelShutdownWork>::close_work_frame_layout(),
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

/// Exact `PreparedQueue` logical/physical capacities and panic/cleanup counts derived from `cfg` + `policy`.
pub(crate) struct EventRingShape {
    pub(crate) logical: QueueCapacity,
    pub(crate) capacity: PreparedQueueCapacity,
    pub(crate) panic_config: PreparedPanicConfig,
    pub(crate) cleanup_accumulators: usize,
    pub(crate) cleanup_entries: usize,
    pub(crate) inflight_capacity: usize,
    pub(crate) payload_slots: usize,
    pub(crate) error_detail_bytes: usize,
    pub(crate) diag_drain_bytes: usize,
    pub(crate) tracked_task_capacity: usize,
}

impl EventRingShape {
    pub(crate) fn from_config_with_policy(
        cfg: &MandrillBudgetConfig,
        policy: &RuntimePolicy,
    ) -> BridgeResult<Self> {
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
        let diag_cap = usize::try_from(cfg.diagnostic_capacity)
            .map_err(|_| (MandrillStatus::InvalidConfig, "diagnostic_capacity overflow"))?;
        let task_adm = usize::try_from(cfg.tokio_task_admission)
            .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_task_admission overflow"))?;
        if producers == 0 || takers == 0 || panic_bytes == 0 || error_detail_bytes == 0 || diag_cap == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "event_ring producers, takers, panic_message_bytes, error_detail_bytes, and diagnostic_capacity must be > 0",
            ));
        }
        let diag_drain_bytes = panic_bytes
            .checked_add(1)
            .and_then(|per_entry| diag_cap.checked_mul(per_entry))
            .ok_or((MandrillStatus::InvalidConfig, "diag_drain_bytes overflow"))?;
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
        let inflight_capacity = if policy.inflight_capacity == 0 {
            cap.get()
        } else {
            policy.inflight_capacity
        };
        let tracked_task_capacity = inflight_capacity.max(task_adm);
        Ok(Self {
            logical,
            capacity,
            panic_config: PreparedPanicConfig {
                slots: panic_slots,
                bytes_per_message: Bytes::new(panic_bytes),
                overflow: policy.panic_message_overflow,
            },
            cleanup_accumulators,
            cleanup_entries: policy.event_ring_cleanup_entries,
            inflight_capacity,
            payload_slots: cap.get(),
            error_detail_bytes,
            diag_drain_bytes,
            tracked_task_capacity,
        })
    }
}

/// Validate all non-byte capacity fields in `cfg` without any silent clamping.
pub(crate) fn validate_capacities(
    cfg: &MandrillBudgetConfig,
    policy: &RuntimePolicy,
) -> BridgeResult<()> {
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
    let _ = EventRingShape::from_config_with_policy(cfg, policy)?;
    Ok(())
}

fn compute_event_ring_demand(ring: &EventRingShape) -> BridgeResult<PartitionDemand> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "demand calculation overflow");
    let err_layout = Layout::from_size_align(ring.error_detail_bytes, 1)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid error_detail_bytes"))?;
    let diag_drain_layout = Layout::from_size_align(ring.diag_drain_bytes, 1)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid diag_drain_bytes"))?;
    let _ = PreparedConsole::storage_bytes(NonZeroUsize::MIN, Bytes::new(ring.error_detail_bytes))
        .map_err(map_mem)?;
    let console_demand = slot_pool_demand::<Text<'static>>(1)
        .map_err(map_mem)?
        .checked_add(PartitionDemand::for_layout(err_layout).map_err(map_mem)?)
        .map_err(map_mem)?;
    prepared_queue_demand::<MandrillEvent>(ring.logical, ring.capacity)
        .map_err(map_mem)?
        .checked_add(prepared_panic_pool_demand(ring.panic_config).map_err(map_mem)?)
        .map_err(map_mem)?
        .checked_add(
            prepared_cleanup_pool_demand::<QueueError>(
                ring.cleanup_accumulators,
                ring.cleanup_entries,
            )
            .map_err(map_mem)?,
        )
        .map_err(map_mem)?
        .checked_add(PartitionDemand::for_layout(err_layout).map_err(map_mem)?)
        .map_err(map_mem)?
        .checked_add(PartitionDemand::for_layout(diag_drain_layout).map_err(map_mem)?)
        .map_err(map_mem)?
        .checked_add(console_demand)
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

fn compute_tokio_demand(
    cfg: &MandrillBudgetConfig,
    ring: &EventRingShape,
    policy: &RuntimePolicy,
) -> BridgeResult<PartitionDemand> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "demand calculation overflow");
    let timers = usize::try_from(cfg.tokio_timers)
        .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_timers overflow"))?;
    let task_adm = usize::try_from(cfg.tokio_task_admission)
        .map_err(|_| (MandrillStatus::InvalidConfig, "tokio_task_admission overflow"))?;
    let work_layout = run_frames_work_layout().map_err(map_mem)?;
    let drain_obs = policy.provider_drain_observers;
    let op_listeners = policy.effective_op_cancel_listeners();
    frame_pool_demand(1, Layout::new::<TokioRuntime>())
        .map_err(map_mem)?
        .checked_add(provider_admission_demand(drain_obs).map_err(map_mem)?)
        .map_err(map_mem)?
        .checked_add(provider_admission_demand(drain_obs).map_err(map_mem)?)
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
                policy.run_frames_cancellation_listeners,
                task_adm,
                policy.effective_child_groups(task_adm),
            )
            .map_err(map_mem)?,
        )
        .map_err(map_mem)?
        .checked_add(
            prepared_cancellation_pool_demand(ring.inflight_capacity, op_listeners)
                .map_err(map_mem)?,
        )
        .map_err(map_mem)?
        .checked_add(
            fixed_index_demand::<u64, Cancellation>(ring.inflight_capacity).map_err(map_mem)?,
        )
        .map_err(map_mem)?
        .checked_add(
            fixed_index_demand::<u64, PreparedTokioDeadline>(timers).map_err(map_mem)?,
        )
        .map_err(map_mem)?
        .checked_add(
            fixed_index_demand::<u64, crate::runtime::TrackedTask>(ring.tracked_task_capacity)
                .map_err(map_mem)?,
        )
        .map_err(map_mem)
}

/// Compute exact minimum foundation byte budgets using `effect_server::partition_demand`
/// honoring extended [`RuntimePolicy`].
pub(crate) fn compute_foundation_demand_with_policy(
    cfg: &MandrillBudgetConfig,
    policy: &RuntimePolicy,
) -> BridgeResult<MandrillDemandReport> {
    validate_capacities(cfg, policy)?;
    let map_mem = |e: MemoryError| (map_memory_status(e), "demand calculation overflow");
    let ring = EventRingShape::from_config_with_policy(cfg, policy)?;
    let event_ring_demand = compute_event_ring_demand(&ring)?;
    let tokio_demand = compute_tokio_demand(cfg, &ring, policy)?;
    let otel_demand = compute_otel_demand(cfg)?;

    let rayon_demand = if cfg.rayon_workers > 0 {
        frame_pool_demand(1, Layout::new::<RayonThreadPool>())
            .map_err(map_mem)?
            .checked_add(
                provider_admission_demand(policy.provider_drain_observers).map_err(map_mem)?,
            )
            .map_err(map_mem)?
    } else {
        PartitionDemand::ZERO
    };

    let mut alignment = BASE_ALIGNMENT
        .max(event_ring_demand.alignment)
        .max(tokio_demand.alignment)
        .max(rayon_demand.alignment)
        .max(otel_demand.alignment)
        .next_power_of_two();
    if let Some(custom) = policy.custom_alignment {
        alignment = alignment.max(custom);
    }

    let min_event_ring = align_up_usize(event_ring_demand.bytes.get(), alignment).map_err(map_mem)?;
    let min_tokio = align_up_usize(tokio_demand.bytes.get(), alignment).map_err(map_mem)?;
    let min_rayon = if rayon_demand.bytes.get() == 0 {
        0
    } else {
        align_up_usize(rayon_demand.bytes.get(), alignment).map_err(map_mem)?
    };
    let min_otel = if otel_demand.min_otel_bytes == 0 {
        0
    } else {
        align_up_usize(otel_demand.min_otel_bytes, alignment).map_err(map_mem)?
    };
    let min_tracing = if otel_demand.min_tracing_bytes == 0 {
        0
    } else {
        align_up_usize(otel_demand.min_tracing_bytes, alignment).map_err(map_mem)?
    };

    let proc_align = process_root_alignment().map_err(map_mem)?;
    let min_process = min_process_root_bytes(proc_align).map_err(map_mem)?;

    let (active_optional, optional_sum) =
        optional_partition_summary(cfg, min_rayon > 0, usize_to_u64(min_otel), usize_to_u64(min_tracing))?;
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
        min_process_bytes: usize_to_u64(min_process),
        min_event_ring_bytes: usize_to_u64(min_event_ring),
        min_tokio_bytes: usize_to_u64(min_tokio),
        min_rayon_bytes: usize_to_u64(min_rayon),
        min_total_root_bytes: min_total,
        required_alignment: usize_to_u64(alignment),
    })
}

/// Compute exact minimum foundation byte budgets with default [`RuntimePolicy`].
pub(crate) fn compute_foundation_demand(
    cfg: &MandrillBudgetConfig,
) -> BridgeResult<MandrillDemandReport> {
    compute_foundation_demand_with_policy(cfg, &RuntimePolicy::default())
}

fn optional_partition_summary(
    cfg: &MandrillBudgetConfig,
    has_rayon: bool,
    min_otel_bytes: u64,
    min_tracing_bytes: u64,
) -> BridgeResult<(usize, u64)> {
    let otel_eff = if cfg.otel_bytes > 0 {
        cfg.otel_bytes.max(min_otel_bytes)
    } else {
        0
    };
    let tracing_eff = if cfg.tracing_bytes > 0 {
        cfg.tracing_bytes.max(min_tracing_bytes)
    } else {
        0
    };
    let specs = [
        cfg.server_bytes,
        cfg.html_bytes,
        cfg.cms_bytes,
        cfg.sql_bytes,
        cfg.identity_bytes,
        cfg.web_bytes,
        otel_eff,
        tracing_eff,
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
    let proc_control = root_control_bytes(1, alignment)?;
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

/// Exact aligned `MemoryPlan` control-header bytes for 1 partition backed by `RegionAllocator<'static>`.
fn subregion_control_bytes(alignment: usize) -> Result<usize, MemoryError> {
    let part = [Partition {
        id: RegionId(0),
        capacity: Bytes::new(alignment),
    }];
    let plan = MemoryPlan::new(Bytes::new(alignment), &part)?.alignment(alignment)?;
    let ctrl = plan.control_layout_in::<RegionAllocator<'static>>()?.size();
    align_up_usize(ctrl, alignment)
}

/// Single-source exact payload demand calculation over `RegionAllocator::fresh_partition_capacity`.
///
/// # Errors
/// Returns `MemoryError` on invalid layout or arithmetic overflow while computing partition overhead.
pub fn exact_payload_demand(
    payload: Bytes,
    allocs: usize,
    max_align: usize,
) -> Result<PartitionDemand, MemoryError> {
    let word_charge = RegionAllocator::fresh_partition_capacity(Layout::new::<usize>())?.get();
    let header = word_charge
        .checked_sub(size_of::<usize>())
        .ok_or(MemoryError::InvalidLayout)?;
    let align = max_align.max(core::mem::align_of::<usize>());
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

/// Prepare a single-partition regional `PreparedMemory<'static>` carved strictly inside
/// an existing budgeted parent partition via `alloc: RegionAllocator<'static>`.
pub(crate) fn prepare_subregion_with_alloc(
    alloc: RegionAllocator<'static>,
    child_region: RegionId,
    demand: PartitionDemand,
    policy: MemoryPolicy,
    label: &'static str,
) -> BridgeResult<PreparedMemory<'static>> {
    let align = BASE_ALIGNMENT
        .max(demand.alignment)
        .checked_next_power_of_two()
        .ok_or((MandrillStatus::InvalidConfig, "subregion alignment overflow"))?;
    prepare_subregion_exact_bytes_with_alloc(
        alloc,
        child_region,
        demand.bytes.get().max(align),
        align,
        policy,
        label,
    )
}

/// Prepare a single-partition regional `PreparedMemory<'static>` of `part_bytes` carved
/// strictly inside an existing budgeted parent partition via `alloc`.
pub(crate) fn prepare_subregion_exact_bytes_with_alloc(
    alloc: RegionAllocator<'static>,
    child_region: RegionId,
    part_bytes: usize,
    alignment: usize,
    policy: MemoryPolicy,
    label: &'static str,
) -> BridgeResult<PreparedMemory<'static>> {
    let map_err = |e| (map_memory_status(e), label);
    let align = alignment
        .max(core::mem::align_of::<usize>())
        .checked_next_power_of_two()
        .ok_or((MandrillStatus::InvalidConfig, "subregion alignment overflow"))?;
    let aligned_cap = align_up_usize(part_bytes.max(align), align).map_err(map_err)?;
    let ctrl = subregion_control_bytes(align).map_err(map_err)?;
    let total = ctrl
        .checked_add(aligned_cap)
        .and_then(|n| align_up_usize(n, align).ok())
        .ok_or((MandrillStatus::InvalidConfig, "subregion total bytes overflow"))?;
    let parts = [Partition {
        id: child_region,
        capacity: Bytes::new(aligned_cap),
    }];
    MemoryPlan::new(Bytes::new(total), &parts)
        .and_then(|p| p.policy(policy).alignment(align))
        .and_then(|p| p.prepare_in(alloc))
        .map_err(map_err)
}

/// Clone a `RegionAllocator<'static>` fail-closed through `BridgeResult`.
pub(crate) fn clone_region_alloc(
    alloc: &RegionAllocator<'static>,
    label: &'static str,
) -> BridgeResult<RegionAllocator<'static>> {
    alloc
        .try_clone()
        .map_err(|e| (map_memory_status(e), label))
}

/// Prepare a single-partition regional `PreparedMemory<'static>` of `part_bytes` carved
/// strictly inside `parent`'s budgeted `parent_region` (zero `System`/`GLOBAL` sidecars).
pub(crate) fn prepare_subregion_exact_bytes(
    parent: &PreparedMemory<'static>,
    parent_region: RegionId,
    child_region: RegionId,
    part_bytes: usize,
    alignment: usize,
    policy: MemoryPolicy,
    label: &'static str,
) -> BridgeResult<PreparedMemory<'static>> {
    let alloc = parent
        .allocator(parent_region)
        .map_err(|e| (map_memory_status(e), label))?;
    prepare_subregion_exact_bytes_with_alloc(
        alloc,
        child_region,
        part_bytes,
        alignment,
        policy,
        label,
    )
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
        .map_or(0, |a| usize_to_u64(a.native_allocation_calls()))
}

fn collect_runtime_partitions(
    cfg: &MandrillBudgetConfig,
    alignment: usize,
) -> BridgeResult<(Vec<Partition>, Vec<RegionId>)> {
    let mut partitions: Vec<Partition> = Vec::with_capacity(11);
    let mut regions: Vec<RegionId> = Vec::with_capacity(11);
    let specs = [
        (REGION_EVENT_RING, cfg.event_ring_bytes),
        (REGION_TOKIO, cfg.tokio_bytes),
        (REGION_RAYON, if cfg.rayon_workers > 0 { cfg.rayon_bytes } else { 0 }),
        (REGION_SERVER, cfg.server_bytes),
        (REGION_HTML, cfg.html_bytes),
        (REGION_CMS, cfg.cms_bytes),
        (REGION_SQL, cfg.sql_bytes),
        (REGION_IDENTITY, cfg.identity_bytes),
        (REGION_WEB, cfg.web_bytes),
        (REGION_OTEL, cfg.otel_bytes),
        (REGION_TRACING, cfg.tracing_bytes),
    ];
    for (id, raw) in specs {
        if raw == 0 {
            continue;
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
    }
    Ok((partitions, regions))
}

/// Build the single root `PreparedMemory<'static>` honoring `policy` and all configured partitions.
pub(crate) fn prepare_runtime_memory_with_policy(
    cfg: &MandrillBudgetConfig,
    policy: &RuntimePolicy,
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
    let otel_demand = compute_otel_demand(cfg)?;
    if cfg.tracing_bytes > 0 && cfg.tracing_bytes < usize_to_u64(otel_demand.min_tracing_bytes) {
        return Err((
            MandrillStatus::MemoryUnderbudget,
            "tracing_bytes below exact FilterLogSink/OTel regional demand",
        ));
    }
    if cfg.otel_bytes > 0 && cfg.otel_bytes < usize_to_u64(otel_demand.min_otel_bytes) {
        return Err((
            MandrillStatus::MemoryUnderbudget,
            "otel_bytes below exact OTel metric/regional demand",
        ));
    }
    let alignment = usize::try_from(demand.required_alignment)
        .map_err(|_| (MandrillStatus::InvalidConfig, "required_alignment overflow"))?;
    let process_bytes = usize::try_from(cfg.process_bytes)
        .map_err(|_| (MandrillStatus::InvalidConfig, "process_bytes overflow"))?;
    activate_process_root(process_bytes)?;

    let (partitions, regions) = collect_runtime_partitions(cfg, alignment)?;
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
        .and_then(|p| p.policy(policy.memory_policy).alignment(alignment))
        .map_err(|e| (map_memory_status(e), "MemoryPlan construction refused"))?;
    let prepared = plan
        .prepare_in(System)
        .map_err(|e| (map_memory_status(e), "PreparedMemory allocation refused"))?;
    Ok((prepared, regions))
}
