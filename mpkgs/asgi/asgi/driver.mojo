"""Monomorphized C-ABI trampolines driving RawEffectOperation[NoneType, E, R] + AsgiPolicy."""

from std.ffi import c_size_t
from effect import (
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    HasMemory,
    MemoryError,
    PreparedMemory,
    RawEffectOperation,
    RunCancellation,
    RunDriver,
    RunObserver,
    SharedSlot,
    start_raw_effect,
)
from effect.memory.frames import RunFrames
from effect.memory.storage import ReturnWaker
from .capabilities import HasAsgiRequestBinding
from .errors import AsgiError
from .ffi import (
    ASGI_ERR_DEFECT,
    ASGI_ERR_MEMORY_BUDGET,
    ASGI_ERR_MEMORY_NO_SLOT,
    ASGI_OK,
    ASGI_PENDING,
    ASGI_SCOPE_HTTP,
    ASGI_SCOPE_WEBSOCKET,
    CAsgiAppVTable,
    CAsgiHeaderPair,
    CAsgiSlice,
    CAsgiWakeFn,
    ffi_bridge_send_http_complete_static,
    ffi_bridge_send_ws_close,
    ffi_invocation_is_committed,
)
from .memory import pin_in_memory, pinned_ptr, unpin_and_drop
from .policy import AsgiPolicy
from .runtime import _RustWakeSlot, _notify_rust_wake_slot
from .types import AsgiConnection, AsgiScope

comptime _PHASE_APP = UInt8(0)
comptime _PHASE_ON_ERROR = UInt8(1)
comptime _PHASE_DONE = UInt8(2)


struct _MojoAppContext[
    E: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](Movable):
    """Pinned host-lifetime context shared immutably across concurrent Tokio workers.
    """

    var shared_services: SharedSlot[Self.R.SharedServices]
    var driver_memory: PreparedMemory
    var cleanup_memory: PreparedMemory
    var app_recipe: Effect[NoneType, Self.E, Self.R]
    var policy: AsgiPolicy[Self.E, Self.R]
    var on_memory: def(MemoryError) thin -> Self.E

    def __init__(
        out self,
        var shared_services: SharedSlot[Self.R.SharedServices],
        var driver_memory: PreparedMemory,
        var cleanup_memory: PreparedMemory,
        var app_recipe: Effect[NoneType, Self.E, Self.R],
        policy: AsgiPolicy[Self.E, Self.R],
        on_memory: def(MemoryError) thin -> Self.E,
    ):
        self.shared_services = shared_services^
        self.driver_memory = driver_memory^
        self.cleanup_memory = cleanup_memory^
        self.app_recipe = app_recipe^
        self.policy = policy
        self.on_memory = on_memory


struct _MojoInvocationDriver[
    E: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](Movable):
    """Per-invocation driver owning `RunDriver[RawEffectOperation]` inside `AsgiDriverSegment`.
    """

    var app_ctx: c_size_t
    var rust_invocation: c_size_t
    var scope_kind: UInt8
    var phase: UInt8
    var driver: Optional[
        RunDriver[RawEffectOperation[NoneType, Self.E, Self.R]]
    ]
    var observer: Optional[RunObserver[NoneType, FailureReason[Self.E]]]
    var wake_slot: SharedSlot[_RustWakeSlot]
    var cancel: RunCancellation

    def __init__(
        out self,
        app_ctx: c_size_t,
        rust_invocation: c_size_t,
        scope_kind: UInt8,
        var driver: RunDriver[RawEffectOperation[NoneType, Self.E, Self.R]],
        var observer: RunObserver[NoneType, FailureReason[Self.E]],
        var wake_slot: SharedSlot[_RustWakeSlot],
        var cancel: RunCancellation,
    ):
        self.app_ctx = app_ctx
        self.rust_invocation = rust_invocation
        self.scope_kind = scope_kind
        self.phase = _PHASE_APP
        self.driver = driver^
        self.observer = observer^
        self.wake_slot = wake_slot^
        self.cancel = cancel^

    def __deinit__(deinit self):
        self.wake_slot._unsafe_mut_pointer()[].clear_target()
        _ = self.driver^
        _ = self.observer^
        _ = self.cancel^
        _ = self.wake_slot^


def _send_default_http_error(inv: c_size_t, status: UInt16, body: StaticString):
    var hdr = CAsgiHeaderPair(
        CAsgiSlice.from_static("content-type"),
        CAsgiSlice.from_static("text/plain"),
    )
    _ = ffi_bridge_send_http_complete_static(
        inv,
        status,
        c_size_t(Int(Pointer(to=hdr))),
        c_size_t(1),
        CAsgiSlice.from_static(body),
    )


def _register_driver_waker[
    E: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](mut drv: _MojoInvocationDriver[E, R]):
    if drv.driver:
        try:
            var waker = ReturnWaker.from_shared[
                _RustWakeSlot, _notify_rust_wake_slot
            ](drv.wake_slot.try_clone())
            _ = drv.driver.value().register_waker(waker^)
        except:
            drv.wake_slot.value().fire()


