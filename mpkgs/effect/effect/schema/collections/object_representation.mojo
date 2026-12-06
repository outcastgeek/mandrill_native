"""Owned object traversal and preflight contracts for homogeneous/record codecs."""
from ..context import ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind
from ..json import PreparedJsonString
from ..records.object_values import PreparedObjectEntry
from ...memory.storage import MemoryError


trait PreparedObjectNames(Deinitable, Movable):
    def count(self) -> Int:
        ...

    def name(
        ref self, index: Int
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        ...


@fieldwise_init
struct PreparedObjectEntryNames[A: Movable & Deinitable, origin: ImmOrigin](
    PreparedObjectNames
):
    var entries: Span[mut=False, PreparedObjectEntry[Self.A], Self.origin]

    def count(self) -> Int:
        return len(self.entries)

    def name(
        ref self, index: Int
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        if index < 0 or index >= len(self.entries):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var text = self.entries[index].name()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(text.unsafe_ptr())
            ),
            length=len(text),
        )


trait PreparedObjectCursor(Deinitable, Movable):
    comptime Encoded: Movable & Deinitable

    def remaining(self) -> Int:
        ...

    def take_next(
        mut self,
    ) raises SchemaIssue -> Optional[PreparedObjectEntry[Self.Encoded]]:
        ...


trait PreparedObjectRepresentation(Deinitable, Movable):
    comptime Encoded: Movable & Deinitable
    comptime Cursor: PreparedObjectCursor
    comptime WriteAdmission: Movable & Deinitable

    def try_clone(self) raises MemoryError -> Self:
        ...

    def read(
        self, var input: Self.Encoded, policy: ParsePolicy
    ) raises SchemaIssue -> Self.Cursor:
        ...

    def admit_write[
        N: PreparedObjectNames
    ](
        self, names: N, policy: ParsePolicy
    ) raises SchemaIssue -> Self.WriteAdmission:
        ...

    def preflight(
        self, mut writer: Self.WriteAdmission, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue:
        ...

    def push(
        self,
        mut writer: Self.WriteAdmission,
        name: Span[mut=False, UInt8, _],
        var value: Self.Encoded,
    ) raises SchemaIssue:
        ...

    def finish(
        self, var writer: Self.WriteAdmission
    ) raises SchemaIssue -> Self.Encoded:
        ...


trait PreparedRecordRepresentation(PreparedObjectRepresentation):
    def admit_record_write[
        N: PreparedObjectNames
    ](
        self, guaranteed: N, maximum_fields: Int, policy: ParsePolicy
    ) raises SchemaIssue -> Self.WriteAdmission:
        ...

    def finish_record(
        self, var writer: Self.WriteAdmission
    ) raises SchemaIssue -> Self.Encoded:
        ...
