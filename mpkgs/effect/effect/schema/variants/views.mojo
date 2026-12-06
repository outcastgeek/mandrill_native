"""Explicit-tag Result and Option views; absence does not consume JSON null."""
from .tagged import (
    VariantProjection,
    EmptyVariants,
    VariantBranch,
    TaggedEnumCodec,
    TypedTaggedEnumBuilder,
    tagged_enum,
)
from ..codec import ReusablePureCodec
from ..ast import HasSchemaAst
from ..scalar import ScalarCodec, _Null, json_null
from ..context import ParsePolicy
from ..json import PreparedJsonParserPool
from ..writer import PreparedJsonWriterPool
from ..validation_pool import PreparedJsonValidationPool
from ..issue import SchemaIssue
from ...core.outcome import Outcome, _Success, _Failure
from ..ast_text import SchemaText
from ...memory.storage import PreparedMemory


@fieldwise_init
struct ResultSuccess[A: Movable & Deinitable, E: Movable & Deinitable](
    VariantProjection
):
    comptime Container = Outcome[Self.A, Self.E]
    comptime Payload = Self.A

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.Container, origin]) -> Optional[
        Pointer[Self.Payload, origin]
    ]:
        if value[].is_success():
            return Pointer[Self.Payload, origin](
                unsafe_from_address=Int(
                    Pointer(to=value[]._arm[_Success[Self.A]].value)
                )
            )
        return None


@fieldwise_init
struct ResultFailure[A: Movable & Deinitable, E: Movable & Deinitable](
    VariantProjection
):
    comptime Container = Outcome[Self.A, Self.E]
    comptime Payload = Self.E

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.Container, origin]) -> Optional[
        Pointer[Self.Payload, origin]
    ]:
        if not value[].is_success():
            return Pointer[Self.Payload, origin](
                unsafe_from_address=Int(
                    Pointer(to=value[]._arm[_Failure[Self.E]].error)
                )
            )
        return None


def _success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var value: A) -> Outcome[A, E]:
    return Outcome[A, E].success(value^)


def _failure[
    A: Movable & Deinitable, E: Movable & Deinitable
](var error: E) -> Outcome[A, E]:
    return Outcome[A, E].failure(error^)


comptime ResultCases[
    S: ReusablePureCodec & HasSchemaAst, F: ReusablePureCodec & HasSchemaAst
] = VariantBranch[
    VariantBranch[
        EmptyVariants[Outcome[S.A, F.A]],
        S,
        ResultSuccess[S.A, F.A],
        type_of(_success[S.A, F.A]),
    ],
    F,
    ResultFailure[S.A, F.A],
    type_of(_failure[S.A, F.A]),
]


def json_result[
    S: ReusablePureCodec & HasSchemaAst, F: ReusablePureCodec & HasSchemaAst
](
    var success: S,
    var failure: F,
    var tag_field: SchemaText,
    var content_field: SchemaText,
    var success_tag: SchemaText,
    var failure_tag: SchemaText,
    policy: ParsePolicy,
    memory: PreparedMemory,
    parser: PreparedJsonParserPool,
    validation: Optional[PreparedJsonValidationPool] = None,
) raises SchemaIssue -> TaggedEnumCodec[ResultCases[S, F]]:
    var builder: TypedTaggedEnumBuilder[EmptyVariants[Outcome[S.A, F.A]]]
    try:
        builder = tagged_enum[Outcome[S.A, F.A]](
            tag_field^, content_field^, memory, parser, validation
        )
    except error:
        raise SchemaIssue.backing(error)
    var first = builder^.variant(
        success_tag^, success^, ResultSuccess[S.A, F.A](), _success[S.A, F.A]
    )
    var rest = first^.variant(
        failure_tag^, failure^, ResultFailure[S.A, F.A](), _failure[S.A, F.A]
    )
    return rest^.finish(policy)


@fieldwise_init
struct SomeProjection[A: Movable & Deinitable](VariantProjection):
    comptime Container = Optional[Self.A]
    comptime Payload = Self.A

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.Container, origin]) -> Optional[
        Pointer[Self.Payload, origin]
    ]:
        if value[]:
            return Pointer[Self.Payload, origin](
                unsafe_from_address=Int(Pointer(to=value[].value()))
            )
        return None


@fieldwise_init
struct NoneProjection[A: Movable & Deinitable](VariantProjection):
    comptime Container = Optional[Self.A]
    comptime Payload = NoneType

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.Container, origin]) -> Optional[
        Pointer[Self.Payload, origin]
    ]:
        # NoneType is a zero-sized payload. The retained container supplies a
        # valid origin; no bytes are interpreted or read through this view.
        if not value[]:
            return value.unsafe_bitcast[NoneType]()
        return None


def _some[A: Movable & Deinitable](var value: A) -> Optional[A]:
    return Optional[A](value=value^)


def _none[A: Movable & Deinitable](var unit: NoneType) -> Optional[A]:
    return None


comptime OptionCases[C: ReusablePureCodec & HasSchemaAst] = VariantBranch[
    VariantBranch[
        EmptyVariants[Optional[C.A]],
        C,
        SomeProjection[C.A],
        type_of(_some[C.A]),
    ],
    ScalarCodec[_Null],
    NoneProjection[C.A],
    type_of(_none[C.A]),
]


def json_option[
    C: ReusablePureCodec & HasSchemaAst
](
    var value: C,
    var tag_field: SchemaText,
    var content_field: SchemaText,
    var some_tag: SchemaText,
    var none_tag: SchemaText,
    policy: ParsePolicy,
    memory: PreparedMemory,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    validation: Optional[PreparedJsonValidationPool] = None,
) raises SchemaIssue -> TaggedEnumCodec[OptionCases[C]]:
    var builder: TypedTaggedEnumBuilder[EmptyVariants[Optional[C.A]]]
    var null: ScalarCodec[_Null]
    try:
        builder = tagged_enum[Optional[C.A]](
            tag_field^, content_field^, memory, parser, validation
        )
        null = json_null(parser, writers)
    except error:
        raise SchemaIssue.backing(error)
    var first = builder^.variant(
        some_tag^, value^, SomeProjection[C.A](), _some[C.A]
    )
    var rest = first^.variant(
        none_tag^, null^, NoneProjection[C.A](), _none[C.A]
    )
    return rest^.finish(policy)
