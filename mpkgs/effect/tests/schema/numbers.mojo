"""Exact numeric grammar, borrowed comparison, and prepared ownership consumers."""
from std.testing import assert_true, assert_equal
from effect.schema.numbers.managed import ManagedNumber
from effect.schema.numbers.exact import JsonExactNumber, NumericConstraint
from effect.schema.numbers.scratch import (
    PreparedNumericScratchPool,
    PreparedNumericScratchCapacity,
)
from effect.schema.numbers.codec import (
    json_exact_number,
    json_prepared_exact_number,
)
from effect.schema.numbers.literal import json_equal, literal_equal
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
    JsonParser,
)
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.context import (
    ParseLimits,
    ParsePolicy,
    ParseContext,
    SchemaPolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema._context_state import _ContextGate
from effect.schema.issue import SchemaIssueKind
from effect.schema.owned_writer import JsonWriter, JsonWriterPolicy
from effect.schema.codec import RawPureCodec
from effect.schema.ast import HasSchemaAst
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.effect import (
    HasSchemaPolicy,
    into_effect,
    into_effect_configured,
)
from effect.schema.scalar import json_decimal
from effect.memory.buffer import PreparedValues
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import PreparedMemory, MemoryPlan, Region, RegionKey
from std.sys import size_of


struct Numbers:
    pass


@fieldwise_init
struct NumericDecodeEnvironment(HasSchemaPolicy):
    var frames: PreparedMemory
    var issues: PreparedBytePool
    var policy: SchemaPolicy

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def schema_issues(ref self) -> ref[self] PreparedBytePool:
        return self.issues

    def schema_full_policy(self) -> SchemaPolicy:
        return self.policy


@fieldwise_init
struct NumericEncodeEnvironment(HasSchemaPolicy):
    var frames: PreparedMemory
    var issues: PreparedBytePool
    var policy: SchemaPolicy

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def schema_issues(ref self) -> ref[self] PreparedBytePool:
        return self.issues

    def schema_full_policy(self) -> SchemaPolicy:
        return self.policy


def lifted_contexts[
    C: RawPureCodec & HasSchemaAst
](
    var codec: C,
    var input_one: C.Encoded,
    var input_two: C.Encoded,
    var value_one: C.A,
    var value_two: C.A,
    context: ParseContext,
    mut memory: PreparedMemory,
) raises:
    var explicit_policy = SchemaPolicy(context.policy, 16, 1024, 8, 100)
    var decoding_environment = NumericDecodeEnvironment(
        memory.try_clone(), context._issues.value().try_clone(), explicit_policy
    )
    var encoding_environment = NumericEncodeEnvironment(
        memory.try_clone(), context._issues.value().try_clone(), explicit_policy
    )
    assert_equal(decoding_environment.schema_full_policy().integer_digits, 8)
    assert_equal(encoding_environment.schema_full_policy().pattern_steps, 100)
    var boxed = BoxedPureCodec[C.A, C.Encoded].from_codec(
        codec.try_clone(), memory
    )
    _ = boxed^
    var lifted = into_effect[
        _, NumericDecodeEnvironment, NumericEncodeEnvironment
    ](codec.try_clone())
    var decoding = lifted.decode_in(input_one^, context.try_clone(), memory)
    var encoding = lifted.encode_in(value_one^, context.try_clone(), memory)
    _ = decoding^
    _ = encoding^
    var configured = into_effect_configured[
        _, NumericDecodeEnvironment, NumericEncodeEnvironment
    ](codec^)
    var configured_decode = configured.decode(input_two^, memory)
    var configured_encode = configured.encode(value_two^, memory)
    _ = configured_decode^
    _ = configured_encode^


def charged_visits(context: ParseContext) -> Int:
    if not context._root:
        return context._visits
    var pointer = context._root.value()._unsafe_mut_pointer()
    var gate = _ContextGate(
        Pointer(to=context._root.value()), Pointer(to=pointer[].gate)
    )
    var count: Int
    with gate:
        count = pointer[].nodes
    return count


def ordinary_codec_only() raises:
    # This direction has no prepared parser, output, scratch, or writer pool.
    var memory = PreparedMemory(256, 65536)
    var constraints = PreparedValues[NumericConstraint](memory, 1)
    constraints.append(
        NumericConstraint.multiple_of(
            JsonExactNumber.parse("0.02".as_bytes(), 128, memory)
        )
    )
    var codec = json_exact_number(constraints^, 128, memory)
    var parser = JsonParser(memory)
    var encoded = parser.parse_unconfigured(
        "123456789012345678901234567890.04".as_bytes()
    )
    var value = codec.decode_unconfigured(encoded)
    codec.validate_unconfigured(value)
    var output = codec.encode_unconfigured(value)
    assert_true(json_equal(encoded, output))
    var writer = JsonWriter.new(JsonWriterPolicy(4096, 16), memory)
    codec.write_into(value, writer)
    var bytes = writer^.finish()
    assert_equal(len(bytes), len(value.as_span()))
    var clone = codec.try_clone()
    clone.validate_unconfigured(value)
    var plan = MemoryPlan(65536)
    var scratch = PreparedNumericScratchPool.prepare(
        plan, PreparedNumericScratchCapacity(1, 16)
    )
    var prepared_constraints = PreparedValues[NumericConstraint](memory, 1)
    prepared_constraints.append(
        NumericConstraint.multiple_of(
            JsonExactNumber.parse("0.02".as_bytes(), 128, memory)
        )
    )
    var prepared = json_prepared_exact_number(
        prepared_constraints^, 128, scratch, memory
    )
    var retained = prepared.decode_unconfigured(encoded)
    prepared.validate_unconfigured(retained)
    assert_equal(len(retained.raw_token()), len(value.as_span()))


def owned_numbers() raises:
    var backing = PreparedMemory(16, 512)
    var controls = PreparedMemory(256, 4096)
    var slots = Region[Numbers](RegionKey[Numbers](), 16, size_of[ByteBuffer]())
    var output = PreparedBytePool(slots^, backing, controls, 256)
    var plan = MemoryPlan(131072)
    var scratch = PreparedNumericScratchPool.prepare(
        plan, PreparedNumericScratchCapacity(1, 64)
    )
    var parser = PreparedJsonParserPool.prepare(
        plan, PreparedJsonParserCapacity(32, 1024, 8, 4), controls
    )
    var writers = PreparedJsonWriterPool(output, PreparedMemory(8, 1024), 8)
    parser = parser^.with_writers(writers.try_clone())
    var context = ParseContext(
        ParsePolicy(
            ParseLimits(1024, 8, 128, 8, 4),
            SchemaErrorMode.first(),
            UnknownFields.reject(),
            DuplicateFields.reject(),
        ),
        output,
    )
    var value = JsonExactNumber.parse(
        "12.30E2".as_bytes(), 64, output, controls
    )
    var ordinary = JsonExactNumber.parse("1.2".as_bytes(), 64, controls)
    var ordinary_divisor = JsonExactNumber.parse(
        "0.06".as_bytes(), 64, controls
    )
    assert_true(ordinary.multiple_of(ordinary_divisor, controls))
    var bound = JsonExactNumber.parse("0.03".as_bytes(), 64, output, controls)
    assert_true(value.multiple_of(bound, scratch))
    NumericConstraint.integer().check(value, scratch)
    NumericConstraint.multiple_of(bound.try_clone()).check(value, scratch)
    NumericConstraint.minimum(bound.try_clone()).check(value, scratch)
    NumericConstraint.maximum(value.try_clone()).check(value, scratch)
    NumericConstraint.exclusive_minimum(bound.try_clone()).check(value, scratch)
    NumericConstraint.exclusive_maximum(value.try_clone()).check(bound, scratch)
    var integer = value.to_big_integer(64, output, controls)
    assert_equal(len(integer.as_span()), 4)
    assert_equal(integer.as_span()[3], UInt8(48))
    var ordinary_integer = value.to_big_integer(64, controls)
    assert_equal(len(ordinary_integer.as_span()), 4)
    var constraints = PreparedValues[NumericConstraint](controls, 1)
    constraints.append(NumericConstraint.integer())
    var codec = json_exact_number(
        constraints^, 64, scratch, output, parser, writers, controls
    )
    var ordinary_conditions = PreparedValues[NumericConstraint](controls, 1)
    ordinary_conditions.append(
        NumericConstraint.multiple_of(ordinary_divisor.try_clone())
    )
    var ordinary_codec = json_exact_number(
        ordinary_conditions^, 64, output, parser, writers, controls
    )
    ordinary_codec.validate(ordinary, context)
    var ordinary_encoded = ordinary_codec.encode(ordinary, context)
    var ordinary_decoded = ordinary_codec.decode(ordinary_encoded, context)
    assert_true(ordinary_codec.equivalent(ordinary, ordinary_decoded))
    _ = ordinary_encoded^
    _ = ordinary_decoded^
    var encoded = codec.encode(value, context)
    var decoded = codec.decode(encoded, context)
    var active = ParseContext(
        SchemaPolicy(context.policy, 16, 1024, 2, 100), output, controls
    )
    var selected = Optional(active.try_clone())
    var limited = 0
    try:
        _ = codec.decode_callback_ref(encoded, selected)
    except issue:
        limited = issue.kind
    assert_equal(limited, SchemaIssueKind.limit_exceeded)
    assert_equal(charged_visits(active), 0)
    limited = 0
    try:
        _ = codec.decode(encoded, active)
    except issue:
        limited = issue.kind
    assert_equal(limited, SchemaIssueKind.limit_exceeded)
    assert_equal(charged_visits(active), 1)
    limited = 0
    try:
        codec.validate_callback_ref(decoded, selected)
    except issue:
        limited = issue.kind
    assert_equal(limited, SchemaIssueKind.limit_exceeded)
    assert_equal(charged_visits(active), 1)
    limited = 0
    try:
        _ = codec.encode_callback_ref(decoded, selected)
    except issue:
        limited = issue.kind
    assert_equal(limited, SchemaIssueKind.limit_exceeded)
    assert_equal(charged_visits(active), 1)
    lifted_contexts(
        codec.try_clone(),
        encoded.try_clone(),
        encoded.try_clone(),
        decoded.try_clone(),
        decoded.try_clone(),
        context,
        controls,
    )
    codec.validate(decoded, context)
    codec.validate_unconfigured(decoded)
    var codec_alias = codec.try_clone()
    codec_alias.validate_unconfigured(decoded)
    _ = codec_alias.ast()
    assert_true(codec.equivalent(value, decoded))
    var plain = codec.encode_unconfigured(decoded)
    var plain_value = codec.decode_unconfigured(plain)
    assert_true(codec.equivalent(decoded, plain_value))
    _ = plain^
    _ = plain_value^
    var direct = output.checkout()
    codec.write(decoded, direct, context)
    _ = direct^
    var structural = JsonWriter.new(JsonWriterPolicy(1024, 8), controls)
    codec.write_into(decoded, structural)
    _ = structural^.finish()
    var prepared_constraints = PreparedValues[NumericConstraint](controls, 1)
    prepared_constraints.append(
        NumericConstraint.multiple_of(
            JsonExactNumber.parse("0.02".as_bytes(), 64, controls)
        )
    )
    var prepared = json_prepared_exact_number(
        prepared_constraints^, 64, scratch, output, parser, writers, controls
    )
    var retained = prepared.decode(encoded, context)
    var clone = retained.try_clone()
    lifted_contexts(
        prepared.try_clone(),
        encoded.try_clone(),
        encoded.try_clone(),
        retained.try_clone(),
        retained.try_clone(),
        context,
        controls,
    )
    assert_true(prepared.equivalent(retained, clone))
    var prepared_alias = prepared.try_clone()
    prepared_alias.validate_unconfigured(clone)
    _ = clone.raw_token()
    prepared.validate(clone, context)
    var same = prepared.encode(clone, context)
    assert_true(json_equal(encoded, same))
    assert_true(literal_equal(encoded, same))
    var object_left = parser.parse(
        '{"a":1,"b":[true,null]}'.as_bytes(), context
    )
    var object_right = parser.parse(
        '{"b":[true,null],"a":1.0}'.as_bytes(), context
    )
    assert_true(json_equal(object_left, object_right))
    assert_true(not literal_equal(object_left, object_right))
    _ = object_left^
    _ = object_right^
    var other_spelling = parser.parse("1230.0".as_bytes(), context)
    assert_true(json_equal(encoded, other_spelling))
    assert_true(not literal_equal(encoded, other_spelling))
    _ = other_spelling^
    var regional = parser.parse("1E2".as_bytes(), context)
    var regional_number = prepared.decode(regional, context)
    var prepared_output = output.checkout()
    prepared.write(regional_number, prepared_output, context)
    assert_equal(len(prepared_output), 4)
    assert_equal(prepared_output.as_span()[1], UInt8(101))
    assert_equal(prepared_output.as_span()[2], UInt8(43))
    _ = prepared_output^
    var decimal_codec = json_decimal(controls)
    var decimal_encoded = parser.parse_unconfigured('"1.20"'.as_bytes())
    var decimal_value = decimal_codec.decode_unconfigured(decimal_encoded)
    lifted_contexts(
        decimal_codec^,
        decimal_encoded.try_clone(),
        decimal_encoded.try_clone(),
        decimal_value.try_clone(),
        decimal_value.try_clone(),
        context,
        controls,
    )
    _ = decimal_encoded^
    var prepared_writer = JsonWriter.new(JsonWriterPolicy(1024, 8), controls)
    prepared.write_into(regional_number, prepared_writer)
    _ = prepared_writer^.finish()
    var invalid = 0
    try:
        _ = JsonExactNumber.parse("1e2".as_bytes(), 1, output, controls)
    except issue:
        invalid = issue.kind
    assert_equal(invalid, SchemaIssueKind.limit_exceeded)
    var negative = JsonExactNumber.parse("-1".as_bytes(), 4, output, controls)
    invalid = 0
    try:
        _ = NumericConstraint.multiple_of(negative^)
    except issue:
        invalid = issue.kind
    assert_equal(invalid, SchemaIssueKind.invalid_definition)
    var thirds = JsonExactNumber.parse("3".as_bytes(), 64, controls)
    var huge = JsonExactNumber.parse(
        "1e99999999999999999999999".as_bytes(), 64, controls
    )
    assert_true(not huge.multiple_of(thirds, controls))
    var zero = JsonExactNumber.parse(
        "-0e-99999999999999999999999".as_bytes(), 64, controls
    )
    assert_true(zero.is_integer())
    assert_true(zero.to_big_integer(1, controls).as_str() == "0")


def main() raises:
    ordinary_codec_only()
    owned_numbers()
    var a = ManagedNumber.parse("1.20E+0002".as_bytes()).value()
    var b = ManagedNumber.parse("120".as_bytes()).value()
    assert_equal(a.compare(b), 0)
    assert_true(a.is_integer())
    assert_true(
        not ManagedNumber.parse("1e-999999999999999999999999".as_bytes())
        .value()
        .is_integer()
    )
    assert_equal(
        ManagedNumber.parse("1e999999999999999999999999".as_bytes())
        .value()
        .compare(b),
        1,
    )
    assert_true(not ManagedNumber.parse("01".as_bytes()))
    assert_true(not ManagedNumber.parse("1.".as_bytes()))
    assert_equal(
        ManagedNumber.parse("-0e-99999".as_bytes())
        .value()
        .compare(ManagedNumber.parse("0".as_bytes()).value()),
        0,
    )
    assert_equal(
        ManagedNumber.parse("1e999999999999999999999999999999999999".as_bytes())
        .value()
        .compare(
            ManagedNumber.parse(
                "1e999999999999999999999999999999999998".as_bytes()
            ).value()
        ),
        1,
    )
    assert_equal(
        ManagedNumber.parse("-1.001".as_bytes())
        .value()
        .compare(ManagedNumber.parse("-1.0009".as_bytes()).value()),
        -1,
    )
    assert_equal(
        ManagedNumber.parse("-9223372036854775808".as_bytes())
        .value()
        .as_i64()
        .or_else(0),
        Int64.min,
    )
    assert_equal(
        ManagedNumber.parse("18446744073709551615".as_bytes())
        .value()
        .as_u64()
        .or_else(0),
        UInt64.max,
    )
    assert_true(
        not ManagedNumber.parse("18446744073709551616".as_bytes())
        .value()
        .as_u64()
    )
    assert_true(not ManagedNumber.parse("1e9999".as_bytes()).value().as_f64())
    assert_true(
        ManagedNumber.parse("12.5".as_bytes()).value().as_f64().or_else(0)
        == Float64(12.5)
    )
    var pieces = a.pieces()
    assert_true(pieces[1] == "e")
