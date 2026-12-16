"""Allocation-free deterministic counter schedules and monotonic clock facts.

Counter transitions follow crates/effect/src/schedule.rs. Runtime defects stay
in ScheduleError until the runner's failure policy classifies them into E.
"""

from std.utils import Variant
from ..memory.storage import MemoryError
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


@fieldwise_init
struct ScheduleError(ImplicitlyCopyable, Movable, Writable):
    """Bounded validation/overflow identity, outside expected application E."""

    var code: Int

    comptime InvalidSchedulePolicy = 1
    comptime ClockDeadlineOverflow = 2
    comptime ScheduleCountOverflow = 3


struct Duration(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Nonnegative seconds plus normalized nanoseconds, matching Rust Duration.

    Arithmetic is checked before changing state; all failures are inline.
    """

    var _seconds: UInt64
    var _nanoseconds: UInt32

    def __init__(out self, seconds: UInt64 = 0):
        self._seconds = seconds
        self._nanoseconds = 0

    @staticmethod
    def from_nanoseconds(value: UInt64) -> Self:
        """Construct an exact normalized duration from an unsigned count."""
        var result = Self(value // 1_000_000_000)
        result._nanoseconds = UInt32(value % 1_000_000_000)
        return result

    @staticmethod
    def from_milliseconds(value: UInt64) -> Self:
        var result = Self(value // 1_000)
        result._nanoseconds = UInt32(value % 1_000) * 1_000_000
        return result

    @staticmethod
    def new(seconds: UInt64, nanoseconds: UInt32) raises ScheduleError -> Self:
        var carry = UInt64(nanoseconds // 1_000_000_000)
        if seconds > UInt64.max - carry:
            raise ScheduleError(ScheduleError.ClockDeadlineOverflow)
        var result = Self(seconds + carry)
        result._nanoseconds = nanoseconds % 1_000_000_000
        return result

    @staticmethod
    def maximum() -> Self:
        var result = Self(UInt64.max)
        result._nanoseconds = 999_999_999
        return result

    def seconds(self) -> UInt64:
        return self._seconds

    def subsec_nanoseconds(self) -> UInt32:
        return self._nanoseconds

    def as_milliseconds(self) -> UInt64:
        """Whole milliseconds elapsed in this `Duration` (truncating sub-ms ns).
        """
        return self._seconds * UInt64(1_000) + UInt64(
            self._nanoseconds // UInt32(1_000_000)
        )

    def as_nanoseconds(self) -> UInt64:
        """Total nanoseconds elapsed in this `Duration` (saturating on u64 overflow).
        """
        comptime NS_PER_SEC = UInt64(1_000_000_000)
        if self._seconds > UInt64.max // NS_PER_SEC:
            return UInt64.max
        var secs_ns = self._seconds * NS_PER_SEC
        var sub_ns = UInt64(self._nanoseconds)
        if secs_ns > UInt64.max - sub_ns:
            return UInt64.max
        return secs_ns + sub_ns

    def __eq__(self, other: Self) -> Bool:
        return (
            self._seconds == other._seconds
            and self._nanoseconds == other._nanoseconds
        )

    def __lt__(self, other: Self) -> Bool:
        return self._seconds < other._seconds or (
            self._seconds == other._seconds
            and self._nanoseconds < other._nanoseconds
        )

    def checked_add(self, other: Self) raises ScheduleError -> Self:
        var nanos = UInt64(self._nanoseconds) + UInt64(other._nanoseconds)
        var carry = nanos // 1_000_000_000
        if self._seconds > UInt64.max - other._seconds:
            raise ScheduleError(ScheduleError.ClockDeadlineOverflow)
        var seconds = self._seconds + other._seconds
        if seconds > UInt64.max - carry:
            raise ScheduleError(ScheduleError.ClockDeadlineOverflow)
        var result = Self(seconds + carry)
        result._nanoseconds = UInt32(nanos % 1_000_000_000)
        return result

    def checked_sub(self, other: Self) raises ScheduleError -> Self:
        if self < other:
            raise ScheduleError(ScheduleError.ClockDeadlineOverflow)
        var seconds = self._seconds - other._seconds
        var nanos: UInt32
        if self._nanoseconds < other._nanoseconds:
            seconds -= 1
            nanos = 1_000_000_000 + self._nanoseconds - other._nanoseconds
        else:
            nanos = self._nanoseconds - other._nanoseconds
        var result = Self(seconds)
        result._nanoseconds = nanos
        return result

    def as_seconds_f64(self) -> Float64:
        return (
            Float64(self._seconds)
            + Float64(self._nanoseconds) / 1_000_000_000.0
        )

    @staticmethod
    def from_seconds_f64(value: Float64) raises ScheduleError -> Self:
        """Convert IEEE seconds using exact nearest-nanosecond, ties-to-even.

        Integer mantissa arithmetic preserves Rust's conversion checkpoints;
        converting a rounded floating nanosecond product would lose tie facts.
        """
        if value < 0:
            raise ScheduleError(ScheduleError.ClockDeadlineOverflow)
        var bits = value.to_bits[DType.uint64]()
        var mantissa_mask = (UInt64(1) << 52) - 1
        var mantissa = (bits & mantissa_mask) | (UInt64(1) << 52)
        var exponent = Int((bits >> 52) & 2047) - 1023
        if exponent < -31:
            return Self()
        if exponent >= 64:
            raise ScheduleError(ScheduleError.ClockDeadlineOverflow)
        if exponent >= 52:
            return Self(mantissa << UInt64(exponent - 52))
        var seconds = UInt64(0)
        var product: UInt128
        var shift: Int
        if exponent < 0:
            product = (
                UInt128(mantissa) << UInt128(44 + exponent)
            ) * 1_000_000_000
            shift = 96
        else:
            seconds = mantissa >> UInt64(52 - exponent)
            product = (
                UInt128((mantissa << UInt64(exponent)) & mantissa_mask)
                * 1_000_000_000
            )
            shift = 52
        var nanos = UInt32(product >> UInt128(shift))
        var remainder = product & ((UInt128(1) << UInt128(shift)) - 1)
        var halfway = UInt128(1) << UInt128(shift - 1)
        if remainder > halfway or (remainder == halfway and (nanos & 1) != 0):
            nanos += 1
        if nanos == 1_000_000_000:
            seconds += 1
            nanos = 0
        var result = Self(seconds)
        result._nanoseconds = nanos
        return result


struct GrowthFactor(ImplicitlyCopyable, Movable):
    """Validated finite exponential multiplier of at least one."""

    var _value: Float64

    def __init__(out self, value: Float64) raises ScheduleError:
        if value < 1 or ((value.to_bits[DType.uint64]() >> 52) & 2047) == 2047:
            raise ScheduleError(ScheduleError.InvalidSchedulePolicy)
        self._value = value

    def get(self) -> Float64:
        return self._value


@fieldwise_init
struct _Recurs(ImplicitlyCopyable, Movable):
    var count: UInt


@fieldwise_init
struct _Spaced(ImplicitlyCopyable, Movable):
    var delay: Duration


@fieldwise_init
struct _Exponential(ImplicitlyCopyable, Movable):
    var delay: Duration
    var factor: GrowthFactor


struct Schedule(ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Reusable counter policy. step observes state; Continue owns next state.

    Recurs(n) continues n times with outputs 0..n-1, then stops with n.
    Exponential validates its next delay before publishing the current step.
    """

    var _index: UInt
    var _timing: Variant[_Recurs, _Spaced, _Exponential]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the closed counter sum contains only scalar duration/factor state.
        pass

    def __init__[T: Movable](out self, var timing: T):
        self._index = 0
        self._timing = Variant[_Recurs, _Spaced, _Exponential](timing^)

    @staticmethod
    def recurs(count: UInt) -> Self:
        return Self(_Recurs(count))

    @staticmethod
    def spaced(delay: Duration) -> Self:
        return Self(_Spaced(delay))

    @staticmethod
    def exponential(initial: Duration, factor: GrowthFactor) -> Self:
        return Self(_Exponential(initial, factor))

    def try_clone(self) raises MemoryError -> Self:
        return self

    def step(self) -> ScheduleDecision:
        if self._timing.isa[_Recurs]():
            if self._index >= self._timing[_Recurs].count:
                return ScheduleDecision(_Stop(self._index))
        if self._index == UInt.max:
            return ScheduleDecision(
                ScheduleError(ScheduleError.ScheduleCountOverflow)
            )
        var next = self
        next._index += 1
        var delay = Duration()
        if self._timing.isa[_Spaced]():
            delay = self._timing[_Spaced].delay
        elif self._timing.isa[_Exponential]():
            var timing = self._timing[_Exponential]
            delay = timing.delay
            try:
                var later = Duration.from_seconds_f64(
                    delay.as_seconds_f64() * timing.factor.get()
                )
                next._timing = _Exponential(later, timing.factor)
            except error:
                return ScheduleDecision(error)
        return ScheduleDecision(ScheduleContinue(self._index, delay, next))

    def step_in[
        R: HasClock
    ](self, environment: R, started: Duration) -> ScheduleDecision:
        """Validate R's elapsed time before deciding, as Rust decide_schedule.

        Counter policies do not otherwise depend on elapsed time. A backwards
        observation returns Invalid before advancing the counter policy.
        """
        try:
            _ = elapsed_in(environment, started)
        except error:
            return ScheduleDecision(error)
        return self.step()


@fieldwise_init
struct _Stop(ImplicitlyCopyable, Movable):
    var output: UInt


@fieldwise_init
struct ScheduleContinue(ImplicitlyCopyable, Movable):
    """Current counter output and delay, plus the next reusable policy."""

    var output: UInt
    var delay: Duration
    var next: Schedule


struct ScheduleDecision(ImplicitlyCopyable, Movable):
    """Exactly one Stop, Continue, or Invalid decision; accessors are checked.
    """

    var _arm: Variant[_Stop, ScheduleContinue, ScheduleError]

    def __init__[T: Movable](out self, var arm: T):
        self._arm = Variant[_Stop, ScheduleContinue, ScheduleError](arm^)

    def stopped(self) -> Optional[UInt]:
        if self._arm.isa[_Stop]():
            return self._arm[_Stop].output
        return None

    def continued(self) -> Optional[ScheduleContinue]:
        if self._arm.isa[ScheduleContinue]():
            return self._arm[ScheduleContinue]
        return None

    def invalid(self) -> Optional[ScheduleError]:
        if self._arm.isa[ScheduleError]():
            return self._arm[ScheduleError]
        return None


trait Clock(Movable):
    """Monotonic time observation; wait admission belongs to the async runner.
    """

    def now(self) -> Duration:
        ...


trait HasClock(Movable):
    """Select the application's concrete monotonic clock capability."""

    comptime ClockType: Clock

    def clock(ref self) -> ref[self] Self.ClockType:
        ...


struct TestClock(Clock):
    """Deterministic clock state. Overflow refuses before changing time.

    This foundation has no timer registrations; cancellable waits and settlement
    are supplied by the async integration, rather than implied by advance().
    """

    var _now: Duration

    def __init__(out self, initial: Duration = Duration()):
        self._now = initial

    def now(self) -> Duration:
        return self._now

    def advance(mut self, duration: Duration) raises ScheduleError:
        var target = self._now.checked_add(duration)
        self._now = target


def elapsed[
    C: Clock
](clock: C, started: Duration) raises ScheduleError -> Duration:
    """Refuse a backwards clock observation through the typed defect channel."""
    return clock.now().checked_sub(started)


def elapsed_in[
    R: HasClock
](environment: R, started: Duration) raises ScheduleError -> Duration:
    """Resolve monotonic time through the run environment's clock capability."""
    return environment.clock().now().checked_sub(started)


def deadline_in[
    R: HasClock
](environment: R, delay: Duration) raises ScheduleError -> Duration:
    """Check a wait deadline before an async provider registers its timer."""
    return environment.clock().now().checked_add(delay)


@fieldwise_init
struct CombineSampling(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """How combined jittered schedules sample randomness across branches."""

    comptime PreserveLeft = Self(1)
    comptime PreserveRight = Self(2)
    comptime Independent = Self(3)
    var code: Int

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def write_to[W: Writer](self, mut writer: W):
        if self.code == 1:
            writer.write("CombineSampling.PreserveLeft")
        elif self.code == 2:
            writer.write("CombineSampling.PreserveRight")
        else:
            writer.write("CombineSampling.Independent")
