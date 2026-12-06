"""Independent environment projection for stored directional callbacks."""
from ..effect import RawCodec, _memory
from std.builtin.rebind import rebind_var
from ..ast import HasSchemaAst
from ..context import ParseContext
from ..issue import SchemaIssue
from ..owned_writer import JsonWriter
from .directions import CallbackCodec
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError


@fieldwise_init
struct _Decode[C: RawCodec](
    Movable,
    def(
        var C.Encoded, var Optional[ParseContext]
    ) -> Effect[C.A, SchemaIssue, C.DecodeEnv],
):
    var source: SharedSlot[Self.C]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.C.Encoded, var context: Optional[ParseContext]
    ) -> Effect[Self.C.A, SchemaIssue, Self.C.DecodeEnv]:
        try:
            var memory = self.memory.try_clone()
            return self.source.value().decode_raw(value^, context^, memory)
        except error:
            return .refused(error^, _memory)


@fieldwise_init
struct _Encode[C: RawCodec](
    Movable,
    def(
        var C.A, var Optional[ParseContext]
    ) -> Effect[C.Encoded, SchemaIssue, C.EncodeEnv],
):
    var source: SharedSlot[Self.C]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.C.A, var context: Optional[ParseContext]
    ) -> Effect[Self.C.Encoded, SchemaIssue, Self.C.EncodeEnv]:
        try:
            var memory = self.memory.try_clone()
            return self.source.value().encode_raw(value^, context^, memory)
        except error:
            return .refused(error^, _memory)


def _project_decode[
    C: RawCodec,
    Outer: HasMemory,
    P: def(Outer) raises MemoryError -> C.DecodeEnv,
    Inner: HasMemory & Deinitable,
](project: SharedSlot[P], outer: Outer) raises MemoryError -> Inner:
    comptime assert Inner == C.DecodeEnv
    return rebind_var[Inner](project.value()(outer))


def _project_encode[
    C: RawCodec,
    Outer: HasMemory,
    P: def(Outer) raises MemoryError -> C.EncodeEnv,
    Inner: HasMemory & Deinitable,
](project: SharedSlot[P], outer: Outer) raises MemoryError -> Inner:
    comptime assert Inner == C.EncodeEnv
    return rebind_var[Inner](project.value()(outer))


@fieldwise_init
struct _ProvidedDecode[
    C: RawCodec,
    Outer: HasMemory & Deinitable,
    P: def(Outer) raises MemoryError -> C.DecodeEnv,
    Inner: HasMemory & Deinitable,
](
    Movable,
    def(
        var C.Encoded, var Optional[ParseContext]
    ) -> Effect[C.A, SchemaIssue, Outer],
):
    var source: SharedSlot[Self.C]
    var project: SharedSlot[Self.P]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.C.Encoded, var context: Optional[ParseContext]
    ) -> Effect[Self.C.A, SchemaIssue, Self.Outer]:
        try:
            var memory = self.memory.try_clone()
            var source = self.source.value().decode_raw(
                value^, context^, memory
            )
            comptime assert Self.Inner == Self.C.DecodeEnv
            var owned = rebind_var[Effect[Self.C.A, SchemaIssue, Self.Inner]](
                source^
            )
            var construction = EffectConstruction[SchemaIssue, Self.Outer](
                memory.try_clone(), _memory
            )
            return owned^.provide_some_with_storage[
                SharedSlot[Self.P],
                Self.Outer,
                _project_decode[Self.C, Self.Outer, Self.P, Self.Inner],
                Self.Inner,
            ](construction, self.project.try_clone())
        except error:
            return .refused(error^, _memory)


