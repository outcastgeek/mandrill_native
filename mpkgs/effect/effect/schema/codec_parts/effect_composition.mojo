"""Raw callback composition with one public directional traversal boundary."""
from ..effect import RawCodec, _memory
from ..ast import HasSchemaAst, SchemaAst, SchemaShape
from ..ast_text import SchemaText
from ..context import ParseContext
from ..issue import SchemaIssue
from ..owned_writer import JsonWriter
from .directions import CallbackCodec
from ...core.computation import Effect, HasMemory
from ...core.outcome import Outcome
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError


def _after[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
    F: def(var A) -> Effect[B, SchemaIssue, R],
](callback: SharedSlot[F], var value: A, mut env: R) -> Effect[
    B, SchemaIssue, R
]:
    return callback.value()(value^)


@fieldwise_init
struct _Decode[
    C: RawCodec,
    B: Movable & Deinitable,
    F: def(var C.A) -> Effect[B, SchemaIssue, C.DecodeEnv],
](
    Movable,
    def(
        var C.Encoded, var Optional[ParseContext]
    ) -> Effect[B, SchemaIssue, C.DecodeEnv],
):
    var source: SharedSlot[Self.C]
    var callback: SharedSlot[Self.F]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.C.Encoded, var context: Optional[ParseContext]
    ) -> Effect[Self.B, SchemaIssue, Self.C.DecodeEnv]:
        try:
            var memory = self.memory.try_clone()
            var after = self.callback.try_clone()
            var decoded = self.source.value().decode_raw(
                value^, context^, memory
            )
            return decoded^.bind_with[
                SharedSlot[Self.F],
                Self.B,
                _after[Self.C.A, Self.B, Self.C.DecodeEnv, Self.F],
                _memory,
            ](after^, memory)
        except error:
            return .refused(error^, _memory)


@fieldwise_init
struct _EncodeContext[C: RawCodec](Movable):
    var source: SharedSlot[Self.C]
    var context: Optional[ParseContext]
    var memory: PreparedMemory


def _encoded[
    C: RawCodec
](capture: _EncodeContext[C], var value: C.A, mut env: C.EncodeEnv) -> Effect[
    C.Encoded, SchemaIssue, C.EncodeEnv
]:
    try:
        var memory = capture.memory.try_clone()
        var context: Optional[ParseContext] = None
        if capture.context:
            context = capture.context.value().try_clone()
        return capture.source.value().encode_raw(value^, context^, memory)
    except error:
        return .refused(error^, _memory)


@fieldwise_init
struct _Encode[
    C: RawCodec,
    B: Movable & Deinitable,
    F: def(var B) -> Effect[C.A, SchemaIssue, C.EncodeEnv],
](
    Movable,
    def(
        var B, var Optional[ParseContext]
    ) -> Effect[C.Encoded, SchemaIssue, C.EncodeEnv],
):
    var source: SharedSlot[Self.C]
    var callback: SharedSlot[Self.F]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.B, var context: Optional[ParseContext]
    ) -> Effect[Self.C.Encoded, SchemaIssue, Self.C.EncodeEnv]:
        try:
            var memory = self.memory.try_clone()
            var selected = _EncodeContext[Self.C](
                self.source.try_clone(), context^, memory.try_clone()
            )
            var projected = self.callback.value()(value^)
            return projected^.bind_with[
                _EncodeContext[Self.C],
                Self.C.Encoded,
                _encoded[Self.C],
                _memory,
            ](selected^, memory)
        except error:
            return .refused(error^, _memory)


@fieldwise_init
struct _WriterContext[C: RawCodec](Movable):
    var source: SharedSlot[Self.C]
    var memory: PreparedMemory


def _written[
    C: RawCodec
](
    capture: _WriterContext[C],
    var input: Tuple[C.A, JsonWriter],
    mut env: C.EncodeEnv,
) -> Effect[JsonWriter, SchemaIssue, C.EncodeEnv]:
    var value, writer = input^
    try:
        var memory = capture.memory.try_clone()
        return capture.source.value().write_raw(value^, writer^, memory)
    except error:
        return .refused(error^, _memory)


@fieldwise_init
struct _Write[
    C: RawCodec,
    B: Movable & Deinitable,
    F: def(var B) -> Effect[C.A, SchemaIssue, C.EncodeEnv],
](
    Movable,
    def(var B, var JsonWriter) -> Effect[JsonWriter, SchemaIssue, C.EncodeEnv],
):
    var source: SharedSlot[Self.C]
    var callback: SharedSlot[Self.F]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.B, var writer: JsonWriter
    ) -> Effect[JsonWriter, SchemaIssue, Self.C.EncodeEnv]:
        try:
            var memory = self.memory.try_clone()
            var capture = _WriterContext[Self.C](
                self.source.try_clone(), memory.try_clone()
            )
            var output = Effect[
                JsonWriter, SchemaIssue, Self.C.EncodeEnv
            ].from_result_once[_memory](
                Outcome[JsonWriter, SchemaIssue].success(writer^), memory
            )
            var projected = self.callback.value()(value^)
            var paired = projected^.zip[JsonWriter, _memory](output^, memory)
            return paired^.bind_with[
                _WriterContext[Self.C], JsonWriter, _written[Self.C], _memory
            ](capture^, memory)
        except error:
            return .refused(error^, _memory)


