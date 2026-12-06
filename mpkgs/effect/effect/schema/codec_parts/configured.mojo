"""Eager schema preparation and cold invocations with fresh selected contexts."""
from std.builtin.rebind import rebind_var
from ..effect import ContextualCodec, _memory
from ..ast import HasSchemaAst, SchemaAst
from ..context import ParseContext, SchemaPolicy
from ..context_pool import PreparedParseContextPool
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource
from ..json import JsonValue, JsonParser, PreparedJsonParserPool
from ..document import PreparedJsonParseReservation
from ..validation import check_prepared_json
from ...encoding.bytes import SharedPreparedBytes
from ...core.computation import Effect, EffectConstruction, Exit, HasMemory
from ...core.outcome import FailureReason
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError


comptime _InputType[
    C: ContextualCodec, direction: Int
] = C.Encoded if direction == 0 else C.A
comptime _OutputType[
    C: ContextualCodec, direction: Int
] = C.Encoded if direction == 1 else C.A
comptime _Environment[
    C: ContextualCodec, direction: Int
] = C.DecodeEnv if direction == 0 else C.EncodeEnv


def _consumed() -> SchemaIssue:
    return SchemaIssue(SchemaIssueKind.input_consumed)


def _clone_pool(
    pool: Optional[PreparedParseContextPool],
) raises MemoryError -> Optional[PreparedParseContextPool]:
    if pool:
        return pool.value().try_clone()
    return None


@fieldwise_init
struct _Input[T: Movable & Deinitable](Movable):
    var value: Self.T
    var context: ParseContext

    def take_parts(deinit self) -> Tuple[Self.T, ParseContext]:
        return self.value^, self.context^


@fieldwise_init
struct _Fresh[T: Movable & Deinitable](Movable):
    var value: Self.T
    var policy: SchemaPolicy
    var pool: Optional[PreparedParseContextPool]

    def take_parts(
        deinit self,
    ) -> Tuple[Self.T, SchemaPolicy, Optional[PreparedParseContextPool]]:
        return self.value^, self.policy, self.pool^


def _fresh[
    T: Movable & Deinitable, R: HasMemory, json_check: Bool
](var capture: _Fresh[T], mut env: R) -> Exit[_Input[T], SchemaIssue]:
    var value, policy, pool = capture^.take_parts()
    var context: ParseContext
    try:
        if pool:
            context = pool.value().try_context(policy)
        else:
            context = ParseContext(policy, env.memory())
    except error:
        return .failure(
            FailureReason[SchemaIssue].expected(SchemaIssue.backing(error))
        )
    comptime if json_check:
        comptime assert (
            T == JsonValue
        ), "JSON checks require the encoded JSON role"
        try:
            check_prepared_json(
                Pointer(to=value).unsafe_bitcast[JsonValue]()[], context
            )
        except issue:
            return .failure(FailureReason[SchemaIssue].expected(issue^))
    return .success(_Input[T](value^, context^))


@fieldwise_init
struct _Next[C: ContextualCodec](Movable):
    var codec: SharedSlot[Self.C]
    var memory: PreparedMemory


def _next[
    C: ContextualCodec, direction: Int
](
    capture: _Next[C],
    var input: _Input[_InputType[C, direction]],
    mut env: _Environment[C, direction],
) -> Effect[_OutputType[C, direction], SchemaIssue, _Environment[C, direction]]:
    var value, context = input^.take_parts()
    try:
        var memory = capture.memory.try_clone()
        comptime if direction == 0:
            return rebind_var[
                Effect[
                    _OutputType[C, direction],
                    SchemaIssue,
                    _Environment[C, direction],
                ]
            ](
                capture.codec.value().decode_in(
                    rebind_var[C.Encoded](value^), Optional(context^), memory
                )
            )
        elif direction == 1:
            return rebind_var[
                Effect[
                    _OutputType[C, direction],
                    SchemaIssue,
                    _Environment[C, direction],
                ]
            ](
                capture.codec.value().encode_in(
                    rebind_var[C.A](value^), Optional(context^), memory
                )
            )
        else:
            return rebind_var[
                Effect[
                    _OutputType[C, direction],
                    SchemaIssue,
                    _Environment[C, direction],
                ]
            ](
                capture.codec.value().validate_in(
                    rebind_var[C.A](value^), Optional(context^), memory
                )
            )
    except error:
        return .refused(error^, _memory)


