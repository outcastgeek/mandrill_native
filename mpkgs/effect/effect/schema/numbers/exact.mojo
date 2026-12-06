"""Resource-owned exact tokens, closed numeric predicates and bounded division."""
from std.utils import Variant
from .managed import ManagedNumber, _digit
from .scratch import (
    PreparedNumericScratchPool,
    OrdinaryNumericScratch,
    NumericScratchSource,
    NumericScratchLease,
)
from .text import NumericText
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource, IssueSegment
from ...encoding.bytes import PreparedBytePool, SharedPreparedBytes
from ...encoding.owned import EncodingBytes
from ...memory.storage import PreparedMemory, MemoryError
from ..json import JsonValue, ValueKind, PreparedJsonParserPool, JsonParser
from ..context import ParseContext
from ..owned_writer import JsonWriter
from std.collections.string import StringSpan


@fieldwise_init
struct _PreparedEncoding(Movable):
    var output: PreparedBytePool
    var parser: PreparedJsonParserPool
    var controls: PreparedMemory


@fieldwise_init
struct _OrdinaryEncoding(Movable):
    var parser: JsonParser
    var controls: PreparedMemory


struct NumericEncoding(Movable):
    """A complete ownership authority for either prepared or growing output."""

    var _arm: Variant[_PreparedEncoding, _OrdinaryEncoding]

    def __init__(
        out self, var arm: Variant[_PreparedEncoding, _OrdinaryEncoding]
    ):
        self._arm = arm^

    @staticmethod
    def prepared(
        output: PreparedBytePool,
        parser: PreparedJsonParserPool,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            Variant[_PreparedEncoding, _OrdinaryEncoding](
                _PreparedEncoding(
                    output.try_clone(), parser.try_clone(), controls.try_clone()
                )
            )
        )

    @staticmethod
    def ordinary(controls: PreparedMemory) raises MemoryError -> Self:
        return Self(
            Variant[_PreparedEncoding, _OrdinaryEncoding](
                _OrdinaryEncoding(JsonParser(controls), controls.try_clone())
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[_PreparedEncoding]():
            ref selected = self._arm[_PreparedEncoding]
            return Self.prepared(
                selected.output, selected.parser, selected.controls
            )
        ref selected = self._arm[_OrdinaryEncoding]
        return Self(
            Variant[_PreparedEncoding, _OrdinaryEncoding](
                _OrdinaryEncoding(
                    selected.parser.try_clone(), selected.controls.try_clone()
                )
            )
        )

    def decode(
        self, value: JsonValue, maximum: Int
    ) raises SchemaIssue -> JsonExactNumber:
        if self._arm.isa[_PreparedEncoding]():
            ref selected = self._arm[_PreparedEncoding]
            return JsonExactNumber.parse(
                value.text(), maximum, selected.output, selected.controls
            )
        return JsonExactNumber.parse(
            value.text(), maximum, self._arm[_OrdinaryEncoding].controls
        )

    def encode(
        self, token: Span[mut=False, UInt8, _], mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        if self._arm.isa[_PreparedEncoding]():
            return self._arm[_PreparedEncoding].parser.parse_unconfigured(token)
        return self._arm[_OrdinaryEncoding].parser.parse_unconfigured(token)

    def encode_unconfigured(
        self, token: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> JsonValue:
        if self._arm.isa[_PreparedEncoding]():
            return self._arm[_PreparedEncoding].parser.parse_unconfigured(token)
        return self._arm[_OrdinaryEncoding].parser.parse_unconfigured(token)


trait _ExactValue(Deinitable, Movable):
    def as_span(
        ref self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        ...

    def compare(self, other: Self) raises MemoryError -> Int:
        ...

    @staticmethod
    def from_encoded(
        value: JsonValue, maximum: Int, encoding: NumericEncoding
    ) raises SchemaIssue -> Self:
        ...

    def encode_numeric(
        self, encoding: NumericEncoding, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        ...

    def encode_unconfigured_numeric(
        self, encoding: NumericEncoding
    ) raises SchemaIssue -> JsonValue:
        ...

    def write_numeric(self, mut writer: JsonWriter) raises SchemaIssue:
        ...


@fieldwise_init
struct JsonExactNumber(_ExactValue):
    var _text: NumericText

    @staticmethod
    def from_encoded(
        value: JsonValue, maximum: Int, encoding: NumericEncoding
    ) raises SchemaIssue -> Self:
        var kind = value.kind()
        if kind != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.number, kind
            )
        return encoding.decode(value, maximum)

    def encode_numeric(
        self, encoding: NumericEncoding, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        return encoding.encode(self.as_span(), context)

    def encode_unconfigured_numeric(
        self, encoding: NumericEncoding
    ) raises SchemaIssue -> JsonValue:
        return encoding.encode_unconfigured(self.as_span())

    def write_numeric(self, mut writer: JsonWriter) raises SchemaIssue:
        writer.number(StringSpan(unsafe_from_utf8=self.as_span()))

    @staticmethod
    def parse(
        text: Span[mut=False, UInt8, _],
        digits_limit: Int,
        output: PreparedBytePool,
        controls: PreparedMemory,
    ) raises SchemaIssue -> Self:
        count_digits(text, digits_limit)
        var parsed = ManagedNumber.parse(text)
        if not parsed:
            raise SchemaIssue(SchemaIssueKind.out_of_range)
        try:
            var destination = output.checkout()
            for index in range(parsed.value().normalized_length()):
                destination.append(parsed.value().normalized_byte(index))
            return Self(NumericText(destination^.share(controls)))
        except error:
            raise SchemaIssue.backing(error)

    @staticmethod
    def parse(
        text: Span[mut=False, UInt8, _],
        digits_limit: Int,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        count_digits(text, digits_limit)
        var parsed = ManagedNumber.parse(text)
        if not parsed:
            raise SchemaIssue(SchemaIssueKind.out_of_range)
        try:
            var owner = memory.reserve[EncodingBytes]()
            var bytes = EncodingBytes(memory)
            bytes.reserve_exact(parsed.value().normalized_length())
            for index in range(parsed.value().normalized_length()):
                bytes.append(parsed.value().normalized_byte(index))
            return Self(NumericText(owner^.initialize(bytes^).share()))
        except error:
            raise SchemaIssue.backing(error)

    def as_span(ref self) -> Span[mut=False, UInt8, origin_of(self)]:
        var span = self._text.as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(span.unsafe_ptr())
            ),
            length=len(span),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._text.try_clone())

    def as_str(self) -> StringSpan[origin_of(self)]:
        return StringSpan(unsafe_from_utf8=self.as_span())

    def compare(self, other: Self) raises MemoryError -> Int:
        var a = ManagedNumber.parse(self.as_span())
        var b = ManagedNumber.parse(other.as_span())
        if not a or not b:
            raise MemoryError(MemoryError.InvalidRange)
        return a.value().compare(b.value())

    def is_integer(self) -> Bool:
        var value = ManagedNumber.parse(self.as_span())
        return Bool(value) and value.value().is_integer()

    def multiple_of[
        S: NumericScratchSource
    ](self, divisor: Self, scratch: S) raises SchemaIssue -> Bool:
        return multiple(self.as_span(), divisor.as_span(), scratch)

    def multiple_of(
        self, divisor: Self, memory: PreparedMemory
    ) raises SchemaIssue -> Bool:
        var authority: OrdinaryNumericScratch
        try:
            authority = OrdinaryNumericScratch(memory.try_clone())
        except error:
            raise SchemaIssue.backing(error)
        return multiple(self.as_span(), divisor.as_span(), authority)

    def to_big_integer(
        self,
        maximum_digits: Int,
        output: PreparedBytePool,
        controls: PreparedMemory,
    ) raises SchemaIssue -> ExactInteger:
        if maximum_digits <= 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var parsed = ManagedNumber.parse(self.as_span())
        if not parsed or not parsed.value().is_integer():
            raise SchemaIssue(SchemaIssueKind.out_of_range)
        var parts = parsed.value().decimal()
        var width = _integer_width(parsed.value(), maximum_digits)
        try:
            var bytes = output.checkout()
            if parts.negative:
                bytes.append(UInt8(45))
            if parts.significant == 0:
                bytes.append(UInt8(48))
            else:
                for index in range(width):
                    bytes.append(parts.digit(index))
            return ExactInteger(NumericText(bytes^.share(controls)))
        except error:
            raise SchemaIssue.backing(error)

    def to_big_integer(
        self, maximum_digits: Int, memory: PreparedMemory
    ) raises SchemaIssue -> ExactInteger:
        var parsed = ManagedNumber.parse(self.as_span())
        if not parsed:
            raise SchemaIssue(SchemaIssueKind.out_of_range)
        var width = _integer_width(parsed.value(), maximum_digits)
        var parts = parsed.value().decimal()
        try:
            var owner = memory.reserve[EncodingBytes]()
            var bytes = EncodingBytes(memory)
            if parts.negative:
                bytes.append(UInt8(45))
            if parts.significant == 0:
                bytes.append(UInt8(48))
            else:
                for index in range(width):
                    bytes.append(parts.digit(index))
            return ExactInteger(NumericText(owner^.initialize(bytes^).share()))
        except error:
            raise SchemaIssue.backing(error)


@fieldwise_init
struct ExactInteger(Movable):
    var _text: NumericText

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var span = self._text.as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(span.unsafe_ptr())
            ),
            length=len(span),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._text.try_clone())

    def as_str(self) -> StringSpan[origin_of(self)]:
        return StringSpan(unsafe_from_utf8=self.as_span())


def _integer_width(
    parsed: ManagedNumber[_], maximum: Int
) raises SchemaIssue -> Int:
    if maximum <= 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    if not parsed.is_integer():
        raise SchemaIssue(SchemaIssueKind.out_of_range)
    var parts = parsed.decimal()
    if parts.significant == 0:
        return 1
    var one = ManagedNumber.parse("1".as_bytes()).value()
    var too_wide: Bool
    try:
        too_wide = parsed.scale_at_least(one, UInt(maximum))
    except error:
        raise SchemaIssue.backing(error)
    if too_wide:
        raise SchemaIssue.limit(SchemaResource.IntegerDigits)
    var low = 0
    var high = maximum - 1
    while low < high:
        var mid = low + (high - low) // 2 + 1
        var at_least: Bool
        try:
            at_least = parsed.scale_at_least(one, UInt(mid))
        except error:
            raise SchemaIssue.backing(error)
        if at_least:
            low = mid
        else:
            high = mid - 1
    var coefficient = parts.significant - parts.trailing
    if low > Int.max - coefficient or coefficient + low > maximum:
        raise SchemaIssue.limit(SchemaResource.IntegerDigits)
    if low > Int(UInt32.max):
        raise SchemaIssue(SchemaIssueKind.out_of_range)
    return coefficient + low


def count_digits(
    token: Span[mut=False, UInt8, _], limit: Int
) raises SchemaIssue:
    if limit <= 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var count = 0
    for byte in token:
        count += Int(_digit(byte))
        if count > limit:
            raise SchemaIssue.limit(SchemaResource.IntegerDigits)


def _trim(mut values: Span[mut=True, UInt8, _], length: Int) -> Int:
    var first = 0
    while first + 1 < length and values[first] == 0:
        first += 1
    for index in range(length - first):
        values[index] = values[index + first]
    return length - first


def _divide(
    mut values: Span[mut=True, UInt8, _], length: Int, divisor: Int
) -> Int:
    var carry = 0
    for index in range(length):
        var value = carry * 10 + Int(values[index])
        values[index] = UInt8(value // divisor)
        carry = value % divisor
    return _trim(values, length)


def _factor_counts(
    mut digits: Span[mut=True, UInt8, _], length: Int
) raises MemoryError -> Tuple[UInt, UInt]:
    var twos = UInt(0)
    var fives = UInt(0)
    var reduced = length
    while Int(digits[reduced - 1]) % 2 == 0:
        reduced = _divide(digits, reduced, 2)
        if twos == UInt.max:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        twos += 1
    while Int(digits[reduced - 1]) % 5 == 0:
        reduced = _divide(digits, reduced, 5)
        if fives == UInt.max:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        fives += 1
    return twos, fives


def _factor_scale(
    a: ManagedNumber[_], b: ManagedNumber[_], twos: UInt, fives: UInt
) raises MemoryError -> UInt:
    var low = UInt(0)
    var high = max(twos, fives)
    while low < high:
        var mid = low + (high - low) // 2 + 1
        if a.scale_at_least(b, mid):
            low = mid
        else:
            high = mid - 1
    return low


def multiple[
    S: NumericScratchSource
](
    token: Span[mut=False, UInt8, _],
    bound: Span[mut=False, UInt8, _],
    scratch: S,
    factors: Optional[Tuple[UInt, UInt]] = None,
) raises SchemaIssue -> Bool:
    var a = ManagedNumber.parse(token)
    var b = ManagedNumber.parse(bound)
    if not a or not b:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var parts = a.value().decimal()
    var divisor = b.value().decimal()
    if divisor.negative or divisor.significant == 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    if parts.significant == 0:
        return True
    try:
        if not a.value().scale_at_least(b.value(), 0):
            return False
    except error:
        raise SchemaIssue.backing(error)
    var length = divisor.significant - divisor.trailing
    if length == 1 and divisor.digit(0) == 49:
        return True
    try:
        var lease: Optional[NumericScratchLease] = None
        var counts: Tuple[UInt, UInt]
        if factors:
            counts = factors.value()
        else:
            lease = scratch.checkout(length + 1)
            var workspace = lease.value().data()
            for index in range(length):
                workspace[index] = divisor.digit(index) - 48
            counts = _factor_counts(workspace, length)
        var twos, fives = counts
        var low = _factor_scale(a.value(), b.value(), twos, fives)
        if not lease:
            lease = scratch.checkout(length + 1)
        var data = lease.value().data()
        var digits = data[: lease.value().width]
        var remainder = data[lease.value().width :]
        for index in range(length):
            digits[index] = divisor.digit(index) - 48
        var count = UInt(0)
        while count < min(low, twos):
            length = _divide(digits, length, 2)
            count += 1
        count = 0
        while count < min(low, fives):
            length = _divide(digits, length, 5)
            count += 1
        if length == 1 and digits[0] == 1:
            return True
        var used = 0
        for index in range(parts.significant - parts.trailing):
            remainder[used] = parts.digit(index) - 48
            used = _trim(remainder, used + 1)
            while used >= length:
                var order = 1 if used > length else 0
                if used == length:
                    for position in range(length):
                        if remainder[position] != digits[position]:
                            order = (
                                -1 if remainder[position]
                                < digits[position] else 1
                            )
                            break
                if order < 0:
                    break
                var borrow = 0
                for offset in range(used):
                    var position = used - 1 - offset
                    var right = (
                        Int(digits[length - 1 - offset]) if offset
                        < length else 0
                    )
                    var value = Int(remainder[position]) - right - borrow
                    borrow = Int(value < 0)
                    remainder[position] = UInt8(
                        value + 10 if value < 0 else value
                    )
                used = _trim(remainder, used)
        return used == 0 or (used == 1 and remainder[0] == 0)
    except error:
        raise SchemaIssue.backing(error)


@fieldwise_init
struct _Minimum(Movable):
    var value: JsonExactNumber


@fieldwise_init
struct _Maximum(Movable):
    var value: JsonExactNumber


@fieldwise_init
struct _ExclusiveMinimum(Movable):
    var value: JsonExactNumber


@fieldwise_init
struct _ExclusiveMaximum(Movable):
    var value: JsonExactNumber


@fieldwise_init
struct _Multiple(Movable):
    var value: JsonExactNumber


@fieldwise_init
struct _PreparedMultiple(Movable):
    var value: JsonExactNumber
    var twos: UInt
    var fives: UInt


struct NumericConstraint(Movable):
    var _arm: Variant[
        NoneType,
        _Minimum,
        _Maximum,
        _ExclusiveMinimum,
        _ExclusiveMaximum,
        _Multiple,
        _PreparedMultiple,
    ]

    def __init__(
        out self,
        var arm: Variant[
            NoneType,
            _Minimum,
            _Maximum,
            _ExclusiveMinimum,
            _ExclusiveMaximum,
            _Multiple,
            _PreparedMultiple,
        ],
    ):
        self._arm = arm^

    @staticmethod
    def integer() -> Self:
        return Self(
            Variant[
                NoneType,
                _Minimum,
                _Maximum,
                _ExclusiveMinimum,
                _ExclusiveMaximum,
                _Multiple,
                _PreparedMultiple,
            ](NoneType())
        )

    @staticmethod
    def minimum(var value: JsonExactNumber) -> Self:
        return Self(
            Variant[
                NoneType,
                _Minimum,
                _Maximum,
                _ExclusiveMinimum,
                _ExclusiveMaximum,
                _Multiple,
                _PreparedMultiple,
            ](_Minimum(value^))
        )

    @staticmethod
    def maximum(var value: JsonExactNumber) -> Self:
        return Self(
            Variant[
                NoneType,
                _Minimum,
                _Maximum,
                _ExclusiveMinimum,
                _ExclusiveMaximum,
                _Multiple,
                _PreparedMultiple,
            ](_Maximum(value^))
        )

    @staticmethod
    def exclusive_minimum(var value: JsonExactNumber) -> Self:
        return Self(
            Variant[
                NoneType,
                _Minimum,
                _Maximum,
                _ExclusiveMinimum,
                _ExclusiveMaximum,
                _Multiple,
                _PreparedMultiple,
            ](_ExclusiveMinimum(value^))
        )

    @staticmethod
    def exclusive_maximum(var value: JsonExactNumber) -> Self:
        return Self(
            Variant[
                NoneType,
                _Minimum,
                _Maximum,
                _ExclusiveMinimum,
                _ExclusiveMaximum,
                _Multiple,
                _PreparedMultiple,
            ](_ExclusiveMaximum(value^))
        )

    @staticmethod
    def multiple_of(var value: JsonExactNumber) raises SchemaIssue -> Self:
        var parsed = ManagedNumber.parse(value.as_span())
        if (
            not parsed
            or parsed.value().decimal().negative
            or parsed.value().decimal().significant == 0
        ):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return Self(
            Variant[
                NoneType,
                _Minimum,
                _Maximum,
                _ExclusiveMinimum,
                _ExclusiveMaximum,
                _Multiple,
                _PreparedMultiple,
            ](_Multiple(value^))
        )

    def prepare(mut self, memory: PreparedMemory) raises SchemaIssue:
        if not self._arm.isa[_Multiple]():
            return
        try:
            var value = self._arm[_Multiple].value.try_clone()
            var parsed = ManagedNumber.parse(value.as_span())
            var parts = parsed.value().decimal()
            var length = parts.significant - parts.trailing
            var authority = OrdinaryNumericScratch(memory.try_clone())
            var lease = authority.checkout(length + 1)
            var data = lease.data()
            for index in range(length):
                data[index] = parts.digit(index) - 48
            var twos, fives = _factor_counts(data, length)
            _ = lease^
            self._arm = Variant[
                NoneType,
                _Minimum,
                _Maximum,
                _ExclusiveMinimum,
                _ExclusiveMaximum,
                _Multiple,
                _PreparedMultiple,
            ](_PreparedMultiple(value^, twos, fives))
        except error:
            raise SchemaIssue.backing(error)

    def check[
        S: NumericScratchSource
    ](self, value: JsonExactNumber, scratch: S) raises SchemaIssue:
        self.check_token(value.as_span(), scratch)

    def check_token[
        S: NumericScratchSource
    ](self, token: Span[mut=False, UInt8, _], scratch: S) raises SchemaIssue:
        var parsed = ManagedNumber.parse(token)
        if not parsed:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var valid: Bool
        var name: StaticString = "integer"
        if self._arm.isa[NoneType]():
            valid = parsed.value().is_integer()
        elif self._arm.isa[_Multiple]():
            name = "multipleOf"
            valid = multiple(
                token, self._arm[_Multiple].value.as_span(), scratch
            )
        elif self._arm.isa[_PreparedMultiple]():
            name = "multipleOf"
            ref divisor = self._arm[_PreparedMultiple]
            valid = multiple(
                token,
                divisor.value.as_span(),
                scratch,
                Optional((divisor.twos, divisor.fives)),
            )
        else:
            try:
                if self._arm.isa[_Minimum]():
                    name = "minimum"
                    valid = (
                        parsed.value().compare(
                            ManagedNumber.parse(
                                self._arm[_Minimum].value.as_span()
                            ).value()
                        )
                        >= 0
                    )
                elif self._arm.isa[_Maximum]():
                    name = "maximum"
                    valid = (
                        parsed.value().compare(
                            ManagedNumber.parse(
                                self._arm[_Maximum].value.as_span()
                            ).value()
                        )
                        <= 0
                    )
                elif self._arm.isa[_ExclusiveMinimum]():
                    name = "exclusiveMinimum"
                    valid = (
                        parsed.value().compare(
                            ManagedNumber.parse(
                                self._arm[_ExclusiveMinimum].value.as_span()
                            ).value()
                        )
                        > 0
                    )
                else:
                    name = "exclusiveMaximum"
                    valid = (
                        parsed.value().compare(
                            ManagedNumber.parse(
                                self._arm[_ExclusiveMaximum].value.as_span()
                            ).value()
                        )
                        < 0
                    )
            except error:
                raise SchemaIssue.backing(error)
        if not valid:
            var issue = SchemaIssue(SchemaIssueKind.constraint)
            issue.detail = IssueSegment.field(name)
            if self._arm.isa[NoneType]():
                issue.operand = IssueSegment.field("integer")
            else:
                var operand: IssueSegment
                try:
                    if self._arm.isa[_Minimum]():
                        operand = self._arm[_Minimum].value._text.segment()
                    elif self._arm.isa[_Maximum]():
                        operand = self._arm[_Maximum].value._text.segment()
                    elif self._arm.isa[_ExclusiveMinimum]():
                        operand = self._arm[
                            _ExclusiveMinimum
                        ].value._text.segment()
                    elif self._arm.isa[_ExclusiveMaximum]():
                        operand = self._arm[
                            _ExclusiveMaximum
                        ].value._text.segment()
                    elif self._arm.isa[_Multiple]():
                        operand = self._arm[_Multiple].value._text.segment()
                    else:
                        operand = self._arm[
                            _PreparedMultiple
                        ].value._text.segment()
                except error:
                    raise SchemaIssue.backing(error)
                issue.operand = operand^
            raise issue^
