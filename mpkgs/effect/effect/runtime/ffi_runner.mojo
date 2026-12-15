"""Shared 0%-idle-CPU outer Effect runner over a Rust FFI `block_on` callback.

Deduplicates the identical outer driver bridge used by `asgi.runtime.run_effect_exit`
and `effect_sql.runtime.run_sql_effect_exit` so every Rust-backed Tokio runtime shares
one audited implementation inside consumer-selected `PreparedMemory`.
"""

from std.ffi import c_size_t
from ..core.computation import Effect, Exit, HasMemory
from ..core.outcome import FailureReason, Refusal
from ..memory.ffi_bridge import (
    FfiWakeFn,
    RustWakeSlot,
    notify_rust_wake_slot,
    pin_in_memory,
    pinned_ptr,
    unpin_and_drop,
)
from ..memory.frames import RunFrames
from ..memory.storage import (
    MemoryError,
    PreparedMemory,
    ReturnWaker,
    SharedSlot,
)
from .async_run import (
    RawEffectOperation,
    RunDriver,
    RunObserver,
    start_raw_effect,
)

comptime FfiDriverPollFn = def(c_size_t) thin abi("C") -> Int32
comptime FfiDriverCancelFn = def(c_size_t) thin abi("C")
comptime FfiDriverDestroyFn = def(c_size_t) thin abi("C")
comptime FfiDriverInstallWakerFn = def(c_size_t, c_size_t, FfiWakeFn) thin abi(
    "C"
)
comptime FfiBlockingDriveFn = def(
    c_size_t,
    c_size_t,
    FfiDriverPollFn,
    FfiDriverCancelFn,
    FfiDriverDestroyFn,
    FfiDriverInstallWakerFn,
) thin -> Int32


struct _OuterDriverState[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable):
    var driver: RunDriver[RawEffectOperation[Self.A, Self.E, Self.R]]
    var wake_slot: SharedSlot[RustWakeSlot]

    def __init__(
        out self,
        var driver: RunDriver[RawEffectOperation[Self.A, Self.E, Self.R]],
        var wake_slot: SharedSlot[RustWakeSlot],
    ):
        self.driver = driver^
        self.wake_slot = wake_slot^

    def __deinit__(deinit self):
        self.wake_slot.value().clear_target()
        _ = self.driver^
        _ = self.wake_slot^


def _outer_install_waker[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](raw_drv: c_size_t, wake_ctx: c_size_t, wake_fn: FfiWakeFn) abi("C"):
    if raw_drv == c_size_t(0):
        return
    var state = pinned_ptr[_OuterDriverState[A, E, R]](raw_drv)
    state[].wake_slot.value().set_target(wake_ctx, wake_fn)
    try:
        var waker = ReturnWaker.from_shared[
            RustWakeSlot, notify_rust_wake_slot
        ](state[].wake_slot.try_clone())
        _ = state[].driver.register_waker(waker^)
    except:
        state[].wake_slot.value().fire()


comptime FFI_POLL_TURN_BUDGET: Int = 128


def _outer_poll[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    ok_status: Int32 = Int32(0),
    pending_status: Int32 = Int32(1),
    max_polls_per_turn: Int = FFI_POLL_TURN_BUDGET,
](raw_drv: c_size_t) abi("C") -> Int32:
    comptime assert (
        max_polls_per_turn > 0
    ), "max_polls_per_turn must be positive"
    if raw_drv == c_size_t(0):
        return ok_status
    var state = pinned_ptr[_OuterDriverState[A, E, R]](raw_drv)
    for _ in range(max_polls_per_turn):
        if state[].driver.poll():
            return ok_status
        if state[].driver.wake_armed():
            try:
                var waker = ReturnWaker.from_shared[
                    RustWakeSlot, notify_rust_wake_slot
                ](state[].wake_slot.try_clone())
                _ = state[].driver.register_waker(waker^)
            except:
                state[].wake_slot.value().fire()
            return pending_status
        if state[].driver.native_suspended():
            return pending_status
    state[].wake_slot.value().fire()
    return pending_status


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


def run_ffi_effect_exit[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    drive_blocking: FfiBlockingDriveFn,
    ok_status: Int32 = Int32(0),
    pending_status: Int32 = Int32(1),
    max_polls_per_turn: Int = FFI_POLL_TURN_BUDGET,
](
    runtime_handle: c_size_t,
    control_mem: PreparedMemory,
    var program: Effect[A, E, R],
    var environment: R,
    *,
    var frames: Optional[RunFrames] = None,
) -> Exit[A, E]:
    """Drive ANY outer `Effect[A, E, R]` via a Rust FFI `block_on` callback at 0% idle CPU.

    Caller retains any runtime keepalive for the duration of this call.
    """
    var wake_slot: SharedSlot[RustWakeSlot]
    try:
        wake_slot = (
            control_mem.reserve[RustWakeSlot]()
            .initialize(RustWakeSlot())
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

    _ = drive_blocking(
        runtime_handle,
        raw_drv,
        _outer_poll[A, E, R, ok_status, pending_status, max_polls_per_turn],
        _outer_cancel[A, E, R],
        _outer_destroy[A, E, R],
        _outer_install_waker[A, E, R],
    )

    var settled = observer.poll()
    _ = observer^
    if settled:
        return settled.take()
    return Exit[A, E].failure(FailureReason[E].interrupted())
