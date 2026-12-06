"""Effectful recursion: unpublished, live and expired weak generations.

Compile-only during the whole-plan source phase; main is never executed by the
implementation workflow.
"""
from std.testing import assert_equal, assert_true
from protocols import Payload
from effect.schema.codec_parts.recursive_effect import recursive_codec_named
from effect.schema.codec_parts.boxed_effect import BoxedCodec
from effect.schema.codec_parts.directions import CallbackCodec
from effect.schema.ast import SchemaAst, SchemaShape, SchemaReference
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.schema.owned_writer import JsonWriter, JsonWriterPolicy
from effect.core.computation import Effect
from effect.core.outcome import Outcome, FailureReason
from effect.memory.admission import BoundedExit
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    HasMemory,
)


@fieldwise_init
struct DecodeEnv(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct EncodeEnv(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


comptime Recursive = BoxedCodec[Int, Int, DecodeEnv, EncodeEnv]


def memory_issue(error: MemoryError) -> SchemaIssue:
    return SchemaIssue.backing(error)


def shape(var reference: SchemaReference) raises SchemaIssue -> SchemaShape:
    return .opaque()


def done[
    R: HasMemory
](var value: Int, mut env: R) -> BoundedExit[Int, SchemaIssue, 0]:
    return .success(value)


def written(
    var input: Tuple[Int, JsonWriter], mut env: EncodeEnv
) -> BoundedExit[JsonWriter, SchemaIssue, 0]:
    var value, writer = input^
    try:
        writer.i64(Int64(value))
        return .success(writer^)
    except issue:
        return .failure(.expected(issue^))


def success[
    A: Movable & Deinitable
](var result: Outcome[A, FailureReason[SchemaIssue]]) raises -> A:
    try:
        return result^.take()
    except:
        raise Error("expected recursive codec success")


def failure_kind[
    A: Movable & Deinitable
](var result: Outcome[A, FailureReason[SchemaIssue]]) -> Int:
    try:
        _ = result^.take()
    except reason:
        try:
            return reason^.take_expected().kind
        except:
            return -2
    return -1


@fieldwise_init
struct CounterDecode(
    Movable,
    def(
        var Int, var Optional[ParseContext]
    ) -> Effect[Int, SchemaIssue, DecodeEnv],
):
    var edge: SharedSlot[Recursive]
    var memory: PreparedMemory

    def __call__(
        self, var value: Int, var context: Optional[ParseContext]
    ) -> Effect[Int, SchemaIssue, DecodeEnv]:
        try:
            var frames = self.memory.try_clone()
            if value > 0:
                return self.edge.value().decode_in(value - 1, context^, frames)
            return Effect[Int, SchemaIssue, DecodeEnv].leaf_once_bounded[
                Int, 0, done[DecodeEnv], memory_issue
            ](value, frames)
        except error:
            return .refused(error^, memory_issue)


@fieldwise_init
struct CounterEncode(
    Movable,
    def(
        var Int, var Optional[ParseContext]
    ) -> Effect[Int, SchemaIssue, EncodeEnv],
):
    var edge: SharedSlot[Recursive]
    var memory: PreparedMemory

    def __call__(
        self, var value: Int, var context: Optional[ParseContext]
    ) -> Effect[Int, SchemaIssue, EncodeEnv]:
        try:
            var frames = self.memory.try_clone()
            if value > 0:
                return self.edge.value().encode_in(value - 1, context^, frames)
            return Effect[Int, SchemaIssue, EncodeEnv].leaf_once_bounded[
                Int, 0, done[EncodeEnv], memory_issue
            ](value, frames)
        except error:
            return .refused(error^, memory_issue)


@fieldwise_init
struct CounterValidate(
    Movable,
    def(
        var Int, var Optional[ParseContext]
    ) -> Effect[Int, SchemaIssue, EncodeEnv],
):
    var edge: SharedSlot[Recursive]
    var memory: PreparedMemory

    def __call__(
        self, var value: Int, var context: Optional[ParseContext]
    ) -> Effect[Int, SchemaIssue, EncodeEnv]:
        try:
            var frames = self.memory.try_clone()
            if value > 0:
                return self.edge.value().validate_in(
                    value - 1, context^, frames
                )
            return Effect[Int, SchemaIssue, EncodeEnv].leaf_once_bounded[
                Int, 0, done[EncodeEnv], memory_issue
            ](value, frames)
        except error:
            return .refused(error^, memory_issue)


@fieldwise_init
struct CounterWrite(
    Movable,
    def(var Int, var JsonWriter) -> Effect[JsonWriter, SchemaIssue, EncodeEnv],
):
    var memory: PreparedMemory

    def __call__(
        self, var value: Int, var writer: JsonWriter
    ) -> Effect[JsonWriter, SchemaIssue, EncodeEnv]:
        try:
            var frames = self.memory.try_clone()
            return Effect[JsonWriter, SchemaIssue, EncodeEnv].leaf_once_bounded[
                Tuple[Int, JsonWriter], 0, written, memory_issue
            ]((value, writer^), frames)
        except error:
            return .refused(error^, memory_issue)


@fieldwise_init
struct CounterBuild(
    Movable, def(var Recursive) -> Outcome[Recursive, SchemaIssue]
):
    var escape: SharedSlot[Optional[Recursive]]
    var memory: PreparedMemory

    def __call__(
        self, var backedge: Recursive
    ) -> Outcome[Recursive, SchemaIssue]:
        var selected: PreparedMemory
        try:
            selected = self.memory.try_clone()
            self.escape._unsafe_mut_pointer()[] = backedge.try_clone()
            var denv = DecodeEnv(selected.try_clone())
            var eenv = EncodeEnv(selected.try_clone())
            var early_decode = backedge.decode(1, selected)
            var early_encode = backedge.encode(1, selected)
            var early_validate = backedge.validate_once(1, selected)
            var early_write = backedge.write_into_once(
                1, JsonWriter.new(JsonWriterPolicy(64, 8), selected), selected
            )
            if (
                failure_kind(early_decode._unsafe_run_exit(denv))
                != SchemaIssueKind.invalid_definition
            ):
                return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
            if (
                failure_kind(early_encode._unsafe_run_exit(eenv))
                != SchemaIssueKind.invalid_definition
            ):
                return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
            if (
                failure_kind(early_validate._unsafe_run_exit(eenv))
                != SchemaIssueKind.missing_validator
            ):
                return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
            if (
                failure_kind(early_write._unsafe_run_exit(eenv))
                != SchemaIssueKind.unsupported_representation
            ):
                return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
            var edge = (
                selected.reserve[Recursive]().initialize(backedge^).share()
            )
            var body = CallbackCodec[
                Int, Int, DecodeEnv, EncodeEnv, CounterDecode, CounterEncode
            ].with_context(
                SchemaAst.new(SchemaShape.opaque(), selected),
                CounterDecode(edge.try_clone(), selected.try_clone()),
                CounterEncode(edge.try_clone(), selected.try_clone()),
                selected,
            )
            body = body^.with_context_validator(
                CounterValidate(edge^, selected.try_clone()), selected
            )
            body = body^.with_writer(
                CounterWrite(selected.try_clone()), selected
            )
            return .success(Recursive.from_codec(body^, selected))
        except:
            return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))


