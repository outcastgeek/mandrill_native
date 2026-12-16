"""Use the existing owned Effect fork for an admitted Request operation."""
from std.builtin.rebind import rebind_var
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError
from ..runtime.poll import PendingOperation, RunContext
from ._request_loader import _LoaderCell, _LoaderEnvironment
from ._request_roles import RequestResolverError


struct _TakeRequestOperation[
    Op: PendingOperation, Domain: Movable & Deinitable
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.Op.A
    comptime E = Self.Op.E
    var _operation: Optional[Self.Op]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.E == FailureReason[RequestResolverError[Self.Domain]]
        ), "request operation error must remain unclassified"
        require_owned_capture[Self.Op]()

    def __init__(out self, var operation: Optional[Self.Op]):
        self._operation = operation^

    @staticmethod
    def take(
        capture: SharedSlot[_LoaderCell[Self.Op]], mut env: _LoaderEnvironment
    ) -> Self:
        var operation = capture._unsafe_mut_pointer()[].take()
        _ = capture
        return Self(operation^)

    @staticmethod
    def start(
        capture: SharedSlot[_LoaderCell[Self.Op]],
        mut env: _LoaderEnvironment,
        context: RunContext,
    ) raises MemoryError -> Self:
        return Self.take(capture, env)

    def cancelled(self) -> Self.E:
        return rebind_var[Self.E](
            FailureReason[RequestResolverError[Self.Domain]].interrupted()
        )

    def driver_lost(self) -> Self.E:
        return rebind_var[Self.E](
            FailureReason[RequestResolverError[Self.Domain]].defected(
                Defect.library(LibraryDefect.RunDriverDropped)
            )
        )

    def request_interrupt(mut self):
        if self._operation:
            self._operation.value().request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        if self._operation:
            return self._operation.value().settle_driver_loss()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self._operation:
            var reason = FailureReason[
                RequestResolverError[Self.Domain]
            ].expected(RequestResolverError[Self.Domain].input_consumed())
            return Outcome[Self.A, Self.E].failure(rebind_var[Self.E](reason^))
        return self._operation.value().poll(context)


def _request_memory[
    E: Movable & Deinitable
](error: MemoryError) -> RequestResolverError[E]:
    return RequestResolverError[E].memory(error.copy())


def _prepare_request_recipe[
    Op: PendingOperation, Domain: Movable & Deinitable
](
    var operation: Op,
    memory: PreparedMemory,
) raises MemoryError -> Effect[
    Op.A, RequestResolverError[Domain], _LoaderEnvironment
]:
    comptime Wrapper = _TakeRequestOperation[Op, Domain]
    Wrapper.audit_capture()
    var capture = (
        memory.reserve[_LoaderCell[Op]]()
        .initialize(_LoaderCell(operation^))
        .share()
    )
    var construction = memory.try_clone()
    var recipe = Effect[
        Op.A, RequestResolverError[Domain], _LoaderEnvironment
    ].pending_reason_unclassified[
        SharedSlot[_LoaderCell[Op]], Wrapper, Wrapper.start
    ](
        capture^, construction
    )
    var refusal = recipe.construction_error()
    if refusal:
        raise refusal.take()
    return recipe^
