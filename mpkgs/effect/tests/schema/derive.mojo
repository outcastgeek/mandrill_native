"""Derive real owned fields and enum payloads using explicitly selected codecs."""
from std.utils import Variant
from std.sys import size_of
from std.testing import assert_equal, assert_true
from effect.schema.derive.tagged_enum import (
    EffectJsonSchemaEnum,
    EffectJsonSchemaUnit,
    EffectJsonSchemaTuple,
    EnumSchemaBuilder,
)
from effect.schema.derive.record import EffectJsonSchema, RecordSchemaBuilder
from effect.schema.records.pure import RecordResources
from effect.schema.variants.tagged import TaggedEnumCodec
from effect.schema.variants.runtime_tagged import RuntimeVariants
from effect.schema.scalar import json_i64, json_bool, json_null, json_string
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.strings import SchemaString
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
    ValueKind,
    JsonValue,
)
from effect.schema.writer import PreparedJsonWriterPool, JsonWriterPolicy
from effect.schema.owned_writer import JsonWriter
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import PreparedMemory, Region, RegionKey


@fieldwise_init
struct Settings(EffectJsonSchema):
    var number: Int64
    var enabled: Bool


def construct_settings(var fields: Tuple[Int64, Bool]) -> Settings:
    # The compiler requires an explicit owned constructor bridge; field names,
    # field borrows, field types and completeness come from reflection.
    var number, enabled = fields^
    return Settings(number, enabled)


@fieldwise_init
struct Left(EffectJsonSchemaUnit):
    pass


@fieldwise_init
struct Right(EffectJsonSchemaUnit):
    pass


@fieldwise_init
struct First(EffectJsonSchemaTuple):
    comptime Payload = Int64
    var value: Self.Payload


@fieldwise_init
struct Second(EffectJsonSchemaTuple):
    comptime Payload = Int64
    var value: Self.Payload


@fieldwise_init
struct Choice(EffectJsonSchemaEnum):
    comptime Variants = Variant[Left, Right, Int64, Bool, Settings]
    var arm: Self.Variants


@fieldwise_init
struct TupleChoice(EffectJsonSchemaEnum):
    comptime Variants = Variant[First, Second]
    var arm: Self.Variants


struct Docs:
    pass


struct Bytes:
    pass


