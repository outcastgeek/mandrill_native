"""Prepared collection operations invoke actual children after all local admission."""
from std.testing import assert_equal, assert_true
from std.sys import size_of
from effect.core.computation import (
    HasMemory,
    Effect,
    EffectConstruction,
    _GraphState,
)
from effect.core.outcome import Outcome, FailureReason
from effect.schema.codec_parts.prepared_pure import PreparedPureCodec
from effect.schema.collections.sequence import (
    PreparedJsonSequenceRepresentation,
    PreparedJsonSequenceCursor,
    PreparedJsonSequenceWriteAdmission,
)
from effect.schema.collections.operations import (
    PreparedSequenceOperationPool,
    PreparedSequenceCodecResources,
)
from effect.schema.collections.effect_sequence import (
    PreparedSequenceCodec,
    _IdentityMap,
    _IdentityClassify,
)
from effect.schema.collections.effect_array import (
    PreparedJsonArrayCodec,
    PreparedJsonArrayCodecResources,
)
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
    JsonValue,
)
from effect.schema.scalar import json_i64
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.owned_writer import JsonWriter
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
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.schema.prepared_codec import PreparedCodec
from effect.schema.ast import SchemaAst
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.schema.issue_memory import (
    PreparedIssueMemory,
    PreparedIssueMemoryCapacity,
)
from effect.schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import (
    SharedSlot,
    PreparedMemory,
    Region,
    RegionKey,
    MemoryPlan,
    MemoryError,
)
from effect.memory.buffer import PreparedValues
from effect.runtime.poll import RunContext


struct Docs:
    pass


struct Text:
    pass


struct Arrays:
    pass


struct Operations:
    pass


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
struct Identity(Movable, def(var SchemaIssue) -> SchemaIssue):
    def __call__(self, var issue: SchemaIssue) -> SchemaIssue:
        return issue^


