//! C-ABI structs, constants, and compile-time size/alignment/offset locks for
//! `effect_tracing_bridge`.
//!
//! Layout-identical to `mpkgs/effect_tracing/include/effect_tracing_bridge.h` and
//! `mpkgs/effect_tracing/effect_tracing/ffi.mojo`.

use core::mem::{align_of, offset_of, size_of};
use effect::{LogLevel, SpanOutcome};
use mojo_effect_bridge::abi::MojoRegionUsage;

/// Dispatch selector: `tracing::Dispatch::none()`.
pub const TRACING_DISPATCH_NONE: u8 = 0;
/// Dispatch selector: built-in zero-allocation recording test subscriber.
pub const TRACING_DISPATCH_RECORDING_TEST: u8 = 1;
/// Dispatch selector: caller-supplied `*const tracing::Dispatch` (e.g. from `effect_otel`).
pub const TRACING_DISPATCH_CUSTOM: u8 = 2;

/// Wire code for `effect::SpanOutcome::Succeeded` (matches `EFFECT_TRACING_OUTCOME_SUCCEEDED`).
pub const TRACING_OUTCOME_SUCCEEDED: u8 = 0;
/// Wire code for `effect::SpanOutcome::Failed` (matches `EFFECT_TRACING_OUTCOME_FAILED`).
pub const TRACING_OUTCOME_FAILED: u8 = 1;
/// Wire code for `effect::SpanOutcome::Defected` (matches `EFFECT_TRACING_OUTCOME_DEFECTED`).
pub const TRACING_OUTCOME_DEFECTED: u8 = 2;
/// Wire code for `effect::SpanOutcome::Interrupted` (matches `EFFECT_TRACING_OUTCOME_INTERRUPTED`).
pub const TRACING_OUTCOME_INTERRUPTED: u8 = 3;
/// Wire code for `effect::SpanOutcome::Abandoned` (matches `EFFECT_TRACING_OUTCOME_ABANDONED`).
pub const TRACING_OUTCOME_ABANDONED: u8 = 4;

/// Wire code for `effect::LogLevel::Debug` (matches `EFFECT_TRACING_LOG_DEBUG`).
pub const TRACING_LEVEL_DEBUG: u8 = 0;
/// Wire code for `effect::LogLevel::Info` (matches `EFFECT_TRACING_LOG_INFO`).
pub const TRACING_LEVEL_INFO: u8 = 1;
/// Wire code for `effect::LogLevel::Warn` (matches `EFFECT_TRACING_LOG_WARN`).
pub const TRACING_LEVEL_WARN: u8 = 2;
/// Wire code for `effect::LogLevel::Error` (matches `EFFECT_TRACING_LOG_ERROR`).
pub const TRACING_LEVEL_ERROR: u8 = 3;

/// Wire code for `tracing::Level::TRACE` (matches `EFFECT_TRACING_SPAN_LEVEL_TRACE`).
pub const TRACING_SPAN_LEVEL_TRACE: u8 = 1;
/// Wire code for `tracing::Level::DEBUG` (matches `EFFECT_TRACING_SPAN_LEVEL_DEBUG`).
pub const TRACING_SPAN_LEVEL_DEBUG: u8 = 2;
/// Wire code for `tracing::Level::INFO` (matches `EFFECT_TRACING_SPAN_LEVEL_INFO`).
pub const TRACING_SPAN_LEVEL_INFO: u8 = 3;
/// Wire code for `tracing::Level::WARN` (matches `EFFECT_TRACING_SPAN_LEVEL_WARN`).
pub const TRACING_SPAN_LEVEL_WARN: u8 = 4;
/// Wire code for `tracing::Level::ERROR` (matches `EFFECT_TRACING_SPAN_LEVEL_ERROR`).
pub const TRACING_SPAN_LEVEL_ERROR: u8 = 5;

