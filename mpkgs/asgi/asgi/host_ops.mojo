"""Non-blocking with_host acquire/drain PendingOperations bridged via ReturnWaker."""

from std.ffi import c_size_t
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    FailureReason,
    HasCancellation,
    LibraryDefect,
    MemoryError,
    Outcome,
    PendingOperation,
    PreparedMemory,
    Refusal,
    RunContext,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.memory.ffi_bridge import (
    MojoWakeBox,
    pin_in_memory,
    pinned_ptr,
    unpin_and_drop,
    wake_mojo_from_rust,
)
from .capabilities import HasAsgiHostMemory, HasAsgiRequestBinding
from .config import AsgiHostCapacities
from .driver import _MojoAppContext, make_app_vtable
from .errors import AsgiError
from .ffi import (
    ASGI_OK,
    ASGI_PENDING,
    CAsgiBoundAddr,
    CAsgiHostCapacities,
    CAsgiSlice,
    ffi_host_destroy,
    ffi_host_poll_ready,
    ffi_host_poll_shutdown,
    ffi_host_request_shutdown,
    ffi_host_start,
    ffi_tokio_runtime_is_cancelled,
)
from .policy import AsgiPolicy
from .runtime import HasTokioRuntime
from .types import AsgiBoundAddress, AsgiExtensions, AsgiHost


