"""Checked rate definitions and closed admission/feedback results."""
from std.utils import Variant
from ...time.duration import UtcMillis
from ...time.schedule import Duration


@fieldwise_init
struct RateLimitDefinitionError(ImplicitlyCopyable, Writable):
    comptime SubmillisecondPeriod = 1
    comptime PeriodOverflow = 2
    comptime InvalidAdaptiveBounds = 3
    var code: Int


struct PositiveRate(ImplicitlyCopyable):
    var _value: UInt64

    def __init__(out self, value: UInt64) raises RateLimitDefinitionError:
        if value == 0:
            raise RateLimitDefinitionError(
                RateLimitDefinitionError.InvalidAdaptiveBounds
            )
        self._value = value

    def value(self) -> UInt64:
        return self._value


struct RateLimitPeriod(ImplicitlyCopyable):
    var _millis: PositiveRate

    def __init__(out self, millis: PositiveRate):
        self._millis = millis

    @staticmethod
    def from_millis(millis: PositiveRate) -> Self:
        return Self(millis)

    @staticmethod
    def from_duration(
        duration: Duration,
    ) raises RateLimitDefinitionError -> Self:
        if duration.subsec_nanoseconds() % 1_000_000 != 0:
            raise RateLimitDefinitionError(1)
        var value = UInt128(duration.seconds()) * 1000 + UInt128(
            duration.subsec_nanoseconds() // 1_000_000
        )
        if value == 0 or value > UInt128(UInt64.max):
            raise RateLimitDefinitionError(2)
        return Self(PositiveRate(UInt64(value)))

    def millis(self) -> UInt64:
        return self._millis.value()


struct AdaptiveWindowPolicy(ImplicitlyCopyable):
    var _period: RateLimitPeriod
    var _minimum: PositiveRate
    var _maximum: PositiveRate
    var _initial: PositiveRate
    var _increase: PositiveRate
    var _decrease: PositiveRate

    def __init__(
        out self,
        period: RateLimitPeriod,
        minimum: PositiveRate,
        maximum: PositiveRate,
        initial: PositiveRate,
        increase: PositiveRate,
        decrease: PositiveRate,
    ) raises RateLimitDefinitionError:
        if (
            minimum.value() > initial.value()
            or initial.value() > maximum.value()
        ):
            raise RateLimitDefinitionError(3)
        self._period = period
        self._minimum = minimum
        self._maximum = maximum
        self._initial = initial
        self._increase = increase
        self._decrease = decrease

    def period(self) -> RateLimitPeriod:
        return self._period

    def minimum(self) -> UInt64:
        return self._minimum.value()

    def maximum(self) -> UInt64:
        return self._maximum.value()

    def initial(self) -> UInt64:
        return self._initial.value()

    def increase(self) -> UInt64:
        return self._increase.value()

    def decrease(self) -> UInt64:
        return self._decrease.value()


@fieldwise_init
struct _Fixed(ImplicitlyCopyable):
    var capacity: PositiveRate
    var period: RateLimitPeriod


@fieldwise_init
struct _Token(ImplicitlyCopyable):
    var capacity: PositiveRate
    var refill: PositiveRate
    var period: RateLimitPeriod


struct RateLimitPolicy(Copyable):
    var _arm: Variant[_Fixed, _Token, AdaptiveWindowPolicy]

    def __init__(
        out self, var arm: Variant[_Fixed, _Token, AdaptiveWindowPolicy]
    ):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def fixed_window(capacity: PositiveRate, period: RateLimitPeriod) -> Self:
        return Self(_Fixed(capacity, period))

    @staticmethod
    def token_bucket(
        capacity: PositiveRate, refill: PositiveRate, period: RateLimitPeriod
    ) -> Self:
        return Self(_Token(capacity, refill, period))

    @staticmethod
    def adaptive_window(policy: AdaptiveWindowPolicy) -> Self:
        return Self(policy)

    def is_adaptive(self) -> Bool:
        return self._arm.isa[AdaptiveWindowPolicy]()

    def is_token(self) -> Bool:
        return self._arm.isa[_Token]()

    def maximum(self) -> UInt64:
        if self.is_adaptive():
            return self._arm[AdaptiveWindowPolicy].maximum()
        if self.is_token():
            return self._arm[_Token].capacity.value()
        return self._arm[_Fixed].capacity.value()

    def period(self) -> UInt64:
        if self.is_adaptive():
            return self._arm[AdaptiveWindowPolicy].period().millis()
        if self.is_token():
            return self._arm[_Token].period.millis()
        return self._arm[_Fixed].period.millis()

    def equals(self, other: Self) -> Bool:
        if (
            self.is_adaptive() != other.is_adaptive()
            or self.is_token() != other.is_token()
        ):
            return False
        if self.maximum() != other.maximum() or self.period() != other.period():
            return False
        if self.is_token():
            return (
                self._arm[_Token].refill.value()
                == other._arm[_Token].refill.value()
            )
        if self.is_adaptive():
            var a = self._arm[AdaptiveWindowPolicy]
            var b = other._arm[AdaptiveWindowPolicy]
            return (
                a.minimum() == b.minimum()
                and a.initial() == b.initial()
                and a.increase() == b.increase()
                and a.decrease() == b.decrease()
            )
        return True


