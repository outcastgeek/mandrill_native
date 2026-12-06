"""Borrowed JSON grammar and exact decimal comparison without exponent expansion."""
from ...memory.storage import MemoryError, _checked_add
from std.collections.string import StringSpan
from std.math import isfinite


def _digit(value: UInt8) -> Bool:
    return value >= 48 and value <= 57


def _order(left: UInt, right: UInt) -> Int:
    return -1 if left < right else (1 if left > right else 0)


@fieldwise_init
struct _Magnitude(ImplicitlyCopyable):
    var negative: Bool
    var magnitude: Optional[UInt]

    def compare(self, negative: Bool, offset: UInt) -> Int:
        if self.negative != negative:
            return -1 if self.negative else 1
        var result = 1
        if case .some(value) = self.magnitude:
            result = _order(value, offset)
        return -result if self.negative else result


@fieldwise_init
struct _Exponent[origin: ImmOrigin](ImplicitlyCopyable):
    var negative: Bool
    var digits: Span[mut=False, UInt8, Self.origin]


def _exponent[
    origin: ImmOrigin
](text: Span[mut=False, UInt8, origin]) -> _Exponent[origin]:
    var negative = len(text) > 0 and text[0] == 45
    var start = Int(len(text) > 0 and (text[0] == 45 or text[0] == 43))
    while start < len(text) and text[start] == 48:
        start += 1
    return _Exponent(negative and start < len(text), text[start:])


def _exponent_difference(left: _Exponent[_], right: _Exponent[_]) -> _Magnitude:
    var a = left.digits
    var b = right.digits
    var negative = left.negative
    var subtract = left.negative == right.negative
    if subtract:
        var order = _order(UInt(len(a)), UInt(len(b)))
        if order == 0:
            for index in range(len(a)):
                if a[index] != b[index]:
                    order = -1 if a[index] < b[index] else 1
                    break
        if order == 0:
            return _Magnitude(False, UInt(0))
        if order < 0:
            # Both spans remain borrowed from their independent input owners.
            return _difference_digits(b, a, not negative, True)
    return _difference_digits(a, b, negative, subtract)


def _difference_digits(
    a: Span[mut=False, UInt8, _],
    b: Span[mut=False, UInt8, _],
    negative: Bool,
    subtract: Bool,
) -> _Magnitude:
    var carry = 0
    var factor: Optional[UInt] = UInt(1)
    var value: Optional[UInt] = UInt(0)
    var index = 0
    while index < max(len(a), len(b)) or carry != 0:
        var l = Int(a[len(a) - 1 - index] - 48) if index < len(a) else 0
        var r = Int(b[len(b) - 1 - index] - 48) if index < len(b) else 0
        var digit = l - r - carry if subtract else l + r + carry
        if subtract:
            carry = Int(digit < 0)
            if digit < 0:
                digit += 10
        else:
            carry = digit // 10
            digit %= 10
        if digit != 0:
            if value and factor and factor.value() <= UInt.max // UInt(digit):
                var term = factor.value() * UInt(digit)
                if term <= UInt.max - value.value():
                    value = value.value() + term
                else:
                    value = None
            else:
                value = None
        if factor:
            factor = (
                factor.value() * 10 if factor.value()
                <= UInt.max // 10 else None
            )
        index += 1
    return _Magnitude(negative and value != Optional(UInt(0)), value)


@fieldwise_init
struct DecimalParts[origin: ImmOrigin](ImplicitlyCopyable):
    var negative: Bool
    var integer: Int
    var leading: Int
    var significant: Int
    var trailing: Int
    var fraction: Int
    var coefficient: Span[mut=False, UInt8, Self.origin]
    var exponent: _Exponent[Self.origin]

    def digit(self, position: Int) -> UInt8:
        if position >= self.significant:
            return UInt8(48)
        var index = self.leading + position
        if self.fraction > 0 and index >= self.integer:
            index += 1
        return self.coefficient[index]


