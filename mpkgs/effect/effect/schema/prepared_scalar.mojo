"""Prepared scalar codecs own only their actual output service and fallback policy."""
from .scalar import (
    _ScalarShape,
    _Null,
    _Bool,
    _I64,
    _U64,
    _F64,
    _String,
    _check_scalar_budget,
    _check_typed_budget,
    _make_scalar,
    _write_scalar_into,
    _equivalent_scalar,
    _check,
)
from .codec import (
    UnconfiguredValidatingCodec,
    RawPureCodec,
    WritingCodec,
    EquivalenceCodec,
    JsonWritingCodec,
)
from .json import (
    JsonValue,
    PreparedJsonString,
    PreparedJsonParserPool,
    ValueKind,
)
from .document import admit_document
from .context import ParseContext, ParsePolicy
from .ast import SchemaAst, SchemaShape, PrimitiveShape, HasSchemaAst
from .kinds import value_kind
from .issue import SchemaIssue, SchemaIssueKind
from .owned_writer import JsonWriter
from ..encoding.bytes import PreparedBytes
from ..memory.storage import MemoryError
from std.builtin.rebind import rebind_var


def _read[S: _ScalarShape](value: JsonValue) raises SchemaIssue -> S.A:
    comptime if S == _Null:
        if value.kind() != ValueKind.null:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.null,
                value_kind(value),
            )
        return rebind_var[S.A](None)
    elif S == _Bool:
        if value.kind() != ValueKind.boolean:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.boolean,
                value_kind(value),
            )
        return rebind_var[S.A](value.as_bool())
    elif S == _I64:
        if value.kind() != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.integer,
                value_kind(value),
            )
        return rebind_var[S.A](value.as_i64())
    elif S == _U64:
        if value.kind() != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.integer,
                value_kind(value),
            )
        return rebind_var[S.A](value.as_u64())
    elif S == _F64:
        return rebind_var[S.A](value.as_f64())
    else:
        comptime assert (
            S == _String
        ), "prepared scalar shape must have a native reader"
        if value.kind() != ValueKind.string:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.string,
                value_kind(value),
            )
        return rebind_var[S.A](value.as_string())


@fieldwise_init
struct PreparedScalarCodec[S: _ScalarShape](
    EquivalenceCodec where S == _Bool or S == _I64 or S == _U64 or S == _String,
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = Self.S.A
    comptime Encoded = JsonValue
    var output: PreparedJsonParserPool
    var policy: ParsePolicy
    var _ast: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.output.try_clone(), self.policy, self._ast.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        return _read[Self.S](value)

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode_configured(value, context)

    def _decode_configured(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        _check_scalar_budget[Self.S](value, context)
        return self.decode_unconfigured(value)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            return self._decode_configured(value, context.value())
        return self.decode_unconfigured(value)

    def _encode(
        self, value: Self.A, policy: ParsePolicy
    ) raises SchemaIssue -> JsonValue:
        Self.S.validate(value)
        comptime if Self.S == _String:
            try:
                return rebind[PreparedJsonString](value)._value.try_clone()
            except error:
                raise SchemaIssue.backing(error)
        else:
            var document = admit_document(self.output, policy)
            var root = _make_scalar[Self.S](value, document)
            return document^.finish(root)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        # No configured invocation: use this constructor's explicit wire policy.
        return self._encode(value, self.policy)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode_configured(value, context)

    def _encode_configured(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        _check_typed_budget[Self.S](value, context)
        return self._encode(value, context.policy)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            return self._encode_configured(value, context.value())
        return self.encode_unconfigured(value)

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        Self.S.validate(value)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            _check_typed_budget[Self.S](value, context.value())
        Self.S.validate(value)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        _check_typed_budget[Self.S](value, context)
        self.validate_unconfigured(value)

    def equivalent(
        self, left: Self.A, right: Self.A
    ) -> Bool where (
        Self.S == _Bool or Self.S == _I64 or Self.S == _U64 or Self.S == _String
    ):
        return _equivalent_scalar[Self.S](left, right)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        _write_scalar_into[Self.S](value, writer)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        self.validate(value, context)
        var start = len(output)
        output.clear_write_error()
        try:
            Self.S.write(value, output, context.policy.limits.bytes, start)
            _check(output)
            if len(output) - start > context.policy.limits.bytes:
                raise SchemaIssue(
                    SchemaIssueKind.byte_limit,
                    0,
                    context.policy.limits.bytes,
                    len(output) - start,
                )
        except issue:
            try:
                output.truncate(start)
            except:
                pass
            output.clear_write_error()
            raise issue^


def _prepare[
    S: _ScalarShape
](
    pool: PreparedJsonParserPool, policy: ParsePolicy
) raises SchemaIssue -> PreparedScalarCodec[S]:
    var kind = PrimitiveShape.null
    comptime if S == _Bool:
        kind = PrimitiveShape.boolean
    elif S == _I64 or S == _U64:
        kind = PrimitiveShape.integer
    elif S == _F64:
        kind = PrimitiveShape.number
    elif S == _String:
        kind = PrimitiveShape.string
    var ast = SchemaAst.primitive(kind, pool._controls)
    comptime if S == _I64:
        ast = SchemaAst.new(
            SchemaShape.integer_range(
                ast^, Int64.min, Int64.max, pool._controls
            ),
            pool._controls,
        )
    elif S == _U64:
        ast = SchemaAst.new(
            SchemaShape.unsigned_range(
                ast^, UInt64.min, UInt64.max, pool._controls
            ),
            pool._controls,
        )
    try:
        return PreparedScalarCodec[S](pool.try_clone(), policy, ast^)
    except error:
        raise SchemaIssue.backing(error)


def json_prepared_null(
    pool: PreparedJsonParserPool, policy: ParsePolicy
) raises SchemaIssue -> PreparedScalarCodec[_Null]:
    return _prepare[_Null](pool, policy)


def json_prepared_bool(
    pool: PreparedJsonParserPool, policy: ParsePolicy
) raises SchemaIssue -> PreparedScalarCodec[_Bool]:
    return _prepare[_Bool](pool, policy)


def json_prepared_i64(
    pool: PreparedJsonParserPool, policy: ParsePolicy
) raises SchemaIssue -> PreparedScalarCodec[_I64]:
    return _prepare[_I64](pool, policy)


def json_prepared_u64(
    pool: PreparedJsonParserPool, policy: ParsePolicy
) raises SchemaIssue -> PreparedScalarCodec[_U64]:
    return _prepare[_U64](pool, policy)


def json_prepared_f64(
    pool: PreparedJsonParserPool, policy: ParsePolicy
) raises SchemaIssue -> PreparedScalarCodec[_F64]:
    return _prepare[_F64](pool, policy)


def json_prepared_string(
    pool: PreparedJsonParserPool, policy: ParsePolicy
) raises SchemaIssue -> PreparedScalarCodec[_String]:
    return _prepare[_String](pool, policy)