@fieldwise_init
struct _Allowed(ImplicitlyCopyable):
    var remaining: UInt64


@fieldwise_init
struct _Denied(ImplicitlyCopyable):
    var remaining: UInt64
    var retry_after: Duration


@fieldwise_init
struct _Cost[tag: Int](ImplicitlyCopyable):
    var requested: PositiveRate
    var maximum: PositiveRate


struct RateLimitDecision(Copyable):
    var _arm: Variant[_Allowed, _Denied, _Cost[0], _Cost[1]]

    def __init__(
        out self, var arm: Variant[_Allowed, _Denied, _Cost[0], _Cost[1]]
    ):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def allowed(remaining: UInt64) -> Self:
        return Self(_Allowed(remaining))

    @staticmethod
    def denied(remaining: UInt64, retry_after: Duration) -> Self:
        return Self(_Denied(remaining, retry_after))

    @staticmethod
    def impossible_cost(requested: PositiveRate, maximum: PositiveRate) -> Self:
        return Self(_Cost[0](requested, maximum))

    @staticmethod
    def adaptation_required(
        requested: PositiveRate, current: PositiveRate
    ) -> Self:
        return Self(_Cost[1](requested, current))

    def is_allowed(self) -> Bool:
        return self._arm.isa[_Allowed]()

    def is_denied(self) -> Bool:
        return self._arm.isa[_Denied]()

    def is_impossible_cost(self) -> Bool:
        return self._arm.isa[_Cost[0]]()

    def is_adaptation_required(self) -> Bool:
        return self._arm.isa[_Cost[1]]()

    def remaining(self) -> Optional[UInt64]:
        if self.is_allowed():
            return self._arm[_Allowed].remaining
        if self.is_denied():
            return self._arm[_Denied].remaining
        return None

    def retry_after(self) -> Optional[Duration]:
        if self.is_denied():
            return self._arm[_Denied].retry_after
        return None

    def requested(self) -> Optional[PositiveRate]:
        if self.is_impossible_cost():
            return self._arm[_Cost[0]].requested
        if self.is_adaptation_required():
            return self._arm[_Cost[1]].requested
        return None

    def maximum(self) -> Optional[PositiveRate]:
        if self.is_impossible_cost():
            return self._arm[_Cost[0]].maximum
        return None

    def current(self) -> Optional[PositiveRate]:
        if self.is_adaptation_required():
            return self._arm[_Cost[1]].maximum
        return None


@fieldwise_init
struct _Signal[tag: Int](ImplicitlyCopyable):
    pass


struct AdaptiveSignal(Copyable):
    var _arm: Variant[_Signal[0], _Signal[1]]

    def __init__(out self, var arm: Variant[_Signal[0], _Signal[1]]):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def healthy() -> Self:
        return Self(_Signal[0]())

    @staticmethod
    def overloaded() -> Self:
        return Self(_Signal[1]())

    def is_healthy(self) -> Bool:
        return self._arm.isa[_Signal[0]]()


@fieldwise_init
struct AdaptiveFeedback(Copyable):
    var instant: UtcMillis
    var ordinal: PositiveRate
    var signal: AdaptiveSignal


@fieldwise_init
struct _Feedback[tag: Int](ImplicitlyCopyable):
    var current: PositiveRate


struct FeedbackOutcome(Copyable):
    var _arm: Variant[_Feedback[0], _Feedback[1]]

    def __init__(out self, var arm: Variant[_Feedback[0], _Feedback[1]]):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def applied(current: PositiveRate) -> Self:
        return Self(_Feedback[0](current))

    @staticmethod
    def ignored_stale(current: PositiveRate) -> Self:
        return Self(_Feedback[1](current))

    def is_applied(self) -> Bool:
        return self._arm.isa[_Feedback[0]]()

    def is_ignored_stale(self) -> Bool:
        return self._arm.isa[_Feedback[1]]()

    def current(self) -> UInt64:
        if self.is_applied():
            return self._arm[_Feedback[0]].current.value()
        return self._arm[_Feedback[1]].current.value()


struct RateLimitStoreCapacity(ImplicitlyCopyable):
    var _maximum: Optional[PositiveRate]

    def __init__(out self, *, maximum: Optional[PositiveRate]):
        self._maximum = maximum

    @staticmethod
    def unbounded() -> Self:
        return Self(maximum=None)

    @staticmethod
    def bounded(maximum: UInt) raises RateLimitDefinitionError -> Self:
        if maximum == 0:
            raise RateLimitDefinitionError(3)
        return Self(maximum=PositiveRate(UInt64(maximum)))

    def has_room(self, count: Int) -> Bool:
        return (
            not self._maximum or UInt64(count) < self._maximum.value().value()
        )


@fieldwise_init
struct MemoryRateLimitError(ImplicitlyCopyable, Writable):
    comptime CapacityExceeded = 1
    comptime PolicyConflict = 2
    comptime ClockRegression = 3
    comptime ArithmeticOverflow = 4
    var code: Int
