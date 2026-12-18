"""Owned record-field flattening with an explicit typed constructor bridge."""
from std.builtin.rebind import rebind_var
from std.builtin.variadics import _MLIR
from ..records.pure import RecordUnit, RecordFields


trait RecordCollected(Deinitable, Movable):
    comptime Values: Movable & Deinitable
    comptime Flat: Movable & Deinitable

    @staticmethod
    def field_types() -> _MLIR.KGENParamListType[Movable & Deinitable]:
        ...

    @staticmethod
    def flatten(var values: Self.Values) -> Self.Flat:
        ...


@fieldwise_init
struct RecordCollectedEmpty(RecordCollected):
    comptime Values = RecordUnit
    comptime Flat = Tuple[]

    @staticmethod
    def field_types() -> _MLIR.KGENParamListType[Movable & Deinitable]:
        return TypeList.Of[Trait=Movable & Deinitable]().values

    @staticmethod
    def flatten(var values: Self.Values) -> Self.Flat:
        _ = values^
        return Tuple[]()


comptime _ConcatRecordMapper[
    A: _MLIR.KGENParamListType[Movable & Deinitable],
    B: _MLIR.KGENParamListType[Movable & Deinitable],
    idx: Int,
] = (
    TypeList[A]()[idx]
    if idx < TypeList[A]().length
    else TypeList[B]()[idx - TypeList[A]().length]
)


@fieldwise_init
struct RecordCollectedField[A: Movable & Deinitable, Tail: RecordCollected](
    RecordCollected
):
    comptime Values = Tuple[Self.A, Self.Tail.Values]
    comptime _HeadTypes = TypeList.Of[Trait=Movable & Deinitable, Self.A]().values
    comptime Types = TypeList.Tabulate[
        Trait=Movable & Deinitable,
        TypeList[Self.Tail.field_types()]().length + 1,
        _ConcatRecordMapper[Self.Tail.field_types(), Self._HeadTypes, _],
    ]()
    comptime Flat = Tuple[*Self.Types]

    @staticmethod
    def field_types() -> _MLIR.KGENParamListType[Movable & Deinitable]:
        return Self.Types.values

    @staticmethod
    def flatten(var values: Self.Values) -> Self.Flat:
        var head: Optional[Self.A] = None
        var tail: Optional[Self.Tail.Values] = None

        def take[
            index: Int
        ](var item: Self.Values.Ts[index]) {mut head, mut tail}:
            comptime if index == 0:
                head = rebind_var[Self.A](item^)
            else:
                tail = rebind_var[Self.Tail.Values](item^)

        values^.consume_elements(take)
        comptime TailTypes = TypeList[
            Trait=Movable & Deinitable, Self.Tail.field_types()
        ]()
        comptime assert Self.Tail.Flat == Tuple[*TailTypes]
        comptime assert TailTypes.all_conforms_to[Movable]()
        var previous = rebind_var[Tuple[*TailTypes]](
            Self.Tail.flatten(tail.take())
        )
        var result = previous^.concat(Tuple(head.take()))
        comptime assert type_of(result) == Self.Flat
        return rebind_var[Self.Flat](result^)


comptime RecordConstructorValues[C: RecordCollected] = Tuple[
    *TypeList[Trait=Movable & Deinitable, C.field_types()]()
]


@fieldwise_init
struct RecordConstructor[
    T: Movable & Deinitable,
    Fields: RecordFields,
    Collected: RecordCollected,
    Args: Movable & Deinitable,
    K: def(var Args) -> T,
](Movable, def(var Fields.Values) -> Fields.Record):
    var constructor: Self.K

    def __call__(self, var values: Self.Fields.Values) -> Self.Fields.Record:
        comptime assert Self.Fields.Values == Self.Collected.Values
        comptime assert Self.Fields.Record == Self.T
        comptime assert Self.Args == RecordConstructorValues[Self.Collected]
        var flattened = Self.Collected.flatten(
            rebind_var[Self.Collected.Values](values^)
        )
        return rebind_var[Self.Fields.Record](
            self.constructor(rebind_var[Self.Args](flattened^))
        )
