"""Checked typed prepared record construction; every field changes Values."""
from .effect_fields import (
    PreparedEffectRecordNil,
    PreparedEffectRecordField,
    EffectRecordFields,
)
from .effect_state import (
    PreparedGenericRecordResources,
    JsonRecordBacking,
    RecordBacking,
    SelectedErrorPolicy,
)
from .effect_codec import PreparedEffectRecordCodec
from .field_policy import (
    Required,
    EffectOptionalField,
    Defaulted,
    ChildDefaultValidator,
    ContextDefaultValidator,
)
from .pure import RecordGetter, RecordName, RecordResources
from ..prepared_codec import PreparedCodec
from ..json import JsonValue
from ..context import ParsePolicy, ParseContext
from ..ast import SchemaAst, SchemaShape, SchemaProperty
from ..issue import SchemaIssue
from ...core.computation import Effect, HasMemory
from ...core.outcome import Outcome
from ...memory.storage import MemoryError
from ...memory.buffer import PreparedValues


@fieldwise_init
struct PreparedEffectRecordBuilder[
    T: Movable & Deinitable,
    D: HasMemory,
    E: HasMemory,
    X: Movable & Deinitable,
    V: Movable & Deinitable = JsonValue,
    Fields: EffectRecordFields = PreparedEffectRecordNil[V, D, E, X],
](Movable):
    var fields: Self.Fields

    @staticmethod
    def new() -> (
        PreparedEffectRecordBuilder[
            Self.T,
            Self.D,
            Self.E,
            Self.X,
            Self.V,
            PreparedEffectRecordNil[Self.V, Self.D, Self.E, Self.X],
        ]
    ):
        return PreparedEffectRecordBuilder[
            Self.T,
            Self.D,
            Self.E,
            Self.X,
            Self.V,
            PreparedEffectRecordNil[Self.V, Self.D, Self.E, Self.X],
        ](PreparedEffectRecordNil[Self.V, Self.D, Self.E, Self.X]())

    def field[
        name: StaticString, C: PreparedCodec, G: RecordGetter
    ](deinit self, var codec: C, var getter: G) -> PreparedEffectRecordBuilder[
        Self.T,
        Self.D,
        Self.E,
        Self.X,
        Self.V,
        PreparedEffectRecordField[
            C, G, Self.Fields, Required[C.A, Self.X, Self.D], name
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.Error == Self.X
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert G.Record == Self.T
        comptime assert G.Field == C.A
        comptime assert name.byte_length() > 0, "field names must be nonempty"
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime F = PreparedEffectRecordField[
            C, G, Self.Fields, Required[C.A, Self.X, Self.D], name
        ]
        return PreparedEffectRecordBuilder[
            Self.T, Self.D, Self.E, Self.X, Self.V, F
        ](
            F(
                RecordName.literal(name),
                codec^,
                getter^,
                Required[C.A, Self.X, Self.D](),
                self.fields^,
            )
        )

    def field_named[
        C: PreparedCodec, G: RecordGetter
    ](
        deinit self, var name: RecordName, var codec: C, var getter: G
    ) -> PreparedEffectRecordBuilder[
        Self.T,
        Self.D,
        Self.E,
        Self.X,
        Self.V,
        PreparedEffectRecordField[
            C, G, Self.Fields, Required[C.A, Self.X, Self.D]
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.Error == Self.X
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert G.Record == Self.T
        comptime assert G.Field == C.A
        comptime F = PreparedEffectRecordField[
            C, G, Self.Fields, Required[C.A, Self.X, Self.D]
        ]
        return PreparedEffectRecordBuilder[
            Self.T, Self.D, Self.E, Self.X, Self.V, F
        ](
            F(
                name^,
                codec^,
                getter^,
                Required[C.A, Self.X, Self.D](),
                self.fields^,
            )
        )

    def optional[
        name: StaticString,
        C: PreparedCodec,
        G: RecordGetter,
        F: def() -> Effect[C.A, Self.X, Self.D],
        O: def(C.A) -> Bool,
    ](
        deinit self,
        var codec: C,
        var getter: G,
        var missing: F,
        var omit: O,
        var annotation: Optional[JsonValue] = None,
    ) -> PreparedEffectRecordBuilder[
        Self.T,
        Self.D,
        Self.E,
        Self.X,
        Self.V,
        PreparedEffectRecordField[
            C,
            G,
            Self.Fields,
            EffectOptionalField[C.A, Self.X, Self.D, F, O],
            name,
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.Error == Self.X
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert G.Record == Self.T
        comptime assert G.Field == C.A
        comptime assert name.byte_length() > 0
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime P = EffectOptionalField[C.A, Self.X, Self.D, F, O]
        comptime Node = PreparedEffectRecordField[C, G, Self.Fields, P, name]
        return PreparedEffectRecordBuilder[
            Self.T, Self.D, Self.E, Self.X, Self.V, Node
        ](
            Node(
                RecordName.literal(name),
                codec^,
                getter^,
                P(missing^, omit^, annotation^),
                self.fields^,
            )
        )

    def default_with[
        name: StaticString,
        C: PreparedCodec,
        G: RecordGetter,
        F: def() -> Effect[C.A, Self.X, Self.D],
    ](
        deinit self,
        var codec: C,
        var getter: G,
        var factory: F,
        var annotation: Optional[JsonValue] = None,
    ) -> PreparedEffectRecordBuilder[
        Self.T,
        Self.D,
        Self.E,
        Self.X,
        Self.V,
        PreparedEffectRecordField[
            C,
            G,
            Self.Fields,
            Defaulted[
                C.A, Self.X, Self.D, F, ChildDefaultValidator[C.A, Self.X]
            ],
            name,
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.Error == Self.X
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert G.Record == Self.T
        comptime assert G.Field == C.A
        comptime assert name.byte_length() > 0
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime Check = ChildDefaultValidator[C.A, Self.X]
        comptime P = Defaulted[C.A, Self.X, Self.D, F, Check]
        comptime Node = PreparedEffectRecordField[C, G, Self.Fields, P, name]
        return PreparedEffectRecordBuilder[
            Self.T, Self.D, Self.E, Self.X, Self.V, Node
        ](
            Node(
                RecordName.literal(name),
                codec^,
                getter^,
                P(factory^, Check(), annotation^),
                self.fields^,
            )
        )

    def default_with_context[
        name: StaticString,
        C: PreparedCodec,
        G: RecordGetter,
        F: def() -> Effect[C.A, Self.X, Self.D],
        Check: def(C.A, mut Optional[ParseContext]) raises Self.X -> None,
    ](
        deinit self,
        var codec: C,
        var getter: G,
        var factory: F,
        var validate: Check,
        var annotation: Optional[JsonValue] = None,
    ) -> PreparedEffectRecordBuilder[
        Self.T,
        Self.D,
        Self.E,
        Self.X,
        Self.V,
        PreparedEffectRecordField[
            C,
            G,
            Self.Fields,
            Defaulted[
                C.A,
                Self.X,
                Self.D,
                F,
                ContextDefaultValidator[C.A, Self.X, Check],
            ],
            name,
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.Error == Self.X
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert G.Record == Self.T
        comptime assert G.Field == C.A
        comptime assert name.byte_length() > 0
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime V = ContextDefaultValidator[C.A, Self.X, Check]
        comptime P = Defaulted[C.A, Self.X, Self.D, F, V]
        comptime Node = PreparedEffectRecordField[C, G, Self.Fields, P, name]
        return PreparedEffectRecordBuilder[
            Self.T, Self.D, Self.E, Self.X, Self.V, Node
        ](
            Node(
                RecordName.literal(name),
                codec^,
                getter^,
                P(factory^, V(validate^), annotation^),
                self.fields^,
            )
        )

    def finish[
        K: def(var Self.Fields.Values) -> Self.T,
        S: def(var Self.T) -> Self.Fields.Values,
        M: def(var SchemaIssue) -> Self.X,
        Classify: def(var Self.X) -> Outcome[SchemaIssue, Self.X],
    ](
        deinit self,
        policy: ParsePolicy,
        var resources: PreparedGenericRecordResources[
            Self.X, JsonRecordBacking
        ],
        var constructor: K,
        var splitter: S,
        var map_issue: M,
        var classify: Classify,
    ) raises SchemaIssue -> PreparedEffectRecordCodec[
        Self.T,
        Self.Fields,
        K,
        S,
        SelectedErrorPolicy[Self.X, M, Classify],
        JsonRecordBacking,
    ]:
        comptime assert Self.V == JsonValue
        return self^.finish_in(
            policy, resources^, constructor^, splitter^, map_issue^, classify^
        )

    def finish_in[
        B: RecordBacking,
        K: def(var Self.Fields.Values) -> Self.T,
        S: def(var Self.T) -> Self.Fields.Values,
        M: def(var SchemaIssue) -> Self.X,
        Classify: def(var Self.X) -> Outcome[SchemaIssue, Self.X],
    ](
        deinit self,
        policy: ParsePolicy,
        var resources: PreparedGenericRecordResources[Self.X, B],
        var constructor: K,
        var splitter: S,
        var map_issue: M,
        var classify: Classify,
    ) raises SchemaIssue -> PreparedEffectRecordCodec[
        Self.T, Self.Fields, K, S, SelectedErrorPolicy[Self.X, M, Classify], B
    ]:
        comptime assert B.Encoded == Self.V
        comptime assert Self.Fields.Error == Self.X
        comptime assert Self.Fields.DecodeEnv == Self.D
        comptime assert Self.Fields.EncodeEnv == Self.E
        comptime P = SelectedErrorPolicy[Self.X, M, Classify]
        var operations, backing, record = resources^.into_parts()
        var properties: PreparedValues[SchemaProperty]
        try:
            properties = PreparedValues[SchemaProperty](
                record.controls, self.fields.count()
            )
        except error:
            raise SchemaIssue.backing(error)
        record.policy = policy
        self.fields.properties(properties, record)
        var ast = SchemaAst.new(
            SchemaShape.object(properties^, policy.unknown_fields),
            record.controls,
        )
        ast.prepare(policy.limits, record.controls)
        try:
            var fields = (
                record.controls.reserve[Self.Fields]()
                .initialize(self.fields^)
                .share()
            )
            var construct = (
                record.controls.reserve[K]().initialize(constructor^).share()
            )
            var split = (
                record.controls.reserve[S]().initialize(splitter^).share()
            )
            var errors = (
                record.controls.reserve[P]()
                .initialize(P(map_issue^, classify^))
                .share()
            )
            return PreparedEffectRecordCodec[Self.T, Self.Fields, K, S, P, B](
                fields^,
                construct^,
                split^,
                errors^,
                backing^,
                Optional(operations^),
                record^,
                policy,
                ast^,
            )
        except error:
            raise SchemaIssue.backing(error)

    def optional_named[
        C: PreparedCodec,
        G: RecordGetter,
        F: def() -> Effect[C.A, Self.X, Self.D],
        O: def(C.A) -> Bool,
    ](
        deinit self,
        var name: RecordName,
        var codec: C,
        var getter: G,
        var missing: F,
        var omit: O,
        var annotation: Optional[JsonValue] = None,
    ) -> PreparedEffectRecordBuilder[
        Self.T,
        Self.D,
        Self.E,
        Self.X,
        Self.V,
        PreparedEffectRecordField[
            C, G, Self.Fields, EffectOptionalField[C.A, Self.X, Self.D, F, O]
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.Error == Self.X
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert G.Record == Self.T
        comptime assert G.Field == C.A
        comptime P = EffectOptionalField[C.A, Self.X, Self.D, F, O]
        comptime Node = PreparedEffectRecordField[C, G, Self.Fields, P]
        return PreparedEffectRecordBuilder[
            Self.T, Self.D, Self.E, Self.X, Self.V, Node
        ](
            Node(
                name^,
                codec^,
                getter^,
                P(missing^, omit^, annotation^),
                self.fields^,
            )
        )

    def default_with_named[
        C: PreparedCodec,
        G: RecordGetter,
        F: def() -> Effect[C.A, Self.X, Self.D],
    ](
        deinit self,
        var name: RecordName,
        var codec: C,
        var getter: G,
        var factory: F,
        var annotation: Optional[JsonValue] = None,
    ) -> PreparedEffectRecordBuilder[
        Self.T,
        Self.D,
        Self.E,
        Self.X,
        Self.V,
        PreparedEffectRecordField[
            C,
            G,
            Self.Fields,
            Defaulted[
                C.A, Self.X, Self.D, F, ChildDefaultValidator[C.A, Self.X]
            ],
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.Error == Self.X
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert G.Record == Self.T
        comptime assert G.Field == C.A
        comptime Check = ChildDefaultValidator[C.A, Self.X]
        comptime P = Defaulted[C.A, Self.X, Self.D, F, Check]
        comptime Node = PreparedEffectRecordField[C, G, Self.Fields, P]
        return PreparedEffectRecordBuilder[
            Self.T, Self.D, Self.E, Self.X, Self.V, Node
        ](
            Node(
                name^,
                codec^,
                getter^,
                P(factory^, Check(), annotation^),
                self.fields^,
            )
        )

    def default_with_context_named[
        C: PreparedCodec,
        G: RecordGetter,
        F: def() -> Effect[C.A, Self.X, Self.D],
        Check: def(C.A, mut Optional[ParseContext]) raises Self.X -> None,
    ](
        deinit self,
        var name: RecordName,
        var codec: C,
        var getter: G,
        var factory: F,
        var validate: Check,
        var annotation: Optional[JsonValue] = None,
    ) -> PreparedEffectRecordBuilder[
        Self.T,
        Self.D,
        Self.E,
        Self.X,
        Self.V,
        PreparedEffectRecordField[
            C,
            G,
            Self.Fields,
            Defaulted[
                C.A,
                Self.X,
                Self.D,
                F,
                ContextDefaultValidator[C.A, Self.X, Check],
            ],
        ],
    ]:
        comptime assert C.Encoded == Self.V
        comptime assert C.Error == Self.X
        comptime assert C.DecodeEnv == Self.D
        comptime assert C.EncodeEnv == Self.E
        comptime assert G.Record == Self.T
        comptime assert G.Field == C.A
        comptime V = ContextDefaultValidator[C.A, Self.X, Check]
        comptime P = Defaulted[C.A, Self.X, Self.D, F, V]
        comptime Node = PreparedEffectRecordField[C, G, Self.Fields, P]
        return PreparedEffectRecordBuilder[
            Self.T, Self.D, Self.E, Self.X, Self.V, Node
        ](
            Node(
                name^,
                codec^,
                getter^,
                P(factory^, V(validate^), annotation^),
                self.fields^,
            )
        )
