"""Reusable pure decoding descriptions, distinct from bidirectional codecs."""
from .json import JsonValue, JsonParser
from .strings import SchemaString
from .issue import SchemaIssue
from .codec import ReusablePureCodec
from std.builtin.rebind import rebind
from ..core.computation import Effect, EffectConstruction
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    HasMemory,
    SharedErasedLease,
)


struct Schema[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _owner: SharedErasedLease
    var _invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], JsonValue
    ) thin -> Outcome[Self.A, Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The erased owner is admitted with the exact audited callback type below.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var unsafe_owner: SharedErasedLease,
        invoke: def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin], JsonValue
        ) thin -> Outcome[Self.A, Self.E],
    ):
        self._owner = unsafe_owner^
        self._invoke = invoke

    @staticmethod
    def from_decoder[
        F: def(JsonValue) -> Outcome[Self.A, Self.E]
    ](var decode: F, memory: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[F]()
        Self.audit_capture()
        return Self(
            unsafe_owner=memory.reserve[F]()
            .initialize(decode^)
            .erase()
            .share(),
            invoke=Self._call[F],
        )

    @staticmethod
    def _call[
        F: def(JsonValue) -> Outcome[Self.A, Self.E]
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin], value: JsonValue) -> Outcome[
        Self.A, Self.E
    ]:
        return pointer.unsafe_bitcast[F]()[](value)

    @staticmethod
    def from_option_decoder[
        F: def(JsonValue) -> Optional[Self.A], G: def(JsonValue) -> Self.E
    ](
        var decode: F, var on_invalid: G, memory: PreparedMemory
    ) raises MemoryError -> Self:
        var callbacks = _OptionDecoder[Self.A, Self.E, F, G](
            decode^, on_invalid^
        )
        require_owned_capture[F]()
        require_owned_capture[G]()
        Self.audit_capture()
        # Store the pair directly: both callbacks share precisely the same lifetime.
        return Self(
            unsafe_owner=memory.reserve[_OptionDecoder[Self.A, Self.E, F, G]]()
            .initialize(callbacks^)
            .erase()
            .share(),
            invoke=Self._option[F, G],
        )

    @staticmethod
    def _option[
        F: def(JsonValue) -> Optional[Self.A], G: def(JsonValue) -> Self.E
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin], value: JsonValue) -> Outcome[
        Self.A, Self.E
    ]:
        var pair = pointer.unsafe_bitcast[
            _OptionDecoder[Self.A, Self.E, F, G]
        ]()
        var decoded = pair[].decode(value)
        if decoded:
            return Outcome[Self.A, Self.E].success(decoded.take())
        return Outcome[Self.A, Self.E].failure(pair[].invalid(value))

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._owner.try_clone(), invoke=self._invoke)

    def decode[
        R: HasMemory
    ](
        self, var value: JsonValue, construction: EffectConstruction[Self.E, R]
    ) -> Effect[Self.A, Self.E, R]:
        var retained: Self
        try:
            retained = self.try_clone()
        except error:
            return Effect[Self.A, Self.E, R].refused(
                error^, construction._on_memory
            )
        comptime Capture = _Decode[Self.A, Self.E]
        return Effect[Self.A, Self.E, R]._leaf_with_storage[
            Capture, Capture.apply[R]
        ](construction, Capture(retained^, value^))

    def parse[
        R: HasMemory, F: def(var SchemaIssue) -> Self.E
    ](
        self,
        var text: SchemaString,
        var on_syntax_error: F,
        construction: EffectConstruction[Self.E, R],
    ) -> Effect[Self.A, Self.E, R]:
        var retained: Self
        var selected: EffectConstruction[Self.E, R]
        try:
            retained = self.try_clone()
            selected = construction.try_clone()
        except error:
            return Effect[Self.A, Self.E, R].refused(
                error^, construction._on_memory
            )
        comptime Capture = _Parse[Self.A, Self.E, R, F]
        return Effect[Self.A, Self.E, R]._leaf_with_storage[
            Capture, Capture.apply
        ](construction, Capture(retained^, text^, on_syntax_error^, selected^))


@fieldwise_init
struct _OptionDecoder[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: def(JsonValue) -> Optional[A],
    G: def(JsonValue) -> E,
](Movable):
    var decode: Self.F
    var invalid: Self.G


@fieldwise_init
struct _Decode[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var schema: Schema[Self.A, Self.E]
    var value: JsonValue

    @staticmethod
    def apply[
        R: HasMemory
    ](capture: Self, mut environment: R) -> Outcome[Self.A, Self.E]:
        return capture.schema._invoke(
            capture.schema._owner._unsafe_data(), capture.value
        )


@fieldwise_init
struct _Parse[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> E,
](Movable):
    var schema: Schema[Self.A, Self.E]
    var text: SchemaString
    var syntax: Self.F
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    def apply(
        capture: Self, mut environment: Self.R
    ) -> Outcome[Self.A, Self.E]:
        var parser: JsonParser
        try:
            parser = JsonParser(environment.memory())
        except error:
            return Outcome[Self.A, Self.E].failure(
                capture.construction.capacity_error(error)
            )
        var value: JsonValue
        try:
            value = parser.parse_unconfigured(capture.text.as_span())
        except issue:
            if issue.memory:
                return Outcome[Self.A, Self.E].failure(
                    capture.construction.capacity_error(issue.memory.take())
                )
            return Outcome[Self.A, Self.E].failure(capture.syntax(issue^))
        return capture.schema._invoke(
            capture.schema._owner._unsafe_data(), value
        )


@fieldwise_init
struct _PureDecoder[
    C: ReusablePureCodec, E: Movable & Deinitable, F: def(var SchemaIssue) -> E
](Movable, def(JsonValue) -> Outcome[C.A, E]) where (C.Encoded == JsonValue):
    var codec: Self.C
    var issue: Self.F

    def __call__(self, value: JsonValue) -> Outcome[Self.C.A, Self.E]:
        try:
            return .success(
                self.codec.decode_ref(rebind[Self.C.Encoded](value))
            )
        except issue:
            return .failure(self.issue(issue^))


def pure_to_schema[
    C: ReusablePureCodec, E: Movable & Deinitable, F: def(var SchemaIssue) -> E
](codec: C, var issue: F, memory: PreparedMemory) raises MemoryError -> Schema[
    C.A, E
] where (C.Encoded == JsonValue):
    """Retain a genuine borrowed pure JSON decoder with its domain-error mapper.
    """
    return Schema[C.A, E].from_decoder(
        _PureDecoder[C, E, F](codec.try_clone(), issue^), memory
    )
