from effect.encoding.ndjson_encode import (
    encode_ndjson,
    encode_prepared_ndjson_into,
    PreparedNdjsonEncodeError,
)
from effect.encoding.ndjson import (
    NdjsonPolicy,
    NdjsonError,
    NewlinePolicy,
    BlankLinePolicy,
    FinalLinePolicy,
)
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
)
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from std.sys import size_of
from std.testing import assert_equal


struct Docs:
    pass


struct Bytes:
    pass


def main() raises:
    var controls = PreparedMemory(8, 512)
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 1, 256),
        PreparedMemory(3, 4096),
        controls,
        PreparedJsonParserCapacity(32, 1024, 8),
    )
    var pool = PreparedBytePool(
        Region[Bytes](RegionKey[Bytes](), 3, size_of[ByteBuffer]()),
        PreparedMemory(3, 64),
        controls,
        64,
    )
    var writer = PreparedJsonWriterPool(pool, PreparedMemory(8, 1024), 8)
    parser = parser^.with_writers(writer.try_clone())
    var parse_policy = ParsePolicy(
        ParseLimits(1024, 8, 32, 8, 3),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var context = ParseContext(parse_policy, pool)
    var source = String('{"n":1E10}')
    var value = parser.parse(source.as_bytes(), context)
    var output = pool.checkout()
    output.append(UInt8(35))
    var policy = NdjsonPolicy(
        11,
        NewlinePolicy.accept_crlf(),
        BlankLinePolicy.reject(),
        FinalLinePolicy.require_newline(),
    )
    encode_prepared_ndjson_into(value, output, writer, policy, context)
    var expected = String('#{"n":1e+10}\n')
    assert_equal(len(output), expected.byte_length())
    for index in range(len(output)):
        assert_equal(output.as_span()[index], expected.as_bytes()[index])
    var before = len(output)
    var small = policy
    small.maximum_line = 2
    var error_kind = 0
    var framing_code = 0
    try:
        encode_prepared_ndjson_into(value, output, writer, small, context)
    except error:
        error_kind = error.kind
        framing_code = error.framing.value().code
    assert_equal(error_kind, PreparedNdjsonEncodeError.Framing)
    assert_equal(framing_code, NdjsonError.line_too_long)
    assert_equal(len(output), before)
    while len(output) < output.capacity() - 2:
        output.append(UInt8(120))
    before = len(output)
    var requested = 0
    try:
        encode_prepared_ndjson_into(value, output, writer, policy, context)
    except error:
        error_kind = error.kind
        requested = error.memory.value().requested
    assert_equal(error_kind, PreparedNdjsonEncodeError.Memory)
    assert_equal(requested, before + 12)
    assert_equal(len(output), before)
    # A held output and record consume the pool; refusal precedes mutation.
    var held_a = pool.checkout()
    var held_b = pool.checkout()
    try:
        encode_prepared_ndjson_into(value, output, writer, policy, context)
    except error:
        error_kind = error.kind
        assert_equal(error.memory.value().code, MemoryError.NoSlot)
    assert_equal(error_kind, PreparedNdjsonEncodeError.Memory)
    assert_equal(len(output), before)
    _ = held_a^
    _ = held_b^
    var growing = encode_ndjson(
        value, policy, PreparedMemory(8, 256), writer, context
    )
    var ordinary_expected = String('{"n":1e+10}\n')
    assert_equal(len(growing), ordinary_expected.byte_length())
    for index in range(len(growing)):
        assert_equal(
            growing.as_slice()[index], ordinary_expected.as_bytes()[index]
        )
    var ordinary_memory = PreparedMemory(8, 2048)
    var ordinary_direct = encode_ndjson(value, policy, ordinary_memory)
    assert_equal(len(ordinary_direct), ordinary_expected.byte_length())
    for index in range(len(ordinary_direct)):
        assert_equal(
            ordinary_direct.as_slice()[index],
            ordinary_expected.as_bytes()[index],
        )
    _ = value^
    var string_source = String('"abcdef"')
    var string_context = context.fresh()
    var string_value = parser.parse(string_source.as_bytes(), string_context)
    var tiny = NdjsonPolicy(
        2,
        NewlinePolicy.lf(),
        BlankLinePolicy.reject(),
        FinalLinePolicy.require_newline(),
    )
    try:
        _ = encode_ndjson(string_value, tiny, ordinary_memory)
    except error:
        assert_equal(error.framing.value().code, NdjsonError.line_too_long)
        assert_equal(error.framing.value().observed, 7)
    _ = string_value^
    var deep_source = String("[[[[[[1]]]]]]")
    var deep_context = context.fresh()
    var deep_value = parser.parse(deep_source.as_bytes(), deep_context)
    var deep_policy = policy
    deep_policy.maximum_line = 32
    var deep_output = encode_ndjson(deep_value, deep_policy, ordinary_memory)
    assert_equal(len(deep_output), deep_source.byte_length() + 1)
    print(
        "NDJSON encoding: canonical JSON plus LF, line budget, transactional"
        " destination refusal and actual writer exhaustion PASS"
    )
