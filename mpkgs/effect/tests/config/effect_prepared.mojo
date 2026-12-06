"""Prepared Config: genuine owned codec, source-selected errors and missing-only defaults."""
from effect.services.config import (
    ConfigPath,
    ConfigError,
    PreparedMemoryConfigSource,
    PreparedMemoryConfigCapacity,
    PreparedConfigStore,
    HasPreparedConfigSource,
)
from effect.services.prepared_config import (
    PreparedEffectConfig,
    PreparedConfigStoreSource,
)
from effect.schema.prepared_codec import PreparedCodec
from effect.schema.codec import ReusablePureCodec, ValidatingCodec
from effect.schema.ast import HasSchemaAst, SchemaAst
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaPolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.context_pool import (
    PreparedParseContextPool,
    PreparedParseContextCapacity,
)
from effect.schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
from effect.schema.issue import SchemaIssue
from effect.schema.json import (
    JsonValue,
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
)
from effect.schema.scalar import json_i64
from effect.schema.writer import PreparedJsonWriterPool
from effect.encoding.bytes import ByteBuffer, PreparedBytePool
from effect.scope.finalization import ensuring
from effect.core.computation import Effect, EffectConstruction, HasMemory, Exit
from effect.core.outcome import (
    FailureReason,
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Region,
    RegionKey,
    MemoryError,
    SharedSlot,
)
from std.builtin.rebind import rebind_var
from std.atomic import Atomic
from std.sys import size_of
from std.testing import assert_equal


struct Docs:
    pass


struct Bytes:
    pass


struct Keys:
    pass


struct Roots:
    pass


struct Paths:
    pass


@fieldwise_init
struct CountingStore(PreparedConfigStore):
    comptime Error = MemoryError
    var store: PreparedMemoryConfigSource[1, 1]
    var calls: SharedSlot[Atomic[Int64]]
    var refuse: Bool

    def try_get(
        self, path: ConfigPath
    ) raises MemoryError -> Optional[JsonValue]:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(1)
        if self.refuse:
            raise MemoryError(MemoryError.Closed)
        return self.store.try_get(path)


def source_error(prefix: Int, var error: ConfigError[MemoryError]) -> Int:
    return prefix + error.kind().code


def metadata_error(prefix: Int, var error: ConfigError[MemoryError]) -> Int:
    return prefix + error.kind().code


comptime Source = PreparedConfigStoreSource[
    CountingStore, Int, Int, source_error
]


@fieldwise_init
struct Environment(HasMemory, HasPreparedConfigSource):
    comptime PreparedSource = Source
    var frames: PreparedMemory
    var source: Source

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def prepared_config_source(ref self) -> ref[self] Source:
        return self.source


