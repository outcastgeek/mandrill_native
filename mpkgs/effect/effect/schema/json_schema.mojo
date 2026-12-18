"""Bounded encoded-side JSON Schema documents over prepared AST ownership."""
from .ast import (
    SchemaAst,
    ShapeKind,
    PrimitiveShape,
    StringLengthUnit,
    _equal,
    _compare,
)
from .json import JsonValue, PreparedJsonParserPool, ValueKind, _Document
from .writer import PreparedJsonWriterPool, write_string
from .context import ParseContext
from .issue import SchemaIssue, SchemaIssueKind
from ..encoding.bytes import PreparedBytes
from .ast_text import SchemaText
from ..memory.buffer import PreparedValues
from ..memory.storage import PreparedMemory, MemoryError
from std.collections.string import StringSpan


struct RepresentationLimits(ImplicitlyCopyable):
    var depth: Int
    var nodes: Int
    var definitions: Int

    def __init__(
        out self, depth: Int, nodes: Int, definitions: Int
    ) raises SchemaIssue:
        if depth <= 0 or nodes <= 0 or definitions <= 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self.depth = depth
        self.nodes = nodes
        self.definitions = definitions


struct RepresentationPrecision:
    comptime Exact = 0
    comptime Approximate = 1


@fieldwise_init
struct RepresentationError(Movable, Writable):
    var kind: Int
    var name: Optional[SchemaText]
    var memory: Optional[MemoryError]
    var issue: Optional[SchemaIssue]

    comptime DepthLimit = 1
    comptime NodeLimit = 2
    comptime DefinitionLimit = 3
    comptime UnresolvedReference = 4
    comptime ConflictingReference = 5
    comptime InvalidRange = 6
    comptime InvalidDefinition = 7
    comptime Memory = 8
    comptime Schema = 9

    def write_to[W: Writer](self, mut writer: W):
        writer.write("RepresentationError(", self.kind, ")")


@fieldwise_init
struct JsonSchemaDocument(Movable):
    var _value: JsonValue
    var _precision: Int

    def value(ref self) -> ref[self] JsonValue:
        return self._value

    def into_value(deinit self) -> JsonValue:
        return self._value^

    def precision(self) -> Int:
        return self._precision


@fieldwise_init
struct _Definition(Movable):
    var name: SchemaText
    var schema: SchemaAst
    var depth: Int
    var document: Optional[PreparedBytes]


@fieldwise_init
struct _Frame(Movable):
    var schema: SchemaAst
    var entered: Bool
    var next: Int
    var pure_default: Optional[JsonValue]
    var start: Int


def _raw(mut output: PreparedBytes, text: StringSpan) raises SchemaIssue:
    try:
        output.extend(text.as_bytes())
    except error:
        raise SchemaIssue.backing(error)


def _number[
    T: Writable
](mut output: PreparedBytes, value: T) raises SchemaIssue:
    value.write_to(output)
    try:
        output.check_write()
    except error:
        raise SchemaIssue.backing(error)


def _string(
    mut output: PreparedBytes, text: Span[mut=False, UInt8, _]
) raises SchemaIssue:
    write_string(text, output, Int.max, 0)


def _member(mut output: PreparedBytes, name: StringSpan) raises SchemaIssue:
    if output.as_span()[len(output) - 1] != UInt8(123):
        _raw(output, ",")
    _string(output, name.as_bytes())
    _raw(output, ":")


