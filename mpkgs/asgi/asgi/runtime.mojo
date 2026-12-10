"""Caller-owned regional effect_tokio runtime capability and 0%-CPU outer Effect runner."""

from std.ffi import c_size_t
from std.utils.lock import BlockingScopedLock, BlockingSpinLock
from effect import (
    Effect,
    Exit,
    FailurePolicy,
    FailureReason,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
    RawEffectOperation,
    Refusal,
    RegionAllocator,
    RunDriver,
    RunObserver,
    SharedSlot,
    classify,
    start_raw_effect,
)
from effect.memory.frames import RunFrames
from effect.memory.storage import ReturnWaker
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
    CAsgiWakeFn,
    ffi_run_mojo_effect_blocking,
    ffi_tokio_runtime_create,
    ffi_tokio_runtime_destroy,
    ffi_tokio_runtime_is_cancelled,
    ffi_tokio_runtime_memory_report,
    ffi_tokio_runtime_request_cancel,
)
from .memory import (
    AsgiRustMemorySnapshot,
    export_region_allocator,
    pin_in_memory,
    pinned_ptr,
    unpin_and_drop,
)


struct _TokioRuntimeOwner(Movable, UnsafeAuditedCapture):
    var handle: c_size_t

    @staticmethod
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
        var vtable: CAsgiAllocatorVTable
        try:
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

        try:
            var slot = (
                control_memory.reserve[_TokioRuntimeOwner]()
                .initialize(_TokioRuntimeOwner(raw_rt))
                .share()
            )
            return Self(slot^)
        except err:
            ffi_tokio_runtime_destroy(raw_rt)
            raise AsgiError.from_memory(err)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def raw_handle(self) -> c_size_t:
        return self._owner.value().handle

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
# Cross-runtime wake helpers (shared by outer runner, host ops, tokio ops, driver)
# ---------------------------------------------------------------------------


