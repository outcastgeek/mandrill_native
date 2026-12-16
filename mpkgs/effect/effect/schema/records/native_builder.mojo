"""Ordinary native records reuse the typed field graph and R-grown object owner."""
from ..effect import ContextualCodec, RawCodec
from ..codec_parts.raw_adapter import from_raw_codec
from ..codec_parts.prepared_effect import PreparedEffectCodec
from ..prepared_codec import PreparedCodec
from ..ast import HasSchemaAst, SchemaAst, SchemaShape, SchemaProperty
from ..native import OrdinaryObjectRepresentation
from ..context import ParsePolicy, ParseContext, UnknownFields
from ..issue import SchemaIssue, SchemaIssueKind
from ..owned_writer import JsonWriter
from .effect_fields import (
    PreparedEffectRecordNil,
    PreparedEffectRecordField,
    EffectRecordFields,
)
from .effect_codec import PreparedEffectRecordCodec, RecordCodecDescription
from .effect_state import SchemaErrorPolicy
from .ordinary_backing import OrdinaryRecordBacking
from .field_policy import (
    Required,
    OptionalField,
    Defaulted,
    DefaultValidator,
    ContextDefaultValidator,
)
from .pure import RecordName, RecordResources, RecordUnit
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome
from ...memory.storage import MemoryError, PreparedMemory
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


def _capacity(error: MemoryError) -> SchemaIssue:
    return SchemaIssue.backing(error)


