"""Owned native invocation context and origin-carrying factory contracts."""
from std.builtin._coroutine import Coroutine
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    HasMemory,
    MemoryError,
    SharedErasedLease,
)
from .poll import RunContext, _InheritedCancellation
from .wake import _RunWake, _WakeForwardRegistration
from .trace import TraceContext
from .cancellation import Cancellation, CancellationForwardRegistration


struct FutureCancellationForwarding(Movable, UnsafeAuditedCapture):
    """Own cancellation subscriptions without taking a source's wake waiter."""

    var _target: _RunWake
    var _request: Optional[_WakeForwardRegistration]
    var _inherited: Optional[_WakeForwardRegistration]
    var _external: Optional[CancellationForwardRegistration]
    var _token: Optional[CancellationForwardRegistration]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_RunWake]()
        require_owned_capture[_WakeForwardRegistration]()
        require_owned_capture[CancellationForwardRegistration]()

    def __init__(out self, *, var unsafe_target: _RunWake):
        """Internal: begin a transaction whose subscriptions are installed next.
        """
        self._target = unsafe_target^
        self._request = None
        self._inherited = None
        self._external = None
        self._token = None

    def same_target(self, target: _RunWake) -> Bool:
        return self._target.same_channel(target)

    def __deinit__(deinit self):
        _ = self._request^
        _ = self._inherited^
        _ = self._external^
        _ = self._token^
        _ = self._target^


struct FutureCancellation(Movable, UnsafeAuditedCapture):
    var _request: _RunWake
    var _upstream: _InheritedCancellation
    var _owns_scope: Bool

    def __init__(
        out self,
        var request: _RunWake,
        var upstream: _InheritedCancellation,
        *,
        owns_scope: Bool = False,
    ):
        """Retain a listener unless fresh runtime preparation owns its scope."""
        self._request = request^
        self._upstream = upstream^
        self._owns_scope = owns_scope

    def __deinit__(deinit self):
        self._close_scope()

    def _close_scope(mut self):
        """Close only this invocation's owning token after accepted settlement.
        """
        if self._owns_scope:
            self._owns_scope = False
            self._request.close()

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: counted wake/link owners contain no application borrows.
        pass

    def is_requested(self) -> Bool:
        return (
            self._request.cancellation_requested() or self._upstream.requested()
        )

    def is_closed(self) -> Bool:
        if self._request.is_closed():
            return True
        if case .some(ref wake) = self._upstream.wake:
            return wake.is_closed()
        return False

    def is_ready(self) -> Bool:
        return self.is_requested() or self.is_closed()

    def request(self):
        _ = self._request.request_cancel()

    def needs_cooperative_polling(self) -> Bool:
        """A flag-only inherited link cannot notify a parked native observer."""
        return Bool(self._upstream.upstream) and not Bool(self._upstream.wake)

    def forward_to(
        self, target: _RunWake, memory: PreparedMemory
    ) raises MemoryError -> FutureCancellationForwarding:
        """Transactionally retain all observable cancellation wake sources.

        Each subscription uses the existing source's forwarding protocol. If
        any admission fails, the local owner unlinks those already installed.
        """
        var forwarding = FutureCancellationForwarding(
            unsafe_target=target.try_clone()
        )
        forwarding._request = self._request.forward_to(target, memory)
        if case .some(ref wake) = self._upstream.wake:
            forwarding._inherited = wake.forward_to(target, memory)
        if case .some(ref external) = self._upstream.external:
            forwarding._external = external.forward_to(target, memory)
        if case .some(ref token) = self._upstream.token:
            forwarding._token = token.forward_to(target, memory)
        return forwarding^

    def try_clone(self) raises MemoryError -> Self:
        var upstream: Optional[SharedErasedLease] = None
        var wake: Optional[_RunWake] = None
        if case .some(ref link) = self._upstream.upstream:
            upstream = link.try_clone()
        if case .some(ref selected) = self._upstream.wake:
            wake = selected.try_clone()
        var external: Optional[Cancellation] = None
        var token: Optional[Cancellation] = None
        if self._upstream.external:
            external = self._upstream.external.value().try_clone()
        if self._upstream.token:
            token = self._upstream.token.value().try_clone()
        return Self(
            self._request.try_clone(),
            _InheritedCancellation(upstream^, wake^, external^, token^),
            owns_scope=False,
        )

    @inline(.always)
    def __await__(mut self) -> Bool:
        if self.is_ready():
            return True
        return self._request.__await__()


@fieldwise_init
struct FutureContext(Movable):
    var cancellation: FutureCancellation
    var trace: TraceContext
    var work: PreparedMemory
    var cleanup: PreparedMemory

    def take_cancellation(deinit self) -> FutureCancellation:
        return self.cancellation^

    def into_parts(
        deinit self,
    ) -> Tuple[
        FutureCancellation, TraceContext, PreparedMemory, PreparedMemory
    ]:
        """Transfer every owned invocation capability to a generic adapter."""
        return self.cancellation^, self.trace^, self.work^, self.cleanup^

    @staticmethod
    def _prepare(
        context: RunContext, memory: PreparedMemory
    ) raises MemoryError -> Self:
        var inherited = _InheritedCancellation(None, None)
        if context.mask_depth == 0:
            inherited = context._retain_inherited_cancellation()
        var cancellation = FutureCancellation(
            _RunWake.prepare(memory), inherited^, owns_scope=True
        )
        return Self(
            cancellation^,
            context.trace.try_clone(),
            memory.try_clone(),
            context.cleanup_memory(memory),
        )

    def is_cancelled(self) -> Bool:
        return self.cancellation.is_requested()

    def request_cancel(self):
        self.cancellation.request()

    def trace_context(ref self) -> ref[self] TraceContext:
        return self.trace

    def work_memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def cleanup_memory(ref self) -> ref[self] PreparedMemory:
        return self.cleanup


comptime NativeContext = FutureContext


trait _NativeFactory(Movable):
    comptime Value: Movable & Deinitable
    comptime Environment: HasMemory

    def make(
        ref self, ref environment: Self.Environment, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, context)._mlir_origin
    ]:
        raise MemoryError(MemoryError.UnsupportedRunContract)

    def make_once[
        origin: MutOrigin, //
    ](
        ref[origin] self,
        ref environment: Self.Environment,
        mut context: FutureContext,
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, context)._mlir_origin
    ]:
        raise MemoryError(MemoryError.UnsupportedRunContract)


trait FutureFactory(_NativeFactory):
    """Reusable native factory, borrowing its stable owned state per run."""

    def make(
        ref self, ref environment: Self.Environment, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, context)._mlir_origin
    ]:
        ...


trait OnceFutureFactory(_NativeFactory):
    """One admitted mutable factory, retained until its linear future settles.
    """

    def make_once[
        origin: MutOrigin, //
    ](
        ref[origin] self,
        ref environment: Self.Environment,
        mut context: FutureContext,
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, context)._mlir_origin
    ]:
        ...