def transform_effectful[
    C: RawCodec,
    B: Movable & Deinitable,
    After: def(var C.A) -> Effect[B, SchemaIssue, C.DecodeEnv],
    Before: def(var B) -> Effect[C.A, SchemaIssue, C.EncodeEnv],
](
    var source: C, var after: After, var before: Before, memory: PreparedMemory
) raises SchemaIssue -> CallbackCodec[
    B,
    C.Encoded,
    C.DecodeEnv,
    C.EncodeEnv,
    _Decode[C, B, After],
    _Encode[C, B, Before],
]:
    var source_slot: SharedSlot[C]
    var after_slot: SharedSlot[After]
    var before_slot: SharedSlot[Before]
    var ast: SchemaAst
    try:
        ast = source.ast().try_clone()
        source_slot = memory.reserve[C]().initialize(source^).share()
        after_slot = memory.reserve[After]().initialize(after^).share()
        before_slot = memory.reserve[Before]().initialize(before^).share()
    except error:
        raise SchemaIssue.backing(error)
    var shape = SchemaShape.encoded_view(ast^, memory)
    var metadata = source_slot.value().ast().derive(shape^, memory)
    try:
        var decoder = _Decode[C, B, After](
            source_slot.try_clone(), after_slot^, memory.try_clone()
        )
        var encoder = _Encode[C, B, Before](
            source_slot.try_clone(), before_slot.try_clone(), memory.try_clone()
        )
        var transformed = CallbackCodec[
            B,
            C.Encoded,
            C.DecodeEnv,
            C.EncodeEnv,
            _Decode[C, B, After],
            _Encode[C, B, Before],
        ].with_context(metadata^, decoder^, encoder^, memory)
        if source_slot.value().has_writer():
            var writing = _Write[C, B, Before](
                source_slot^, before_slot^, memory.try_clone()
            )
            return transformed^.with_writer(writing^, memory)
        return transformed^
    except error:
        raise SchemaIssue.backing(error)


@fieldwise_init
struct _ValidationContext[C: RawCodec](Movable):
    var source: SharedSlot[Self.C]
    var context: Optional[ParseContext]
    var memory: PreparedMemory


def _validated[
    C: RawCodec
](
    capture: _ValidationContext[C], var value: C.A, mut env: C.EncodeEnv
) -> Effect[C.A, SchemaIssue, C.EncodeEnv]:
    try:
        var memory = capture.memory.try_clone()
        var context: Optional[ParseContext] = None
        if capture.context:
            context = capture.context.value().try_clone()
        return capture.source.value().validate_in(value^, context^, memory)
    except error:
        return .refused(error^, _memory)


@fieldwise_init
struct _RefineValidation[
    C: RawCodec, F: def(var C.A) -> Effect[C.A, SchemaIssue, C.EncodeEnv]
](
    Movable,
    def(
        var C.A, var Optional[ParseContext]
    ) -> Effect[C.A, SchemaIssue, C.EncodeEnv],
):
    var source: SharedSlot[Self.C]
    var callback: SharedSlot[Self.F]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.C.A, var context: Optional[ParseContext]
    ) -> Effect[Self.C.A, SchemaIssue, Self.C.EncodeEnv]:
        try:
            var memory = self.memory.try_clone()
            var capture = _ValidationContext[Self.C](
                self.source.try_clone(), context^, memory.try_clone()
            )
            var checked = self.callback.value()(value^)
            return checked^.bind_with[
                _ValidationContext[Self.C],
                Self.C.A,
                _validated[Self.C],
                _memory,
            ](capture^, memory)
        except error:
            return .refused(error^, _memory)


def refine_effectful[
    C: RawCodec,
    After: def(var C.A) -> Effect[C.A, SchemaIssue, C.DecodeEnv],
    Before: def(var C.A) -> Effect[C.A, SchemaIssue, C.EncodeEnv],
](
    var source: C,
    var name: SchemaText,
    var after: After,
    var before: Before,
    memory: PreparedMemory,
) raises SchemaIssue -> CallbackCodec[
    C.A,
    C.Encoded,
    C.DecodeEnv,
    C.EncodeEnv,
    _Decode[C, C.A, After],
    _Encode[C, C.A, Before],
]:
    var refined = transform_effectful[C, C.A, After, Before](
        source^, after^, before^, memory
    )
    var metadata: SchemaAst
    try:
        metadata = refined.ast().try_clone()
    except error:
        raise SchemaIssue.backing(error)
    var shape = SchemaShape.checked(metadata^, name^, memory)
    var checked = refined.ast().derive(shape^, memory)
    refined.metadata = checked^
    if refined.directions.value().decode.source.value().has_validator():
        try:
            var validator = _RefineValidation[C, Before](
                refined.directions.value().decode.source.try_clone(),
                refined.directions.value().encode.callback.try_clone(),
                memory.try_clone(),
            )
            return refined^.with_context_validator(validator^, memory)
        except error:
            raise SchemaIssue.backing(error)
    return refined^


from ...encoding.bytes import SharedPreparedBytes
