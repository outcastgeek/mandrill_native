"""Declaration-bound enum factories with generated genuine Variant borrows."""
from std.reflection import reflect
from std.utils import Variant
from std.builtin.rebind import rebind_var
from ..codec import (
    ReusablePureCodec,
    RawPureCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
    ValidatingCodec,
    WritingCodec,
    JsonWritingCodec,
    EquivalenceCodec,
)
from ..ast import HasSchemaAst, SchemaAst
from ..ast_text import SchemaText
from ..json import JsonValue
from ..context import ParsePolicy, ParseContext
from ..issue import SchemaIssue, SchemaIssueKind
from ..scalar import OrdinaryScalarCodec, _Null, json_null
from ..owned_writer import JsonWriter
from ...encoding.bytes import PreparedBytes
from ..variants.tagged import (
    VariantProjection,
    TaggedEnumCodec,
    TypedTaggedEnumBuilder,
    EmptyVariants,
    EnumBranches,
    VariantBranch,
    tagged_enum,
)
from .context import factory_defect
from ...core.defect import Defect
from std.builtin.variadics import _MLIR
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues


trait _VariantCases:
    @staticmethod
    def _schema_case_types() -> _MLIR.KGENParamListType[AnyType]:
        ...


__extension Variant(_VariantCases):
    @staticmethod
    def _schema_case_types() -> _MLIR.KGENParamListType[AnyType]:
        return Self.Ts.values


def _cases[T: Movable & Deinitable]() -> _MLIR.KGENParamListType[AnyType]:
    comptime if conforms_to(T, _VariantCases):
        return T._schema_case_types()
    else:
        comptime assert (
            False
        ), "enum declaration must own an exact stdlib Variant"


trait EffectJsonSchemaEnum(Deinitable, Movable):
    """One owned stdlib Variant field, constructed without payload copying."""

    comptime Variants: Movable & Deinitable

    def __init__(out self, var arm: Self.Variants):
        ...


trait EffectJsonSchemaUnit(Deinitable, Movable):
    """A distinct, payload-free declared variant."""

    def __init__(out self):
        ...


@fieldwise_init
struct _UnitPayload[U: EffectJsonSchemaUnit](
    HasSchemaAst, JsonWritingCodec, RawPureCodec, UnconfiguredValidatingCodec
):
    comptime A = Self.U
    comptime Encoded = JsonValue
    var source: OrdinaryScalarCodec[_Null]

    def ast(ref self) -> ref[self] SchemaAst:
        return self.source.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.source.try_clone())

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        _ = self.source.decode(value, context)
        return Self.U()

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        _ = self.source.decode_callback_ref(value, context)
        return Self.U()

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        _ = self.source.decode_unconfigured(value)
        return Self.U()

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        return self.source.encode(None, context)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        return self.source.encode_callback_ref(None, context)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        return self.source.encode_unconfigured(None)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        self.source.validate(None, context)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.source.validate_callback_ref(None, context)

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        self.source.validate_unconfigured(None)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self.source.write_raw_ref(None, writer)


trait EffectJsonSchemaTuple(Deinitable, Movable):
    """A named one-payload variant whose wire value is the child's value."""

    comptime Payload: Movable & Deinitable

    def __init__(out self, var payload: Self.Payload):
        ...


def _check_tuple[T: EffectJsonSchemaTuple, C: RawPureCodec]():
    comptime assert (
        reflect[T].is_struct() and reflect[T].field_count() == 1
    ), "tuple enum variants require exactly one payload field"
    comptime assert (
        reflect[T].field_types()[0] == T.Payload and C.A == T.Payload
    ), "tuple variant codec must match its exact declared payload type"