struct _LiveHostState[
    Err: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Shared host owner guaranteeing teardown even if dropped before drain completes.
    """

    var host_handle: c_size_t
    var app_ctx_handle: c_size_t
    var bound_addr: AsgiBoundAddress
    var extensions: Optional[AsgiExtensions]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        host_handle: c_size_t,
        app_ctx_handle: c_size_t,
        var bound_addr: AsgiBoundAddress,
        var extensions: Optional[AsgiExtensions],
    ):
        self.host_handle = host_handle
        self.app_ctx_handle = app_ctx_handle
        self.bound_addr = bound_addr^
        self.extensions = extensions^

    def destroy_handles(mut self):
        if self.host_handle != c_size_t(0):
            ffi_host_destroy(self.host_handle)
            self.host_handle = c_size_t(0)
        if self.app_ctx_handle != c_size_t(0):
            unpin_and_drop[_MojoAppContext[Self.Err, Self.R]](
                self.app_ctx_handle
            )
            self.app_ctx_handle = c_size_t(0)
        self.extensions = None

    def __deinit__(deinit self):
        self.destroy_handles()


struct _LiveHostLease[
    Err: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](Movable, UnsafeAuditedCapture):
    var _slot: SharedSlot[_LiveHostState[Self.Err, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()
        require_owned_capture[Self.R]()

    def __init__(
        out self, var slot: SharedSlot[_LiveHostState[Self.Err, Self.R]]
    ):
        self._slot = slot^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._slot.try_clone())

    def host(self) -> AsgiHost:
        ref st = self._slot.value()
        return AsgiHost(st.host_handle, st.bound_addr.copy())

    def raw_host_handle(self) -> c_size_t:
        return self._slot.value().host_handle

    def destroy_handles(mut self):
        self._slot._unsafe_mut_pointer()[].destroy_handles()


# ---------------------------------------------------------------------------
# 1. Non-blocking Host Acquire PendingOperation (Lifespan startup + TCP bind)
# ---------------------------------------------------------------------------


struct _HostStartCapture[
    Err: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](Movable, UnsafeAuditedCapture):
    var bind_address: String
    var root_path: String
    var capacities: AsgiHostCapacities
    var policy: AsgiPolicy[Self.Err, Self.R]
    var application: Optional[Effect[NoneType, Self.Err, Self.R]]
    var extensions: Optional[AsgiExtensions]
    var fast_sync_addr: c_size_t
    var on_memory: def(MemoryError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var bind_address: String,
        var root_path: String,
        capacities: AsgiHostCapacities,
        policy: AsgiPolicy[Self.Err, Self.R],
        var application: Effect[NoneType, Self.Err, Self.R],
        var extensions: Optional[AsgiExtensions],
        fast_sync_addr: c_size_t,
        on_memory: def(MemoryError) thin -> Self.Err,
    ):
        self.bind_address = bind_address^
        self.root_path = root_path^
        self.capacities = capacities
        self.policy = policy
        self.application = application^
        self.extensions = extensions^
        self.fast_sync_addr = fast_sync_addr
        self.on_memory = on_memory

    def into_parts(
        deinit self,
    ) -> Tuple[
        String,
        String,
        AsgiHostCapacities,
        AsgiPolicy[Self.Err, Self.R],
        Optional[Effect[NoneType, Self.Err, Self.R]],
        Optional[AsgiExtensions],
        c_size_t,
        def(MemoryError) thin -> Self.Err,
    ]:
        return (
            self.bind_address^,
            self.root_path^,
            self.capacities,
            self.policy,
            self.application^,
            self.extensions^,
            self.fast_sync_addr,
            self.on_memory,
        )


struct _HostStartOp[
    Err: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = _LiveHostLease[Self.Err, Self.R]
    comptime E = FailureReason[Self.Err]

    var rt_handle: c_size_t
    var driver_mem: PreparedMemory
    var bind_address: String
    var root_path: String
    var capacities: AsgiHostCapacities
    var app_ctx_handle: c_size_t
    var fast_sync_addr: c_size_t
    var extensions: Optional[AsgiExtensions]
    var native_error: def(AsgiError) thin -> Self.Err
    var host_handle: c_size_t
    var wake_ctx: c_size_t
    var init_error: Optional[FailureReason[Self.Err]]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        rt_handle: c_size_t,
        var driver_mem: PreparedMemory,
        var bind_address: String,
        var root_path: String,
        capacities: AsgiHostCapacities,
        app_ctx_handle: c_size_t,
        fast_sync_addr: c_size_t,
        var extensions: Optional[AsgiExtensions],
        native_error: def(AsgiError) thin -> Self.Err,
        var init_error: Optional[FailureReason[Self.Err]] = None,
    ):
        self.rt_handle = rt_handle
        self.driver_mem = driver_mem^
        self.bind_address = bind_address^
        self.root_path = root_path^
        self.capacities = capacities
        self.app_ctx_handle = app_ctx_handle
        self.fast_sync_addr = fast_sync_addr
        self.extensions = extensions^
        self.native_error = native_error
        self.host_handle = c_size_t(0)
        self.wake_ctx = c_size_t(0)
        self.init_error = init_error^
        self.done = False

    def _cleanup_aborted(mut self):
        if self.host_handle != c_size_t(0):
            ffi_host_destroy(self.host_handle)
            self.host_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)
        if self.app_ctx_handle != c_size_t(0):
            unpin_and_drop[_MojoAppContext[Self.Err, Self.R]](
                self.app_ctx_handle
            )
            self.app_ctx_handle = c_size_t(0)
        self.extensions = None

    def __deinit__(deinit self):
        self._cleanup_aborted()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.init_error:
            self.done = True
            self._cleanup_aborted()
            return Outcome[Self.A, Self.E].failure(self.init_error.take())
        if context.interrupted():
            self.done = True
            self._cleanup_aborted()
            return Outcome[Self.A, Self.E].failure(Self.E.interrupted())
        if self.host_handle == c_size_t(0):
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[MojoWakeBox](
                    self.driver_mem, MojoWakeBox(maybe_waker^)
                )
            except err:
                self.done = True
                self._cleanup_aborted()
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(err))
                )
            var ext_ptr = c_size_t(0)
            if case .some(ref ext) = self.extensions:
                ext_ptr = ext.raw_handle()
            var vtable = make_app_vtable[Self.Err, Self.R](
                self.app_ctx_handle, self.fast_sync_addr
            )
            var st = Int32(-1)
            var addr_bytes = self.bind_address.as_bytes()
            var root_bytes = self.root_path.as_bytes()
            self.host_handle = ffi_host_start(
                self.rt_handle,
                CAsgiHostCapacities.from_config(self.capacities),
                vtable,
                CAsgiSlice.from_span(addr_bytes),
                CAsgiSlice.from_span(root_bytes),
                ext_ptr,
                self.wake_ctx,
                wake_mojo_from_rust,
                st,
            )
            if self.host_handle == c_size_t(0) or st != ASGI_OK:
                self.done = True
                self._cleanup_aborted()
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(
                        self.native_error(AsgiError.from_status(st))
                    )
                )
        var raw_addr = CAsgiBoundAddr.zeroed()
        var ready_st = ffi_host_poll_ready(self.host_handle, raw_addr)
        if ready_st == ASGI_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._cleanup_aborted()
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            return None
        if ready_st != ASGI_OK:
            self.done = True
            self._cleanup_aborted()
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(
                    self.native_error(AsgiError.from_status(ready_st))
                )
            )
        var host_h = self.host_handle
        var app_h = self.app_ctx_handle
        self.host_handle = c_size_t(0)
        self.app_ctx_handle = c_size_t(0)
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)
        var ext_opt = self.extensions^
        self.extensions = None
        self.done = True
        var bound_addr: AsgiBoundAddress
        try:
            bound_addr = AsgiBoundAddress.from_c(raw_addr)
        except addr_err:
            ffi_host_destroy(host_h)
            unpin_and_drop[_MojoAppContext[Self.Err, Self.R]](app_h)
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(self.native_error(addr_err))
            )
        try:
            var slot = (
                self.driver_mem.reserve[_LiveHostState[Self.Err, Self.R]]()
                .initialize(
                    _LiveHostState[Self.Err, Self.R](
                        host_h,
                        app_h,
                        bound_addr^,
                        ext_opt^,
                    )
                )
                .share()
            )
            return Outcome[Self.A, Self.E].success(
                _LiveHostLease[Self.Err, Self.R](slot^)
            )
        except err:
            ffi_host_destroy(host_h)
            unpin_and_drop[_MojoAppContext[Self.Err, Self.R]](app_h)
            return Outcome[Self.A, Self.E].failure(
                Self.E.refused(Refusal.from_memory(err))
            )

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _make_host_start_op[
    Err: Movable & Deinitable,
    R: HasTokioRuntime & HasAsgiHostMemory & HasAsgiRequestBinding & Deinitable,
](
    var cap: _HostStartCapture[Err, R], mut env: R, ctx: RunContext
) raises MemoryError -> _HostStartOp[Err, R]:
    var (
        bind_address,
        root_path,
        capacities,
        policy,
        app_opt,
        ext_copy,
        fast_sync_addr,
        on_memory,
    ) = (
        cap^.into_parts()
    )
    var driver_mem = env.asgi_driver_memory().try_clone()
    var cleanup_mem = env.asgi_cleanup_memory().try_clone()
    var rt_handle = env.tokio_runtime().raw_handle()
    if not app_opt:
        return _HostStartOp[Err, R](
            rt_handle,
            driver_mem^,
            bind_address^,
            root_path^,
            capacities,
            c_size_t(0),
            c_size_t(0),
            ext_copy^,
            policy.native_error,
            FailureReason[Err].expected(
                policy.native_error(AsgiError.invalid())
            ),
        )
    var app_local = app_opt.take()
    var promoted_app = app_local.try_clone_recipe(driver_mem)
    var services = env.snapshot_host_services()
    var services_slot = (
        driver_mem.reserve[R.SharedServices]().initialize(services^).share()
    )
    var app_ctx_handle = pin_in_memory[_MojoAppContext[Err, R]](
        driver_mem,
        _MojoAppContext[Err, R](
            services_slot^,
            driver_mem.try_clone(),
            cleanup_mem^,
            promoted_app^,
            policy,
            on_memory,
        ),
    )
    return _HostStartOp[Err, R](
        rt_handle,
        driver_mem^,
        bind_address^,
        root_path^,
        capacities,
        app_ctx_handle,
        fast_sync_addr,
        ext_copy^,
        policy.native_error,
    )


# ---------------------------------------------------------------------------
# 2. Non-blocking Host Drain PendingOperation (HostPolicy::drain + lifespan.shutdown)
# ---------------------------------------------------------------------------


struct _HostDrainCapture[
    Err: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](Movable, UnsafeAuditedCapture):
    var lease: Optional[_LiveHostLease[Self.Err, Self.R]]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var lease: _LiveHostLease[Self.Err, Self.R],
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.lease = lease^
        self.native_error = native_error


struct _HostDrainOp[
    Err: Movable & Deinitable,
    R: HasAsgiRequestBinding & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var lease: Optional[_LiveHostLease[Self.Err, Self.R]]
    var cleanup_mem: PreparedMemory
    var native_error: def(AsgiError) thin -> Self.Err
    var wake_ctx: c_size_t
    var requested: Bool
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var lease: Optional[_LiveHostLease[Self.Err, Self.R]],
        var cleanup_mem: PreparedMemory,
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.lease = lease^
        self.cleanup_mem = cleanup_mem^
        self.native_error = native_error
        self.wake_ctx = c_size_t(0)
        self.requested = False
        self.done = False

    def _finish_cleanup(mut self):
        if self.lease:
            self.lease.value().destroy_handles()
        self.lease = None
        if self.wake_ctx != c_size_t(0):
            unpin_and_drop[MojoWakeBox](self.wake_ctx)
            self.wake_ctx = c_size_t(0)

    def __deinit__(deinit self):
        self._finish_cleanup()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        if not self.lease:
            self.done = True
            return Outcome[NoneType, Self.E].success(None)
        var host_h = self.lease.value().raw_host_handle()
        if host_h == c_size_t(0):
            self.done = True
            self._finish_cleanup()
            return Outcome[NoneType, Self.E].success(None)
        if not self.requested:
            self.requested = True
            try:
                var maybe_waker = context.arm_return_waker()
                self.wake_ctx = pin_in_memory[MojoWakeBox](
                    self.cleanup_mem, MojoWakeBox(maybe_waker^)
                )
            except err:
                self.done = True
                self._finish_cleanup()
                return Outcome[NoneType, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(err))
                )
            ffi_host_request_shutdown(host_h)
        var st = ffi_host_poll_shutdown(
            host_h, self.wake_ctx, wake_mojo_from_rust
        )
        if st == ASGI_PENDING:
            try:
                var maybe_waker = context.arm_return_waker()
                if case .some(var w) = maybe_waker^:
                    pinned_ptr[MojoWakeBox](self.wake_ctx)[].install(w^)
            except mem_err:
                self.done = True
                self._finish_cleanup()
                return Outcome[NoneType, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(mem_err))
                )
            return None
        self.done = True
        self._finish_cleanup()
        if st == ASGI_OK:
            return Outcome[NoneType, Self.E].success(None)
        return Outcome[NoneType, Self.E].failure(
            Self.E.expected(self.native_error(AsgiError.from_status(st)))
        )

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _make_host_drain_op[
    Err: Movable & Deinitable,
    R: HasAsgiHostMemory & HasAsgiRequestBinding & Deinitable,
](
    cap: _HostDrainCapture[Err, R], mut env: R, ctx: RunContext
) raises MemoryError -> _HostDrainOp[Err, R]:
    var cloned: Optional[_LiveHostLease[Err, R]] = None
    if case .some(ref l) = cap.lease:
        cloned = l.try_clone()
    return _HostDrainOp[Err, R](
        cloned^,
        env.asgi_cleanup_memory().try_clone(),
        cap.native_error,
    )


def _host_drain_effect[
    Err: Movable & Deinitable,
    R: HasAsgiHostMemory & HasAsgiRequestBinding & Deinitable,
](
    construction: EffectConstruction[Err, R],
    var lease: _LiveHostLease[Err, R],
    native_error: def(AsgiError) thin -> Err,
) -> Effect[NoneType, Err, R]:
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _HostDrainCapture[Err, R],
        _HostDrainOp[Err, R],
        _make_host_drain_op[Err, R],
    ](construction, _HostDrainCapture[Err, R](lease^, native_error))


# ---------------------------------------------------------------------------
# 3. 0%-CPU Wait-For-Cancellation PendingOperation (used by AsgiServer.run)
# ---------------------------------------------------------------------------


struct _WaitForCancelOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var rt_handle: c_size_t
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(out self, rt_handle: c_size_t):
        self.rt_handle = rt_handle
        self.done = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        if context.interrupted():
            self.done = True
            return Outcome[NoneType, Self.E].success(None)
        if self.rt_handle != c_size_t(0) and ffi_tokio_runtime_is_cancelled(
            self.rt_handle
        ):
            self.done = True
            return Outcome[NoneType, Self.E].success(None)
        try:
            _ = context.arm_return_waker()
        except mem_err:
            self.done = True
            return Outcome[NoneType, Self.E].failure(
                Self.E.refused(Refusal.from_memory(mem_err))
            )
        return None

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


@fieldwise_init
struct _UnitCap(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _make_wait_for_cancel_op[
    Err: Movable & Deinitable,
    R: HasTokioRuntime & HasCancellation & Deinitable,
](
    cap: _UnitCap, mut env: R, ctx: RunContext
) raises MemoryError -> _WaitForCancelOp[Err]:
    return _WaitForCancelOp[Err](env.tokio_runtime().raw_handle())


def asgi_wait_for_shutdown[
    Err: Movable & Deinitable,
    R: HasTokioRuntime & HasCancellation & Deinitable,
](construction: EffectConstruction[Err, R]) -> Effect[NoneType, Err, R]:
    """Park at 0% idle CPU until host cancellation (SIGINT/SIGTERM or `request_cancel`).
    """
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _UnitCap,
        _WaitForCancelOp[Err],
        _make_wait_for_cancel_op[Err, R],
    ](construction, _UnitCap())
