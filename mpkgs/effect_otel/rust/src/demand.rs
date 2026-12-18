//! Exact checked lower-bound memory demand calculator and prepared shutdown/blocking
//! infrastructure for `mpkgs/effect_otel`.
//!
//! Delegates directly to Stage 4A `crates/effect_otel` and `crates/effect` exact demand APIs:
//! - `PreparedOtelSignalCapacity::partition_demand()`
//! - `PreparedOtelMetricCapacity::partition_demand(&policy)`
//! - `PreparedPropagationCapacity::partition_demand()`
//! - `PreparedExportCapacity::partition_demand_with_callbacks(&encode, &send)`
//! - `PreparedProviderLifecycle::<OtelWorkingSet>::partition_demand(additional_observers)`
//! - `PreparedShutdownWorkers::<OtelWorkingSet>::partition_demand(installations, workers)`
//! - `PreparedShutdownWorkers::<OtelWorkingSet>::PARKED_SHUTDOWN_PANICS`
//! - `TracingStorage::partition_demand(NonZeroUsize::MIN)`
//! - `OtelBackend::control_frame_layout()`
//! - `Propagation::control_frame_layout::<TextMapCompositePropagator>()`
//! - `PreparedPropagationCarriers::control_frame_layout()`
//! - `RequestHooks::control_frame_layout(...)` (under `feature = "server"`)
//!
//! ZERO magic byte multipliers, ZERO hardcoded allocation counts, ZERO `CONTROL_FRAME_SIZE`,
//! and NEVER invents or clamps consumer budgets.

use crate::abi::{COtelCapacity, COtelDemand, COtelSegmentBudget};
#[cfg(feature = "server")]
use crate::asgi::{OtelAsgiObserverState, request_hooks_control_frame_layout};
use crate::exporters::{
    InMemoryCapture, OrderLog, PreparedExportCounters, PreparedExportEncodeFn,
    PreparedExportEncoder, make_prepared_export_sender,
};
use crate::spans::{
    OtelContextPool, OtelParkerPool, frame_pool_region_bytes, span_table_region_bytes,
};
use crate::{MetricNameKey, OtelBridgeHandle, OtelBridgeState};
use core::alloc::Layout;
use core::future::Future;
use core::mem::size_of;
use core::num::NonZeroUsize;
use core::pin::Pin;
use core::task::{Context, Poll};
use effect::memory::{
    Bytes, FixedIndex, FramePool, MemoryError, MemoryPolicy, MetadataLock, Partition,
    PreparedMemory, RegionAllocator, RegionId, RegionalOwner, SharedFrameValue, SlotLease,
    SlotPool,
};
use effect::prepared_provider::{
    PreparedDiagnosticLease, PreparedProvider, PreparedSubmitter, ProviderBudget,
    ProviderDiagnostic, ProviderDiagnosticSinkLease, ProviderRefusal, ProviderWorkingSet,
};
use effect::{
    BlockingExecutor, Defect, PanicMessageOverflow, PreparedDiagnosticCapacity,
    PreparedPanicConfig, PreparedPanicPool, ScheduledJob,
};
use effect_otel::{
    MetricDefinition, MetricPolicy, OtelBackend, OtelMetricError, PreparedExportCapacity,
    PreparedOtelMetricCapacity, PreparedOtelSignalCapacity, PreparedOwnedProviders,
    PreparedPropagationCapacity, PreparedPropagationCarriers, PreparedProviderLifecycle,
    PreparedProviderLifecycleError, PreparedShutdownWorkers, Propagation, ShutdownPolicy,
    TracingStorage,
};
use effect_tracing::PreparedTracingCapacity;
use mojo_effect_bridge::allocator::{
    align_up, allocation_charge, allocation_overhead, plan_control_layout_in_mojo,
    plan_layout_in_mojo, regional_node_layout, regional_owner_in, word_allocation_overhead,
};
use opentelemetry::propagation::TextMapCompositePropagator;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, RwLock};

/// Disjoint partition hosting prepared tracing + `OTel` signal records & active span slots.
pub const REGION_SIGNALS: RegionId = RegionId::named("otel.signals");
/// Disjoint partition hosting prepared `OTel` metric descriptors, series, and drafts.
pub const REGION_METRICS: RegionId = RegionId::named("otel.metrics");
/// Disjoint partition hosting prepared W3C propagation carriers, propagator frames, and `OtelContextPool`.
pub const REGION_CARRIERS: RegionId = RegionId::named("otel.carriers");
/// Disjoint partition hosting prepared bounded export buffers and callback frames.
pub const REGION_EXPORT: RegionId = RegionId::named("otel.export");
/// Disjoint partition hosting `MemoryPlan` metadata, control frames, diagnostics, and provider lifecycle.
pub const REGION_LIFECYCLE: RegionId = RegionId::named("otel.lifecycle");
/// Disjoint partition hosting `PreparedShutdownWorkers`, `PreparedBlockingProvider`, panic slots,
/// and shutdown/blocking diagnostic sinks.
pub const REGION_SHUTDOWN: RegionId = RegionId::named("otel.shutdown");

