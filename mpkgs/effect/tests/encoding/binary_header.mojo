from frame import make_pool
from effect.encoding.schema_binary import (
    BinaryIdentity,
    BinaryLimits,
    BinaryError,
    encode_header,
    decode_header,
    SchemaBinary,
    PreparedBinaryTraversalPool,
    PreparedBinaryTraversalCapacity,
)
from effect.encoding.owned import EncodingBytes
from effect.encoding.schema_binary.bank import (
    PreparedBinaryUnionPool,
    PreparedBinaryUnionCapacity,
)
from effect.encoding.schema_binary.prepared_codec import (
    PreparedBinaryCodec,
    PreparedBinaryCodecResources,
)
from effect.encoding.schema_binary.numeric import format_number
from std.collections.string import StringSpan
from effect.schema.prepared_codec import PreparedCodec
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    Defect,
    LibraryDefect,
    ProviderFailure,
    Finalization,
)
from effect.memory.admission import BoundedExit
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from effect.schema.ast import (
    SchemaAst,
    SchemaShape,
    SchemaProperty,
    PrimitiveShape,
)
from effect.memory.buffer import PreparedValues
from effect.schema.prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArrayCapacity,
)
from effect.memory.storage import SharedSlot
from std.atomic import Atomic
from effect.schema.json import (
    JsonValue,
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
)
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.issue import SchemaIssue
from effect.schema.issue import IssueSegment
from effect.schema.issue_memory import PreparedIssueMemory
from effect.schema.scalar import json_i64
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.effect import HasSchema, Codec, into_effect
from effect.schema.ast import HasSchemaAst
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.core.computation import Exit
from effect.core.outcome import (
    FailureReason,
    PrimaryOutcome,
    CleanupRecord,
    ReadyCleanup,
    CleanupFailure,
)
from std.testing import assert_equal


struct Docs:
    pass


struct Traversals:
    pass


struct ErrorVectors:
    pass


struct DropVectors:
    pass


struct UnionBanks:
    pass


struct CodecDocs:
    pass


struct DiagnosticPaths:
    pass


struct DiagnosticRecords:
    pass


struct ObjectBytes:
    pass


@fieldwise_init
struct CodecEnvironment(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct OrdinaryEnvironment(HasSchema):
    var storage: PreparedMemory
    var issues: PreparedBytePool
    var policy: ParsePolicy

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def schema_issues(ref self) -> ref[self] PreparedBytePool:
        return self.issues

    def schema_policy(self) -> ParsePolicy:
        return self.policy


def issue_code(error: BinaryError) -> Int:
    return error.issue.value().kind if error.issue else error.code


def successful() -> Int:
    return 0


def defect_code(error: Defect) -> Int:
    return error.code


def interrupted() -> Int:
    return -1


def refusal_code(error: Refusal) -> Int:
    return error.code


def provider_code(error: ProviderFailure) -> Int:
    return error.code


def capacity(error: MemoryError) -> Int:
    return -error.code


def identity_value(
    var value: JsonValue, mut environment: CodecEnvironment
) -> BoundedExit[JsonValue, Int, 0]:
    return BoundedExit[JsonValue, Int, 0].success(value^)


def root_identity(
    var value: JsonValue, mut environment: CodecEnvironment
) -> BoundedExit[JsonValue, BinaryError, 0]:
    return BoundedExit[JsonValue, BinaryError, 0].success(value^)


@fieldwise_init
struct RootCodec(PreparedCodec):
    comptime A = JsonValue
    comptime Encoded = JsonValue
    comptime Error = BinaryError
    comptime DecodeEnv = CodecEnvironment
    comptime EncodeEnv = CodecEnvironment
    var schema: SchemaAst

    def ast(ref self) -> ref[self] SchemaAst:
        return self.schema

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.schema.try_clone())

    def map_schema_issue(self, var issue: SchemaIssue) -> BinaryError:
        return BinaryError.schema(issue^)

    def decode(
        self,
        var value: JsonValue,
        var context: Optional[ParseContext],
        construction: EffectConstruction[BinaryError, CodecEnvironment],
    ) -> Effect[JsonValue, BinaryError, CodecEnvironment]:
        return Effect[
            JsonValue, BinaryError, CodecEnvironment
        ].leaf_once_bounded_with_storage[JsonValue, 0, root_identity](
            construction, value^
        )

    def encode(
        self,
        var value: JsonValue,
        var context: Optional[ParseContext],
        construction: EffectConstruction[BinaryError, CodecEnvironment],
    ) -> Effect[JsonValue, BinaryError, CodecEnvironment]:
        return Effect[
            JsonValue, BinaryError, CodecEnvironment
        ].leaf_once_bounded_with_storage[JsonValue, 0, root_identity](
            construction, value^
        )


