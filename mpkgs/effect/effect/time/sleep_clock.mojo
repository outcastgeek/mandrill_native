"""Owning cancellable sleep selected by the same clock capability as now()."""
from std.utils import Variant
from std.builtin.rebind import rebind_var
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import (
    Outcome,
    Defect,
    LibraryDefect,
    FailureReason,
    Refusal,
)
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..memory.storage import PreparedMemory, MemoryError, Reservation
from ..runtime.poll import (
    PendingOperation,
    ComposedOperation,
    RunContext,
    _poll_operation,
)
from .schedule import Clock, Duration, HasClock
from .clock_wait import PreparedClock, ClockWait, ClockWaitError, ClockTick


@fieldwise_init
struct _Interrupted(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Overflow(ImplicitlyCopyable, Movable):
    pass


struct ClockError(Movable, UnsafeAuditedCapture):
    var _arm: Variant[_Interrupted, _Overflow, Defect]
    comptime Interrupted = 1
    comptime Overflow = 2
    comptime Defected = 3

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var arm: Variant[_Interrupted, _Overflow, Defect]):
        self._arm = arm^

    @staticmethod
    def interrupted() -> Self:
        return Self(Variant[_Interrupted, _Overflow, Defect](_Interrupted()))

    @staticmethod
    def overflow() -> Self:
        return Self(Variant[_Interrupted, _Overflow, Defect](_Overflow()))

    @staticmethod
    def defect(var error: Defect) -> Self:
        return Self(Variant[_Interrupted, _Overflow, Defect](error^))

    def kind(self) -> Int:
        if self._arm.isa[_Interrupted]():
            return Self.Interrupted
        if self._arm.isa[_Overflow]():
            return Self.Overflow
        return Self.Defected

    def into_parts(deinit self) -> Variant[_Interrupted, _Overflow, Defect]:
        return self._arm^


trait SleepingClock(Clock, Deinitable):
    comptime Sleep: PendingOperation

    def try_clone(self) raises MemoryError -> Self:
        ...

    def sleep(
        self, duration: Duration, context: RunContext, memory: PreparedMemory
    ) raises MemoryError -> Self.Sleep:
        ...


def _memory(error: ClockWaitError) -> MemoryError:
    return MemoryError(
        error.memory_code,
        error.requested,
        error.available,
        resource=error.resource,
        control=error.control,
        key=error.key,
        region=error.region,
    )


def _error(error: ClockWaitError) -> ClockError:
    if error.code == ClockWaitError.Interrupted:
        return ClockError.interrupted()
    if error.code == ClockWaitError.Overflow:
        return ClockError.overflow()
    if error.code == ClockWaitError.Memory:
        return ClockError.defect(Defect.from_memory(_memory(error)))
    return ClockError.defect(Defect.library(LibraryDefect.RunDriverDropped))


struct PreparedSleep(ComposedOperation, UnsafeAuditedCapture):
    comptime A = ClockTick
    comptime E = ClockError
    var wait: Optional[ClockWait]
    var initial: Optional[ClockError]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var wait: Optional[ClockWait],
        var initial: Optional[ClockError],
    ):
        self.wait = wait^
        self.initial = initial^
        self.done = False

    def cancelled(self) -> ClockError:
        return ClockError.interrupted()

    def driver_lost(self) -> ClockError:
        return ClockError.defect(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.done:
            return
        self.wait = None
        self.initial = ClockError.interrupted()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[ClockTick, ClockError]]:
        if self.done:
            return None
        if self.initial:
            self.done = True
            return Outcome[ClockTick, ClockError].failure(self.initial.take())
        if not self.wait:
            return None
        var pending = _poll_operation(self.wait.value(), context)
        if not pending:
            return None
        self.wait = None
        self.done = True
        var result = pending.take()
        try:
            return Outcome[ClockTick, ClockError].success(result^.take())
        except error:
            return Outcome[ClockTick, ClockError].failure(_error(error))


@fieldwise_init
struct PreparedSleepClock(SleepingClock, UnsafeAuditedCapture):
    comptime Sleep = PreparedSleep
    var clock: PreparedClock

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def try_clone(self) raises MemoryError -> Self:
        try:
            return Self(self.clock.try_clone())
        except error:
            raise _memory(error)

    def now(self) -> Duration:
        return self.clock.now()

    def sleep(
        self, duration: Duration, context: RunContext, memory: PreparedMemory
    ) raises MemoryError -> PreparedSleep:
        if context.interrupted():
            return PreparedSleep(None, ClockError.interrupted())
        try:
            return PreparedSleep(self.clock.sleep(memory, duration), None)
        except error:
            if error.code == ClockWaitError.Memory:
                raise _memory(error)
            return PreparedSleep(None, _error(error))


def _clock_reason[
    E: Movable & Deinitable
](var error: ClockError) -> FailureReason[E]:
    if error.kind() == ClockError.Interrupted:
        return FailureReason[E].interrupted()
    if error.kind() == ClockError.Overflow:
        return FailureReason[E].defected(
            Defect.library(LibraryDefect.ClockDeadlineOverflow)
        )
    var parts = error^.into_parts()
    return FailureReason[E].defected(parts^.unwrap[Defect]())


