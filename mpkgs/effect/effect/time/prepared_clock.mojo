"""Startup-selected bounded timer and advancement regions for a virtual clock."""
from std.sys import size_of
from ..memory.storage import (
    MemoryPlan,
    PreparedMemory,
    Partition,
    MemoryError,
    _checked_add,
)
from ..core.capture import UnsafeAuditedCapture
from ..core.computation import Effect, HasMemory
from .schedule import Clock, Duration
from .clock_wait import (
    PreparedClock,
    ClockWait,
    ClockAdvance,
    ClockTick,
    ClockSleep,
    ClockWaitError,
    _State,
    _Timer,
    _Advance,
    _memory,
)


struct _ClockStateRegion:
    pass


struct _ClockTimerRegion:
    pass


struct _ClockAdvanceRegion:
    pass


struct PreparedClockCapacity(Copyable, Movable):
    """Positive outstanding timer and advance ownership limits."""

    var timers: Int
    var advances: Int

    def __init__(out self, timers: Int, advances: Int) raises MemoryError:
        if timers <= 0 or advances <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        self.timers = timers
        self.advances = advances

    def storage_bytes(self) raises MemoryError -> Int:
        """Physical partition charges, excluding the enclosing plan's root."""
        if self.timers <= 0 or self.advances <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var state = Partition[_ClockStateRegion](
            1, size_of[_State]()
        ).storage_bytes()
        var timers = Partition[_ClockTimerRegion](
            self.timers, size_of[_Timer]()
        ).storage_bytes()
        var advances = Partition[_ClockAdvanceRegion](
            self.advances, size_of[_Advance]()
        ).storage_bytes()
        return _checked_add(_checked_add(state, timers), advances)


struct PreparedTestClock(Clock, UnsafeAuditedCapture):
    """Retain one clock and its exact startup-selected physical regions.

    Timer capacity includes elapsed waits until consumption; advancement
    capacity includes withdrawn advancements with outstanding ticks.
    """

    var _clock: PreparedClock
    var _timers: PreparedMemory
    var _advances: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Closed clock metadata and counted region owners, no app pointees.
        pass

    def __init__(
        out self,
        *,
        var unsafe_clock: PreparedClock,
        var unsafe_timers: PreparedMemory,
        var unsafe_advances: PreparedMemory,
    ):
        """Unsafe: transfer same-clock metadata and exclusively selected regions.
        """
        self._clock = unsafe_clock^
        self._timers = unsafe_timers^
        self._advances = unsafe_advances^

    @staticmethod
    def prepare(
        memory: MemoryPlan, initial: Duration, capacity: PreparedClockCapacity
    ) raises ClockWaitError -> Self:
        """Carve all clock storage from the supplied application plan."""
        var state_backing: PreparedMemory
        var timer_backing: PreparedMemory
        var advance_backing: PreparedMemory
        try:
            _ = capacity.storage_bytes()
            var state = memory.partition(
                Partition[_ClockStateRegion](1, size_of[_State]())
            )
            var timers = memory.partition(
                Partition[_ClockTimerRegion](capacity.timers, size_of[_Timer]())
            )
            var advances = memory.partition(
                Partition[_ClockAdvanceRegion](
                    capacity.advances, size_of[_Advance]()
                )
            )
            state_backing = state^._seal_backing()
            timer_backing = timers^._seal_backing()
            advance_backing = advances^._seal_backing()
        except error:
            raise _memory(error)
        var clock = PreparedClock(state_backing, initial)
        return Self(
            unsafe_clock=clock^,
            unsafe_timers=timer_backing^,
            unsafe_advances=advance_backing^,
        )

    def try_clone(self) raises ClockWaitError -> Self:
        var clock = self._clock.try_clone()
        try:
            return Self(
                unsafe_clock=clock^,
                unsafe_timers=self._timers.try_clone(),
                unsafe_advances=self._advances.try_clone(),
            )
        except error:
            raise _memory(error)

    def now(self) -> Duration:
        return self._clock.now()

    def pending(self) -> Int:
        return self._clock.pending()

    def sleep(self, duration: Duration) raises ClockWaitError -> ClockWait:
        return self._clock.sleep(self._timers, duration)

    def advance(self, duration: Duration) raises ClockWaitError -> ClockAdvance:
        return self._clock.advance(self._advances, duration)


trait HasPreparedTestClock(Movable):
    def prepared_clock(ref self) -> ref[self] PreparedTestClock:
        ...


def _sleep[
    R: HasMemory & HasPreparedTestClock, E: Movable & Deinitable
](duration: Duration, mut environment: R) -> ClockSleep[E]:
    ref selected = environment.prepared_clock()
    return ClockSleep[E].prepare(selected._clock, selected._timers, duration)


def prepared_sleep_tick[
    R: HasMemory & HasPreparedTestClock,
    E: Movable & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](duration: Duration, mut construction: PreparedMemory) -> Effect[
    ClockTick, E, R
]:
    """Cold R-selected wait using the clock's retained timer region."""
    return Effect[ClockTick, E, R].pending_reason[
        Duration, ClockSleep[E], _sleep[R, E], on_memory
    ](duration, construction)