def _overrides(
    schema: SchemaAst, name: Span[mut=False, UInt8, _], has_default: Bool
) -> Bool:
    ref node = schema._unsafe_shape.value()
    if has_default and _equal(name, "default".as_bytes()):
        return True
    if (
        node.kind == ShapeKind.integer_range
        or node.kind == ShapeKind.unsigned_range
    ) and (
        _equal(name, "minimum".as_bytes()) or _equal(name, "maximum".as_bytes())
    ):
        return True
    if (
        node.kind == ShapeKind.string_length
        and node.length_unit == StringLengthUnit.unicode_scalars
        and (
            _equal(name, "minLength".as_bytes())
            or _equal(name, "maxLength".as_bytes())
        )
    ):
        return True
    if node.kind == ShapeKind.string_pattern and _equal(
        name, "pattern".as_bytes()
    ):
        var supported = True
        for byte in node.name.value().as_span():
            if byte < UInt8(32) or byte > UInt8(126):
                supported = False
        if supported:
            return True
    if case .some(ref annotations) = schema._annotations:
        var items = annotations.value().as_span()
        for index in range(len(items)):
            var key = items[index].name.as_span()
            if (
                _equal(key, "title".as_bytes())
                or _equal(key, "description".as_bytes())
            ) and _equal(key, name):
                return True
    return False


def _merge_child(
    schema: SchemaAst,
    has_default: Bool,
    start: Int,
    mut output: PreparedBytes,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    context: ParseContext,
) raises SchemaIssue:
    # Parse the admitted child bytes before changing the destination. The child
    # document owns copied representation storage, so truncation cannot invalidate
    # the borrowed source views used below. This is Rust's object-key replacement,
    # rather than intersecting a nested constraint with an allOf wrapper.
    var current: ParseContext
    try:
        current = context.fresh()
    except error:
        raise SchemaIssue.backing(error)
    var child = parser.parse(output.as_span()[start + 1 :], current)
    try:
        output.truncate(start + 1)
    except error:
        raise SchemaIssue.backing(error)
    var cursor = child.view().first_child()
    while cursor:
        var item = cursor.value()
        var name = item.member_name()
        if _overrides(schema, name, has_default):
            cursor = item.next_sibling()
            continue
        if output.as_span()[len(output) - 1] != UInt8(123):
            _raw(output, ",")
        _string(output, name)
        _raw(output, ":")
        try:
            current = context.fresh()
        except error:
            raise SchemaIssue.backing(error)
        var value = child._materialize(item)
        writers.write_into(value, output, current)
        cursor = item.next_sibling()


def _reference(
    schema: SchemaAst,
    mut definitions: PreparedValues[_Definition],
    limits: RepresentationLimits,
    depth: Int,
    mut output: PreparedBytes,
    mut failure_name: Optional[SchemaText],
    mut visited: Int,
    mut precision: Int,
    scratch: PreparedMemory,
    writers: PreparedJsonWriterPool,
    parser: PreparedJsonParserPool,
    context: ParseContext,
) raises SchemaIssue:
    var reference = schema.reference()
    var resolved: Optional[SchemaAst]
    try:
        resolved = reference.resolve()
    except error:
        raise SchemaIssue.backing(error)
    if not resolved:
        try:
            failure_name = reference._name.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        raise SchemaIssue(-RepresentationError.UnresolvedReference)
    var found = False
    var entries = definitions.as_span()
    for index in range(len(entries)):
        if _equal(entries[index].name.as_span(), reference.name()):
            if entries[index].schema.identity() != resolved.value().identity():
                try:
                    failure_name = reference._name.try_clone()
                except error:
                    raise SchemaIssue.backing(error)
                raise SchemaIssue(-RepresentationError.ConflictingReference)
            found = True
            break
    if not found:
        if len(definitions) == limits.definitions:
            raise SchemaIssue(
                -RepresentationError.DefinitionLimit,
                0,
                limits.definitions,
                len(definitions) + 1,
            )
        try:
            definitions.append(
                _Definition(
                    reference._name.try_clone(),
                    resolved.value().try_clone(),
                    depth + 1,
                    None,
                )
            )
        except error:
            raise SchemaIssue.backing(error)
        # Register the identity before descending, so a recursive back-edge
        # terminates. Match Rust's depth-first visitation and refusal order:
        # a new reference target is visited before the reference's next sibling.
        var definition_index = len(definitions) - 1
        var definition = writers.checkout()
        _write_shape(
            resolved.value(),
            depth + 1,
            limits,
            visited,
            precision,
            definitions,
            scratch,
            writers,
            parser,
            context,
            definition,
            failure_name,
        )
        definitions._unsafe_at(definition_index).document = definition^
    _raw(output, '"$ref":"#/$defs/')
    # JSON Pointer escaping precedes JSON string escaping. UTF-8 remains intact.
    for byte in reference.name():
        if byte == UInt8(126):
            _raw(output, "~0")
        elif byte == UInt8(47):
            _raw(output, "~1")
        elif byte == UInt8(34) or byte == UInt8(92):
            try:
                output.append(UInt8(92))
                output.append(byte)
            except error:
                raise SchemaIssue.backing(error)
        elif byte < UInt8(32):
            _raw(output, "\\u00")
            var hex = "0123456789abcdef".as_bytes()
            try:
                output.append(hex[Int(byte) >> 4])
                output.append(hex[Int(byte) & 15])
            except error:
                raise SchemaIssue.backing(error)
        else:
            try:
                output.append(byte)
            except error:
                raise SchemaIssue.backing(error)
    _raw(output, '"')


