//! `effect_tracing_bridge` (`rlib`): Zero-HTTP Rust FFI bridge over
//! `crates/effect_tracing` and `crates/effect`.
//!
//! ZERO `#[global_allocator]`, ZERO `Box::new` FFI handles, and ZERO hardcoded default
//! capacities or span levels live here. Every span record, metadata buffer, open-addressed
//! span index, `PreparedTracePool`, `PreparedDiagnostics`, `FramePool`, and `TracingBridgeHandle`
//! node lives strictly inside the consumer's dedicated Mojo `Region[TracingSeg]` via
//! `MojoRegionAllocator`, sealed under `MemoryPolicy::PreparedReuse` immediately after startup.
//!
//! All span storage, span lifecycle, and prepared structured logging delegate directly to
//! `crates/effect_tracing::TracingBackend`:
//! - `TracingBackend::prepare(..., span_level)` hosts prepared spans inside `REGION_SPANS`.
//! - `TracingBackend::start_prepared_span` and `TracingBackend::finish_span` drive C-ABI span
//!   creation and retirement with zero global heap allocations.
//! - `TracingBackend::logger_prepared` hosts prepared logging inside `REGION_CONTROLS` +
//!   `PreparedTracePool` in `REGION_SPANS`.

pub use mojo_effect_bridge;

/// C-ABI structs, wire constants, decoders, and compile-time layout locks.
pub mod abi;
/// Exact lower-bound memory demand computation over `crates/effect_tracing`.
pub mod demand;
/// Built-in zero-allocation recording subscriber for contract verification.
pub mod recording;
/// Zero-allocation packed annotation wire decoder.
pub mod spans;

use crate::abi::{
    CTracingCapacity, CTracingDemand, CTracingMemoryReport, CTracingRecordingStats,
    CTracingSegmentBudget, TRACING_DISPATCH_CUSTOM, TRACING_DISPATCH_NONE,
    TRACING_DISPATCH_RECORDING_TEST, decode_log_level, decode_span_outcome,
};
use crate::demand::{
    REGION_CONTROLS, REGION_SPANS, compute_tracing_demand, control_frame_layout, validate_capacity,
    validate_segment_budget,
};
use crate::recording::{RecordingCounters, RecordingSubscriber};
use crate::spans::PackedAnnotations;
use core::ffi::c_void;
use core::num::NonZeroU64;
use core::time::Duration;
use effect::memory::{
    Bytes, FramePool, Memory, MemoryError, MemoryPolicy, MemoryReport, MemoryUsage, Partition,
    PreparedMemory, RegionAllocator, RegionId,
};
use effect::{
    Defect, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, LogLevel, Logger,
    PreparedDiagnostics, PreparedTraceAnnotations, PreparedTraceContext, PreparedTracePool,
    SharedAnnotations, SpanFinish, SpanId, SpanOutcome, TraceContext,
};
use effect_tracing::TracingBackend;
use mojo_effect_bridge::abi::{BridgeStatus, MojoAllocatorVTable, MojoSlice};
use mojo_effect_bridge::allocator::{
    VTableDropGuard, prepare_partitioned_segment, regional_as_mut, regional_as_ref,
    regional_from_raw, regional_into_raw, to_abi_usage,
};
use native_interop::catch_ffi;
use std::sync::Arc;

/// Memory owner held by `TracingBridgeHandle`, transitioning from `Prepared` to `Sealed`
/// immediately after placing `RegionalNode<TracingBridgeHandle>` in `REGION_CONTROLS`.
enum BridgeMemory {
    /// Unsealed preparation phase during startup.
    Prepared(PreparedMemory<'static>),
    /// Sealed runtime phase enforcing `MemoryPolicy::PreparedReuse`.
    Sealed(Memory<'static>),
    /// Closed transition sentinel.
    Closed,
}

impl BridgeMemory {
    /// Seal prepared memory in place so post-startup allocation attempts return `PreparedOnly`.
    fn seal_in_place(&mut self) {
        let prev = core::mem::replace(self, Self::Closed);
        *self = match prev {
            Self::Prepared(prepared) => Self::Sealed(prepared.seal()),
            Self::Sealed(sealed) => Self::Sealed(sealed),
            Self::Closed => Self::Closed,
        };
    }

    /// Borrow the sealed memory handle after startup completion.
    const fn as_sealed(&self) -> Option<&Memory<'static>> {
        match self {
            Self::Sealed(memory) => Some(memory),
            Self::Prepared(_) | Self::Closed => None,
        }
    }

    /// Read aggregate root control and partition storage accounting.
    const fn report(&self) -> Option<MemoryReport> {
        match self {
            Self::Prepared(memory) => Some(memory.report()),
            Self::Sealed(memory) => Some(memory.report()),
            Self::Closed => None,
        }
    }

    /// Read live per-region usage telemetry.
    fn usage(&self, region: RegionId) -> Result<MemoryUsage, MemoryError> {
        match self {
            Self::Prepared(memory) => memory.usage(region),
            Self::Sealed(memory) => memory.usage(region),
            Self::Closed => Err(MemoryError::Closed),
        }
    }
}

/// Zero-allocation disabled subscriber for `TRACING_DISPATCH_NONE`.
///
/// Unlike `tracing::Dispatch::none()` (`NoSubscriber`), returns `Interest::sometimes()` from
/// `register_callsite` so scoped dispatches never poison `tracing-core`'s process-wide callsite
/// cache with `Interest::never()` (and never receive `0xDEAD` span IDs when a sibling dispatch
/// cached `Interest::always()`).
struct DisabledSubscriber;

impl tracing::Subscriber for DisabledSubscriber {
    fn register_callsite(
        &self,
        _metadata: &'static tracing::Metadata<'static>,
    ) -> tracing::subscriber::Interest {
        tracing::subscriber::Interest::sometimes()
    }

    fn enabled(&self, _metadata: &tracing::Metadata<'_>) -> bool {
        false
    }

    fn new_span(&self, _span: &tracing::span::Attributes<'_>) -> tracing::span::Id {
        tracing::span::Id::from_u64(1)
    }

