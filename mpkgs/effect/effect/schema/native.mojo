"""Owned native representation adapters with checked R-backed collections."""
from .json import (
    JsonValue,
    ValueKind,
    PreparedJsonParserPool,
    _equal,
    _Document,
)
from .document import PreparedJsonDocument, admit_document, growing_document
from .context import ParsePolicy
from .kinds import value_kind
from .issue import SchemaIssue, SchemaIssueKind, SchemaResource
from .validation import check_json_limits
from .prepared_array import PreparedJsonArray, PreparedJsonArrayPool
from .records.object_values import PreparedObjectValue, PreparedObjectEntry
from ..memory.storage import MemoryError


trait ObjectRepresentation(Deinitable, Movable):
    comptime Encoded: Movable & Deinitable

    def try_clone(self) raises MemoryError -> Self:
        ...

    def read_object(
        self, var value: Self.Encoded, policy: ParsePolicy
    ) raises SchemaIssue -> PreparedObjectValue[Self.Encoded]:
        ...

    def write_object(
        self, var fields: PreparedObjectValue[Self.Encoded], policy: ParsePolicy
    ) raises SchemaIssue -> Self.Encoded:
        ...


trait SequenceRepresentation(Deinitable, Movable):
    comptime Encoded: Movable & Deinitable

    def try_clone(self) raises MemoryError -> Self:
        ...

    def read_sequence(
        self, var value: Self.Encoded, policy: ParsePolicy
    ) raises SchemaIssue -> PreparedJsonArray[Self.Encoded]:
        ...

    def write_sequence(
        self, var items: PreparedJsonArray[Self.Encoded], policy: ParsePolicy
    ) raises SchemaIssue -> Self.Encoded:
        ...


def _check(value: JsonValue, policy: ParsePolicy) raises SchemaIssue:
    check_json_limits(value, policy)


@fieldwise_init
struct JsonRepresentation(ObjectRepresentation, SequenceRepresentation):
    comptime Encoded = JsonValue
    var parser: PreparedJsonParserPool
    var field_pool: PreparedJsonArrayPool[PreparedObjectEntry[JsonValue]]
    var item_pool: PreparedJsonArrayPool[JsonValue]

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.parser.try_clone(),
            self.field_pool.try_clone(),
            self.item_pool.try_clone(),
        )

    def read_sequence(
        self, var value: JsonValue, policy: ParsePolicy
    ) raises SchemaIssue -> PreparedJsonArray[JsonValue]:
        _check(value, policy)
        if value.kind() != ValueKind.array:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.array,
                value_kind(value),
            )
        var result: PreparedJsonArray[JsonValue]
        var count = value.count()
        try:
            result = self.item_pool.reserve()
            if count > result.capacity():
                raise MemoryError(MemoryError.NoSlot, count, result.capacity())
        except error:
            raise SchemaIssue.backing(error)
        var cursor = value.view().first_child()
        while cursor:
            var item = cursor.value()
            var child = value._materialize(item)
            try:
                result.append(child^)
            except error:
                raise SchemaIssue.backing(error)
            cursor = item.next_sibling()
        return result^

    def write_sequence(
        self, var items: PreparedJsonArray[JsonValue], policy: ParsePolicy
    ) raises SchemaIssue -> JsonValue:
        if len(items) > policy.limits.collection:
            raise SchemaIssue(
                SchemaIssueKind.collection_limit,
                0,
                policy.limits.collection,
                len(items),
            )
        var document = admit_document(self.parser, policy)
        var root = document.make(
            ValueKind.array, 1, Span[mut=False, UInt8, origin_of(self)]()
        )
        document.preflight_array(root, len(items))
        var elements = items.as_slice()
        for index in range(len(elements)):
            var child = document.copy_value(elements[index], 2)
            document.append(
                root, child, Span[mut=False, UInt8, origin_of(self)]()
            )
        return document^.finish(root)

    def read_object(
        self, var value: JsonValue, policy: ParsePolicy
    ) raises SchemaIssue -> PreparedObjectValue[JsonValue]:
        _check(value, policy)
        if value.kind() != ValueKind.object:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.object,
                value_kind(value),
            )
        var result: PreparedObjectValue[JsonValue]
        var count = value.count()
        try:
            result = PreparedObjectValue[JsonValue].reserve(self.field_pool)
            if count > result.capacity():
                raise MemoryError(MemoryError.NoSlot, count, result.capacity())
        except error:
            raise SchemaIssue.backing(error)
        var cursor = value.view().first_child()
        var index = 0
        while cursor:
            var item = cursor.value()
            var name = item.member_name()
            var previous = result.entries()
            for position in range(len(previous)):
                if _equal(previous[position].name(), name):
                    raise SchemaIssue(SchemaIssueKind.duplicate_field, index)
            var document = admit_document(self.parser, policy)
            var root = document.make(ValueKind.string, 1, name)
            var encoded = document^.finish(root)
            var owned_name = encoded.as_string()
            var child = value._materialize(item)
            try:
                result.push(owned_name^, child^)
            except error:
                raise SchemaIssue.backing(error)
            cursor = item.next_sibling()
            index += 1
        return result^

    def write_object(
        self, var fields: PreparedObjectValue[JsonValue], policy: ParsePolicy
    ) raises SchemaIssue -> JsonValue:
        if len(fields) > policy.limits.collection:
            raise SchemaIssue(
                SchemaIssueKind.collection_limit,
                0,
                policy.limits.collection,
                len(fields),
            )
        var entries = fields.entries()
        for index in range(len(entries)):
            for previous in range(index):
                if _equal(entries[index].name(), entries[previous].name()):
                    raise SchemaIssue(SchemaIssueKind.duplicate_field, index)
        var document = admit_document(self.parser, policy)
        var root = document.make(
            ValueKind.object, 1, Span[mut=False, UInt8, origin_of(self)]()
        )
        for index in range(len(entries)):
            var child = document.copy_value(entries[index].value(), 2)
            document.append(root, child, entries[index].name())
        return document^.finish(root)