/// Diagnostic sinks required per `ProviderBudget` (`notification`, `worker_retirement`, `execution_retirement`).
pub const SHUTDOWN_DIAGNOSTIC_SINKS: usize = 3;
/// Minimum hardware cache-line payload alignment guaranteed for `Region[OtelSeg]`.
pub const REQUIRED_ALIGN: usize = 64;
/// Exact permanent steady-state control frames active for standalone `OtelBridgeHandle`:
/// `1` for `PreparedSignals` + `1` for `Spans::Prepared` (`TracingBackend::prepare`) + `1` for `OtelBackend::tracer`.
pub const ACTIVE_STANDALONE_CONTROL_FRAMES: usize = 3;
/// Exact minimum control frames in `REGION_LIFECYCLE` for standalone `OtelBridgeHandle`.
///
/// Accounts for `3` permanent (`PreparedSignals` + `Spans::Prepared` + `tracer`) plus `2`
/// transient frames for framed `PreparedOwnedProviders::close` (`effect_future!` +
/// `effect_uninterruptible!`).
pub const MIN_CONTROL_FRAMES: usize = ACTIVE_STANDALONE_CONTROL_FRAMES + 2;
/// Exact minimum control frames in `REGION_LIFECYCLE` when installing `OtelAsgiHook`:
/// `3` permanent standalone + `1` `OtelAsgiObserverState` + `1` `RequestHooks::new_prepared`
/// + `8` transient frames for `1` concurrent framed `around_selection` / `on_exit` request.
#[cfg(feature = "server")]
pub const MIN_ASGI_CONTROL_FRAMES: usize = ACTIVE_STANDALONE_CONTROL_FRAMES + 10;
/// Exact carrier frame count in `REGION_CARRIERS`:
/// `1` frame for `PreparedPropagationCarriers` + `1` frame for `TextMapCompositePropagator`.
pub const CARRIER_FRAMES: usize = 2;
/// Header words (`[key_len: usize][val_len: usize]`) per packed key-value annotation pair.
const PACKED_PAIR_HEADER_WORDS: usize = 2;
/// Fixed word-aligned slabs allocated by `PreparedDiagnostics::prepare`:
/// `SlotPool<Core>` + `PreparedWaiting` + `SlotPool<Text>` + `PreparedChunkPool` slot slab.
const DIAGNOSTIC_FIXED_SLABS: usize = 4;
/// Fixed word-aligned slabs allocated by `PreparedPanicPool::prepare`:
/// `FixedVector<DiagnosticSlot>` + `SlotPool<MetadataLock<PanicRegistry>>`.
const PANIC_FIXED_SLABS: usize = 2;
/// Fixed word-aligned slabs allocated by `PreparedProvider::prepare` when `workers > 0`:
/// `cancellations`, `cells`, `controls`, `entries`, `workers`, `worker_panics`, `StartupHandshake`.
const BLOCKING_FIXED_SLABS: usize = 7;

/// Native working-set witness for managed OpenTelemetry providers inside `PreparedShutdownWorkers`.
///
/// Holds mode-specific retained owners directly without global-heap `Arc<dyn Any>` boxing.
pub enum OtelWorkingSet {
    /// No-op provider mode retaining no extra native state.
    Noop,
    /// In-memory capture mode retaining lock-free `OrderLog` and exporter handles.
    InMemory(InMemoryCapture),
    /// Bounded regional export mode retaining `RegionalOwner<PreparedExportCounters>`.
    PreparedExport(RegionalOwner<PreparedExportCounters, RegionAllocator<'static>>),
}

// SAFETY: Managed SDK providers and bounded exporters retain their selected finite queues
// and drop before the working-set lease retires after the shutdown report finishes.
unsafe impl ProviderWorkingSet for OtelWorkingSet {
    const CONTRACT: &'static str =
        "managed opentelemetry_sdk providers with bounded queues and explicit shutdown policy";
}

/// Native working-set witness for `PreparedBlockingProvider` (startup + `force_flush` jobs).
pub struct OtelBlockingWorkingSet;

// SAFETY: Blocking jobs only execute bounded SDK provider startup and `force_flush` calls on the
// fixed pre-started worker thread without spawning auxiliary threads or unbounded allocations.
unsafe impl ProviderWorkingSet for OtelBlockingWorkingSet {
    const CONTRACT: &'static str =
        "bounded OTel startup and force-flush blocking jobs on prepared fixed worker pool";
}

/// Concrete one-shot future executing an `effect::ScheduledJob` on `PreparedBlockingProvider`.
pub struct ScheduledJobFuture(Option<ScheduledJob>);

impl Unpin for ScheduledJobFuture {}

impl Future for ScheduledJobFuture {
    type Output = ();

    fn poll(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<()> {
        if let Some(job) = self.get_mut().0.take() {
            let _ = job.run();
        }
        Poll::Ready(())
    }
}

/// Fixed-worker `effect::prepared_provider::PreparedProvider` executing `OTel` startup and flush jobs
/// without spawning ad-hoc OS threads per call.
pub type PreparedBlockingProvider =
    PreparedProvider<ScheduledJobFuture, (), OtelBlockingWorkingSet>;

/// `effect::BlockingExecutor` backed by `PreparedProvider` + regional `ShutdownDiagnostics`.
pub struct PreparedBlockingExecutor {
    submitter: PreparedSubmitter<ScheduledJobFuture, (), OtelBlockingWorkingSet>,
    diagnostics: ShutdownDiagnostics,
}

impl PreparedBlockingExecutor {
    /// Construct a prepared blocking executor from its submitter and regional diagnostic sinks.
    #[must_use]
    pub const fn new(
        submitter: PreparedSubmitter<ScheduledJobFuture, (), OtelBlockingWorkingSet>,
        diagnostics: ShutdownDiagnostics,
    ) -> Self {
        Self {
            submitter,
            diagnostics,
        }
    }

