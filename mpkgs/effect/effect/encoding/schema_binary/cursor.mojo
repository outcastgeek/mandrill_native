"""Bounds-checked prepared binary header IO shared with schema traversal."""
from .types import (
    BinaryIdentity,
    BinaryLimits,
    BinaryError,
    SCHEMA_BINARY_FORMAT_VERSION,
)
from ..bytes import PreparedBytes
from ...memory.storage import MemoryError
from std.collections.string import StringSpan


@fieldwise_init
struct Cursor[origin: ImmOrigin](Movable):
    var input: Span[mut=False, UInt8, Self.origin]
    var offset: Int

    def raw(
        mut self, count: Int
    ) raises BinaryError -> Span[mut=False, UInt8, Self.origin]:
        if count < 0 or count > Int.max - self.offset:
            raise BinaryError(BinaryError.length_overflow)
        if count > len(self.input) - self.offset:
            raise BinaryError(BinaryError.truncated, self.offset, count)
        var start = self.offset
        self.offset += count
        return self.input[start : self.offset]

    def byte(mut self) raises BinaryError -> UInt8:
        return self.raw(1)[0]

    def u64(mut self) raises BinaryError -> UInt64:
        var value = UInt64(0)
        for byte in self.raw(8):
            value = (value << 8) | UInt64(byte)
        return value

    def length(mut self) raises BinaryError -> Int:
        var value = self.u64()
        if value > UInt64(Int.max):
            raise BinaryError(BinaryError.length_overflow)
        return Int(value)

    def text(
        mut self,
    ) raises BinaryError -> Span[mut=False, UInt8, Self.origin]:
        var size = self.length()
        var bytes = self.raw(size)
        try:
            _ = StringSpan(from_utf8=bytes)
        except:
            raise BinaryError(BinaryError.invalid_utf8)
        return bytes


def write_u64(value: UInt64, mut output: PreparedBytes) raises BinaryError:
    var bytes = Array[UInt8, 8](fill=0)
    var remaining = value
    for index in range(8):
        bytes[7 - index] = UInt8(remaining & 255)
        remaining >>= 8
    try:
        output.extend(Span(bytes))
    except error:
        raise BinaryError.backing(error)


def encode_header(
    identity: BinaryIdentity, mut output: PreparedBytes, limits: BinaryLimits
) raises BinaryError:
    var name = identity.name()
    if len(name) > Int.max - 17:
        raise BinaryError(BinaryError.length_overflow)
    var needed = 17 + len(name)
    if needed > limits.bytes:
        raise BinaryError(BinaryError.limit_exceeded, 0, needed)
    if needed > output.capacity() - len(output):
        raise BinaryError.backing(
            MemoryError(
                MemoryError.ValueTooLarge,
                needed,
                output.capacity() - len(output),
            )
        )
    try:
        output.append(UInt8(SCHEMA_BINARY_FORMAT_VERSION))
    except error:
        raise BinaryError.backing(error)
    write_u64(identity.version(), output)
    write_u64(UInt64(len(name)), output)
    try:
        output.extend(name)
    except error:
        raise BinaryError.backing(error)


def decode_header[
    origin: ImmOrigin
](
    input: Span[mut=False, UInt8, origin],
    identity: BinaryIdentity,
    limits: BinaryLimits,
) raises BinaryError -> Int:
    if len(input) > limits.bytes:
        raise BinaryError(BinaryError.limit_exceeded, 0, len(input))
    var cursor = Cursor[origin](input, 0)
    var format = cursor.byte()
    if format != UInt8(SCHEMA_BINARY_FORMAT_VERSION):
        raise BinaryError(
            BinaryError.unsupported_format,
            0,
            0,
            UInt64(SCHEMA_BINARY_FORMAT_VERSION),
            UInt64(format),
        )
    var version = cursor.u64()
    if version != identity.version():
        raise BinaryError(
            BinaryError.schema_version_mismatch,
            1,
            0,
            identity.version(),
            version,
        )
    var name = cursor.text()
    var expected = identity.name()
    if len(name) != len(expected):
        raise BinaryError(BinaryError.schema_name_mismatch)
    for index in range(len(name)):
        if name[index] != expected[index]:
            raise BinaryError(BinaryError.schema_name_mismatch)
    return cursor.offset
