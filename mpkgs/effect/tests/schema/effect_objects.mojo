"""Homogeneous prepared objects retain names and actual four-direction owners."""
from std.testing import assert_equal
from std.sys import size_of
from effect.schema.collections.effect_object import PreparedObjectCodec
from effect.schema.collections.object_operations import (
    PreparedObjectOperationPool,
    PreparedObjectCodecResources,
)
from effect.schema.records.object_values import (
    PreparedObjectEntry,
    PreparedObjectValue,
)
from effect.schema.records.json_object import (
    PreparedJsonObjectRepresentation,
    PreparedJsonObjectWrite,
)
from effect.schema.codec_parts.prepared_pure import PreparedPureCodec
from effect.schema.scalar import json_i64, json_decimal
from effect.schema.decimal import Decimal
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
    JsonValue,
)
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.owned_writer import JsonWriter
from effect.schema.prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArrayCapacity,
)
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.schema.issue_memory import (
    PreparedIssueMemory,
    PreparedIssueMemoryCapacity,
)
from effect.schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
from effect.schema.context import (
    ParseLimits,
    ParsePolicy,
    ParseContext,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import (
    PreparedMemory,
    Region,
    RegionKey,
    MemoryPlan,
    MemoryError,
)
from effect.memory.buffer import PreparedValues
from effect.core.computation import (
    EffectConstruction,
    Effect,
    HasMemory,
    _GraphState,
)
from effect.runtime.poll import RunContext
from effect.core.capture import UnsafeAuditedCapture
from effect.core.outcome import Outcome, FailureReason
from std.utils import Variant
from effect_collections import (
    DecodeEnvironment,
    EncodeEnvironment,
    Identity,
    capacity,
    run,
)


struct Docs:
    pass


struct Text:
    pass


struct Entries:
    pass


struct Fields:
    pass


struct Operations:
    pass


struct DecimalEntries:
    pass


struct DecimalFields:
    pass


struct DecimalOperations:
    pass


@fieldwise_init
struct Domain(Movable, UnsafeAuditedCapture):
    var arm: Variant[SchemaIssue, Int]

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Variant[SchemaIssue, Int]:
        return self.arm^


@fieldwise_init
struct DomainMap(Movable, UnsafeAuditedCapture, def(var SchemaIssue) -> Domain):
    @staticmethod
    def audit_capture():
        pass

    def __call__(self, var issue: SchemaIssue) -> Domain:
        return Domain(Variant[SchemaIssue, Int](issue^))


@fieldwise_init
struct DomainClassify(
    Movable,
    UnsafeAuditedCapture,
    def(var Domain) -> Outcome[SchemaIssue, Domain],
):
    @staticmethod
    def audit_capture():
        pass

    def __call__(self, var error: Domain) -> Outcome[SchemaIssue, Domain]:
        if error.arm.isa[SchemaIssue]():
            var arm = error^.into_parts()
            return Outcome[SchemaIssue, Domain].success(
                arm^.unwrap[SchemaIssue]()
            )
        return Outcome[SchemaIssue, Domain].failure(error^)


def domain_capacity(error: MemoryError) -> Domain:
    return Domain(Variant[SchemaIssue, Int](SchemaIssue.backing(error)))


def run_failure[
    A: Movable & Deinitable, R: HasMemory
](recipe: Effect[A, SchemaIssue, R], mut env: R) raises -> SchemaIssue:
    var state = _GraphState[A, SchemaIssue, R]()
    var context = RunContext()
    while True:
        if case .some(var result) = state._unsafe_poll(recipe, env, context):
            var failure: Optional[FailureReason[SchemaIssue]] = None
            try:
                _ = result^.take()
            except reason:
                failure = reason^
            if not failure:
                raise Error("expected object schema failure")
            try:
                return failure.take().take_expected()
            except:
                raise Error("expected object application failure")


def mapped_move_only(
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    policy: ParsePolicy,
    plan: MemoryPlan,
    controls: PreparedMemory,
) raises:
    var pure = json_decimal(parser, writers)
    var child = PreparedPureCodec[
        type_of(pure), Domain, DecodeEnvironment, EncodeEnvironment, DomainMap
    ].new(pure^, DomainMap(), controls)
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(4, 32), writers
    )
    var representation = PreparedJsonObjectRepresentation(
        parser.try_clone(), parser.try_clone(), validation.try_clone()
    )
    var entries = PreparedJsonArrayPool[PreparedObjectEntry[Decimal]].prepare(
        Region[DecimalEntries](
            RegionKey[DecimalEntries](),
            4,
            size_of[PreparedValues[PreparedObjectEntry[Decimal]]](),
        ),
        PreparedMemory(4, 4096),
        PreparedJsonArrayCapacity(4, 8),
        controls,
    )
    var fields = PreparedJsonArrayPool[PreparedObjectEntry[JsonValue]].prepare(
        Region[DecimalFields](
            RegionKey[DecimalFields](),
            4,
            size_of[PreparedValues[PreparedObjectEntry[JsonValue]]](),
        ),
        PreparedMemory(4, 4096),
        PreparedJsonArrayCapacity(4, 8),
        controls,
    )
    comptime OperationsType = PreparedObjectOperationPool[
        Decimal, JsonValue, PreparedJsonObjectWrite
    ]
    var operations = OperationsType.prepare(
        Region[DecimalOperations](
            RegionKey[DecimalOperations](), 2, OperationsType.record_bytes()
        ),
        2,
    )
    var issues = PreparedIssueMemory.prepare(
        plan,
        PreparedIssueMemoryCapacity(
            PreparedJsonArrayCapacity(8, 16),
            PreparedJsonArrayCapacity(8, 16),
            PreparedJsonArrayCapacity(8, 128),
            2,
            8,
            16,
        ),
        controls,
        controls,
        controls,
    )
    var resources = PreparedObjectCodecResources[
        Decimal, JsonValue, PreparedJsonObjectWrite
    ](entries^, fields^, operations^, issues^, validation^)
    var codec = PreparedObjectCodec[
        type_of(child), type_of(representation), DomainMap, DomainClassify
    ].new_mapped(
        child^,
        representation^,
        policy,
        resources^,
        DomainMap(),
        DomainClassify(),
        controls,
    )
    var decode_construction = EffectConstruction[Domain, DecodeEnvironment](
        controls.try_clone(), domain_capacity
    )
    var encode_construction = EffectConstruction[Domain, EncodeEnvironment](
        controls.try_clone(), domain_capacity
    )
    var input = parser.parse_unconfigured('{"decimal":"1.20"}'.as_bytes())
    var cold_decode = codec.decode(input^, None, decode_construction)
    _ = cold_decode^
    var values = PreparedObjectValue[Decimal].reserve(
        codec.owner.value().resources.entries
    )
    var cold_encode = codec.encode(values^, None, encode_construction)
    _ = cold_encode^


