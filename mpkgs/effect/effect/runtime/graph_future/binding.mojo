"""Typed graph requests driven only through the enclosing lane's actual R."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from .lane import GraphLane, _Node
from ...core.computation import Effect, Exit, EffectConstruction, _GraphState
from ...core.outcome import FailureReason, Defect, LibraryDefect
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    HasMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
    SlotLease,
)
from ..poll import RunContext, _ContinuationBorrow
from ..native_context import FutureCancellation
from ..wake import _RunWake


struct _Request[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var gate: BlockingSpinLock
    var program: Optional[Effect[Self.A, Self.E, Self.R]]
    var graph: Optional[_GraphState[Self.A, Self.E, Self.R]]
    var context: Optional[RunContext]
    # This inline terminal cell is physically admitted with the typed request.
    var terminal: Optional[Exit[Self.A, Self.E]]
    var done: Bool
    var abandoned: Bool
    var wake: _RunWake
    var parent_wake: Optional[_RunWake]
    var cancellation: Optional[FutureCancellation]
    var on_memory: def(MemoryError) thin -> Self.E

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        FutureCancellation.audit_capture()
        # All cursor pointers refer into program owned by this exact request;
        # lane callbacks alone access them while the parent's actual R is live.
        # No R instance or pointer to R is stored in the request.

    def __init__(
        out self,
        var program: Effect[Self.A, Self.E, Self.R],
        var wake: _RunWake,
        var parent_wake: Optional[_RunWake],
        var cancellation: Optional[FutureCancellation],
        on_memory: def(MemoryError) thin -> Self.E,
    ):
        self.gate = BlockingSpinLock()
        self.program = program^
        self.graph = _GraphState[Self.A, Self.E, Self.R]()
        self.context = None
        self.terminal = None
        self.done = False
        self.abandoned = False
        self.wake = wake^
        self.parent_wake = parent_wake^
        self.cancellation = cancellation^
        self.on_memory = on_memory

    def __deinit__(deinit self):
        # Cursor teardown precedes recipe/context teardown on every drop path.
        _ = self.graph^
        _ = self.context^
        _ = self.program^
        _ = self.terminal^
        _ = self.wake^
        _ = self.parent_wake^
        _ = self.cancellation^


def _publish[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](request: SharedErasedLease, var outcome: Exit[A, E]):
    var cell = request._unsafe_data().unsafe_bitcast[_Request[A, E, R]]()
    # The parent invokes this before returning from its mut R poll. Pending
    # operations borrowing that R and the captured frame/trace owners retire
    # before terminal success becomes visible to native continuation code.
    cell[].graph = None
    cell[].context = None
    cell[].program = None
    var abandoned: Bool
    with BlockingScopedLock(Pointer(to=cell[].gate)):
        abandoned = cell[].abandoned
        if not abandoned:
            cell[].terminal = outcome^
        cell[].done = True
    if not abandoned:
        cell[].wake.notify()


def _poll[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    request: SharedErasedLease, mut environment: R, mut parent: RunContext
) -> Bool:
    var cell = request._unsafe_data().unsafe_bitcast[_Request[A, E, R]]()
    var abandoned: Bool
    with BlockingScopedLock(Pointer(to=cell[].gate)):
        if cell[].done:
            return True
        abandoned = cell[].abandoned
    if abandoned:
        _loss[A, E, R](request, environment, parent)
        return True
    if not cell[].context:
        try:
            var work = parent.work_memory(environment.memory())
            cell[].context = parent.try_capture(work)
        except error:
            _publish[A, E, R](
                request,
                Exit[A, E].failure(
                    FailureReason[E].expected(cell[].on_memory(error))
                ),
            )
            return True
    # Retain the captured mask/trace/banks, but propagate readiness for this
    # particular poll rather than reusing an earlier armed observation.
    var native_cancelled = False
    if cell[].cancellation:
        native_cancelled = cell[].cancellation.value().is_requested()
    if parent.interrupted() or native_cancelled:
        # The original graph applies its captured and lexical masks. Never
        # mutate the shared parent's token just to interrupt this child.
        cell[].context.value().cancellation_requested = True
    cell[].context.value()._wake_armed = False
    # This lane callback drives the child graph synchronously in the current
    # invocation; the request must not retain the parent's frontier pointer.
    var continuation = _ContinuationBorrow(cell[].context.value(), parent)
    var outcome = (
        cell[]
        .graph.value()
        ._unsafe_poll(
            cell[].program.value(), environment, cell[].context.value()
        )
    )
    parent._inherit_readiness(cell[].context.value())
    _ = continuation^
    if outcome:
        _publish[A, E, R](request, outcome.take())
        return True
    return False


def _loss[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](request: SharedErasedLease, mut environment: R, mut parent: RunContext):
    var cell = request._unsafe_data().unsafe_bitcast[_Request[A, E, R]]()
    with BlockingScopedLock(Pointer(to=cell[].gate)):
        if cell[].done:
            return
    var outcome: Optional[Exit[A, E]] = None
    if cell[].graph and cell[].program and cell[].context:
        if cell[].graph.value()._unsafe_started:
            # Match the canonical provided-graph loss path: clear only the
            # inherited outer mask. _settle_driver_loss_exit resumes through
            # _unsafe_poll, which adds the graph's still-retained lexical
            # _unsafe_mask_depth and therefore protects accepted cleanup.
            cell[].context.value().mask_depth = 0
            cell[].context.value().cancellation_requested = True
            cell[].context.value()._wake_armed = False
            var continuation = _ContinuationBorrow(
                cell[].context.value(), parent
            )
            outcome = (
                cell[]
                .graph.value()
                ._settle_driver_loss_exit(
                    cell[].program.value(), environment, cell[].context.value()
                )
            )
            parent._inherit_readiness(cell[].context.value())
            _ = continuation^
    if outcome:
        _publish[A, E, R](request, outcome.take())
    else:
        # An unstarted request is retired without entering its original recipe.
        _publish[A, E, R](
            request,
            Exit[A, E].failure(
                FailureReason[E].defected(
                    Defect.library(LibraryDefect.RunDriverDropped)
                )
            ),
        )


@fieldwise_init
struct Binding[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var _request: Optional[SharedSlot[_Request[Self.A, Self.E, Self.R]]]
    var _wake: Optional[_RunWake]
    var _lane: Optional[GraphLane[Self.R]]
    var _pending: Optional[SlotLease[_Node[Self.R]]]
    var _refusal: Optional[MemoryError]
    var _immediate: Optional[Exit[Self.A, Self.E]]
    var _on_memory: def(MemoryError) thin -> Self.E
    var _queued: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Request[Self.A, Self.E, Self.R].audit_capture()

    @staticmethod
    def refused(
        var error: MemoryError, on_memory: def(MemoryError) thin -> Self.E
    ) -> Self:
        """Allocation-free, cold refusal; no application callback runs here."""
        return Self(None, None, None, None, error^, None, on_memory, False)

    @staticmethod
    def prepare(
        var program: Effect[Self.A, Self.E, Self.R],
        construction: EffectConstruction[Self.E, Self.R],
        lane: GraphLane[Self.R],
        var cancellation: Optional[FutureCancellation] = None,
    ) raises MemoryError -> Self:
        var selected = lane.try_clone()
        var wake = _RunWake.prepare(construction.memory())
        var waiter = wake.try_clone()
        var parent_wake: Optional[_RunWake] = None
        if lane._state.value().wake:
            parent_wake = lane._state.value().wake.value().try_clone()
        var request = (
            construction.memory()
            .reserve[_Request[Self.A, Self.E, Self.R]]()
            .initialize(
                _Request[Self.A, Self.E, Self.R](
                    program^,
                    wake^,
                    parent_wake^,
                    cancellation^,
                    construction._on_memory,
                )
            )
            .share()
        )
        var owner = request.try_clone().erase()
        var node = lane._unsafe_prepare_node(
            owner^, _poll[Self.A, Self.E, Self.R], _loss[Self.A, Self.E, Self.R]
        )
        # Every request/output/wake/queue owner is admitted, but the lane cannot
        # observe this node or enter the Effect until first native await.
        return Self(
            request^,
            waiter^,
            selected^,
            node^,
            None,
            None,
            construction._on_memory,
            False,
        )

    def __deinit__(deinit self):
        if self._queued and self._request:
            var cell = self._request.value()._unsafe_mut_pointer()
            var abandoned = False
            with BlockingScopedLock(Pointer(to=cell[].gate)):
                if not cell[].done:
                    cell[].abandoned = True
                    abandoned = True
            if abandoned and cell[].parent_wake:
                cell[].parent_wake.value().notify()
        # An unqueued node drops its original Effect without ever polling it.
        _ = self._pending^
        _ = self._request^
        _ = self._wake^
        _ = self._lane^
        _ = self._refusal^
        _ = self._immediate^

    def _failed(
        mut self, var error: MemoryError, lane_submission: Bool = False
    ) -> Exit[Self.A, Self.E]:
        self._pending = None
        self._request = None
        self._wake = None
        self._lane = None
        # A closed lane means its owning driver has retired. A physical
        # prebind refusal, including Closed, belongs to the selected mapper.
        if lane_submission and error.code == MemoryError.Closed:
            return .failure(
                FailureReason[Self.E].defected(
                    Defect.library(LibraryDefect.RunDriverDropped)
                )
            )
        return .failure(FailureReason[Self.E].expected(self._on_memory(error)))

    def _take(mut self) -> Optional[Exit[Self.A, Self.E]]:
        if not self._request:
            return Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].defected(
                    Defect.library(LibraryDefect.FutureFactoryConsumed)
                )
            )
        var cell = self._request.value()._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=cell[].gate)):
            if cell[].terminal:
                return cell[].terminal.take()
            if cell[].done:
                return Exit[Self.A, Self.E].failure(
                    FailureReason[Self.E].defected(
                        Defect.library(LibraryDefect.FutureFactoryConsumed)
                    )
                )
        return None

    def take_exit(mut self) -> Exit[Self.A, Self.E]:
        """Transfer the complete typed outcome after native readiness."""
        if self._immediate:
            return self._immediate.take()
        var ready = self._take()
        if ready:
            return ready.take()
        return .failure(
            FailureReason[Self.E].defected(
                Defect.library(LibraryDefect.MissingInterpreterOutcome)
            )
        )

    @inline(.always)
    def __await__(mut self):
        # Keep the native suspension ABI void; the full A/E value remains in
        # admitted storage and is transferred separately by take_exit().
        if self._refusal:
            var error = self._refusal.take()
            var failed = self._failed(error^)
            self._immediate = failed^
            return
        if self._pending:
            var node = self._pending.take()
            try:
                self._lane.value()._unsafe_submit_prepared(node^)
                self._queued = True
                self._lane = None
            except error:
                var failed = self._failed(error^, True)
                self._immediate = failed^
                return
        if self._immediate or not self._request:
            return
        # The coroutine retains this mutable await borrow through completion.
        # RunWake rechecks readiness under its gate before native suspension.
        while True:
            var cell = self._request.value()._unsafe_mut_pointer()
            var ready: Bool
            with BlockingScopedLock(Pointer(to=cell[].gate)):
                ready = cell[].done
            if ready:
                return
            if self._wake.value()._take_ready():
                continue
            var target = Pointer(to=self._wake.value())

            @inline(.always)
            def register(handle: AnyCoroutine) {target}:
                target[]._register(handle)

            _suspend_async(register)
