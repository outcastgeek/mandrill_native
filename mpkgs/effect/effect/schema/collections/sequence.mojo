"""Owning sequence cursors and preadmitted representation output contracts."""
from ..context import ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind
from ..json import JsonValue, ValueKind, PreparedJsonParserPool
from ..document import PreparedJsonDocument, admit_document
from ..validation import check_json_limits
from ..validation_pool import PreparedJsonValidationPool
from ...memory.storage import MemoryError


trait PreparedSequenceCursor(Deinitable, Movable):
    comptime Encoded: Movable & Deinitable

    def remaining(self) -> Int:
        ...

    def take_next(mut self) raises SchemaIssue -> Optional[Self.Encoded]:
        ...


trait PreparedSequenceRepresentation(Deinitable, Movable):
    comptime Encoded: Movable & Deinitable
    comptime Cursor: PreparedSequenceCursor
    comptime WriteAdmission: Movable & Deinitable

    def try_clone(self) raises MemoryError -> Self:
        ...

    def read(
        self, var input: Self.Encoded, policy: ParsePolicy
    ) raises SchemaIssue -> Self.Cursor:
        ...

    def admit_write(
        self, count: Int, policy: ParsePolicy
    ) raises SchemaIssue -> Self.WriteAdmission:
        ...

    def preflight(self, mut writer: Self.WriteAdmission) raises SchemaIssue:
        ...

    def push(
        self, mut writer: Self.WriteAdmission, var value: Self.Encoded
    ) raises SchemaIssue:
        ...

    def finish(
        self, var writer: Self.WriteAdmission
    ) raises SchemaIssue -> Self.Encoded:
        ...


@fieldwise_init
struct PreparedJsonSequenceCursor(PreparedSequenceCursor):
    comptime Encoded = JsonValue
    var next: Optional[JsonValue]
    var count: Int

    def remaining(self) -> Int:
        return self.count

    def take_next(mut self) raises SchemaIssue -> Optional[JsonValue]:
        if not self.next:
            if self.count == 0:
                return None
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var value = self.next.take()
        var following = value.next_sibling()
        if self.count <= 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self.count -= 1
        if self.count == 0 and following:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self.next = following^
        return value^


@fieldwise_init
struct PreparedJsonSequenceWriteAdmission(Movable):
    var document: PreparedJsonDocument
    var root: Int
    var remaining: Int

    def into_parts(deinit self) -> Tuple[PreparedJsonDocument, Int, Int]:
        return self.document^, self.root, self.remaining


@fieldwise_init
struct PreparedJsonSequenceRepresentation(PreparedSequenceRepresentation):
    comptime Encoded = JsonValue
    comptime Cursor = PreparedJsonSequenceCursor
    comptime WriteAdmission = PreparedJsonSequenceWriteAdmission
    var output: PreparedJsonParserPool
    var validation: PreparedJsonValidationPool

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.output.try_clone(), self.validation.try_clone())

    def read(
        self, var input: JsonValue, policy: ParsePolicy
    ) raises SchemaIssue -> Self.Cursor:
        self.validation.check_parse_limits(input, policy)
        var kind = input.kind()
        if kind != ValueKind.array:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.array, kind
            )
        var count = input.count()
        var next = input.first_child()
        if (count == 0) != (not next):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return Self.Cursor(next^, count)

    def admit_write(
        self, count: Int, policy: ParsePolicy
    ) raises SchemaIssue -> Self.WriteAdmission:
        if count < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var document = admit_document(self.output, policy)
        var root = document.make(
            ValueKind.array, 1, StaticString("").as_bytes()
        )
        document.preflight_array(root, count)
        return Self.WriteAdmission(document^, root, count)

    def preflight(self, mut writer: Self.WriteAdmission) raises SchemaIssue:
        if writer.remaining <= 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        writer.document.preflight_array(writer.root, 1)

    def push(
        self, mut writer: Self.WriteAdmission, var value: JsonValue
    ) raises SchemaIssue:
        self.preflight(writer)
        var child = writer.document.copy_value(value, 2)
        writer.document.append(writer.root, child, StaticString("").as_bytes())
        writer.remaining -= 1

    def finish(
        self, var writer: Self.WriteAdmission
    ) raises SchemaIssue -> JsonValue:
        if writer.remaining != 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var document, root, remaining = writer^.into_parts()
        return document^.finish(root)


from ..prepared_array import PreparedJsonArray
from std.builtin.rebind import rebind_var


@fieldwise_init
struct PreparedArraySequenceCursor[T: Movable & Deinitable](
    PreparedSequenceCursor
):
    comptime Encoded = Self.T
    var values: PreparedJsonArray[Self.T]

    def remaining(self) -> Int:
        return len(self.values)

    def take_next(mut self) raises SchemaIssue -> Optional[Self.Encoded]:
        comptime assert (
            Self.Encoded == Self.T
        ), "array cursor element role must match actual payload"
        return rebind_var[Optional[Self.Encoded]](self.values.remove_first())


def sequence_cursor[
    T: Movable & Deinitable
](var values: PreparedJsonArray[T]) -> PreparedArraySequenceCursor[T]:
    return PreparedArraySequenceCursor[T](values^)
