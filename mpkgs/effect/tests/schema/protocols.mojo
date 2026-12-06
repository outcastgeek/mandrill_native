"""Owned prepared direction roles, independent witnesses and exact issue maps."""
from std.testing import assert_equal, assert_true
from effect.schema.codec import (
    UnconfiguredValidatingCodec,
    ReusablePureCodec,
    RawPureCodec,
    ValidatingCodec,
    JsonWritingCodec,
)
from effect.schema.codec_parts.prepared_pure import PreparedPureCodec
from effect.schema.codec_parts.directions import CallbackCodec
from effect.schema.codec_parts.constructors import new_codec, codec_with_ast
from effect.schema.codec_parts.domain import DomainCodec
from effect.schema.codec_parts.pure_composition import (
    RefinedCodec,
    TransformedCodec,
)
from effect.schema.codec_parts.effect_composition import (
    transform_effectful,
    refine_effectful,
)
from effect.schema.codec_parts.provision import provide_decode, provide_encode
from effect.schema.codec_parts.boxed import BoxedPureCodec, pure_codec
from effect.schema.codec_parts.effect_schema import (
    EffectSchema,
    as_effect_schema,
)
from effect.schema.codec_parts.domain_callbacks import OwnedDomainCodec
from effect.schema.codec_parts.prepared_effect import PreparedEffectCodec
from effect.schema.effect import into_effect
from effect.schema.codec_parts.boxed_effect import BoxedCodec
from effect.schema.json import JsonValue, JsonParser
from effect.schema.context import (
    ParseLimits,
    ParsePolicy,
    SchemaPolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.ast import HasSchemaAst, SchemaAst, SchemaShape
from effect.schema.context import ParseContext
from effect.schema.issue import SchemaIssue, SchemaIssueKind, SchemaResource
from effect.schema.scalar import json_i64
from effect.schema.owned_writer import JsonWriter, JsonWriterPolicy
from effect.core.computation import HasMemory, EffectConstruction, Effect
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError, Region, RegionKey
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from std.sys import size_of
from effect.memory.admission import BoundedExit, BoundedFailureReason


@fieldwise_init
struct Payload(Movable):
    var number: Int


@fieldwise_init
struct View(Movable):
    var number: Int


@fieldwise_init
struct Direction(HasSchemaAst, RawPureCodec, UnconfiguredValidatingCodec):
    comptime A = Payload
    comptime Encoded = Int
    var metadata: SchemaAst

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.metadata.try_clone())

    def decode_callback_ref(
        self, value: Int, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Payload:
        return self.decode_unconfigured(value)

    def encode_callback_ref(
        self, value: Payload, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Int:
        return self.encode_unconfigured(value)

    def validate_callback_ref(
        self, value: Payload, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.validate_unconfigured(value)

    def decode_unconfigured(self, value: Int) raises SchemaIssue -> Payload:
        if value < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_value)
        return Payload(value)

    def encode_unconfigured(self, value: Payload) raises SchemaIssue -> Int:
        self.validate_unconfigured(value)
        return value.number

    def validate_unconfigured(self, value: Payload) raises SchemaIssue:
        if value.number < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_value)

    def decode(
        self, value: Int, mut context: ParseContext
    ) raises SchemaIssue -> Payload:
        context.visit()
        return self.decode_unconfigured(value)

    def encode(
        self, value: Payload, mut context: ParseContext
    ) raises SchemaIssue -> Int:
        context.visit()
        return self.encode_unconfigured(value)

    def validate(
        self, value: Payload, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        self.validate_unconfigured(value)


@fieldwise_init
struct Bare(HasSchemaAst, RawPureCodec):
    comptime A = Payload
    comptime Encoded = Int
    var source: Direction

    def ast(ref self) -> ref[self] SchemaAst:
        return self.source.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.source.try_clone())

    def decode_callback_ref(
        self, value: Int, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Payload:
        return self.source.decode_callback_ref(value, context)

    def encode_callback_ref(
        self, value: Payload, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Int:
        return self.source.encode_callback_ref(value, context)

    def decode(
        self, value: Int, mut context: ParseContext
    ) raises SchemaIssue -> Payload:
        return self.source.decode(value, context)

    def encode(
        self, value: Payload, mut context: ParseContext
    ) raises SchemaIssue -> Int:
        return self.source.encode(value, context)


@fieldwise_init
struct Predicate(Movable, def(Payload) -> Bool):
    var minimum: Int

    def __call__(self, value: Payload) -> Bool:
        return value.number >= self.minimum


struct Names:
    pass


def pure_refinement() raises:
    comptime assert conforms_to(
        RefinedCodec[Direction, Predicate], ValidatingCodec
    )
    comptime assert not conforms_to(
        RefinedCodec[Bare, Predicate], ValidatingCodec
    )
    comptime assert not conforms_to(
        RefinedCodec[Direction, Predicate], JsonWritingCodec
    )
    var memory = PreparedMemory(64, 16384)
    var names = PreparedBytePool(
        Region[Names](RegionKey[Names](), 2, size_of[ByteBuffer]()),
        PreparedMemory(2, 64),
        memory,
        64,
    )
    var text = names.checkout()
    text.extend(String("positive").as_bytes())
    var direction = Direction(SchemaAst.new(SchemaShape.opaque(), memory))
    var refined = RefinedCodec[Direction, Predicate].new(
        direction^, text^.share(memory), Predicate(1), memory
    )
    var value = refined.decode_unconfigured(5)
    assert_equal(value.number, 5)
    var issue_kind = 0
    try:
        _ = refined.decode_unconfigured(0)
    except issue:
        issue_kind = issue.kind
        assert_true(Bool(issue.detail))
        assert_equal(String(issue.detail.value().text()), "positive")
    assert_equal(issue_kind, SchemaIssueKind.invalid_value)
    assert_true(refined.has_type_validator())
    var boxed = BoxedPureCodec[Payload, Int].from_codec(
        refined.try_clone(), memory
    )
    assert_true(boxed.has_type_validator())
    assert_true(not boxed.has_writer())
    assert_equal(boxed.decode_unconfigured(7).number, 7)
    var absent_context: Optional[ParseContext] = None
    boxed.validate_in_ref(Payload(3), absent_context)
    var checked = PreparedPureCodec[
        type_of(refined), Int, DecodeEnvironment, EncodeEnvironment, Map
    ].new(refined^, Map(1000), memory)
    assert_true(checked.has_validator())


@fieldwise_init
struct DecodeEnvironment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct EncodeEnvironment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct OuterEnvironment(HasMemory):
    var frames: PreparedMemory
    var token: Payload

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct ProjectDecode(
    Movable, def(OuterEnvironment) raises MemoryError -> DecodeEnvironment
):
    var marker: Int

    def __call__(
        self, outer: OuterEnvironment
    ) raises MemoryError -> DecodeEnvironment:
        _ = outer.token.number + self.marker
        return DecodeEnvironment(outer.frames.try_clone())


@fieldwise_init
struct ProjectEncode(
    Movable, def(OuterEnvironment) raises MemoryError -> EncodeEnvironment
):
    var marker: Int

    def __call__(
        self, outer: OuterEnvironment
    ) raises MemoryError -> EncodeEnvironment:
        _ = outer.token.number + self.marker
        return EncodeEnvironment(outer.frames.try_clone())


@fieldwise_init
struct Map(Movable, def(var SchemaIssue) -> Int):
    var offset: Int

    def __call__(self, var issue: SchemaIssue) -> Int:
        return self.offset + issue.kind


def memory(error: MemoryError) -> Int:
    return -error.code


def success[
    A: Movable & Deinitable
](var result: Outcome[A, FailureReason[Int]]) raises -> A:
    try:
        return result^.take()
    except reason:
        raise Error("expected codec success")


def schema_memory(error: MemoryError) -> SchemaIssue:
    return SchemaIssue.backing(error)


def decode_value(
    var value: Int, mut env: DecodeEnvironment
) -> BoundedExit[Payload, SchemaIssue, 0]:
    if value < 0:
        return .failure(
            BoundedFailureReason[SchemaIssue, 0].expected(
                SchemaIssue(SchemaIssueKind.invalid_value)
            )
        )
    return .success(Payload(value))


def encode_value(
    var value: Payload, mut env: EncodeEnvironment
) -> BoundedExit[Int, SchemaIssue, 0]:
    if value.number < 0:
        return .failure(
            BoundedFailureReason[SchemaIssue, 0].expected(
                SchemaIssue(SchemaIssueKind.invalid_value)
            )
        )
    return .success(value.number)


def validate_value(
    var value: Payload, mut env: EncodeEnvironment
) -> BoundedExit[Payload, SchemaIssue, 0]:
    if value.number < 0:
        return .failure(
            BoundedFailureReason[SchemaIssue, 0].expected(
                SchemaIssue(SchemaIssueKind.invalid_value)
            )
        )
    return .success(value^)


def write_value(
    var input: Tuple[Payload, JsonWriter], mut env: EncodeEnvironment
) -> BoundedExit[JsonWriter, SchemaIssue, 0]:
    var value, writer = input^
    try:
        writer.i64(Int64(value.number))
        return .success(writer^)
    except issue:
        return .failure(BoundedFailureReason[SchemaIssue, 0].expected(issue^))


def schema_success[
    A: Movable & Deinitable
](var result: Outcome[A, FailureReason[SchemaIssue]]) raises -> A:
    try:
        return result^.take()
    except reason:
        raise Error("expected schema direction success")


@fieldwise_init
struct PlainDecode(
    Movable, def(var Int) -> Effect[Payload, SchemaIssue, DecodeEnvironment]
):
    var frames: PreparedMemory

    def __call__(
        self, var value: Int
    ) -> Effect[Payload, SchemaIssue, DecodeEnvironment]:
        try:
            var selected = self.frames.try_clone()
            return Effect[
                Payload, SchemaIssue, DecodeEnvironment
            ].leaf_once_bounded[Int, 0, decode_value, schema_memory](
                value, selected
            )
        except error:
            return .refused(error^, schema_memory)


@fieldwise_init
struct PlainEncode(
    Movable, def(var Payload) -> Effect[Int, SchemaIssue, EncodeEnvironment]
):
    var frames: PreparedMemory

    def __call__(
        self, var value: Payload
    ) -> Effect[Int, SchemaIssue, EncodeEnvironment]:
        try:
            var selected = self.frames.try_clone()
            return Effect[
                Int, SchemaIssue, EncodeEnvironment
            ].leaf_once_bounded[Payload, 0, encode_value, schema_memory](
                value^, selected
            )
        except error:
            return .refused(error^, schema_memory)


def no_context_constructors() raises:
    var frames = PreparedMemory(512, 65536)
    var codec = new_codec[Payload, Int, DecodeEnvironment, EncodeEnvironment](
        PlainDecode(frames.try_clone()), PlainEncode(frames.try_clone()), frames
    )
    assert_true(not codec.has_validator())
    assert_true(not codec.has_default_validator())
    assert_true(not codec.has_writer())
    var decode_env = DecodeEnvironment(frames.try_clone())
    var encode_env = EncodeEnvironment(frames.try_clone())
    var decoding = codec.decode_once(73, frames)
    var decoded = schema_success(decoding._unsafe_run_exit(decode_env))
    assert_equal(decoded.number, 73)
    var encoding = codec.encode_once(decoded^, frames)
    assert_equal(schema_success(encoding._unsafe_run_exit(encode_env)), 73)
    var explicit = codec_with_ast[
        Payload, Int, DecodeEnvironment, EncodeEnvironment
    ](
        codec.ast().try_clone(),
        PlainDecode(frames.try_clone()),
        PlainEncode(frames.try_clone()),
        frames,
    )
    var copy = explicit.try_clone()
    var copied = copy.decode_once(74, frames)
    assert_equal(schema_success(copied._unsafe_run_exit(decode_env)).number, 74)


def after_value(
    var value: Payload, mut env: DecodeEnvironment
) -> BoundedExit[View, SchemaIssue, 0]:
    return .success(View(value.number * 2))


def before_value(
    var value: View, mut env: EncodeEnvironment
) -> BoundedExit[Payload, SchemaIssue, 0]:
    return .success(Payload(value.number // 2))


def callback_directions() raises:
    var storage = PreparedMemory(512, 16384)
    var decode_storage = storage.try_clone()
    var encode_storage = storage.try_clone()

    def decode(
        var value: Int, var context: Optional[ParseContext]
    ) {var decode_storage^} -> Effect[Payload, SchemaIssue, DecodeEnvironment]:
        try:
            var selected = decode_storage.try_clone()
            return Effect[
                Payload, SchemaIssue, DecodeEnvironment
            ].leaf_once_bounded[Int, 0, decode_value, schema_memory](
                value, selected
            )
        except error:
            return .refused(error^, schema_memory)

    def encode(
        var value: Payload, var context: Optional[ParseContext]
    ) {var encode_storage^} -> Effect[Int, SchemaIssue, EncodeEnvironment]:
        try:
            var selected = encode_storage.try_clone()
            return Effect[
                Int, SchemaIssue, EncodeEnvironment
            ].leaf_once_bounded[Payload, 0, encode_value, schema_memory](
                value^, selected
            )
        except error:
            return .refused(error^, schema_memory)

    var metadata = SchemaAst.new(SchemaShape.opaque(), storage)
    var source = CallbackCodec[
        Payload,
        Int,
        DecodeEnvironment,
        EncodeEnvironment,
        type_of(decode),
        type_of(encode),
    ].with_context(metadata^, decode^, encode^, storage)
    var validation_storage = storage.try_clone()

    def validate(
        var value: Payload, var context: Optional[ParseContext]
    ) {var validation_storage^} -> Effect[
        Payload, SchemaIssue, EncodeEnvironment
    ]:
        try:
            var memory = validation_storage.try_clone()
            return Effect[
                Payload, SchemaIssue, EncodeEnvironment
            ].leaf_once_bounded[Payload, 0, validate_value, schema_memory](
                value^, memory
            )
        except error:
            return .refused(error^, schema_memory)

    source = source^.with_context_validator(validate^, storage)
    var writing_storage = storage.try_clone()

    def write(
        var value: Payload, var writer: JsonWriter
    ) {var writing_storage^} -> Effect[
        JsonWriter, SchemaIssue, EncodeEnvironment
    ]:
        try:
            var memory = writing_storage.try_clone()
            return Effect[
                JsonWriter, SchemaIssue, EncodeEnvironment
            ].leaf_once_bounded[
                Tuple[Payload, JsonWriter], 0, write_value, schema_memory
            ](
                (value^, writer^), memory
            )
        except error:
            return .refused(error^, schema_memory)

    source = source^.with_writer(write^, storage)
    assert_true(source.has_validator())
    assert_true(source.has_writer())
    assert_true(not source.has_default_validator())
    source = source^.annotate("label", "typed", storage)
    var fresh_decoding = source.decode_with(FreshInput(13), storage)
    var fresh_encoding = source.encode_with(FreshPayload(14), storage)
    var fresh_d = DecodeEnvironment(PreparedMemory(256, 16384))
    var fresh_e = EncodeEnvironment(PreparedMemory(256, 16384))
    assert_equal(
        schema_success(fresh_decoding._unsafe_run_exit(fresh_d)).number, 13
    )
    assert_equal(
        schema_success(fresh_decoding._unsafe_run_exit(fresh_d)).number, 13
    )
    assert_equal(schema_success(fresh_encoding._unsafe_run_exit(fresh_e)), 14)
    var write_document = source.write_once(
        Payload(15), JsonWriterPolicy(128, 8), storage
    )
    var document = schema_success(write_document._unsafe_run_exit(fresh_e))
    assert_equal(String(StringSpan(unsafe_from_utf8=document.as_slice())), "15")
    var domain = DomainCodec[type_of(source), Int, Map, Map].from_schema(
        source.try_clone(), Map(1000), Map(2000), storage
    )
    var decoding = EffectConstruction[Int, DecodeEnvironment](
        storage.try_clone(), memory
    )
    var encoding = EffectConstruction[Int, EncodeEnvironment](
        storage.try_clone(), memory
    )
    var decode_env = DecodeEnvironment(PreparedMemory(128, 16384))
    var encode_env = EncodeEnvironment(PreparedMemory(128, 16384))
    var program = domain.decode_once(91, decoding)
    var value = success(program._unsafe_run_exit(decode_env))
    assert_equal(value.number, 91)
    var reverse = domain.encode_once(value^, encoding)
    assert_equal(success(reverse._unsafe_run_exit(encode_env)), 91)
    var checked = domain.validate_once(Payload(3), encoding)
    assert_equal(success(checked._unsafe_run_exit(encode_env)).number, 3)
    var writer = JsonWriter.new(JsonWriterPolicy(128, 8), storage)
    var writing = source.write_into_once(Payload(73), writer^, storage)
    var finished = schema_success(writing._unsafe_run_exit(encode_env))
    var bytes = finished^.finish()
    assert_equal(String(StringSpan(unsafe_from_utf8=bytes.as_slice())), "73")
    var after_storage = storage.try_clone()

    def after(
        var value: Payload,
    ) {var after_storage^} -> Effect[View, SchemaIssue, DecodeEnvironment]:
        try:
            var memory = after_storage.try_clone()
            return Effect[
                View, SchemaIssue, DecodeEnvironment
            ].leaf_once_bounded[Payload, 0, after_value, schema_memory](
                value^, memory
            )
        except error:
            return .refused(error^, schema_memory)

    var before_storage = storage.try_clone()

    def before(
        var value: View,
    ) {var before_storage^} -> Effect[Payload, SchemaIssue, EncodeEnvironment]:
        try:
            var memory = before_storage.try_clone()
            return Effect[
                Payload, SchemaIssue, EncodeEnvironment
            ].leaf_once_bounded[View, 0, before_value, schema_memory](
                value^, memory
            )
        except error:
            return .refused(error^, schema_memory)

    var project_decode = ProjectDecode(1)
    var project_encode = ProjectEncode(1)
    var projected_decode = provide_decode[
        type_of(source), OuterEnvironment, type_of(project_decode)
    ](source.try_clone(), project_decode^, storage)
    var projected_encode = provide_encode[
        type_of(source), OuterEnvironment, type_of(project_encode)
    ](source.try_clone(), project_encode^, storage)
    var outer = OuterEnvironment(PreparedMemory(256, 16384), Payload(17))
    var project_read = projected_decode.decode_once(12, storage)
    assert_equal(
        schema_success(project_read._unsafe_run_exit(outer)).number, 12
    )
    var project_write = projected_encode.encode_once(Payload(13), storage)
    assert_equal(schema_success(project_write._unsafe_run_exit(outer)), 13)
    var project_validate = projected_encode.validate_once(Payload(14), storage)
    assert_equal(
        schema_success(project_validate._unsafe_run_exit(outer)).number, 14
    )
    var projected_writer = JsonWriter.new(JsonWriterPolicy(128, 8), storage)
    var project_direct = projected_encode.write_into_once(
        Payload(15), projected_writer^, storage
    )
    var projected_finished = schema_success(
        project_direct._unsafe_run_exit(outer)
    )
    _ = projected_finished^.finish()
    var transformed = transform_effectful[
        type_of(source), View, type_of(after), type_of(before)
    ](source^, after^, before^, storage)
    assert_true(not transformed.has_validator())
    assert_true(not transformed.has_default_validator())
    assert_true(transformed.has_writer())
    var transformed_decode = transformed.decode_once(8, storage)
    var view = schema_success(transformed_decode._unsafe_run_exit(decode_env))
    assert_equal(view.number, 16)
    var transformed_encode = transformed.encode_once(view^, storage)
    assert_equal(
        schema_success(transformed_encode._unsafe_run_exit(encode_env)), 8
    )
    var transformed_writer = JsonWriter.new(JsonWriterPolicy(128, 8), storage)
    var transformed_write = transformed.write_into_once(
        View(146), transformed_writer^, storage
    )
    var transformed_finished = schema_success(
        transformed_write._unsafe_run_exit(encode_env)
    )
    var transformed_bytes = transformed_finished^.finish()
    assert_equal(
        String(StringSpan(unsafe_from_utf8=transformed_bytes.as_slice())), "73"
    )


@fieldwise_init
struct PureDecode(Movable, def(Int) -> Outcome[Payload, SchemaIssue]):
    var offset: Int

    def __call__(self, value: Int) -> Outcome[Payload, SchemaIssue]:
        return .success(Payload(value + self.offset))


@fieldwise_init
struct PureEncode(Movable, def(Payload) -> Outcome[Int, SchemaIssue]):
    var offset: Int

    def __call__(self, value: Payload) -> Outcome[Int, SchemaIssue]:
        return .success(value.number - self.offset)


@fieldwise_init
struct PureValidate(Movable, def(Payload) -> Outcome[NoneType, SchemaIssue]):
    var minimum: Int

    def __call__(self, value: Payload) -> Outcome[NoneType, SchemaIssue]:
        if value.number < self.minimum:
            return .failure(SchemaIssue(SchemaIssueKind.invalid_value))
        return .success(None)


@fieldwise_init
struct PureWrite(
    Movable, def(Payload, mut JsonWriter) -> Outcome[NoneType, SchemaIssue]
):
    def __call__(
        self, value: Payload, mut writer: JsonWriter
    ) -> Outcome[NoneType, SchemaIssue]:
        try:
            writer.i64(Int64(value.number))
            return .success(None)
        except issue:
            return .failure(issue^)


@fieldwise_init
struct PureEqual(Movable, def(Payload, Payload) -> Bool):
    def __call__(self, left: Payload, right: Payload) -> Bool:
        return left.number == right.number


@fieldwise_init
struct FreshInput(Movable, def() raises SchemaIssue -> Int):
    var value: Int

    def __call__(self) raises SchemaIssue -> Int:
        return self.value


@fieldwise_init
struct FreshPayload(Movable, def() raises SchemaIssue -> Payload):
    var value: Int

    def __call__(self) raises SchemaIssue -> Payload:
        return Payload(self.value)


def boxed_callbacks() raises:
    var storage = PreparedMemory(128, 16384)
    var codec = BoxedPureCodec[Payload, Int].new(
        PureDecode(1), PureEncode(1), storage
    )
    assert_true(not codec.has_type_validator())
    assert_true(not codec.has_writer())
    codec = codec^.with_type_validator(PureValidate(0), storage)
    codec = codec^.with_writer(PureWrite(), storage)
    codec = codec^.with_equivalence(PureEqual(), storage)
    var value = codec.decode_unconfigured(5)
    assert_equal(value.number, 6)
    assert_equal(codec.encode_unconfigured(value), 5)
    assert_true(codec.try_equivalent(value, Payload(6)).value())
    var again = BoxedPureCodec[Payload, Int].from_codec(
        codec.try_clone(), storage
    )
    assert_true(again.has_equivalence())
    var context: Optional[ParseContext] = None
    again.validate_in_ref(value, context)
    var writer = JsonWriter.new(JsonWriterPolicy(128, 8), storage)
    again.write_json_ref(value, writer)
    var bytes = writer^.finish()
    assert_equal(String(StringSpan(unsafe_from_utf8=bytes.as_slice())), "6")
    var lifted = into_effect[_, DecodeEnvironment, EncodeEnvironment](codec^)
    var decoding = lifted.decode_once(2, storage)
    var decode_env = DecodeEnvironment(PreparedMemory(128, 16384))
    var encode_env = EncodeEnvironment(PreparedMemory(128, 16384))
    assert_equal(
        schema_success(decoding._unsafe_run_exit(decode_env)).number, 3
    )
    var fresh_decode = lifted.decode_with(FreshInput(4), storage)
    assert_equal(
        schema_success(fresh_decode._unsafe_run_exit(decode_env)).number, 5
    )
    assert_equal(
        schema_success(fresh_decode._unsafe_run_exit(decode_env)).number, 5
    )
    var fresh_encode = lifted.encode_with(FreshPayload(9), storage)
    assert_equal(schema_success(fresh_encode._unsafe_run_exit(encode_env)), 8)
    assert_equal(schema_success(fresh_encode._unsafe_run_exit(encode_env)), 8)
    var boxed_effect = BoxedCodec[
        Payload, Int, DecodeEnvironment, EncodeEnvironment
    ].from_codec(lifted.try_clone(), storage)
    var raw_decode = boxed_effect.decode_raw(7, None, storage)
    assert_equal(
        schema_success(raw_decode._unsafe_run_exit(decode_env)).number, 8
    )
    var raw_encode = boxed_effect.encode_raw(Payload(9), None, storage)
    assert_equal(schema_success(raw_encode._unsafe_run_exit(encode_env)), 8)
    var raw_validation = boxed_effect.validate_raw(Payload(1), None, storage)
    assert_equal(
        schema_success(raw_validation._unsafe_run_exit(encode_env)).number, 1
    )
    var raw_writer = JsonWriter.new(JsonWriterPolicy(128, 8), storage)
    var raw_writing = boxed_effect.write_raw(Payload(2), raw_writer^, storage)
    var completed_raw = schema_success(raw_writing._unsafe_run_exit(encode_env))
    assert_equal(
        String(StringSpan(unsafe_from_utf8=completed_raw^.finish().as_slice())),
        "2",
    )
    var prepared = PreparedEffectCodec[type_of(lifted)](lifted^)
    var construction = EffectConstruction[SchemaIssue, EncodeEnvironment](
        storage.try_clone(), schema_memory
    )
    var validating = prepared.validate(Payload(1), None, construction)
    assert_equal(
        schema_success(validating._unsafe_run_exit(encode_env)).number, 1
    )


def decode_json(
    var value: JsonValue, mut env: DecodeEnvironment
) -> BoundedExit[Payload, SchemaIssue, 0]:
    try:
        return .success(Payload(Int(value.as_i64())))
    except issue:
        return .failure(BoundedFailureReason[SchemaIssue, 0].expected(issue^))


def no_json_encoding(
    var value: Payload, mut env: EncodeEnvironment
) -> BoundedExit[JsonValue, SchemaIssue, 0]:
    return .failure(
        BoundedFailureReason[SchemaIssue, 0].expected(
            SchemaIssue(SchemaIssueKind.unsupported_representation)
        )
    )


@fieldwise_init
struct JsonDecode(
    Movable,
    def(
        var JsonValue, var Optional[ParseContext]
    ) -> Effect[Payload, SchemaIssue, DecodeEnvironment],
):
    var frames: PreparedMemory

    def __call__(
        self, var value: JsonValue, var context: Optional[ParseContext]
    ) -> Effect[Payload, SchemaIssue, DecodeEnvironment]:
        try:
            var memory = self.frames.try_clone()
            return Effect[
                Payload, SchemaIssue, DecodeEnvironment
            ].leaf_once_bounded[JsonValue, 0, decode_json, schema_memory](
                value^, memory
            )
        except error:
            return .refused(error^, schema_memory)


@fieldwise_init
struct JsonEncode(
    Movable,
    def(
        var Payload, var Optional[ParseContext]
    ) -> Effect[JsonValue, SchemaIssue, EncodeEnvironment],
):
    var frames: PreparedMemory

    def __call__(
        self, var value: Payload, var context: Optional[ParseContext]
    ) -> Effect[JsonValue, SchemaIssue, EncodeEnvironment]:
        try:
            var memory = self.frames.try_clone()
            return Effect[
                JsonValue, SchemaIssue, EncodeEnvironment
            ].leaf_once_bounded[Payload, 0, no_json_encoding, schema_memory](
                value^, memory
            )
        except error:
            return .refused(error^, schema_memory)


def one_way_view() raises:
    var storage = PreparedMemory(256, 16384)
    var metadata = SchemaAst.new(SchemaShape.opaque(), storage)
    var codec = CallbackCodec[
        Payload,
        JsonValue,
        DecodeEnvironment,
        EncodeEnvironment,
        JsonDecode,
        JsonEncode,
    ].with_context(
        metadata^,
        JsonDecode(storage.try_clone()),
        JsonEncode(storage.try_clone()),
        storage,
    )
    var view = as_effect_schema(codec^)
    var parser = JsonParser(storage)
    var input = parser.parse_unconfigured(String("31").as_bytes())
    var once = view.decode_once(input^, storage)
    var environment = DecodeEnvironment(PreparedMemory(256, 16384))
    assert_equal(schema_success(once._unsafe_run_exit(environment)).number, 31)
    var consumed = 0
    try:
        _ = once._unsafe_run_exit(environment).take()
    except reason:
        try:
            var issue = reason^.take_expected()
            consumed = issue.kind
        except other:
            raise Error("expected one-way input consumed schema issue")
    assert_equal(consumed, SchemaIssueKind.input_consumed)
    var policy = ParsePolicy(
        ParseLimits(1024, 8, 64, 16, 8),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var repeated = view.parse(String("17"), policy, storage)
    assert_equal(
        schema_success(repeated._unsafe_run_exit(environment)).number, 17
    )
    assert_equal(
        schema_success(repeated._unsafe_run_exit(environment)).number, 17
    )


@fieldwise_init
struct DomainDecode(
    Movable, def(var Int) -> Effect[Payload, Int, DecodeEnvironment]
):
    var frames: PreparedMemory

    def __call__(
        self, var value: Int
    ) -> Effect[Payload, Int, DecodeEnvironment]:
        try:
            var frames = self.frames.try_clone()
            return Effect[Payload, Int, DecodeEnvironment].from_result_once[
                memory
            ](.success(Payload(value)), frames)
        except error:
            return .refused(error^, memory)


@fieldwise_init
struct DomainEncode(
    Movable, def(var Payload) -> Effect[Int, Int, EncodeEnvironment]
):
    var frames: PreparedMemory

    def __call__(
        self, var value: Payload
    ) -> Effect[Int, Int, EncodeEnvironment]:
        try:
            var frames = self.frames.try_clone()
            return Effect[Int, Int, EncodeEnvironment].from_result_once[memory](
                .success(value.number), frames
            )
        except error:
            return .refused(error^, memory)


@fieldwise_init
struct DomainValidate(
    Movable, def(var Payload) -> Effect[Payload, Int, EncodeEnvironment]
):
    var frames: PreparedMemory

    def __call__(
        self, var value: Payload
    ) -> Effect[Payload, Int, EncodeEnvironment]:
        try:
            var frames = self.frames.try_clone()
            return Effect[Payload, Int, EncodeEnvironment].from_result_once[
                memory
            ](.success(value^), frames)
        except error:
            return .refused(error^, memory)


@fieldwise_init
struct PureAfter(Movable, def(var Payload) raises SchemaIssue -> View):
    var scale: Int

    def __call__(self, var value: Payload) raises SchemaIssue -> View:
        return View(value.number * self.scale)


@fieldwise_init
struct PureBefore(Movable, def(View) raises SchemaIssue -> Payload):
    var scale: Int

    def __call__(self, value: View) raises SchemaIssue -> Payload:
        return Payload(value.number // self.scale)


def owned_domain_and_transform() raises:
    var frames = PreparedMemory(128, 16384)
    var metadata = SchemaAst.new(SchemaShape.opaque(), frames)
    var domain = OwnedDomainCodec[
        Payload,
        Int,
        Int,
        DecodeEnvironment,
        EncodeEnvironment,
        DomainDecode,
        DomainEncode,
        DomainValidate,
    ].new(
        metadata.try_clone(),
        DomainDecode(frames.try_clone()),
        DomainEncode(frames.try_clone()),
        DomainValidate(frames.try_clone()),
        frames,
    )
    var d = DecodeEnvironment(frames.try_clone())
    var e = EncodeEnvironment(frames.try_clone())
    var dc = EffectConstruction[Int, DecodeEnvironment](
        frames.try_clone(), memory
    )
    var ec = EffectConstruction[Int, EncodeEnvironment](
        frames.try_clone(), memory
    )
    var decoded = domain.decode_once(21, dc)
    assert_equal(success(decoded._unsafe_run_exit(d)).number, 21)
    var encoded = domain.encode_once(Payload(22), ec)
    assert_equal(success(encoded._unsafe_run_exit(e)), 22)
    var validated = domain.validate_once(Payload(23), ec)
    assert_equal(success(validated._unsafe_run_exit(e)).number, 23)
    var transformed = TransformedCodec[
        Direction, View, PureAfter, PureBefore
    ].new(Direction(metadata^), PureAfter(2), PureBefore(2), frames)
    assert_equal(transformed.decode_unconfigured(3).number, 6)
    assert_equal(transformed.encode_unconfigured(View(8)), 4)
    transformed.validate_default_ref(View(10))
    var bare = Bare(Direction(SchemaAst.new(SchemaShape.opaque(), frames)))
    bare.validate_ref(Payload(3))
    var missing = 0
    try:
        bare.validate_default_ref(Payload(3))
    except issue:
        missing = issue.kind
    assert_equal(missing, SchemaIssueKind.missing_validator)


def schema_issue[
    A: Movable & Deinitable
](var result: Outcome[A, FailureReason[SchemaIssue]]) raises -> SchemaIssue:
    try:
        _ = result^.take()
    except reason:
        try:
            return reason^.take_expected()
        except unrelated:
            raise Error("expected schema issue")
    raise Error("expected schema failure")


def pure_effect_context_order() raises:
    var frames = PreparedMemory(256, 16384)
    var codec = into_effect[_, DecodeEnvironment, EncodeEnvironment](
        json_i64(frames)
    )
    var parser = JsonParser(frames)
    var policy = ParsePolicy(
        ParseLimits(1024, 8, 1, 16, 8),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var full_policy = SchemaPolicy(policy, 1, 1024, 32, 128)
    var context = ParseContext(full_policy, frames)
    var environment = DecodeEnvironment(PreparedMemory(256, 16384))
    var first = codec.decode_in(
        parser.parse_unconfigured(String("7").as_bytes()),
        context.try_clone(),
        frames,
    )
    assert_equal(schema_success(first._unsafe_run_exit(environment)), Int64(7))
    var exhausted = codec.decode_in(
        parser.parse_unconfigured(String("8").as_bytes()),
        context.try_clone(),
        frames,
    )
    var exhausted_issue = schema_issue(exhausted._unsafe_run_exit(environment))
    assert_equal(exhausted_issue.actual, 2)
    assert_equal(exhausted_issue.resource, SchemaResource.Steps)
    var representation_policy = ParsePolicy(
        ParseLimits(1024, 8, 32, 16, 8),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var representation = ParseContext(
        SchemaPolicy(representation_policy, 1, 1024, 32, 128), frames
    )
    var invalid = codec.decode_in(
        parser.parse_unconfigured(String("[1]").as_bytes()),
        representation^,
        frames,
    )
    var invalid_issue = schema_issue(invalid._unsafe_run_exit(environment))
    assert_equal(invalid_issue.resource, SchemaResource.JsonDepth)


def main() raises:
    no_context_constructors()
    pure_effect_context_order()
    owned_domain_and_transform()
    one_way_view()
    boxed_callbacks()
    pure_refinement()
    callback_directions()
    var controls = PreparedMemory(32, 8192)
    var direction = Direction(SchemaAst.new(SchemaShape.opaque(), controls))
    var codec = PreparedPureCodec[
        Direction, Int, DecodeEnvironment, EncodeEnvironment, Map
    ].new(direction^, Map(1000), controls)
    assert_true(codec.has_validator())
    assert_true(codec.has_default_validator())
    assert_true(not codec.has_writer())
    var decoding = EffectConstruction[Int, DecodeEnvironment](
        PreparedMemory(64, 16384), memory
    )
    var encoding = EffectConstruction[Int, EncodeEnvironment](
        PreparedMemory(64, 16384), memory
    )
    var decode_env = DecodeEnvironment(PreparedMemory(64, 16384))
    var encode_env = EncodeEnvironment(PreparedMemory(64, 16384))
    var decoded = codec.decode(42, None, decoding)
    var value = success(decoded._unsafe_run_exit(decode_env))
    assert_equal(value.number, 42)
    var encoded = codec.encode(value^, None, encoding)
    assert_equal(success(encoded._unsafe_run_exit(encode_env)), 42)
    var validated = codec.validate(Payload(7), None, encoding)
    var checked = success(validated._unsafe_run_exit(encode_env))
    assert_equal(checked.number, 7)
    var invalid = codec.decode(-1, None, decoding)
    var expected = 0
    try:
        _ = invalid._unsafe_run_exit(decode_env).take()
    except reason:
        expected = reason.visit(
            lambda (error: Int) -> Int: error,
            lambda (refusal: Refusal) -> Int: -1,
            lambda () -> Int: -2,
            lambda (provider: ProviderFailure) -> Int: -3,
            lambda (defect: Defect) -> Int: -4,
            lambda (details: Finalization[Int]) -> Int: -5,
        )
    assert_equal(expected, 1000 + SchemaIssueKind.invalid_value)
    var context: Optional[ParseContext] = None
    try:
        codec.validate_default_ref(Payload(3), context)
    except error:
        raise Error("expected default validation success")