struct ManagedNumber[origin: ImmOrigin](ImplicitlyCopyable):
    var token: Span[mut=False, UInt8, Self.origin]
    var exponent: Optional[Int]

    def __init__(
        out self,
        *,
        token: Span[mut=False, UInt8, Self.origin],
        exponent: Optional[Int],
    ):
        self.token = token
        self.exponent = exponent

    @staticmethod
    def parse(token: Span[mut=False, UInt8, Self.origin]) -> Optional[Self]:
        var index = Int(len(token) > 0 and token[0] == 45)
        if index == len(token):
            return None
        if token[index] == 48:
            index += 1
            if index < len(token) and _digit(token[index]):
                return None
        elif token[index] >= 49 and token[index] <= 57:
            while index < len(token) and _digit(token[index]):
                index += 1
        else:
            return None
        if index < len(token) and token[index] == 46:
            index += 1
            var first = index
            while index < len(token) and _digit(token[index]):
                index += 1
            if first == index:
                return None
        var exponent: Optional[Int] = None
        if index < len(token) and (token[index] == 101 or token[index] == 69):
            exponent = index
            index += 1
            if index < len(token) and (
                token[index] == 43 or token[index] == 45
            ):
                index += 1
            var first = index
            while index < len(token) and _digit(token[index]):
                index += 1
            if first == index:
                return None
        if index != len(token):
            return None
        return Self(token=token, exponent=exponent)

    def digits(self) -> Int:
        var count = 0
        for byte in self.token:
            count += Int(_digit(byte))
        return count

    def pieces(
        self,
    ) -> Tuple[
        Span[mut=False, UInt8, Self.origin],
        StaticString,
        StaticString,
        Span[mut=False, UInt8, Self.origin],
    ]:
        if case .some(index) = self.exponent:
            var suffix = self.token[index + 1 :]
            return (
                self.token[:index],
                "e",
                ("" if suffix[0] == 43 or suffix[0] == 45 else "+"),
                suffix,
            )
        return self.token, "", "", self.token[len(self.token) :]

    def as_u64(self) -> Optional[UInt64]:
        var value = UInt64(0)
        for byte in self.token:
            if not _digit(byte):
                return None
            var digit = UInt64(byte - 48)
            if value > (UInt64.max - digit) // 10:
                return None
            value = value * 10 + digit
        return value

    def as_i64(self) -> Optional[Int64]:
        var negative = self.token[0] == 45
        var limit = UInt64(Int64.max) + UInt64(negative)
        var value = UInt64(0)
        for index in range(Int(negative), len(self.token)):
            var byte = self.token[index]
            if not _digit(byte):
                return None
            var digit = UInt64(byte - 48)
            if value > (limit - digit) // 10:
                return None
            value = value * 10 + digit
        if negative:
            if value == UInt64(Int64.max) + 1:
                return Int64.min
            return -Int64(value)
        return Int64(value)

    def as_f64(self) -> Optional[Float64]:
        var value: Float64
        try:
            value = Float64(StringSpan(unsafe_from_utf8=self.token))
        except:
            return None
        return value if isfinite(value) else None

    def normalized_length(self) raises MemoryError -> Int:
        if case .some(index) = self.exponent:
            var suffix = self.token[index + 1 :]
            return _checked_add(
                len(self.token), Int(suffix[0] != 43 and suffix[0] != 45)
            )
        return len(self.token)

    def normalized_byte(self, position: Int) -> UInt8:
        if case .some(index) = self.exponent:
            if position == index:
                return UInt8(101)
            if position > index:
                var suffix = self.token[index + 1 :]
                if suffix[0] != 43 and suffix[0] != 45:
                    if position == index + 1:
                        return UInt8(43)
                    return self.token[position - 1]
        return self.token[position]

    def is_normalized(self) -> Bool:
        if case .some(index) = self.exponent:
            var suffix = self.token[index + 1 :]
            return self.token[index] == 101 and (
                suffix[0] == 43 or suffix[0] == 45
            )
        return True

    def decimal(self) -> DecimalParts[Self.origin]:
        var end = self.exponent.or_else(len(self.token))
        var start = Int(self.token[0] == 45)
        var coefficient = self.token[start:end]
        var integer = len(coefficient)
        var leading = 0
        var total = 0
        var nonzero = False
        for index in range(len(coefficient)):
            var byte = coefficient[index]
            if byte == 46:
                integer = index
            else:
                total += 1
                if not nonzero and byte == 48:
                    leading += 1
                else:
                    nonzero = True
        var trailing = 0
        if nonzero:
            var index = len(coefficient)
            while index > 0:
                index -= 1
                if coefficient[index] == 46:
                    continue
                if coefficient[index] != 48:
                    break
                trailing += 1
        var exponent = self.token[end:end]
        if self.exponent:
            exponent = self.token[end + 1 :]
        return DecimalParts(
            start != 0 and nonzero,
            integer,
            leading,
            total - leading,
            trailing,
            total - integer,
            coefficient,
            _exponent(exponent),
        )

    def compare(self, other: ManagedNumber[_]) raises MemoryError -> Int:
        var a = self.decimal()
        var b = other.decimal()
        if a.significant == 0 or b.significant == 0:
            if a.significant == b.significant:
                return 0
            if a.significant == 0:
                return 1 if b.negative else -1
            return -1 if a.negative else 1
        if a.negative != b.negative:
            return -1 if a.negative else 1
        var left = UInt(b.integer) + UInt(a.leading)
        var right = UInt(a.integer) + UInt(b.leading)
        var order = _exponent_difference(a.exponent, b.exponent).compare(
            left < right, left - right if left >= right else right - left
        )
        if order == 0:
            for index in range(max(a.significant, b.significant)):
                var l = a.digit(index)
                var r = b.digit(index)
                if l != r:
                    order = -1 if l < r else 1
                    break
        return -order if a.negative else order

    def scale_at_least(
        self, other: ManagedNumber[_], minimum: UInt
    ) raises MemoryError -> Bool:
        var a = self.decimal()
        var b = other.decimal()
        var left = UInt(a.fraction) + UInt(b.trailing)
        if minimum > UInt.max - left:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        left += minimum
        var right = UInt(a.trailing) + UInt(b.fraction)
        return (
            _exponent_difference(a.exponent, b.exponent).compare(
                left < right, left - right if left >= right else right - left
            )
            >= 0
        )

    def is_integer(self) -> Bool:
        var a = self.decimal()
        if a.significant == 0:
            return True
        var left = UInt(a.fraction)
        var right = UInt(a.trailing)
        return (
            _Magnitude(
                a.exponent.negative, _small_exponent(a.exponent)
            ).compare(
                left < right, left - right if left >= right else right - left
            )
            >= 0
        )


def _small_exponent(value: _Exponent[_]) -> Optional[UInt]:
    var result = UInt(0)
    for byte in value.digits:
        var digit = UInt(byte - 48)
        if result > (UInt.max - digit) // 10:
            return None
        result = result * 10 + digit
    return result
