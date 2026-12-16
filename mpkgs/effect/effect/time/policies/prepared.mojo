"""One exclusive prepared state cell per cancellable retry/repeat series."""
from std.sys import size_of, align_of
from std.builtin.rebind import rebind_var
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Exit
from ...core.outcome import (
    Outcome,
    FailureReason,
    CleanupRecord,
    Defect,
    LibraryDefect,
    _Success,
    _Failure,
)
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    PreparedMemory,
    MemoryError,
    MemoryUsage,
    SharedSlot,
    SlotPool,
    PoolLease,
    Reservation,
    RegionKey,
)
from ...runtime.poll import (
    PendingOperation,
    ComposedOperation,
    RunContext,
    _poll_operation,
)
from ..schedule import Duration
from ..clock_wait import PreparedClock, ClockWait, ClockTick, ClockWaitError
from .failure import _decision_failure


comptime PreparedScheduleTransition[
    State: Movable & Deinitable, Output: Movable & Deinitable
] = Outcome[Tuple[Output, Optional[Tuple[Duration, State]]], Defect]


trait PreparedScheduleAttempt(Deinitable, Movable):
    """Create one owned pending attempt after series admission; settle its cleanup.
    """

    comptime A: Movable & Deinitable
    comptime E: Movable & Deinitable
    comptime Operation: PendingOperation

    def attempt(
        mut self, mut context: RunContext
    ) raises MemoryError -> Self.Operation:
        ...


struct _States[S: Movable & Deinitable]:
    pass


struct _Policies[
    S: Movable & Deinitable,
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    T: def(S, I, Duration) -> PreparedScheduleTransition[S, O],
]:
    pass


@fieldwise_init
struct _Data[
    S: Movable & Deinitable,
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    T: def(S, I, Duration) -> PreparedScheduleTransition[S, O],
](Movable, UnsafeAuditedCapture):
    var slots: SlotPool[Optional[Self.S]]
    var transition: Self.T

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.I]()
        require_owned_capture[Self.O]()
        require_owned_capture[Self.T]()