struct _RustWakeSlot(Movable, UnsafeAuditedCapture):
    """Pre-admitted wake target allowing Mojo `ReturnWaker` to wake Rust's `WakeBridge`.
    """

    var gate: BlockingSpinLock
    var wake_ctx: c_size_t
    var wake_fn: Optional[CAsgiWakeFn]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        wake_ctx: c_size_t = c_size_t(0),
        wake_fn: Optional[CAsgiWakeFn] = None,
    ):
        self.gate = BlockingSpinLock()
        self.wake_ctx = wake_ctx
        self.wake_fn = wake_fn

    def set_target(mut self, wake_ctx: c_size_t, wake_fn: CAsgiWakeFn):
        with BlockingScopedLock(self.gate):
            self.wake_ctx = wake_ctx
            self.wake_fn = wake_fn

    def clear_target(mut self):
        with BlockingScopedLock(self.gate):
            self.wake_ctx = c_size_t(0)
            self.wake_fn = None

    def fire(self):
        var ptr = Pointer[Self, MutUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        var ctx: c_size_t
        var cb: Optional[CAsgiWakeFn]
        with BlockingScopedLock(ptr[].gate):
            ctx = ptr[].wake_ctx
            cb = ptr[].wake_fn
        if case .some(fn_ptr) = cb:
            if ctx != c_size_t(0):
                fn_ptr(ctx)


def _notify_rust_wake_slot(slot: _RustWakeSlot):
    slot.fire()


struct _MojoWakeBox(Movable):
    """Pinned inside consumer memory so Rust tasks wake Mojo's `ReturnWaker` cleanly.
    """

    var gate: BlockingSpinLock
    var waker: Optional[ReturnWaker]

    def __init__(out self, var waker: Optional[ReturnWaker] = None):
        self.gate = BlockingSpinLock()
        self.waker = waker^

    def install(mut self, var waker: ReturnWaker):
        var prev: Optional[ReturnWaker] = None
        with BlockingScopedLock(self.gate):
            if self.waker:
                prev = self.waker.take()
            self.waker = waker^
        _ = prev^

    def clear(mut self):
        var prev: Optional[ReturnWaker] = None
        with BlockingScopedLock(self.gate):
            if self.waker:
                prev = self.waker.take()
        _ = prev^

    def fire(mut self):
        var target: Optional[ReturnWaker] = None
        with BlockingScopedLock(self.gate):
            if self.waker:
                target = self.waker.take()
        if case .some(ref w) = target:
            w.notify()
        _ = target^


def _wake_mojo_from_rust(ctx: c_size_t) abi("C"):
    if ctx == c_size_t(0):
        return
    var box = pinned_ptr[_MojoWakeBox](ctx)
    box[].fire()


# ---------------------------------------------------------------------------
# 0%-Idle-CPU Outer Effect Runner (`effect_tokio::RuntimeOwner::block_on`)
# ---------------------------------------------------------------------------


struct _OuterDriverState[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable):
    var driver: RunDriver[RawEffectOperation[Self.A, Self.E, Self.R]]
    var wake_slot: SharedSlot[_RustWakeSlot]

    def __init__(
        out self,
        var driver: RunDriver[RawEffectOperation[Self.A, Self.E, Self.R]],
        var wake_slot: SharedSlot[_RustWakeSlot],
    ):
        self.driver = driver^
        self.wake_slot = wake_slot^

    def __deinit__(deinit self):
        self.wake_slot._unsafe_mut_pointer()[].clear_target()
        _ = self.driver^
        _ = self.wake_slot^


def _outer_install_waker[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](raw_drv: c_size_t, wake_ctx: c_size_t, wake_fn: CAsgiWakeFn) abi("C"):
    if raw_drv == c_size_t(0):
        return
    var state = pinned_ptr[_OuterDriverState[A, E, R]](raw_drv)
    state[].wake_slot._unsafe_mut_pointer()[].set_target(wake_ctx, wake_fn)
    try:
        var waker = ReturnWaker.from_shared[
            _RustWakeSlot, _notify_rust_wake_slot
        ](state[].wake_slot.try_clone())
        _ = state[].driver.register_waker(waker^)
    except:
        pass


def _outer_poll[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](raw_drv: c_size_t) abi("C") -> Int32:
    if raw_drv == c_size_t(0):
        return ASGI_OK
    var state = pinned_ptr[_OuterDriverState[A, E, R]](raw_drv)
    # Advance cooperative Mojo graph steps until either settled or natively parked.
    for _ in range(128):
        if state[].driver.poll():
            return ASGI_OK
        if state[].driver.wake_armed():
            try:
                var waker = ReturnWaker.from_shared[
                    _RustWakeSlot, _notify_rust_wake_slot
                ](state[].wake_slot.try_clone())
                _ = state[].driver.register_waker(waker^)
            except:
                state[].wake_slot.value().fire()
            return ASGI_PENDING
        if state[].driver.native_suspended():
            return ASGI_PENDING
    # Still making cooperative progress after 128 quantums: yield back to Tokio cleanly.
    state[].wake_slot.value().fire()
    return ASGI_PENDING


def _outer_cancel[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](raw_drv: c_size_t) abi("C"):
    if raw_drv == c_size_t(0):
        return
    var state = pinned_ptr[_OuterDriverState[A, E, R]](raw_drv)
    state[].driver.request_cancel()


def _outer_destroy[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](raw_drv: c_size_t) abi("C"):
    unpin_and_drop[_OuterDriverState[A, E, R]](raw_drv)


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

    Parks at 0% idle CPU with zero Mojo coroutine frames and preserves raw `Exit[A, E]`.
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

    var wake_slot: SharedSlot[_RustWakeSlot]
    try:
        wake_slot = (
            control_mem.reserve[_RustWakeSlot]()
            .initialize(_RustWakeSlot())
            .share()
        )
    except err:
        _ = program^
        _ = environment^
        _ = frames^
        return Exit[A, E].failure(
            FailureReason[E].refused(Refusal.from_memory(err))
        )

    var started = start_raw_effect(
        program^, environment^, wake=True, frames=frames^
    )
    var driver: RunDriver[RawEffectOperation[A, E, R]]
    var observer: RunObserver[A, FailureReason[E]]
    try:
        driver, observer = started^.take()
    except reason:
        return Exit[A, E].failure(reason^)

    var raw_drv: c_size_t
    try:
        raw_drv = pin_in_memory[_OuterDriverState[A, E, R]](
            control_mem,
            _OuterDriverState[A, E, R](driver^, wake_slot^),
        )
    except err:
        return Exit[A, E].failure(
            FailureReason[E].refused(Refusal.from_memory(err))
        )

    _ = ffi_run_mojo_effect_blocking(
        rt_handle,
        raw_drv,
        _outer_poll[A, E, R],
        _outer_cancel[A, E, R],
        _outer_destroy[A, E, R],
        _outer_install_waker[A, E, R],
    )

    var settled = observer.poll()
    _ = observer^
    _ = rt_keepalive^
    if settled:
        return settled.take()
    return Exit[A, E].failure(FailureReason[E].interrupted())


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
