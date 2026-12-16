"""Invocation-local native binding authority without an application environment."""
from .lane import GraphLane, _State as _LaneState, _Node as _LaneNode
from .binding import Binding, _Request
from ..poll import PendingOperation, RunContext
from ..native_context import FutureCancellation
from ..wake import _WakeCell
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError
from ...memory.layout import MemoryLayout
from ...scope.shared import SharedScope


@fieldwise_init
struct GraphFutureContext[E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var _scope: SharedScope[Self.E]
    var construction: EffectConstruction[Self.E, Self.R]
    var _lane: GraphLane[Self.R]
    var cancellation: FutureCancellation

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def invocation_layout() -> MemoryLayout:
        """Maximum concrete lane/context record layout; allocates nothing."""
        return (
            MemoryLayout.of[Self]()
            .maximum(MemoryLayout.of[_LaneState[Self.R]]())
            .maximum(MemoryLayout.of[_LaneNode[Self.R]]())
            .maximum(
                MemoryLayout.of[RunContext]().maximum(
                    MemoryLayout.of[_WakeCell]()
                )
            )
        )

    @staticmethod
    def binding_layout[A: Movable & Deinitable]() -> MemoryLayout:
        """Include the actual typed request, inline outcome and readiness cell.

        This is size/alignment metadata, not a frame-count requirement. The
        request is allocated from construction.memory; its lane node uses the
        invocation's selected work memory. Neither authority is replaced here.
        """
        return (
            Self.invocation_layout()
            .maximum(MemoryLayout.of[_Request[A, Self.E, Self.R]]())
            .maximum(MemoryLayout.of[Binding[A, Self.E, Self.R]]())
            .maximum(MemoryLayout.of[_WakeCell]())
            .maximum(Effect[A, Self.E, Self.R].sync_execution_layout())
        )

    @staticmethod
    def prepare(
        construction: EffectConstruction[Self.E, Self.R],
        scope: SharedScope[Self.E],
        cancellation: FutureCancellation,
        parent: RunContext,
    ) raises MemoryError -> Self:
        # Called for each invocation; aliases share only that invocation's lane.
        var selected = construction.try_clone()
        var authority = scope.try_clone()
        var cancelled = cancellation.try_clone()
        var work = parent.work_memory(construction.memory())
        var lane = GraphLane[Self.R].prepare(work, parent)
        return Self(authority^, selected^, lane^, cancelled^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._scope.try_clone(),
            self.construction.try_clone(),
            self._lane.try_clone(),
            self.cancellation.try_clone(),
        )

    def scope(self) raises MemoryError -> SharedScope[Self.E]:
        return self._scope.try_clone()

    def lane(self) raises MemoryError -> GraphLane[Self.R]:
        return self._lane.try_clone()

    def bind[
        A: Movable & Deinitable
    ](ref self, var program: Effect[A, Self.E, Self.R]) -> Binding[
        A, Self.E, Self.R
    ]:
        # Consume the affine Effect before creating any coroutine. Binding owns
        # the admitted request; submission and refusal mapping wait for await.
        try:
            return Binding[A, Self.E, Self.R].prepare(
                program^,
                self.construction,
                self._lane,
                self.cancellation.try_clone(),
            )
        except error:
            return Binding[A, Self.E, Self.R].refused(
                error^, self.construction._on_memory
            )

    def cooperate(ref self) -> Binding[NoneType, Self.E, Self.R]:
        try:
            var cancellation = self.cancellation.try_clone()
            var program = Effect[
                NoneType, Self.E, Self.R
            ].pending_reason_with_storage[
                FutureCancellation,
                _Cooperate[Self.E],
                _make_cooperate[Self.E, Self.R],
            ](
                self.construction, cancellation^
            )
            return self.bind(program^)
        except error:
            return Binding[NoneType, Self.E, Self.R].refused(
                error^, self.construction._on_memory
            )


@fieldwise_init
struct _Cooperate[ErrorType: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.ErrorType]
    var cancellation: FutureCancellation
    var interrupted: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[FutureCancellation]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if (
            self.interrupted
            or context.interrupted()
            or self.cancellation.is_requested()
        ):
            return Outcome[NoneType, Self.E].failure(Self.E.interrupted())
        return Outcome[NoneType, Self.E].success(None)

    def request_interrupt(mut self):
        self.interrupted = True

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _make_cooperate[
    E: Movable & Deinitable, R: HasMemory
](
    cancellation: FutureCancellation, mut environment: R, context: RunContext
) raises MemoryError -> _Cooperate[E]:
    return _Cooperate[E](cancellation.try_clone(), False)
