"""Admitted fold state over the bounded cooperative stream pull contract."""
from .sinks import Sink, fold_sink, collect_sink, for_each_sink
from .sinks import PreparedFoldPool, PreparedFoldValue, fold_prepared_stream
from ..memory.storage import PreparedMemory, MemoryError, Reservation, SlotLease
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..core.computation import Effect, HasMemory, Exit
from ..runtime.poll import PendingOperation, RunContext
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from .pull import (
    PreparedStreamPull,
    PreparedStream,
    StreamAdmission,
    _memory_failure,
)


struct FoldValue[S: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """The completed accumulator and the same physical slot used during folding.
    """

    var _unsafe_owner: SlotLease[Self.S]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Unsafe owner evidence: checked initialization gives the lease one S.
        """
        require_owned_capture[Self.S]()
        require_owned_capture[SlotLease[Self.S]]()

    def __init__(out self, *, var unsafe_owner: SlotLease[Self.S]):
        """Unsafe: transfer one initialized accumulator owner of exactly S.

        The payload must own its retained dependencies. Checked source/sink
        builders establish that before admission; this bridge assumes it.
        """
        self._unsafe_owner = unsafe_owner^

    def with_value[
        B: Movable, Inspect: def(Self.S) -> B
    ](self, inspect: Inspect) -> B:
        """Borrow accumulator state; returned B cannot borrow that callback input.
        """
        return inspect(self._unsafe_owner.value())

    def into_value(deinit self) -> Self.S:
        """Move initialized S to caller and release the accumulator's physical slot.
        """
        return self._unsafe_owner^.erase().unsafe_take[Self.S]()


struct FoldOperation[
    P: PreparedStreamPull,
    S: Movable & Deinitable,
    step: def(mut S, var P.Item) thin -> Exit[Bool, P.Error],
](PendingOperation, UnsafeAuditedCapture):
    """Consume at most one item per poll; False from step requests early close.
    """

    comptime A = FoldValue[Self.S]
    comptime E = FailureReason[Self.P.Error]
    var _source: Optional[PreparedStream[Self.P]]
    var _state: Optional[SlotLease[Self.S]]
    var _initial: Optional[Self.E]
    var _closing: Bool
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Unsafe control layout: source and accumulator owners survive close.
        """
        require_owned_capture[PreparedStream[Self.P]]()
        require_owned_capture[Self.P.Item]()
        require_owned_capture[Self.P.Error]()
        require_owned_capture[Self.S]()
        require_owned_capture[SlotLease[Self.S]]()
        require_owned_capture[FailureReason[Self.P.Error]]()

    def __init__(
        out self,
        var source: PreparedStream[Self.P],
        var state: SlotLease[Self.S],
    ):
        self._source = source^
        self._state = state^
        self._initial = None
        self._closing = False
        self._done = False

    def __init__(out self, var failure: Self.E):
        self._source = None
        self._state = None
        self._initial = failure^
        self._closing = False
        self._done = False

    def __deinit__(deinit self):
        # Keep accumulator ownership while abandoned source retirement settles.
        if self._source:
            var retiring = self._source.take()
            _ = retiring^
        if self._state:
            _ = self._state.take()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if case .some(ref source) = self._source:
            source.request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        var lost = self.driver_lost()
        if case .some(ref source) = self._source:
            source.request_interrupt()
            source.begin_close(Exit[NoneType, Self.P.Error].failure(lost^))
            var settled = source._settle_close()
            self._done = True
            self._source = None
            self._state = None
            try:
                _ = settled^.take()
            except reason:
                return reason^
            return self.driver_lost()
        return lost^

    def _success(mut self) -> Optional[Outcome[Self.A, Self.E]]:
        self._done = True
        self._source = None
        return Outcome[Self.A, Self.E].success(
            Self.A(unsafe_owner=self._state.take())
        )

    def _failure(
        mut self, var reason: Self.E
    ) -> Optional[Outcome[Self.A, Self.E]]:
        self._done = True
        self._source = None
        self._state = None
        return Outcome[Self.A, Self.E].failure(reason^)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._done:
            return None
        if self._initial:
            return self._failure(self._initial.take())
        if self._closing:
            var retired = self._source.value().poll_close(context)
            if not retired:
                return None
            try:
                _ = retired.take().take()
                return self._success()
            except error:
                return self._failure(error^)
        var next_item = self._source.value().poll_next(context)
        if not next_item:
            return None
        try:
            var item = next_item.take().take()
            if not item:
                return self._success()
            var stepped = Self.step(self._state.value().value(), item.take())
            if not stepped^.take():
                self._source.value().begin_close(
                    Exit[NoneType, Self.P.Error].success(None)
                )
                self._closing = True
            return None
        except error:
            if self._source.value().is_closed():
                return self._failure(error^)
            self._source.value().begin_close(
                Exit[NoneType, Self.P.Error].failure(error^)
            )
            self._closing = True
            return None


def _fold_factory[
    I: Movable & Deinitable,
    P: PreparedStreamPull,
    S: Movable & Deinitable,
    R: HasMemory,
    source_factory: def(I, mut R) thin -> Exit[P, P.Error],
    initial: def(mut R) thin -> Exit[S, P.Error],
    step: def(mut S, var P.Item) thin -> Exit[Bool, P.Error],
](input: I, mut env: R) -> FoldOperation[P, S, step]:
    comptime Op = FoldOperation[P, S, step]
    var output: Reservation[S]
    var source: StreamAdmission[P]
    try:
        output = env.memory().reserve[S]()
        source = StreamAdmission[P](env.memory())
    except error:
        return Op(_memory_failure[P.Error](error))
    try:
        var created = initial(env)
        var state = output^.initialize(created^.take())
        var prepared = source^.start[I, R, source_factory](input, env)
        return Op(prepared^.take(), state^)
    except error:
        return Op(error^)


def fold_stream[
    I: Movable & Deinitable,
    P: PreparedStreamPull,
    S: Movable & Deinitable,
    R: HasMemory,
    source_factory: def(I, mut R) thin -> Exit[P, P.Error],
    initial: def(mut R) thin -> Exit[S, P.Error],
    step: def(mut S, var P.Item) thin -> Exit[Bool, P.Error],
    on_memory: def(MemoryError) thin -> P.Error,
](var input: I, mut construction: PreparedMemory) -> Effect[
    FoldValue[S], P.Error, R
]:
    """Admit accumulator/source/cleanup before initializer or source callbacks.

    Step owns each item once. Expected/structured failure and early stop wait
    for source retirement before publishing the accumulator or original failure.
    """
    require_owned_capture[I]()
    require_owned_capture[P]()
    require_owned_capture[P.Item]()
    require_owned_capture[P.Error]()
    require_owned_capture[S]()
    return Effect[FoldValue[S], P.Error, R].pending_reason[
        I,
        FoldOperation[P, S, step],
        _fold_factory[I, P, S, R, source_factory, initial, step],
        on_memory,
    ](input^, construction)
