"""Checked factories derived from real named fields and explicit codec selections."""
from std.reflection import reflect
from std.builtin.rebind import rebind_var
from ..codec import ReusablePureCodec
from ..ast import HasSchemaAst
from ..context import ParsePolicy
from ..issue import SchemaIssue
from ..strings import SchemaString
from ..records.pure import (
    RecordGetter,
    RecordBuilder,
    RecordNil,
    RecordFields,
    RecordField,
    RecordUnit,
    RecordName,
    RecordCodec,
    _required_missing,
    _never_omit,
)
from ..records.resources import RecordResources
from ...core.defect import Defect
from ...memory.storage import PreparedMemory, MemoryError
from .context import factory_defect
from .record_constructor import (
    RecordCollected,
    RecordCollectedEmpty,
    RecordCollectedField,
    RecordConstructor,
    RecordConstructorValues,
)


trait EffectJsonSchema(Deinitable, Movable):
    """A named declaration selecting every codec explicitly in its factory."""

    pass


@fieldwise_init
struct ReflectedField[
    T: Movable & Deinitable, index: Int, A: Movable & Deinitable
](RecordGetter):
    comptime Record = Self.T
    comptime Field = Self.A

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.T, origin]) -> Pointer[Self.Field, origin]:
        comptime assert (
            Self.A == reflect[Self.T].field_at[Self.index].T
        ), "field getter must borrow the exact declared field type"
        var pointer = Pointer(to=reflect[Self.T].field_ref[Self.index](value[]))
        return rebind_var[Pointer[Self.A, origin]](pointer)


@fieldwise_init
struct RecordSchemaBuilder[
    T: EffectJsonSchema,
    Fields: RecordFields = RecordNil[T],
    Collected: RecordCollected = RecordCollectedEmpty,
    count: Int = 0,
](Movable):
    var builder: RecordBuilder[Self.T, Self.Fields]
    var memory: PreparedMemory
    var error_context: StaticString

    @staticmethod
    def new(
        error_context: StaticString, memory: PreparedMemory
    ) raises Defect -> RecordSchemaBuilder[Self.T]:
        comptime assert reflect[
            Self.T
        ].is_struct(), "JSON records require named fields"
        try:
            return RecordSchemaBuilder[Self.T](
                RecordBuilder[Self.T].new(), memory.try_clone(), error_context
            )
        except refused:
            raise factory_defect(
                SchemaIssue.backing(refused), error_context, memory
            )

    def field[
        C: ReusablePureCodec & HasSchemaAst
    ](deinit self, var codec: C) raises Defect -> RecordSchemaBuilder[
        Self.T,
        RecordField[
            C,
            ReflectedField[Self.T, Self.count, C.A],
            Self.Fields,
            RecordUnit,
            RecordUnit,
            True,
            _required_missing[C.A],
            _never_omit[C.A],
        ],
        RecordCollectedField[C.A, Self.Collected],
        Self.count + 1,
    ]:
        comptime assert (
            Self.count < reflect[Self.T].field_count()
        ), "too many codecs for declared record fields"
        comptime assert (
            C.A == reflect[Self.T].field_at[Self.count].T
        ), "field codec must decode the exact declared field type"
        comptime assert (
            C.Encoded == JsonValue
        ), "derived JSON field codec must encode JsonValue"
        var name: RecordName
        try:
            comptime names = reflect[Self.T].field_names()
            comptime spelling = names[Self.count]
            name = RecordName.owned_string(
                SchemaString.from_text(materialize[spelling](), self.memory)
            )
        except refused:
            raise factory_defect(
                SchemaIssue.backing(refused), self.error_context, self.memory
            )
        var next = self.builder^.field_named(
            name^, ReflectedField[Self.T, Self.count, C.A](), codec^
        )
        return RecordSchemaBuilder[
            Self.T,
            type_of(next.fields),
            RecordCollectedField[C.A, Self.Collected],
            Self.count + 1,
        ](next^, self.memory^, self.error_context)

    def finish[
        Args: Movable & Deinitable, //, K: def(var Args) -> Self.T
    ](
        deinit self,
        var construct: K,
        policy: ParsePolicy,
        var resources: RecordResources,
    ) raises Defect -> RecordCodec[
        Self.Fields,
        RecordConstructor[Self.T, Self.Fields, Self.Collected, Args, K],
    ]:
        comptime assert (
            Self.count == reflect[Self.T].field_count()
        ), "select exactly one codec for every declared record field"
        comptime assert (
            Self.Fields.Values == Self.Collected.Values
        ), "derived constructor must consume the selected declared fields"
        comptime assert (
            Args == RecordConstructorValues[Self.Collected]
        ), "constructor must consume the exact selected record field types"
        comptime assert (
            RecordConstructorValues[Self.Collected]
            == Tuple[*reflect[Self.T].field_types()]
        ), "constructor must consume the exact declared record field types"
        try:
            return self.builder^.finish(
                policy,
                resources^,
                RecordConstructor[Self.T, Self.Fields, Self.Collected, Args, K](
                    construct^
                ),
            )
        except issue:
            raise factory_defect(issue^, self.error_context, self.memory)


from ..json import JsonValue