def root_capacity(error: MemoryError) -> BinaryError:
    return BinaryError.backing(error)


def schema_capacity(error: MemoryError) -> SchemaIssue:
    return SchemaIssue.backing(error)


def report_failure[
    C: Codec & HasSchemaAst
](var value: C.Encoded, mut environment: C.DecodeEnv) -> Exit[C.A, SchemaIssue]:
    try:
        var first = environment.memory().reserve[CleanupRecord[SchemaIssue]]()
        var second = environment.memory().reserve[CleanupRecord[SchemaIssue]]()
        var report = Finalization[SchemaIssue](
            PrimaryOutcome[SchemaIssue].failed(SchemaIssue(13)),
            ReadyCleanup[SchemaIssue](
                first^, CleanupFailure[SchemaIssue].failure(SchemaIssue(17))
            ),
        )
        report.append_cleanup(
            ReadyCleanup[SchemaIssue](
                second^, CleanupFailure[SchemaIssue].failure(SchemaIssue(19))
            )
        )
        return Exit[C.A, SchemaIssue].failure(
            FailureReason[SchemaIssue].finalization_failed(report^)
        )
    except error:
        return Exit[C.A, SchemaIssue].failure(
            FailureReason[SchemaIssue].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


@fieldwise_init
struct ReportingCodec[C: Codec & HasSchemaAst](Codec, HasSchemaAst):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var inner: Self.C

    def ast(ref self) -> ref[self] SchemaAst:
        return self.inner.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.inner.try_clone())

    def decode(
        self, var value: Self.Encoded, mut memory: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        var construction: EffectConstruction[SchemaIssue, Self.DecodeEnv]
        try:
            construction = EffectConstruction[
                SchemaIssue, Self.DecodeEnv
            ].from_pool(memory, schema_capacity)
        except error:
            return Effect[Self.A, SchemaIssue, Self.DecodeEnv].refused(
                error^, schema_capacity
            )
        return Effect[
            Self.A, SchemaIssue, Self.DecodeEnv
        ].leaf_once_reason_with_storage[Self.Encoded, report_failure[Self.C]](
            construction, value^
        )

    def encode(
        self, var value: Self.A, mut memory: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return self.inner.encode_once(value^, memory)


struct RootErrors(FailurePolicy):
    comptime E = BinaryError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> BinaryError:
        return BinaryError.backing(MemoryError(reason.code))

    def interruption(self) -> BinaryError:
        return BinaryError(201)

    def defect(self, var reason: Defect) -> BinaryError:
        return BinaryError(400 + reason.code)

    def provider_failure(self, reason: ProviderFailure) -> BinaryError:
        return BinaryError(301)

    def finalization(
        self, var reason: Finalization[BinaryError]
    ) -> BinaryError:
        var total = reason.primary.visit[Int](
            successful,
            issue_code,
            defect_code,
            interrupted,
            refusal_code,
            provider_code,
        )
        while reason.cleanups.count():
            var cleanup = reason.cleanups.pop()
            total += cleanup.take().visit[Int](
                issue_code,
                defect_code,
                interrupted,
                refusal_code,
                provider_code,
            )
        return BinaryError(501, actual=UInt64(total))


@fieldwise_init
struct IdentityCodec(PreparedCodec):
    comptime A = JsonValue
    comptime Encoded = JsonValue
    comptime Error = Int
    comptime DecodeEnv = CodecEnvironment
    comptime EncodeEnv = CodecEnvironment
    var schema: SchemaAst
    var calls: SharedSlot[Atomic[Int64]]

    def ast(ref self) -> ref[self] SchemaAst:
        return self.schema

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.schema.try_clone(), self.calls.try_clone())

    def map_schema_issue(self, var issue: SchemaIssue) -> Int:
        return 900 + issue.kind

    def decode(
        self,
        var value: JsonValue,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Int, CodecEnvironment],
    ) -> Effect[JsonValue, Int, CodecEnvironment]:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(Int64(1))
        return Effect[
            JsonValue, Int, CodecEnvironment
        ].leaf_once_bounded_with_storage[JsonValue, 0, identity_value](
            construction, value^
        )

    def encode(
        self,
        var value: JsonValue,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Int, CodecEnvironment],
    ) -> Effect[JsonValue, Int, CodecEnvironment]:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(Int64(1))
        return Effect[
            JsonValue, Int, CodecEnvironment
        ].leaf_once_bounded_with_storage[JsonValue, 0, identity_value](
            construction, value^
        )


