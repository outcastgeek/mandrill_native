"""Execute immutable shared descriptions while retaining their actual owner."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import (
    Effect,
    EffectConstruction,
    Exit,
    HasMemory,
    _GraphState,
)
from ...core.outcome import FailureReason, Defect, LibraryDefect
from ...memory.buffer import PreparedValues
from ...memory.storage import SharedSlot, MemoryError
from ..poll import ComposedOperation, RunContext


@fieldwise_init
struct _Selection[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable):
    var programs: SharedSlot[PreparedValues[Effect[Self.A, Self.E, Self.R]]]
    var index: Int


struct _ProgramView[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    Environment: HasMemory & Deinitable,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var selection: _Selection[Self.Value, Self.ErrorType, Self.Environment]
    var environment: Pointer[Self.Environment, MutUnsafeUntrackedOrigin]
    var loss: RunContext
    var state: _GraphState[Self.Value, Self.ErrorType, Self.Environment]
    var done: Bool

    def __init__(
        out self,
        var selection: _Selection[Self.Value, Self.ErrorType, Self.Environment],
        *,
        unsafe_environment: Pointer[Self.Environment, MutUnsafeUntrackedOrigin],
        var loss: RunContext,
    ):
        self.selection = selection^
        self.environment = unsafe_environment
        self.loss = loss^
        self.state = _GraphState[Self.Value, Self.ErrorType, Self.Environment]()
        self.done = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The enclosing pending cursor retains stable R through child teardown.
        # The shared array owns the immutable recipe through every cursor poll.
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.ErrorType]()
        require_owned_capture[Self.Environment]()
        require_owned_capture[
            _Selection[Self.Value, Self.ErrorType, Self.Environment]
        ]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.state._request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self.done:
            return None
        var result = self.state._unsafe_poll(
            self.selection.programs.value()._unsafe_at(self.selection.index),
            self.environment[],
            context,
        )
        if result:
            self.done = True
        return result^

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.ErrorType]:
        if not self.done:
            self.loss.mask_depth = 0
            self.loss.request_cancel()
            var terminal = self.state._unsafe_settle_acquisition_driver_loss(
                self.selection.programs.value()._unsafe_at(
                    self.selection.index
                ),
                self.environment[],
                self.loss,
            )
            self.done = True
            if terminal:
                return terminal.take()
        return Exit[Self.A, Self.ErrorType].failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var result = self.settle_driver_loss_outcome()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if not self.done:
            _ = self.settle_driver_loss_outcome()


def _start[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    selection: _Selection[A, E, R], mut environment: R, context: RunContext
) raises MemoryError -> _ProgramView[A, E, R]:
    return _ProgramView[A, E, R](
        _Selection[A, E, R](selection.programs.try_clone(), selection.index),
        unsafe_environment=Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=environment))
        ),
        loss=context._cleanup_context(),
    )


def shared_program[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    programs: SharedSlot[PreparedValues[Effect[A, E, R]]],
    index: Int,
    construction: EffectConstruction[E, R],
) -> Effect[A, E, R]:
    """Retain the existing shared allocation without mutating its descriptions.
    """
    comptime Result = Effect[A, E, R]
    if index < 0 or index >= len(programs.value()):
        return Result.construction_refused(
            construction, MemoryError(MemoryError.InvalidRange)
        )
    try:
        return Result.pending_reason_with_storage[
            _Selection[A, E, R], _ProgramView[A, E, R], _start[A, E, R]
        ](
            construction,
            _Selection[A, E, R](programs.try_clone(), index),
        )
    except error:
        return Result.construction_refused(construction, error^)