def _trampoline_start[
    E: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](
    app_ctx: c_size_t,
    rust_invocation: c_size_t,
    scope_kind: UInt8,
    rust_wake_ctx: c_size_t,
    rust_wake_fn: CAsgiWakeFn,
    out_driver: Pointer[c_size_t, MutUntrackedOrigin],
) abi("C") -> Int32:
    if app_ctx == c_size_t(0) or Int(out_driver) == 0:
        return ASGI_ERR_DEFECT
    ref ctx = pinned_ptr[_MojoAppContext[E, R]](app_ctx)[]
    try:
        var cancel = RunCancellation.prepare(ctx.driver_memory)
        var conn = AsgiConnection.from_raw(rust_invocation, scope_kind)
        var req_env = R.bind_request(
            ctx.shared_services.value(), conn, cancel.try_clone()
        )
        var frames = RunFrames.new(
            ctx.driver_memory.try_clone(), ctx.cleanup_memory.try_clone()
        )
        var app_copy = ctx.app_recipe.try_clone_shared()
        var started = start_raw_effect(
            app_copy^, req_env^, wake=True, frames=frames^
        )
        var driver: RunDriver[RawEffectOperation[NoneType, E, R]]
        var observer: RunObserver[NoneType, FailureReason[E]]
        try:
            driver, observer = started^.take()
        except reason:
            _ = reason^
            return ASGI_ERR_MEMORY_NO_SLOT
        var wake_slot = (
            ctx.driver_memory.reserve[_RustWakeSlot]()
            .initialize(_RustWakeSlot(rust_wake_ctx, rust_wake_fn))
            .share()
        )
        var waker = ReturnWaker.from_shared[
            _RustWakeSlot, _notify_rust_wake_slot
        ](wake_slot.try_clone())
        _ = driver.register_waker(waker^)
        var raw_drv = pin_in_memory[_MojoInvocationDriver[E, R]](
            ctx.driver_memory,
            _MojoInvocationDriver[E, R](
                app_ctx,
                rust_invocation,
                scope_kind,
                driver^,
                observer^,
                wake_slot^,
                cancel^,
            ),
        )
        out_driver[] = raw_drv
        return ASGI_OK
    except error:
        if error.code == MemoryError.NoSlot:
            return ASGI_ERR_MEMORY_NO_SLOT
        return ASGI_ERR_MEMORY_BUDGET


def _notify_on_exit[
    E: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](policy: AsgiPolicy[E, R], var exit: Exit[NoneType, E], scope: AsgiScope,):
    if case .some(cb) = policy.on_exit:
        cb(exit^, scope)
    else:
        _ = exit^


