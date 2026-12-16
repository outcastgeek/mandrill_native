"""Caller-owned regional effect_tokio runtime capability and 0%-CPU outer Effect runner."""

from std.ffi import c_size_t
from effect import (
    Effect,
    Exit,
    FailurePolicy,
    FailureReason,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
    Refusal,
    RegionAllocator,
    SharedSlot,
    classify,
)
from effect.memory.frames import RunFrames
from effect.memory.storage import Reservation
from effect.runtime.ffi_runner import run_ffi_effect_exit
from effect.core.capture import UnsafeAuditedCapture
from .config import AsgiRustSegmentBudget, AsgiTokioConfig
from .errors import AsgiError
from .ffi import (
    ASGI_OK,
    ASGI_PENDING,
    CAsgiAllocatorVTable,
    CAsgiRustMemoryReport,
    CAsgiRustSegmentBudget,
    CAsgiTokioConfig,
    ffi_run_mojo_effect_blocking,
    ffi_tokio_runtime_create,
    ffi_tokio_runtime_destroy,
    ffi_tokio_runtime_is_cancelled,
    ffi_tokio_runtime_memory_report,
    ffi_tokio_runtime_request_cancel,
    ffi_tokio_runtime_shared_handle,
)
from .memory import (
    AsgiRustMemorySnapshot,
    export_region_allocator,
)


struct _TokioRuntimeOwner(Movable, UnsafeAuditedCapture):
    var handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self.handle = handle

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_tokio_runtime_destroy(self.handle)


struct AsgiTokioRuntime(Movable, UnsafeAuditedCapture):
    """Caller-owned regional `effect_tokio::RuntimeOwner::Regional` capability in `R`.

    Backed strictly by the consumer's dedicated `Region[RustServerSegment]`; clones share
    the same runtime handle and retire cleanly when the last owner drops.
    """

    var _owner: SharedSlot[_TokioRuntimeOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_TokioRuntimeOwner]):
        self._owner = owner^

    @staticmethod
    def prepare(
        rust_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: AsgiRustSegmentBudget,
        tokio_cfg: AsgiTokioConfig,
    ) raises AsgiError -> Self:
        """Create the regional Rust+Tokio+Effect root strictly inside `rust_segment_allocator`.
        """
        if (
            not tokio_cfg.is_valid()
            or budget.total_segment_bytes <= 0
            or budget.alignment <= 0
            or (budget.alignment & (budget.alignment - 1)) != 0
            or budget.host_meta_bytes < 0
            or budget.tokio_bytes < 0
            or budget.requests_bytes < 0
            or budget.bodies_bytes < 0
            or budget.websocket_bytes < 0
            or budget.bridge_bytes < 0
            or budget.optional_process_bytes < 0
        ):
            raise AsgiError.config()
        var owner_reservation: Reservation[_TokioRuntimeOwner]
        var vtable: CAsgiAllocatorVTable
        try:
            owner_reservation = control_memory.reserve[_TokioRuntimeOwner]()
            vtable = export_region_allocator(
                rust_segment_allocator, control_memory
            )
        except err:
            raise AsgiError.from_memory(err)

        var status = Int32(-1)
        var raw_rt = ffi_tokio_runtime_create(
            vtable,
            CAsgiRustSegmentBudget.from_config(budget),
            CAsgiTokioConfig.from_config(tokio_cfg),
            status,
        )
        if raw_rt == c_size_t(0) or status != ASGI_OK:
            raise AsgiError.from_status(status)

        var slot = (
            owner_reservation^.initialize(_TokioRuntimeOwner(raw_rt)).share()
        )
        return Self(slot^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def raw_handle(self) -> c_size_t:
        return self._owner.value().handle

    def shared_tokio_handle(self) -> c_size_t:
        """Clone a `SharedTokioHandle*` for sibling Rust bridges (`effect_sql`, `effect_otel`,
        `effect_server_identity`, `effect_server_web`) so all packages share ONE Tokio pool.
        Caller transfers ownership to the sibling bridge or frees via `mojo_bridge_shared_tokio_destroy`.
        """
        return ffi_tokio_runtime_shared_handle(self.raw_handle())

    def memory_report(self) raises AsgiError -> AsgiRustMemorySnapshot:
        """Snapshot the 7 physically disjoint partitions inside the Rust segment.
        """
        var raw = CAsgiRustMemoryReport.zeroed()
        var status = ffi_tokio_runtime_memory_report(self.raw_handle(), raw)
        if status != ASGI_OK:
            raise AsgiError.from_status(status)
        return AsgiRustMemorySnapshot.from_c(raw)

    def request_cancel(self):
        """Signal the host `Cancellation` token inside `effect_tokio`."""
        ffi_tokio_runtime_request_cancel(self.raw_handle())

    def is_cancelled(self) -> Bool:
        return ffi_tokio_runtime_is_cancelled(self.raw_handle())


trait HasTokioRuntime(HasMemory):
    """Selects the consumer's regional `AsgiTokioRuntime` capability from `R`.
    """

    def tokio_runtime(ref self) -> ref[self] AsgiTokioRuntime:
        ...


# ---------------------------------------------------------------------------
# 0%-Idle-CPU Outer Effect Runner (`effect.runtime.ffi_runner.run_ffi_effect_exit`)
# ---------------------------------------------------------------------------


def run_effect_exit[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTokioRuntime & Deinitable,
    //,
](
    var program: Effect[A, E, R],
    var environment: R,
    *,
    var frames: Optional[RunFrames] = None,
) -> Exit[A, E]:
    """Drive ANY outer `Effect[A, E, R]` on `effect_tokio::RuntimeOwner::block_on`.

    Delegates directly to `effect.runtime.ffi_runner.run_ffi_effect_exit`.
    """
    var rt_keepalive: AsgiTokioRuntime
    var control_mem: PreparedMemory
    try:
        rt_keepalive = environment.tokio_runtime().try_clone()
        control_mem = environment.memory().try_clone()
    except err:
        _ = program^
        _ = environment^
        _ = frames^
        return Exit[A, E].failure(
            FailureReason[E].refused(Refusal.from_memory(err))
        )
    var rt_handle = rt_keepalive.raw_handle()
    var exit = run_ffi_effect_exit[
        A,
        E,
        R,
        ffi_run_mojo_effect_blocking,
        ASGI_OK,
        ASGI_PENDING,
    ](rt_handle, control_mem, program^, environment^, frames=frames^)
    _ = rt_keepalive^
    return exit^


def run_effect[
    A: Movable & Deinitable,
    R: HasTokioRuntime & Deinitable,
    P: FailurePolicy,
    //,
](
    var program: Effect[A, P.E, R],
    var environment: R,
    policy: P,
    *,
    var frames: Optional[RunFrames] = None,
) -> Outcome[A, P.E]:
    """Drive ANY outer `Effect[A, P.E, R]` at 0% idle CPU and classify via `policy`.
    """
    var exit = run_effect_exit(program^, environment^, frames=frames^)
    try:
        return Outcome[A, P.E].success(exit^.take())
    except reason:
        return Outcome[A, P.E].failure(classify(reason^, policy))
