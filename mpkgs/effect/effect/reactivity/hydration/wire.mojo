"""Strict four-field hydration routing over borrowed validated JSON documents."""
from .types import HydrationError
from ...core.outcome import Outcome
from ..registry.identity import AtomId
from ...persistence.version import RecordVersion
from ...persistence.types import StoreRevision, StoreError
from ...schema.json import JsonValue, PreparedJsonValue, ValueKind, _equal
from ...schema.context import (
    ParseLimits,
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from ...schema.issue import SchemaIssue
from ...schema.owned_writer import JsonWriter
from ...memory.buffer import PreparedValues
from ...memory.storage import PreparedMemory


def strict_wire_policy(limits: ParseLimits) -> ParsePolicy:
    return ParsePolicy(
        limits,
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )


def unsigned(token: StringSpan) -> Optional[UInt64]:
    var bytes = token.as_bytes()
    if len(bytes) == 0:
        return None
    var value = UInt64(0)
    for byte in bytes:
        if byte < 48 or byte > 57:
            return None
        var digit = UInt64(byte - 48)
        if value > (UInt64.max - digit) // 10:
            return None
        value = value * 10 + digit
    return value


def _field(
    root: JsonValue, name: StringSpan
) raises SchemaIssue -> Outcome[JsonValue, HydrationError]:
    if root.kind() != ValueKind.object:
        return Outcome[JsonValue, HydrationError].failure(
            HydrationError.invalid_record()
        )
    for index in range(root.count()):
        var child = root.child(index)
        if _equal(child.member_name(), name.as_bytes()):
            return Outcome[JsonValue, HydrationError].success(child^)
    return Outcome[JsonValue, HydrationError].failure(
        HydrationError.invalid_record()
    )


def field(root: JsonValue, name: StringSpan) raises HydrationError -> JsonValue:
    var result: Outcome[JsonValue, HydrationError]
    try:
        result = _field(root, name)
    except issue:
        raise HydrationError.schema(issue^)
    return result^.take()


def _validate_record[
    origin: ImmOrigin
](
    root: PreparedJsonValue[origin], atom: AtomId, version: RecordVersion
) raises SchemaIssue -> Outcome[StoreRevision, HydrationError]:
    if root.kind() != ValueKind.object or len(root) != 4:
        return Outcome[StoreRevision, HydrationError].failure(
            HydrationError.invalid_record()
        )
    var identity = root.get("atom")
    var registered = root.get("version")
    var revision = root.get("revision")
    var value = root.get("value")
    if not identity or not registered or not revision or not value:
        return Outcome[StoreRevision, HydrationError].failure(
            HydrationError.invalid_record()
        )
    if identity.value().kind() != ValueKind.array:
        return Outcome[StoreRevision, HydrationError].failure(
            HydrationError.invalid_record()
        )
    var expected = atom.as_bytes()
    if len(identity.value()) != len(expected):
        return Outcome[StoreRevision, HydrationError].failure(
            HydrationError.wrong_atom()
        )
    var next = identity.value().first_child()
    for index in range(len(expected)):
        if not next:
            return Outcome[StoreRevision, HydrationError].failure(
                HydrationError.wrong_atom()
            )
        var child = next.take()
        var token = child.number_token()
        if not token:
            return Outcome[StoreRevision, HydrationError].failure(
                HydrationError.wrong_atom()
            )
        var byte = unsigned(token.value())
        if not byte or byte.value() != UInt64(expected[index]):
            return Outcome[StoreRevision, HydrationError].failure(
                HydrationError.wrong_atom()
            )
        next = child.next_sibling()
    var selected_version = registered.value().as_str()
    if not selected_version:
        return Outcome[StoreRevision, HydrationError].failure(
            HydrationError.invalid_record()
        )
    if selected_version.value() != version.as_str():
        return Outcome[StoreRevision, HydrationError].failure(
            HydrationError.version_mismatch()
        )
    var token = revision.value().number_token()
    if not token:
        return Outcome[StoreRevision, HydrationError].failure(
            HydrationError.invalid_record()
        )
    var number = unsigned(token.value())
    if not number or number.value() == 0:
        return Outcome[StoreRevision, HydrationError].failure(
            HydrationError.invalid_record()
        )
    try:
        return Outcome[StoreRevision, HydrationError].success(
            StoreRevision(number.take())
        )
    except error:
        return Outcome[StoreRevision, HydrationError].failure(
            HydrationError.invalid_record()
        )


def validate_record[
    origin: ImmOrigin
](
    root: PreparedJsonValue[origin], atom: AtomId, version: RecordVersion
) raises HydrationError -> StoreRevision:
    var result: Outcome[StoreRevision, HydrationError]
    try:
        result = _validate_record(root, atom, version)
    except issue:
        raise HydrationError.schema(issue^)
    return result^.take()


def begin_record(
    mut writer: JsonWriter, atom: AtomId, revision: StoreRevision
) raises SchemaIssue:
    writer.begin_object()
    writer.property("atom")
    writer.begin_array()
    for byte in atom.as_bytes():
        writer.u64(UInt64(byte))
    writer.end_array()
    writer.property("revision")
    writer.u64(revision.value())
    writer.property("value")


def end_record(
    mut writer: JsonWriter, version: RecordVersion
) raises SchemaIssue:
    writer.property("version")
    writer.string(version.as_str())
    writer.end_object()


def _routing_key[
    origin: ImmOrigin
](
    root: PreparedJsonValue[origin], memory: PreparedMemory
) raises SchemaIssue -> Outcome[PreparedValues[UInt8], HydrationError]:
    if root.kind() != ValueKind.object:
        return Outcome[PreparedValues[UInt8], HydrationError].failure(
            HydrationError.invalid_record()
        )
    var atom = root.get("atom")
    if not atom or atom.value().kind() != ValueKind.array:
        return Outcome[PreparedValues[UInt8], HydrationError].failure(
            HydrationError.invalid_record()
        )
    var values: PreparedValues[UInt8]
    try:
        values = PreparedValues[UInt8](memory, len(atom.value()))
    except error:
        return Outcome[PreparedValues[UInt8], HydrationError].failure(
            HydrationError.memory(error)
        )
    var next = atom.value().first_child()
    while next:
        var child = next.take()
        var token = child.number_token()
        if not token:
            return Outcome[PreparedValues[UInt8], HydrationError].failure(
                HydrationError.invalid_record()
            )
        var number = unsigned(token.value())
        if not number or number.value() > 255:
            return Outcome[PreparedValues[UInt8], HydrationError].failure(
                HydrationError.invalid_record()
            )
        try:
            values.append(UInt8(number.take()))
        except error:
            return Outcome[PreparedValues[UInt8], HydrationError].failure(
                HydrationError.memory(error)
            )
        next = child.next_sibling()
    return Outcome[PreparedValues[UInt8], HydrationError].success(values^)


def routing_key[
    origin: ImmOrigin
](
    root: PreparedJsonValue[origin], memory: PreparedMemory
) raises HydrationError -> PreparedValues[UInt8]:
    var result: Outcome[PreparedValues[UInt8], HydrationError]
    try:
        result = _routing_key(root, memory)
    except issue:
        raise HydrationError.schema(issue^)
    return result^.take()
