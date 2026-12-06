"""Direct object assembly over the admitted parser document and counting writer."""
from ..context import ParsePolicy
from ..json import JsonValue, PreparedJsonParserPool, ValueKind
from ..document import PreparedJsonDocument, admit_document
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource
from std.collections.string import StringSpan


trait PreparedObjectEncoder(Deinitable, Movable):
    """A one-shot child callback may transfer its captured immutable value."""

    def encode(deinit self) raises SchemaIssue -> JsonValue:
        ...


def _logical(var issue: SchemaIssue) -> SchemaIssue:
    if issue.kind == SchemaIssueKind.depth_limit:
        return SchemaIssue.limit(SchemaResource.Depth)
    if issue.kind == SchemaIssueKind.node_limit:
        return SchemaIssue.limit(SchemaResource.Steps)
    if issue.kind == SchemaIssueKind.collection_limit:
        return SchemaIssue.limit(SchemaResource.Width)
    return issue^


@fieldwise_init
struct PreparedObjectAssembly(Movable):
    var _document: PreparedJsonDocument
    var _root: Int

    @staticmethod
    def admit(
        pool: PreparedJsonParserPool, policy: ParsePolicy
    ) raises SchemaIssue -> Self:
        var document = admit_document(pool, policy)
        # The retained counting writer checks final encoded bytes at finish,
        # as in the canonical object assembly. Insertion checks node/depth/width
        # and actual text backing before dispatch, without an early byte check.
        document._policy.limits.bytes = Int.max
        try:
            var root = document.make(ValueKind.object, 1, "".as_bytes())
            return Self(document^, root)
        except issue:
            raise _logical(issue^)

    def preflight(mut self, name: StringSpan) raises SchemaIssue:
        try:
            self._document.preflight_object(
                self._root, name.as_bytes(), 1, False
            )
        except issue:
            raise _logical(issue^)

    def insert[
        F: def() raises SchemaIssue -> JsonValue
    ](mut self, name: StringSpan, var encode: F) raises SchemaIssue:
        self.preflight(name)
        # Names consume their actual destination text before the callback.
        # A failed callback retains the same partial assembly custody.
        var reserved = self._document.reserve_member_name(name.as_bytes())
        self._insert_value(name, encode(), reserved)

    def insert[
        F: PreparedObjectEncoder
    ](mut self, name: StringSpan, var encode: F) raises SchemaIssue:
        self.preflight(name)
        var reserved = self._document.reserve_member_name(name.as_bytes())
        self._insert_value(name, encode^.encode(), reserved)

    def _insert_value(
        mut self,
        name: StringSpan,
        var value: JsonValue,
        reserved: Tuple[Int, Int],
    ) raises SchemaIssue:
        try:
            var child = self._document.copy_value(value, 2)
            self._document.append(
                self._root, child, name.as_bytes(), Optional(reserved)
            )
        except issue:
            raise _logical(issue^)

    def finish(deinit self) raises SchemaIssue -> JsonValue:
        var root = self._root
        return self._document^.finish(root)