def _write_shape(
    root: SchemaAst,
    root_depth: Int,
    limits: RepresentationLimits,
    mut visited: Int,
    mut precision: Int,
    mut definitions: PreparedValues[_Definition],
    scratch: PreparedMemory,
    writers: PreparedJsonWriterPool,
    parser: PreparedJsonParserPool,
    context: ParseContext,
    mut output: PreparedBytes,
    mut failure_name: Optional[SchemaText],
) raises SchemaIssue:
    var stack: PreparedValues[_Frame]
    try:
        stack = PreparedValues[_Frame](scratch, limits.depth)
        stack.append(_Frame(root.try_clone(), False, 0, None, 0))
    except error:
        raise SchemaIssue.backing(error)
    while len(stack):
        var popped = stack.pop()
        var frame = popped.take()
        ref node = frame.schema._unsafe_shape.value()
        var kind = node.kind
        if not frame.entered:
            if len(stack) + root_depth > limits.depth:
                raise SchemaIssue(
                    SchemaIssueKind.depth_limit,
                    0,
                    limits.depth,
                    len(stack) + root_depth,
                )
            if visited >= limits.nodes:
                raise SchemaIssue(
                    SchemaIssueKind.node_limit, 0, limits.nodes, visited + 1
                )
            visited += 1
            if (
                (
                    kind == ShapeKind.integer_range
                    and node.minimum_i64 > node.maximum_i64
                )
                or (
                    kind == ShapeKind.unsigned_range
                    and node.minimum_u64 > node.maximum_u64
                )
                or (
                    kind == ShapeKind.string_length
                    and node.minimum_length > node.maximum_length
                )
            ):
                raise SchemaIssue(-RepresentationError.InvalidRange)
            frame.start = len(output)
            _raw(output, "{")
            match kind:
                case .opaque:
                    precision = RepresentationPrecision.Approximate
                case .primitive:
                    match node.primitive:
                        case .any:
                            pass
                        case .null:
                            _raw(output, '"type":"null"')
                        case .boolean:
                            _raw(output, '"type":"boolean"')
                        case .string:
                            _raw(output, '"type":"string"')
                        case .integer:
                            _raw(output, '"type":"integer"')
                            # JSON Schema includes 1.0, while serde integer accessors
                            # used by the codec reject fractional-token spelling.
                            precision = RepresentationPrecision.Approximate
                        case .number:
                            _raw(output, '"type":"number"')
                        case .binary:
                            precision = RepresentationPrecision.Approximate
                case .literal:
                    _raw(output, '"const":')
                    var current: ParseContext
                    try:
                        current = context.fresh()
                    except error:
                        raise SchemaIssue.backing(error)
                    writers.write_into(node.literal.value(), output, current)
                case .reference:
                    _reference(
                        frame.schema,
                        definitions,
                        limits,
                        len(stack) + root_depth,
                        output,
                        failure_name,
                        visited,
                        precision,
                        scratch,
                        writers,
                        parser,
                        context,
                    )
                case .sequence:
                    _raw(output, '"type":"array","items":')
                case .tuple:
                    _raw(output, '"type":"array","prefixItems":[')
                case .object:
                    _raw(output, '"type":"object","properties":{')
                case .sum:
                    if frame.schema.child_count() == 0:
                        raise SchemaIssue(SchemaIssueKind.invalid_definition)
                    _raw(output, '"anyOf":[')
                case .checked | .encoded_view:
                    precision = RepresentationPrecision.Approximate
                case .integer_range | .unsigned_range:
                    pass
                case .string_length | .string_pattern:
                    pass
            frame.entered = True
        var count = frame.schema.child_count()
        if frame.next < count:
            if len(stack) + root_depth >= limits.depth:
                raise SchemaIssue(
                    SchemaIssueKind.depth_limit,
                    0,
                    limits.depth,
                    len(stack) + root_depth + 1,
                )
            if frame.next and (
                kind == ShapeKind.tuple
                or kind == ShapeKind.sum
                or kind == ShapeKind.object
            ):
                _raw(output, ",")
            # next is strictly inside the immutable initialized child prefix.
            ref property = node.children.value()._unsafe_at(frame.next)
            if kind == ShapeKind.object:
                _string(output, property.name())
                _raw(output, ":")
            var child: SchemaAst
            var default: Optional[JsonValue] = None
            try:
                child = property.schema().try_clone()
                if case .some(ref value) = property._default:
                    default = value.try_clone()
                frame.next += 1
                stack.append(frame^)
                stack.append(_Frame(child^, False, 0, default^, 0))
            except error:
                raise SchemaIssue.backing(error)
            continue
        if kind.is_wrapper():
            _merge_child(
                frame.schema,
                Bool(frame.pure_default),
                frame.start,
                output,
                parser,
                writers,
                context,
            )
        if kind == ShapeKind.tuple or kind == ShapeKind.sum:
            _raw(output, "]")
        if kind == ShapeKind.sequence and node.maximum:
            _raw(output, ',"maxItems":')
            _number(output, node.maximum.value())
        elif kind == ShapeKind.tuple:
            _raw(output, ',"minItems":')
            _number(output, count)
            _raw(output, ',"maxItems":')
            _number(output, count)
        elif kind == ShapeKind.object:
            _raw(output, '},"required":[')
            var required = 0
            for index in range(count):
                ref property = node.children.value()._unsafe_at(index)
                if property.required():
                    if required:
                        _raw(output, ",")
                    _string(output, property.name())
                    required += 1
            _raw(output, "]")
            if node.unknown_fields.rejects:
                _raw(output, ',"additionalProperties":false')
        elif kind == ShapeKind.integer_range:
            _member(output, "minimum")
            _number(output, node.minimum_i64)
            _member(output, "maximum")
            _number(output, node.maximum_i64)
        elif kind == ShapeKind.unsigned_range:
            _member(output, "minimum")
            _number(output, node.minimum_u64)
            _member(output, "maximum")
            _number(output, node.maximum_u64)
        elif kind == ShapeKind.string_length:
            if node.length_unit == StringLengthUnit.unicode_scalars:
                _member(output, "minLength")
                _number(output, node.minimum_length)
                _member(output, "maxLength")
                _number(output, node.maximum_length)
            else:
                precision = RepresentationPrecision.Approximate
        elif kind == ShapeKind.string_pattern:
            var literal = node.name.value().as_span()
            var supported = True
            for byte in literal:
                if byte < UInt8(32) or byte > UInt8(126):
                    supported = False
                    break
            if not supported:
                precision = RepresentationPrecision.Approximate
            else:
                var expression = writers.checkout()
                try:
                    if node.pattern_kind == 0 or node.pattern_kind == 3:
                        expression.append(UInt8(94))
                    for byte in literal:
                        var escape = False
                        for special in "\\^$.*+?()[]{}|/".as_bytes():
                            if byte == special:
                                escape = True
                                break
                        if escape:
                            expression.append(UInt8(92))
                        expression.append(byte)
                    if node.pattern_kind == 2 or node.pattern_kind == 3:
                        expression.append(UInt8(36))
                        # ECMA '$' can also match before the final newline.
                        precision = RepresentationPrecision.Approximate
                except error:
                    raise SchemaIssue.backing(error)
                _member(output, "pattern")
                _string(output, expression.as_span())
        if frame.pure_default:
            if output.as_span()[len(output) - 1] != UInt8(123):
                _raw(output, ",")
            _raw(output, '"default":')
            var current: ParseContext
            try:
                current = context.fresh()
            except error:
                raise SchemaIssue.backing(error)
            writers.write_into(frame.pure_default.value(), output, current)
        for index in range(frame.schema.annotation_count()):
            var annotation: type_of(frame.schema.annotation_at(index))
            try:
                annotation = frame.schema.annotation_at(index)
            except error:
                raise SchemaIssue.backing(error)
            var title = "title".as_bytes()
            var description = "description".as_bytes()
            if _equal(annotation.name.as_span(), title) or _equal(
                annotation.name.as_span(), description
            ):
                if len(output) and output.as_span()[len(output) - 1] != UInt8(
                    123
                ):
                    _raw(output, ",")
                _string(output, annotation.name.as_span())
                _raw(output, ":")
                _string(output, annotation.value.as_span())
        _raw(output, "}")