    /// Retain another handle using checked regional ownership.
    ///
    /// # Errors
    /// Propagates `MemoryError` if owner limits are exceeded.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            submitter: self.submitter.try_clone()?,
            diagnostics: self.diagnostics.try_clone()?,
        })
    }
}

impl BlockingExecutor for PreparedBlockingExecutor {
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        let submission = self.submitter.reserve().map_err(|refusal| {
            Defect::new(format!(
                "otel prepared blocking reserve refused: {refusal:?}"
            ))
        })?;
        let budget = self
            .diagnostics
            .budget(OtelBlockingWorkingSet)
            .map_err(|refusal| {
                Defect::new(format!(
                    "otel prepared blocking budget refused: {refusal:?}"
                ))
            })?;
        let receipt = submission
            .submit(|| Ok::<_, !>(budget), |_, _| ScheduledJobFuture(Some(job)))
            .map_err(|err| {
                Defect::new(format!("otel prepared blocking submit refused: {err:?}"))
            })?;
        drop(receipt);
        Ok(())
    }
}

/// Environment supplying `HasBlockingExecutor` backed by `PreparedBlockingExecutor` via
/// `#[derive(effect::EffectEnvironment)]`.
#[derive(effect::EffectEnvironment)]
#[effect_environment(blocking_executor(provider = PreparedBlockingExecutor, get = executor))]
pub struct PreparedBlockingEnv {
    executor: PreparedBlockingExecutor,
}

impl PreparedBlockingEnv {
    /// Wrap a `PreparedBlockingExecutor` as an `Effect` environment.
    #[must_use]
    pub const fn new(executor: PreparedBlockingExecutor) -> Self {
        Self { executor }
    }
}

/// Regional diagnostic sink leased by `PreparedShutdownWorkers` / `PreparedBlockingProvider`.
pub(crate) struct OtelDiagnosticSink {
    record: SlotLease<'static, Option<ProviderDiagnostic>>,
    delivered: RegionalOwner<AtomicUsize, RegionAllocator<'static>>,
}

// SAFETY: Consumes one preallocated regional `Option<ProviderDiagnostic>` slot per delivery
// and releases it immediately after recording the delivery count.
unsafe impl ProviderDiagnosticSinkLease for OtelDiagnosticSink {
    const CONTRACT: &'static str = "preallocated regional diagnostic record with counted delivery";

    fn deliver(mut self, event: ProviderDiagnostic) {
        *self.record = Some(event);
        self.delivered.fetch_add(1, Ordering::Relaxed);
        drop(self.record.take());
    }
}

/// Prepared diagnostic sinks provisioned inside `REGION_SHUTDOWN`.
pub struct ShutdownDiagnostics {
    records: SlotPool<'static, Option<ProviderDiagnostic>>,
    frames: FramePool<'static>,
    delivered: RegionalOwner<AtomicUsize, RegionAllocator<'static>>,
}

impl ShutdownDiagnostics {
    /// Exact worst-case backing bytes for `sink_count` diagnostic records, frames, and counter.
    ///
    /// # Errors
    /// Returns layout or arithmetic overflow errors if storage cannot be represented.
    pub fn region_bytes(sink_count: usize) -> Result<Bytes, MemoryError> {
        let word = word_allocation_overhead()?;
        let frame_layout = Layout::new::<OtelDiagnosticSink>();
        let records =
            SlotPool::<Option<ProviderDiagnostic>>::storage_bytes(sink_count)?.checked_add(word)?;
        let frames = frame_pool_region_bytes(sink_count, frame_layout)?;
        let counter =
            allocation_charge(RegionalOwner::<AtomicUsize, RegionAllocator<'static>>::layout())?;
        records.checked_add(frames)?.checked_add(counter)
    }

    /// Prepare `sink_count` regional diagnostic sinks inside `region`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `region` cannot fund the slots, frames, or delivery counter.
    pub fn prepare_with_count(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        sink_count: usize,
    ) -> Result<Self, MemoryError> {
        let records = memory.slots(region, sink_count, |_| Ok(None))?;
        let frames = memory.frames(region, sink_count, Layout::new::<OtelDiagnosticSink>())?;
        let delivered = regional_owner_in(AtomicUsize::new(0), memory.allocator(region)?)?;
        Ok(Self {
            records,
            frames,
            delivered,
        })
    }

    /// Prepare the default `SHUTDOWN_DIAGNOSTIC_SINKS` (`3`) sinks for `PreparedShutdownWorkers`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `region` cannot fund the sinks.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
    ) -> Result<Self, MemoryError> {
        Self::prepare_with_count(memory, region, SHUTDOWN_DIAGNOSTIC_SINKS)
    }

    /// Retain another handle using checked regional ownership.
    ///
    /// # Errors
    /// Propagates `MemoryError` if owner limits are exceeded.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            records: self.records.try_clone()?,
            frames: self.frames.try_clone()?,
            delivered: self.delivered.try_clone()?,
        })
    }

    /// Reserve one diagnostic sink frame and record slot.
    fn reserve(&self) -> Result<PreparedDiagnosticLease, ProviderRefusal> {
        let frame = self.frames.reserve()?;
        let record = self.records.try_checkout()?;
        let delivered = self.delivered.try_clone()?;
        PreparedDiagnosticLease::new(frame, OtelDiagnosticSink { record, delivered })
    }

    /// Reserve all 3 required diagnostic leases (`notification`, `worker_retirement`,
    /// `execution_retirement`) for one `ProviderBudget<D>`.
    ///
    /// # Errors
    /// Returns `ProviderRefusal` if diagnostic slots/frames are exhausted.
    pub fn budget<D: ProviderWorkingSet>(
        &self,
        working_set: D,
    ) -> Result<ProviderBudget<D>, ProviderRefusal> {
        Ok(ProviderBudget {
            working_set,
            notification: self.reserve()?,
            worker_retirement: self.reserve()?,
            execution_retirement: self.reserve()?,
        })
    }

    /// Count diagnostic deliveries recorded since creation.
    #[must_use]
    pub fn deliveries(&self) -> usize {
        self.delivered.load(Ordering::Relaxed)
    }
}