struct _ClockProviderWait[
    Provider: SleepingClock, Domain: Movable & Deinitable
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = ClockTick
    comptime E = FailureReason[Self.Domain]
    var _wait: Optional[Self.Provider.Sleep]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Provider.Sleep]()
        require_owned_capture[Self.Domain]()

    def __init__(out self, var wait: Self.Provider.Sleep):
        comptime assert (
            Self.Provider.Sleep.A == ClockTick
        ), "SleepingClock.Sleep.A must be ClockTick"
        comptime assert (
            Self.Provider.Sleep.E == ClockError
        ), "SleepingClock.Sleep.E must be ClockError"
        self._wait = wait^

    def cancelled(self) -> Self.E:
        return FailureReason[Self.Domain].interrupted()

    def driver_lost(self) -> Self.E:
        return FailureReason[Self.Domain].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )

    def request_interrupt(mut self):
        if case .some(ref wait) = self._wait:
            wait.request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        comptime assert (
            Self.Provider.Sleep.E == ClockError
        ), "SleepingClock.Sleep.E must be ClockError"
        if case .some(ref wait) = self._wait:
            var error = rebind_var[ClockError](wait.settle_driver_loss())
            self._wait = None
            return _clock_reason[Self.Domain](error^)
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[ClockTick, Self.E]]:
        comptime assert (
            Self.Provider.Sleep.A == ClockTick
        ), "SleepingClock.Sleep.A must be ClockTick"
        comptime assert (
            Self.Provider.Sleep.E == ClockError
        ), "SleepingClock.Sleep.E must be ClockError"
        if not self._wait:
            return None
        var ready = _poll_operation(self._wait.value(), context)
        if not ready:
            return None
        self._wait = None
        var result = rebind_var[Outcome[ClockTick, ClockError]](ready.take())
        try:
            return Outcome[ClockTick, Self.E].success(result^.take())
        except error:
            return Outcome[ClockTick, Self.E].failure(
                _clock_reason[Self.Domain](error^)
            )


def _sleep_tick_factory[
    R: HasMemory & HasClock, E: Movable & Deinitable
](
    duration: Duration, mut environment: R, context: RunContext
) raises MemoryError -> _ClockProviderWait[R.ClockType, E] where conforms_to(
    R.ClockType, SleepingClock
):
    var memory = context.work_memory(environment.memory())
    var wait = environment.clock().sleep(duration, context, memory)
    return _ClockProviderWait[R.ClockType, E](wait^)


def sleep_tick_with_storage[
    R: HasMemory & HasClock, E: Movable & Deinitable
](construction: EffectConstruction[E, R], duration: Duration) -> Effect[
    ClockTick, E, R
] where conforms_to(R.ClockType, SleepingClock):
    """Describe an owned tick from the same R-selected clock as clock_now.

    Pending and output frames are admitted by the existing Effect driver before
    the provider factory. Provider registration uses the context's work memory.
    The caller owns the tick acknowledgement until its continuation boundary.
    """
    return Effect[ClockTick, E, R].pending_reason_with_storage[
        Duration, _ClockProviderWait[R.ClockType, E], _sleep_tick_factory[R, E]
    ](construction, duration)


struct _UnitClockWait[Provider: SleepingClock, Domain: Movable & Deinitable](
    ComposedOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Domain]
    var _inner: _ClockProviderWait[Self.Provider, Self.Domain]
    var _tick: Optional[Reservation[ClockTick]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The reservation owns uninitialized ClockTick storage; the inner wait
        # audit checks every retained provider/application payload.
        _ClockProviderWait[Self.Provider, Self.Domain].audit_capture()

    def __init__(
        out self,
        var inner: _ClockProviderWait[Self.Provider, Self.Domain],
        var tick: Reservation[ClockTick],
    ):
        self._inner = inner^
        self._tick = tick^

    def cancelled(self) -> Self.E:
        return self._inner.cancelled()

    def driver_lost(self) -> Self.E:
        return self._inner.driver_lost()

    def request_interrupt(mut self):
        self._inner.request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        var error = self._inner.settle_driver_loss()
        self._tick = None
        return error^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        var ready = _poll_operation(self._inner, context)
        if not ready:
            return None
        var result = ready.take()
        var tick: ClockTick
        try:
            tick = result^.take()
        except error:
            self._tick = None
            return Outcome[NoneType, Self.E].failure(error^)
        if not self._tick:
            return Outcome[NoneType, Self.E].failure(
                Self.E.refused(
                    Refusal.from_memory(MemoryError(MemoryError.InvalidLayout))
                )
            )
        var slot = self._tick.take()
        var held = slot^.initialize(tick^)._unsafe_erase()
        try:
            context._hold_continuation(held^)
        except error:
            return Outcome[NoneType, Self.E].failure(
                Self.E.refused(Refusal.from_memory(error))
            )
        return Outcome[NoneType, Self.E].success(None)


def _sleep_unit_factory[
    R: HasMemory & HasClock, E: Movable & Deinitable
](
    duration: Duration, mut environment: R, context: RunContext
) raises MemoryError -> _UnitClockWait[R.ClockType, E] where conforms_to(
    R.ClockType, SleepingClock
):
    var memory = context.work_memory(environment.memory())
    var tick = memory.reserve[ClockTick]()
    var wait = environment.clock().sleep(duration, context, memory)
    return _UnitClockWait[R.ClockType, E](
        _ClockProviderWait[R.ClockType, E](wait^), tick^
    )


def sleep_with_storage[
    R: HasMemory & HasClock, E: Movable & Deinitable
](construction: EffectConstruction[E, R], duration: Duration) -> Effect[
    NoneType, E, R
] where conforms_to(R.ClockType, SleepingClock):
    """Sleep through R, retaining the tick until the graph's native boundary.

    The tick's owning storage is admitted before provider registration. Delivery
    transfers that existing lease into the active graph continuation frontier.
    """
    return Effect[NoneType, E, R].pending_reason_with_storage[
        Duration, _UnitClockWait[R.ClockType, E], _sleep_unit_factory[R, E]
    ](construction, duration)
