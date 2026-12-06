"""Allocation-free five/six-field numeric Cron grammar."""
from .calendar import CivilDateTime


struct CronFieldKind:
    comptime Second = 0
    comptime Minute = 1
    comptime Hour = 2
    comptime Day = 3
    comptime Month = 4
    comptime Weekday = 5


struct CronParseErrorKind:
    comptime FieldCount = 1
    comptime EmptyField = 2
    comptime InvalidNumber = 3
    comptime InvalidRange = 4
    comptime InvalidStep = 5


@fieldwise_init
struct CronParseError(Equatable, ImplicitlyCopyable, Writable):
    var field: Optional[Int]
    var kind: Int
    comptime FieldCount = CronParseErrorKind.FieldCount
    comptime EmptyField = CronParseErrorKind.EmptyField
    comptime InvalidNumber = CronParseErrorKind.InvalidNumber
    comptime InvalidRange = CronParseErrorKind.InvalidRange
    comptime InvalidStep = CronParseErrorKind.InvalidStep

    def __eq__(self, other: Self) -> Bool:
        return self.field == other.field and self.kind == other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write("cron parse error ", self.kind)


struct DayMatch:
    comptime Either = 0
    comptime Both = 1


struct _DayRule[mode: Int](ImplicitlyCopyable):
    """Compile-time day conjunction policy. Zero selects Either, one Both."""

    def __init__(out self):
        comptime assert (
            Self.mode == 0 or Self.mode == 1
        ), "invalid Cron day policy"

    @staticmethod
    def matches(day: Bool, weekday: Bool) -> Bool:
        comptime if Self.mode == 0:
            return day or weekday
        else:
            return day and weekday


@fieldwise_init
struct _FieldSet(ImplicitlyCopyable):
    var mask: UInt64
    var wildcard: Bool

    def contains(self, value: Int) -> Bool:
        return Bool(self.mask & (UInt64(1) << UInt64(value)))


def _number(
    bytes: Span[UInt8, _], start: Int, end: Int, field: Int, kind: Int
) raises CronParseError -> Int:
    var cursor = start
    if cursor < end and bytes[cursor] == 43:
        cursor += 1
    if cursor == end:
        raise CronParseError(field, kind)
    var value = 0
    while cursor < end:
        var byte = Int(bytes[cursor])
        if byte < 48 or byte > 57:
            raise CronParseError(field, kind)
        var digit = byte - 48
        if value > (4294967295 - digit) // 10:
            raise CronParseError(field, kind)
        value = value * 10 + digit
        cursor += 1
    return value


def _field(
    bytes: Span[UInt8, _],
    start: Int,
    end: Int,
    field: Int,
    minimum: Int,
    maximum: Int,
) raises CronParseError -> _FieldSet:
    var mask = UInt64(0)
    var part = start
    if part == end:
        raise CronParseError(field, CronParseError.EmptyField)
    while part < end:
        var finish = part
        while finish < end and bytes[finish] != 44:
            finish += 1
        if finish == part:
            raise CronParseError(field, CronParseError.EmptyField)
        var slash = part
        while slash < finish and bytes[slash] != 47:
            slash += 1
        var step = 1
        if slash < finish:
            step = _number(
                bytes, slash + 1, finish, field, CronParseError.InvalidStep
            )
            if step == 0 or slash == part:
                raise CronParseError(field, CronParseError.InvalidStep)
        var low = minimum
        var high = maximum
        if not (slash == part + 1 and bytes[part] == 42):
            var dash = part
            while dash < slash and bytes[dash] != 45:
                dash += 1
            low = _number(
                bytes, part, dash, field, CronParseError.InvalidNumber
            )
            if dash < slash:
                high = _number(
                    bytes, dash + 1, slash, field, CronParseError.InvalidNumber
                )
            elif slash == finish:
                high = low
        if low < minimum or high > maximum or low > high:
            raise CronParseError(field, CronParseError.InvalidRange)
        var value = low
        while value <= high:
            var bit = 0 if field == 5 and value == 7 else value
            mask |= UInt64(1) << UInt64(bit)
            value += step
        if finish == end:
            break
        part = finish + 1
        if part == end:
            raise CronParseError(field, CronParseError.EmptyField)
    var all_values = UInt64(0)
    for value in range(minimum, maximum + 1):
        var bit = 0 if field == 5 and value == 7 else value
        all_values |= UInt64(1) << UInt64(bit)
    return _FieldSet(mask, mask == all_values)