@fieldwise_init
struct EncodeOnly(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct OwnedNumber(Movable):
    var value: Int64


@fieldwise_init
struct CodecInput[C: ReusablePureCodec, T: Movable & Deinitable](Movable):
    var codec: Self.C
    var context: Optional[ParseContext]
    var value: Self.T

    def take_parts(
        deinit self,
    ) -> Tuple[Self.C, Optional[ParseContext], Self.T]:
        return self.codec^, self.context^, self.value^


def decode[
    C: ReusablePureCodec
](var input: CodecInput[C, JsonValue], mut environment: Environment) -> Exit[
    OwnedNumber, Int
]:
    var codec, context, value = input^.take_parts()
    comptime assert C.A == Int64 and C.Encoded == JsonValue
    try:
        var json = rebind_var[C.Encoded](value^)
        var decoded = codec.decode(json, context.value())
        var exact = rebind_var[Int64](decoded^)
        return Exit[OwnedNumber, Int].success(OwnedNumber(exact))
    except issue:
        return Exit[OwnedNumber, Int].failure(
            FailureReason[Int].expected(900 + issue.kind)
        )


def encode[
    C: ReusablePureCodec
](var input: CodecInput[C, OwnedNumber], mut environment: EncodeOnly) -> Exit[
    JsonValue, Int
]:
    var codec, context, value = input^.take_parts()
    comptime assert C.A == Int64 and C.Encoded == JsonValue
    try:
        var number = value.value
        var exact = rebind_var[C.A](number)
        var encoded = codec.encode(exact, context.value())
        return Exit[JsonValue, Int].success(rebind_var[JsonValue](encoded^))
    except issue:
        return Exit[JsonValue, Int].failure(
            FailureReason[Int].expected(900 + issue.kind)
        )


@fieldwise_init
struct OwnedCodec[C: ReusablePureCodec & ValidatingCodec & HasSchemaAst](
    PreparedCodec
):
    comptime A = OwnedNumber
    comptime Encoded = JsonValue
    comptime Error = Int
    comptime DecodeEnv = Environment
    comptime EncodeEnv = EncodeOnly
    var inner: Self.C
    var validator: Bool
    var cleanup: Bool

    def ast(ref self) -> ref[self] SchemaAst:
        return self.inner.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.inner.try_clone(), self.validator, self.cleanup)

    def map_schema_issue(self, var issue: SchemaIssue) -> Int:
        return 900 + issue.kind

    def has_default_validator(self) -> Bool:
        return self.validator

    def validate_default_ref(
        self, value: OwnedNumber, mut context: Optional[ParseContext]
    ) raises Int:
        if not self.validator:
            raise 914
        comptime assert Self.C.A == Int64
        try:
            var number = value.value
            var exact = rebind_var[Self.C.A](number)
            self.inner.validate(exact, context.value())
        except issue:
            raise 900 + issue.kind

    def decode(
        self,
        var value: JsonValue,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Int, Environment],
    ) -> Effect[OwnedNumber, Int, Environment]:
        try:
            var capture = CodecInput(self.inner.try_clone(), context^, value^)
            var body = Effect[
                OwnedNumber, Int, Environment
            ].leaf_once_reason_with_storage[
                CodecInput[Self.C, JsonValue], decode[Self.C]
            ](
                construction, capture^
            )
            if self.cleanup:
                var memory = construction.memory().try_clone()
                var finalizer = Effect[NoneType, Int, Environment].fail[
                    on_memory=capacity
                ](16, memory)
                return ensuring[OwnedNumber, Int, Environment, capacity](
                    body^, finalizer^, memory
                )
            return body^
        except error:
            return Effect[OwnedNumber, Int, Environment].construction_refused(
                construction, error^
            )

    def encode(
        self,
        var value: OwnedNumber,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Int, EncodeOnly],
    ) -> Effect[JsonValue, Int, EncodeOnly]:
        try:
            var capture = CodecInput(self.inner.try_clone(), context^, value^)
            return Effect[
                JsonValue, Int, EncodeOnly
            ].leaf_once_reason_with_storage[
                CodecInput[Self.C, OwnedNumber], encode[Self.C]
            ](
                construction, capture^
            )
        except error:
            return Effect[JsonValue, Int, EncodeOnly].construction_refused(
                construction, error^
            )


def capacity(error: MemoryError) -> Int:
    return -error.code


def identity(var value: OwnedNumber) -> OwnedNumber:
    return value^


def default_value(
    calls: SharedSlot[Atomic[Int64]],
    construction: EffectConstruction[Int, Environment],
) -> Effect[OwnedNumber, Int, Environment]:
    _ = calls._unsafe_mut_pointer()[].fetch_add(1)
    return Effect[OwnedNumber, Int, Environment].sync_once_with_storage[
        OwnedNumber, identity
    ](construction, OwnedNumber(101))


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var error: Refusal) -> Int:
        return -error.code

    def interruption(self) -> Int:
        return -100

    def provider_failure(self, error: ProviderFailure) -> Int:
        return -200

    def defect(self, var error: Defect) -> Int:
        return error.code

    def finalization(self, var error: Finalization[Int]) -> Int:
        var primary = error.primary.visit[Int](
            lambda () -> Int: 0,
            lambda (value: Int) -> Int: value,
            lambda (value: Defect) -> Int: -300,
            lambda () -> Int: -100,
            lambda (value: Refusal) -> Int: -value.code,
            lambda (value: ProviderFailure) -> Int: -200,
        )
        return 10000 * error.cleanups.count() + primary


def code(var result: Outcome[OwnedNumber, Int]) -> Int:
    try:
        _ = result^.take()
    except error:
        return error
    return 0