def main() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var controls = PreparedMemory(512, 65536)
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
    var writers = PreparedJsonWriterPool(buffers, PreparedMemory(16, 8192), 16)
    parser = parser^.with_writers(writers.try_clone())
    var policy = ParsePolicy(
        ParseLimits(4096, 16, 256, 16, 8),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var context = ParseContext(policy, buffers)
    mapped_move_only(parser, writers, policy, plan, controls)
    var pure = json_i64(parser, writers)
    var child = PreparedPureCodec[
        type_of(pure),
        SchemaIssue,
        DecodeEnvironment,
        EncodeEnvironment,
        Identity,
    ].new(pure^, Identity(), controls)
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(4, 32), writers
    )
    var representation = PreparedJsonObjectRepresentation(
        parser.try_clone(), parser.try_clone(), validation.try_clone()
    )
    var entries = PreparedJsonArrayPool[PreparedObjectEntry[Int64]].prepare(
        Region[Entries](
            RegionKey[Entries](),
            4,
            size_of[PreparedValues[PreparedObjectEntry[Int64]]](),
        ),
        PreparedMemory(4, 4096),
        PreparedJsonArrayCapacity(4, 8),
        controls,
    )
    var fields = PreparedJsonArrayPool[PreparedObjectEntry[JsonValue]].prepare(
        Region[Fields](
            RegionKey[Fields](),
            4,
            size_of[PreparedValues[PreparedObjectEntry[JsonValue]]](),
        ),
        PreparedMemory(4, 4096),
        PreparedJsonArrayCapacity(4, 8),
        controls,
    )
    comptime OperationsType = PreparedObjectOperationPool[
        Int64, JsonValue, PreparedJsonObjectWrite
    ]
    var operations = OperationsType.prepare(
        Region[Operations](
            RegionKey[Operations](), 2, OperationsType.record_bytes()
        ),
        2,
    )
    var issues = PreparedIssueMemory.prepare(
        plan,
        PreparedIssueMemoryCapacity(
            PreparedJsonArrayCapacity(8, 16),
            PreparedJsonArrayCapacity(8, 16),
            PreparedJsonArrayCapacity(8, 128),
            2,
            8,
            16,
        ),
        controls,
        controls,
        controls,
    )
    var resources = PreparedObjectCodecResources[
        Int64, JsonValue, PreparedJsonObjectWrite
    ](entries^, fields^, operations^, issues^, validation^)
    var all_child = child.try_clone()
    var all_representation = representation.try_clone()
    var all_resources = resources.try_clone()
    var codec = PreparedObjectCodec[
        type_of(child), type_of(representation)
    ].new(child^, representation^, policy, resources^, controls)
    var all_policy = ParsePolicy(
        policy.limits,
        SchemaErrorMode.all_issues(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var all_codec = PreparedObjectCodec[
        type_of(all_child), type_of(all_representation)
    ].new(all_child^, all_representation^, all_policy, all_resources^, controls)
    var decoding = DecodeEnvironment(controls.try_clone())
    var encoding = EncodeEnvironment(controls.try_clone())
    var decode_construction = EffectConstruction[
        SchemaIssue, DecodeEnvironment
    ](controls.try_clone(), capacity)
    var encode_construction = EffectConstruction[
        SchemaIssue, EncodeEnvironment
    ](controls.try_clone(), capacity)
    var input = parser.parse('{"a":1,"b":2}'.as_bytes(), context)
    var decoded = run(
        codec.decode(input^, context.try_clone(), decode_construction), decoding
    )
    assert_equal(len(decoded), 2)
    var no_context: Optional[ParseContext] = None
    codec.validate_default_ref(decoded, no_context)
    var validated = run(
        codec.validate(decoded^, context.try_clone(), encode_construction),
        encoding,
    )
    var output = run(
        codec.encode(validated^, context.try_clone(), encode_construction),
        encoding,
    )
    assert_equal(output.count(), 2)
    var again = run(
        codec.decode(output^, context.try_clone(), decode_construction),
        decoding,
    )
    var writer = JsonWriter.prepared(writers, context.try_clone())
    var completed = run(
        codec.write(again^, writer^, encode_construction), encoding
    )
    var written = completed^.finish_prepared()
    assert_equal(len(written), 13)
    var bad = parser.parse_unconfigured('{"a":"bad","b":"bad"}'.as_bytes())
    var first = run_failure(
        codec.decode(bad.try_clone(), context.try_clone(), decode_construction),
        decoding,
    )
    assert_equal(first.kind, SchemaIssueKind.type_mismatch)
    assert_equal(len(first.path_segments()), 1)
    assert_equal(first.path_segments()[0].text(), "a")
    var all_context = ParseContext(all_policy, buffers, controls)
    var accumulated = run_failure(
        all_codec.decode(bad^, all_context.try_clone(), decode_construction),
        decoding,
    )
    assert_equal(accumulated.kind, SchemaIssueKind.multiple)
    assert_equal(len(accumulated.children()), 2)
    assert_equal(accumulated.children()[0].path_segments()[0].text(), "a")
    assert_equal(accumulated.children()[1].path_segments()[0].text(), "b")