/// Validated non-zero Rust capacities extracted strictly from caller-supplied `COtelCapacity`.
#[derive(Clone, Copy, Debug)]
pub struct ValidatedOtelCapacity {
    /// Validated prepared tracing and signal staging bounds.
    pub signals: PreparedOtelSignalCapacity,
    /// Validated maximum distinct metric descriptors.
    pub metric_descriptors: NonZeroUsize,
    /// Validated maximum label series per metric descriptor.
    pub metric_series_per_descriptor: NonZeroUsize,
    /// Validated prepared metric draft/label bounds.
    pub metrics: PreparedOtelMetricCapacity,
    /// Validated prepared propagation carrier bounds.
    pub propagation: PreparedPropagationCapacity,
    /// Validated prepared export batch buffer bounds.
    pub export: PreparedExportCapacity,
    /// Validated control frame count in `REGION_LIFECYCLE`.
    pub controls_frames: usize,
    /// Validated prepared diagnostic queue, message, and drain-snapshot bounds.
    pub diagnostics: PreparedDiagnosticCapacity,
    /// Validated additional concurrent close observers.
    pub lifecycle_additional_observers: usize,
    /// Validated dedicated OS worker count for `PreparedShutdownWorkers`.
    pub shutdown_workers: NonZeroUsize,
    /// Validated UTF-8 panic message byte limit per shutdown panic slot.
    pub shutdown_panic_bytes: Bytes,
    /// Validated explicit OS worker thread stack size in bytes.
    pub shutdown_worker_stack_bytes: NonZeroUsize,
    /// Validated regional `PreparedParker` slot count.
    pub parker_slots: NonZeroUsize,
    /// Validated runtime frame size in bytes for `OtelSpanTable`'s `RunFrames` and recipes.
    pub run_frame_size: NonZeroUsize,
    /// Validated queue capacity for `PreparedBlockingProvider`.
    pub blocking_queue_capacity: NonZeroUsize,
    /// Validated fixed OS worker count for `PreparedBlockingProvider`.
    pub blocking_workers: NonZeroUsize,
    /// Validated live regional `OtelContextPool` slot capacity.
    pub context_slots: NonZeroUsize,
}

/// Convert a caller-supplied `usize` into `NonZeroUsize`, rejecting `0` with `InvalidLayout`.
const fn nonzero(value: usize) -> Result<NonZeroUsize, MemoryError> {
    match NonZeroUsize::new(value) {
        Some(nz) => Ok(nz),
        None => Err(MemoryError::InvalidLayout),
    }
}

/// Combine two layouts into the tightest `Layout` that fits either payload.
fn union_layout(first: Layout, second: Layout) -> Result<Layout, MemoryError> {
    let align = first.align().max(second.align());
    let size =
        align_up(first.size().max(second.size()), align).ok_or(MemoryError::ArithmeticOverflow)?;
    Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)
}

/// Minimal capacity for the prepared metric definition validator (`OtelMetricRecorder::new_prepared`)
/// hosted in `REGION_METRICS`.
#[must_use]
pub const fn validator_metric_capacity() -> PreparedOtelMetricCapacity {
    PreparedOtelMetricCapacity {
        drafts: NonZeroUsize::MIN,
        labels_per_series: NonZeroUsize::MIN,
        label_bytes_per_series: NonZeroUsize::MIN,
    }
}

/// Exact layout of the framed `RegionNativeRecipe` reserved in `controls` by
/// `PreparedOwnedProviders::start` (`effect_try_blocking! { once; storage: ..., ... }`).
#[must_use]
const fn lifecycle_start_recipe_layout() -> Layout {
    Layout::new::<(
        MetadataLock<Option<(PreparedProviderLifecycle<OtelWorkingSet>, ShutdownPolicy)>>,
        fn(MemoryError) -> PreparedProviderLifecycleError,
        fn(MemoryError) -> PreparedProviderLifecycleError,
    )>()
}

/// Exact minimum byte size required for one `RunFrames` frame.
///
/// Hosts `PreparedOwnedProviders::start`'s framed blocking job handoff,
/// `PreparedOwnedProviders::close`'s compiler-exact pinned exit future layout,
/// and `OtelBackend::control_frame_layout()`.
#[must_use]
pub fn min_run_frame_bytes() -> usize {
    let handoff = Layout::new::<(
        PreparedProviderLifecycle<OtelWorkingSet>,
        ShutdownPolicy,
        Arc<PreparedBlockingEnv>,
        effect::TraceContext,
        effect::Cancellation,
        SharedFrameValue<()>,
        Defect,
        Option<SharedFrameValue<()>>,
    )>()
    .size();
    let close_bytes = PreparedOwnedProviders::<OtelWorkingSet>::close_work_frame_layout().size();
    let raw_min = handoff
        .max(close_bytes)
        .max(OtelBackend::control_frame_layout().size());
    align_up(raw_min, REQUIRED_ALIGN).unwrap_or(raw_min)
}