@fieldwise_init
struct _TuplePayload[T: EffectJsonSchemaTuple, C: RawPureCodec & HasSchemaAst](
    EquivalenceCodec where conforms_to(C, EquivalenceCodec),
    HasSchemaAst,
    JsonWritingCodec where conforms_to(C, JsonWritingCodec),
    RawPureCodec,
    UnconfiguredCodec where conforms_to(C, UnconfiguredCodec),
    UnconfiguredValidatingCodec where conforms_to(
        C, UnconfiguredValidatingCodec
    ),
    ValidatingCodec where conforms_to(C, ValidatingCodec),
    WritingCodec where conforms_to(C, WritingCodec),
):
    comptime A = Self.T
    comptime Encoded = Self.C.Encoded
    var source: Self.C

    def ast(ref self) -> ref[self] SchemaAst:
        return self.source.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.source.try_clone())

    def has_type_validator(self) -> Bool:
        return self.source.has_type_validator()

    def has_writer(self) -> Bool:
        return self.source.has_writer()

    def has_equivalence(self) -> Bool:
        return self.source.has_equivalence()

    def try_equivalent(self, left: Self.A, right: Self.A) -> Optional[Bool]:
        return self.source.try_equivalent(
            self._field(Pointer(to=left))[], self._field(Pointer(to=right))[]
        )

    def _field[
        origin: ImmOrigin
    ](self, value: Pointer[Self.T, origin]) -> Pointer[Self.C.A, origin]:
        _check_tuple[Self.T, Self.C]()
        return Pointer(to=reflect[Self.T].field_ref[0](value[])).unsafe_bitcast[
            Self.C.A
        ]()

    @staticmethod
    def _construct(var value: Self.C.A) -> Self.A:
        _check_tuple[Self.T, Self.C]()
        return Self.T(rebind_var[Self.T.Payload](value^))

    def decode(
        self, value: Self.Encoded, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        return Self._construct(self.source.decode(value, context))

    def decode_callback_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        return Self._construct(self.source.decode_callback_ref(value, context))

    def decode_unconfigured(
        self, value: Self.Encoded
    ) raises SchemaIssue -> Self.A where conforms_to(Self.C, UnconfiguredCodec):
        return Self._construct(self.source.decode_unconfigured(value))

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> Self.Encoded:
        return self.source.encode(self._field(Pointer(to=value))[], context)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        return self.source.encode_callback_ref(
            self._field(Pointer(to=value))[], context
        )

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> Self.Encoded where conforms_to(
        Self.C, UnconfiguredCodec
    ):
        return self.source.encode_unconfigured(self._field(Pointer(to=value))[])

    def validate_ref(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        self.source.validate_ref(self._field(Pointer(to=value))[], context)

    def validate_ref(self, value: Self.A) raises SchemaIssue:
        self.source.validate_ref(self._field(Pointer(to=value))[])

    def validate_default_ref(self, value: Self.A) raises SchemaIssue:
        self.source.validate_default_ref(self._field(Pointer(to=value))[])

    def validate_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.source.validate_in_ref(self._field(Pointer(to=value))[], context)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue where conforms_to(Self.C, ValidatingCodec):
        self.source.validate(self._field(Pointer(to=value))[], context)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.source.validate_callback_ref(
            self._field(Pointer(to=value))[], context
        )

    def validate_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue where conforms_to(Self.C, UnconfiguredValidatingCodec):
        self.source.validate_unconfigured(self._field(Pointer(to=value))[])

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self.source.write_raw_ref(self._field(Pointer(to=value))[], writer)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue where conforms_to(Self.C, JsonWritingCodec):
        self.source.write_raw_ref(self._field(Pointer(to=value))[], writer)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue where conforms_to(Self.C, WritingCodec):
        self.source.write(self._field(Pointer(to=value))[], output, context)

    def equivalent(
        self, left: Self.A, right: Self.A
    ) -> Bool where conforms_to(Self.C, EquivalenceCodec):
        return self.source.equivalent(
            self._field(Pointer(to=left))[], self._field(Pointer(to=right))[]
        )


def _check[T: EffectJsonSchemaEnum]():
    comptime cases = TypeList[Trait=AnyType, _cases[T.Variants]()]()
    comptime assert (
        T.Variants == Variant[*cases]
    ), "enum declaration must own an exact stdlib Variant"
    comptime assert len(cases) > 0, "enum needs variants"
    comptime for index in range(len(cases)):
        comptime for previous in range(index):
            comptime assert (
                cases[index] != cases[previous]
            ), "derived enum arms require distinct nominal variant types"
    comptime assert (
        reflect[T].field_count() == 1
    ), "enum declaration must have one owned Variant field"
    comptime assert (
        reflect[T].field_types()[0] == T.Variants
    ), "enum declaration field must be its declared Variants"


def _case_index[T: EffectJsonSchemaEnum, A: Movable & Deinitable]() -> Int:
    _check[T]()
    comptime cases = TypeList[Trait=AnyType, _cases[T.Variants]()]()
    var found = -1
    comptime for index in range(len(cases)):
        comptime if cases[index] == A:
            found = index
    return found


@fieldwise_init
struct _Project[T: EffectJsonSchemaEnum, A: Movable & Deinitable](
    VariantProjection
):
    comptime Container = Self.T
    comptime Payload = Self.A
    comptime Cases = TypeList[Trait=AnyType, _cases[Self.T.Variants]()]()
    comptime Arm = Variant[*Self.Cases]

    def _arm[
        origin: ImmOrigin
    ](self, value: Pointer[Self.T, origin]) -> Pointer[Self.Arm, origin]:
        return Pointer(to=reflect[Self.T].field_ref[0](value[])).unsafe_bitcast[
            Self.Arm
        ]()

    def _payload[
        origin: ImmOrigin
    ](self, arm: Pointer[Self.Arm, origin]) -> Pointer[Self.A, origin]:
        # Variant.__getitem__ names a nested origin expression on this compiler.
        # The address is taken from this exact live arm, itself reflected from
        # the supplied parent; re-anchor that actual borrow to the parent origin.
        var payload = Pointer(to=arm[][Self.A])
        return Pointer[Self.A, origin](unsafe_from_address=Int(payload))

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.T, origin]) -> Optional[
        Pointer[Self.A, origin]
    ]:
        _check[Self.T]()
        comptime assert (
            _case_index[Self.T, Self.A]() >= 0
        ), "select a codec for an actual declared variant payload"
        var arm = self._arm(value)
        if arm[].isa[Self.A]():
            return self._payload(arm)
        return None