@fieldwise_init
struct _ProvidedEncode[
    C: RawCodec,
    Outer: HasMemory & Deinitable,
    P: def(Outer) raises MemoryError -> C.EncodeEnv,
    Inner: HasMemory & Deinitable,
](
    Movable,
    def(
        var C.A, var Optional[ParseContext]
    ) -> Effect[C.Encoded, SchemaIssue, Outer],
):
    var source: SharedSlot[Self.C]
    var project: SharedSlot[Self.P]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.C.A, var context: Optional[ParseContext]
    ) -> Effect[Self.C.Encoded, SchemaIssue, Self.Outer]:
        try:
            var memory = self.memory.try_clone()
            var source = self.source.value().encode_raw(
                value^, context^, memory
            )
            comptime assert Self.Inner == Self.C.EncodeEnv
            var owned = rebind_var[
                Effect[Self.C.Encoded, SchemaIssue, Self.Inner]
            ](source^)
            var construction = EffectConstruction[SchemaIssue, Self.Outer](
                memory.try_clone(), _memory
            )
            return owned^.provide_some_with_storage[
                SharedSlot[Self.P],
                Self.Outer,
                _project_encode[Self.C, Self.Outer, Self.P, Self.Inner],
                Self.Inner,
            ](construction, self.project.try_clone())
        except error:
            return .refused(error^, _memory)


@fieldwise_init
struct _Validation[C: RawCodec](
    Movable,
    def(
        var C.A, var Optional[ParseContext]
    ) -> Effect[C.A, SchemaIssue, C.EncodeEnv],
):
    var source: SharedSlot[Self.C]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.C.A, var context: Optional[ParseContext]
    ) -> Effect[Self.C.A, SchemaIssue, Self.C.EncodeEnv]:
        try:
            var memory = self.memory.try_clone()
            return self.source.value().validate_raw(value^, context^, memory)
        except error:
            return .refused(error^, _memory)


@fieldwise_init
struct _Write[C: RawCodec](
    Movable,
    def(
        var C.A, var JsonWriter
    ) -> Effect[JsonWriter, SchemaIssue, C.EncodeEnv],
):
    var source: SharedSlot[Self.C]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.C.A, var writer: JsonWriter
    ) -> Effect[JsonWriter, SchemaIssue, Self.C.EncodeEnv]:
        try:
            var memory = self.memory.try_clone()
            return self.source.value().write_raw(value^, writer^, memory)
        except error:
            return .refused(error^, _memory)


@fieldwise_init
struct _ProvidedValidation[
    C: RawCodec,
    Outer: HasMemory & Deinitable,
    P: def(Outer) raises MemoryError -> C.EncodeEnv,
    Inner: HasMemory & Deinitable,
](
    Movable,
    def(var C.A, var Optional[ParseContext]) -> Effect[C.A, SchemaIssue, Outer],
):
    var source: SharedSlot[Self.C]
    var project: SharedSlot[Self.P]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.C.A, var context: Optional[ParseContext]
    ) -> Effect[Self.C.A, SchemaIssue, Self.Outer]:
        try:
            var memory = self.memory.try_clone()
            var source = self.source.value().validate_raw(
                value^, context^, memory
            )
            comptime assert Self.Inner == Self.C.EncodeEnv
            var owned = rebind_var[Effect[Self.C.A, SchemaIssue, Self.Inner]](
                source^
            )
            var construction = EffectConstruction[SchemaIssue, Self.Outer](
                memory.try_clone(), _memory
            )
            return owned^.provide_some_with_storage[
                SharedSlot[Self.P],
                Self.Outer,
                _project_encode[Self.C, Self.Outer, Self.P, Self.Inner],
                Self.Inner,
            ](construction, self.project.try_clone())
        except error:
            return .refused(error^, _memory)