def _document(
    schema: SchemaAst,
    limits: RepresentationLimits,
    scratch: PreparedMemory,
    definitions_memory: PreparedMemory,
    writers: PreparedJsonWriterPool,
    parser: PreparedJsonParserPool,
    context: ParseContext,
    mut failure_name: Optional[SchemaText],
) raises SchemaIssue -> JsonSchemaDocument:
    var definitions: PreparedValues[_Definition]
    try:
        definitions = PreparedValues[_Definition](
            definitions_memory, limits.definitions
        )
    except error:
        raise SchemaIssue.backing(error)
    var output = writers.checkout()
    var visited = 0
    var precision = RepresentationPrecision.Exact
    _write_shape(
        schema,
        1,
        limits,
        visited,
        precision,
        definitions,
        scratch,
        writers,
        parser,
        context,
        output,
        failure_name,
    )
    try:
        output.truncate(len(output) - 1)
    except error:
        raise SchemaIssue.backing(error)
    if len(output) > 1:
        _raw(output, ",")
    _raw(output, '"$schema":"https://json-schema.org/draft/2020-12/schema"')
    if len(definitions):
        _raw(output, ',"$defs":{')
        var index = 0
        var previous = -1
        # Targets were traversed at their first reference. Emitting the retained
        # completed documents must not charge those nodes a second time.
        while index < len(definitions):
            var selected = -1
            for candidate in range(len(definitions)):
                var name = definitions._unsafe_at(candidate).name.as_span()
                if (
                    previous >= 0
                    and _compare(
                        name, definitions._unsafe_at(previous).name.as_span()
                    )
                    <= 0
                ):
                    continue
                if (
                    selected < 0
                    or _compare(
                        name, definitions._unsafe_at(selected).name.as_span()
                    )
                    < 0
                ):
                    selected = candidate
            if index:
                _raw(output, ",")
            _string(output, definitions._unsafe_at(selected).name.as_span())
            _raw(output, ":")
            try:
                output.extend(
                    definitions._unsafe_at(selected).document.value().as_span()
                )
            except error:
                raise SchemaIssue.backing(error)
            previous = selected
            index += 1
        _raw(output, "}")
    _raw(output, "}")
    var current: ParseContext
    try:
        current = context.fresh()
    except error:
        raise SchemaIssue.backing(error)
    var value = parser.parse(output.as_span(), current)
    _sort_export_objects(value)
    return JsonSchemaDocument(value^, precision)


