"""Exact ordinary decimal syntax with immutable selected-resource ownership."""
from .issue import SchemaIssue, SchemaIssueKind
from ..encoding.bytes import PreparedBytePool
from ..encoding.owned import EncodingBytes
from .numbers.text import NumericText
from ..memory.storage import PreparedMemory, MemoryError
from std.utils import Variant
from std.collections.string import StringSpan
from std.hash import Hashable, Hasher


struct DecimalError(Equatable, ImplicitlyCopyable, Movable, Writable):
    """The sole logical construction failure of ordinary decimal notation."""

    comptime InvalidSyntax = Self()

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write("InvalidSyntax")


@fieldwise_init
struct Decimal(Equatable, Hashable, Movable):
    var _canonical: NumericText

    @staticmethod
    def parse(
        text: Span[mut=False, UInt8, _],
        output: PreparedBytePool,
        controls: PreparedMemory,
    ) raises Variant[DecimalError, MemoryError] -> Self:
        """Retain logical syntax and actual selected-resource refusal separately.
        """
        try:
            return parse_decimal(text, output, controls)
        except issue:
            if case .some(error) = issue.memory:
                raise Variant[DecimalError, MemoryError](error.copy())
            raise Variant[DecimalError, MemoryError](DecimalError.InvalidSyntax)

    @staticmethod
    def parse(
        text: Span[mut=False, UInt8, _], memory: PreparedMemory
    ) raises Variant[DecimalError, MemoryError] -> Self:
        var negative: Bool
        var integer: Int
        var point: Int
        var end: Int
        var fraction: Bool
        try:
            negative, integer, point, end, fraction = _decimal_parts(text)
        except:
            raise Variant[DecimalError, MemoryError](DecimalError.InvalidSyntax)
        try:
            var owner = memory.reserve[EncodingBytes]()
            var bytes = EncodingBytes(memory)
            if negative:
                bytes.append(UInt8(45))
            bytes.extend(text[integer:point])
            if fraction:
                bytes.append(UInt8(46))
                bytes.extend(text[point + 1 : end])
            return Self(NumericText(owner^.initialize(bytes^).share()))
        except error:
            raise Variant[DecimalError, MemoryError](error^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._canonical.try_clone())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self._canonical.as_span()
        # SAFETY: this value owns the immutable retained canonical payload.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr()),
            ),
            length=len(bytes),
        )

    def equals(self, other: Self) -> Bool:
        var left = self.as_span()
        var right = other.as_span()
        if len(left) != len(right):
            return False
        for index in range(len(left)):
            if left[index] != right[index]:
                return False
        return True

    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)

    def __hash__(self, mut hasher: Some[Hasher]):
        hasher.update(self.as_span())

    def as_str(self) -> StringSpan[origin_of(self)]:
        return StringSpan(unsafe_from_utf8=self.as_span())


def parse_decimal(
    text: Span[mut=False, UInt8, _],
    output: PreparedBytePool,
    controls: PreparedMemory,
) raises SchemaIssue -> Decimal:
    var negative, integer, point, end, fraction = _decimal_parts(text)
    try:
        var bytes = output.checkout()
        if negative:
            bytes.append(UInt8(45))
        bytes.extend(text[integer:point])
        if fraction:
            bytes.append(UInt8(46))
            bytes.extend(text[point + 1 : end])
        return Decimal(NumericText(bytes^.share(controls)))
    except error:
        raise SchemaIssue.backing(error)


def _decimal_parts(
    text: Span[mut=False, UInt8, _]
) raises SchemaIssue -> Tuple[Bool, Int, Int, Int, Bool]:
    var negative = len(text) > 0 and text[0] == UInt8(45)
    var start = Int(negative)
    var point = len(text)
    if start == len(text):
        raise SchemaIssue(SchemaIssueKind.invalid_decimal)
    for index in range(start, len(text)):
        if text[index] == UInt8(46):
            if point != len(text):
                raise SchemaIssue(SchemaIssueKind.invalid_decimal, index)
            point = index
        elif text[index] < UInt8(48) or text[index] > UInt8(57):
            raise SchemaIssue(SchemaIssueKind.invalid_decimal, index)
    if point == start or point + 1 == len(text):
        raise SchemaIssue(SchemaIssueKind.invalid_decimal, point)
    var integer = start
    while integer + 1 < point and text[integer] == UInt8(48):
        integer += 1
    var end = len(text)
    if point != len(text):
        while end > point + 1 and text[end - 1] == UInt8(48):
            end -= 1
    var fraction = point != len(text) and end > point + 1
    var nonzero = fraction or point - integer != 1 or text[integer] != UInt8(48)
    return negative and nonzero, integer, point, end, fraction