def _next_json[
    C: ContextualCodec
](
    capture: _Next[C], var input: _Input[JsonValue], mut env: C.DecodeEnv
) -> Effect[C.A, SchemaIssue, C.DecodeEnv] where (C.Encoded == JsonValue):
    var value, context = input^.take_parts()
    try:
        var memory = capture.memory.try_clone()
        return capture.codec.value().decode_in(
            rebind_var[C.Encoded](value^), Optional(context^), memory
        )
    except error:
        return .refused(error^, _memory)


@fieldwise_init
struct _Parse[T: Movable & Deinitable](Movable):
    var text: Self.T
    var policy: SchemaPolicy
    var pool: Optional[PreparedParseContextPool]
    var parser: Optional[PreparedJsonParserPool]


def _json_depth(var issue: SchemaIssue) -> SchemaIssue:
    if issue.kind == SchemaIssueKind.depth_limit or (
        issue.kind == SchemaIssueKind.limit_exceeded
        and issue.resource == SchemaResource.Depth
    ):
        issue.kind = SchemaIssueKind.limit_exceeded
        issue.resource = SchemaResource.JsonDepth
        issue.expected = 0
        issue.actual = 0
    return issue^


def _parse[
    T: Movable & Deinitable, R: HasMemory
](capture: _Parse[T], mut env: R) -> Exit[_Input[JsonValue], SchemaIssue]:
    var context: ParseContext
    var ordinary: Optional[JsonParser] = None
    try:
        if capture.parser:
            if not capture.pool:
                return .failure(
                    FailureReason[SchemaIssue].expected(
                        SchemaIssue.backing(
                            MemoryError(MemoryError.UnsupportedRunContract)
                        )
                    )
                )
            context = capture.pool.value().try_json_context(capture.policy)
        else:
            if capture.pool:
                context = capture.pool.value().try_context(capture.policy)
            else:
                context = ParseContext(capture.policy, env.memory())
            ordinary = JsonParser(env.memory())
    except error:
        return .failure(
            FailureReason[SchemaIssue].expected(SchemaIssue.backing(error))
        )
    var policy = capture.policy.parse
    policy.limits.depth = capture.policy.json_depth
    var value: JsonValue
    try:
        comptime if T == String:
            var text = Pointer(to=capture.text).unsafe_bitcast[String]()
            if capture.parser:
                value = capture.parser.value().parse_with_policy(
                    text[].as_bytes(), policy
                )
            else:
                value = ordinary.value().parse(text[].as_bytes(), policy)
        else:
            comptime assert (
                T == SharedPreparedBytes
            ), "parse captures require an owned text carrier"
            var text = Pointer(to=capture.text).unsafe_bitcast[
                SharedPreparedBytes
            ]()
            if capture.parser:
                value = capture.parser.value().parse_with_policy(
                    text[].as_span(), policy
                )
            else:
                value = ordinary.value().parse(text[].as_span(), policy)
    except issue:
        return .failure(
            FailureReason[SchemaIssue].expected(_json_depth(issue^))
        )
    try:
        check_prepared_json(value, context)
    except issue:
        return .failure(FailureReason[SchemaIssue].expected(issue^))
    return .success(_Input[JsonValue](value^, context^))


