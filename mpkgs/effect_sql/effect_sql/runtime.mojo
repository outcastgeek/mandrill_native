"""Caller-owned regional `effect_tokio` runtime and 0%-CPU outer SQL Effect runner.

Supports BOTH standalone SQL executables (`SqlTokioRuntime.prepare(...)`) and shared
integration with `mpkgs/asgi` (`SharedTokioRuntime.from_owned_raw(asgi_rt.shared_tokio_handle(), ...)`),
guaranteeing ZERO duplicate Tokio thread pools in multi-package applications.
"""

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
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.frames import RunFrames
from effect.runtime.ffi_runner import run_ffi_effect_exit
from .config import SqlTokioConfig
from .errors import SqlError
from .ffi import (
    CMojoAllocatorVTable,
    CMojoTokioConfig,
    SQL_OK,
    SQL_PENDING,
    ffi_bridge_shared_tokio_destroy,
    ffi_bridge_tokio_create,
    ffi_bridge_tokio_destroy,
    ffi_bridge_tokio_shared_handle,
    ffi_sql_run_mojo_effect_blocking,
)
from .memory import export_sql_region_allocator


struct _SharedTokioOwner(Movable, UnsafeAuditedCapture):
    var handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self.handle = handle

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_bridge_shared_tokio_destroy(self.handle)


struct SharedTokioRuntime(Movable, UnsafeAuditedCapture):
    """Ref-counted shared `SharedTokioHandle` owned in consumer's `control_memory`.

    Created from EITHER:
      - `SqlTokioRuntime.shared_runtime(control_memory)` (standalone SQL binaries), OR
      - `SharedTokioRuntime.from_owned_raw(asgi_rt.shared_tokio_handle(), control_memory)`
        (shared HTTP + SQL applications with zero duplicate Tokio thread pools).
    """

    var _owner: SharedSlot[_SharedTokioOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_SharedTokioOwner]):
        self._owner = owner^

    @staticmethod
    def from_owned_raw(
        raw_shared_handle: c_size_t, control_memory: PreparedMemory
    ) raises SqlError -> Self:
        if raw_shared_handle == c_size_t(0):
            raise SqlError.invalid()
        try:
            var slot = (
                control_memory.reserve[_SharedTokioOwner]()
                .initialize(_SharedTokioOwner(raw_shared_handle))
                .share()
            )
            return Self(slot^)
        except err:
            ffi_bridge_shared_tokio_destroy(raw_shared_handle)
            raise SqlError.from_memory(err)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def raw_handle(self) -> c_size_t:
        return self._owner.value().handle


struct _SqlTokioOwner(Movable, UnsafeAuditedCapture):
    var handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self.handle = handle

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_bridge_tokio_destroy(self.handle)


struct SqlTokioRuntime(Movable, UnsafeAuditedCapture):
    """Standalone regional `effect_tokio::RuntimeOwner::Regional` for pure-SQL executables.

    Backed strictly by the consumer's dedicated `Region[TokioSegment]`. When running inside
    an `asgi` host, skip creating this and use `SharedTokioRuntime.from_owned_raw(...)`
    with `asgi_rt.shared_tokio_handle()` instead.
    """

    var _owner: SharedSlot[_SqlTokioOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_SqlTokioOwner]):
        self._owner = owner^

    @staticmethod
    def prepare(
        tokio_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        segment_bytes: Int,
        alignment: Int,
        config: SqlTokioConfig,
    ) raises SqlError -> Self:
        config.validate()
        if (
            segment_bytes < 0
            or alignment <= 0
            or (alignment & (alignment - 1)) != 0
        ):
            raise SqlError.config()
        var vtable: CMojoAllocatorVTable
        try:
            vtable = export_sql_region_allocator(
                tokio_segment_allocator, control_memory
            )
        except err:
            raise SqlError.from_memory(err)

        var status = SqlError._BridgeDefect
        var raw_rt = ffi_bridge_tokio_create(
            vtable,
            c_size_t(segment_bytes),
            c_size_t(alignment),
            CMojoTokioConfig.from_config(config),
            status,
        )
        if raw_rt == c_size_t(0) or status != SQL_OK:
            raise SqlError.from_bridge_status(status)

        try:
            var slot = (
                control_memory.reserve[_SqlTokioOwner]()
                .initialize(_SqlTokioOwner(raw_rt))
                .share()
            )
            return Self(slot^)
        except err:
            ffi_bridge_tokio_destroy(raw_rt)
            raise SqlError.from_memory(err)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def raw_handle(self) -> c_size_t:
        return self._owner.value().handle

    def shared_tokio_raw_handle(self) -> c_size_t:
        """Clone an owned `SharedTokioHandle*` for injection into `SqlClient` or sibling bridges.
        """
        return ffi_bridge_tokio_shared_handle(self.raw_handle())

    def shared_runtime(
        self, control_memory: PreparedMemory
    ) raises SqlError -> SharedTokioRuntime:
        var raw = self.shared_tokio_raw_handle()
        return SharedTokioRuntime.from_owned_raw(raw, control_memory)


trait HasSqlTokioRuntime(HasMemory):
    """Selects the consumer's `SharedTokioRuntime` capability from `R`."""

    def sql_tokio_runtime(ref self) -> ref[self] SharedTokioRuntime:
        ...


# ---------------------------------------------------------------------------
# 0%-Idle-CPU Outer Effect Runner (`effect.runtime.ffi_runner.run_ffi_effect_exit`)
# ---------------------------------------------------------------------------


def run_sql_effect_exit[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasSqlTokioRuntime & Deinitable,
    //,
](
    var program: Effect[A, E, R],
    var environment: R,
    *,
    var frames: Optional[RunFrames] = None,
) -> Exit[A, E]:
    """Drive ANY outer `Effect[A, E, R]` on `SharedTokioRuntime` at 0% idle CPU.

    Delegates directly to `effect.runtime.ffi_runner.run_ffi_effect_exit`.
    """
    var rt_keepalive: SharedTokioRuntime
    var control_mem: PreparedMemory
    try:
        rt_keepalive = environment.sql_tokio_runtime().try_clone()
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
        ffi_sql_run_mojo_effect_blocking,
        SQL_OK,
        SQL_PENDING,
    ](rt_handle, control_mem, program^, environment^, frames=frames^)
    _ = rt_keepalive^
    return exit^


def run_sql_effect[
    A: Movable & Deinitable,
    R: HasSqlTokioRuntime & Deinitable,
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
    var exit = run_sql_effect_exit(program^, environment^, frames=frames^)
    try:
        return Outcome[A, P.E].success(exit^.take())
    except reason:
        return Outcome[A, P.E].failure(classify(reason^, policy))
