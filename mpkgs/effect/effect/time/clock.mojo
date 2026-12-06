"""Platform monotonic time through the Mojo standard library."""

from std.time import perf_counter_ns

from ..core.computation import Effect, HasMemory
from ..memory.storage import MemoryError, PreparedMemory
from ..core.outcome import Outcome
from .schedule import Clock, Duration, HasClock


struct MonotonicClock(Clock):
    """Nanosecond readings from the host's Mojo performance counter.

    Readings use the platform's monotonic epoch. Compare readings or calculate
    elapsed time within that epoch.
    """

    def __init__(out self):
        pass

    def now(self) -> Duration:
        return Duration.from_nanoseconds(UInt64(perf_counter_ns()))


def _now[
    R: HasClock, E: Movable & Deinitable
](unused: NoneType, mut environment: R) -> Outcome[Duration, E]:
    return Outcome[Duration, E].success(environment.clock().now())


def clock_now[
    R: HasMemory & HasClock,
    E: Movable & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[Duration, E, R]:
    """Describe reading the clock selected by R after execution admission."""
    return Effect[Duration, E, R].leaf[NoneType, _now[R, E], on_memory](
        None, construction
    )