def _handle_app_settlement[
    E: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](
    mut drv: _MojoInvocationDriver[E, R],
    ref ctx: _MojoAppContext[E, R],
    var exit: Exit[NoneType, E],
) -> Bool:
    """Apply `AsgiPolicy[E, R]` to raw `Exit[NoneType, E]`.

    Returns `True` if invocation is completely finished, `False` if transitioned to
    `on_error` recovery driver (which is never entered recursively).
    """
    var scope = AsgiScope(drv.rust_invocation, drv.scope_kind)
    if exit.is_success():
        _notify_on_exit(ctx.policy, exit^, scope)
        return True

    var reason: FailureReason[E]
    try:
        _ = exit^.take()
        return True
    except err_reason:
        reason = err_reason^

    # 1. Expected domain error E -> run `on_error` ONCE if HTTP and uncommitted.
    if reason.is_expected():
        if (
            drv.phase == _PHASE_APP
            and drv.scope_kind == ASGI_SCOPE_HTTP
            and not ffi_invocation_is_committed(drv.rust_invocation)
        ):
            var domain_err: E
            try:
                domain_err = reason^.take_expected()
            except other_reason:
                _notify_on_exit(
                    ctx.policy,
                    Exit[NoneType, E].failure(other_reason^),
                    scope,
                )
                return True
            try:
                var err_construction = EffectConstruction[E, R](
                    ctx.driver_memory.try_clone(), ctx.on_memory
                )
                var recovery = ctx.policy.on_error(
                    domain_err^, err_construction
                )
                var err_env = R.bind_request(
                    ctx.shared_services.value(),
                    AsgiConnection.from_raw(
                        drv.rust_invocation, drv.scope_kind
                    ),
                    drv.cancel.try_clone(),
                )
                var frames = RunFrames.new(
                    ctx.driver_memory.try_clone(),
                    ctx.cleanup_memory.try_clone(),
                )
                var started = start_raw_effect(
                    recovery^, err_env^, wake=True, frames=frames^
                )
                var err_drv: RunDriver[RawEffectOperation[NoneType, E, R]]
                var err_obs: RunObserver[NoneType, FailureReason[E]]
                try:
                    err_drv, err_obs = started^.take()
                except start_reason:
                    _notify_on_exit(
                        ctx.policy,
                        Exit[NoneType, E].failure(start_reason^),
                        scope,
                    )
                    return True
                drv.phase = _PHASE_ON_ERROR
                drv.driver = err_drv^
                drv.observer = err_obs^
                _register_driver_waker(drv)
                return False
            except err:
                _ = err^
                if (
                    ctx.policy.host.send_default_500_on_defect
                    and not ffi_invocation_is_committed(drv.rust_invocation)
                ):
                    _send_default_http_error(
                        drv.rust_invocation,
                        UInt16(500),
                        "Internal Server Error",
                    )
                return True
        # Already committed, non-HTTP, or already inside on_error: report to on_exit.
        _notify_on_exit(ctx.policy, Exit[NoneType, E].failure(reason^), scope)
        return True

    # 2. Interruption (client disconnect / host drain): NEVER call on_error.
    if reason.is_interrupted():
        _notify_on_exit(ctx.policy, Exit[NoneType, E].failure(reason^), scope)
        return True

    # 3. Defect: NEVER call on_error; send default 500 or WS 1011 if uncommitted.
    var is_defect = False
    var is_finalization = False
    var is_refusal = False
    try:
        var d = reason^.take_defect()
        is_defect = True
        reason = FailureReason[E].defected(d^)
    except other:
        try:
            var f = other^.take_finalization()
            is_finalization = True
            if (
                f.primary.is_defect()
                and drv.scope_kind == ASGI_SCOPE_HTTP
                and ctx.policy.host.send_default_500_on_defect
                and not ffi_invocation_is_committed(drv.rust_invocation)
            ):
                _send_default_http_error(
                    drv.rust_invocation, UInt16(500), "Internal Server Error"
                )
            reason = FailureReason[E].finalization_failed(f^)
        except rem:
            is_refusal = True
            reason = rem^

    if is_defect:
        if (
            drv.scope_kind == ASGI_SCOPE_HTTP
            and ctx.policy.host.send_default_500_on_defect
            and not ffi_invocation_is_committed(drv.rust_invocation)
        ):
            _send_default_http_error(
                drv.rust_invocation, UInt16(500), "Internal Server Error"
            )
        elif drv.scope_kind == ASGI_SCOPE_WEBSOCKET:
            _ = ffi_bridge_send_ws_close(
                drv.rust_invocation,
                UInt16(1011),
                CAsgiSlice.from_static("internal error"),
            )
    elif is_refusal and not is_finalization:
        if (
            drv.scope_kind == ASGI_SCOPE_HTTP
            and ctx.policy.host.send_default_503_on_refusal
            and not ffi_invocation_is_committed(drv.rust_invocation)
        ):
            _send_default_http_error(
                drv.rust_invocation, UInt16(503), "Service Unavailable"
            )

    _notify_on_exit(ctx.policy, Exit[NoneType, E].failure(reason^), scope)
    return True


def _trampoline_poll[
    E: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](raw_drv: c_size_t) abi("C") -> Int32:
    if raw_drv == c_size_t(0):
        return ASGI_OK
    ref drv = pinned_ptr[_MojoInvocationDriver[E, R]](raw_drv)[]
    if drv.phase == _PHASE_DONE:
        return ASGI_OK
    ref ctx = pinned_ptr[_MojoAppContext[E, R]](drv.app_ctx)[]

    for _ in range(128):
        if not drv.driver:
            drv.phase = _PHASE_DONE
            return ASGI_OK
        var settled = drv.driver.value().poll()
        if settled:
            drv.driver = None
            var exit = Exit[NoneType, E].success(None)
            if drv.observer:
                var obs = drv.observer.take()
                var maybe_exit = obs.poll()
                if maybe_exit:
                    exit = maybe_exit.take()
            var finished = _handle_app_settlement(drv, ctx, exit^)
            if finished:
                drv.phase = _PHASE_DONE
                return ASGI_OK
            # Transitioned into on_error recovery driver; continue polling it immediately.
            continue
        if drv.driver.value().wake_armed():
            _register_driver_waker(drv)
            return ASGI_PENDING
        if drv.driver.value().native_suspended():
            return ASGI_PENDING

    # Yield back to Tokio scheduler without losing progress.
    drv.wake_slot.value().fire()
    return ASGI_PENDING


def _trampoline_cancel[
    E: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](raw_drv: c_size_t) abi("C"):
    if raw_drv == c_size_t(0):
        return
    ref drv = pinned_ptr[_MojoInvocationDriver[E, R]](raw_drv)[]
    _ = drv.cancel.request()
    if drv.driver:
        drv.driver.value().request_cancel()


def _trampoline_destroy[
    E: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](raw_drv: c_size_t) abi("C"):
    unpin_and_drop[_MojoInvocationDriver[E, R]](raw_drv)


def make_app_vtable[
    E: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](app_ctx: c_size_t) -> CAsgiAppVTable:
    """Generate the monomorphized C-ABI `AsgiAppVTable` at compile time."""
    return CAsgiAppVTable(
        app_ctx,
        _trampoline_start[E, R],
        _trampoline_poll[E, R],
        _trampoline_cancel[E, R],
        _trampoline_destroy[E, R],
    )
