"""Typed configuration defaults, full validation and prepared value custody."""
from std.atomic import Atomic
from std.sys import size_of
from std.testing import assert_equal
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import (
    PreparedMemory,
    Region,
    RegionKey,
    SharedSlot,
    MemoryError,
)
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
    JsonValue,
)
from effect.schema.scalar import json_i64, json_f64
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.codec import PureCodec
from effect.schema.issue import SchemaIssue
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect import (
    Effect,
    prepared,
    HasMemory,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.schema.effect import HasSchema, into_effect
from effect.core.computation import Exit, _GraphState
from effect.core.outcome import (
    FailureReason,
    PrimaryOutcome,
    CleanupFailure,
    CleanupRecord,
    ReadyCleanup,
)
from effect.runtime.poll import RunContext
from effect.services.config import (
    ConfigPath,
    ConfigPathError,
    Config,
    EffectConfig,
    ConfigError,
    ConfigSource,
    HasConfigSource,
    MemoryConfigSource,
    PreparedMemoryConfigSource,
    PreparedMemoryConfigCapacity,
    PreparedConfig,
    ConfigErrorKind,
    PreparedConfigStore,
    HasPreparedConfigStore,
)


struct Docs:
    pass


struct Bytes:
    pass


struct Keys:
    pass


struct Paths:
    pass


@fieldwise_init
struct Environment(HasConfigSource, HasPreparedConfigStore, HasSchema):
    comptime Store = PreparedMemoryConfigSource[1, 1]
    comptime Source = MemoryConfigSource
    var storage: PreparedMemory
    var source: Self.Source
    var store: Self.Store
    var issues: PreparedBytePool
    var policy: ParsePolicy

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def config_source(ref self) -> ref[self] Self.Source:
        return self.source

    def schema_issues(ref self) -> ref[self] PreparedBytePool:
        return self.issues

    def schema_policy(self) -> ParsePolicy:
        return self.policy

    def prepared_config_store(ref self) -> ref[self] Self.Store:
        return self.store


@fieldwise_init
struct EncodeEnvironment(HasSchema):
    var storage: PreparedMemory
    var issues: PreparedBytePool
    var policy: ParsePolicy

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def schema_issues(ref self) -> ref[self] PreparedBytePool:
        return self.issues

    def schema_policy(self) -> ParsePolicy:
        return self.policy


@fieldwise_init
struct DefaultValue(Movable):
    var calls: SharedSlot[Atomic[Int64]]
    var value: Int64


def make_default(input: DefaultValue) -> Int64:
    _ = input.calls._unsafe_mut_pointer()[].fetch_add(1)
    return input.value


def schema_memory(error: MemoryError) -> SchemaIssue:
    return SchemaIssue.backing(error)


def effect_default(
    input: DefaultValue, mut env: Environment
) -> Effect[Int64, SchemaIssue, Environment]:
    var value = make_default(input)
    return Effect[Int64, SchemaIssue, Environment].succeed[
        on_memory=schema_memory
    ](value, env.memory())


def cleanup_default(
    unused: NoneType, mut env: Environment
) -> Effect[Int64, SchemaIssue, Environment]:
    # leaf_reason intentionally has no finite cleanup witness.
    return Effect[Int64, SchemaIssue, Environment].leaf_reason[
        NoneType, cleanup_failure, schema_memory
    ](None, env.memory())


def cleanup_failure(
    unused: NoneType, mut env: Environment
) -> Exit[Int64, SchemaIssue]:
    try:
        var first = env.memory().reserve[CleanupRecord[SchemaIssue]]()
        var second = env.memory().reserve[CleanupRecord[SchemaIssue]]()
        var report = Finalization[SchemaIssue](
            PrimaryOutcome[SchemaIssue].failed(
                SchemaIssue.backing(MemoryError(13))
            ),
            ReadyCleanup[SchemaIssue](
                first^,
                CleanupFailure[SchemaIssue].failure(
                    SchemaIssue.backing(MemoryError(17))
                ),
            ),
        )
        report.append_cleanup(
            ReadyCleanup[SchemaIssue](
                second^,
                CleanupFailure[SchemaIssue].failure(
                    SchemaIssue.backing(MemoryError(19))
                ),
            )
        )
        return Exit[Int64, SchemaIssue].failure(
            FailureReason[SchemaIssue].finalization_failed(report^)
        )
    except memory:
        return Exit[Int64, SchemaIssue].failure(
            FailureReason[SchemaIssue].refused(
                Refusal(memory.requested, memory.available, 0, memory.code)
            )
        )


def schema_failure_code(
    var failure: CleanupFailure[ConfigError[MemoryError]],
) raises -> Int:
    var error: ConfigError[MemoryError]
    try:
        error = failure^.into_reason().take_expected()
    except:
        raise Error("expected mapped schema failure")
    assert_equal(error.kind().code, ConfigErrorKind.invalid.code)
    assert_equal(error.path().value().segment(0).value(), StringSpan("port"))
    return error.issue().value().memory.value().code


@fieldwise_init
struct NoValidator[C: PureCodec](PureCodec):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    var inner: Self.C

    def decode(
        self, value: Self.Encoded, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        return self.inner.decode(value, context)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> Self.Encoded:
        return self.inner.encode(value, context)


def config_memory(error: MemoryError) -> ConfigError[MemoryError]:
    return ConfigError[MemoryError](kind=.storage, memory=error.copy())


def dsl_load[
    C: PureCodec
](var description: Config[C], mut environment: Environment) -> Effect[
    C.A, ConfigError[MemoryError], Environment
]:
    return description.load[Environment](environment.memory())


def make_float(input: Float64) -> Float64:
    return input


def make_int(input: Int64) -> Int64:
    return input


@fieldwise_init
struct SourceError(Movable):
    var code: Int


struct RefusingStore(PreparedConfigStore):
    comptime Error = SourceError

    def __init__(out self):
        pass

    def try_get(
        self, path: ConfigPath
    ) raises SourceError -> Optional[JsonValue]:
        raise SourceError(7)


@fieldwise_init
struct RefusingEnvironment(HasPreparedConfigStore):
    comptime Store = RefusingStore
    var store: RefusingStore

    def prepared_config_store(ref self) -> ref[self] RefusingStore:
        return self.store


def set_value(
    source: PreparedMemoryConfigSource[1, 1],
    path: ConfigPath,
    var value: JsonValue,
) raises -> Optional[JsonValue]:
    try:
        return source.try_set(path, value^).take()
    except:
        raise Error("unexpected prepared configuration set refusal")


def classify(var error: ConfigError[MemoryError]) -> Int:
    return error.kind().code


def on_memory(error: MemoryError) -> Int:
    return -error.code


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -100

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -200

    def defect(self, var reason: Defect) -> Int:
        return reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -400


def main() raises:
    var controls = PreparedMemory(48, 1024)
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 4, 256),
        PreparedMemory(12, 4096),
        controls,
        PreparedJsonParserCapacity(32, 1024, 8),
    )
    var buffers = PreparedBytePool(
        Region[Bytes](RegionKey[Bytes](), 4, size_of[ByteBuffer]()),
        PreparedMemory(4, 256),
        controls,
        256,
    )
    var writers = PreparedJsonWriterPool(buffers, PreparedMemory(8, 1024), 8)
    parser = parser^.with_writers(writers.try_clone())
    var policy = ParsePolicy(
        ParseLimits(1024, 8, 128, 8, 4),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var context = ParseContext(policy, buffers)
    var paths = PreparedBytePool(
        Region[Paths](RegionKey[Paths](), 3, size_of[ByteBuffer]()),
        PreparedMemory(3, 64),
        controls,
        64,
    )
    var states = PreparedMemory(1, 4096)
    var source = PreparedMemoryConfigSource[1, 1].prepare(
        states,
        Region[Keys](RegionKey[Keys](), 1, size_of[ByteBuffer]()),
        PreparedMemory(1, 16),
        controls,
        PreparedMemoryConfigCapacity(1, 1, 8),
    )
    var env = Environment(
        PreparedMemory(48, 4096),
        MemoryConfigSource(PreparedMemory(1, 4096), PreparedMemory(3, 4096)),
        source.try_clone(),
        buffers.try_clone(),
        policy,
    )
    var segments = Array[StaticString, 1](fill="port")
    var path = ConfigPath.prepare(Span(segments), paths, controls)
    assert_equal(path.count(), 1)
    assert_equal(path.try_clone() == path, True)
    var segment_count = 0
    for segment in path.segments():
        assert_equal(segment == "port", True)
        segment_count += 1
    assert_equal(segment_count, 1)
    var blank_segments: List[String] = [String("\u00a0")]
    var blank = False
    try:
        _ = ConfigPath(blank_segments^, controls)
    except error:
        blank = error.code == ConfigPathError.EmptySegment
    assert_equal(blank, True)
    assert_equal(
        PreparedMemoryConfigCapacity(1, 1, 8).demand[1, 1]().key_bytes, 8
    )
    assert_equal(path.segment(0).value(), StringSpan("port"))
    var long_segments = Array[StaticString, 1](fill="longer_than_budget")
    var long_path = ConfigPath.prepare(Span(long_segments), paths, controls)
    var signed = json_i64(parser, writers)
    var config = PreparedConfig(path.try_clone(), signed^, controls)
    var missing = 0
    try:
        _ = config.try_load(env, context)
    except error:
        missing = error.kind().code
        assert_equal(
            error.path().value().segment(0).value(), StringSpan("port")
        )
    assert_equal(missing, ConfigErrorKind.missing.code)
    var counts = (
        controls.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var defaulted = config^.with_default[DefaultValue, make_default](
        DefaultValue(counts.try_clone(), 99), controls
    )
    assert_equal(counts.value().load(), Int64(0))
    assert_equal(defaulted.try_load(env, context), Int64(99))
    assert_equal(counts.value().load(), Int64(1))
    var encoded = parser.parse(StringSpan("42").as_bytes(), context)
    _ = set_value(source, path, encoded^)
    assert_equal(defaulted.try_load(env, context), Int64(42))
    assert_equal(defaulted.try_load(source, context), Int64(42))
    assert_equal(counts.value().load(), Int64(1))
    var retained = source.try_get(path)
    var replacement = parser.parse(StringSpan("7").as_bytes(), context)
    var old = set_value(source, path, replacement^)
    assert_equal(old.value().as_i64(), Int64(42))
    assert_equal(retained.value().as_i64(), Int64(42))
    assert_equal(defaulted.try_load(env, context), Int64(7))
    _ = old^
    _ = retained^
    var null = parser.parse(StringSpan("null").as_bytes(), context)
    _ = set_value(source, path, null^)
    var invalid = 0
    try:
        _ = defaulted.try_load(env, context)
    except error:
        invalid = error.kind().code
        assert_equal(Bool(error.issue()), True)
    assert_equal(invalid, ConfigErrorKind.invalid.code)
    assert_equal(counts.value().load(), Int64(1))
    var refusal_kind = 0
    var refusing = RefusingEnvironment(RefusingStore())
    try:
        _ = defaulted.try_load(refusing, context)
    except error:
        refusal_kind = error.kind().code
        assert_equal(error.source_error().value().code, 7)
        assert_equal(String(error), String("Source"))
    assert_equal(refusal_kind, ConfigErrorKind.source.code)
    assert_equal(counts.value().load(), Int64(1))
    _ = source.remove(path)
    var value = parser.parse(StringSpan("81").as_bytes(), context)
    var refused = source.try_set(long_path, value^)
    var retry: Optional[JsonValue] = None
    var was_refused = False
    try:
        _ = refused^.take()
    except error:
        assert_equal(error.reason.code, MemoryError.ValueTooLarge)
        retry = error^.take_value()
        was_refused = True
    assert_equal(was_refused, True)
    assert_equal(retry.value().as_i64(), Int64(81))
    assert_equal(Bool(source.try_get(path)), False)
    _ = set_value(source, path, retry.take())
    assert_equal(defaulted.try_load(env, context), Int64(81))
    var construction = PreparedMemory(32, 4096)
    var pure = json_i64(parser, writers)
    comptime Pure = type_of(pure)
    var effect_config = Config(path.try_clone(), pure^, controls)
    var present = source.try_get(path)
    try:
        _ = env.source.set(path, present.take()).take()
    except:
        raise Error("unexpected ordinary source insertion refusal")
    for index in range(5):
        var components: List[String] = [String(index)]
        var extra_path = ConfigPath(components^, controls)
        var retained_value = source.try_get(path)
        try:
            _ = env.source.set(extra_path, retained_value.take()).take()
        except:
            raise Error("unexpected growing source admission refusal")
        assert_equal(env.source.try_get(extra_path).value().as_i64(), Int64(81))
    var loaded = effect_config.load[Environment](construction)
    var classified = loaded^.map_error[Int, classify, on_memory](construction)
    assert_equal(env.storage.usage().active, 0)
    assert_equal(classified.run(env, Errors()).take(), Int64(81))
    assert_equal(classified.run(env, Errors()).take(), Int64(81))
    assert_equal(env.storage.usage().active, 0)
    comptime dsl = prepared[factory=dsl_load[Pure], child_cleanup_bound=0]()
    var described = dsl.bind_input_once[config_memory](
        effect_config.try_clone(), construction
    )
    var dsl_checked = described^.map_error[Int, classify, on_memory](
        construction
    )
    assert_equal(dsl_checked.run(env, Errors()).take(), Int64(81))
    assert_equal(env.storage.usage().active, 0)
    var effectful_codec = into_effect[_, Environment, EncodeEnvironment](
        json_i64(parser, writers)
    )
    var description = EffectConfig(path.try_clone(), effectful_codec^, controls)
    var effectful = description.load[Environment](construction)
    var checked = effectful^.map_error[Int, classify, on_memory](construction)
    assert_equal(checked.run(env, Errors()).take(), Int64(81))
    assert_equal(checked.run(env, Errors()).take(), Int64(81))
    assert_equal(env.storage.usage().active, 0)
    _ = source.remove(path)
    _ = env.source.remove(path)
    var missing_kind = 0
    try:
        _ = classified.run(env, Errors()).take()
    except error:
        missing_kind = error
    assert_equal(missing_kind, ConfigErrorKind.missing.code)
    assert_equal(env.storage.usage().active, 0)
    var missing_effect = 0
    try:
        _ = checked.run(env, Errors()).take()
    except error:
        missing_effect = error
    assert_equal(missing_effect, ConfigErrorKind.missing.code)
    var default_effect = description^.with_default[
        DefaultValue, effect_default
    ](DefaultValue(counts.try_clone(), 101), controls)
    var default_recipe = default_effect.load[Environment](construction)
    var default_checked = default_recipe^.map_error[Int, classify, on_memory](
        construction
    )
    assert_equal(default_checked.run(env, Errors()).take(), Int64(101))
    assert_equal(default_checked.run(env, Errors()).take(), Int64(101))
    assert_equal(counts.value().load(), Int64(3))
    assert_equal(env.storage.usage().active, 0)
    var unknown_codec = into_effect[_, Environment, EncodeEnvironment](
        json_i64(parser, writers)
    )
    var unknown_config = EffectConfig(
        path.try_clone(), unknown_codec^, controls
    )
    var unknown_default = unknown_config^.with_default[
        NoneType, cleanup_default
    ](None, controls)
    var unknown_recipe = unknown_default.load[Environment](construction)
    var raw_state = _GraphState[Int64, ConfigError[MemoryError], Environment]()
    var run_context = RunContext()
    var raw: Optional[Exit[Int64, ConfigError[MemoryError]]] = None
    while not raw:
        raw = raw_state._unsafe_poll(unknown_recipe, env, run_context)
    var saw_chain = False
    try:
        _ = raw.take().take()
    except reason:
        try:
            _ = reason^.into_primary()
        except report:
            var primary, cleanups = report^._take_parts()
            var first = primary^.into_cleanup()
            assert_equal(schema_failure_code(first.take()), 13)
            var second = cleanups.pop()
            assert_equal(schema_failure_code(second.take()), 17)
            var third = cleanups.pop()
            assert_equal(schema_failure_code(third.take()), 19)
            assert_equal(cleanups.count(), 0)
            saw_chain = True
    assert_equal(saw_chain, True)
    assert_equal(env.storage.usage().active, 0)
    var unsupported = PreparedConfig(
        path.try_clone(), NoValidator(json_i64(parser, writers)), controls
    )
    var missing_validator = unsupported^.with_default[
        DefaultValue, make_default
    ](DefaultValue(counts.try_clone(), 9), controls)
    var rejected_default = False
    try:
        _ = missing_validator.try_load(env, context)
    except error:
        rejected_default = error.kind() == .invalid
    assert_equal(rejected_default, True)
    var replaced_default = defaulted^.with_default[Int64, make_int](
        13, controls
    )
    assert_equal(replaced_default.try_load(env, context), Int64(13))
    var floating = PreparedConfig(
        path.try_clone(), json_f64(parser, writers), controls
    )
    var bad_default = floating^.with_default[Float64, make_float](
        Float64(1.0) / Float64(0.0), controls
    )
    try:
        _ = bad_default.try_load(env, context)
    except error:
        invalid = error.kind().code
    assert_equal(invalid, ConfigErrorKind.invalid.code)
    print(
        "config: prepared keys, owned values, missing-only validated defaults"
        " and typed source errors: PASS"
    )