struct ConfiguredCodec[C: ContextualCodec & HasSchemaAst](
    HasSchemaAst, Movable
):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var _codec: Self.C
    var _policy: SchemaPolicy
    var _context_pool: Optional[PreparedParseContextPool]

    def __init__(
        out self,
        *,
        var unsafe_prepared_codec: Self.C,
        policy: SchemaPolicy,
        var context_pool: Optional[PreparedParseContextPool],
    ):
        self._codec = unsafe_prepared_codec^
        self._policy = policy
        self._context_pool = context_pool^

    @staticmethod
    def new(
        codec: Self.C, policy: SchemaPolicy, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        codec.ast().prepare(policy.parse.limits, memory)
        try:
            return Self(
                unsafe_prepared_codec=codec.try_clone(),
                policy=policy,
                context_pool=None,
            )
        except error:
            raise SchemaIssue.backing(error)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_prepared_codec=self._codec.try_clone(),
            policy=self._policy,
            context_pool=_clone_pool(self._context_pool),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._codec.ast()

    def with_context_pool(
        deinit self, var pool: PreparedParseContextPool
    ) -> Self:
        self._context_pool = pool^
        return self^

    def _once[
        direction: Int, json_check: Bool = False
    ](
        self,
        var value: _InputType[Self.C, direction],
        mut construction: PreparedMemory,
    ) -> Effect[
        _OutputType[Self.C, direction],
        SchemaIssue,
        _Environment[Self.C, direction],
    ]:
        comptime Result = Effect[
            _OutputType[Self.C, direction],
            SchemaIssue,
            _Environment[Self.C, direction],
        ]
        comptime InputEffect = Effect[
            _Input[_InputType[Self.C, direction]],
            SchemaIssue,
            _Environment[Self.C, direction],
        ]
        try:
            var source = (
                construction.reserve[Self.C]()
                .initialize(self._codec.try_clone())
                .share()
            )
            var next = _Next[Self.C](source^, construction.try_clone())
            var selected = EffectConstruction[
                SchemaIssue, _Environment[Self.C, direction]
            ](construction.try_clone(), _memory)
            var prelude = InputEffect.once_reason_with_storage[
                _Fresh[_InputType[Self.C, direction]],
                _fresh[
                    _InputType[Self.C, direction],
                    _Environment[Self.C, direction],
                    json_check,
                ],
                _consumed,
            ](
                selected,
                _Fresh(value^, self._policy, _clone_pool(self._context_pool)),
            )
            return prelude^.bind_with[
                _Next[Self.C],
                _OutputType[Self.C, direction],
                _next[Self.C, direction],
                _memory,
            ](next^, construction)
        except error:
            return Result.refused(error^, _memory)

    def decode_once(
        self, var value: Self.Encoded, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        return self._once[0](value^, construction)

    def encode_once(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return self._once[1](value^, construction)

    def validate_once(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        return self._once[2](value^, construction)

    def decode_json_once(
        self, var value: JsonValue, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv] where (
        Self.Encoded == JsonValue
    ):
        return self._once[0, True](
            rebind_var[Self.Encoded](value^), construction
        )

    def _parse[
        T: Movable & Deinitable
    ](
        self,
        var text: T,
        var parser: Optional[PreparedJsonParserPool],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv] where (
        Self.Encoded == JsonValue
    ):
        try:
            var source = (
                construction.reserve[Self.C]()
                .initialize(self._codec.try_clone())
                .share()
            )
            var next = _Next[Self.C](source^, construction.try_clone())
            var capture = _Parse(
                text^, self._policy, _clone_pool(self._context_pool), parser^
            )
            var parsed = Effect[
                _Input[JsonValue], SchemaIssue, Self.DecodeEnv
            ].leaf_reason[_Parse[T], _parse[T, Self.DecodeEnv], _memory](
                capture^, construction
            )
            return parsed^.bind_with[
                _Next[Self.C], Self.A, _next_json[Self.C], _memory
            ](next^, construction)
        except error:
            return .refused(error^, _memory)

    def parse(
        self, var text: String, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv] where (
        Self.Encoded == JsonValue
    ):
        return self._parse(text^, None, construction)

    def parse(
        self, var text: SharedPreparedBytes, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv] where (
        Self.Encoded == JsonValue
    ):
        return self._parse(text^, None, construction)

    def parse_prepared(
        self,
        parser: PreparedJsonParserPool,
        var text: String,
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv] where (
        Self.Encoded == JsonValue
    ):
        try:
            return self._parse(
                text^, Optional(parser.try_clone()), construction
            )
        except error:
            return .refused(error^, _memory)

    def parse_prepared(
        self,
        parser: PreparedJsonParserPool,
        var text: SharedPreparedBytes,
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv] where (
        Self.Encoded == JsonValue
    ):
        try:
            return self._parse(
                text^, Optional(parser.try_clone()), construction
            )
        except error:
            return .refused(error^, _memory)


def configured[
    C: ContextualCodec & HasSchemaAst
](
    codec: C, policy: SchemaPolicy, memory: PreparedMemory
) raises SchemaIssue -> ConfiguredCodec[C]:
    return ConfiguredCodec[C].new(codec, policy, memory)