    fn record(&self, _span: &tracing::span::Id, _values: &tracing::span::Record<'_>) {}

    fn record_follows_from(&self, _span: &tracing::span::Id, _follows: &tracing::span::Id) {}

    fn event(&self, _event: &tracing::Event<'_>) {}

    fn enter(&self, _span: &tracing::span::Id) {}

    fn exit(&self, _span: &tracing::span::Id) {}
}

/// Pass-through redactor copying prepared annotations into the checked output snapshot.
pub(crate) fn copy_prepared_annotations(
    source: &PreparedTraceContext,
    output: &mut PreparedTraceAnnotations<'_>,
) -> Result<(), Defect> {
    for (key, value) in source.annotations() {
        output.push(key, value).map_err(Defect::from)?;
    }
    Ok(())
}

/// Map a `Defect` returned by `TracingBackend` back into its exact `BridgeStatus`.
const fn status_from_defect(defect: &Defect) -> BridgeStatus {
    match defect.memory_error() {
        Some(error) => BridgeStatus::from_memory(error),
        None => BridgeStatus::Defect,
    }
}

/// Owned Rust bridge handle backing Mojo's `RustTracingBackend` and composable with `effect_otel`.
#[derive(effect::EffectEnvironment)]
#[effect_environment(logger(get = logger))]
pub struct TracingBridgeHandle {
    // Drop order is critical: retire prepared `Logger`, `TracingBackend`,
    // `PreparedDiagnostics`, and `FramePool` BEFORE `memory` returns its backing slab to
    // the consumer's `MojoRegionAllocator`.
    logger: Logger,
    backend: TracingBackend,
    prepared_diagnostics: PreparedDiagnostics,
    controls: FramePool<'static>,
    memory: BridgeMemory,
    recording: Option<Arc<RecordingCounters>>,
    capacity: CTracingCapacity,
}

impl TracingBridgeHandle {
    /// Prepare a `TracingBridgeHandle` strictly inside the consumer's dedicated `Region[TracingSeg]`
    /// using a caller-supplied `tracing::Dispatch` (for example from `mpkgs/effect_otel`).
    ///
    /// Takes ownership of `vtable` and guarantees `drop_ctx` executes on both failure and drop.
    ///
    /// # Errors
    /// Returns `BridgeStatus` on invalid capacity, invalid `span_level`, insufficient segment
    /// budget, or allocator refusal.
    pub fn from_dispatch(
        vtable: MojoAllocatorVTable,
        budget: CTracingSegmentBudget,
        capacity: CTracingCapacity,
        dispatch: tracing::Dispatch,
    ) -> Result<Self, BridgeStatus> {
        let vt_guard = VTableDropGuard::new(vtable);
        let (mut handle, _handle_alloc) =
            Self::prepare_unsealed(vt_guard, budget, capacity, dispatch, None)?;
        handle.seal_memory();
        Ok(handle)
    }

    /// Prepare a `TracingBridgeHandle` with the built-in zero-allocation recording subscriber.
    ///
    /// # Errors
    /// Returns `BridgeStatus` on invalid capacity, invalid `span_level`, insufficient segment
    /// budget, or allocator refusal.
    pub fn from_recording_dispatch(
        vtable: MojoAllocatorVTable,
        budget: CTracingSegmentBudget,
        capacity: CTracingCapacity,
    ) -> Result<Self, BridgeStatus> {
        let vt_guard = VTableDropGuard::new(vtable);
        let (dispatch, counters) = RecordingSubscriber::new_dispatch();
        let (mut handle, _handle_alloc) =
            Self::prepare_unsealed(vt_guard, budget, capacity, dispatch, Some(counters))?;
        handle.seal_memory();
        Ok(handle)
    }

    /// Allocate a `TracingBridgeHandle` directly inside `REGION_CONTROLS` and seal its memory.
    fn create_raw(
        vt_guard: VTableDropGuard,
        budget: CTracingSegmentBudget,
        capacity: CTracingCapacity,
        dispatch: tracing::Dispatch,
        recording: Option<Arc<RecordingCounters>>,
    ) -> Result<*mut Self, BridgeStatus> {
        let (handle, handle_alloc) =
            Self::prepare_unsealed(vt_guard, budget, capacity, dispatch, recording)?;
        let raw = regional_into_raw(handle, handle_alloc, REGION_CONTROLS)
            .map_err(BridgeStatus::from_memory)?;
        // SAFETY: `raw` was just initialized by `regional_into_raw::<Self>` and is uniquely owned.
        if let Some(placed) = unsafe { regional_as_mut::<Self>(raw) } {
            placed.seal_memory();
        }
        Ok(raw.cast::<Self>())
    }

    /// Validate configuration and provision all partitions, `TracingBackend`, and prepared `Logger`.
    fn prepare_unsealed(
        vt_guard: VTableDropGuard,
        budget: CTracingSegmentBudget,
        capacity: CTracingCapacity,
        dispatch: tracing::Dispatch,
        recording: Option<Arc<RecordingCounters>>,
    ) -> Result<(Self, RegionAllocator<'static>), BridgeStatus> {
        let valid = validate_capacity(&capacity)?;
        let floor = compute_tracing_demand(&capacity)?;
        validate_segment_budget(&budget, &floor).map_err(BridgeStatus::from_memory)?;

        let partitions = [
            Partition {
                id: REGION_CONTROLS,
                capacity: Bytes::new(budget.controls_bytes),
            },
            Partition {
                id: REGION_SPANS,
                capacity: Bytes::new(budget.spans_bytes),
            },
        ];
        let owned_vtable = vt_guard.disarm();
        let memory = prepare_partitioned_segment(
            owned_vtable,
            budget.total_segment_bytes,
            budget.alignment,
            &partitions,
            REGION_CONTROLS,
            MemoryPolicy::PreparedReuse,
        )
        .map_err(BridgeStatus::from_memory)?;

        let frame_layout = control_frame_layout().map_err(BridgeStatus::from_memory)?;
        let controls = memory
            .frames(REGION_CONTROLS, capacity.controls_frames, frame_layout)
            .map_err(BridgeStatus::from_memory)?;

        let prepared_diagnostics = PreparedDiagnostics::prepare(
            &memory,
            REGION_CONTROLS,
            valid.diagnostics,
            DiagnosticOverflow::DiscardOldest,
        )
        .map_err(BridgeStatus::from_memory)?;
        let diagnostics = Diagnostics::new(
            DiagnosticCapacity::Bounded(valid.diagnostics.entries),
            DiagnosticOverflow::DiscardOldest,
        );

        let backend = TracingBackend::prepare(
            dispatch,
            &controls,
            &memory,
            REGION_SPANS,
            valid.prepared,
            diagnostics,
            valid.span_level,
        )
        .map_err(BridgeStatus::from_memory)?
        .with_prepared_diagnostics(
            prepared_diagnostics
                .try_clone()
                .map_err(BridgeStatus::from_memory)?,
        );

        let trace_pool = PreparedTracePool::prepare(&memory, REGION_SPANS, valid.trace_pool)
            .map_err(BridgeStatus::from_memory)?;
        let logger = backend
            .logger_prepared(LogLevel::Debug, trace_pool, copy_prepared_annotations)
            .map_err(BridgeStatus::from_memory)?;

        let handle_alloc = memory
            .allocator(REGION_CONTROLS)
            .map_err(BridgeStatus::from_memory)?;

        Ok((
            Self {
                logger,
                backend,
                prepared_diagnostics,
                controls,
                memory: BridgeMemory::Prepared(memory),
                recording,
                capacity,
            },
            handle_alloc,
        ))
    }

    /// Transition backing memory from `Prepared` to `Sealed`.
    fn seal_memory(&mut self) {
        self.memory.seal_in_place();
    }

    /// Borrow the underlying `effect_tracing::TracingBackend` (for Rust / `effect_otel`).
    #[must_use]
    pub const fn backend(&self) -> &TracingBackend {
        &self.backend
    }

    /// Borrow the prepared `effect::Logger` backed by `PreparedTracePool` + `PreparedDiagnostics`.
    #[must_use]
    pub const fn logger(&self) -> &Logger {
        &self.logger
    }

    /// Borrow the regional `PreparedDiagnostics` sink attached to both `TracingBackend` and `Logger`.
    #[must_use]
    pub const fn prepared_diagnostics(&self) -> &PreparedDiagnostics {
        &self.prepared_diagnostics
    }

    /// Borrow the regional control `FramePool<'static>`.
    #[must_use]
    pub const fn controls(&self) -> &FramePool<'static> {
        &self.controls
    }

    /// Borrow the sealed regional `Memory<'static>`.
    #[must_use]
    pub const fn memory(&self) -> Option<&Memory<'static>> {
        self.memory.as_sealed()
    }

    /// Borrow the active `tracing::Dispatch`.
    #[must_use]
    pub const fn dispatch(&self) -> &tracing::Dispatch {
        self.backend.dispatch()
    }

    /// Return the capacity envelope configured at creation.
    #[must_use]
    pub const fn capacity(&self) -> CTracingCapacity {
        self.capacity
    }

    /// Total active spans currently tracked by `TracingBackend`.
    #[must_use]
    pub fn active_spans(&self) -> usize {
        self.backend.active()
    }