/// Caller-explicit span, diagnostic, and metadata capacities (ZERO library defaults).
#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct CTracingCapacity {
    /// Maximum live spans admitted concurrently.
    pub spans: usize,
    /// Maximum UTF-8 bytes per span name.
    pub name_bytes: usize,
    /// Maximum annotation key-value pairs per span.
    pub annotations: usize,
    /// Maximum packed annotation bytes per span (including `2 * sizeof(usize)` per pair).
    pub annotation_bytes: usize,
    /// Number of control frames provisioned in `tracing.controls` (minimum `2`).
    pub controls_frames: usize,
    /// Maximum live diagnostic entries retained in `PreparedDiagnostics`.
    pub diagnostic_entries: usize,
    /// Maximum UTF-8 bytes per prepared diagnostic message slot.
    pub diagnostic_message_bytes: usize,
    /// Maximum simultaneously retained diagnostic drain snapshots.
    pub diagnostic_snapshots: usize,
    /// Explicit native span severity code (`TRACING_SPAN_LEVEL_*`, `1..=5`; `0` is rejected).
    pub span_level: u8,
    /// Explicit ABI alignment padding byte (caller initializes to `0`).
    pub pad0: u8,
    /// Explicit ABI alignment padding half-word (caller initializes to `0`).
    pub pad1: u16,
    /// Explicit ABI alignment padding word (caller initializes to `0`).
    pub pad2: u32,
}

/// Exact checked lower-bound memory demand queried from `crates/effect_tracing`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct CTracingDemand {
    /// Minimum total bytes required in consumer's dedicated `Region[TracingSeg]`.
    pub min_total_bytes: usize,
    /// Minimum power-of-two alignment required for the segment backing.
    pub required_alignment: usize,
    /// Minimum bytes required for the `tracing.spans` partition.
    pub min_spans_bytes: usize,
    /// Minimum bytes required for the `tracing.controls` metadata/control partition.
    pub min_controls_bytes: usize,
}

/// Consumer-assigned dedicated segment budget split into disjoint partitions.
#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct CTracingSegmentBudget {
    /// Total bytes granted from consumer's dedicated `Region[TracingSeg]`.
    pub total_segment_bytes: usize,
    /// Segment alignment (power of two `>= required_alignment`).
    pub alignment: usize,
    /// Bytes assigned to `tracing.spans`.
    pub spans_bytes: usize,
    /// Bytes assigned to `tracing.controls` (hosts `MemoryPlan` metadata + `FramePool`).
    pub controls_bytes: usize,
}

/// Live per-partition memory and span telemetry snapshot.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct CTracingMemoryReport {
    /// Allocator-visible backing committed from consumer's `Region[TracingSeg]`.
    pub committed_bytes: usize,
    /// Root control header + descriptor bytes inside `tracing.controls`.
    pub root_control_bytes: usize,
    /// Total usable partition storage bytes across both partitions.
    pub partition_storage_bytes: usize,
    /// Usage telemetry for `tracing.spans`.
    pub spans: MojoRegionUsage,
    /// Usage telemetry for `tracing.controls`.
    pub controls: MojoRegionUsage,
    /// Currently active spans tracked by `TracingBackend`.
    pub active_spans: usize,
    /// Currently active frames checked out from `tracing.controls`.
    pub active_control_frames: usize,
}

/// Zero-allocation recording subscriber counters for contract verification.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct CTracingRecordingStats {
    /// Total native spans created by `RecordingSubscriber::new_span`.
    pub spans_created: u64,
    /// Total native spans closed by `RecordingSubscriber::try_close`.
    pub spans_closed: u64,
    /// Total field record calls observed by `RecordingSubscriber::record`.
    pub span_records: u64,
    /// Total log events observed by `RecordingSubscriber::event`.
    pub events_emitted: u64,
    /// Total `DEBUG` and `TRACE` events observed.
    pub events_debug: u64,
    /// Total `INFO` events observed.
    pub events_info: u64,
    /// Total `WARN` events observed.
    pub events_warn: u64,
    /// Total `ERROR` events observed.
    pub events_error: u64,
    /// Total explicit parent span links observed across child spans and events.
    pub parent_links_observed: u64,
}

/// Decode C-ABI `outcome_code` (`TRACING_OUTCOME_*`) into `effect::SpanOutcome`.
#[must_use]
pub const fn decode_span_outcome(code: u8) -> Option<SpanOutcome> {
    match code {
        TRACING_OUTCOME_SUCCEEDED => Some(SpanOutcome::Succeeded),
        TRACING_OUTCOME_FAILED => Some(SpanOutcome::Failed),
        TRACING_OUTCOME_DEFECTED => Some(SpanOutcome::Defected),
        TRACING_OUTCOME_INTERRUPTED => Some(SpanOutcome::Interrupted),
        TRACING_OUTCOME_ABANDONED => Some(SpanOutcome::Abandoned),
        _ => None,
    }
}

