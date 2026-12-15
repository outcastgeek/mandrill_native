"""Collection ownership, heterogeneous roles, bounded placement and exact paths."""
from std.testing import assert_equal, assert_true
from std.sys import size_of
from effect.schema.collections.array import json_array, json_prepared_array
from effect.schema.collections.tuple import json_tuple2, json_prepared_tuple2
from effect.schema.collections.nullable import json_prepared_nullable
from effect.schema.json import (
    JsonValue,
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
)
from effect.schema.scalar import json_i64, json_bool
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.context import (
    ParseLimits,
    ParsePolicy,
    ParseContext,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArrayCapacity,
)
from effect.schema.issue import SchemaIssueKind
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryPlan
from effect.memory.buffer import PreparedValues


struct Docs:
    pass


struct Text:
    pass


struct Arrays:
    pass


struct PrefixArrays:
    pass


struct RestArrays:
    pass


struct TinyText:
    pass


struct CheckedRows:
    pass


def main() raises:
    prefix_and_nullable()
    var controls = PreparedMemory(256, 32768)
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 16, 256),
        PreparedMemory(48, 8192),
        controls,
        PreparedJsonParserCapacity(64, 2048, 16),
    )
    var buffers = PreparedBytePool(
        Region[Text](RegionKey[Text](), 32, size_of[ByteBuffer]()),
        PreparedMemory(32, 2048),
        controls,
        2048,
    )
    var writers = PreparedJsonWriterPool(buffers, PreparedMemory(4, 2048), 16)
    parser = parser^.with_writers(writers.try_clone())
    var policy = ParsePolicy(
        ParseLimits(4096, 16, 256, 16, 8),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var context = ParseContext(policy, buffers)
    var ordinary = json_array(
        json_i64(parser, writers), parser, controls, policy, 4
    )
    var input = parser.parse(String("[1,2,3]").as_bytes(), context)
    var values = ordinary.decode(input, context)
    assert_equal(len(values), 3)
    assert_equal(values.as_span()[1], Int64(2))
    ordinary.validate(values, context)
    var encoded = ordinary.encode(values, context)
    assert_equal(encoded.count(), 3)
    var output = buffers.checkout()
    ordinary.write(values, output, context)
    assert_equal(len(output), 7)
    var tiny_buffers = PreparedBytePool(
        Region[TinyText](RegionKey[TinyText](), 2, size_of[ByteBuffer]()),
        PreparedMemory(2, 32),
        controls,
        3,
    )
    var bounded_output = tiny_buffers.checkout()
    bounded_output.append(UInt8(88))
    var rolled_back = False
    try:
        ordinary.write(values, bounded_output, context)
    except issue:
        assert_equal(issue.kind, SchemaIssueKind.memory_refused)
        rolled_back = True
    assert_true(rolled_back)
    assert_equal(len(bounded_output), 1)
    assert_equal(bounded_output.as_span()[0], UInt8(88))
    var pool = PreparedJsonArrayPool[Int64].prepare(
        Region[Arrays](
            RegionKey[Arrays](), 4, size_of[PreparedValues[Int64]]()
        ),
        PreparedMemory(4, 256),
        PreparedJsonArrayCapacity(4, 4),
        controls,
    )
    var managed = json_prepared_array(
        json_i64(parser, writers), pool^, parser, controls, policy, 4
    )
    var fixed = managed.decode(input, context)
    assert_equal(len(fixed), 3)
    var managed_json = managed.encode(fixed, context)
    assert_equal(managed_json.count(), 3)
    var pair = json_tuple2(
        json_i64(parser, writers),
        json_bool(parser, writers),
        parser,
        controls,
        policy,
    )
    var pair_json = parser.parse(String("[7,true]").as_bytes(), context)
    var decoded = pair.decode(pair_json, context)
    assert_equal(decoded[0], Int64(7))
    assert_true(decoded[1])
    pair.validate(decoded, context)
    var prepared_pair = json_prepared_tuple2(
        json_i64(parser, writers),
        json_bool(parser, writers),
        parser,
        policy,
        controls,
    )
    var managed_pair = prepared_pair.decode_unconfigured(pair_json)
    prepared_pair.validate_unconfigured(managed_pair)
    var managed_pair_json = prepared_pair.encode_unconfigured(managed_pair)
    assert_equal(managed_pair_json.count(), 2)
    var raw_pair_context: Optional[ParseContext] = None
    var raw_pair = pair.decode_callback_ref(pair_json, raw_pair_context)
    assert_equal(raw_pair[0], Int64(7))
    from effect.schema.codec_parts.boxed import BoxedPureCodec

    var boxed_array = json_array(
        BoxedPureCodec[Int64, JsonValue].from_codec(
            json_i64(parser, writers), controls
        ),
        controls,
        policy,
    )
    var boxed_values = boxed_array.decode_unconfigured(input)
    var boxed_context: Optional[ParseContext] = None
    boxed_array.validate_in_ref(boxed_values, boxed_context)
    var boxed_writer = JsonWriter.prepared(writers, context.try_clone())
    boxed_array.write_json_ref(boxed_values, boxed_writer)
    var boxed_bytes = boxed_writer^.finish_prepared()
    assert_equal(len(boxed_bytes), 7)
    var boxed_nullable = json_prepared_nullable(
        BoxedPureCodec[Int64, JsonValue].from_codec(
            json_i64(parser, writers), controls
        ),
        parser,
        policy,
        controls,
    )
    var boxed_present: Optional[Int64] = Int64(8)
    boxed_nullable.validate_in_ref(boxed_present, boxed_context)
    var boxed_pair = json_tuple2(
        BoxedPureCodec[Int64, JsonValue].from_codec(
            json_i64(parser, writers), controls
        ),
        BoxedPureCodec[Bool, JsonValue].from_codec(
            json_bool(parser, writers), controls
        ),
        controls,
        policy,
    )
    boxed_pair.validate_in_ref((Int64(8), True), boxed_context)
    var written_pair = pair.encode(decoded, context)
    assert_equal(written_pair.count(), 2)
    var invalid = parser.parse(String("[1,false]").as_bytes(), context)
    var mismatch = False
    try:
        _ = ordinary.decode(invalid, context)
    except issue:
        assert_equal(issue.kind, SchemaIssueKind.type_mismatch)
        assert_equal(len(issue.path_segments()), 1)
        assert_equal(issue.path_segments()[0].position, 1)
        mismatch = True
    assert_true(mismatch)

    var checked = json_array_constraints(
        json_i64(parser, writers),
        ArrayConstraints(1, 4, True),
        policy,
        parser,
        controls,
        buffers,
    )
    var boxed_checked = json_array_constraints(
        BoxedPureCodec[Int64, JsonValue].from_codec(
            json_i64(parser, writers), controls
        ),
        ArrayConstraints(1, 4, True),
        policy,
        controls,
    )
    boxed_checked.validate_in_ref(values, boxed_context)
    var boxed_checked_writer = JsonWriter.prepared(writers, context.try_clone())
    boxed_checked.write_json_ref(values, boxed_checked_writer)
    var boxed_checked_bytes = boxed_checked_writer^.finish_prepared()
    assert_equal(len(boxed_checked_bytes), 7)
    var checked_plan = MemoryPlan(8 * 1024 * 1024)
    var checked_validation = PreparedJsonValidationPool.prepare(
        checked_plan, PreparedJsonValidationCapacity(2, 32), writers
    )
    var checked_pool = PreparedJsonArrayPool[Int64].prepare(
        Region[CheckedRows](
            RegionKey[CheckedRows](), 2, size_of[PreparedValues[Int64]]()
        ),
        PreparedMemory(2, 256),
        PreparedJsonArrayCapacity(2, 4),
        controls,
    )
    var managed_checked = json_prepared_array_constraints(
        json_i64(parser, writers),
        ArrayConstraints(1, 4, True),
        policy,
        checked_pool^,
        parser,
        checked_validation,
        controls,
    )
    var checked_values = managed_checked.decode_unconfigured(input)
    managed_checked.validate_unconfigured(checked_values)
    var checked_managed_output = managed_checked.encode_unconfigured(
        checked_values
    )
    assert_equal(checked_managed_output.count(), 3)
    checked.validate(values, context)
    checked.validate_unconfigured(values)
    var checked_output = checked.encode_unconfigured(values)
    assert_equal(checked_output.count(), 3)
    var duplicate = parser.parse(String("[1,1.0]").as_bytes(), context)
    var unique_failed = False
    try:
        _ = checked.decode(duplicate, context)
    except issue:
        assert_equal(issue.kind, SchemaIssueKind.constraint)
        assert_equal(issue.detail.value().text(), "uniqueItems")
        assert_equal(issue.path_segments()[0].position, 1)
        unique_failed = True
    assert_true(unique_failed)
    var checked_writer = JsonWriter.prepared(writers, context.try_clone())
    checked.write_json_ref(values, checked_writer)
    var checked_bytes = checked_writer^.finish_prepared()
    assert_equal(len(checked_bytes), 7)


from effect.schema.collections.prefix import (
    json_prefix_rest,
    PrefixEnd,
    PrefixCons,
    JsonPrefixCodec,
    json_prepared_prefix_rest,
)
from effect.schema.collections.array import OrdinaryArrayTarget
from effect.schema.collections.nullable import nullable


def prefix_and_nullable() raises:
    var controls = PreparedMemory(256, 32768)
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 16, 256),
        PreparedMemory(48, 8192),
        controls,
        PreparedJsonParserCapacity(64, 2048, 16),
    )
    var buffers = PreparedBytePool(
        Region[Text](RegionKey[Text](), 32, size_of[ByteBuffer]()),
        PreparedMemory(32, 2048),
        controls,
        2048,
    )
    var writers = PreparedJsonWriterPool(buffers, PreparedMemory(4, 2048), 16)
    parser = parser^.with_writers(writers.try_clone())
    var policy = ParsePolicy(
        ParseLimits(4096, 16, 256, 16, 8),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var context = ParseContext(policy, buffers)
    from effect.schema.collections.nullable import (
        json_nullable,
        json_prepared_nullable,
    )

    var optional = json_nullable(json_i64(parser, writers), controls, policy)
    var prepared_optional = json_prepared_nullable(
        json_i64(parser, writers), parser, policy, controls
    )
    var absent: Optional[Int64] = None
    var prepared_null = prepared_optional.encode_unconfigured(absent)
    assert_true(not prepared_optional.decode_unconfigured(prepared_null))
    var null_json = parser.parse(String("null").as_bytes(), context)
    assert_true(not optional.decode(null_json, context))
    var value: Optional[Int64] = Int64(9)
    var optional_json = optional.encode(value, context)
    assert_equal(optional.decode(optional_json, context).or_else(0), Int64(9))
    var prefix = PrefixCons(
        json_i64(parser, writers),
        True,
        PrefixCons(json_i64(parser, writers), False, PrefixEnd[Int64]()),
    )
    var rest = json_i64(parser, writers)
    var codec = json_prefix_rest(prefix^, rest^, controls, policy)
    var encoded = parser.parse(String("[1]").as_bytes(), context)
    var decoded = codec.decode(encoded, context)
    assert_equal(len(decoded.prefix), 2)
    assert_true(not decoded.prefix.as_span()[1])
    codec.validate(decoded, context)
    var roundtrip = codec.encode(decoded, context)
    assert_equal(roundtrip.count(), 1)
    var output = buffers.checkout()
    codec.write(decoded, output, context)
    assert_equal(len(output), 3)

    var plan = MemoryPlan(8 * 1024 * 1024)
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(2, 32), writers
    )
    var prefix_pool = PreparedJsonArrayPool[Optional[Int64]].prepare(
        Region[PrefixArrays](
            RegionKey[PrefixArrays](),
            4,
            size_of[PreparedValues[Optional[Int64]]](),
        ),
        PreparedMemory(4, 256),
        PreparedJsonArrayCapacity(4, 4),
        controls,
    )
    var rest_pool = PreparedJsonArrayPool[Int64].prepare(
        Region[RestArrays](
            RegionKey[RestArrays](), 4, size_of[PreparedValues[Int64]]()
        ),
        PreparedMemory(4, 256),
        PreparedJsonArrayCapacity(4, 4),
        controls,
    )
    var prefix_def = PrefixCons(
        json_i64(parser, writers),
        True,
        PrefixCons(json_i64(parser, writers), False, PrefixEnd[Int64]()),
    )
    var prepared_prefix = json_prepared_prefix_rest(
        prefix_def^,
        json_i64(parser, writers),
        prefix_pool^,
        rest_pool^,
        parser,
        controls,
        policy,
        validation^,
    )
    var prepared_input = parser.parse(String("[6,7,8]").as_bytes(), context)
    var prepared_values = prepared_prefix.decode_unconfigured(prepared_input)
    assert_equal(len(prepared_values.prefix), 2)
    assert_equal(len(prepared_values.rest), 1)
    prepared_prefix.validate_unconfigured(prepared_values)
    var prepared_result = prepared_prefix.encode_unconfigured(prepared_values)
    assert_equal(prepared_result.count(), 3)
    var prepared_writer = JsonWriter.prepared(writers, context.try_clone())
    prepared_prefix.write_json_ref(prepared_values, prepared_writer)
    var prepared_bytes = prepared_writer^.finish_prepared()
    assert_equal(len(prepared_bytes), 7)


from effect.schema.collections.effect_sequence import PreparedSequenceCodec
from effect.schema.collections.constraints import (
    ArrayConstraints,
    json_array_constraints,
    json_prepared_array_constraints,
)
from effect.schema.owned_writer import JsonWriter
from effect.schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