def _sort_export_objects(value: JsonValue) raises SchemaIssue:
    """Publish Rust's ordered JSON objects without allocating another tree."""
    if not value._unsafe_owner.is_unique():
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    # SAFETY: this is a freshly parsed, unpublished, uniquely owned document.
    # Only scalar node links change; UTF-8 and exact typed backing stay retained.
    var document = Pointer[_Document, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=value._unsafe_owner.value().value()))
    )
    for index in range(document[].used):
        var object = document[].read(index)
        if object.kind != ValueKind.object:
            continue
        var current = object.first
        var first = -1
        while current >= 0:
            var node = document[].read(current)
            var following = node.next
            var previous = -1
            var target = first
            while target >= 0:
                var existing = document[].read(target)
                if (
                    _compare(
                        document[].text_span(node.key_start, node.key_length),
                        document[].text_span(
                            existing.key_start, existing.key_length
                        ),
                    )
                    < 0
                ):
                    break
                previous = target
                target = existing.next
            node.next = target
            document[]._unsafe_node(current).unsafe_write(node)
            if previous < 0:
                first = current
            else:
                var before = document[].read(previous)
                before.next = current
                document[]._unsafe_node(previous).unsafe_write(before)
            current = following
        object.first = first
        var ordinal = 0
        current = first
        while current >= 0:
            var node = document[].read(current)
            node.ordinal = ordinal
            ordinal += 1
            object.last = current
            document[]._unsafe_node(current).unsafe_write(node)
            current = node.next
        document[]._unsafe_node(index).unsafe_write(object)


