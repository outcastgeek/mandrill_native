"""Typed jitter policies reusing one sample and the existing policy bank."""
from std.math import fma, inf
from ...core.outcome import Defect, LibraryDefect
from ...memory.storage import MemoryError, PreparedMemory
from ..random import UnitInterval
from ..schedule import Duration
from .sampling import ScheduleSampling, Randomized
from .core import TypedSchedule, TypedScheduleDecision


struct NonnegativeFactor(ImplicitlyCopyable, Movable):
    """A finite nonnegative multiplier, including zero."""

    var _value: Float64

    def __init__(out self, value: Float64) raises Defect:
        if not (0 <= value and value < inf[.float64]()):
            raise Defect.library(LibraryDefect.InvalidSchedulePolicy)
        self._value = value

    def get(self) -> Float64:
        return self._value


@fieldwise_init
struct _Jitter[
    I: Movable & Deinitable, O: Movable & Deinitable, S: ScheduleSampling
](Movable):
    var schedule: TypedSchedule[Self.I, Self.O, Self.S]
    var minimum: NonnegativeFactor
    var maximum: NonnegativeFactor


def _jitter_step[
    I: Movable & Deinitable, O: Movable & Deinitable, S: ScheduleSampling
](
    capture: _Jitter[I, O, S],
    input: I,
    elapsed: Duration,
    sample: Optional[UnitInterval],
    memory: PreparedMemory,
) raises MemoryError -> TypedScheduleDecision[I, O, Randomized]:
    comptime Decision = TypedScheduleDecision[I, O, Randomized]
    guard case .some(unit) = sample else:
        return Decision.failure(
            Defect.library(LibraryDefect.InvalidSchedulePolicy)
        )
    var decision = capture.schedule.step_checked(input, elapsed, sample)
    var successful: Tuple[O, Optional[Tuple[Duration, TypedSchedule[I, O, S]]]]
    try:
        successful = decision^.take()
    except defect:
        return Decision.failure(defect^)
    var output, continuation = successful^
    if not continuation:
        return Decision.stop(output^)
    var delay, next_policy = continuation.take()
    var factor = fma(
        unit.get(),
        capture.maximum.get() - capture.minimum.get(),
        capture.minimum.get(),
    )
    var scaled: Duration
    try:
        scaled = Duration.from_seconds_f64(delay.as_seconds_f64() * factor)
    except:
        return Decision.failure(
            Defect.library(LibraryDefect.ClockDeadlineOverflow)
        )
    var next = TypedSchedule[I, O, Randomized].new_checked[
        _Jitter[I, O, S], _jitter_step[I, O, S]
    ](memory, _Jitter[I, O, S](next_policy^, capture.minimum, capture.maximum))
    return Decision.success((output^, Optional((scaled, next^))))


def jitter[
    I: Movable & Deinitable, O: Movable & Deinitable, S: ScheduleSampling
](
    var schedule: TypedSchedule[I, O, S],
    memory: PreparedMemory,
    minimum: NonnegativeFactor,
    maximum: NonnegativeFactor,
) raises Defect -> TypedSchedule[I, O, Randomized]:
    """Wrap each continuation in the same bank without cloning output/state.

    The runner supplies one sample even for Stop. This wrapper forwards that
    same value to its inner policy and never accesses a random service itself.
    """
    if minimum.get() > maximum.get():
        raise Defect.library(LibraryDefect.InvalidSchedulePolicy)
    return TypedSchedule[I, O, Randomized].new_with_storage[
        _Jitter[I, O, S], _jitter_step[I, O, S]
    ](memory, _Jitter[I, O, S](schedule^, minimum, maximum))