    /// Start one span directly through `TracingBackend::start_prepared_span`.
    ///
    /// # Errors
    /// Propagates `BridgeStatus` on capacity/layout/UTF-8 refusal.
    pub fn start_span(
        &self,
        name: &str,
        parent_id: u64,
        packed_annotations: &[u8],
        started_ns: u64,
    ) -> Result<Option<NonZeroU64>, BridgeStatus> {
        if name.len() > self.capacity.name_bytes {
            return Err(BridgeStatus::MemoryTooLarge);
        }
        let parsed = PackedAnnotations::parse(
            packed_annotations,
            self.capacity.annotations,
            self.capacity.annotation_bytes,
        )?;
        let parent_span = NonZeroU64::new(parent_id).map(|id| SpanId::from_u64(id.get()));
        let parent_str = parent_span.as_ref().map(SpanId::as_str);
        match self.backend.start_prepared_span(
            name,
            parent_str,
            Duration::from_nanos(started_ns),
            |output| {
                for (key, value) in parsed.iter() {
                    output.push(key, value).map_err(Defect::from)?;
                }
                Ok(())
            },
        ) {
            Ok(Some(span_id)) => span_id
                .as_str()
                .parse::<NonZeroU64>()
                .map(Some)
                .map_err(|_| BridgeStatus::Defect),
            Ok(None) => Ok(None),
            Err(defect) => Err(status_from_defect(&defect)),
        }
    }

    /// Finish and retire a live span directly through `TracingBackend::finish_span`.
    #[must_use]
    pub fn finish_span(
        &self,
        span_id: u64,
        outcome: SpanOutcome,
        cleanup_failed: bool,
        finished_ns: u64,
    ) -> BridgeStatus {
        let Some(key) = NonZeroU64::new(span_id) else {
            return BridgeStatus::Invalid;
        };
        let info = SpanFinish {
            id: SpanId::from_u64(key.get()),
            outcome,
            cleanup_failed,
            time: Duration::from_nanos(finished_ns),
        };
        match self.backend.finish_span(&info) {
            Ok(()) => BridgeStatus::Ok,
            Err(defect) => status_from_defect(&defect),
        }
    }

    /// Emit one structured log event through `TracingBackend::logger_prepared` + `PreparedTracePool`.
    #[must_use]
    pub fn emit_log(
        &self,
        level: LogLevel,
        message: &str,
        parent_span_id: u64,
        packed_annotations: &[u8],
    ) -> BridgeStatus {
        let parsed = match PackedAnnotations::parse(
            packed_annotations,
            self.capacity.annotations,
            self.capacity.annotation_bytes,
        ) {
            Ok(parsed) => parsed,
            Err(status) => return status,
        };
        let inherited = NonZeroU64::new(parent_span_id).map(|id| TraceContext {
            annotations: SharedAnnotations::Empty,
            span: Some(SpanId::from_u64(id.get())),
        });
        match parsed.with_pairs(|pairs| {
            self.logger
                .emit_prepared(level, message, inherited.as_ref(), pairs)
        }) {
            Ok(Ok(())) => BridgeStatus::Ok,
            Ok(Err(error)) => BridgeStatus::from_memory(error),
            Err(status) => status,
        }
    }

    /// Snapshot per-partition memory usage and live span/control counters.
    #[must_use]
    pub fn memory_report(&self) -> CTracingMemoryReport {
        let Some(rep) = self.memory.report() else {
            return CTracingMemoryReport::default();
        };
        let spans = self.memory.usage(REGION_SPANS).map_or_default(to_abi_usage);
        let controls = self
            .memory
            .usage(REGION_CONTROLS)
            .map_or_default(to_abi_usage);
        CTracingMemoryReport {
            committed_bytes: rep.committed.get(),
            root_control_bytes: rep.control.get(),
            partition_storage_bytes: rep.partition_storage.get(),
            spans,
            controls,
            active_spans: self.active_spans(),
            active_control_frames: self.controls.active(),
        }
    }

    /// Return recording subscriber statistics when constructed with `TRACING_DISPATCH_RECORDING_TEST`.
    #[must_use]
    pub fn recording_stats(&self) -> Option<CTracingRecordingStats> {
        self.recording.as_ref().map(|counters| counters.snapshot())
    }
}

// ---------------------------------------------------------------------------
// C-ABI Entry Points
// ---------------------------------------------------------------------------

/// Compute exact checked lower-bound memory demand for `capacity`.
///
/// # Safety
/// `capacity` and `out_demand` must be valid non-null, properly aligned pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_tracing_query_demand(
    capacity: *const CTracingCapacity,
    out_demand: *mut CTracingDemand,
) -> i32 {
    catch_ffi(|| {
        if capacity.is_null() || out_demand.is_null() {
            return Ok(BridgeStatus::Invalid.as_i32());
        }
        // SAFETY: validated non-null C-ABI pointers.
        let cap = unsafe { &*capacity };
        match compute_tracing_demand(cap) {
            Ok(demand) => {
                // SAFETY: caller supplied writable `out_demand`.
                unsafe { out_demand.write(demand) };
                Ok(BridgeStatus::Ok.as_i32())
            }
            Err(status) => Ok(status.as_i32()),
        }
    })
    .unwrap_or(BridgeStatus::Defect.as_i32())
}

