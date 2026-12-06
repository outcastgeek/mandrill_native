"""Wall-clock instants and deadlines with exact millisecond arithmetic."""

from std.atomic import Atomic
from std.time.time import _CTimeSpec

from ..core.computation import Effect, EffectConstruction, HasMemory
from ..memory.storage import MemoryError, PreparedMemory, SharedSlot
from ..core.outcome import Outcome
from .schedule import Duration


@fieldwise_init
struct TimeError(ImplicitlyCopyable, Movable, Writable):
    comptime OutOfRange = 1
    comptime SubmillisecondPrecision = 2
    var code: Int

    def write_to(self, mut writer: Some[Writer]):
        if self.code == Self.OutOfRange:
            writer.write("OutOfRange")
        elif self.code == Self.SubmillisecondPrecision:
            writer.write("SubmillisecondPrecision")
        else:
            writer.write("wall-clock time error ", self.code)


comptime SystemTime = _CTimeSpec


comptime _NANOS_PER_MILLISECOND = 1_000_000
comptime _MILLIS_PER_SECOND = 1_000


def _milliseconds(duration: Duration) raises TimeError -> Int128:
    var nanos = duration.subsec_nanoseconds()
    if nanos % _NANOS_PER_MILLISECOND != 0:
        raise TimeError(TimeError.SubmillisecondPrecision)
    return Int128(duration.seconds()) * _MILLIS_PER_SECOND + Int128(
        nanos // _NANOS_PER_MILLISECOND
    )