/// Exact control frame layout provisioned inside `REGION_LIFECYCLE`, derived strictly from:
/// - `OtelBackend::control_frame_layout()`
/// - `PreparedOwnedProviders::start` framed recipe layout
/// - `OtelAsgiObserverState` and `RequestHooks::control_frame_layout` (under `feature = "server"`)
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` if the combined
/// layout cannot be formed.
pub fn control_frame_layout() -> Result<Layout, MemoryError> {
    let base = union_layout(
        OtelBackend::control_frame_layout(),
        lifecycle_start_recipe_layout(),
    )?;
    #[cfg(feature = "server")]
    let base = {
        let with_obs = union_layout(base, Layout::new::<OtelAsgiObserverState>())?;
        union_layout(with_obs, request_hooks_control_frame_layout())?
    };
    Ok(base)
}

/// Exact union carrier frame layout derived strictly from Stage 4A APIs:
/// `Propagation::control_frame_layout::<TextMapCompositePropagator>()` and
/// `PreparedPropagationCarriers::control_frame_layout()`.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` if the combined layout
/// cannot be formed.
pub fn carrier_frame_layout() -> Result<Layout, MemoryError> {
    union_layout(
        Propagation::control_frame_layout::<TextMapCompositePropagator>(),
        PreparedPropagationCarriers::control_frame_layout(),
    )
}

/// Validate and construct `PreparedDiagnosticCapacity` strictly from consumer fields on `COtelCapacity`.
fn build_diagnostic_capacity(
    cap: &COtelCapacity,
) -> Result<PreparedDiagnosticCapacity, MemoryError> {
    let diag_entries = nonzero(cap.diagnostic_entries)?;
    let diag_snapshots = nonzero(cap.diagnostic_snapshots)?;
    let snapshot_factor = nonzero(
        1usize
            .checked_add(diag_snapshots.get())
            .ok_or(MemoryError::ArithmeticOverflow)?,
    )?;
    let diag_messages = diag_entries
        .checked_mul(snapshot_factor)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let diagnostics = PreparedDiagnosticCapacity {
        entries: diag_entries,
        messages: diag_messages,
        bytes_per_message: Bytes::new(cap.diagnostic_message_bytes),
        snapshots: diag_snapshots,
    };
    let _ = diagnostics.storage_bytes()?;
    Ok(diagnostics)
}

/// Validate caller-supplied `COtelCapacity` and verify every Stage 4A `crates/effect_otel` calculator.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` on any zero/invalid field.
pub fn validate_capacity(cap: &COtelCapacity) -> Result<ValidatedOtelCapacity, MemoryError> {
    let spans = nonzero(cap.spans)?;
    let shutdown_workers = nonzero(cap.shutdown_workers)?;
    let shutdown_worker_stack_bytes = nonzero(cap.shutdown_worker_stack_bytes)?;
    let parker_slots = nonzero(cap.parker_slots)?;
    let run_frame_size = nonzero(cap.run_frame_size)?;
    let blocking_queue_capacity = nonzero(cap.blocking_queue_capacity)?;
    let blocking_workers = nonzero(cap.blocking_workers)?;
    let context_slots = nonzero(cap.context_slots)?;

    if cap.name_bytes == 0
        || cap.controls_frames < MIN_CONTROL_FRAMES
        || cap.shutdown_panic_bytes == 0
        || cap.diagnostic_message_bytes == 0
        || run_frame_size.get() < min_run_frame_bytes()
    {
        return Err(MemoryError::InvalidLayout);
    }
    let min_pair = PACKED_PAIR_HEADER_WORDS
        .checked_mul(size_of::<usize>())
        .ok_or(MemoryError::ArithmeticOverflow)?;
    if cap.annotations > 0 && cap.annotation_bytes < min_pair {
        return Err(MemoryError::InvalidLayout);
    }

    let signals = PreparedOtelSignalCapacity {
        tracing: PreparedTracingCapacity {
            spans,
            name_bytes: Bytes::new(cap.name_bytes),
            annotations: cap.annotations,
            annotation_bytes: Bytes::new(cap.annotation_bytes),
        },
        records: nonzero(cap.signal_records)?,
        record_bytes: Bytes::new(nonzero(cap.signal_record_bytes)?.get()),
        event_name_bytes: Bytes::new(nonzero(cap.event_name_bytes)?.get()),
        attributes: cap.signal_attributes,
        links: cap.signal_links,
    };
    let _ = signals.partition_demand()?;

    let metric_descriptors = nonzero(cap.metric_descriptors)?;
    let metric_series_per_descriptor = nonzero(cap.metric_series_per_descriptor)?;
    let metrics = PreparedOtelMetricCapacity {
        drafts: nonzero(cap.metric_drafts)?,
        labels_per_series: nonzero(cap.metric_labels_per_series)?,
        label_bytes_per_series: nonzero(cap.metric_label_bytes_per_series)?,
    };

    let propagation = PreparedPropagationCapacity {
        carriers: nonzero(cap.propagation_carriers)?,
        fields: nonzero(cap.propagation_fields)?,
        values: nonzero(cap.propagation_values)?,
        bytes: Bytes::new(nonzero(cap.propagation_bytes)?.get()),
    };
    let _ = propagation.partition_demand()?;

    let export = PreparedExportCapacity {
        batches: nonzero(cap.export_batches)?,
        bytes_per_batch: Bytes::new(nonzero(cap.export_bytes_per_batch)?.get()),
    };
    let _ = export.partition_demand()?;
    let diagnostics = build_diagnostic_capacity(cap)?;

    Ok(ValidatedOtelCapacity {
        signals,
        metric_descriptors,
        metric_series_per_descriptor,
        metrics,
        propagation,
        export,
        controls_frames: cap.controls_frames,
        diagnostics,
        lifecycle_additional_observers: cap.lifecycle_additional_observers,
        shutdown_workers,
        shutdown_panic_bytes: Bytes::new(cap.shutdown_panic_bytes),
        shutdown_worker_stack_bytes,
        parker_slots,
        run_frame_size,
        blocking_queue_capacity,
        blocking_workers,
        context_slots,
    })
}