def _space(bytes: Span[UInt8, _], at: Int) -> Int:
    # Unicode White_Space matches Rust split_whitespace; tokens borrow the input.
    var byte = Int(bytes[at])
    if byte == 32 or (byte >= 9 and byte <= 13):
        return 1
    if at + 1 < len(bytes) and byte == 194:
        if bytes[at + 1] == 133 or bytes[at + 1] == 160:
            return 2
    if at + 2 < len(bytes):
        var second = Int(bytes[at + 1])
        var third = Int(bytes[at + 2])
        if byte == 225 and second == 154 and third == 128:
            return 3
        if byte == 226 and second == 128:
            if (
                (third >= 128 and third <= 138)
                or third == 168
                or third == 169
                or third == 175
            ):
                return 3
        if byte == 226 and second == 129 and third == 159:
            return 3
        if byte == 227 and second == 128 and third == 128:
            return 3
    return 0


struct Cron[day_mode: Int = 0](Copyable, Movable):
    """Numeric five/six-field recipe with an explicit static day policy.

    Cron[0] uses Either and Cron[1] Both when both day fields constrain the date.
    A complete wildcard in one day field delegates to the other field.
    """

    var _fields: Array[_FieldSet, 6]
    var _day_mode: Int

    def __init__(out self, *, var unsafe_fields: Array[_FieldSet, 6]):
        """Internal bridge. parse validates the complete field set."""
        comptime if Self.day_mode == -1:
            self._day_mode = 0
        else:
            _ = _DayRule[Self.day_mode]()
            self._day_mode = Self.day_mode
        self._fields = unsafe_fields^

    def __init__(out self, *, copy: Self):
        self._fields = copy._fields.copy()
        self._day_mode = copy._day_mode

    @staticmethod
    def parse_dynamic(
        expression: String, both_days: Bool
    ) raises CronParseError -> Cron[-1]:
        var result = Cron[-1].parse(expression)
        result._day_mode = Int(both_days)
        return result^

    @staticmethod
    def parse(expression: String) raises CronParseError -> Self:
        return Self.parse_bytes(expression.as_bytes())

    @staticmethod
    def parse_bytes(bytes: Span[UInt8, _]) raises CronParseError -> Self:
        var starts = Array[Int, 6](fill=0)
        var ends = Array[Int, 6](fill=0)
        var count = 0
        var cursor = 0
        while cursor < len(bytes):
            var width = _space(bytes, cursor)
            if width:
                cursor += width
                continue
            if count == 6:
                raise CronParseError(None, CronParseError.FieldCount)
            starts[count] = cursor
            while cursor < len(bytes) and _space(bytes, cursor) == 0:
                cursor += 1
            ends[count] = cursor
            count += 1
        if count != 5 and count != 6:
            raise CronParseError(None, CronParseError.FieldCount)
        var fields = Array[_FieldSet, 6](fill=_FieldSet(0, False))
        var minimums: Array[Int, 6] = [0, 0, 0, 1, 1, 0]
        var maximums: Array[Int, 6] = [59, 59, 23, 31, 12, 7]
        var shift = 6 - count
        if shift:
            fields[0] = _FieldSet(1, False)
        for field in range(shift, 6):
            var input = field - shift
            fields[field] = _field(
                bytes,
                starts[input],
                ends[input],
                field,
                minimums[field],
                maximums[field],
            )
        return Self(unsafe_fields=fields^)

    def matches(self, local: CivilDateTime) -> Bool:
        var year, month, day, hour, minute, second = local.components()
        _ = year
        _ = day
        if not (
            self._fields[0].contains(second)
            and self._fields[1].contains(minute)
            and self._fields[2].contains(hour)
            and self._fields[4].contains(month)
        ):
            return False
        return self.matches_date(local)

    def matches_date(self, local: CivilDateTime) -> Bool:
        var year, month, day, hour, minute, second = local.components()
        _ = year
        _ = hour
        _ = minute
        _ = second
        if not self._fields[4].contains(month):
            return False
        var day_matches = self._fields[3].contains(day)
        var weekday_matches = self._fields[5].contains(local.weekday())
        if self._fields[3].wildcard:
            return weekday_matches
        if self._fields[5].wildcard:
            return day_matches
        comptime if Self.day_mode == -1:
            return (day_matches and weekday_matches) if self._day_mode else (
                day_matches or weekday_matches
            )
        else:
            return _DayRule[Self.day_mode].matches(day_matches, weekday_matches)