@fieldwise_init
struct _ProvidedWrite[
    C: RawCodec,
    Outer: HasMemory & Deinitable,
    P: def(Outer) raises MemoryError -> C.EncodeEnv,
    Inner: HasMemory & Deinitable,
](
    Movable,
    def(var C.A, var JsonWriter) -> Effect[JsonWriter, SchemaIssue, Outer],
):
    var source: SharedSlot[Self.C]
    var project: SharedSlot[Self.P]
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.C.A, var writer: JsonWriter
    ) -> Effect[JsonWriter, SchemaIssue, Self.Outer]:
        try:
            var memory = self.memory.try_clone()
            var source = self.source.value().write_raw(value^, writer^, memory)
            comptime assert Self.Inner == Self.C.EncodeEnv
            var owned = rebind_var[Effect[JsonWriter, SchemaIssue, Self.Inner]](
                source^
            )
            var construction = EffectConstruction[SchemaIssue, Self.Outer](
                memory.try_clone(), _memory
            )
            return owned^.provide_some_with_storage[
                SharedSlot[Self.P],
                Self.Outer,
                _project_encode[Self.C, Self.Outer, Self.P, Self.Inner],
                Self.Inner,
            ](construction, self.project.try_clone())
        except error:
            return .refused(error^, _memory)


def provide_decode[
    C: RawCodec,
    Outer: HasMemory & Deinitable,
    P: def(Outer) raises MemoryError -> C.DecodeEnv,
    Inner: HasMemory & Deinitable = C.DecodeEnv,
](
    var source: C, var project: P, memory: PreparedMemory
) raises MemoryError -> CallbackCodec[
    C.A,
    C.Encoded,
    Outer,
    C.EncodeEnv,
    _ProvidedDecode[C, Outer, P, Inner],
    _Encode[C],
]:
    var metadata = source.ast().try_clone()
    var owner = memory.reserve[C]().initialize(source^).share()
    var projection = memory.reserve[P]().initialize(project^).share()
    var decoder = _ProvidedDecode[C, Outer, P, Inner](
        owner.try_clone(), projection^, memory.try_clone()
    )
    var encoder = _Encode[C](owner.try_clone(), memory.try_clone())
    var result = CallbackCodec[
        C.A,
        C.Encoded,
        Outer,
        C.EncodeEnv,
        _ProvidedDecode[C, Outer, P, Inner],
        _Encode[C],
    ].with_context(metadata^, decoder^, encoder^, memory)
    if owner.value().has_validator():
        result = result^.with_context_validator(
            _Validation[C](owner.try_clone(), memory.try_clone()), memory
        )
    if owner.value().has_writer():
        result = result^.with_writer(
            _Write[C](owner.try_clone(), memory.try_clone()), memory
        )
    return result^.with_default_witness(owner.value().try_clone(), memory)


def provide_encode[
    C: RawCodec,
    Outer: HasMemory & Deinitable,
    P: def(Outer) raises MemoryError -> C.EncodeEnv,
    Inner: HasMemory & Deinitable = C.EncodeEnv,
](
    var source: C, var project: P, memory: PreparedMemory
) raises MemoryError -> CallbackCodec[
    C.A,
    C.Encoded,
    C.DecodeEnv,
    Outer,
    _Decode[C],
    _ProvidedEncode[C, Outer, P, Inner],
]:
    var metadata = source.ast().try_clone()
    var owner = memory.reserve[C]().initialize(source^).share()
    var projection = memory.reserve[P]().initialize(project^).share()
    var decoder = _Decode[C](owner.try_clone(), memory.try_clone())
    var encoder = _ProvidedEncode[C, Outer, P, Inner](
        owner.try_clone(), projection.try_clone(), memory.try_clone()
    )
    var result = CallbackCodec[
        C.A,
        C.Encoded,
        C.DecodeEnv,
        Outer,
        _Decode[C],
        _ProvidedEncode[C, Outer, P, Inner],
    ].with_context(metadata^, decoder^, encoder^, memory)
    if owner.value().has_validator():
        result = result^.with_context_validator(
            _ProvidedValidation[C, Outer, P, Inner](
                owner.try_clone(), projection.try_clone(), memory.try_clone()
            ),
            memory,
        )
    if owner.value().has_writer():
        result = result^.with_writer(
            _ProvidedWrite[C, Outer, P, Inner](
                owner.try_clone(), projection^, memory.try_clone()
            ),
            memory,
        )
    return result^.with_default_witness(owner.value().try_clone(), memory)