/// Create a `TracingBridgeHandle` strictly inside the consumer's dedicated `Region[TracingSeg]`.
///
/// Ownership of `allocator` transfers into this call; `allocator->drop_ctx` is guaranteed to run
/// on both failure and subsequent `effect_tracing_backend_destroy`. The returned handle itself
/// resides inside `tracing.controls` via `regional_into_raw` (zero global-heap `Box::new`).
///
/// # Safety
/// `allocator`, `budget`, and `capacity` must be valid non-null pointers. When
/// `dispatch_kind == TRACING_DISPATCH_CUSTOM`, `custom_dispatch` must point to a live
/// `tracing::Dispatch` valid for the duration of this call (it is cloned internally).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_tracing_backend_create(
    allocator: *const MojoAllocatorVTable,
    budget: *const CTracingSegmentBudget,
    capacity: *const CTracingCapacity,
    dispatch_kind: u8,
    custom_dispatch: *const c_void,
    out_status: *mut i32,
) -> *mut TracingBridgeHandle {
    let write_status = |st: BridgeStatus| {
        if !out_status.is_null() {
            // SAFETY: caller supplied writable `out_status`.
            unsafe { out_status.write(st.as_i32()) };
        }
    };
    catch_ffi(|| {
        if allocator.is_null() {
            write_status(BridgeStatus::Invalid);
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: validated non-null allocator vtable; guard ensures `drop_ctx` runs on error.
        let vt_guard = VTableDropGuard::new(unsafe { *allocator });
        if budget.is_null() || capacity.is_null() {
            write_status(BridgeStatus::Invalid);
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: validated non-null pointers.
        let (seg_budget, cap) = unsafe { (*budget, *capacity) };
        let (dispatch, recording) = match dispatch_kind {
            TRACING_DISPATCH_NONE => (tracing::Dispatch::new(DisabledSubscriber), None),
            TRACING_DISPATCH_RECORDING_TEST => {
                let (dispatch, counters) = RecordingSubscriber::new_dispatch();
                (dispatch, Some(counters))
            }
            TRACING_DISPATCH_CUSTOM => {
                if custom_dispatch.is_null() {
                    write_status(BridgeStatus::Invalid);
                    return Ok(core::ptr::null_mut());
                }
                // SAFETY: caller guarantees `custom_dispatch` points to a valid `tracing::Dispatch`.
                let dispatch = unsafe { (&*custom_dispatch.cast::<tracing::Dispatch>()).clone() };
                (dispatch, None)
            }
            _ => {
                write_status(BridgeStatus::Invalid);
                return Ok(core::ptr::null_mut());
            }
        };
        match TracingBridgeHandle::create_raw(vt_guard, seg_budget, cap, dispatch, recording) {
            Ok(handle) => {
                write_status(BridgeStatus::Ok);
                Ok(handle)
            }
            Err(status) => {
                write_status(status);
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        write_status(BridgeStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Destroy a `TracingBridgeHandle`, retiring all spans and returning 100% of backing bytes.
///
/// # Safety
/// `handle` must be null or a unique pointer returned by `effect_tracing_backend_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_tracing_backend_destroy(handle: *mut TracingBridgeHandle) {
    let _ = catch_ffi(|| {
        if !handle.is_null() {
            // SAFETY: caller transfers sole ownership of the regional `TracingBridgeHandle`.
            drop(unsafe { regional_from_raw::<TracingBridgeHandle>(handle.cast()) });
        }
        Ok(())
    });
}

/// Start a native span in one C-ABI call with packed `[key_len][key][val_len][val]` annotations.
///
/// # Safety
/// `handle`, `name`, `packed_annotations`, and `out_span_id` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_tracing_span_start(
    handle: *const TracingBridgeHandle,
    name: *const MojoSlice,
    parent_span_id: u64,
    packed_annotations: *const MojoSlice,
    started_ns: u64,
    out_span_id: *mut u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `handle` is live or null.
        let Some(bridge) = (unsafe { regional_as_ref::<TracingBridgeHandle>(handle.cast()) })
        else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        if name.is_null() || packed_annotations.is_null() || out_span_id.is_null() {
            return Ok(BridgeStatus::Invalid.as_i32());
        }
        // SAFETY: validated non-null pointers.
        let name_slice = unsafe { *name };
        let ann_slice = unsafe { *packed_annotations };
        let Some(name_bytes) = (unsafe { name_slice.as_bytes() }) else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        let Ok(name_str) = core::str::from_utf8(name_bytes) else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        let Some(ann_bytes) = (unsafe { ann_slice.as_bytes() }) else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        match bridge.start_span(name_str, parent_span_id, ann_bytes, started_ns) {
            Ok(Some(id)) => {
                // SAFETY: caller supplied writable `out_span_id`.
                unsafe { out_span_id.write(id.get()) };
                Ok(BridgeStatus::Ok.as_i32())
            }
            Ok(None) => {
                // SAFETY: caller supplied writable `out_span_id`.
                unsafe { out_span_id.write(0) };
                Ok(BridgeStatus::Ok.as_i32())
            }
            Err(status) => {
                // SAFETY: caller supplied writable `out_span_id`.
                unsafe { out_span_id.write(0) };
                Ok(status.as_i32())
            }
        }
    })
    .unwrap_or(BridgeStatus::Defect.as_i32())
}

/// Finish and retire a native span started via `effect_tracing_span_start`.
///
/// # Safety
/// `handle` must be a valid non-null pointer returned by `effect_tracing_backend_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_tracing_span_finish(
    handle: *const TracingBridgeHandle,
    span_id: u64,
    outcome_code: u8,
    cleanup_failed: u8,
    finished_ns: u64,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `handle` is live or null.
        let Some(bridge) = (unsafe { regional_as_ref::<TracingBridgeHandle>(handle.cast()) })
        else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        let Some(outcome) = decode_span_outcome(outcome_code) else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        Ok(bridge
            .finish_span(span_id, outcome, cleanup_failed != 0, finished_ns)
            .as_i32())
    })
    .unwrap_or(BridgeStatus::Defect.as_i32())
}

/// Emit a structured log event in one C-ABI call with packed annotations.
///
/// # Safety
/// `handle`, `message`, and `packed_annotations` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_tracing_log_emit(
    handle: *const TracingBridgeHandle,
    level_code: u8,
    message: *const MojoSlice,
    parent_span_id: u64,
    packed_annotations: *const MojoSlice,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `handle` is live or null.
        let Some(bridge) = (unsafe { regional_as_ref::<TracingBridgeHandle>(handle.cast()) })
        else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        if message.is_null() || packed_annotations.is_null() {
            return Ok(BridgeStatus::Invalid.as_i32());
        }
        let Some(level) = decode_log_level(level_code) else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        // SAFETY: validated non-null pointers.
        let msg_slice = unsafe { *message };
        let ann_slice = unsafe { *packed_annotations };
        let Some(msg_bytes) = (unsafe { msg_slice.as_bytes() }) else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        let Ok(msg_str) = core::str::from_utf8(msg_bytes) else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        let Some(ann_bytes) = (unsafe { ann_slice.as_bytes() }) else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        Ok(bridge
            .emit_log(level, msg_str, parent_span_id, ann_bytes)
            .as_i32())
    })
    .unwrap_or(BridgeStatus::Defect.as_i32())
}

/// Return currently active span count (`0` when handle is null or all spans retired).
///
/// # Safety
/// `handle` must be null or a valid pointer returned by `effect_tracing_backend_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_tracing_active_spans(handle: *const TracingBridgeHandle) -> usize {
    catch_ffi(|| {
        // SAFETY: caller guarantees `handle` is live or null.
        let Some(bridge) = (unsafe { regional_as_ref::<TracingBridgeHandle>(handle.cast()) })
        else {
            return Ok(0);
        };
        Ok(bridge.active_spans())
    })
    .unwrap_or(0)
}

/// Snapshot live regional memory usage and active span/control counters.
///
/// # Safety
/// `handle` and `out_report` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_tracing_memory_usage(
    handle: *const TracingBridgeHandle,
    out_report: *mut CTracingMemoryReport,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `handle` is live or null.
        let Some(bridge) = (unsafe { regional_as_ref::<TracingBridgeHandle>(handle.cast()) })
        else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        if out_report.is_null() {
            return Ok(BridgeStatus::Invalid.as_i32());
        }
        let report = bridge.memory_report();
        // SAFETY: caller supplied writable `out_report`.
        unsafe { out_report.write(report) };
        Ok(BridgeStatus::Ok.as_i32())
    })
    .unwrap_or(BridgeStatus::Defect.as_i32())
}