from .json import JsonParser
from .strings import SchemaString
from .records.owned_object import OwnedObjectValue
from ..memory.storage import PreparedMemory
from ..memory.buffer import PreparedValues
from ..core.capture import UnsafeAuditedCapture


trait OrdinaryRepresentation(Deinitable, Movable):
    comptime Encoded: Movable & Deinitable

    def try_clone(self) raises MemoryError -> Self:
        ...


trait OrdinarySequenceRepresentation(OrdinaryRepresentation):
    def read_sequence(
        self, var value: Self.Encoded, policy: ParsePolicy
    ) raises SchemaIssue -> PreparedValues[Self.Encoded]:
        ...

    def write_sequence(
        self, var items: PreparedValues[Self.Encoded], policy: ParsePolicy
    ) raises SchemaIssue -> Self.Encoded:
        ...


trait OrdinaryObjectRepresentation(OrdinaryRepresentation):
    def read_object(
        self, var value: Self.Encoded, policy: ParsePolicy
    ) raises SchemaIssue -> OwnedObjectValue[Self.Encoded]:
        ...

    def write_object(
        self, var fields: OwnedObjectValue[Self.Encoded], policy: ParsePolicy
    ) raises SchemaIssue -> Self.Encoded:
        ...


@fieldwise_init
struct OrdinaryJsonRepresentation(
    OrdinaryObjectRepresentation,
    OrdinarySequenceRepresentation,
    UnsafeAuditedCapture,
):
    comptime Encoded = JsonValue
    var memory: PreparedMemory
    var parser: JsonParser

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Only checked selected-memory and immutable parser service owners.
        pass

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.memory.try_clone(), self.parser.try_clone())

    def read_sequence(
        self, var value: JsonValue, policy: ParsePolicy
    ) raises SchemaIssue -> PreparedValues[JsonValue]:
        check_json_limits(value, policy)
        if value.kind() != ValueKind.array:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.array,
                value_kind(value),
            )
        var count = value.count()
        var result: PreparedValues[JsonValue]
        try:
            result = PreparedValues[JsonValue](self.memory, count)
        except error:
            raise SchemaIssue.backing(error)
        var cursor = value.view().first_child()
        while cursor:
            var item = cursor.value()
            var child = value._materialize(item)
            try:
                result.append(child^)
            except error:
                raise SchemaIssue.backing(error)
            cursor = item.next_sibling()
        return result^

    def write_sequence(
        self, var items: PreparedValues[JsonValue], policy: ParsePolicy
    ) raises SchemaIssue -> JsonValue:
        if len(items) > policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        var document = growing_document(self.parser._memory, policy)
        var root = document.make(
            ValueKind.array, 1, Span[mut=False, UInt8, ImmStaticOrigin]()
        )
        document.preflight_array(root, len(items))
        var values = items.as_span()
        for index in range(len(values)):
            var child = document.copy_value(values[index], 2)
            document.append(
                root, child, Span[mut=False, UInt8, ImmStaticOrigin]()
            )
        return document^.finish(root)

    def read_object(
        self, var value: JsonValue, policy: ParsePolicy
    ) raises SchemaIssue -> OwnedObjectValue[JsonValue]:
        check_json_limits(value, policy)
        if value.kind() != ValueKind.object:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.object,
                value_kind(value),
            )
        var count = value.count()
        var result: OwnedObjectValue[JsonValue]
        try:
            result = OwnedObjectValue[JsonValue].reserve(self.memory, count)
        except error:
            raise SchemaIssue.backing(error)
        var cursor = value.view().first_child()
        while cursor:
            var item = cursor.value()
            var name = SchemaString.from_utf8(item.member_name(), self.memory)
            var child = value._materialize(item)
            result.push(name^, child^)
            cursor = item.next_sibling()
        return result^

    def write_object(
        self, var fields: OwnedObjectValue[JsonValue], policy: ParsePolicy
    ) raises SchemaIssue -> JsonValue:
        if len(fields) > policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        var document = growing_document(self.parser._memory, policy)
        var root = document.make(
            ValueKind.object, 1, Span[mut=False, UInt8, ImmStaticOrigin]()
        )
        var entries = fields.entries()
        for index in range(len(entries)):
            var child = document.copy_value(entries[index].value, 2)
            document.append(root, child, entries[index].name.as_span())
        return document^.finish(root)