def _construct[
    T: EffectJsonSchemaEnum, A: Movable & Deinitable
](var value: A) -> T:
    _check[T]()
    comptime cases = TypeList[Trait=AnyType, _cases[T.Variants]()]()
    var arm = Variant[*cases](value^)
    return T(rebind_var[T.Variants](arm^))


@fieldwise_init
struct _ConstructFor[
    T: EffectJsonSchemaEnum, B: EnumBranches, C: ReusablePureCodec
](Movable, def(var C.A) -> B.Container):
    def __call__(self, var value: Self.C.A) -> Self.B.Container:
        comptime assert (
            Self.B.Container == Self.T
        ), "derived enum branches must retain the declared enum type"
        return rebind_var[Self.B.Container](
            _construct[Self.T, Self.C.A](value^)
        )


@fieldwise_init
struct EnumSchemaBuilder[
    T: EffectJsonSchemaEnum, Branches: EnumBranches = EmptyVariants[T]
](Movable):
    var builder: TypedTaggedEnumBuilder[Self.Branches]
    var registered: PreparedValues[Int]
    var error_context: StaticString
    var memory: PreparedMemory

    @staticmethod
    def new(
        tag_field: StaticString,
        content_field: StaticString,
        error_context: StaticString,
        memory: PreparedMemory,
    ) raises Defect -> EnumSchemaBuilder[Self.T]:
        _check[Self.T]()
        comptime cases = TypeList[Trait=AnyType, _cases[Self.T.Variants]()]()
        try:
            var tag = SchemaText.from_text(tag_field, memory)
            var content = SchemaText.from_text(content_field, memory)
            var builder = tagged_enum[Self.T](tag^, content^, memory)
            var registered = PreparedValues[Int](memory, len(cases))
            return EnumSchemaBuilder[Self.T](
                builder^, registered^, error_context, memory.try_clone()
            )
        except error:
            raise factory_defect(
                SchemaIssue.backing(error), error_context, memory
            )

    def variant[
        tag: StaticString, C: ReusablePureCodec & HasSchemaAst
    ](deinit self, var codec: C) raises Defect -> EnumSchemaBuilder[
        Self.T,
        VariantBranch[
            Self.Branches,
            C,
            _Project[Self.T, C.A],
            _ConstructFor[Self.T, Self.Branches, C],
        ],
    ]:
        comptime assert (
            C.Encoded == JsonValue
        ), "enum payload codec must encode JSON"
        comptime index = _case_index[Self.T, C.A]()
        comptime assert (
            index >= 0
        ), "select a codec for an actual declared variant payload"
        for previous in self.registered.as_span():
            if previous == index:
                raise factory_defect(
                    SchemaIssue(SchemaIssueKind.invalid_definition),
                    self.error_context,
                    self.memory,
                )
        var name: SchemaText
        try:
            name = SchemaText.from_text(tag, self.memory)
        except error:
            raise factory_defect(
                SchemaIssue.backing(error), self.error_context, self.memory
            )
        var builder: TypedTaggedEnumBuilder[
            VariantBranch[
                Self.Branches,
                C,
                _Project[Self.T, C.A],
                _ConstructFor[Self.T, Self.Branches, C],
            ]
        ]
        try:
            builder = self.builder^.variant(
                name^,
                codec^,
                _Project[Self.T, C.A](),
                _ConstructFor[Self.T, Self.Branches, C](),
            )
        except issue:
            raise factory_defect(issue^, self.error_context, self.memory)
        try:
            self.registered.append(index)
        except error:
            raise factory_defect(
                SchemaIssue.backing(error), self.error_context, self.memory
            )
        return EnumSchemaBuilder[
            Self.T,
            VariantBranch[
                Self.Branches,
                C,
                _Project[Self.T, C.A],
                _ConstructFor[Self.T, Self.Branches, C],
            ],
        ](builder^, self.registered^, self.error_context, self.memory^)

    def unit[
        tag: StaticString, U: EffectJsonSchemaUnit
    ](deinit self) raises Defect -> EnumSchemaBuilder[
        Self.T,
        VariantBranch[
            Self.Branches,
            _UnitPayload[U],
            _Project[Self.T, U],
            _ConstructFor[Self.T, Self.Branches, _UnitPayload[U]],
        ],
    ]:
        comptime assert (
            reflect[U].is_struct() and reflect[U].field_count() == 0
        ), "unit enum variants must have no payload fields"
        var codec: _UnitPayload[U]
        try:
            codec = _UnitPayload[U](json_null(self.memory))
        except issue:
            raise factory_defect(issue^, self.error_context, self.memory)
        return self^.variant[tag](codec^)

    def tuple_variant[
        tag: StaticString,
        Case: EffectJsonSchemaTuple,
        C: RawPureCodec & HasSchemaAst,
    ](deinit self, var codec: C) raises Defect -> EnumSchemaBuilder[
        Self.T,
        VariantBranch[
            Self.Branches,
            _TuplePayload[Case, C],
            _Project[Self.T, Case],
            _ConstructFor[Self.T, Self.Branches, _TuplePayload[Case, C]],
        ],
    ]:
        _check_tuple[Case, C]()
        return self^.variant[tag](_TuplePayload[Case, C](codec^))

    def finish(
        deinit self, policy: ParsePolicy
    ) raises Defect -> TaggedEnumCodec[Self.Branches]:
        comptime cases = TypeList[Trait=AnyType, _cases[Self.T.Variants]()]()
        if len(self.registered) != len(cases):
            raise factory_defect(
                SchemaIssue(SchemaIssueKind.invalid_definition),
                self.error_context,
                self.memory,
            )
        try:
            return self.builder^.finish(policy)
        except issue:
            raise factory_defect(issue^, self.error_context, self.memory)
