"""Schedule jitter with an explicit random capability and checked duration."""

from std.math import fma, inf
from std.utils import Variant

from ..memory.storage import MemoryError
from ..core.outcome import Defect
from ..core.capture import UnsafeAuditedCapture
from .random import HasRandom, validated_sample
from .schedule import Duration, HasClock, Schedule, ScheduleError, elapsed_in


struct JitteredSchedule(ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Wrap a counter schedule and retain its jitter policy in continuations."""

    var _schedule: Schedule
    var _minimum: Float64
    var _maximum: Float64

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Fixed owned Schedule counters and finite numeric factors.
        Schedule.audit_capture()

    def __init__(
        out self, schedule: Schedule, minimum: Float64, maximum: Float64
    ) raises ScheduleError:
        if not (
            0 <= minimum and minimum <= maximum and maximum < inf[.float64]()
        ):
            raise ScheduleError(ScheduleError.InvalidSchedulePolicy)
        self._schedule = schedule
        self._minimum = minimum
        self._maximum = maximum

    def try_clone(self) raises MemoryError -> Self:
        return self

    def step_in[
        R: HasClock & HasRandom
    ](
        self, mut environment: R, started: Duration
    ) raises Defect -> JitterDecision:
        """Check elapsed time, sample through R, and advance a copy of the policy.
        """

        try:
            _ = elapsed_in(environment, started)
        except error:
            return JitterDecision(error)
        var sample = validated_sample(environment)
        var decision = self._schedule.step()
        if case .some(stopped) = decision.stopped():
            return JitterDecision(stopped)
        if case .some(current) = decision.continued():
            var factor = fma(
                sample.get(), self._maximum - self._minimum, self._minimum
            )
            try:
                var delay = Duration.from_seconds_f64(
                    current.delay.as_seconds_f64() * factor
                )
                var next = self
                next._schedule = current.next
                return JitterDecision(
                    JitterContinue(current.output, delay, next)
                )
            except error:
                return JitterDecision(error)
        if case .some(error) = decision.invalid():
            return JitterDecision(error)
        return JitterDecision(
            ScheduleError(ScheduleError.InvalidSchedulePolicy)
        )


@fieldwise_init
struct JitterContinue(ImplicitlyCopyable, Movable):
    var output: UInt
    var delay: Duration
    var next: JitteredSchedule


struct JitterDecision(ImplicitlyCopyable, Movable):
    var _arm: Variant[UInt, JitterContinue, ScheduleError]

    def __init__[Arm: Movable](out self, var arm: Arm):
        self._arm = Variant[UInt, JitterContinue, ScheduleError](arm^)

    def stopped(self) -> Optional[UInt]:
        if self._arm.isa[UInt]():
            return self._arm[UInt]
        return None

    def continued(self) -> Optional[JitterContinue]:
        if self._arm.isa[JitterContinue]():
            return self._arm[JitterContinue]
        return None

    def invalid(self) -> Optional[ScheduleError]:
        if self._arm.isa[ScheduleError]():
            return self._arm[ScheduleError]
        return None