struct UtcMillis(Equatable, ImplicitlyCopyable, Movable):
    """Signed milliseconds from the Unix epoch."""

    var _value: Int64

    def __init__(out self, value: Int64):
        self._value = value

    def value(self) -> Int64:
        return self._value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __lt__(self, other: Self) -> Bool:
        return self._value < other._value

    @staticmethod
    def _checked(value: Int128) raises TimeError -> Self:
        if value < Int128(Int64.min) or value > Int128(Int64.max):
            raise TimeError(TimeError.OutOfRange)
        return Self(Int64(value))

    @staticmethod
    def from_system_time(value: SystemTime) raises TimeError -> Self:
        """Convert normalized native epoch seconds without losing precision."""
        if value.tv_nsec < 0 or value.tv_nsec >= 1_000_000_000:
            raise TimeError(TimeError.OutOfRange)
        if value.tv_nsec % _NANOS_PER_MILLISECOND != 0:
            raise TimeError(TimeError.SubmillisecondPrecision)
        return Self._checked(
            Int128(value.tv_sec) * _MILLIS_PER_SECOND
            + Int128(value.tv_nsec // _NANOS_PER_MILLISECOND)
        )

    def to_system_time(self) raises TimeError -> SystemTime:
        """Return canonical native time on either side of the Unix epoch."""
        var millis = Int128(self._value)
        var seconds = millis // _MILLIS_PER_SECOND
        var remainder = millis - seconds * _MILLIS_PER_SECOND
        if remainder < 0:
            seconds -= 1
            remainder += _MILLIS_PER_SECOND
        var nanos = remainder * _NANOS_PER_MILLISECOND
        if (
            seconds < Int128(Int.min)
            or seconds > Int128(Int.max)
            or nanos < 0
            or nanos > Int128(Int.max)
        ):
            raise TimeError(TimeError.OutOfRange)
        return SystemTime(Int(seconds), Int(nanos))

    def checked_add(self, duration: Duration) raises TimeError -> Self:
        return Self._checked(Int128(self._value) + _milliseconds(duration))

    def checked_sub(self, duration: Duration) raises TimeError -> Self:
        return Self._checked(Int128(self._value) - _milliseconds(duration))

    def to_be_bytes(self) -> Array[UInt8, 8]:
        var bits = UInt64(self._value)
        var bytes = Array[UInt8, 8](fill=0)
        for index in range(8):
            bytes[7 - index] = UInt8(bits)
            bits >>= 8
        return bytes^

    @staticmethod
    def from_be_bytes(bytes: Array[UInt8, 8]) -> Self:
        var bits = UInt64(0)
        for index in range(8):
            bits = (bits << 8) | UInt64(bytes[index])
        return Self(Int64(bits))


struct Deadline(Equatable, ImplicitlyCopyable, Movable):
    """A persistable deadline in UTC milliseconds."""

    var _instant: UtcMillis

    def __init__(out self, instant: UtcMillis):
        self._instant = instant

    @staticmethod
    def at(instant: UtcMillis) -> Self:
        return Self(instant)

    @staticmethod
    def after(now: UtcMillis, duration: Duration) raises TimeError -> Self:
        return Self(now.checked_add(duration))

    def instant(self) -> UtcMillis:
        return self._instant

    def __eq__(self, other: Self) -> Bool:
        return self._instant == other._instant

    def __lt__(self, other: Self) -> Bool:
        return self._instant < other._instant

    def has_elapsed(self, now: UtcMillis) -> Bool:
        return not now < self._instant

    def remaining(self, now: UtcMillis) -> Optional[Duration]:
        if self.has_elapsed(now):
            return None
        # The positive difference of two Int64 values always fits UInt64.
        var millis = UInt64(Int128(self._instant.value()) - Int128(now.value()))
        return Duration.from_milliseconds(millis)


trait WallClock(Movable):
    comptime Failure: Movable & Deinitable

    def now(self) -> Outcome[UtcMillis, Self.Failure]:
        ...

    def now_effect[
        R: HasMemory
    ](self, construction: EffectConstruction[Self.Failure, R]) -> Effect[
        UtcMillis, Self.Failure, R
    ]:
        """Retain this provider in a lazy, complete Effect-valued reading."""
        ...


trait HasWallClock(HasMemory):
    comptime WallClockType: WallClock

    def wall_clock(ref self) -> ref[self] Self.WallClockType:
        ...


struct TestWallClock(WallClock):
    """Shareable UTC test source stored in an admitted application slot."""

    comptime Failure = TimeError
    var _millis: SharedSlot[Atomic[Int64]]

    def __init__(
        out self, memory: PreparedMemory, initial: UtcMillis
    ) raises MemoryError:
        var reserved = memory.reserve[Atomic[Int64]]()
        self._millis = reserved^.initialize(Atomic(initial.value())).share()

    def __init__(out self, var millis: SharedSlot[Atomic[Int64]]):
        self._millis = millis^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._millis.try_clone())

    def instant(self) -> UtcMillis:
        return UtcMillis(self._millis.value().load())

    def now(self) -> Outcome[UtcMillis, Self.Failure]:
        return Outcome[UtcMillis, Self.Failure].success(self.instant())

    def now_effect[
        R: HasMemory
    ](self, construction: EffectConstruction[Self.Failure, R]) -> Effect[
        UtcMillis, Self.Failure, R
    ]:
        comptime Reading = Effect[UtcMillis, Self.Failure, R]
        var retained: SharedSlot[Atomic[Int64]]
        try:
            retained = self._millis.try_clone()
        except error:
            return Reading.refused(error^, construction._on_memory)
        return Reading._leaf_with_storage[
            SharedSlot[Atomic[Int64]], _test_wall_read[R]
        ](construction, retained^)

    def set(self, instant: UtcMillis):
        self._millis._unsafe_mut_pointer()[].store(instant.value())

    def advance(self, duration: Duration) raises TimeError -> UtcMillis:
        # Ownership is retained by self. Atomic synchronizes all shared access.
        var millis = self._millis._unsafe_mut_pointer()
        var current = millis[].load()
        while True:
            var next = UtcMillis(current).checked_add(duration)
            if millis[].compare_exchange(current, next.value()):
                return next


def _test_wall_read[
    R: HasMemory
](millis: SharedSlot[Atomic[Int64]], mut environment: R) -> Outcome[
    UtcMillis, TimeError
]:
    return Outcome[UtcMillis, TimeError].success(
        UtcMillis(millis.value().load())
    )


def _wall_now[
    R: HasWallClock,
    on_memory: def(MemoryError) thin -> R.WallClockType.Failure,
](unused: NoneType, mut environment: R) -> Effect[
    UtcMillis, R.WallClockType.Failure, R
]:
    comptime Reading = Effect[UtcMillis, R.WallClockType.Failure, R]
    var construction: EffectConstruction[R.WallClockType.Failure, R]
    try:
        construction = EffectConstruction[
            R.WallClockType.Failure, R
        ].from_environment(environment, on_memory)
    except error:
        return Reading.refused(error^, on_memory)
    return environment.wall_clock().now_effect[R](construction)


def wall_now[
    R: HasWallClock,
    on_memory: def(MemoryError) thin -> R.WallClockType.Failure,
](mut construction: PreparedMemory) -> Effect[
    UtcMillis, R.WallClockType.Failure, R
]:
    """Describe reading the timestamp provider selected by the executing R."""

    return Effect[UtcMillis, R.WallClockType.Failure, R].defer[
        NoneType, _wall_now[R, on_memory], on_memory
    ](None, construction)