def main() raises:
    var memory = PreparedMemory(512, 32768)
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 32, 256),
        PreparedMemory(96, 8192),
        memory,
        PreparedJsonParserCapacity(64, 2048, 16),
    )
    var buffers = PreparedBytePool(
        Region[Bytes](RegionKey[Bytes](), 64, size_of[ByteBuffer]()),
        PreparedMemory(64, 2048),
        memory,
        2048,
    )
    var writers = PreparedJsonWriterPool(buffers, PreparedMemory(8, 2048), 16)
    parser = parser^.with_writers(writers.try_clone())
    var policy = ParsePolicy(
        ParseLimits(4096, 16, 256, 16, 16),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var context = ParseContext(policy, buffers, memory)
    var resources = RecordResources.ordinary(memory, policy)
    var selected_number = json_i64(parser, writers)
    var selected_bool = json_bool(parser, writers)
    var record_builder: RecordSchemaBuilder[Settings]
    try:
        record_builder = RecordSchemaBuilder[Settings].new(
            "derive settings", memory
        )
    except defect:
        raise Error("derived record factory failed")
    var number_field: type_of(record_builder^.field(selected_number^))
    try:
        number_field = record_builder^.field(selected_number^)
    except defect:
        raise Error("derived number field failed")
    var complete: type_of(number_field^.field(selected_bool^))
    try:
        complete = number_field^.field(selected_bool^)
    except defect:
        raise Error("derived enabled field failed")
    var record_codec: type_of(
        complete^.finish(construct_settings, policy, resources^)
    )
    try:
        record_codec = complete^.finish(construct_settings, policy, resources^)
    except defect:
        raise Error("derived record completion failed")
    var record_input = parser.parse(
        '{"number":7,"enabled":true}'.as_bytes(), context
    )
    var settings = record_codec.decode(record_input, context)
    assert_equal(settings.number, Int64(7))
    assert_true(settings.enabled)
    var record_output = record_codec.encode(settings, context)
    assert_equal(record_codec.decode(record_output, context).number, Int64(7))
    record_codec.validate(settings, context)
    var record_writer = JsonWriter.new(JsonWriterPolicy(1024, 16), memory)
    record_codec.write_json_ref(settings, record_writer)
    _ = record_writer^.finish()
    owned_record_case(memory, parser, policy, context)
    var selected_settings = record_codec.try_clone()
    var number_codec = json_i64(parser, writers)
    var bool_codec = json_bool(parser, writers)
    var builder: EnumSchemaBuilder[Choice]
    try:
        builder = EnumSchemaBuilder[Choice].new(
            "kind", "value", "derive choice", memory
        )
    except defect:
        raise Error("derived enum factory failed")
    var left_branch: type_of(builder^.unit["left", Left]())
    try:
        left_branch = builder^.unit["left", Left]()
    except defect:
        raise Error("derived left unit selection failed")
    var unit_branch: type_of(left_branch^.unit["right", Right]())
    try:
        unit_branch = left_branch^.unit["right", Right]()
    except defect:
        raise Error("derived right unit selection failed")
    var number_branch: type_of(unit_branch^.variant["number"](number_codec^))
    try:
        number_branch = unit_branch^.variant["number"](number_codec^)
    except defect:
        raise Error("derived number selection failed")
    var flag_branch: type_of(number_branch^.variant["flag"](bool_codec^))
    try:
        flag_branch = number_branch^.variant["flag"](bool_codec^)
    except defect:
        raise Error("derived flag selection failed")
    var named_branch: type_of(
        flag_branch^.variant["settings"](selected_settings^)
    )
    try:
        named_branch = flag_branch^.variant["settings"](selected_settings^)
    except defect:
        raise Error("derived named payload selection failed")
    var codec: type_of(named_branch^.finish(policy))
    try:
        codec = named_branch^.finish(policy)
    except defect:
        raise Error("derived enum completion failed")
    var input = parser.parse('{"kind":"number","value":7}'.as_bytes(), context)
    var decoded = codec.decode(input, context)
    assert_true(decoded.arm.isa[Int64]())
    assert_equal(decoded.arm[Int64], Int64(7))
    var encoded = codec.encode(decoded, context)
    var roundtrip = codec.decode(encoded, context)
    assert_equal(roundtrip.arm[Int64], Int64(7))
    codec.validate(roundtrip, context)
    var unit = Choice(Variant[Left, Right, Int64, Bool, Settings](Left()))
    var unit_json = codec.encode(unit, context)
    assert_true(codec.decode(unit_json, context).arm.isa[Left]())
    var right_json = codec.encode(
        Choice(Variant[Left, Right, Int64, Bool, Settings](Right())), context
    )
    assert_true(codec.decode(right_json, context).arm.isa[Right]())
    var writer = JsonWriter.new(JsonWriterPolicy(1024, 16), memory)
    codec.write_json_ref(
        Choice(Variant[Left, Right, Int64, Bool, Settings](True)), writer
    )
    var text = writer^.finish()
    assert_true(len(text.as_slice()) > 0)
    var named_input = parser.parse(
        '{"kind":"settings","value":{"number":9,"enabled":false}}'.as_bytes(),
        context,
    )
    var named = codec.decode(named_input, context)
    assert_true(named.arm.isa[Settings]())
    assert_equal(named.arm[Settings].number, Int64(9))
    assert_true(not named.arm[Settings].enabled)
    var first_codec = json_i64(parser, writers)
    var second_codec = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(parser, writers), memory
    )
    var tuple_builder: EnumSchemaBuilder[TupleChoice]
    try:
        tuple_builder = EnumSchemaBuilder[TupleChoice].new(
            "kind", "value", "derive tuple choice", memory
        )
    except defect:
        raise Error("derived tuple factory failed")
    var first_branch: type_of(
        tuple_builder^.tuple_variant["first", First](first_codec^)
    )
    try:
        first_branch = tuple_builder^.tuple_variant["first", First](
            first_codec^
        )
    except defect:
        raise Error("derived first tuple selection failed")
    var second_branch: type_of(
        first_branch^.tuple_variant["second", Second](second_codec^)
    )
    try:
        second_branch = first_branch^.tuple_variant["second", Second](
            second_codec^
        )
    except defect:
        raise Error("derived second tuple selection failed")
    var tuple_codec: type_of(second_branch^.finish(policy))
    try:
        tuple_codec = second_branch^.finish(policy)
    except defect:
        raise Error("derived tuple completion failed")
    var first_input = parser.parse(
        '{"kind":"first","value":4}'.as_bytes(), context
    )
    var first_value = tuple_codec.decode(first_input, context)
    assert_equal(first_value.arm[First].value, Int64(4))
    var second_input = parser.parse(
        '{"kind":"second","value":5}'.as_bytes(), context
    )
    var second_value = tuple_codec.decode(second_input, context)
    assert_equal(second_value.arm[Second].value, Int64(5))
    assert_true(tuple_codec.has_type_validator())
    assert_true(tuple_codec.has_writer())
    tuple_codec.validate(first_value, context)
    tuple_codec.validate(second_value, context)
    var tuple_writer = JsonWriter.new(JsonWriterPolicy(1024, 16), memory)
    tuple_codec.write_json_ref(second_value, tuple_writer)
    _ = tuple_writer^.finish()
    var first_encoded = tuple_codec.encode(
        TupleChoice(Variant[First, Second](First(6))), context
    )
    assert_equal(first_encoded.child(1).kind(), ValueKind.number)
    var invalid: EnumSchemaBuilder[Choice]
    try:
        invalid = EnumSchemaBuilder[Choice].new(
            "kind", "value", "selected factory context", memory
        )
    except defect:
        raise Error("invalid-case setup failed")
    var context_preserved = False
    try:
        _ = invalid^.finish(policy)
    except defect:
        context_preserved = defect.message().startswith(
            "selected factory context"
        )
    assert_true(context_preserved)