@fieldwise_init
struct NativeRecordCodec[C: RecordCodecDescription](
    HasSchemaAst, RawCodec, UnsafeAuditedCapture
):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var codec: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.codec.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        return self.codec.ast()

    def has_validator(self) -> Bool:
        return self.codec.has_validator()

    def has_default_validator(self) -> Bool:
        return self.codec.has_default_validator()

    def has_writer(self) -> Bool:
        return self.codec.has_writer()

    def decode(
        self, var value: Self.Encoded, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        return self.decode_in(value^, None, construction)

    def decode_raw(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        comptime assert Self.C.Error == SchemaIssue
        try:
            var selected = EffectConstruction[SchemaIssue, Self.DecodeEnv](
                construction.try_clone(), _capacity
            )
            return rebind_var[Effect[Self.A, SchemaIssue, Self.DecodeEnv]](
                self.codec.decode(
                    value^,
                    context^,
                    rebind[EffectConstruction[Self.C.Error, Self.C.DecodeEnv]](
                        selected
                    ),
                )
            )
        except error:
            return Effect[Self.A, SchemaIssue, Self.DecodeEnv].refused(
                error^, _capacity
            )

    def encode(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return self.encode_in(value^, None, construction)

    def encode_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        comptime assert Self.C.Error == SchemaIssue
        try:
            var selected = EffectConstruction[SchemaIssue, Self.EncodeEnv](
                construction.try_clone(), _capacity
            )
            return rebind_var[
                Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]
            ](
                self.codec.encode(
                    value^,
                    context^,
                    rebind[EffectConstruction[Self.C.Error, Self.C.EncodeEnv]](
                        selected
                    ),
                )
            )
        except error:
            return Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv].refused(
                error^, _capacity
            )

    def validate_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        comptime assert Self.C.Error == SchemaIssue
        try:
            var selected = EffectConstruction[SchemaIssue, Self.EncodeEnv](
                construction.try_clone(), _capacity
            )
            return rebind_var[Effect[Self.A, SchemaIssue, Self.EncodeEnv]](
                self.codec.validate(
                    value^,
                    context^,
                    rebind[EffectConstruction[Self.C.Error, Self.C.EncodeEnv]](
                        selected
                    ),
                )
            )
        except error:
            return Effect[Self.A, SchemaIssue, Self.EncodeEnv].refused(
                error^, _capacity
            )

    def validate_default(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        comptime assert Self.C.Error == SchemaIssue
        var selected: Optional[ParseContext]
        try:
            selected = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        self.validate_default_in_ref(value, selected)

    def write_raw(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.EncodeEnv]:
        comptime assert Self.C.Error == SchemaIssue
        try:
            var selected = EffectConstruction[SchemaIssue, Self.EncodeEnv](
                construction.try_clone(), _capacity
            )
            return rebind_var[Effect[JsonWriter, SchemaIssue, Self.EncodeEnv]](
                self.codec.write(
                    value^,
                    writer^,
                    rebind[EffectConstruction[Self.C.Error, Self.C.EncodeEnv]](
                        selected
                    ),
                )
            )
        except error:
            return Effect[JsonWriter, SchemaIssue, Self.EncodeEnv].refused(
                error^, _capacity
            )

    def decode_in(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        try:
            var public = from_raw_codec(self.try_clone(), construction)
            return public.decode_in(value^, context^, construction)
        except error:
            return .refused(error^, _capacity)

    def encode_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        try:
            var public = from_raw_codec(self.try_clone(), construction)
            return public.encode_in(value^, context^, construction)
        except error:
            return .refused(error^, _capacity)

    def validate_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        try:
            var public = from_raw_codec(self.try_clone(), construction)
            return public.validate_in(value^, context^, construction)
        except error:
            return .refused(error^, _capacity)

    def write_into_once(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.EncodeEnv]:
        try:
            var public = from_raw_codec(self.try_clone(), construction)
            return public.write_into_once(value^, writer^, construction)
        except error:
            return .refused(error^, _capacity)

    def validate_default_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        # Native record construction installs only an owned root validator.
        if context:
            context.value().visit()
        raise SchemaIssue(SchemaIssueKind.missing_validator)


@fieldwise_init
struct _NativeDefaultValidator[
    Value: Movable & Deinitable, V: def(Value) raises SchemaIssue -> None
](DefaultValidator):
    comptime A = Self.Value
    comptime Error = SchemaIssue
    var callback: Self.V

    def validate[
        C: PreparedCodec
    ](
        self, value: Self.A, mut context: Optional[ParseContext], codec: C
    ) raises SchemaIssue:
        self.callback(value)


@fieldwise_init
struct NativeRecordBuilder[
    V: Movable & Deinitable,
    D: HasMemory,
    E: HasMemory,
    Fields: EffectRecordFields = PreparedEffectRecordNil[V, D, E, SchemaIssue],
](Movable):
    var fields: Self.Fields

    @staticmethod
    def new() -> (
        NativeRecordBuilder[
            Self.V,
            Self.D,
            Self.E,
            PreparedEffectRecordNil[Self.V, Self.D, Self.E, SchemaIssue],
        ]
    ):
        return NativeRecordBuilder[
            Self.V,
            Self.D,
            Self.E,
            PreparedEffectRecordNil[Self.V, Self.D, Self.E, SchemaIssue],
        ](PreparedEffectRecordNil[Self.V, Self.D, Self.E, SchemaIssue]())

    def field[
        name: StaticString, C: ContextualCodec & HasSchemaAst
    ](deinit self, var codec: C) -> NativeRecordBuilder[
        Self.V,
        Self.D,
        Self.E,
        PreparedEffectRecordField[
            PreparedEffectCodec[C],
            RecordUnit,
            Self.Fields,
            Required[C.A, SchemaIssue, Self.D],
            name,
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert name.byte_length() > 0
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime F = PreparedEffectRecordField[
            PreparedEffectCodec[C],
            RecordUnit,
            Self.Fields,
            Required[C.A, SchemaIssue, Self.D],
            name,
        ]
        return NativeRecordBuilder[Self.V, Self.D, Self.E, F](
            F(
                RecordName.literal(name),
                PreparedEffectCodec[C](codec^),
                RecordUnit(),
                Required[C.A, SchemaIssue, Self.D](),
                self.fields^,
            )
        )

    def field_named[
        C: ContextualCodec & HasSchemaAst
    ](deinit self, var name: RecordName, var codec: C) -> NativeRecordBuilder[
        Self.V,
        Self.D,
        Self.E,
        PreparedEffectRecordField[
            PreparedEffectCodec[C],
            RecordUnit,
            Self.Fields,
            Required[C.A, SchemaIssue, Self.D],
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime F = PreparedEffectRecordField[
            PreparedEffectCodec[C],
            RecordUnit,
            Self.Fields,
            Required[C.A, SchemaIssue, Self.D],
        ]
        return NativeRecordBuilder[Self.V, Self.D, Self.E, F](
            F(
                name^,
                PreparedEffectCodec[C](codec^),
                RecordUnit(),
                Required[C.A, SchemaIssue, Self.D](),
                self.fields^,
            )
        )

    def optional[
        name: StaticString,
        C: ContextualCodec & HasSchemaAst,
        F: def() -> C.A,
        O: def(C.A) -> Bool,
    ](
        deinit self, var codec: C, var missing: F, var omit: O
    ) -> NativeRecordBuilder[
        Self.V,
        Self.D,
        Self.E,
        PreparedEffectRecordField[
            PreparedEffectCodec[C],
            RecordUnit,
            Self.Fields,
            OptionalField[C.A, SchemaIssue, Self.D, F, O],
            name,
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert name.byte_length() > 0
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime P = OptionalField[C.A, SchemaIssue, Self.D, F, O]
        comptime Node = PreparedEffectRecordField[
            PreparedEffectCodec[C], RecordUnit, Self.Fields, P, name
        ]
        return NativeRecordBuilder[Self.V, Self.D, Self.E, Node](
            Node(
                RecordName.literal(name),
                PreparedEffectCodec[C](codec^),
                RecordUnit(),
                P(missing^, omit^),
                self.fields^,
            )
        )

    def default_with[
        name: StaticString,
        C: ContextualCodec & HasSchemaAst,
        F: def() -> Effect[C.A, SchemaIssue, Self.D],
        Check: def(C.A) raises SchemaIssue -> None,
    ](
        deinit self, var codec: C, var factory: F, var validate: Check
    ) -> NativeRecordBuilder[
        Self.V,
        Self.D,
        Self.E,
        PreparedEffectRecordField[
            PreparedEffectCodec[C],
            RecordUnit,
            Self.Fields,
            Defaulted[
                C.A, SchemaIssue, Self.D, F, _NativeDefaultValidator[C.A, Check]
            ],
            name,
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert name.byte_length() > 0
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime V = _NativeDefaultValidator[C.A, Check]
        comptime P = Defaulted[C.A, SchemaIssue, Self.D, F, V]
        comptime Node = PreparedEffectRecordField[
            PreparedEffectCodec[C], RecordUnit, Self.Fields, P, name
        ]
        return NativeRecordBuilder[Self.V, Self.D, Self.E, Node](
            Node(
                RecordName.literal(name),
                PreparedEffectCodec[C](codec^),
                RecordUnit(),
                P(factory^, V(validate^)),
                self.fields^,
            )
        )

    def default_with_context[
        name: StaticString,
        C: ContextualCodec & HasSchemaAst,
        F: def() -> Effect[C.A, SchemaIssue, Self.D],
        Check: def(C.A, mut Optional[ParseContext]) raises SchemaIssue -> None,
    ](
        deinit self, var codec: C, var factory: F, var validate: Check
    ) -> NativeRecordBuilder[
        Self.V,
        Self.D,
        Self.E,
        PreparedEffectRecordField[
            PreparedEffectCodec[C],
            RecordUnit,
            Self.Fields,
            Defaulted[
                C.A,
                SchemaIssue,
                Self.D,
                F,
                ContextDefaultValidator[C.A, SchemaIssue, Check],
            ],
            name,
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert name.byte_length() > 0
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime V = ContextDefaultValidator[C.A, SchemaIssue, Check]
        comptime P = Defaulted[C.A, SchemaIssue, Self.D, F, V]
        comptime Node = PreparedEffectRecordField[
            PreparedEffectCodec[C], RecordUnit, Self.Fields, P, name
        ]
        return NativeRecordBuilder[Self.V, Self.D, Self.E, Node](
            Node(
                RecordName.literal(name),
                PreparedEffectCodec[C](codec^),
                RecordUnit(),
                P(factory^, V(validate^)),
                self.fields^,
            )
        )

    def finish[
        T: Movable & Deinitable,
        R: OrdinaryObjectRepresentation,
        K: def(var Self.Fields.Values) -> T,
        S: def(var T) -> Self.Fields.Values,
    ](
        deinit self,
        var representation: R,
        var policy: ParsePolicy,
        unknown_fields: UnknownFields,
        var constructor: K,
        var splitter: S,
        var resources: RecordResources,
    ) raises SchemaIssue -> NativeRecordCodec[
        PreparedEffectRecordCodec[
            T,
            Self.Fields,
            K,
            S,
            SchemaErrorPolicy,
            OrdinaryRecordBacking[R],
            True,
        ]
    ]:
        comptime assert R.Encoded == Self.V
        comptime assert (
            Self.Fields.Error == SchemaIssue
        ), "native record fields must use SchemaIssue"
        comptime assert Self.Fields.Encoded == Self.V
        comptime assert Self.Fields.DecodeEnv == Self.D
        comptime assert Self.Fields.EncodeEnv == Self.E
        policy.unknown_fields = unknown_fields
        resources.policy = policy
        var properties: PreparedValues[SchemaProperty]
        try:
            properties = PreparedValues[SchemaProperty](
                resources.controls, self.fields.count()
            )
        except error:
            raise SchemaIssue.backing(error)
        self.fields.properties(properties, resources)
        var ast = SchemaAst.new(
            SchemaShape.object(properties^, unknown_fields), resources.controls
        )
        ast.prepare(policy.limits, resources.controls)
        try:
            var backing = OrdinaryRecordBacking[R](
                representation^, resources.controls.try_clone()
            )
            var fields = (
                resources.controls.reserve[Self.Fields]()
                .initialize(self.fields^)
                .share()
            )
            var construct = (
                resources.controls.reserve[K]().initialize(constructor^).share()
            )
            var split = (
                resources.controls.reserve[S]().initialize(splitter^).share()
            )
            var errors = (
                resources.controls.reserve[SchemaErrorPolicy]()
                .initialize(SchemaErrorPolicy())
                .share()
            )
            var codec = PreparedEffectRecordCodec[
                T,
                Self.Fields,
                K,
                S,
                SchemaErrorPolicy,
                OrdinaryRecordBacking[R],
                True,
            ](
                fields^,
                construct^,
                split^,
                errors^,
                backing^,
                None,
                resources^,
                policy,
                ast^,
            )
            return NativeRecordCodec[type_of(codec)](codec^)
        except error:
            raise SchemaIssue.backing(error)

    def optional_named[
        C: ContextualCodec & HasSchemaAst, F: def() -> C.A, O: def(C.A) -> Bool
    ](
        deinit self,
        var name: RecordName,
        var codec: C,
        var missing: F,
        var omit: O,
    ) -> NativeRecordBuilder[
        Self.V,
        Self.D,
        Self.E,
        PreparedEffectRecordField[
            PreparedEffectCodec[C],
            RecordUnit,
            Self.Fields,
            OptionalField[C.A, SchemaIssue, Self.D, F, O],
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime P = OptionalField[C.A, SchemaIssue, Self.D, F, O]
        comptime Node = PreparedEffectRecordField[
            PreparedEffectCodec[C], RecordUnit, Self.Fields, P
        ]
        return NativeRecordBuilder[Self.V, Self.D, Self.E, Node](
            Node(
                name^,
                PreparedEffectCodec[C](codec^),
                RecordUnit(),
                P(missing^, omit^),
                self.fields^,
            )
        )

    def default_with_named[
        C: ContextualCodec & HasSchemaAst,
        F: def() -> Effect[C.A, SchemaIssue, Self.D],
        Check: def(C.A) raises SchemaIssue -> None,
    ](
        deinit self,
        var name: RecordName,
        var codec: C,
        var factory: F,
        var validate: Check,
    ) -> NativeRecordBuilder[
        Self.V,
        Self.D,
        Self.E,
        PreparedEffectRecordField[
            PreparedEffectCodec[C],
            RecordUnit,
            Self.Fields,
            Defaulted[
                C.A, SchemaIssue, Self.D, F, _NativeDefaultValidator[C.A, Check]
            ],
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime V = _NativeDefaultValidator[C.A, Check]
        comptime P = Defaulted[C.A, SchemaIssue, Self.D, F, V]
        comptime Node = PreparedEffectRecordField[
            PreparedEffectCodec[C], RecordUnit, Self.Fields, P
        ]
        return NativeRecordBuilder[Self.V, Self.D, Self.E, Node](
            Node(
                name^,
                PreparedEffectCodec[C](codec^),
                RecordUnit(),
                P(factory^, V(validate^)),
                self.fields^,
            )
        )

    def default_with_context_named[
        C: ContextualCodec & HasSchemaAst,
        F: def() -> Effect[C.A, SchemaIssue, Self.D],
        Check: def(C.A, mut Optional[ParseContext]) raises SchemaIssue -> None,
    ](
        deinit self,
        var name: RecordName,
        var codec: C,
        var factory: F,
        var validate: Check,
    ) -> NativeRecordBuilder[
        Self.V,
        Self.D,
        Self.E,
        PreparedEffectRecordField[
            PreparedEffectCodec[C],
            RecordUnit,
            Self.Fields,
            Defaulted[
                C.A,
                SchemaIssue,
                Self.D,
                F,
                ContextDefaultValidator[C.A, SchemaIssue, Check],
            ],
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime V = ContextDefaultValidator[C.A, SchemaIssue, Check]
        comptime P = Defaulted[C.A, SchemaIssue, Self.D, F, V]
        comptime Node = PreparedEffectRecordField[
            PreparedEffectCodec[C], RecordUnit, Self.Fields, P
        ]
        return NativeRecordBuilder[Self.V, Self.D, Self.E, Node](
            Node(
                name^,
                PreparedEffectCodec[C](codec^),
                RecordUnit(),
                P(factory^, V(validate^)),
                self.fields^,
            )
        )