@fieldwise_init
struct BinaryMapper(Movable):
    var calls: SharedSlot[Atomic[Int64]]

    def __call__(self, var error: BinaryError) -> Int:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(Int64(1))
        return 700 + error.code


struct CodecErrors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return 201

    def defect(self, var reason: Defect) -> Int:
        return 400 + reason.code

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return 301

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return 501


@fieldwise_init
struct DropProbe(Movable):
    var frames: PreparedMemory
    var count: SharedSlot[Atomic[Int64]]

    def __deinit__(deinit self):
        try:
            var nested = self.frames.reserve[Int]().initialize(7)
            _ = self.count._unsafe_mut_pointer()[].fetch_add(Int64(1))
            _ = nested^
        except:
            _ = self.count._unsafe_mut_pointer()[].fetch_add(Int64(-100))
        _ = self.frames^
        _ = self.count^


def main() raises:
    var pool = make_pool()
    var controls = PreparedMemory(3, 256)
    var text = String("service")
    var name = pool.checkout()
    name.extend(text.as_bytes())
    var identity = BinaryIdentity(name^.share(controls), UInt64(3))
    var output = pool.checkout()
    var limits = BinaryLimits(64, 8, 32, 8, 64)
    encode_header(identity, output, limits)
    assert_equal(len(output), 24)
    assert_equal(output.as_span()[0], UInt8(1))
    assert_equal(output.as_span()[8], UInt8(3))
    assert_equal(output.as_span()[16], UInt8(7))
    assert_equal(decode_header(output.as_span(), identity, limits), 24)
    var code = 0
    try:
        _ = decode_header(output.as_span()[:8], identity, limits)
    except failure:
        code = failure.code
        assert_equal(failure.offset, 1)
        assert_equal(failure.needed, 8)
    assert_equal(code, BinaryError.truncated)
    var other = BinaryIdentity(identity._name.try_clone(), UInt64(4))
    var mismatch = 0
    try:
        _ = decode_header(output.as_span(), other, limits)
    except failure:
        mismatch = failure.code
        assert_equal(failure.expected, UInt64(4))
        assert_equal(failure.actual, UInt64(3))
    assert_equal(mismatch, BinaryError.schema_version_mismatch)
    var parser_controls = PreparedMemory(4, 512)
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 1, 256),
        PreparedMemory(3, 4096),
        parser_controls,
        PreparedJsonParserCapacity(32, 128, 8),
    )
    var parser_writers = PreparedJsonWriterPool(
        make_pool(), PreparedMemory(8, 1024), 8
    )
    parser = parser^.with_writers(parser_writers.try_clone())
    var context_memory = PreparedMemory(16, 256)
    var context = ParseContext(
        ParsePolicy(
            ParseLimits(128, 8, 32, 8, 4),
            SchemaErrorMode.first(),
            UnknownFields.reject(),
            DuplicateFields.reject(),
        ),
        pool,
        context_memory,
    )
    var input = String('[1,true,"x"]')
    var value = parser.parse(input.as_bytes(), context)
    var ast_memory = PreparedMemory(24, 2048)
    var binary = SchemaBinary.new(
        SchemaAst.primitive(PrimitiveShape.any, ast_memory),
        identity.try_clone(),
        limits,
    )
    var encoded = binary.encode_json(value, PreparedMemory(16, 8192))
    assert_equal(len(encoded), 53)
    assert_equal(encoded.as_slice()[24], UInt8(7))
    assert_equal(encoded.as_slice()[32], UInt8(3))
    assert_equal(encoded.as_slice()[33], UInt8(3))
    assert_equal(encoded.as_slice()[42], UInt8(2))
    assert_equal(encoded.as_slice()[43], UInt8(6))
    assert_equal(encoded.as_slice()[52], UInt8(120))
    _ = value^
    var work = PreparedMemory(16, 8192)
    var decoded = binary.decode_json(
        encoded.as_slice(), work, parser, context.policy
    )
    assert_equal(decoded.child(0).as_i64(), Int64(1))
    assert_equal(decoded.child(1).as_bool(), True)
    var string_value = decoded.child(2).as_string()
    assert_equal(string_value.as_span()[0], UInt8(120))
    _ = string_value^
    _ = decoded^
    var trailing = EncodingBytes(work)
    trailing.extend(encoded.as_slice())
    trailing.append(UInt8(0))
    try:
        _ = binary.decode_json(
            trailing.as_slice(), work, parser, context.policy
        )
    except failure:
        code = failure.code
        assert_equal(failure.offset, 53)
    assert_equal(code, BinaryError.trailing_bytes)
    var traversal = PreparedBinaryTraversalPool.prepare(
        Region[Traversals](RegionKey[Traversals](), 1, 256),
        PreparedMemory(1, 16384),
        PreparedMemory(1, 512),
        PreparedBinaryTraversalCapacity(1, 16),
    )
    var held = traversal.reserve()
    var copied = binary.try_clone()
    var prepared = copied^.with_traversal_pool(traversal.try_clone())
    try:
        _ = prepared.decode_prepared(
            encoded.as_slice(), work, parser, context.policy
        )
    except failure:
        code = failure.code
        assert_equal(failure.memory.value().code, MemoryError.NoSlot)
    assert_equal(code, BinaryError.memory_refused)
    _ = held^
    var managed = prepared.decode_prepared(
        encoded.as_slice(), work, parser, context.policy
    )
    assert_equal(managed.child(0).as_i64(), Int64(1))
    var before = len(output)
    try:
        prepared.encode_prepared_into(managed, output, work)
    except failure:
        code = failure.code
    assert_equal(code, BinaryError.memory_refused)
    assert_equal(len(output), before)
    _ = managed^
    var alternatives = PreparedValues[SchemaProperty](ast_memory, 2)
    alternatives.append(
        SchemaProperty.child(
            SchemaAst.primitive(PrimitiveShape.null, ast_memory)
        )
    )
    alternatives.append(
        SchemaProperty.child(
            SchemaAst.primitive(PrimitiveShape.boolean, ast_memory)
        )
    )
    var sum_schema = SchemaBinary.new(
        SchemaAst.new(SchemaShape.sum(alternatives^), ast_memory),
        identity.try_clone(),
        limits,
    )
    var fresh = context.fresh()
    var boolean_text = String("true")
    var boolean = parser.parse(boolean_text.as_bytes(), fresh)
    var union_bytes = sum_schema.encode_json(boolean, work)
    assert_equal(len(union_bytes), 33)
    assert_equal(union_bytes.as_slice()[31], UInt8(1))
    assert_equal(union_bytes.as_slice()[32], UInt8(1))
    _ = boolean^
    var restored = sum_schema.decode_json(
        union_bytes.as_slice(), work, parser, context.policy
    )
    assert_equal(restored.as_bool(), True)
    _ = restored^
    var number_text = String("1")
    var number_context = context.fresh()
    var number = parser.parse(number_text.as_bytes(), number_context)
    try:
        _ = sum_schema.encode_json(number, work)
    except failure:
        code = failure.code
        assert_equal(len(failure.failures.value()), 2)
        assert_equal(
            failure.failures.value().get(0).code, BinaryError.schema_failed
        )
        assert_equal(
            failure.failures.value().get(1).code, BinaryError.schema_failed
        )
    assert_equal(code, BinaryError.no_union_variant)
    var error_capacity = PreparedJsonArrayCapacity(2, 2)
    var error_demand = error_capacity.demand[BinaryError]()
    var error_frames = PreparedMemory(2, error_demand.frame_layout.size())
    var error_arrays = PreparedJsonArrayPool[BinaryError].prepare(
        Region[ErrorVectors](RegionKey[ErrorVectors](), 2, 256),
        PreparedMemory(2, 8192),
        error_capacity,
        error_frames,
    )
    var builder = error_arrays.reserve_shared()
    builder.append(BinaryError(BinaryError.invalid_number))
    var frozen = builder^.publish()
    var alias = frozen.try_clone()
    _ = frozen^
    assert_equal(error_frames.usage().active, 1)
    assert_equal(alias.as_slice()[0].code, BinaryError.invalid_number)
    var visited = 0
    for reference in alias.iter():
        assert_equal(reference[].code, BinaryError.invalid_number)
        visited += 1
    assert_equal(visited, 1)
    var second_builder = error_arrays.reserve_shared()
    var refusal = 0
    try:
        _ = error_arrays.reserve_shared()
    except error:
        refusal = error.code
    assert_equal(refusal, MemoryError.NoSlot)
    _ = second_builder^
    _ = alias^
    assert_equal(error_frames.usage().active, 0)
    var banks = PreparedBinaryUnionPool.prepare(
        Region[UnionBanks](RegionKey[UnionBanks](), 1, 256),
        PreparedMemory(1, 4096),
        PreparedMemory(1, 256),
        PreparedMemory(1, 256),
        PreparedBinaryUnionCapacity(1, 2),
    )
    var bank = banks.admit(error_arrays)
    try:
        _ = error_arrays.reserve_shared()
    except error:
        refusal = error.code
    assert_equal(refusal, MemoryError.NoSlot)
    var bank_builder = bank.checkout()
    assert_equal(bank_builder.capacity(), 2)
    _ = bank_builder.try_push(BinaryError(BinaryError.invalid_number))
    _ = bank_builder^
    var returned_builder = bank.checkout()
    var bank_errors = returned_builder^.publish()
    assert_equal(len(bank_errors), 0)
    var remaining_builder = bank.checkout()
    try:
        _ = bank.checkout()
    except error:
        refusal = error.code
    assert_equal(refusal, MemoryError.NoSlot)
    _ = remaining_builder^
    _ = bank^
    assert_equal(error_frames.usage().active, 1)
    _ = bank_errors^
    assert_equal(error_frames.usage().active, 0)
    var next_bank = banks.admit(error_arrays)
    var union_output = pool.checkout()
    try:
        sum_schema._encode_banked(number, union_output, next_bank, work)
    except failure:
        code = failure.code
        assert_equal(len(failure.prepared_failures.value()), 2)
        assert_equal(
            failure.prepared_failures.value().as_slice()[0].code,
            BinaryError.schema_failed,
        )
    assert_equal(code, BinaryError.prepared_no_union_variant)
    assert_equal(len(union_output), 0)
    _ = next_bank^
    assert_equal(error_frames.usage().active, 0)
    try:
        sum_schema.encode_prepared_into(
            number, union_output, error_arrays, work
        )
    except failure:
        code = failure.code
        assert_equal(len(failure.prepared_failures.value()), 2)
    assert_equal(code, BinaryError.prepared_no_union_variant)
    assert_equal(error_frames.usage().active, 0)
    var counts_memory = PreparedMemory(1, 128)
    var drops = (
        counts_memory.reserve[Atomic[Int64]]()
        .initialize(Atomic(Int64(0)))
        .share()
    )
    var drop_frames = PreparedMemory(2, 128)
    var drop_arrays = PreparedJsonArrayPool[DropProbe].prepare(
        Region[DropVectors](RegionKey[DropVectors](), 1, 256),
        PreparedMemory(1, 512),
        PreparedJsonArrayCapacity(1, 1),
        drop_frames,
    )
    var drop_builder = drop_arrays.reserve_shared()
    drop_builder.append(DropProbe(drop_frames.try_clone(), drops.try_clone()))
    var drop_shared = drop_builder^.publish()
    var last = drop_shared.try_clone()
    _ = drop_shared^
    assert_equal(drops.value().load(), Int64(0))
    drop_arrays.close()
    _ = last^
    assert_equal(drops.value().load(), Int64(1))
    assert_equal(drop_frames.usage().active, 0)
    var codec_counts_memory = PreparedMemory(1, 128)
    var codec_calls = (
        codec_counts_memory.reserve[Atomic[Int64]]()
        .initialize(Atomic(Int64(0)))
        .share()
    )
    var codec_binary = binary.try_clone().with_traversal_pool(
        traversal.try_clone()
    )
    var codec_output = PreparedJsonParserPool(
        Region[CodecDocs](RegionKey[CodecDocs](), 2, 256),
        PreparedMemory(6, 4096),
        PreparedMemory(6, 512),
        PreparedJsonParserCapacity(32, 128, 8),
    )
    codec_output = codec_output^.with_writers(parser_writers.try_clone())
    var codec_buffers = make_pool()
    var resources = PreparedBinaryCodecResources(
        codec_buffers.try_clone(),
        error_arrays.try_clone(),
        banks.try_clone(),
        codec_output^,
        context.policy,
    )
    var mapper_calls = drops.try_clone()

    def map_binary(var error: BinaryError) {var mapper_calls^} -> Int:
        _ = mapper_calls._unsafe_mut_pointer()[].fetch_add(Int64(1))
        return 700 + error.code

    var mapped = PreparedBinaryCodec[
        IdentityCodec, type_of(map_binary)
    ].new_mapped(
        codec_binary^,
        IdentityCodec(binary.ast().try_clone(), codec_calls.try_clone()),
        resources^,
        map_binary^,
        PreparedMemory(1, 1024),
    )
    var construction = EffectConstruction[Int, CodecEnvironment](
        PreparedMemory(64, 8192), capacity
    )
    var environment = CodecEnvironment(PreparedMemory(64, 8192))
    var encode_description = mapped.encode(
        number.try_clone(), None, construction
    )
    assert_equal(codec_calls.value().load(), Int64(0))
    var codec_bytes = encode_description.run(environment, CodecErrors()).take()
    assert_equal(codec_calls.value().load(), Int64(1))
    var decode_description = mapped.decode(codec_bytes^, None, construction)
    var codec_value = decode_description.run(environment, CodecErrors()).take()
    assert_equal(codec_value.as_i64(), Int64(1))
    assert_equal(codec_calls.value().load(), Int64(2))
    try:
        _ = encode_description.run(environment, CodecErrors()).take()
    except error:
        assert_equal(error, 400 + LibraryDefect.SyncCallbackConsumed.code())
    var busy_a = codec_buffers.checkout()
    var busy_b = codec_buffers.checkout()
    var busy_c = codec_buffers.checkout()
    var busy_d = codec_buffers.checkout()
    var refused_encode = mapped.encode(number.try_clone(), None, construction)
    try:
        _ = refused_encode.run(environment, CodecErrors()).take()
    except error:
        assert_equal(error, 700 + BinaryError.memory_refused)
    assert_equal(codec_calls.value().load(), Int64(2))
    _ = busy_a^
    _ = busy_b^
    _ = busy_c^
    _ = busy_d^
    var retry_encode = mapped.encode(number.try_clone(), None, construction)
    var retried_bytes = retry_encode.run(environment, CodecErrors()).take()
    assert_equal(len(retried_bytes), 33)
    assert_equal(codec_calls.value().load(), Int64(3))
    var tiny = format_number(Float64(1e-5))
    assert_equal(String(StringSpan(from_utf8=tiny.as_slice())), "0.00001")
    var exponent = format_number(Float64(1e-6))
    assert_equal(String(StringSpan(from_utf8=exponent.as_slice())), "1e-6")
    _ = number^
    var float_context = context.fresh()
    var float_text = String("0.00001")
    var float_value = parser.parse(float_text.as_bytes(), float_context)
    var float_wire = binary.encode_json(float_value, work)
    assert_equal(float_wire.as_slice()[24], UInt8(5))
    _ = float_value^
    var float_roundtrip = binary.decode_json(
        float_wire.as_slice(), work, parser, context.policy
    )
    assert_equal(
        String(StringSpan(from_utf8=float_roundtrip.text())), "0.00001"
    )
    _ = float_roundtrip^
    var path_text = String("[true,1]")
    var path_context = context.fresh()
    var path_value = parser.parse(path_text.as_bytes(), path_context)
    var path_binary = SchemaBinary.new(
        SchemaAst.new(
            SchemaShape.sequence(
                SchemaAst.primitive(PrimitiveShape.boolean, ast_memory),
                None,
                ast_memory,
            ),
            ast_memory,
        ),
        identity.try_clone(),
        limits,
    )
    try:
        _ = path_binary.encode_json(path_value, work)
    except failure:
        code = failure.code
        var segments = failure.issue.value().path_segments()
        assert_equal(len(segments), 1)
        assert_equal(segments[0].kind, 1)
        assert_equal(segments[0].position, 1)
    assert_equal(code, BinaryError.schema_failed)
    var diagnostic_capacity = PreparedJsonArrayCapacity(2, 4)
    var diagnostic_demand = diagnostic_capacity.demand[IssueSegment]()
    var diagnostic_paths = PreparedJsonArrayPool[IssueSegment].prepare(
        Region[DiagnosticPaths](RegionKey[DiagnosticPaths](), 2, 256),
        PreparedMemory(2, 4096),
        diagnostic_capacity,
        PreparedMemory(2, diagnostic_demand.frame_layout.size()),
    )
    var diagnostic_memory = PreparedIssueMemory(
        diagnostic_paths.try_clone(),
        make_pool(),
        Region[DiagnosticRecords](RegionKey[DiagnosticRecords](), 2, 128),
        PreparedMemory(2, 256),
    )
    var prepared_paths = path_binary.try_clone().with_issue_memory(
        diagnostic_memory^
    )
    var path_output_pool = make_pool()
    var path_output = path_output_pool.checkout()
    try:
        prepared_paths.encode_prepared_into(
            path_value, path_output, error_arrays, work
        )
    except failure:
        code = failure.code
        var segments = failure.issue.value().path_segments()
        assert_equal(len(segments), 1)
        assert_equal(segments[0].position, 1)
    assert_equal(code, BinaryError.schema_failed)
    assert_equal(len(path_output), 0)
    var held_path_a = diagnostic_paths.reserve_shared()
    var held_path_b = diagnostic_paths.reserve_shared()
    try:
        prepared_paths.encode_prepared_into(
            path_value, path_output, error_arrays, work
        )
    except failure:
        code = failure.code
        assert_equal(failure.memory.value().code, MemoryError.NoSlot)
    assert_equal(code, BinaryError.memory_refused)
    _ = held_path_a^
    _ = held_path_b^
    var typed_parser = PreparedJsonParserPool(
        Region[CodecDocs](RegionKey[CodecDocs](), 3, 256),
        PreparedMemory(9, 4096),
        PreparedMemory(32, 512),
        PreparedJsonParserCapacity(32, 128, 8),
    )
    var typed_writers = PreparedJsonWriterPool(
        make_pool(), PreparedMemory(8, 1024), 8
    )
    typed_parser = typed_parser^.with_writers(typed_writers.try_clone())
    var scalar = json_i64(typed_parser, typed_writers)
    var scalar_binary = SchemaBinary.new(
        scalar.ast().try_clone(), identity.try_clone(), limits
    ).with_traversal_pool(traversal.try_clone())
    var scalar_context = context.fresh()
    var scalar_wire = scalar_binary.encode_typed(
        scalar, Int64(42), scalar_context, work
    )
    assert_equal(
        scalar_binary.decode_typed(
            scalar,
            scalar_wire.as_slice(),
            scalar_context,
            work,
            typed_parser,
            context.policy,
        ),
        Int64(42),
    )
    scalar_binary.encode_prepared_typed_into(
        scalar, Int64(41), scalar_context, path_output, error_arrays, work
    )
    assert_equal(
        scalar_binary.decode_prepared_typed(
            scalar,
            path_output.as_span(),
            typed_parser,
            context.policy,
            scalar_context,
            work,
        ),
        Int64(41),
    )
    var other_scalar = json_i64(typed_parser, typed_writers)
    try:
        _ = scalar_binary.encode_typed(
            other_scalar, Int64(1), scalar_context, work
        )
    except failure:
        code = failure.code
    assert_equal(code, BinaryError.codec_schema_mismatch)
    var root_resources = PreparedBinaryCodecResources(
        codec_buffers.try_clone(),
        error_arrays.try_clone(),
        banks.try_clone(),
        typed_parser.try_clone(),
        context.policy,
    )
    var root_binary = binary.try_clone().with_traversal_pool(
        traversal.try_clone()
    )
    var root_codec = PreparedBinaryCodec[RootCodec].new(
        root_binary^,
        RootCodec(binary.ast().try_clone()),
        root_resources^,
        PreparedMemory(1, 1024),
    )
    var root_construction = EffectConstruction[BinaryError, CodecEnvironment](
        PreparedMemory(64, 8192), root_capacity
    )
    var root_encoding = root_codec.encode(
        path_value.try_clone(), None, root_construction
    )
    var root_bytes = root_encoding.run(environment, RootErrors()).take()
    assert_equal(len(root_bytes), 43)
    _ = path_value^
    var wide_text = String('["abcdefghijklmnopqrst",1,2,3,4,5,6,7]')
    var wide_context = context.fresh()
    var wide_value = parser.parse(wide_text.as_bytes(), wide_context)
    var wide_binary = SchemaBinary.new(
        binary.ast().try_clone(),
        identity.try_clone(),
        BinaryLimits(512, 8, 32, 16, 128),
    )
    var wide_wire = wide_binary.encode_json(wide_value, work)
    _ = wide_value^
    var growing_json_memory = PreparedMemory(16, 8192)
    var growing_json = wide_binary.decode_json(
        wide_wire.as_slice(), growing_json_memory
    )
    assert_equal(growing_json.count(), 8)
    assert_equal(growing_json.child(7).as_i64(), Int64(7))
    growing_json_memory.close()
    assert_equal(len(growing_json.child(0).text()), 20)
    _ = growing_json^
    assert_equal(growing_json_memory.usage().active, 0)
    var typed_growing_memory = PreparedMemory(16, 8192)
    assert_equal(
        scalar_binary.decode_typed(
            scalar, scalar_wire.as_slice(), scalar_context, typed_growing_memory
        ),
        Int64(42),
    )
    var ordinary_typed = into_effect[
        _, OrdinaryEnvironment, OrdinaryEnvironment
    ](scalar.try_clone())
    var ordinary_bridge = scalar_binary.effect_codec(
        ordinary_typed.try_clone(), PreparedMemory(1, 1024)
    )
    var ordinary_environment = OrdinaryEnvironment(
        PreparedMemory(64, 8192), make_pool(), context.policy
    )
    var ordinary_construction = PreparedMemory(64, 8192)
    var ordinary_encode = ordinary_bridge.encode_once(
        Int64(29), ordinary_construction
    )
    var ordinary_bytes = ordinary_encode.run(
        ordinary_environment, RootErrors()
    ).take()
    var ordinary_decode = ordinary_bridge.decode_once(
        ordinary_bytes^, ordinary_construction
    )
    assert_equal(
        ordinary_decode.run(ordinary_environment, RootErrors()).take(),
        Int64(29),
    )
    var ordinary_validate = ordinary_bridge.validate_once(
        Int64(31), ordinary_construction
    )
    assert_equal(
        ordinary_validate.run(ordinary_environment, RootErrors()).take(),
        Int64(31),
    )
    var reporting = scalar_binary.effect_codec(
        ReportingCodec(ordinary_typed^), PreparedMemory(1, 1024)
    )
    var report_input = EncodingBytes(work)
    report_input.extend(scalar_wire.as_slice())
    var report_decode = reporting.decode_once(
        report_input^, ordinary_construction
    )
    try:
        _ = report_decode.run(ordinary_environment, RootErrors()).take()
    except error:
        assert_equal(error.code, 501)
        assert_equal(error.actual, UInt64(49))
    var ordinary_name = String(
        "application-owned-schema-name-that-grows-beyond-the-small-initial-byte-capacity"
    )
    var name_memory = PreparedMemory(3, 256)
    var named = BinaryIdentity.new(
        ordinary_name.as_bytes(), UInt64(7), name_memory
    )
    name_memory.close()
    assert_equal(len(named.name()), ordinary_name.byte_length())
    assert_equal(named.version(), UInt64(7))
    var refused_name_memory = PreparedMemory(1, 256)
    try:
        _ = BinaryIdentity.new(
            ordinary_name.as_bytes(), UInt64(7), refused_name_memory
        )
    except failure:
        code = failure.code
        assert_equal(failure.memory.value().code, MemoryError.NoSlot)
    assert_equal(code, BinaryError.memory_refused)
    assert_equal(refused_name_memory.usage().active, 0)
    var object_source = String('{"z":1,"a":2}')
    var object_context = context.fresh()
    var object_value = parser.parse(object_source.as_bytes(), object_context)
    var object_outputs = PreparedBytePool(
        Region[ObjectBytes](RegionKey[ObjectBytes](), 1, 256),
        PreparedMemory(1, 256),
        PreparedMemory(1, 256),
        256,
    )
    var object_wire = object_outputs.checkout()
    wide_binary.encode_prepared_into(
        object_value, object_wire, error_arrays, work
    )
    _ = object_value^
    var object_memory = PreparedMemory(16, 8192)
    var object_native = wide_binary.decode_json(
        object_wire.as_span(), object_memory
    )
    assert_equal(object_native.child(0).member_name()[0], UInt8(97))
    var object_prepared_binary = wide_binary.try_clone().with_traversal_pool(
        traversal.try_clone()
    )
    var object_prepared = object_prepared_binary.decode_prepared(
        object_wire.as_span(), work, parser, context.policy
    )
    assert_equal(object_prepared.child(0).member_name()[0], UInt8(122))
    print(
        "schema binary: wire values, typed codecs, growing R ownership,"
        " prepared diagnostics and complete failure mapping PASS"
    )
