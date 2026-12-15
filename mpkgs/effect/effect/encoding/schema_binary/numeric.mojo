"""Exact numeric wire choice and normalized managed-token comparison."""
from .types import BinaryError
from ...schema.json import JsonValue, ValueKind, _equal
from ...schema.issue import SchemaIssue, SchemaIssueKind
from ...memory.storage import PreparedMemory
from ..owned import EncodingBytes
from std.math import isfinite
from std.memory import bitcast
from std.collections.string import StringSpan


# IEEE 754 binary64 shortest decimal representation: at most 17 significant
# digits plus sign (1), decimal point (1), and signed 3-digit exponent (5) =
# 24 bytes; add 8 bytes of headroom for fixed-notation formatting across
# exponents [-5, 15] and raw stdlib Float64.write_to output before normalization.
comptime _IEEE754_F64_SHORTEST_MAX_BYTES: Int = 24
comptime _F64_FIXED_NOTATION_MARGIN: Int = 8
comptime NUMBER_TEXT_CAPACITY: Int = (
    _IEEE754_F64_SHORTEST_MAX_BYTES + _F64_FIXED_NOTATION_MARGIN
)


struct NumberText(Movable, Sized, Writer):
    var _bytes: Array[UInt8, NUMBER_TEXT_CAPACITY]
    var _used: Int
    var overflow: Bool

    def __init__(out self):
        self._bytes = Array[UInt8, NUMBER_TEXT_CAPACITY](fill=0)
        self._used = 0
        self.overflow = False

    def __len__(self) -> Int:
        return self._used

    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        if self.overflow:
            return
        if len(bytes) > NUMBER_TEXT_CAPACITY - self._used:
            self.overflow = True
            return
        for byte in bytes:
            self._bytes[self._used] = byte
            self._used += 1

    def write_string(mut self, text: StringSpan):
        self.write_bytes(text.as_bytes())

    def append(mut self, byte: UInt8):
        var one = Array[UInt8, 1](fill=byte)
        self.write_bytes(Span(one))

    def as_slice(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = Span(self._bytes)
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=self._used,
        )


def _exponent(text: Span[mut=False, UInt8, _]) -> Int:
    for index in range(len(text)):
        if text[index] == UInt8(69) or text[index] == UInt8(101):
            return index
    return -1


def format_number(number: Float64) -> NumberText:
    """Stock shortest digits with pinned zmij f64 display conventions.

    Format 1 uses fixed notation for decimal exponents -5 through 15 and
    unpadded signed exponents otherwise. No general-purpose String is built.
    """
    var original = NumberText()
    number.write_to(original)
    var text = original.as_slice()
    var exponent_at = _exponent(text)
    if exponent_at < 0:
        return original^
    var exponent = 0
    var cursor = exponent_at + 1
    var negative_exponent = text[cursor] == UInt8(45)
    if text[cursor] == UInt8(43) or negative_exponent:
        cursor += 1
    while cursor < len(text):
        exponent = exponent * 10 + Int(text[cursor]) - 48
        cursor += 1
    if negative_exponent:
        exponent = -exponent
    var formatted = NumberText()
    var start = Int(text[0] == UInt8(45))
    if start:
        formatted.append(UInt8(45))
    if exponent < -5 or exponent > 15:
        formatted.write_bytes(text[start:exponent_at])
        formatted.append(UInt8(101))
        formatted.append(UInt8(45 if exponent < 0 else 43))
        abs(exponent).write_to(formatted)
        return formatted^
    var digits = NumberText()
    for index in range(start, exponent_at):
        if text[index] != UInt8(46):
            digits.append(text[index])
    var decimal = exponent + 1
    if decimal <= 0:
        formatted.write_string("0.")
        for _ in range(-decimal):
            formatted.append(UInt8(48))
        formatted.write_bytes(digits.as_slice())
    else:
        for index in range(max(decimal, len(digits))):
            if index == decimal:
                formatted.append(UInt8(46))
            formatted.append(
                digits.as_slice()[index] if index < len(digits) else UInt8(48)
            )
        if decimal >= len(digits):
            formatted.write_string(".0")
    return formatted^


def _byte(
    text: Span[mut=False, UInt8, _], exponent: Int, inserted: Bool, index: Int
) -> UInt8:
    if index == exponent:
        return UInt8(101)
    if inserted and index == exponent + 1:
        return UInt8(43)
    return text[index - Int(inserted and index > exponent + 1)]


def normalized_equal(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    var a = _exponent(left)
    var b = _exponent(right)
    var ai = a >= 0 and left[a + 1] != UInt8(43) and left[a + 1] != UInt8(45)
    var bi = b >= 0 and right[b + 1] != UInt8(43) and right[b + 1] != UInt8(45)
    if len(left) + Int(ai) != len(right) + Int(bi):
        return False
    for index in range(len(left) + Int(ai)):
        if _byte(left, a, ai, index) != _byte(right, b, bi, index):
            return False
    return True


def signed_integer(text: Span[mut=False, UInt8, _]) -> Optional[Int64]:
    if len(text) == 0:
        return None
    var negative = text[0] == UInt8(45)
    if len(text) == Int(negative):
        return None
    var limit = UInt64(Int64.max) + UInt64(negative)
    var value = UInt64(0)
    for index in range(Int(negative), len(text)):
        var digit = Int(text[index]) - 48
        if digit < 0 or digit > 9 or value > (limit - UInt64(digit)) // 10:
            return None
        value = value * 10 + UInt64(digit)
    if negative:
        if value == UInt64(Int64.max) + 1:
            return Int64.min
        return -Int64(value)
    return Int64(value)


def unsigned_integer(text: Span[mut=False, UInt8, _]) -> Optional[UInt64]:
    if len(text) == 0:
        return None
    var value = UInt64(0)
    for byte in text:
        var digit = Int(byte) - 48
        if digit < 0 or digit > 9 or value > (UInt64.max - UInt64(digit)) // 10:
            return None
        value = value * 10 + UInt64(digit)
    return value


def number_parts(
    value: JsonValue,
    memory: PreparedMemory,
    managed: Bool = True,
    expected: Int = ValueKind.number,
) raises BinaryError -> Tuple[UInt8, UInt64]:
    var kind: Int
    try:
        kind = value.kind()
    except issue:
        raise BinaryError.schema(issue^)
    if kind != ValueKind.number:
        raise BinaryError.schema(
            SchemaIssue(SchemaIssueKind.type_mismatch, 0, expected, kind)
        )
    try:
        return UInt8(0), UInt64(value.as_i64())
    except:
        pass
    try:
        return UInt8(1), value.as_u64()
    except:
        pass
    var number: Float64
    try:
        number = value.as_f64()
    except:
        raise BinaryError.schema(SchemaIssue(SchemaIssueKind.non_finite))
    if not isfinite(number):
        raise BinaryError(BinaryError.invalid_number)
    var formatted = format_number(number)
    if formatted.overflow:
        raise BinaryError(BinaryError.invalid_number)
    var equal: Bool
    try:
        equal = normalized_equal(
            value.text(), formatted.as_slice()
        ) if managed else _equal(value.text(), formatted.as_slice())
    except issue:
        raise BinaryError.schema(issue^)
    if not equal:
        raise BinaryError(BinaryError.invalid_number)
    return UInt8(2), UInt64(bitcast[.uint64](SIMD[.float64, 1](number)))