/// Read counters from the built-in recording test subscriber.
///
/// Returns `BridgeStatus::Invalid` if the handle was not created with `TRACING_DISPATCH_RECORDING_TEST`.
///
/// # Safety
/// `handle` and `out_stats` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_tracing_recording_stats(
    handle: *const TracingBridgeHandle,
    out_stats: *mut CTracingRecordingStats,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `handle` is live or null.
        let Some(bridge) = (unsafe { regional_as_ref::<TracingBridgeHandle>(handle.cast()) })
        else {
            return Ok(BridgeStatus::Invalid.as_i32());
        };
        if out_stats.is_null() {
            return Ok(BridgeStatus::Invalid.as_i32());
        }
        bridge.recording_stats().map_or_else(
            || Ok(BridgeStatus::Invalid.as_i32()),
            |stats| {
                // SAFETY: caller supplied writable `out_stats`.
                unsafe { out_stats.write(stats) };
                Ok(BridgeStatus::Ok.as_i32())
            },
        )
    })
    .unwrap_or(BridgeStatus::Defect.as_i32())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::abi::{
        TRACING_LEVEL_DEBUG, TRACING_LEVEL_ERROR, TRACING_LEVEL_INFO, TRACING_LEVEL_WARN,
        TRACING_OUTCOME_ABANDONED, TRACING_OUTCOME_DEFECTED, TRACING_OUTCOME_FAILED,
        TRACING_OUTCOME_INTERRUPTED, TRACING_OUTCOME_SUCCEEDED, TRACING_SPAN_LEVEL_DEBUG,
        TRACING_SPAN_LEVEL_ERROR, TRACING_SPAN_LEVEL_INFO, TRACING_SPAN_LEVEL_TRACE,
        TRACING_SPAN_LEVEL_WARN, decode_span_level,
    };
    use std::alloc::{Layout, alloc, dealloc};
    use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, AtomicUsize, Ordering};

    /// Test-only fake Mojo region segment tracking active bytes and allocation/deallocation balance.
    struct FakeMojoSeg {
        budget: usize,
        active_bytes: AtomicUsize,
        alloc_count: AtomicUsize,
        dealloc_count: AtomicUsize,
        dropped: Arc<AtomicBool>,
    }

    /// Test allocator callback enforcing `FakeMojoSeg::budget`.
    unsafe extern "C" fn fake_alloc(
        ctx: *mut c_void,
        size: usize,
        align: usize,
        out_err: *mut i32,
    ) -> *mut u8 {
        // SAFETY: `ctx` points to live `FakeMojoSeg`.
        let seg = unsafe { &*ctx.cast::<FakeMojoSeg>() };
        let prev = seg.active_bytes.fetch_add(size, Ordering::AcqRel);
        if prev.saturating_add(size) > seg.budget {
            seg.active_bytes.fetch_sub(size, Ordering::AcqRel);
            if !out_err.is_null() {
                unsafe { out_err.write(BridgeStatus::MemoryBudget.as_i32()) };
            }
            return core::ptr::null_mut();
        }
        let Ok(layout) = Layout::from_size_align(size, align) else {
            seg.active_bytes.fetch_sub(size, Ordering::AcqRel);
            if !out_err.is_null() {
                unsafe { out_err.write(BridgeStatus::Invalid.as_i32()) };
            }
            return core::ptr::null_mut();
        };
        seg.alloc_count.fetch_add(1, Ordering::SeqCst);
        // SAFETY: `size > 0` ensured by `MojoRegionAllocator` and `layout` is valid.
        unsafe { alloc(layout) }
    }

    /// Test deallocator callback verifying slab release.
    unsafe extern "C" fn fake_dealloc(ctx: *mut c_void, ptr: *mut u8, size: usize, align: usize) {
        // SAFETY: `ctx` points to live `FakeMojoSeg`.
        let seg = unsafe { &*ctx.cast::<FakeMojoSeg>() };
        if let Ok(layout) = Layout::from_size_align(size, align) {
            // SAFETY: `ptr` was allocated with `layout`.
            unsafe { dealloc(ptr, layout) };
        }
        seg.dealloc_count.fetch_add(1, Ordering::SeqCst);
        seg.active_bytes.fetch_sub(size, Ordering::AcqRel);
    }

    /// Test drop callback asserting zero leaked slabs or bytes.
    unsafe extern "C" fn fake_drop_ctx(ctx: *mut c_void) {
        if !ctx.is_null() {
            // SAFETY: sole owner transferred via `Box::into_raw`.
            let seg = unsafe { Box::from_raw(ctx.cast::<FakeMojoSeg>()) };
            assert_eq!(seg.active_bytes.load(Ordering::SeqCst), 0);
            assert_eq!(
                seg.alloc_count.load(Ordering::SeqCst),
                seg.dealloc_count.load(Ordering::SeqCst)
            );
            seg.dropped.store(true, Ordering::Release);
        }
    }

    /// Build a bounded fake Mojo allocator vtable and completion flag.
    fn make_vtable(budget: usize) -> (MojoAllocatorVTable, Arc<AtomicBool>) {
        let dropped = Arc::new(AtomicBool::new(false));
        let seg = Box::new(FakeMojoSeg {
            budget,
            active_bytes: AtomicUsize::new(0),
            alloc_count: AtomicUsize::new(0),
            dealloc_count: AtomicUsize::new(0),
            dropped: Arc::clone(&dropped),
        });
        let vtable = MojoAllocatorVTable {
            ctx: Box::into_raw(seg).cast::<c_void>(),
            allocate: fake_alloc,
            deallocate: fake_dealloc,
            drop_ctx: fake_drop_ctx,
        };
        (vtable, dropped)
    }

    /// Construct a valid baseline `CTracingCapacity` with explicit consumer dimensions.
    const fn test_capacity(
        spans: usize,
        name_bytes: usize,
        annotations: usize,
        annotation_bytes: usize,
        controls_frames: usize,
    ) -> CTracingCapacity {
        CTracingCapacity {
            spans,
            name_bytes,
            annotations,
            annotation_bytes,
            controls_frames,
            diagnostic_entries: 16,
            diagnostic_message_bytes: 256,
            diagnostic_snapshots: 1,
            span_level: TRACING_SPAN_LEVEL_INFO,
            pad0: 0,
            pad1: 0,
            pad2: 0,
        }
    }

    /// Pack key-value pairs into `[key_len][key][val_len][val]` wire bytes.
    fn pack_pairs(pairs: &[(&str, &str)]) -> Vec<u8> {
        let mut out = Vec::new();
        for &(k, v) in pairs {
            out.extend_from_slice(&k.len().to_ne_bytes());
            out.extend_from_slice(k.as_bytes());
            out.extend_from_slice(&v.len().to_ne_bytes());
            out.extend_from_slice(v.as_bytes());
        }
        out
    }

    /// Query exact demand floor and build matching `CTracingSegmentBudget`.
    fn exact_budget(cap: &CTracingCapacity) -> (CTracingDemand, CTracingSegmentBudget) {
        let mut demand = CTracingDemand::default();
        let rc = unsafe { effect_tracing_query_demand(cap, &raw mut demand) };
        assert_eq!(rc, BridgeStatus::Ok.as_i32());
        let budget = CTracingSegmentBudget {
            total_segment_bytes: demand.min_total_bytes,
            alignment: demand.required_alignment,
            spans_bytes: demand.min_spans_bytes,
            controls_bytes: demand.min_controls_bytes,
        };
        (demand, budget)
    }

    /// Minimal test subscriber recording the wire code of the last span level created.
    struct LevelCaptureSubscriber {
        last_level: Arc<AtomicU8>,
        next_id: AtomicU64,
    }

    impl tracing::Subscriber for LevelCaptureSubscriber {
        fn register_callsite(
            &self,
            _metadata: &'static tracing::Metadata<'static>,
        ) -> tracing::subscriber::Interest {
            tracing::subscriber::Interest::sometimes()
        }

        fn enabled(&self, _metadata: &tracing::Metadata<'_>) -> bool {
            true
        }

        fn new_span(&self, span: &tracing::span::Attributes<'_>) -> tracing::span::Id {
            let code = match *span.metadata().level() {
                tracing::Level::TRACE => TRACING_SPAN_LEVEL_TRACE,
                tracing::Level::DEBUG => TRACING_SPAN_LEVEL_DEBUG,
                tracing::Level::INFO => TRACING_SPAN_LEVEL_INFO,
                tracing::Level::WARN => TRACING_SPAN_LEVEL_WARN,
                tracing::Level::ERROR => TRACING_SPAN_LEVEL_ERROR,
            };
            self.last_level.store(code, Ordering::SeqCst);
            let id = self.next_id.fetch_add(1, Ordering::SeqCst) + 1;
            tracing::span::Id::from_u64(id)
        }

        fn record(&self, _span: &tracing::span::Id, _values: &tracing::span::Record<'_>) {}

        fn record_follows_from(&self, _span: &tracing::span::Id, _follows: &tracing::span::Id) {}

        fn event(&self, _event: &tracing::Event<'_>) {}

        fn enter(&self, _span: &tracing::span::Id) {}

        fn exit(&self, _span: &tracing::span::Id) {}
    }

    #[test]
    fn demand_validates_capacity_and_matches_exact_minimum_creation() {
        let bad_zero_spans = test_capacity(0, 64, 4, 256, 4);
        let mut demand = CTracingDemand::default();
        let rc = unsafe { effect_tracing_query_demand(&raw const bad_zero_spans, &raw mut demand) };
        assert_eq!(rc, BridgeStatus::Invalid.as_i32());

        let bad_zero_ann_bytes = test_capacity(8, 64, 2, 0, 4);
        let rc2 =
            unsafe { effect_tracing_query_demand(&raw const bad_zero_ann_bytes, &raw mut demand) };
        assert_eq!(rc2, BridgeStatus::Invalid.as_i32());

        let mut bad_diag = test_capacity(8, 64, 2, 128, 4);
        bad_diag.diagnostic_entries = 0;
        assert_eq!(
            unsafe { effect_tracing_query_demand(&raw const bad_diag, &raw mut demand) },
            BridgeStatus::Invalid.as_i32()
        );

        let mut bad_level_zero = test_capacity(8, 64, 2, 128, 4);
        bad_level_zero.span_level = 0;
        assert_eq!(
            unsafe { effect_tracing_query_demand(&raw const bad_level_zero, &raw mut demand) },
            BridgeStatus::Config.as_i32()
        );

        let mut bad_level_high = test_capacity(8, 64, 2, 128, 4);
        bad_level_high.span_level = TRACING_SPAN_LEVEL_ERROR + 1;
        assert_eq!(
            unsafe { effect_tracing_query_demand(&raw const bad_level_high, &raw mut demand) },
            BridgeStatus::Config.as_i32()
        );

        let cap = test_capacity(16, 64, 4, 256, 4);
        let (demand, budget) = exact_budget(&cap);
        assert!(demand.min_total_bytes >= demand.min_spans_bytes + demand.min_controls_bytes);
        assert!(demand.required_alignment >= 64);

        let (vt, dropped) = make_vtable(demand.min_total_bytes);
        let mut status = -1;
        let handle = unsafe {
            effect_tracing_backend_create(
                &raw const vt,
                &raw const budget,
                &raw const cap,
                TRACING_DISPATCH_RECORDING_TEST,
                core::ptr::null(),
                &raw mut status,
            )
        };
        assert_eq!(status, BridgeStatus::Ok.as_i32());
        assert!(!handle.is_null());

        let bridge_ref = unsafe { regional_as_ref::<TracingBridgeHandle>(handle.cast()) };
        assert!(bridge_ref.is_some());
        if let Some(bridge) = bridge_ref {
            assert_eq!(bridge.backend().span_level(), tracing::Level::INFO);
            assert!(bridge.memory().is_some());
            if let Some(sealed) = bridge.memory() {
                assert_eq!(
                    sealed.allocator(REGION_SPANS).err(),
                    Some(MemoryError::PreparedOnly)
                );
            }
            assert!(
                bridge
                    .prepared_diagnostics()
                    .try_drain()
                    .is_ok_and(|s| s.entries().is_empty())
            );
        }

        unsafe { effect_tracing_backend_destroy(handle) };
        assert!(dropped.load(Ordering::Acquire));
    }

    #[test]
    fn explicit_span_level_propagates_to_emitted_native_spans() {
        for (code, expected) in [
            (TRACING_SPAN_LEVEL_TRACE, tracing::Level::TRACE),
            (TRACING_SPAN_LEVEL_DEBUG, tracing::Level::DEBUG),
            (TRACING_SPAN_LEVEL_INFO, tracing::Level::INFO),
            (TRACING_SPAN_LEVEL_WARN, tracing::Level::WARN),
            (TRACING_SPAN_LEVEL_ERROR, tracing::Level::ERROR),
        ] {
            let mut cap = test_capacity(2, 32, 1, 64, 2);
            cap.span_level = code;
            let (demand, budget) = exact_budget(&cap);
            let (vt, dropped) = make_vtable(demand.min_total_bytes);
            let observed = Arc::new(AtomicU8::new(0));
            let dispatch = tracing::Dispatch::new(LevelCaptureSubscriber {
                last_level: Arc::clone(&observed),
                next_id: AtomicU64::new(0),
            });
            let handle = TracingBridgeHandle::from_dispatch(vt, budget, cap, dispatch);
            assert!(handle.is_ok());
            if let Ok(bridge) = handle {
                assert_eq!(bridge.backend().span_level(), expected);
                let sid = bridge.start_span("level.probe", 0, &[], 1);
                assert!(matches!(sid, Ok(Some(_))));
                assert_eq!(observed.load(Ordering::SeqCst), code);
                if let Ok(Some(id)) = sid {
                    assert_eq!(
                        bridge.finish_span(id.get(), SpanOutcome::Succeeded, false, 2),
                        BridgeStatus::Ok
                    );
                }
            }
            assert!(dropped.load(Ordering::Acquire));
        }
    }

    #[test]
    fn minimal_zero_annotation_capacity_and_non_doubled_spans_demand() {
        let min_cap = test_capacity(1, 16, 0, 0, 2);
        let (min_demand, min_budget) = exact_budget(&min_cap);
        let (vt, dropped) = make_vtable(min_demand.min_total_bytes);
        let mut status = -1;
        let handle = unsafe {
            effect_tracing_backend_create(
                &raw const vt,
                &raw const min_budget,
                &raw const min_cap,
                TRACING_DISPATCH_NONE,
                core::ptr::null(),
                &raw mut status,
            )
        };
        assert_eq!(status, BridgeStatus::Ok.as_i32());
        assert!(!handle.is_null());

        let mut recorded = CTracingRecordingStats::default();
        assert_eq!(
            unsafe { effect_tracing_recording_stats(handle, &raw mut recorded) },
            BridgeStatus::Invalid.as_i32()
        );

        let name = MojoSlice::from_bytes(b"op");
        let msg = MojoSlice::from_bytes(b"hi");
        let empty = MojoSlice::empty();
        let mut sid = 0u64;
        assert_eq!(
            unsafe {
                effect_tracing_span_start(
                    handle,
                    &raw const name,
                    0,
                    &raw const empty,
                    1,
                    &raw mut sid,
                )
            },
            BridgeStatus::Ok.as_i32()
        );
        assert_eq!(sid, 0);
        assert_eq!(
            unsafe {
                effect_tracing_log_emit(
                    handle,
                    TRACING_LEVEL_INFO,
                    &raw const msg,
                    0,
                    &raw const empty,
                )
            },
            BridgeStatus::Ok.as_i32()
        );

        unsafe { effect_tracing_backend_destroy(handle) };
        assert!(dropped.load(Ordering::Acquire));

        let large_cap = test_capacity(64, 128, 4, 512, 2);
        let (large_demand, _) = exact_budget(&large_cap);
        let single_payload = 64 * (128 + 512);
        assert!(
            large_demand.min_spans_bytes < single_payload * 2,
            "REGION_SPANS must not duplicate span storage"
        );
    }

    #[test]
    fn undersized_segment_refuses_cleanly_and_reclaims_allocator_ctx() {
        let cap = test_capacity(16, 64, 4, 256, 4);
        let (demand, exact_budget) = exact_budget(&cap);

        let too_small_budget = CTracingSegmentBudget {
            total_segment_bytes: demand.min_total_bytes - 4096,
            alignment: demand.required_alignment,
            spans_bytes: demand.min_spans_bytes,
            controls_bytes: demand.min_controls_bytes,
        };
        let (vt1, dropped1) = make_vtable(demand.min_total_bytes);
        let mut status = 0;
        let h1 = unsafe {
            effect_tracing_backend_create(
                &raw const vt1,
                &raw const too_small_budget,
                &raw const cap,
                TRACING_DISPATCH_NONE,
                core::ptr::null(),
                &raw mut status,
            )
        };
        assert!(h1.is_null());
        assert_eq!(status, BridgeStatus::MemoryBudget.as_i32());
        assert!(dropped1.load(Ordering::Acquire));

        let (vt2, dropped2) = make_vtable(4096);
        let mut status2 = 0;
        let h2 = unsafe {
            effect_tracing_backend_create(
                &raw const vt2,
                &raw const exact_budget,
                &raw const cap,
                TRACING_DISPATCH_NONE,
                core::ptr::null(),
                &raw mut status2,
            )
        };
        assert!(h2.is_null());
        assert_eq!(status2, BridgeStatus::MemoryBudget.as_i32());
        assert!(dropped2.load(Ordering::Acquire));
    }

    /// Start parent + child spans, verify slot exhaustion (`MemoryNoSlot`), emit a correlated log,
    /// and finish both spans while asserting active-span counts at each transition.
    fn exercise_nested_spans_and_log(handle: *const TracingBridgeHandle) {
        let packed = pack_pairs(&[("service", "orders"), ("tier", "gold")]);
        let name_parent = MojoSlice::from_bytes(b"http.request");
        let ann_slice = MojoSlice::from_bytes(&packed);
        let mut parent_id = 0u64;
        assert_eq!(
            unsafe {
                effect_tracing_span_start(
                    handle,
                    &raw const name_parent,
                    0,
                    &raw const ann_slice,
                    1000,
                    &raw mut parent_id,
                )
            },
            BridgeStatus::Ok.as_i32()
        );
        assert_ne!(parent_id, 0);
        assert_eq!(unsafe { effect_tracing_active_spans(handle) }, 1);

        let name_child = MojoSlice::from_bytes(b"db.query");
        let empty_ann = MojoSlice::empty();
        let mut child_id = 0u64;
        assert_eq!(
            unsafe {
                effect_tracing_span_start(
                    handle,
                    &raw const name_child,
                    parent_id,
                    &raw const empty_ann,
                    2000,
                    &raw mut child_id,
                )
            },
            BridgeStatus::Ok.as_i32()
        );
        assert_ne!(child_id, 0);
        assert_ne!(child_id, parent_id);
        assert_eq!(unsafe { effect_tracing_active_spans(handle) }, 2);

        let mut refused_id = 99u64;
        assert_eq!(
            unsafe {
                effect_tracing_span_start(
                    handle,
                    &raw const name_child,
                    parent_id,
                    &raw const empty_ann,
                    3000,
                    &raw mut refused_id,
                )
            },
            BridgeStatus::MemoryNoSlot.as_i32()
        );
        assert_eq!(refused_id, 0);

        let msg = MojoSlice::from_bytes(b"loaded 42 rows");
        assert_eq!(
            unsafe {
                effect_tracing_log_emit(
                    handle,
                    TRACING_LEVEL_INFO,
                    &raw const msg,
                    child_id,
                    &raw const ann_slice,
                )
            },
            BridgeStatus::Ok.as_i32()
        );
        assert_eq!(
            unsafe {
                effect_tracing_span_finish(handle, child_id, TRACING_OUTCOME_SUCCEEDED, 0, 4000)
            },
            BridgeStatus::Ok.as_i32()
        );
        assert_eq!(unsafe { effect_tracing_active_spans(handle) }, 1);
        assert_eq!(
            unsafe {
                effect_tracing_span_finish(handle, parent_id, TRACING_OUTCOME_SUCCEEDED, 0, 5000)
            },
            BridgeStatus::Ok.as_i32()
        );
        assert_eq!(unsafe { effect_tracing_active_spans(handle) }, 0);
    }

    #[test]
    fn nested_spans_logs_capacity_bounds_and_active_retirement() {
        let cap = test_capacity(2, 32, 2, 128, 4);
        let (demand, budget) = exact_budget(&cap);
        let (vt, dropped) = make_vtable(demand.min_total_bytes);
        let mut status = -1;
        let handle = unsafe {
            effect_tracing_backend_create(
                &raw const vt,
                &raw const budget,
                &raw const cap,
                TRACING_DISPATCH_RECORDING_TEST,
                core::ptr::null(),
                &raw mut status,
            )
        };
        assert_eq!(status, BridgeStatus::Ok.as_i32());
        assert!(!handle.is_null());

        exercise_nested_spans_and_log(handle);
        verify_nested_stats_and_memory(handle, demand.min_total_bytes);
        unsafe { effect_tracing_backend_destroy(handle) };
        assert!(dropped.load(Ordering::Acquire));
    }

    /// Assert recording counters and memory usage snapshot after nested span/log completion.
    fn verify_nested_stats_and_memory(
        handle: *const TracingBridgeHandle,
        expected_committed: usize,
    ) {
        let mut recorded = CTracingRecordingStats::default();
        assert_eq!(
            unsafe { effect_tracing_recording_stats(handle, &raw mut recorded) },
            BridgeStatus::Ok.as_i32()
        );
        assert_eq!(recorded.spans_created, 2);
        assert_eq!(recorded.spans_closed, 2);
        assert_eq!(recorded.span_records, 6);
        assert_eq!(recorded.events_emitted, 1);
        assert_eq!(recorded.events_info, 1);
        assert_eq!(recorded.parent_links_observed, 2);

        let mut mem_rep = CTracingMemoryReport::default();
        assert_eq!(
            unsafe { effect_tracing_memory_usage(handle, &raw mut mem_rep) },
            BridgeStatus::Ok.as_i32()
        );
        assert_eq!(mem_rep.committed_bytes, expected_committed);
        assert_eq!(mem_rep.active_spans, 0);
        assert_eq!(mem_rep.active_control_frames, 2);
        assert!(mem_rep.spans.active_bytes > 0);
        assert!(mem_rep.controls.active_bytes > 0);

        let bridge_ref = unsafe { &*handle };
        assert_eq!(bridge_ref.backend().active(), 0);
        assert!(bridge_ref.logger().enabled(LogLevel::Debug));
    }

    #[test]
    fn custom_dispatch_pointer_composes_for_otel_and_other_siblings() {
        let (dispatch, counters) = RecordingSubscriber::new_dispatch();
        let cap = test_capacity(4, 32, 2, 128, 4);
        let (demand, budget) = exact_budget(&cap);
        let (vt, dropped) = make_vtable(demand.min_total_bytes);
        let mut status = -1;
        let handle = unsafe {
            effect_tracing_backend_create(
                &raw const vt,
                &raw const budget,
                &raw const cap,
                TRACING_DISPATCH_CUSTOM,
                (&raw const dispatch).cast::<c_void>(),
                &raw mut status,
            )
        };
        assert_eq!(status, BridgeStatus::Ok.as_i32());
        assert!(!handle.is_null());

        let mut recorded = CTracingRecordingStats::default();
        assert_eq!(
            unsafe { effect_tracing_recording_stats(handle, &raw mut recorded) },
            BridgeStatus::Invalid.as_i32()
        );

        let name = MojoSlice::from_bytes(b"custom.dispatch");
        let empty = MojoSlice::empty();
        let mut span_id = 0u64;
        assert_eq!(
            unsafe {
                effect_tracing_span_start(
                    handle,
                    &raw const name,
                    0,
                    &raw const empty,
                    10,
                    &raw mut span_id,
                )
            },
            BridgeStatus::Ok.as_i32()
        );
        assert_ne!(span_id, 0);

        let unsorted = pack_pairs(&[("z", "1"), ("a", "2")]);
        let unsorted_slice = MojoSlice::from_bytes(&unsorted);
        let msg = MojoSlice::from_bytes(b"custom event");
        for level_code in [
            TRACING_LEVEL_DEBUG,
            TRACING_LEVEL_INFO,
            TRACING_LEVEL_WARN,
            TRACING_LEVEL_ERROR,
        ] {
            assert_eq!(
                unsafe {
                    effect_tracing_log_emit(
                        handle,
                        level_code,
                        &raw const msg,
                        span_id,
                        &raw const unsorted_slice,
                    )
                },
                BridgeStatus::Ok.as_i32()
            );
        }
        assert_eq!(
            unsafe {
                effect_tracing_span_finish(handle, span_id, TRACING_OUTCOME_SUCCEEDED, 0, 20)
            },
            BridgeStatus::Ok.as_i32()
        );
        assert_eq!(counters.spans_created.load(Ordering::SeqCst), 1);
        assert_eq!(counters.spans_closed.load(Ordering::SeqCst), 1);
        assert_eq!(counters.events_emitted.load(Ordering::SeqCst), 4);
        assert_eq!(counters.events_debug.load(Ordering::SeqCst), 1);
        assert_eq!(counters.events_info.load(Ordering::SeqCst), 1);
        assert_eq!(counters.events_warn.load(Ordering::SeqCst), 1);
        assert_eq!(counters.events_error.load(Ordering::SeqCst), 1);
        assert_eq!(counters.parent_links_observed.load(Ordering::SeqCst), 4);

        unsafe { effect_tracing_backend_destroy(handle) };
        assert!(dropped.load(Ordering::Acquire));
    }

    /// Run one framed `effect! { log; ... }` program against `TracingBridgeHandle` via `RunFrames`.
    fn run_framed_log_effect(env: &Arc<TracingBridgeHandle>) {
        use core::future::Future;
        use core::pin::Pin;
        use core::task::{Context, Poll, Waker};
        use effect::memory::{MemoryPlan, RunFrames};
        use effect::{Effect, Exit};

        let frame_layout = Layout::from_size_align(2048, 8);
        assert!(frame_layout.is_ok());
        let Ok(frame_layout) = frame_layout else {
            return;
        };
        let test_region = RegionId::named("test.run");
        let work_bytes = FramePool::storage_bytes(8, frame_layout);
        let cleanup_bytes = FramePool::storage_bytes(4, frame_layout);
        let cancel_bytes = RunFrames::cancellation_partition_bytes(2, 2);
        assert!(work_bytes.is_ok() && cleanup_bytes.is_ok() && cancel_bytes.is_ok());
        let test_bytes = Bytes::new(
            work_bytes
                .ok()
                .map_or(0, Bytes::get)
                .saturating_add(cleanup_bytes.ok().map_or(0, Bytes::get))
                .saturating_add(cancel_bytes.ok().map_or(0, Bytes::get))
                .saturating_add(64 * 1024),
        );
        let test_parts = [Partition {
            id: test_region,
            capacity: test_bytes,
        }];
        let test_mem = MemoryPlan::new(test_bytes, &test_parts)
            .and_then(|plan| plan.metadata(test_region))
            .and_then(MemoryPlan::prepare);
        assert!(test_mem.is_ok(), "test_mem failed: {:?}", test_mem.err());
        let Ok(test_mem) = test_mem else { return };
        let work = test_mem.frames(test_region, 8, frame_layout);
        assert!(work.is_ok(), "work failed: {:?}", work.err());
        let Ok(work) = work else { return };
        let cleanup = test_mem.frames(test_region, 4, frame_layout);
        assert!(cleanup.is_ok(), "cleanup failed: {:?}", cleanup.err());
        let Ok(cleanup) = cleanup else { return };
        let frames = RunFrames::new(work, cleanup)
            .and_then(|f| f.with_cancellation(&test_mem, test_region, 2, 2));
        assert!(frames.is_ok(), "frames failed: {:?}", frames.err());
        let Ok(frames) = frames else { return };
        let program: Effect<(), (), TracingBridgeHandle> = effect::effect! {
            log;
            level: LogLevel::Warn,
            message: "derived effect environment log",
        };
        let mut fut = core::pin::pin!(effect::effect! {
            run_with_frames;
            program: program,
            environment: Arc::clone(env),
            frames: frames,
        });
        let mut cx = Context::from_waker(Waker::noop());
        let mut outcome = None;
        for _ in 0..16 {
            if let Poll::Ready(exit) = Pin::as_mut(&mut fut).poll(&mut cx) {
                outcome = Some(exit);
                break;
            }
        }
        assert!(
            matches!(outcome, Some(Exit::Success(()))),
            "unexpected effect outcome: {outcome:?}"
        );
    }

    #[test]
    fn annotation_pair_cap_enforced_with_zero_heap_fallback_and_has_logger_env() {
        use crate::spans::MAX_ANNOTATION_PAIRS;

        let over_cap = test_capacity(2, 32, MAX_ANNOTATION_PAIRS + 1, 4096, 2);
        let mut demand = CTracingDemand::default();
        assert_eq!(
            unsafe { effect_tracing_query_demand(&raw const over_cap, &raw mut demand) },
            BridgeStatus::Invalid.as_i32()
        );

        let pairs_64: Vec<(&str, &str)> = (0..MAX_ANNOTATION_PAIRS).map(|_| ("k", "v")).collect();
        let packed_64 = pack_pairs(&pairs_64);
        assert_eq!(
            PackedAnnotations::parse(&packed_64, MAX_ANNOTATION_PAIRS + 8, 4096).err(),
            Some(BridgeStatus::Config)
        );
        let parsed_64 = PackedAnnotations::parse(&packed_64, MAX_ANNOTATION_PAIRS, 4096);
        assert!(parsed_64.is_ok());
        if let Ok(parsed) = parsed_64 {
            assert_eq!(parsed.count(), MAX_ANNOTATION_PAIRS);
            assert_eq!(
                parsed.with_pairs(<[(&str, &str)]>::len),
                Ok(MAX_ANNOTATION_PAIRS)
            );
        }

        let mut pairs_65 = pairs_64;
        pairs_65.push(("k", "v"));
        let packed_65 = pack_pairs(&pairs_65);
        assert_eq!(
            PackedAnnotations::parse(&packed_65, MAX_ANNOTATION_PAIRS, 4096).err(),
            Some(BridgeStatus::MemoryNoSlot)
        );

        let cap = test_capacity(2, 32, 2, 128, 4);
        let (demand, budget) = exact_budget(&cap);
        let (vt, dropped) = make_vtable(demand.min_total_bytes);
        let handle = TracingBridgeHandle::from_recording_dispatch(vt, budget, cap);
        assert!(handle.is_ok());
        if let Ok(handle) = handle {
            let env = Arc::new(handle);
            run_framed_log_effect(&env);
            let stats = env.recording_stats();
            assert!(stats.is_some());
            if let Some(stats) = stats {
                assert_eq!(stats.events_emitted, 1);
                assert_eq!(stats.events_warn, 1);
            }
            drop(env);
        }
        assert!(dropped.load(Ordering::Acquire));
    }

    #[test]
    fn wire_constants_and_exact_derived_control_frame_layout() {
        assert_eq!(
            decode_span_outcome(TRACING_OUTCOME_SUCCEEDED),
            Some(SpanOutcome::Succeeded)
        );
        assert_eq!(
            decode_span_outcome(TRACING_OUTCOME_FAILED),
            Some(SpanOutcome::Failed)
        );
        assert_eq!(
            decode_span_outcome(TRACING_OUTCOME_DEFECTED),
            Some(SpanOutcome::Defected)
        );
        assert_eq!(
            decode_span_outcome(TRACING_OUTCOME_INTERRUPTED),
            Some(SpanOutcome::Interrupted)
        );
        assert_eq!(
            decode_span_outcome(TRACING_OUTCOME_ABANDONED),
            Some(SpanOutcome::Abandoned)
        );
        assert_eq!(decode_span_outcome(TRACING_OUTCOME_ABANDONED + 1), None);

        assert_eq!(decode_log_level(TRACING_LEVEL_DEBUG), Some(LogLevel::Debug));
        assert_eq!(decode_log_level(TRACING_LEVEL_INFO), Some(LogLevel::Info));
        assert_eq!(decode_log_level(TRACING_LEVEL_WARN), Some(LogLevel::Warn));
        assert_eq!(decode_log_level(TRACING_LEVEL_ERROR), Some(LogLevel::Error));
        assert_eq!(decode_log_level(TRACING_LEVEL_ERROR + 1), None);

        assert_eq!(decode_span_level(0), None);
        assert_eq!(
            decode_span_level(TRACING_SPAN_LEVEL_TRACE),
            Some(tracing::Level::TRACE)
        );
        assert_eq!(
            decode_span_level(TRACING_SPAN_LEVEL_DEBUG),
            Some(tracing::Level::DEBUG)
        );
        assert_eq!(
            decode_span_level(TRACING_SPAN_LEVEL_INFO),
            Some(tracing::Level::INFO)
        );
        assert_eq!(
            decode_span_level(TRACING_SPAN_LEVEL_WARN),
            Some(tracing::Level::WARN)
        );
        assert_eq!(
            decode_span_level(TRACING_SPAN_LEVEL_ERROR),
            Some(tracing::Level::ERROR)
        );
        assert_eq!(decode_span_level(TRACING_SPAN_LEVEL_ERROR + 1), None);

        let frame_layout = control_frame_layout();
        assert!(frame_layout.is_ok());
        if let Ok(layout) = frame_layout {
            assert!(layout.size() > 0);
            assert!(layout.size() < 4096);
            assert!(layout.align().is_power_of_two());
        }
    }
}