def json_schema(
    schema: SchemaAst,
    limits: RepresentationLimits,
    scratch: PreparedMemory,
    definitions_memory: PreparedMemory,
    writers: PreparedJsonWriterPool,
    parser: PreparedJsonParserPool,
    context: ParseContext,
) raises RepresentationError -> JsonSchemaDocument:
    var name: Optional[SchemaText] = None
    try:
        return _document(
            schema,
            limits,
            scratch,
            definitions_memory,
            writers,
            parser,
            context,
            name,
        )
    except issue:
        if issue.kind < 0:
            raise RepresentationError(-issue.kind, name^, None, None)
        if issue.kind == SchemaIssueKind.depth_limit:
            raise RepresentationError(
                RepresentationError.DepthLimit, None, None, issue^
            )
        if issue.kind == SchemaIssueKind.node_limit:
            raise RepresentationError(
                RepresentationError.NodeLimit, None, None, issue^
            )
        if issue.kind == SchemaIssueKind.invalid_definition:
            raise RepresentationError(
                RepresentationError.InvalidDefinition, None, None, issue^
            )
        if issue.kind == SchemaIssueKind.memory_refused and issue.memory:
            raise RepresentationError(
                RepresentationError.Memory, None, issue.memory.take(), None
            )
        raise RepresentationError(
            RepresentationError.Schema, None, None, issue^
        )


def export_json_schema(
    schema: SchemaAst,
    limits: RepresentationLimits,
    scratch: PreparedMemory,
    definitions_memory: PreparedMemory,
    writers: PreparedJsonWriterPool,
    parser: PreparedJsonParserPool,
    context: ParseContext,
) raises RepresentationError -> JsonSchemaDocument:
    """Canonical Rust-facing name with explicit Mojo R-backed authorities."""
    return json_schema(
        schema, limits, scratch, definitions_memory, writers, parser, context
    )
