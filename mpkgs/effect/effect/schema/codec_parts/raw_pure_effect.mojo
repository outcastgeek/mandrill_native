"""Exact public effect preflight around genuine borrowed pure callbacks."""
from ..codec import RawPureCodec
from ..context import ParseContext
from ..issue import SchemaIssue
from ..owned_writer import JsonWriter
from ..json import JsonValue
from ..validation import check_prepared_json
from .prepared_pure import _Input, _Write
from ...core.computation import HasMemory
from ...memory.admission import BoundedExit, BoundedFailureReason


def _representation[
    T: Movable & Deinitable
](value: T, mut context: ParseContext) raises SchemaIssue:
    comptime if T == JsonValue:
        var json = Pointer(to=value).unsafe_bitcast[JsonValue]()
        check_prepared_json(json[], context)


def decode[
    C: RawPureCodec,
    X: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](var input: _Input[C, C.Encoded, X, F], mut env: R) -> BoundedExit[C.A, X, 0]:
    var codec, value, context, mapper = input^.unpack()
    try:
        if context:
            context.value().visit()
            _representation(value, context.value())
        return .success(codec.decode_callback_ref(value, context))
    except issue:
        return .failure(
            BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
        )


def encode[
    C: RawPureCodec,
    X: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](var input: _Input[C, C.A, X, F], mut env: R) -> BoundedExit[C.Encoded, X, 0]:
    var codec, value, context, mapper = input^.unpack()
    var checked: Optional[ParseContext] = None
    try:
        if context:
            try:
                context.value().visit()
            except issue:
                return .failure(
                    BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
                )
            checked = context.value().try_clone()
    except error:
        return .failure(
            BoundedFailureReason[X, 0].expected(
                mapper.value()(SchemaIssue.backing(error))
            )
        )
    try:
        var encoded = codec.encode_callback_ref(value, context)
        if checked:
            _representation(encoded, checked.value())
        return .success(encoded^)
    except issue:
        return .failure(
            BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
        )


def decode_raw[
    C: RawPureCodec,
    X: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](var input: _Input[C, C.Encoded, X, F], mut env: R) -> BoundedExit[C.A, X, 0]:
    var codec, value, context, mapper = input^.unpack()
    try:
        return .success(codec.decode_callback_ref(value, context))
    except issue:
        return .failure(
            BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
        )


def encode_raw[
    C: RawPureCodec,
    X: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](var input: _Input[C, C.A, X, F], mut env: R) -> BoundedExit[C.Encoded, X, 0]:
    var codec, value, context, mapper = input^.unpack()
    try:
        return .success(codec.encode_callback_ref(value, context))
    except issue:
        return .failure(
            BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
        )


def validate_raw[
    C: RawPureCodec,
    X: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](var input: _Input[C, C.A, X, F], mut env: R) -> BoundedExit[C.A, X, 0]:
    var codec, value, context, mapper = input^.unpack()
    try:
        codec.validate_callback_ref(value, context)
        return .success(value^)
    except issue:
        return .failure(
            BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
        )


def write_raw[
    C: RawPureCodec,
    X: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](var input: _Write[C, X, F], mut env: R) -> BoundedExit[JsonWriter, X, 0]:
    var codec, value, writer, mapper = input^.unpack()
    try:
        codec.write_raw_ref(value, writer)
        return .success(writer^)
    except issue:
        return .failure(
            BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
        )