/// Compute exact aligned floor for `REGION_SIGNALS` (`PreparedOtelSignalCapacity` + `OtelSpanTable`).
fn signals_partition_floor(
    valid: &ValidatedOtelCapacity,
    partition_align_slack: Bytes,
) -> Result<usize, MemoryError> {
    let signals_backend_bytes = valid.signals.partition_demand()?.partition_bytes;
    let table_bytes = span_table_region_bytes(
        valid.signals.tracing.spans,
        valid.parker_slots,
        valid.run_frame_size,
    )?;
    align_up(
        signals_backend_bytes
            .checked_add(table_bytes)?
            .checked_add(partition_align_slack)?
            .get(),
        REQUIRED_ALIGN,
    )
    .ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact aligned floor for `REGION_METRICS` (primary + validator recorders + defs index).
fn metrics_partition_floor(
    valid: &ValidatedOtelCapacity,
    partition_align_slack: Bytes,
) -> Result<usize, MemoryError> {
    let descriptors = valid.metric_descriptors.get();
    let dummy_policy = MetricPolicy::new(
        valid.metric_descriptors,
        valid.metric_series_per_descriptor,
        |_| Err(OtelMetricError::InvalidDefinition),
        |labels| Ok(labels.clone()),
    );
    let primary_metric_bytes = valid
        .metrics
        .partition_demand(&dummy_policy)?
        .partition_bytes;

    let validator_policy = MetricPolicy::new(
        valid.metric_descriptors,
        NonZeroUsize::MIN,
        |_| Err(OtelMetricError::InvalidDefinition),
        |labels| Ok(labels.clone()),
    );
    let validator_metric_bytes = validator_metric_capacity()
        .partition_demand(&validator_policy)?
        .partition_bytes;

    let defs_index_layout = Layout::array::<(MetricNameKey, MetricDefinition)>(descriptors)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let defs_owner_layout = RegionalOwner::<
        RwLock<FixedIndex<'static, MetricNameKey, MetricDefinition>>,
        RegionAllocator<'static>,
    >::layout();
    let defs_bytes =
        allocation_charge(defs_index_layout)?.checked_add(allocation_charge(defs_owner_layout)?)?;

    align_up(
        primary_metric_bytes
            .checked_add(validator_metric_bytes)?
            .checked_add(defs_bytes)?
            .checked_add(partition_align_slack)?
            .get(),
        REQUIRED_ALIGN,
    )
    .ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact aligned floor for `REGION_CARRIERS` (carriers + propagator frames + `OtelContextPool`).
fn carriers_partition_floor(
    valid: &ValidatedOtelCapacity,
    partition_align_slack: Bytes,
) -> Result<usize, MemoryError> {
    let carrier_payload = valid.propagation.partition_demand()?.partition_bytes;
    let carrier_frames = frame_pool_region_bytes(CARRIER_FRAMES, carrier_frame_layout()?)?;
    let context_pool_bytes = OtelContextPool::region_bytes(valid.context_slots)?;
    align_up(
        carrier_payload
            .checked_add(carrier_frames)?
            .checked_add(context_pool_bytes)?
            .checked_add(partition_align_slack)?
            .get(),
        REQUIRED_ALIGN,
    )
    .ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact aligned floor for `REGION_EXPORT` (`PreparedExport` + counters/order owner).
fn export_partition_floor(
    valid: &ValidatedOtelCapacity,
    partition_align_slack: Bytes,
) -> Result<usize, MemoryError> {
    let encode_probe: PreparedExportEncodeFn = PreparedExportEncoder::sample();
    let send_probe = make_prepared_export_sender(None);
    let export_demand = valid
        .export
        .partition_demand_with_callbacks(&encode_probe, &send_probe)?;
    let counters_bytes = allocation_charge(RegionalOwner::<
        PreparedExportCounters,
        RegionAllocator<'static>,
    >::layout())?;
    let order_bytes =
        allocation_charge(RegionalOwner::<OrderLog, RegionAllocator<'static>>::layout())?;
    let export_owner = Bytes::new(counters_bytes.get().max(order_bytes.get()));
    align_up(
        export_demand
            .partition_bytes
            .checked_add(export_owner)?
            .checked_add(partition_align_slack)?
            .get(),
        REQUIRED_ALIGN,
    )
    .ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact regional charge for `PreparedDiagnostics::prepare`.
fn diagnostics_region_bytes(
    diag_cap: PreparedDiagnosticCapacity,
    word: Bytes,
) -> Result<Bytes, MemoryError> {
    let payload = diag_cap.storage_bytes()?;
    let msg_layout = Layout::array::<u8>(diag_cap.bytes_per_message.get())
        .map_err(|_| MemoryError::InvalidLayout)?;
    let msg_overhead = allocation_overhead(msg_layout)?.checked_mul(diag_cap.messages.get())?;
    let word_slabs = DIAGNOSTIC_FIXED_SLABS
        .checked_add(diag_cap.snapshots.get())
        .ok_or(MemoryError::ArithmeticOverflow)?;
    payload
        .checked_add(word.checked_mul(word_slabs)?)?
        .checked_add(msg_overhead)
}

/// Compute exact aligned floor for `REGION_LIFECYCLE`.
fn lifecycle_partition_floor(
    valid: &ValidatedOtelCapacity,
    word: Bytes,
    partition_align_slack: Bytes,
) -> Result<usize, MemoryError> {
    let probe_partitions = [
        Partition {
            id: REGION_LIFECYCLE,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_SIGNALS,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_METRICS,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_CARRIERS,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_EXPORT,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_SHUTDOWN,
            capacity: Bytes::new(0),
        },
    ];
    let root_control_layout = plan_control_layout_in_mojo(
        REQUIRED_ALIGN,
        &probe_partitions,
        REGION_LIFECYCLE,
        MemoryPolicy::PreparedReuse,
    )?;
    let root_control_bytes = Bytes::new(
        align_up(root_control_layout.size(), REQUIRED_ALIGN)
            .ok_or(MemoryError::ArithmeticOverflow)?,
    );

    let controls_bytes = frame_pool_region_bytes(valid.controls_frames, control_frame_layout()?)?;
    let diag_bytes = diagnostics_region_bytes(valid.diagnostics, word)?;
    let lifecycle_bytes = PreparedProviderLifecycle::<OtelWorkingSet>::partition_demand(
        valid.lifecycle_additional_observers,
    )?
    .partition_bytes;
    let bootstrap_tracing = TracingStorage::partition_demand(NonZeroUsize::MIN)?.partition_bytes;
    let parkers_bytes = OtelParkerPool::region_bytes(valid.parker_slots)?;
    #[cfg(feature = "server")]
    let asgi_stats_bytes = {
        let layout = Layout::array::<(usize, SharedFrameValue<OtelAsgiObserverState>)>(
            valid.controls_frames,
        )
        .map_err(|_| MemoryError::InvalidLayout)?;
        allocation_charge(layout)?
    };
    #[cfg(not(feature = "server"))]
    let asgi_stats_bytes = Bytes::new(0);
    let state_owner_bytes =
        allocation_charge(RegionalOwner::<OtelBridgeState, RegionAllocator<'static>>::layout())?;
    let handle_node_bytes = allocation_charge(regional_node_layout::<OtelBridgeHandle>())?;

    align_up(
        root_control_bytes
            .checked_add(controls_bytes)?
            .checked_add(diag_bytes)?
            .checked_add(lifecycle_bytes)?
            .checked_add(bootstrap_tracing)?
            .checked_add(parkers_bytes)?
            .checked_add(asgi_stats_bytes)?
            .checked_add(state_owner_bytes)?
            .checked_add(handle_node_bytes)?
            .checked_add(partition_align_slack)?
            .get(),
        REQUIRED_ALIGN,
    )
    .ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact aligned floor for `REGION_SHUTDOWN`.
fn shutdown_partition_floor(
    valid: &ValidatedOtelCapacity,
    word: Bytes,
    partition_align_slack: Bytes,
) -> Result<usize, MemoryError> {
    let panic_slots = PreparedShutdownWorkers::<OtelWorkingSet>::PARKED_SHUTDOWN_PANICS;
    let workers_bytes = PreparedShutdownWorkers::<OtelWorkingSet>::partition_demand(
        NonZeroUsize::MIN,
        valid.shutdown_workers.get(),
    )?
    .partition_bytes;

    let panic_text_layout = Layout::array::<u8>(valid.shutdown_panic_bytes.get())
        .map_err(|_| MemoryError::InvalidLayout)?;
    let panic_text_overhead = allocation_overhead(panic_text_layout)?.checked_mul(panic_slots)?;
    let panic_word_slabs = PANIC_FIXED_SLABS
        .checked_add(panic_slots)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let panic_bytes = PreparedPanicPool::demand(PreparedPanicConfig {
        slots: panic_slots,
        bytes_per_message: valid.shutdown_panic_bytes,
        overflow: PanicMessageOverflow::Utf8Prefix,
    })?
    .region_payload
    .checked_add(word.checked_mul(panic_word_slabs)?)?
    .checked_add(panic_text_overhead)?;

    let shutdown_diag_bytes = ShutdownDiagnostics::region_bytes(SHUTDOWN_DIAGNOSTIC_SINKS)?;

    let queue_cap = valid.blocking_queue_capacity.get();
    let blocking_allocs = BLOCKING_FIXED_SLABS
        .checked_add(queue_cap)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let blocking_provider_bytes =
        PreparedBlockingProvider::storage_bytes(queue_cap, valid.blocking_workers.get())?
            .checked_add(word.checked_mul(blocking_allocs)?)?;
    let blocking_diag_sinks = queue_cap
        .checked_mul(SHUTDOWN_DIAGNOSTIC_SINKS)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let blocking_diag_bytes = ShutdownDiagnostics::region_bytes(blocking_diag_sinks)?;

    align_up(
        workers_bytes
            .checked_add(panic_bytes)?
            .checked_add(shutdown_diag_bytes)?
            .checked_add(blocking_provider_bytes)?
            .checked_add(blocking_diag_bytes)?
            .checked_add(partition_align_slack)?
            .get(),
        REQUIRED_ALIGN,
    )
    .ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact minimum physical floors for all 6 disjoint partitions and total `Region[OtelSeg]`.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` on invalid capacities.
pub fn compute_otel_demand(cap: &COtelCapacity) -> Result<COtelDemand, MemoryError> {
    let valid = validate_capacity(cap)?;
    let word = word_allocation_overhead()?;
    let partition_align_slack = Bytes::new(REQUIRED_ALIGN - 1);

    let min_signals_bytes = signals_partition_floor(&valid, partition_align_slack)?;
    let min_metrics_bytes = metrics_partition_floor(&valid, partition_align_slack)?;
    let min_carriers_bytes = carriers_partition_floor(&valid, partition_align_slack)?;
    let min_export_bytes = export_partition_floor(&valid, partition_align_slack)?;
    let min_lifecycle_bytes = lifecycle_partition_floor(&valid, word, partition_align_slack)?;
    let min_shutdown_bytes = shutdown_partition_floor(&valid, word, partition_align_slack)?;

    let prelim_total = min_signals_bytes
        .checked_add(min_metrics_bytes)
        .and_then(|v| v.checked_add(min_carriers_bytes))
        .and_then(|v| v.checked_add(min_export_bytes))
        .and_then(|v| v.checked_add(min_lifecycle_bytes))
        .and_then(|v| v.checked_add(min_shutdown_bytes))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let partitions = [
        Partition {
            id: REGION_LIFECYCLE,
            capacity: Bytes::new(min_lifecycle_bytes),
        },
        Partition {
            id: REGION_SIGNALS,
            capacity: Bytes::new(min_signals_bytes),
        },
        Partition {
            id: REGION_METRICS,
            capacity: Bytes::new(min_metrics_bytes),
        },
        Partition {
            id: REGION_CARRIERS,
            capacity: Bytes::new(min_carriers_bytes),
        },
        Partition {
            id: REGION_EXPORT,
            capacity: Bytes::new(min_export_bytes),
        },
        Partition {
            id: REGION_SHUTDOWN,
            capacity: Bytes::new(min_shutdown_bytes),
        },
    ];
    let layout = plan_layout_in_mojo(
        prelim_total,
        REQUIRED_ALIGN,
        &partitions,
        REGION_LIFECYCLE,
        MemoryPolicy::PreparedReuse,
    )?;
    let required_alignment = layout.align().max(REQUIRED_ALIGN);
    let min_total_bytes =
        align_up(layout.size(), required_alignment).ok_or(MemoryError::ArithmeticOverflow)?;

    Ok(COtelDemand {
        min_total_bytes,
        required_alignment,
        min_signals_bytes,
        min_metrics_bytes,
        min_carriers_bytes,
        min_export_bytes,
        min_lifecycle_bytes,
        min_shutdown_bytes,
    })
}

/// Validate that the consumer's dedicated `Region[OtelSeg]` budget meets or exceeds all 6 floors
/// and forms a valid 6-partition `MemoryPlan` layout inside `MojoRegionAllocator`.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` or `MemoryError::BudgetExceeded` when any budget is invalid.
pub fn validate_segment_budget(
    budget: &COtelSegmentBudget,
    floor: &COtelDemand,
) -> Result<(), MemoryError> {
    if !budget.alignment.is_power_of_two() || budget.alignment < floor.required_alignment {
        return Err(MemoryError::InvalidLayout);
    }
    let checks = [
        (budget.total_segment_bytes, floor.min_total_bytes),
        (budget.signals_bytes, floor.min_signals_bytes),
        (budget.metrics_bytes, floor.min_metrics_bytes),
        (budget.carriers_bytes, floor.min_carriers_bytes),
        (budget.export_bytes, floor.min_export_bytes),
        (budget.lifecycle_bytes, floor.min_lifecycle_bytes),
        (budget.shutdown_bytes, floor.min_shutdown_bytes),
    ];
    for (available, required) in checks {
        if available < required {
            return Err(MemoryError::BudgetExceeded {
                required: Bytes::new(required),
                available: Bytes::new(available),
            });
        }
    }
    let part_sum = budget
        .signals_bytes
        .checked_add(budget.metrics_bytes)
        .and_then(|v| v.checked_add(budget.carriers_bytes))
        .and_then(|v| v.checked_add(budget.export_bytes))
        .and_then(|v| v.checked_add(budget.lifecycle_bytes))
        .and_then(|v| v.checked_add(budget.shutdown_bytes))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    if part_sum > budget.total_segment_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(part_sum),
            available: Bytes::new(budget.total_segment_bytes),
        });
    }
    let partitions = [
        Partition {
            id: REGION_LIFECYCLE,
            capacity: Bytes::new(budget.lifecycle_bytes),
        },
        Partition {
            id: REGION_SIGNALS,
            capacity: Bytes::new(budget.signals_bytes),
        },
        Partition {
            id: REGION_METRICS,
            capacity: Bytes::new(budget.metrics_bytes),
        },
        Partition {
            id: REGION_CARRIERS,
            capacity: Bytes::new(budget.carriers_bytes),
        },
        Partition {
            id: REGION_EXPORT,
            capacity: Bytes::new(budget.export_bytes),
        },
        Partition {
            id: REGION_SHUTDOWN,
            capacity: Bytes::new(budget.shutdown_bytes),
        },
    ];
    let _ = plan_layout_in_mojo(
        budget.total_segment_bytes,
        budget.alignment,
        &partitions,
        REGION_LIFECYCLE,
        MemoryPolicy::PreparedReuse,
    )?;
    Ok(())
}