/// Decode C-ABI `level_code` (`TRACING_LEVEL_*`) into `effect::LogLevel`.
#[must_use]
pub const fn decode_log_level(code: u8) -> Option<LogLevel> {
    match code {
        TRACING_LEVEL_DEBUG => Some(LogLevel::Debug),
        TRACING_LEVEL_INFO => Some(LogLevel::Info),
        TRACING_LEVEL_WARN => Some(LogLevel::Warn),
        TRACING_LEVEL_ERROR => Some(LogLevel::Error),
        _ => None,
    }
}

/// Decode C-ABI `span_level` (`TRACING_SPAN_LEVEL_*`, `1..=5`) into `tracing::Level`.
///
/// Rejects `0` and any unknown code cleanly with `None` (ZERO hidden default level).
#[must_use]
pub const fn decode_span_level(code: u8) -> Option<tracing::Level> {
    match code {
        TRACING_SPAN_LEVEL_TRACE => Some(tracing::Level::TRACE),
        TRACING_SPAN_LEVEL_DEBUG => Some(tracing::Level::DEBUG),
        TRACING_SPAN_LEVEL_INFO => Some(tracing::Level::INFO),
        TRACING_SPAN_LEVEL_WARN => Some(tracing::Level::WARN),
        TRACING_SPAN_LEVEL_ERROR => Some(tracing::Level::ERROR),
        _ => None,
    }
}

const _: () = {
    let w = size_of::<usize>();
    assert!(size_of::<CTracingCapacity>() == 8 * w + 8);
    assert!(align_of::<CTracingCapacity>() == align_of::<usize>());
    assert!(offset_of!(CTracingCapacity, spans) == 0);
    assert!(offset_of!(CTracingCapacity, name_bytes) == w);
    assert!(offset_of!(CTracingCapacity, annotations) == 2 * w);
    assert!(offset_of!(CTracingCapacity, annotation_bytes) == 3 * w);
    assert!(offset_of!(CTracingCapacity, controls_frames) == 4 * w);
    assert!(offset_of!(CTracingCapacity, diagnostic_entries) == 5 * w);
    assert!(offset_of!(CTracingCapacity, diagnostic_message_bytes) == 6 * w);
    assert!(offset_of!(CTracingCapacity, diagnostic_snapshots) == 7 * w);
    assert!(offset_of!(CTracingCapacity, span_level) == 8 * w);
    assert!(offset_of!(CTracingCapacity, pad0) == 8 * w + 1);
    assert!(offset_of!(CTracingCapacity, pad1) == 8 * w + 2);
    assert!(offset_of!(CTracingCapacity, pad2) == 8 * w + 4);

    assert!(size_of::<CTracingDemand>() == 4 * w);
    assert!(align_of::<CTracingDemand>() == align_of::<usize>());
    assert!(offset_of!(CTracingDemand, min_total_bytes) == 0);
    assert!(offset_of!(CTracingDemand, required_alignment) == w);
    assert!(offset_of!(CTracingDemand, min_spans_bytes) == 2 * w);
    assert!(offset_of!(CTracingDemand, min_controls_bytes) == 3 * w);

    assert!(size_of::<CTracingSegmentBudget>() == 4 * w);
    assert!(align_of::<CTracingSegmentBudget>() == align_of::<usize>());
    assert!(offset_of!(CTracingSegmentBudget, total_segment_bytes) == 0);
    assert!(offset_of!(CTracingSegmentBudget, alignment) == w);
    assert!(offset_of!(CTracingSegmentBudget, spans_bytes) == 2 * w);
    assert!(offset_of!(CTracingSegmentBudget, controls_bytes) == 3 * w);

    assert!(size_of::<CTracingMemoryReport>() == 5 * w + 2 * size_of::<MojoRegionUsage>());
    assert!(align_of::<CTracingMemoryReport>() == align_of::<usize>());

    assert!(size_of::<CTracingRecordingStats>() == 9 * size_of::<u64>());
    assert!(align_of::<CTracingRecordingStats>() == align_of::<u64>());
};
