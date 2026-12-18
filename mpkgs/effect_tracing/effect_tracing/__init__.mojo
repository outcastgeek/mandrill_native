"""Derived Mojo 1.3 Effect Tracing package wrapping untouched `crates/effect_tracing`.

Imports `effect` ONLY (zero HTTP/ASGI dependencies). Integrates directly with
`mpkgs/effect`'s `Tracing`, `Logging`, `Tracer[B]`, `Logger[B]`, `HasTracer`, `HasLogger`,
and `Effect[A, E, R]` telemetry combinators under consumer-owned `Region[TracingSeg]` budgets.
"""

from .backend import (
    PreparedRustLoggingAdapter,
    PreparedRustTracingAdapter,
    RustLoggingAdapter,
    RustTracingAdapter,
    RustTracingBackend,
    TracingMemoryReport,
    TracingPartitionUsage,
    TracingRecordingStats,
    pack_prepared_annotations,
    pack_shared_annotations,
    with_tracing_span,
    with_tracing_span_with_storage,
)
from .capabilities import HasTracingMemory
from .config import (
    LogSeverity,
    SpanStatus,
    StaticTracingCapacity,
    TRACING_MAX_ANNOTATION_PAIRS,
    TRACING_MIN_ANNOTATION_PAIR_BYTES,
    TRACING_MIN_CONTROL_FRAMES,
    TRACING_SPAN_LEVEL_DEBUG,
    TRACING_SPAN_LEVEL_ERROR,
    TRACING_SPAN_LEVEL_INFO,
    TRACING_SPAN_LEVEL_TRACE,
    TRACING_SPAN_LEVEL_WARN,
    TracingCapacity,
    TracingSegmentBudget,
)
from .demand import (
    ComptimeDemand,
    TracingDemand,
    comptime_query_tracing_demand,
    query_tracing_demand,
)
from .errors import TracingError, TracingErrorKind
from .ffi import (
    BRIDGE_ID_TRACING,
    CTracingAllocatorVTable,
    CTracingCapacity,
    CTracingDemand,
    CTracingMemoryReport,
    CTracingRecordingStats,
    CTracingRegionUsage,
    CTracingSegmentBudget,
    CTracingSlice,
    TRACING_DISPATCH_CUSTOM,
    TRACING_DISPATCH_NONE,
    TRACING_DISPATCH_RECORDING_TEST,
    TRACING_LEVEL_DEBUG,
    TRACING_LEVEL_ERROR,
    TRACING_LEVEL_INFO,
    TRACING_LEVEL_WARN,
    TRACING_OK,
    TRACING_OUTCOME_ABANDONED,
    TRACING_OUTCOME_DEFECTED,
    TRACING_OUTCOME_FAILED,
    TRACING_OUTCOME_INTERRUPTED,
    TRACING_OUTCOME_SUCCEEDED,
    assert_tracing_c_abi_layouts,
)
