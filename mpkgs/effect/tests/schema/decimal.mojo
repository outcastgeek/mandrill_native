from effect.schema.decimal import Decimal, DecimalError, parse_decimal
from effect.schema.scalar import json_decimal
from effect.schema.json import JsonParser, ValueKind
from effect.schema.owned_writer import JsonWriter, JsonWriterPolicy
from effect.schema.issue import SchemaIssueKind
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import PreparedMemory, Region, RegionKey
from std.sys import size_of
from std.testing import assert_equal, assert_true
from std.hash import hash


struct Cells:
    pass


def ordinary_codec() raises:
    # Construction and both directions require no prepared auxiliary pool.
    var memory = PreparedMemory(256, 65536)
    var codec = json_decimal(memory)
    var parser = JsonParser(memory)
    var encoded = parser.parse_unconfigured('"-0001.2300"'.as_bytes())
    var value = codec.decode_unconfigured(encoded)
    assert_true(value.as_str() == "-1.23")
    codec.validate_unconfigured(value)
    var output = codec.encode_unconfigured(value)
    var repeated = codec.decode_unconfigured(output)
    assert_true(value.equals(repeated))
    var clone = codec.try_clone()
    clone.validate_unconfigured(value)
    var writer = JsonWriter.new(JsonWriterPolicy(4096, 16), memory)
    codec.write_into(value, writer)
    var bytes = writer^.finish()
    assert_equal(len(bytes), 7)
    var invalid = parser.parse_unconfigured('"1e2"'.as_bytes())
    var invalid_kind = 0
    var invalid_code = False
    try:
        _ = codec.decode_unconfigured(invalid)
    except issue:
        invalid_kind = issue.kind
        if issue.detail:
            invalid_code = issue.detail.value().text() == "decimal_syntax"
    assert_equal(invalid_kind, SchemaIssueKind.invalid_value)
    assert_true(invalid_code)
    var numeric = parser.parse_unconfigured("12".as_bytes())
    var actual = -1
    try:
        _ = codec.decode_unconfigured(numeric)
    except issue:
        actual = issue.actual
    assert_equal(actual, ValueKind.integer)


def main() raises:
    ordinary_codec()
    var backing = PreparedMemory(2, 256)
    var controls = PreparedMemory(16, 512)
    var slots = Region[Cells](RegionKey[Cells](), 2, size_of[ByteBuffer]())
    var output = PreparedBytePool(slots^, backing, controls, 128)
    var token = String("-000123.45000")
    var value = parse_decimal(token.as_bytes(), output, controls)
    var canonical = String("-123.45")
    assert_equal(len(value.as_span()), canonical.byte_length())
    for index in range(canonical.byte_length()):
        assert_equal(value.as_span()[index], canonical.as_bytes()[index])
    var held = value.try_clone()
    _ = value^
    var zero = String("-000.000")
    var normalized = parse_decimal(zero.as_bytes(), output, controls)
    assert_equal(len(normalized.as_span()), 1)
    assert_equal(normalized.as_span()[0], UInt8(48))
    _ = normalized^
    var ordinary = Decimal.parse("000.12500".as_bytes(), output, controls)
    assert_true(ordinary.as_str() == "0.125")
    var typed_syntax = False
    try:
        _ = Decimal.parse("1e2".as_bytes(), output, controls)
    except error:
        typed_syntax = error.isa[DecimalError]()
    assert_true(typed_syntax)
    _ = ordinary^
    var growing = Decimal.parse("-000.000".as_bytes(), controls)
    assert_true(growing.as_str() == "0")
    var same_zero = Decimal.parse("0".as_bytes(), controls)
    assert_true(growing == same_zero)
    assert_equal(hash(growing), hash(same_zero))
    _ = same_zero^
    _ = growing^
    var invalids: Array[String, 6] = ["", "+1", ".1", "1.", "1e2", "nan"]
    for invalid in invalids:
        var text = String(invalid)
        var code = 0
        try:
            _ = parse_decimal(text.as_bytes(), output, controls)
        except issue:
            code = issue.kind
        assert_equal(code, SchemaIssueKind.invalid_decimal)
    output.close()
    _ = output^
    assert_equal(held.as_span()[0], UInt8(45))
    _ = held^
    assert_equal(backing.usage().active, 0)
    print(
        "Decimal: exact canonicalization, arbitrary prepared precision, invalid"
        " syntax and retained ownership PASS"
    )
