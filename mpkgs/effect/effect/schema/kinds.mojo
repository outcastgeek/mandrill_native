"""Diagnostic kinds distinguish strict bounded integers from other JSON numbers."""
from .json import JsonValue, PreparedJsonValue, ValueKind
from .numbers.managed import ManagedNumber
from .issue import SchemaIssue, SchemaIssueKind


def prepared_view_kind(value: PreparedJsonValue[_]) raises SchemaIssue -> Int:
    var kind = value.kind()
    if kind != ValueKind.number:
        return kind
    var token = value.number_token()
    if not token:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var number = ManagedNumber.parse(token.value().as_bytes())
    if not number:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    if number.value().as_i64() or number.value().as_u64():
        return ValueKind.integer
    return ValueKind.number


def value_kind(value: JsonValue) raises SchemaIssue -> Int:
    return prepared_view_kind(value.view())
