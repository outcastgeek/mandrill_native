"""Clock-backed timeout that settles its interrupted source before delivery."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, Exit, _GraphState
from ..core.outcome import (
    Outcome,
    FailureReason,
    Finalization,
    Refusal,
    Defect,
    LibraryDefect,
)
from ..memory.storage import PreparedMemory, MemoryError
from ..runtime.poll import ComposedOperation, RunContext, _poll_operation
from .schedule import Duration
from .scheduled import ScheduledEnvironment
from .clock_wait import ClockSleep, HasPreparedClock


def _refusal[E: Movable & Deinitable](error: MemoryError) -> FailureReason[E]:
    return FailureReason[E].refused(Refusal.from_memory(error))


def _with_loser_cleanup[
    E: Movable & Deinitable
](
    var winner: FailureReason[E],
    var loser: FailureReason[E],
) -> FailureReason[
    E
]:
    # Rust parallel::race retains a program loser's cleanup, not its ordinary
    # primary result. Transfer existing admitted records; do not allocate here.
    try:
        _ = loser^.into_primary()
        return winner^
    except report:
        var ignored, cleanups = report^._take_parts()
        _ = ignored^
        try:
            var primary = winner^.into_primary()
            return FailureReason[E].finalization_failed(
                Finalization[E](
                    primary=primary^, transferred_cleanups=cleanups^
                )
            )
        except existing:
            existing.cleanups.append_custody(cleanups^)
            return FailureReason[E].finalization_failed(existing^)


@fieldwise_init
struct _Capture[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock,
](Movable, UnsafeAuditedCapture):
    var recipe: Effect[Self.A, Self.E, Self.R]
    var duration: Duration

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()


struct _Timeout[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock,
    expired: def() thin -> ErrorType,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var _recipe: Optional[Effect[Self.A, Self.ErrorType, Self.R]]
    var _environment: Optional[Self.R]
    var _source: Optional[_GraphState[Self.A, Self.ErrorType, Self.R]]
    var _context: Optional[RunContext]
    var _timer: Optional[ClockSleep[Self.ErrorType]]
    var _winner: Optional[Self.E]
    var _initial: Optional[Self.E]
    var _done: Bool
    var _interrupted: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.ErrorType]()
        require_owned_capture[Self.R]()

    def __init__(out self):
        self._recipe = None
        self._environment = None
        self._source = None
        self._context = None
        self._timer = None
        self._winner = None
        self._initial = None
        self._done = False
        self._interrupted = False

    def __deinit__(deinit self):
        _ = self._source^
        _ = self._timer^

    @staticmethod
    def create(
        capture: _Capture[Self.A, Self.ErrorType, Self.R], mut env: Self.R
    ) -> Self:
        var operation = Self()
        try:
            var recipe = capture.recipe.try_clone_shared()
            var environment = env.retain()
            if not environment.memory().same_backing(env.memory()):
                operation._initial = _refusal[Self.ErrorType](
                    MemoryError(MemoryError.InvalidLayout)
                )
                return operation^
            operation._timer = ClockSleep[Self.ErrorType].prepare(
                environment.wait_clock(), environment.memory(), capture.duration
            )
            if operation._timer.value()._refusal:
                operation._initial = operation._timer.value()._refusal.take()
                operation._timer = None
                return operation^
            operation._recipe = recipe^
            operation._environment = environment^
            operation._source = _GraphState[Self.A, Self.ErrorType, Self.R]()
        except error:
            operation._initial = _refusal[Self.ErrorType](error)
        return operation^

    def request_interrupt(mut self):
        self._interrupted = True
        if self._context:
            self._context.value().request_cancel()
        if self._source:
            self._source.value()._request_interrupt()
        if self._timer:
            self._timer.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self.request_interrupt()
        self._timer = None
        self._done = True
        var result = self.driver_lost()
        if self._source and self._recipe and self._environment:
            var settled = self._source.value()._unsafe_settle_driver_loss(
                self._recipe.value(), self._environment.value()
            )
            self._source = None
            if case .some(var reason) = settled^:
                return _with_loser_cleanup(result^, reason^)
        return result^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self._done:
            return None
        if self._initial:
            self._done = True
            return Exit[Self.A, Self.ErrorType].failure(self._initial.take())
        if not self._context:
            try:
                self._context = context._fork(
                    self._environment.value().memory()
                )
            except error:
                self._timer = None
                self._done = True
                return Exit[Self.A, Self.ErrorType].failure(
                    _refusal[Self.ErrorType](error)
                )
        if (context.interrupted() or self._interrupted) and not self._winner:
            self._winner = self.cancelled()
            self.request_interrupt()
        if self._winner:
            var settled = self._source.value()._unsafe_poll(
                self._recipe.value(),
                self._environment.value(),
                self._context.value(),
            )
            context._inherit_readiness(self._context.value())
            if not settled:
                return None
            self._source = None
            self._timer = None
            self._done = True
            var previous = settled.take()
            try:
                _ = previous^.take()
                return Exit[Self.A, Self.ErrorType].failure(self._winner.take())
            except reason:
                return Exit[Self.A, Self.ErrorType].failure(
                    _with_loser_cleanup(self._winner.take(), reason^)
                )
        var ready = self._source.value()._unsafe_poll(
            self._recipe.value(),
            self._environment.value(),
            self._context.value(),
        )
        context._inherit_readiness(self._context.value())
        if ready:
            self._source = None
            # ClockSleep owns no independently running callback: retiring it
            # synchronously unlinks its timer and acknowledges an issued tick.
            self._timer = None
            self._done = True
            return ready.take()
        var tick = _poll_operation(self._timer.value(), context)
        if not tick:
            return None
        self._timer = None
        var timer = tick.take()
        try:
            var acknowledgment = timer^.take()
            self._winner = Self.E.expected(Self.expired())
            _ = acknowledgment^
        except reason:
            self._winner = reason^
        self.request_interrupt()
        return None


def timeout[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock,
    on_timeout: def() thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    duration: Duration,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R]:
    """Select source or timeout, then cancel and settle the loser through R.

    Source success wins a same-poll tie. The timeout callback runs only when
    the timer wins. Already-admitted source cleanup survives timeout/cancel.
    """
    comptime Capture = _Capture[A, E, R]
    comptime Operation = _Timeout[A, E, R, on_timeout]
    var recipe = program._try_clone_preserving_refusal(construction)
    return Effect[A, E, R].pending_reason[
        Capture, Operation, Operation.create, on_memory
    ](Capture(recipe^, duration), construction)
