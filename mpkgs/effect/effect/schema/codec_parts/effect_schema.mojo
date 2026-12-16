"""One-way compatibility view retaining the genuine owned decode direction."""
from std.collections.string import StringSpan
from std.builtin.rebind import rebind_var
from ..effect import RawCodec, _memory
from ..ast import HasSchemaAst, SchemaAst
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind
from ..json import JsonValue, PreparedJsonParserPool, JsonParser
from ...core.computation import Effect, EffectConstruction, Exit, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...memory.admission import BoundedExit, BoundedFailureReason
from ...encoding.bytes import SharedPreparedBytes
from ...encoding.text import RegionalText


def _claimed_json[
    R: HasMemory
](var value: JsonValue, mut env: R) -> Exit[JsonValue, SchemaIssue]:
    return .success(value^)


def _consumed() -> SchemaIssue:
    return SchemaIssue(SchemaIssueKind.input_consumed)


@fieldwise_init
struct _Decode[C: RawCodec](Movable):
    var source: SharedSlot[Self.C]
    var memory: PreparedMemory


def _decode[
    C: RawCodec
](capture: _Decode[C], var value: JsonValue, mut env: C.DecodeEnv) -> Effect[
    C.A, SchemaIssue, C.DecodeEnv
] where (C.Encoded == JsonValue):
    try:
        var memory = capture.memory.try_clone()
        return capture.source.value().decode_raw(
            rebind_var[C.Encoded](value^), None, memory
        )
    except error:
        return .refused(error^, _memory)


@fieldwise_init
struct _Parse[C: HasSchemaAst](Movable, UnsafeAuditedCapture):
    var source: SharedSlot[Self.C]
    var text: SharedPreparedBytes
    var policy: ParsePolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()


def _parse[
    C: HasSchemaAst, R: HasMemory
](capture: _Parse[C], mut env: R) -> BoundedExit[JsonValue, SchemaIssue, 0]:
    try:
        var memory = env.memory().try_clone()
        var parser = JsonParser(memory)
        try:
            capture.source.value().ast().prepare(capture.policy.limits, memory)
            return .success(
                parser.parse(capture.text.as_span(), capture.policy)
            )
        except issue:
            return .failure(
                BoundedFailureReason[SchemaIssue, 0].expected(issue^)
            )
    except error:
        return .failure(
            BoundedFailureReason[SchemaIssue, 0].expected(
                SchemaIssue.backing(error)
            )
        )


@fieldwise_init
struct _ParseText[C: HasSchemaAst](Movable):
    var source: SharedSlot[Self.C]
    var text: RegionalText
    var policy: ParsePolicy


def _parse_text[
    C: HasSchemaAst, R: HasMemory
](capture: _ParseText[C], mut env: R) -> BoundedExit[JsonValue, SchemaIssue, 0]:
    try:
        var memory = env.memory().try_clone()
        var parser = JsonParser(memory)
        try:
            capture.source.value().ast().prepare(capture.policy.limits, memory)
            return .success(
                parser.parse(capture.text.as_span(), capture.policy)
            )
        except issue:
            return .failure(
                BoundedFailureReason[SchemaIssue, 0].expected(issue^)
            )
    except error:
        return .failure(
            BoundedFailureReason[SchemaIssue, 0].expected(
                SchemaIssue.backing(error)
            )
        )


def _decode_projected[
    C: RawCodec, R: HasMemory
](capture: _Decode[C], var value: JsonValue, mut env: R) -> Effect[
    C.A, SchemaIssue, R
] where (C.Encoded == JsonValue and C.DecodeEnv == R):
    try:
        var memory = capture.memory.try_clone()
        return rebind_var[Effect[C.A, SchemaIssue, R]](
            capture.source.value().decode_raw(
                rebind_var[C.Encoded](value^), None, memory
            )
        )
    except error:
        return .refused(error^, _memory)


@fieldwise_init
struct EffectSchema[C: RawCodec](HasSchemaAst, Movable) where (
    C.Encoded == JsonValue
):
    comptime A = Self.C.A
    comptime DecodeEnv = Self.C.DecodeEnv
    var codec: Self.C

    def ast(ref self) -> ref[self] SchemaAst:
        return self.codec.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.codec.try_clone())

    def decode_once(
        self, var value: JsonValue, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        try:
            var plan = _Decode[Self.C](
                construction.reserve[Self.C]()
                .initialize(self.codec.try_clone())
                .share(),
                construction.try_clone(),
            )
            var selected = EffectConstruction[SchemaIssue, Self.DecodeEnv](
                construction.try_clone(), _memory
            )
            var input = Effect[
                JsonValue, SchemaIssue, Self.DecodeEnv
            ].once_reason_with_storage[
                JsonValue, _claimed_json[Self.DecodeEnv], _consumed
            ](
                selected, value^
            )
            return input^.bind_with[
                _Decode[Self.C], Self.A, _decode[Self.C], _memory
            ](plan^, construction)
        except error:
            return .refused(error^, _memory)

    def parse[
        R: HasMemory = Self.DecodeEnv
    ](
        self,
        var text: SharedPreparedBytes,
        policy: ParsePolicy,
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, R] where (R == Self.DecodeEnv):
        try:
            var codec = (
                construction.reserve[Self.C]()
                .initialize(self.codec.try_clone())
                .share()
            )
            var plan = _Decode[Self.C](
                codec.try_clone(), construction.try_clone()
            )
            var parsed = Effect[JsonValue, SchemaIssue, R].leaf_bounded[
                _Parse[Self.C], 0, _parse[Self.C, R], _memory
            ](_Parse[Self.C](codec^, text^, policy), construction)
            return parsed^.bind_with[
                _Decode[Self.C], Self.A, _decode_projected[Self.C, R], _memory
            ](plan^, construction)
        except error:
            return .refused(error^, _memory)

    def parse[
        R: HasMemory = Self.DecodeEnv
    ](
        self,
        var text: RegionalText,
        policy: ParsePolicy,
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, R] where (R == Self.DecodeEnv):
        try:
            var codec = (
                construction.reserve[Self.C]()
                .initialize(self.codec.try_clone())
                .share()
            )
            var plan = _Decode[Self.C](
                codec.try_clone(), construction.try_clone()
            )
            var parsed = Effect[JsonValue, SchemaIssue, R].leaf_bounded[
                _ParseText[Self.C], 0, _parse_text[Self.C, R], _memory
            ](_ParseText[Self.C](codec^, text^, policy), construction)
            return parsed^.bind_with[
                _Decode[Self.C], Self.A, _decode_projected[Self.C, R], _memory
            ](plan^, construction)
        except error:
            return .refused(error^, _memory)

    def parse[
        R: HasMemory = Self.DecodeEnv
    ](
        self,
        var text: String,
        policy: ParsePolicy,
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, R] where (R == Self.DecodeEnv):
        try:
            var retained = RegionalText.from_text(
                StringSpan(text), construction
            )
            return self.parse[R](retained^, policy, construction)
        except error:
            return .refused(error^, _memory)


def as_effect_schema[
    C: RawCodec
](var codec: C) -> EffectSchema[C] where C.Encoded == JsonValue:
    return EffectSchema[C](codec^)