def recursive_directions() raises:
    var memory = PreparedMemory(4096, 32768)
    var escape = memory.reserve[Optional[Recursive]]().initialize(None).share()
    var build = CounterBuild(escape.try_clone(), memory.try_clone())
    var codec = recursive_codec_named[
        Int, Int, DecodeEnv, EncodeEnv, type_of(shape), CounterBuild
    ]("counter", shape, build^, memory)
    assert_true(codec.has_validator() and codec.has_writer())
    assert_true(not codec.has_default_validator())
    var denv = DecodeEnv(memory.try_clone())
    var eenv = EncodeEnv(memory.try_clone())
    var policy = ParsePolicy(
        ParseLimits(4096, 32, 512, 128, 16),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var context = ParseContext(policy, memory)
    var decoded = codec.decode_in(4, context.try_clone(), memory)
    assert_equal(success(decoded._unsafe_run_exit(denv)), 0)
    assert_equal(context._root.value().value().nodes, 5)
    var encoded = codec.encode(3, memory)
    assert_equal(success(encoded._unsafe_run_exit(eenv)), 0)
    var validated = codec.validate_once(2, memory)
    assert_equal(success(validated._unsafe_run_exit(eenv)), 0)
    var output = codec.write_into_once(
        7, JsonWriter.new(JsonWriterPolicy(64, 8), memory), memory
    )
    var writer = success(output._unsafe_run_exit(eenv))
    assert_equal(len(writer^.finish()), 1)
    var raw_decoded = codec.decode_raw(1, None, memory)
    assert_equal(success(raw_decoded._unsafe_run_exit(denv)), 0)
    var raw_encoded = codec.encode_raw(1, None, memory)
    assert_equal(success(raw_encoded._unsafe_run_exit(eenv)), 0)
    var raw_validated = codec.validate_raw(1, None, memory)
    assert_equal(success(raw_validated._unsafe_run_exit(eenv)), 0)
    var raw_output = codec.write_raw(
        9, JsonWriter.new(JsonWriterPolicy(64, 8), memory), memory
    )
    var raw_writer = success(raw_output._unsafe_run_exit(eenv))
    assert_equal(len(raw_writer^.finish()), 1)
    _ = codec^
    var expired = escape.value().value().decode(1, memory)
    assert_equal(
        failure_kind(expired._unsafe_run_exit(denv)),
        SchemaIssueKind.invalid_definition,
    )


def main() raises:
    recursive_directions()
    recursive_borrowed_default()


def decode_payload(
    var value: Int, mut env: DecodeEnv
) -> BoundedExit[Payload, SchemaIssue, 0]:
    return .success(Payload(value))


def encode_payload(
    var value: Payload, mut env: EncodeEnv
) -> BoundedExit[Int, SchemaIssue, 0]:
    return .success(value.number)


@fieldwise_init
struct PayloadDecode(
    Movable,
    def(
        var Int, var Optional[ParseContext]
    ) -> Effect[Payload, SchemaIssue, DecodeEnv],
):
    var memory: PreparedMemory

    def __call__(
        self, var value: Int, var context: Optional[ParseContext]
    ) -> Effect[Payload, SchemaIssue, DecodeEnv]:
        try:
            var frames = self.memory.try_clone()
            return Effect[Payload, SchemaIssue, DecodeEnv].leaf_once_bounded[
                Int, 0, decode_payload, memory_issue
            ](value, frames)
        except error:
            return .refused(error^, memory_issue)


@fieldwise_init
struct PayloadEncode(
    Movable,
    def(
        var Payload, var Optional[ParseContext]
    ) -> Effect[Int, SchemaIssue, EncodeEnv],
):
    var memory: PreparedMemory

    def __call__(
        self, var value: Payload, var context: Optional[ParseContext]
    ) -> Effect[Int, SchemaIssue, EncodeEnv]:
        try:
            var frames = self.memory.try_clone()
            return Effect[Int, SchemaIssue, EncodeEnv].leaf_once_bounded[
                Payload, 0, encode_payload, memory_issue
            ](value^, frames)
        except error:
            return .refused(error^, memory_issue)


comptime PayloadRecursive = BoxedCodec[Payload, Int, DecodeEnv, EncodeEnv]


@fieldwise_init
struct PayloadBuild(
    Movable, def(var PayloadRecursive) -> Outcome[PayloadRecursive, SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, var backedge: PayloadRecursive
    ) -> Outcome[PayloadRecursive, SchemaIssue]:
        from effect.schema.effect import into_effect
        from protocols import Direction

        try:
            var source = Direction(
                SchemaAst.new(SchemaShape.opaque(), self.memory)
            )
            var codec = into_effect[Direction, DecodeEnv, EncodeEnv](source^)
            var callbacks = CallbackCodec[
                Payload, Int, DecodeEnv, EncodeEnv, PayloadDecode, PayloadEncode
            ].with_context(
                SchemaAst.new(SchemaShape.opaque(), self.memory),
                PayloadDecode(self.memory.try_clone()),
                PayloadEncode(self.memory.try_clone()),
                self.memory,
            )
            callbacks = callbacks^.with_default_witness(codec^, self.memory)
            return .success(
                PayloadRecursive.from_codec(callbacks^, self.memory)
            )
        except:
            return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))


def recursive_borrowed_default() raises:
    var memory = PreparedMemory(512, 32768)
    var build = PayloadBuild(memory.try_clone())
    var codec = recursive_codec_named[
        Payload, Int, DecodeEnv, EncodeEnv, type_of(shape), PayloadBuild
    ]("validated", shape, build^, memory)
    assert_true(codec.has_default_validator())
    var context: Optional[ParseContext] = None
    var payload = Payload(3)
    codec.validate_default_in_ref(payload, context)
    assert_equal(payload.number, 3)
