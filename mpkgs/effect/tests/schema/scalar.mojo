from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
)
from effect.schema.scalar import (
    json_null,
    json_bool,
    json_i64,
    json_u64,
    json_f64,
    json_string,
    json_decimal,
)
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.context import (
    ParseLimits,
    ParsePolicy,
    ParseContext,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.issue import SchemaIssueKind
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import PreparedMemory, Region, RegionKey
from std.sys import size_of
from std.testing import assert_equal


struct Docs:
    pass


struct Bytes:
    pass


def main() raises:
    var controls = PreparedMemory(32, 512)
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 3, 256),
        PreparedMemory(9, 4096),
        controls,
        PreparedJsonParserCapacity(32, 1024, 8),
    )
    var buffers = PreparedBytePool(
        Region[Bytes](RegionKey[Bytes](), 4, size_of[ByteBuffer]()),
        PreparedMemory(4, 256),
        controls,
        256,
    )
    var writer = PreparedJsonWriterPool(buffers, PreparedMemory(1, 1024), 8)
    parser = parser^.with_writers(writer.try_clone())
    var policy = ParsePolicy(
        ParseLimits(1024, 8, 128, 8, 4),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var context = ParseContext(policy, buffers)
    var signed = json_i64(parser, writer)
    var i64 = signed.encode(Int64.min, context)
    assert_equal(signed.decode(i64, context), Int64.min)
    _ = i64^
    var unsigned = json_u64(parser, writer)
    var u64 = unsigned.encode(UInt64.max, context)
    assert_equal(unsigned.decode(u64, context), UInt64.max)
    _ = u64^
    var boolean = json_bool(parser, writer)
    var yes = boolean.encode(True, context)
    assert_equal(boolean.decode(yes, context), True)
    var mismatch = 0
    try:
        _ = signed.decode(yes, context)
    except issue:
        mismatch = issue.kind
    assert_equal(mismatch, SchemaIssueKind.type_mismatch)
    _ = yes^
    var unit = json_null(parser, writer)
    var null = unit.encode(None, context)
    _ = unit.decode(null, context)
    _ = null^
    var floating = json_f64(parser, writer)
    var number = floating.encode(Float64(6.25), context)
    assert_equal(floating.decode(number, context), Float64(6.25))
    _ = number^
    var invalid = 0
    try:
        floating.validate(Float64(1.0) / Float64(0.0), context)
    except issue:
        invalid = issue.kind
    assert_equal(invalid, SchemaIssueKind.non_finite)
    var text = String('"retained"')
    var value = parser.parse(text.as_bytes(), context)
    var strings = json_string(parser, writer)
    var string = strings.decode(value, context)
    var retained = strings.encode(string, context)
    _ = value^
    _ = string^
    assert_equal(len(retained.text()), 8)
    _ = retained^
    var exact = String('"-0001.25000"')
    var decimal_input = parser.parse(exact.as_bytes(), context)
    var decimals = json_decimal(parser, writer)
    var decimal = decimals.decode(decimal_input, context)
    var decimal_output = decimals.encode(decimal, context)
    var canonical = String("-1.25")
    assert_equal(len(decimal_output.text()), canonical.byte_length())
    for index in range(canonical.byte_length()):
        assert_equal(decimal_output.text()[index], canonical.as_bytes()[index])
    print(
        "scalar codecs: owned typed round trips, genuine validator/writer,"
        " finite-f64 rejection, retained string and canonical Decimal PASS"
    )
