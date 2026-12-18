"""Opt-in `mer.includes.tracing` module over `mpkgs/effect_tracing`.

Provides:
- `mer_tracing()` / `MerTracingInclude`: compile-time `MerConfig` include enabling `MER_EXT_TRACING`
  (unlocking `HasTracingMemory` and `MerTracingSeg`).
- `validate_mer_tracing_budget`: validates `MerSegmentPlan` against exact `query_tracing_demand`.
- `prepare_mer_tracing`, `prepare_mer_tracing_with_dispatch`, and `prepare_mer_tracing_adapters`
  strictly funded from consumer's `Region[MerTracingSeg]` and `MerControlSeg`.
"""

from std.ffi import c_size_t
from effect import (
    DiagnosticCapacity,
    DiagnosticOverflow,
    Diagnostics,
    LogLevel,
    Logger,
    PreparedMemory,
    RegionAllocator,
    Tracer,
)
from effect_tracing import (
    RustLoggingAdapter,
    RustTracingAdapter,
    RustTracingBackend,
    TracingCapacity,
    TracingDemand,
    TracingError,
    TracingSegmentBudget,
)
from ..config import (
    ActionEmpty,
    MER_EXT_TRACING,
    MerBudgetError,
    MerSegmentPlan,
    validate_tracing_demand,
)
from ..configurator import Configurator


# ---------------------------------------------------------------------------
# 1. Compile-Time `Configurator` Include
# ---------------------------------------------------------------------------

comptime MerTracingInclude = Configurator[ActionEmpty, MER_EXT_TRACING]


def mer_tracing() -> MerTracingInclude:
    """Return the opt-in `Configurator` include enabling `MER_EXT_TRACING`."""
    return MerTracingInclude()


# ---------------------------------------------------------------------------
# 2. Runtime Budget Validation & Prepare Helpers
# ---------------------------------------------------------------------------


def validate_mer_tracing_budget(
    plan: MerSegmentPlan,
    capacity: TracingCapacity,
) raises MerBudgetError -> TracingDemand:
    """Validate `plan`'s `MerTracingSeg` bytes & alignment against exact `query_tracing_demand`.
    """
    return validate_tracing_demand(plan, capacity)


def prepare_mer_tracing(
    tracing_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    budget: TracingSegmentBudget,
    capacity: TracingCapacity,
    recording: Bool = False,
) raises TracingError -> RustTracingBackend:
    """Prepare `RustTracingBackend` inside `tracing_alloc` (noop dispatch or zero-alloc recording).
    """
    if recording:
        return RustTracingBackend.prepare_recording(
            tracing_alloc, control_mem, budget, capacity
        )
    return RustTracingBackend.prepare(
        tracing_alloc, control_mem, budget, capacity
    )


def prepare_mer_tracing_with_dispatch(
    tracing_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    budget: TracingSegmentBudget,
    capacity: TracingCapacity,
    custom_dispatch_ptr: c_size_t,
) raises TracingError -> RustTracingBackend:
    """Prepare `RustTracingBackend` backed by a caller-supplied `*const tracing::Dispatch`.
    """
    return RustTracingBackend.prepare_with_dispatch(
        tracing_alloc, control_mem, budget, capacity, custom_dispatch_ptr
    )


def prepare_mer_tracing_adapters(
    backend: RustTracingBackend,
    control_mem: PreparedMemory,
    diagnostics_storage: PreparedMemory,
    diag_capacity: DiagnosticCapacity,
    diag_overflow: DiagnosticOverflow,
    min_log_level: LogLevel,
) raises TracingError -> Tuple[
    Tracer[RustTracingAdapter], Logger[RustLoggingAdapter]
]:
    """Construct `effect.Tracer[RustTracingAdapter]` and `effect.Logger[RustLoggingAdapter]`.
    """
    try:
        var diag = Diagnostics(
            diag_capacity, diag_overflow, control_mem, diagnostics_storage
        )
        var tracer = backend.tracer(diag.try_clone(), control_mem)
        var logger = backend.logger(min_log_level, diag^, control_mem)
        return (tracer^, logger^)
    except mem_err:
        raise TracingError.from_memory(mem_err)
