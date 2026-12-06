"""Pure Gregorian civil values and explicit zone resolution.

Conversions depend only on civil inputs and the explicitly selected zone.
"""
from ..duration import UtcMillis


@fieldwise_init
struct CalendarTimeError(Equatable, ImplicitlyCopyable, Writable):
    var code: Int
    comptime InvalidLocalDateTime = 1
    comptime InvalidOffset = 2
    comptime OutOfRange = 3

    def write_to(self, mut writer: Some[Writer]):
        writer.write("calendar time error ", self.code)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code


def _leap(year: Int) -> Bool:
    return year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)


def _month_days(year: Int, month: Int) -> Int:
    if month == 2:
        return 29 if _leap(year) else 28
    if month == 4 or month == 6 or month == 9 or month == 11:
        return 30
    return 31


def _civil_days(year: Int, month: Int, day: Int) -> Int:
    # March-based Gregorian eras keep leap-day arithmetic local to each era.
    var adjusted = year - Int(month <= 2)
    var era = adjusted // 400
    var within = adjusted - era * 400
    var shifted_month = month - 3 if month > 2 else month + 9
    var ordinal = (153 * shifted_month + 2) // 5 + day - 1
    return (
        era * 146097
        + within * 365
        + within // 4
        - within // 100
        + ordinal
        - 719468
    )


struct CivilDateTime(Equatable, ImplicitlyCopyable):
    """Validated proleptic Gregorian second, matching the Rust calendar range.
    """

    var _year: Int
    var _month: Int
    var _day: Int
    var _hour: Int
    var _minute: Int
    var _second: Int

    def __init__(
        out self,
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int,
    ) raises CalendarTimeError:
        if (
            year < -262143
            or year > 262142
            or month < 1
            or month > 12
            or day < 1
            or day > _month_days(year, month)
            or hour < 0
            or hour > 23
            or minute < 0
            or minute > 59
            or second < 0
            or second > 59
        ):
            raise CalendarTimeError(CalendarTimeError.InvalidLocalDateTime)
        self._year = year
        self._month = month
        self._day = day
        self._hour = hour
        self._minute = minute
        self._second = second

    @staticmethod
    def new(
        year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int
    ) raises CalendarTimeError -> Self:
        return Self(year, month, day, hour, minute, second)

    def components(self) -> Tuple[Int, Int, Int, Int, Int, Int]:
        return (
            self._year,
            self._month,
            self._day,
            self._hour,
            self._minute,
            self._second,
        )

    def __eq__(self, other: Self) -> Bool:
        return self.components() == other.components()

    def __lt__(self, other: Self) -> Bool:
        return self.epoch_seconds() < other.epoch_seconds()

    def __le__(self, other: Self) -> Bool:
        return self.epoch_seconds() <= other.epoch_seconds()

    def __gt__(self, other: Self) -> Bool:
        return self.epoch_seconds() > other.epoch_seconds()

    def __ge__(self, other: Self) -> Bool:
        return self.epoch_seconds() >= other.epoch_seconds()

    def weekday(self) -> Int:
        """Sunday is zero, as in the Rust Cron weekday field."""
        return (_civil_days(self._year, self._month, self._day) + 4) % 7

    def epoch_seconds(self) -> Int:
        return (
            _civil_days(self._year, self._month, self._day) * 86400
            + self._hour * 3600
            + self._minute * 60
            + self._second
        )

    @staticmethod
    def from_epoch_seconds(seconds: Int) raises CalendarTimeError -> Self:
        var days = seconds // 86400
        var within_day = seconds - days * 86400
        var shifted = days + 719468
        var era = shifted // 146097
        var ordinal = shifted - era * 146097
        var within = (
            ordinal - ordinal // 1460 + ordinal // 36524 - ordinal // 146096
        ) // 365
        var year = within + era * 400
        var year_day = ordinal - (365 * within + within // 4 - within // 100)
        var month_index = (5 * year_day + 2) // 153
        var day = year_day - (153 * month_index + 2) // 5 + 1
        var month = month_index + 3 if month_index < 10 else month_index - 9
        year += Int(month <= 2)
        return Self(
            year,
            month,
            day,
            within_day // 3600,
            (within_day % 3600) // 60,
            within_day % 60,
        )


struct LocalResolution(Equatable, ImplicitlyCopyable):
    """A zone's unique instant, gap, or ordered pair of overlapped instants."""

    var kind: Int
    var earlier: UtcMillis
    var later: UtcMillis
    comptime Unique = 0
    comptime Gap = 1
    comptime Overlap = 2

    def __init__(out self, kind: Int, earlier: UtcMillis, later: UtcMillis):
        self.kind = kind
        self.earlier = earlier
        self.later = later

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.Gap:
            return True
        if self.kind == Self.Unique:
            return self.earlier == other.earlier
        return self.earlier == other.earlier and self.later == other.later

    @staticmethod
    def unique(instant: UtcMillis) -> Self:
        return Self(Self.Unique, instant, instant)

    @staticmethod
    def gap() -> Self:
        return Self(Self.Gap, UtcMillis(0), UtcMillis(0))

    @staticmethod
    def overlap(earlier: UtcMillis, later: UtcMillis) -> Self:
        return Self(Self.Overlap, earlier, later)


trait CalendarZone:
    """Resolve civil time using an explicit logical zone and version.

    Every realized offset must have magnitude strictly below one civil day.
    Cron validates this provider contract when accepting occurrences.
    """

    comptime Error: Movable & Deinitable

    def resolve(
        self, local: CivilDateTime
    ) raises Self.Error -> LocalResolution:
        ...


struct FixedOffsetZone(CalendarZone, Equatable, ImplicitlyCopyable):
    comptime Error = CalendarTimeError
    var _seconds_east: Int

    def __init__(out self, seconds: Int) raises CalendarTimeError:
        if seconds <= -86400 or seconds >= 86400:
            raise CalendarTimeError(CalendarTimeError.InvalidOffset)
        self._seconds_east = seconds

    @staticmethod
    def east_seconds(seconds: Int) raises CalendarTimeError -> Self:
        return Self(seconds)

    def seconds_east(self) -> Int:
        return self._seconds_east

    def __eq__(self, other: Self) -> Bool:
        return self._seconds_east == other._seconds_east

    def resolve(
        self, local: CivilDateTime
    ) raises CalendarTimeError -> LocalResolution:
        var seconds = local.epoch_seconds() - self._seconds_east
        try:
            _ = CivilDateTime.from_epoch_seconds(seconds)
        except:
            raise CalendarTimeError(CalendarTimeError.OutOfRange)
        var milliseconds = seconds * 1000
        return LocalResolution.unique(UtcMillis(Int64(milliseconds)))
