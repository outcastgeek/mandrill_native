"""Prepared JSON object cursors and preadmitted record/object output owners."""
from ..collections.object_representation import (
    PreparedObjectCursor,
    PreparedRecordRepresentation,
    PreparedObjectNames,
)
from ..context import ParsePolicy
from ..json import (
    JsonValue,
    PreparedJsonString,
    PreparedJsonParserPool,
    ValueKind,
    _equal,
)
from ..document import PreparedJsonDocument
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource
from ..validation_pool import PreparedJsonValidationPool
from .object_values import PreparedObjectEntry
from ...memory.storage import MemoryError


@fieldwise_init
struct PreparedJsonObjectCursor(PreparedObjectCursor):
    comptime Encoded = JsonValue
    var _next: Optional[JsonValue]
    var _count: Int
    var _names: PreparedJsonParserPool
    var _policy: ParsePolicy

    def remaining(self) -> Int:
        return self._count

    def take_next(
        mut self,
    ) raises SchemaIssue -> Optional[PreparedObjectEntry[JsonValue]]:
        if not self._next:
            if self._count == 0:
                return None
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var value = self._next.take()
        var name = PreparedJsonString.copy_from(
            value.member_name(), self._names, self._policy
        )
        var following = value.next_sibling()
        if self._count <= 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self._count -= 1
        self._next = following^
        return PreparedObjectEntry[JsonValue](name^, value^)


@fieldwise_init
struct PreparedJsonObjectWrite(Movable):
    var document: PreparedJsonDocument
    var root: Int
    var maximum: Int
    var written: Int
    var exact: Bool

    def into_parts(
        deinit self,
    ) -> Tuple[PreparedJsonDocument, Int, Int, Int, Bool]:
        return self.document^, self.root, self.maximum, self.written, self.exact


@fieldwise_init
struct PreparedJsonObjectRepresentation(PreparedRecordRepresentation):
    comptime Encoded = JsonValue
    comptime Cursor = PreparedJsonObjectCursor
    comptime WriteAdmission = PreparedJsonObjectWrite
    var names: PreparedJsonParserPool
    var output: PreparedJsonParserPool
    var validation: PreparedJsonValidationPool

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.names.try_clone(),
            self.output.try_clone(),
            self.validation.try_clone(),
        )

    def read(
        self, var input: JsonValue, policy: ParsePolicy
    ) raises SchemaIssue -> Self.Cursor:
        self.validation.check_parse_limits(input, policy)
        if input.kind() != ValueKind.object:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.object, input.kind()
            )
        var count = input.count()
        var names: PreparedJsonParserPool
        try:
            names = self.names.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        var next = input.first_child()
        return Self.Cursor(next^, count, names^, policy)

    def admit_write[
        N: PreparedObjectNames
    ](
        self, names: N, policy: ParsePolicy
    ) raises SchemaIssue -> Self.WriteAdmission:
        var count = names.count()
        if count < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if count > policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        var document = self.output.admit_document(policy)
        var root = document.make(ValueKind.object, 1, "".as_bytes())
        document.preflight_names_view(root, names)
        return Self.WriteAdmission(document^, root, count, 0, True)

    def admit_record_write[
        N: PreparedObjectNames
    ](
        self, guaranteed: N, maximum_fields: Int, policy: ParsePolicy
    ) raises SchemaIssue -> Self.WriteAdmission:
        if maximum_fields < 0 or guaranteed.count() > maximum_fields:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var document = self.output.admit_document(policy)
        var root = document.make(ValueKind.object, 1, "".as_bytes())
        document.preflight_names_view(root, guaranteed)
        return Self.WriteAdmission(document^, root, maximum_fields, 0, False)

    def preflight(
        self, mut writer: Self.WriteAdmission, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue:
        if writer.written >= writer.maximum:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        writer.document.preflight_object(writer.root, name)

    def push(
        self,
        mut writer: Self.WriteAdmission,
        name: Span[mut=False, UInt8, _],
        var value: JsonValue,
    ) raises SchemaIssue:
        self.preflight(writer, name)
        var node = writer.document.copy_value(value, 2)
        writer.document.append(writer.root, node, name)
        writer.written += 1

    def finish(
        self, var writer: Self.WriteAdmission
    ) raises SchemaIssue -> JsonValue:
        var document, root, maximum, written, exact = writer^.into_parts()
        if not exact or written != maximum:
            raise SchemaIssue(
                SchemaIssueKind.invalid_definition, 0, maximum, written
            )
        return document^.finish(root)

    def finish_record(
        self, var writer: Self.WriteAdmission
    ) raises SchemaIssue -> JsonValue:
        var document, root, maximum, written, exact = writer^.into_parts()
        if exact or written > maximum:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return document^.finish(root)
