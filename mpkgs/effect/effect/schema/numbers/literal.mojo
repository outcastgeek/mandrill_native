"""Borrowed recursive numeric and lexical JSON equality."""
from ..json import JsonValue, PreparedJsonValue, ValueKind, _equal
from ..issue import SchemaIssue, SchemaIssueKind
from .managed import ManagedNumber


def json_equal(left: JsonValue, right: JsonValue) raises SchemaIssue -> Bool:
    return _json_equal(left.view(), right.view(), True)


def literal_equal(left: JsonValue, right: JsonValue) raises SchemaIssue -> Bool:
    return _json_equal(left.view(), right.view(), False)


def numeric_structural_equal(
    left: PreparedJsonValue[_], right: PreparedJsonValue[_]
) raises SchemaIssue -> Bool:
    return _json_equal(left, right, True)


def _json_equal(
    left: PreparedJsonValue[_], right: PreparedJsonValue[_], numeric: Bool
) raises SchemaIssue -> Bool:
    var kind = left.kind()
    if kind != right.kind():
        return False
    if kind == ValueKind.null:
        return True
    if kind == ValueKind.boolean:
        return left.as_bool() == right.as_bool()
    if kind == ValueKind.string:
        var a = left.as_str()
        var b = right.as_str()
        if not a or not b:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return a.value() == b.value()
    if kind == ValueKind.number:
        var a_token = left.number_token()
        var b_token = right.number_token()
        if not a_token or not b_token:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var a = ManagedNumber.parse(a_token.value().as_bytes())
        var b = ManagedNumber.parse(b_token.value().as_bytes())
        if not a or not b:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if numeric:
            try:
                return a.value().compare(b.value()) == 0
            except error:
                raise SchemaIssue.backing(error)
        var a_length: Int
        var b_length: Int
        try:
            a_length = a.value().normalized_length()
            b_length = b.value().normalized_length()
        except error:
            raise SchemaIssue.backing(error)
        if a_length != b_length:
            return False
        for index in range(a_length):
            if a.value().normalized_byte(index) != b.value().normalized_byte(
                index
            ):
                return False
        return True
    if len(left) != len(right):
        return False
    var a = left.first_child()
    var next_b = right.first_child()
    while a:
        var current = a.value()
        if kind == ValueKind.array:
            if not next_b:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            if not _json_equal(current, next_b.value(), numeric):
                return False
            next_b = next_b.value().next_sibling()
        elif kind == ValueKind.object:
            var name = current.property_name()
            if not name:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var b = right.get(name.value())
            if not b or not _json_equal(current, b.value(), numeric):
                return False
        else:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        a = current.next_sibling()
    return True
