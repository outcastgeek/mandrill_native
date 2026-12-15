from effect.schema.effect import (
    HasSchemaPolicy,
    into_effect_configured as into_effect,
)
from effect.schema.scalar import json_i64
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
    JsonValue,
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
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import (
    PreparedMemory,
    Region,
    RegionKey,
    SharedSlot,
    MemoryError,
)
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from std.atomic import Atomic
from std.sys import size_of
from std.testing import assert_equal


struct Docs:
    pass


struct Bytes:
    pass


@fieldwise_init
struct DecodeEnv(HasSchemaPolicy):
    var frames: PreparedMemory
    var issues: PreparedBytePool
    var policy: SchemaPolicy
    var calls: SharedSlot[Atomic[Int64]]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def schema_issues(ref self) -> ref[self] PreparedBytePool:
        return self.issues

    def schema_full_policy(self) -> SchemaPolicy:
        # SAFETY: calls owns the admitted, exclusively atomic observation cell.
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(1)
        return self.policy


@fieldwise_init
struct EncodeEnv(HasSchemaPolicy):
    var frames: PreparedMemory
    var issues: PreparedBytePool
    var policy: SchemaPolicy

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def schema_issues(ref self) -> ref[self] PreparedBytePool:
        return self.issues

    def schema_full_policy(self) -> SchemaPolicy:
        return self.policy


struct Errors(FailurePolicy):
    comptime E = SchemaIssue

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> SchemaIssue:
        return SchemaIssue(100 + reason.code)

    def interruption(self) -> SchemaIssue:
        return SchemaIssue(201)

    def defect(self, var reason: Defect) -> SchemaIssue:
        return SchemaIssue(401)

    def provider_failure(self, reason: ProviderFailure) -> SchemaIssue:
        return SchemaIssue(301)

    def finalization(
        self, var reason: Finalization[SchemaIssue]
    ) -> SchemaIssue:
        return SchemaIssue(501)


def code[A: Movable & Deinitable](var result: Outcome[A, SchemaIssue]) -> Int:
    try:
        _ = result^.take()
    except issue:
        return issue.kind
    return 0


def main() raises:
    var controls = PreparedMemory(12, 512)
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
    var writers = PreparedJsonWriterPool(buffers, PreparedMemory(1, 1024), 8)
    parser = parser^.with_writers(writers.try_clone())
    var policy = ParsePolicy(
        ParseLimits(1024, 8, 32, 8, 4),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var full_policy = SchemaPolicy(policy, 8, 1024, 32, 128)
    var context = ParseContext(policy, buffers)
    var text = String("42")
    var value = parser.parse(text.as_bytes(), context)
    var codec = into_effect[_, DecodeEnv, EncodeEnv](json_i64(parser, writers))
    var calls = (
        controls.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var construction = PreparedMemory(20, 4096)
    var decoded = codec.decode_once(value^, construction)
    assert_equal(calls.value().load(), Int64(0))
    var unavailable = DecodeEnv(
        PreparedMemory(0, 512),
        buffers.try_clone(),
        full_policy,
        calls.try_clone(),
    )
    assert_equal(
        code(decoded.run(unavailable, Errors())), SchemaIssueKind.memory_refused
    )
    assert_equal(calls.value().load(), Int64(0))
    var env = DecodeEnv(
        PreparedMemory(16, 4096),
        buffers.try_clone(),
        full_policy,
        calls.try_clone(),
    )
    assert_equal(decoded.run(env, Errors()).take(), Int64(42))
    assert_equal(code(decoded.run(env, Errors())), 401)
    assert_equal(calls.value().load(), Int64(1))
    var stricter = full_policy
    stricter.parse.limits.bytes = 1
    var limited = DecodeEnv(
        PreparedMemory(16, 4096),
        buffers.try_clone(),
        stricter,
        calls.try_clone(),
    )
    var new_context = context.fresh()
    var limited_input = parser.parse(text.as_bytes(), new_context)
    var limited_decode = codec.decode(limited_input^, construction)
    assert_equal(
        code(limited_decode.run(limited, Errors())), SchemaIssueKind.byte_limit
    )
    var encoded = codec.encode_once(Int64(7), construction)
    var output_env = EncodeEnv(
        PreparedMemory(16, 4096), buffers.try_clone(), full_policy
    )
    var result = encoded.run(output_env, Errors()).take()
    assert_equal(result.as_i64(), Int64(7))
    assert_equal(code(encoded.run(output_env, Errors())), 401)
    assert_equal(codec.has_default_validator(), True)
    var default_context = context.fresh()
    codec.validate_default(Int64(5), default_context)
    var seed_context = context.fresh()
    var seed = parser.parse(text.as_bytes(), seed_context)

    def fresh_input() raises SchemaIssue {var seed^} -> JsonValue:
        try:
            return seed.try_clone()
        except error:
            raise SchemaIssue.backing(error)

    var reusable_decode = codec.decode_with(fresh_input^, construction)
    assert_equal(reusable_decode.run(env, Errors()).take(), Int64(42))
    assert_equal(reusable_decode.run(env, Errors()).take(), Int64(42))

    def fresh_value() raises SchemaIssue -> Int64:
        return Int64(11)

    var reusable_encode = codec.encode_with(fresh_value, construction)
    var first_output = reusable_encode.run(output_env, Errors()).take()
    assert_equal(first_output.as_i64(), Int64(11))
    _ = first_output^
    var second_output = reusable_encode.run(output_env, Errors()).take()
    assert_equal(second_output.as_i64(), Int64(11))
    _ = second_output^
    var refused_encode = codec.encode(Int64(9), construction)
    buffers.close()
    assert_equal(
        code(refused_encode.run(output_env, Errors())), 100 + MemoryError.Closed
    )
    print(
        "schema Effect: cold independent D/E, once-owned inputs, reusable owned"
        " factories, admission before claim, raw codec refusal, stricter"
        " revalidation and independent defaults PASS"
    )