@fieldwise_init
struct Counted[C: PreparedCodec](PreparedCodec, UnsafeAuditedCapture):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime Error = Self.C.Error
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var child: Self.C
    var calls: SharedSlot[Int]

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.C]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.child.try_clone(), self.calls.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        return self.child.ast()

    def has_validator(self) -> Bool:
        return self.child.has_validator()

    def has_default_validator(self) -> Bool:
        return self.child.has_default_validator()

    def has_writer(self) -> Bool:
        return self.child.has_writer()

    def map_schema_issue(self, var issue: SchemaIssue) -> Self.Error:
        return self.child.map_schema_issue(issue^)

    def validate_default_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises Self.Error:
        self.child.validate_default_ref(value, context)

    def decode(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.DecodeEnv]:
        self.calls._unsafe_mut_pointer()[] += 1
        return self.child.decode(value^, context^, construction)

    def encode(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.Error, Self.EncodeEnv]:
        return self.child.encode(value^, context^, construction)

    def validate(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.EncodeEnv]:
        return self.child.validate(value^, context^, construction)

    def write(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[JsonWriter, Self.Error, Self.EncodeEnv]:
        return self.child.write(value^, writer^, construction)


def capacity(error: MemoryError) -> SchemaIssue:
    return SchemaIssue.backing(error)


def run[
    A: Movable & Deinitable, R: HasMemory
](recipe: Effect[A, SchemaIssue, R], mut env: R) raises -> A:
    var state = _GraphState[A, SchemaIssue, R]()
    var context = RunContext()
    while True:
        if case .some(var result) = state._unsafe_poll(recipe, env, context):
            try:
                return result^.take()
            except reason:
                raise Error("expected collection direction success")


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
    var pure = json_i64(parser, writers)
    var pure_child = PreparedPureCodec[
        type_of(pure),
        SchemaIssue,
        DecodeEnvironment,
        EncodeEnvironment,
        Identity,
    ].new(pure^, Identity(), controls)
    var calls = controls.reserve[Int]().initialize(0).share()
    var child = Counted(pure_child^, calls.try_clone())
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(4, 32), writers
    )
    var representation = PreparedJsonSequenceRepresentation(
        parser.try_clone(), validation.try_clone()
    )
    var arrays = PreparedJsonArrayPool[Int64].prepare(
        Region[Arrays](
            RegionKey[Arrays](), 4, size_of[PreparedValues[Int64]]()
        ),
        PreparedMemory(4, 256),
        PreparedJsonArrayCapacity(4, 8),
        controls,
    )
    comptime OperationsType = PreparedSequenceOperationPool[
        Int64, PreparedJsonSequenceCursor, PreparedJsonSequenceWriteAdmission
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
    var resources = PreparedSequenceCodecResources[
        Int64, PreparedJsonSequenceCursor, PreparedJsonSequenceWriteAdmission
    ](arrays^, operations^, issues^, validation^)
    var array_child = child.try_clone()
    var array_resources = PreparedJsonArrayCodecResources[Int64](
        resources.arrays.try_clone(),
        parser.try_clone(),
        resources.operations.try_clone(),
        resources.issues.try_clone(),
        resources.validation.try_clone(),
    )
    var array_codec = PreparedJsonArrayCodec[type_of(child)].new(
        array_child^, policy, array_resources^, controls
    )
    var all_child = child.try_clone()
    var all_representation = representation.try_clone()
    var all_resources = resources.try_clone()
    var all_policy = ParsePolicy(
        policy.limits,
        SchemaErrorMode.all_issues(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var all_codec = PreparedSequenceCodec[
        type_of(child), type_of(representation)
    ].new(all_child^, all_representation^, all_policy, all_resources^, controls)
    var codec = PreparedSequenceCodec[
        type_of(child), type_of(representation)
    ].new(child^, representation^, policy, resources^, controls)
    var decoding = DecodeEnvironment(controls.try_clone())
    var encoding = EncodeEnvironment(controls.try_clone())
    var decode_construction = EffectConstruction[
        SchemaIssue, DecodeEnvironment
    ](controls.try_clone(), capacity)
    var encode_construction = EffectConstruction[
        SchemaIssue, EncodeEnvironment
    ](controls.try_clone(), capacity)
    var input = parser.parse(String("[1,2,3]").as_bytes(), context)
    var cold = codec.decode(
        input.try_clone(), context.try_clone(), decode_construction
    )
    assert_equal(calls.value(), 0)
    _ = cold^
    var held_first = codec.owner.value().resources.operations.reserve()
    var held_second = codec.owner.value().resources.operations.reserve()
    var refused = run_failure(
        codec.decode(input.try_clone(), None, decode_construction), decoding
    )
    assert_equal(refused.kind, SchemaIssueKind.memory_refused)
    assert_equal(calls.value(), 0)
    _ = held_first^
    _ = held_second^
    var decoded = run(
        codec.decode(input^, context.try_clone(), decode_construction), decoding
    )
    assert_equal(len(decoded), 3)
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
    assert_equal(output.count(), 3)
    var decoded_again = run(
        codec.decode(output^, context.try_clone(), decode_construction),
        decoding,
    )
    var writer = JsonWriter.prepared(writers, context.try_clone())
    var completed = run(
        codec.write(decoded_again^, writer^, encode_construction), encoding
    )
    var written = completed^.finish_prepared()
    assert_equal(len(written), 7)

    var array_input = parser.parse(String("[4,5]").as_bytes(), context)
    var array_values = run(
        array_codec.decode(array_input^, None, decode_construction), decoding
    )
    array_codec.validate_default_ref(array_values, no_context)
    var array_validated = run(
        array_codec.validate(array_values^, None, encode_construction), encoding
    )
    var array_output = run(
        array_codec.encode(array_validated^, None, encode_construction),
        encoding,
    )
    assert_equal(array_output.count(), 2)
    var array_again = run(
        array_codec.decode(array_output^, None, decode_construction), decoding
    )
    var array_writer = JsonWriter.prepared(writers, context.try_clone())
    var array_completed = run(
        array_codec.write(array_again^, array_writer^, encode_construction),
        encoding,
    )
    var array_bytes = array_completed^.finish_prepared()
    assert_equal(len(array_bytes), 5)

    var bad = parser.parse_unconfigured('["bad","bad"]'.as_bytes())
    var first = run_failure(
        codec.decode(bad.try_clone(), None, decode_construction), decoding
    )
    assert_equal(first.kind, SchemaIssueKind.type_mismatch)
    assert_equal(len(first.path_segments()), 1)
    var all_context = ParseContext(all_policy, buffers, controls)
    var accumulated = run_failure(
        all_codec.decode(bad^, all_context.try_clone(), decode_construction),
        decoding,
    )
    assert_equal(accumulated.kind, SchemaIssueKind.multiple)
    assert_equal(len(accumulated.children()), 2)