@fieldwise_init
struct OwnedSettings(EffectJsonSchema):
    var text: SchemaString


def construct_owned(var fields: Tuple[SchemaString]) -> OwnedSettings:
    var selected: Optional[SchemaString] = None

    def take[index: Int](var value: SchemaString) {mut selected}:
        selected = value^

    fields^.consume_elements(take)
    return OwnedSettings(selected.take())


def owned_record_case(
    memory: PreparedMemory,
    parser: PreparedJsonParserPool,
    policy: ParsePolicy,
    mut context: ParseContext,
) raises:
    comptime assert not conforms_to(SchemaString, Copyable)
    var resources = RecordResources.ordinary(memory, policy)
    var selected_string = json_string(memory)
    var builder: RecordSchemaBuilder[OwnedSettings]
    try:
        builder = RecordSchemaBuilder[OwnedSettings].new(
            "derive owned settings", memory
        )
    except defect:
        raise Error("derived owned factory failed")
    var complete: type_of(builder^.field(selected_string^))
    try:
        complete = builder^.field(selected_string^)
    except defect:
        raise Error("derived owned field failed")
    var codec: type_of(complete^.finish(construct_owned, policy, resources^))
    try:
        codec = complete^.finish(construct_owned, policy, resources^)
    except defect:
        raise Error("derived owned completion failed")
    var input = parser.parse('{"text":"owned"}'.as_bytes(), context)
    var decoded = codec.decode(input, context)
    assert_true(decoded.text.as_str() == "owned")
    var encoded = codec.encode(decoded, context)
    assert_true(codec.decode(encoded, context).text.as_str() == "owned")
    codec.validate(decoded, context)
    var writer = JsonWriter.new(JsonWriterPolicy(1024, 16), memory)
    codec.write_json_ref(decoded, writer)
    _ = writer^.finish()
