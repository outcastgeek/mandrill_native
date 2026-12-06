"""Owned heterogeneous object routes and exclusive selected route-index rows."""
from std.utils import Variant
from ..codec_parts.boxed import BoxedPureCodec
from ..json import JsonValue, PreparedJsonString
from ..strings import SchemaString
from ..prepared_array import PreparedJsonArrayPool, PreparedJsonArray
from ..issue import SchemaIssue, SchemaIssueKind
from ...memory.storage import PreparedMemory, MemoryError, _checked_add
from ...memory.buffer import PreparedValues
from .string import CheckedStringPattern, NoStringPattern


@fieldwise_init
struct MultiplePatternPolicy(ImplicitlyCopyable, Movable):
    var _all: Bool

    @staticmethod
    def reject() -> Self:
        return Self(False)

    @staticmethod
    def validate_all() -> Self:
        return Self(True)


@fieldwise_init
struct DeclaredProperty[A: Movable & Deinitable](Movable):
    var name: SchemaString
    var codec: BoxedPureCodec[Self.A, JsonValue]


@fieldwise_init
struct PatternProperty[A: Movable & Deinitable, P: CheckedStringPattern](
    Movable
):
    var pattern: Self.P
    var codec: BoxedPureCodec[Self.A, JsonValue]


comptime PreparedPatternProperty[
    A: Movable & Deinitable, P: CheckedStringPattern
] = PatternProperty[A, P]


@fieldwise_init
struct ObjectConstraintDefinition[
    A: Movable & Deinitable, Name: Movable & Deinitable, P: CheckedStringPattern
](Movable):
    var names: BoxedPureCodec[Self.Name, JsonValue]
    var declared: PreparedValues[DeclaredProperty[Self.A]]
    var patterns: PreparedValues[PatternProperty[Self.A, Self.P]]
    var additional: Optional[BoxedPureCodec[Self.A, JsonValue]]
    var minimum: Int
    var maximum: Int
    var multiple_patterns: MultiplePatternPolicy

    def max_routes(self) raises MemoryError -> Int:
        if len(self.declared):
            return _checked_add(len(self.patterns), 1)
        return max(len(self.patterns), Int(Bool(self.additional)))


comptime ObjectConstraints[
    A: Movable & Deinitable, P: CheckedStringPattern = NoStringPattern
] = ObjectConstraintDefinition[A, SchemaString, P]
comptime PreparedObjectConstraints[
    A: Movable & Deinitable, P: CheckedStringPattern = NoStringPattern
] = ObjectConstraintDefinition[A, PreparedJsonString, P]


struct SelectedRoutes(Movable):
    var _rows: Variant[PreparedValues[Int], PreparedJsonArray[Int]]

    def __init__(
        out self,
        *,
        var rows: Variant[PreparedValues[Int], PreparedJsonArray[Int]],
    ):
        self._rows = rows^

    @staticmethod
    def ordinary(memory: PreparedMemory, count: Int) raises MemoryError -> Self:
        return Self(
            rows=Variant[PreparedValues[Int], PreparedJsonArray[Int]](
                PreparedValues[Int](memory, count)
            )
        )

    @staticmethod
    def prepared(
        pool: PreparedJsonArrayPool[Int], count: Int
    ) raises MemoryError -> Self:
        var rows = pool.reserve()
        if count > rows.capacity():
            raise MemoryError(MemoryError.NoSlot)
        return Self(
            rows=Variant[PreparedValues[Int], PreparedJsonArray[Int]](rows^)
        )

    def as_slice(self) -> Span[mut=False, Int, origin_of(self)]:
        var data = (
            self._rows[PreparedValues[Int]]
            .as_span() if self._rows.isa[PreparedValues[Int]]() else self._rows[
                PreparedJsonArray[Int]
            ]
            .as_slice()
        )
        return Span(
            unsafe_ptr=Pointer[Int, origin_of(self)](
                unsafe_from_address=Int(data.unsafe_ptr())
            ),
            length=len(data),
        )

    def append(mut self, route: Int) raises SchemaIssue:
        try:
            if self._rows.isa[PreparedValues[Int]]():
                self._rows[PreparedValues[Int]].append(route)
            else:
                self._rows[PreparedJsonArray[Int]].append(route)
        except error:
            raise SchemaIssue.backing(error)