def main() raises:
    var controls = PreparedMemory(48, 2048)
    var buffers = PreparedBytePool(
        Region[Bytes](RegionKey[Bytes](), 4, size_of[ByteBuffer]()),
        PreparedMemory(4, 256),
        controls,
        256,
    )
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 3, 256),
        PreparedMemory(9, 4096),
        controls,
        PreparedJsonParserCapacity(32, 1024, 8),
    )
    var writer = PreparedJsonWriterPool(buffers, PreparedMemory(8, 1024), 8)
    parser = parser^.with_writers(writer.try_clone())
    var parse_policy = ParsePolicy(
        ParseLimits(1024, 8, 64, 8, 4),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var policy = SchemaPolicy(parse_policy, 8, 128, 32, 128)
    var parse = ParseContext(parse_policy, buffers)
    var keys = PreparedBytePool(
        Region[Keys](RegionKey[Keys](), 1, size_of[ByteBuffer]()),
        PreparedMemory(1, 16),
        controls,
        16,
    )
    var store = PreparedMemoryConfigSource[1, 1](
        PreparedMemory(1, 4096), keys^, PreparedMemoryConfigCapacity(1, 1, 16)
    )
    var names: List[String] = [String("port")]
    var path = ConfigPath(names^, controls)
    var lookups = (
        controls.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var defaults = (
        controls.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var selected = Source(
        CountingStore(store.try_clone(), lookups.try_clone(), False),
        800,
        controls,
    )
    var environment = Environment(
        PreparedMemory(64, 4096), selected.try_clone()
    )
    var validation_capacity = PreparedJsonValidationCapacity(1, 8)
    var validation_plan = MemoryPlan(validation_capacity.storage_bytes())
    var validation = PreparedJsonValidationPool.prepare(
        validation_plan, validation_capacity, writer
    )
    var contexts = PreparedParseContextPool.prepare(
        Region[Roots](RegionKey[Roots](), 1, 256),
        Region[Paths](RegionKey[Paths](), 2, 256),
        PreparedMemory(2, 1024),
        buffers,
        PreparedParseContextCapacity(1, 2, 4),
    ).with_json_validation(validation^)
    var codec = OwnedCodec(json_i64(parser, writer), True, False)
    comptime C = type_of(codec)
    var description = PreparedEffectConfig[
        C, Environment, Int, metadata_error
    ].new_mapped(
        path.try_clone(), codec^, contexts.try_clone(), policy, 700, controls
    )
    var construction = EffectConstruction[Int, Environment](
        PreparedMemory(32, 4096), capacity
    )
    var recipe = description.load(construction)
    assert_equal(lookups.value().load(), Int64(0))
    assert_equal(code(recipe.run(environment, Errors())), 701)
    var value = parser.parse(StringSpan("42").as_bytes(), parse)
    try:
        _ = store.try_set(path, value^).take()
    except:
        raise Error("unexpected value admission failure")
    var held = contexts.try_context(policy)
    var before = lookups.value().load()
    assert_equal(code(recipe.run(environment, Errors())), 702)
    assert_equal(lookups.value().load(), before)
    _ = held^
    var output = recipe.run(environment, Errors()).take()
    assert_equal(output.value, Int64(42))
    _ = output^
    var repeated = recipe.run(environment, Errors()).take()
    assert_equal(repeated.value, Int64(42))
    _ = repeated^
    assert_equal(environment.frames.usage().active, 0)
    _ = store.remove(path)
    var defaulted = description^.with_default[
        SharedSlot[Atomic[Int64]], default_value
    ](defaults.try_clone(), controls)
    var default_recipe = defaulted.load(construction)
    assert_equal(defaults.value().load(), Int64(0))
    var default_result = default_recipe.run(environment, Errors()).take()
    assert_equal(default_result.value, Int64(101))
    _ = default_result^
    assert_equal(defaults.value().load(), Int64(1))
    var invalid = parser.parse(StringSpan("null").as_bytes(), parse)
    try:
        _ = store.try_set(path, invalid^).take()
    except:
        raise Error("unexpected null admission failure")
    assert_equal(code(default_recipe.run(environment, Errors())), 902)
    assert_equal(defaults.value().load(), Int64(1))
    assert_equal(environment.frames.usage().active, 0)
    _ = store.remove(path)
    var no_witness = OwnedCodec(json_i64(parser, writer), False, False)
    var unsupported = PreparedEffectConfig[C, Environment, Int, metadata_error](
        path.try_clone(),
        no_witness^,
        contexts.try_clone(),
        policy,
        700,
        controls,
    )
    var unsupported_default = unsupported^.with_default[
        SharedSlot[Atomic[Int64]], default_value
    ](defaults.try_clone(), controls)
    var unsupported_recipe = unsupported_default.load(construction)
    assert_equal(code(unsupported_recipe.run(environment, Errors())), 914)
    assert_equal(defaults.value().load(), Int64(2))
    var null_again = parser.parse(StringSpan("null").as_bytes(), parse)
    try:
        _ = store.try_set(path, null_again^).take()
    except:
        raise Error("unexpected cleanup input admission failure")
    var cleaning_codec = OwnedCodec(json_i64(parser, writer), True, True)
    var cleaning = PreparedEffectConfig[C, Environment, Int, metadata_error](
        path.try_clone(),
        cleaning_codec^,
        contexts.try_clone(),
        policy,
        700,
        controls,
    )
    var cleaning_recipe = cleaning.load(construction)
    assert_equal(code(cleaning_recipe.run(environment, Errors())), 10902)
    assert_equal(environment.frames.usage().active, 0)
    environment.source = Source(
        CountingStore(store.try_clone(), lookups.try_clone(), True),
        800,
        controls,
    )
    assert_equal(code(recipe.run(environment, Errors())), 803)
    assert_equal(defaults.value().load(), Int64(2))
    print(
        "prepared effect config: selected root errors, move-only codec/default,"
        " independent D/E, pool refusal and reuse: PASS"
    )