struct PreparedSchedule[
    S: Movable & Deinitable,
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    T: def(S, I, Duration) -> PreparedScheduleTransition[S, O],
](Movable, UnsafeAuditedCapture):
    """Share a reusable transition and startup-selected exclusive state inventory.
    """

    var _data: SharedSlot[_Data[Self.S, Self.I, Self.O, Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Data[Self.S, Self.I, Self.O, Self.T]]()

    def __init__(
        out self, *, var data: SharedSlot[_Data[Self.S, Self.I, Self.O, Self.T]]
    ):
        self._data = data^

    @staticmethod
    def storage_bytes(series: Int) raises MemoryError -> Int:
        if series <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        var states = PreparedMemory.storage_bytes(
            series,
            size_of[Optional[Self.S]](),
            max(CACHE_LINE_ALIGNMENT, align_of[Optional[Self.S]]()),
        )
        var policy = PreparedMemory.storage_bytes(
            1,
            size_of[_Data[Self.S, Self.I, Self.O, Self.T]](),
            max(
                CACHE_LINE_ALIGNMENT,
                align_of[_Data[Self.S, Self.I, Self.O, Self.T]](),
            ),
        )
        if states > Int.max - policy:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        return states + policy

    @staticmethod
    def prepare(
        plan: MemoryPlan, series: Int, var transition: Self.T
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(series)
        require_owned_capture[_Data[Self.S, Self.I, Self.O, Self.T]]()
        var region = plan.partition(
            Partition[_States[Self.S]](
                series,
                size_of[Optional[Self.S]](),
                alignment=max(
                    CACHE_LINE_ALIGNMENT, align_of[Optional[Self.S]]()
                ),
            )
        )

        def empty(index: Int) raises MemoryError -> Optional[Self.S]:
            return None

        var slots = region^.prepare_pool[Optional[Self.S]](empty)
        var policies = plan.partition(
            Partition[_Policies[Self.S, Self.I, Self.O, Self.T]](
                1,
                size_of[_Data[Self.S, Self.I, Self.O, Self.T]](),
                alignment=max(
                    CACHE_LINE_ALIGNMENT,
                    align_of[_Data[Self.S, Self.I, Self.O, Self.T]](),
                ),
            )
        )
        var data = (
            policies.select(
                RegionKey[_Policies[Self.S, Self.I, Self.O, Self.T]]()
            )
            .reserve[_Data[Self.S, Self.I, Self.O, Self.T]]()
            .initialize(
                _Data[Self.S, Self.I, Self.O, Self.T](slots^, transition^)
            )
            .share()
        )
        return Self(data=data^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(data=self._data.try_clone())

    def usage(self) -> MemoryUsage:
        return self._data.value().slots.usage()

    def retry[
        X: PreparedScheduleAttempt,
        Initial: def() -> Self.S,
        Capacity: def(MemoryError) -> X.E,
    ](
        self,
        clock: PreparedClock,
        memory: PreparedMemory,
        var initial: Initial,
        var attempt: X,
        var on_capacity: Capacity,
    ) -> PreparedScheduleSeries[
        Self.S, Self.I, Self.O, Self.T, X, Initial, Capacity, True
    ]:
        comptime assert (
            Self.I == X.E
        ), "retry transitions inspect only expected E"
        return PreparedScheduleSeries[
            Self.S, Self.I, Self.O, Self.T, X, Initial, Capacity, True
        ](self, clock, memory, initial^, attempt^, on_capacity^)

    def repeat[
        X: PreparedScheduleAttempt,
        Initial: def() -> Self.S,
        Capacity: def(MemoryError) -> X.E,
    ](
        self,
        clock: PreparedClock,
        memory: PreparedMemory,
        var initial: Initial,
        var attempt: X,
        var on_capacity: Capacity,
    ) -> PreparedScheduleSeries[
        Self.S, Self.I, Self.O, Self.T, X, Initial, Capacity, False
    ]:
        comptime assert (
            Self.I == X.A
        ), "repeat transitions inspect only successful A"
        return PreparedScheduleSeries[
            Self.S, Self.I, Self.O, Self.T, X, Initial, Capacity, False
        ](self, clock, memory, initial^, attempt^, on_capacity^)


struct PreparedScheduleSeries[
    S: Movable & Deinitable,
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    T: def(S, I, Duration) -> PreparedScheduleTransition[S, O],
    X: PreparedScheduleAttempt,
    Initial: def() -> S,
    Capacity: def(MemoryError) -> X.E,
    retry_failure: Bool,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.X.A
    comptime E = FailureReason[Self.X.E]
    var _data: Optional[SharedSlot[_Data[Self.S, Self.I, Self.O, Self.T]]]
    var _clock: Optional[PreparedClock]
    var _memory: Optional[PreparedMemory]
    var _state: Optional[PoolLease[Optional[Self.S]]]
    var _initial: Optional[Self.Initial]
    var _attempt: Self.X
    var _capacity: Self.Capacity
    var _running: Optional[Self.X.Operation]
    var _wait: Optional[ClockWait]
    var _frontier: Optional[ClockTick]
    var _wait_nonzero: Bool
    var _previous: Optional[Exit[Self.A, Self.X.E]]
    var _cleanup: Optional[Reservation[CleanupRecord[Self.X.E]]]
    var _startup_memory: Optional[MemoryError]
    var _startup_clock: Optional[ClockWaitError]
    var _started: Duration
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Data[Self.S, Self.I, Self.O, Self.T]]()
        require_owned_capture[Self.X]()
        require_owned_capture[Self.X.Operation]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.X.E]()
        require_owned_capture[Self.Initial]()
        require_owned_capture[Self.Capacity]()

    def __init__(
        out self,
        schedule: PreparedSchedule[Self.S, Self.I, Self.O, Self.T],
        clock: PreparedClock,
        memory: PreparedMemory,
        var initial: Self.Initial,
        var attempt: Self.X,
        var on_capacity: Self.Capacity,
    ):
        comptime assert (
            Self.X.Operation.A == Self.A
        ), "attempt output must match series output"
        comptime assert (
            Self.X.Operation.E == Self.E
        ), "attempt must preserve raw FailureReason[E]"
        self._data = None
        self._clock = None
        self._memory = None
        self._state = None
        self._initial = initial^
        self._attempt = attempt^
        self._capacity = on_capacity^
        self._running = None
        self._wait = None
        self._frontier = None
        self._wait_nonzero = False
        self._previous = None
        self._cleanup = None
        self._startup_memory = None
        self._startup_clock = None
        self._started = Duration()
        self._done = False
        try:
            self._data = schedule._data.try_clone()
            self._memory = memory.try_clone()
        except error:
            self._startup_memory = error^
            self._data = None
            self._memory = None
            return
        try:
            self._clock = clock.try_clone()
        except error:
            self._startup_clock = error^
            self._data = None
            self._memory = None

    def _memory_error(self, error: MemoryError) -> Self.E:
        return Self.E.expected(self._capacity(error))

    def _clock_error(self, error: ClockWaitError) -> Self.E:
        if error.code == ClockWaitError.Memory:
            return self._memory_error(
                MemoryError(
                    error.memory_code,
                    error.requested,
                    error.available,
                    resource=error.resource,
                    control=error.control,
                    key=error.key,
                    region=error.region,
                )
            )
        if error.code == ClockWaitError.Interrupted:
            return self.cancelled()
        if error.code == ClockWaitError.Overflow:
            return Self.E.defected(
                Defect.library(LibraryDefect.ClockDeadlineOverflow)
            )
        return self.driver_lost()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if case .some(ref running) = self._running:
            running.request_interrupt()

    def _release_state(mut self):
        if case .some(ref state) = self._state:
            var retired = state.value().take()
            _ = retired^
        self._state = None

    def _finish(
        mut self, var outcome: Exit[Self.A, Self.X.E]
    ) -> Exit[Self.A, Self.X.E]:
        self._running = None
        self._wait = None
        self._frontier = None
        self._previous = None
        self._initial = None
        self._startup_memory = None
        self._startup_clock = None
        self._cleanup = None
        self._release_state()
        self._done = True
        return outcome^

    def _decision_defect(
        mut self, var defect: Defect
    ) -> Exit[Self.A, Self.X.E]:
        return self._finish(
            _decision_failure(
                self._previous.take(), self._cleanup.take(), defect^
            )
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.X.E]]:
        if self._done:
            return None
        if not self._state and context.interrupted():
            return self._finish(
                Exit[Self.A, Self.X.E].failure(self.cancelled())
            )
        if self._startup_memory:
            var error = self._startup_memory.take()
            return self._finish(
                Exit[Self.A, Self.X.E].failure(self._memory_error(error))
            )
        if self._startup_clock:
            var error = self._startup_clock.take()
            return self._finish(
                Exit[Self.A, Self.X.E].failure(self._clock_error(error))
            )
        if not self._state:
            try:
                var cleanup = context.cleanup_memory(self._memory.value())
                self._cleanup = cleanup.reserve[CleanupRecord[Self.X.E]]()
                self._state = self._data.value().value().slots.try_checkout()
            except error:
                return self._finish(
                    Exit[Self.A, Self.X.E].failure(self._memory_error(error))
                )
            self._started = self._clock.value().now()
            var initial = self._initial.take()
            self._state.value().value() = initial()
        if self._wait:
            var ready = _poll_operation(self._wait.value(), context)
            if not ready:
                return None
            self._wait = None
            try:
                var tick = ready.take().take()
                if self._wait_nonzero:
                    self._frontier = tick^
                else:
                    _ = tick^
            except error:
                self._previous = None
                return self._finish(
                    Exit[Self.A, Self.X.E].failure(self._clock_error(error))
                )
            self._previous = None
            return None
        if not self._running:
            if context.interrupted():
                return self._finish(
                    Exit[Self.A, Self.X.E].failure(self.cancelled())
                )
            try:
                self._running = self._attempt.attempt(context)
            except error:
                return self._finish(
                    Exit[Self.A, Self.X.E].failure(self._memory_error(error))
                )
        var prior_suspension = context._native_suspension
        context._native_suspension = False
        var result = _poll_operation(self._running.value(), context)
        var suspended = context._native_suspension
        context._native_suspension = prior_suspension or suspended
        if not result:
            if suspended:
                self._frontier = None
            return None
        self._running = None
        self._previous = rebind_var[Exit[Self.A, Self.X.E]](result.take())
        if context.interrupted():
            return self._finish(self._previous.take())
        comptime if Self.retry_failure:
            comptime assert (
                Self.I == Self.X.E
            ), "retry transition input must be E"
            if self._previous.value().is_success():
                return self._finish(self._previous.take())
            ref reason = self._previous.value()._arm[_Failure[Self.E]].error
            if not reason.is_expected():
                return self._finish(self._previous.take())
        else:
            comptime assert (
                Self.I == Self.A
            ), "repeat transition input must be A"
            if not self._previous.value().is_success():
                return self._finish(self._previous.take())
        var elapsed: Duration
        try:
            elapsed = self._clock.value().now().checked_sub(self._started)
        except:
            return self._decision_defect(
                Defect.library(LibraryDefect.ClockDeadlineOverflow)
            )
        var decision: PreparedScheduleTransition[Self.S, Self.O]
        comptime if Self.retry_failure:
            ref reason = self._previous.value()._arm[_Failure[Self.E]].error
            decision = (
                self._data.value()
                .value()
                .transition(
                    self._state.value().value().value(),
                    rebind[Self.I](reason._arm[_Failure[Self.X.E]].error),
                    elapsed,
                )
            )
        else:
            decision = (
                self._data.value()
                .value()
                .transition(
                    self._state.value().value().value(),
                    rebind[Self.I](
                        self._previous.value()._arm[_Success[Self.A]].value
                    ),
                    elapsed,
                )
            )
        var output: Self.O
        var next: Optional[Tuple[Duration, Self.S]]
        try:
            output, next = decision^.take()
        except defect:
            return self._decision_defect(defect^)
        _ = output^
        if not next:
            return self._finish(self._previous.take())
        var delay, state = next.take()
        var retired = self._state.value().value().take()
        self._state.value().value() = state^
        _ = retired^
        if context.interrupted():
            return self._finish(
                Exit[Self.A, Self.X.E].failure(self.cancelled())
            )
        self._wait_nonzero = delay != Duration()
        var work: PreparedMemory
        try:
            work = context.work_memory(self._memory.value())
        except error:
            return self._finish(
                Exit[Self.A, Self.X.E].failure(self._memory_error(error))
            )
        try:
            self._wait = self._clock.value().sleep(work, delay)
        except error:
            self._previous = None
            return self._finish(
                Exit[Self.A, Self.X.E].failure(self._clock_error(error))
            )
        if self._wait_nonzero:
            self._frontier = None
        return None

    def settle_driver_loss(mut self) -> Self.E:
        var failure = self.driver_lost()
        if case .some(ref running) = self._running:
            failure = rebind_var[Self.E](running.settle_driver_loss())
            self._running = None
        if self._wait:
            var cancelled = RunContext()
            cancelled.request_cancel()
            _ = _poll_operation(self._wait.value(), cancelled)
            self._wait = None
        var settled = self._finish(Exit[Self.A, Self.X.E].failure(failure^))
        try:
            _ = settled^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if not self._done:
            _ = self.settle_driver_loss()
