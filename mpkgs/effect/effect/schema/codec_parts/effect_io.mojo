"""Lazy fresh inputs and checked document completion over the canonical graph."""
from ..effect import ContextualCodec, _memory
from ..owned_writer import JsonWriter, JsonWriterPolicy
from ..issue import SchemaIssue
from ...encoding.owned import EncodingBytes
from ...core.computation import Effect, HasMemory
from ...memory.storage import SharedSlot, PreparedMemory
from ...memory.admission import BoundedExit, BoundedFailureReason


@fieldwise_init
struct _Fresh[T: Movable & Deinitable, F: def() raises SchemaIssue -> T](
    Movable
):
    var factory: Self.F


def _fresh[
    T: Movable & Deinitable, F: def() raises SchemaIssue -> T, R: HasMemory
](capture: _Fresh[T, F], mut env: R) -> BoundedExit[T, SchemaIssue, 0]:
    try:
        return .success(capture.factory())
    except issue:
        return .failure(BoundedFailureReason[SchemaIssue, 0].expected(issue^))


@fieldwise_init
struct _Source[C: ContextualCodec](Movable):
    var codec: SharedSlot[Self.C]
    var memory: PreparedMemory


def _decode[
    C: ContextualCodec
](capture: _Source[C], var value: C.Encoded, mut env: C.DecodeEnv) -> Effect[
    C.A, SchemaIssue, C.DecodeEnv
]:
    try:
        var memory = capture.memory.try_clone()
        return capture.codec.value().decode_in(value^, None, memory)
    except error:
        return .refused(error^, _memory)


def _encode[
    C: ContextualCodec
](capture: _Source[C], var value: C.A, mut env: C.EncodeEnv) -> Effect[
    C.Encoded, SchemaIssue, C.EncodeEnv
]:
    try:
        var memory = capture.memory.try_clone()
        return capture.codec.value().encode_in(value^, None, memory)
    except error:
        return .refused(error^, _memory)


def decode_with[
    C: ContextualCodec, F: def() raises SchemaIssue -> C.Encoded
](source: C, var factory: F, mut memory: PreparedMemory) -> Effect[
    C.A, SchemaIssue, C.DecodeEnv
]:
    try:
        var capture = _Source[C](
            memory.reserve[C]().initialize(source.try_clone()).share(),
            memory.try_clone(),
        )
        var fresh = Effect[C.Encoded, SchemaIssue, C.DecodeEnv].leaf_bounded[
            _Fresh[C.Encoded, F], 0, _fresh[C.Encoded, F, C.DecodeEnv], _memory
        ](_Fresh(factory^), memory)
        return fresh^.bind_with[_Source[C], C.A, _decode[C], _memory](
            capture^, memory
        )
    except error:
        return .refused(error^, _memory)


def encode_with[
    C: ContextualCodec, F: def() raises SchemaIssue -> C.A
](source: C, var factory: F, mut memory: PreparedMemory) -> Effect[
    C.Encoded, SchemaIssue, C.EncodeEnv
]:
    try:
        var capture = _Source[C](
            memory.reserve[C]().initialize(source.try_clone()).share(),
            memory.try_clone(),
        )
        var fresh = Effect[C.A, SchemaIssue, C.EncodeEnv].leaf_bounded[
            _Fresh[C.A, F], 0, _fresh[C.A, F, C.EncodeEnv], _memory
        ](_Fresh(factory^), memory)
        return fresh^.bind_with[_Source[C], C.Encoded, _encode[C], _memory](
            capture^, memory
        )
    except error:
        return .refused(error^, _memory)


def _finish[
    R: HasMemory
](var writer: JsonWriter, mut env: R) -> BoundedExit[
    EncodingBytes, SchemaIssue, 0
]:
    try:
        return .success(writer^.finish())
    except issue:
        return .failure(BoundedFailureReason[SchemaIssue, 0].expected(issue^))


def _finished[
    R: HasMemory
](memory: PreparedMemory, var writer: JsonWriter, mut env: R) -> Effect[
    EncodingBytes, SchemaIssue, R
]:
    try:
        var selected = memory.try_clone()
        return Effect[EncodingBytes, SchemaIssue, R].leaf_once_bounded[
            JsonWriter, 0, _finish[R], _memory
        ](writer^, selected)
    except error:
        return .refused(error^, _memory)


def write_once[
    C: ContextualCodec
](
    source: C,
    var value: C.A,
    policy: JsonWriterPolicy,
    mut memory: PreparedMemory,
) -> Effect[EncodingBytes, SchemaIssue, C.EncodeEnv]:
    var writer: JsonWriter
    try:
        writer = JsonWriter.new(policy, memory)
    except issue:
        return Effect[EncodingBytes, SchemaIssue, C.EncodeEnv].from_result_once[
            _memory
        ](.failure(issue^), memory)
    try:
        var capture = memory.try_clone()
        var written = source.write_into_once(value^, writer^, memory)
        return written^.bind_with[
            PreparedMemory, EncodingBytes, _finished[C.EncodeEnv], _memory
        ](capture^, memory)
    except error:
        return .refused(error^, _memory)
