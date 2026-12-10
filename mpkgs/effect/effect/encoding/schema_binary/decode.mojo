"""Iterative binary decoding directly into an admitted managed document."""
from .types import BinaryError, BinaryLimits
from .budget import Budget, BinaryResource
from .cursor import Cursor
from .traversal import Traversal, _Control
from .numeric import (
    NumberText,
    format_number,
    normalized_equal,
    signed_integer,
    unsigned_integer,
)
from .diagnostics import Diagnostics
from .encode import (
    schema_child,
    shape_retained,
    retained,
    kind,
    count,
    field,
    text,
    member,
    missing,
    _first_child_index,
    _next_node,
)
from ...schema.ast import (
    SchemaAst,
    ShapeKind,
    PrimitiveShape,
    StringLengthUnit,
    _equal,
)
from ...schema.json import JsonValue, ValueKind, _Node
from ...schema.document import PreparedJsonDocument
from ...schema.issue import SchemaIssue, SchemaIssueKind
from ...memory.storage import PreparedMemory
from ..owned import EncodingBytes
from std.memory import bitcast
from std.math import isfinite


def _view(
    document: PreparedJsonDocument, index: Int
) raises BinaryError -> _Node:
    try:
        return document._document.value().read(index)
    except issue:
        raise BinaryError.backing_issue(issue^)


def _text(
    document: PreparedJsonDocument, index: Int
) raises BinaryError -> Span[mut=False, UInt8, origin_of(document)]:
    var node = _view(document, index)
    var bytes: type_of(
        document._document.value().text_span(node.start, node.length)
    )
    try:
        bytes = document._document.value().text_span(node.start, node.length)
    except issue:
        raise BinaryError.backing_issue(issue^)
    # SAFETY: the assembler retains these immutable initialized text bytes.
    return Span(
        unsafe_ptr=Pointer[UInt8, origin_of(document)](
            unsafe_from_address=Int(bytes.unsafe_ptr())
        ),
        length=len(bytes),
    )


def _make(
    mut document: PreparedJsonDocument,
    kind: Int,
    depth: Int,
    text: Span[mut=False, UInt8, _],
    boolean: Bool = False,
) raises BinaryError -> Int:
    try:
        return document.make(kind, depth, text, boolean)
    except issue:
        raise BinaryError.backing_issue(issue^)


def _numeric[
    origin: ImmOrigin
](
    tag: UInt8,
    allow_float: Bool,
    depth: Int,
    mut cursor: Cursor[origin],
    mut document: PreparedJsonDocument,
) raises BinaryError -> Int:
    if tag > UInt8(2) or (tag == UInt8(2) and not allow_float):
        raise BinaryError(BinaryError.invalid_tag, actual=UInt64(tag))
    var bits = cursor.u64()
    var formatted = NumberText()
    if tag == UInt8(0):
        Int64(bitcast[.int64](SIMD[.uint64, 1](bits))).write_to(formatted)
    elif tag == UInt8(1):
        bits.write_to(formatted)
    else:
        var value = Float64(bitcast[.float64](SIMD[.uint64, 1](bits)))
        if not isfinite(value):
            raise BinaryError(BinaryError.invalid_number)
        formatted = format_number(value)
    if formatted.overflow:
        raise BinaryError(BinaryError.invalid_number)
    return _make(document, ValueKind.number, depth, formatted.as_slice())


def _check(
    schema: SchemaAst, document: PreparedJsonDocument, index: Int
) raises BinaryError:
    ref shape = schema._unsafe_shape.value()
    var value = _view(document, index)
    if (
        shape.kind == ShapeKind.integer_range
        or shape.kind == ShapeKind.unsigned_range
    ):
        if value.kind != ValueKind.number:
            raise BinaryError.schema(
                SchemaIssue(
                    SchemaIssueKind.type_mismatch,
                    0,
                    ValueKind.integer,
                    value.kind,
                )
            )
        var content = _text(document, index)
        if shape.kind == ShapeKind.integer_range:
            var integer = signed_integer(content)
            if not integer:
                raise BinaryError.schema(
                    SchemaIssue(
                        SchemaIssueKind.type_mismatch,
                        0,
                        ValueKind.integer,
                        value.kind,
                    )
                )
            if (
                integer.value() < shape.minimum_i64
                or integer.value() > shape.maximum_i64
            ):
                raise BinaryError.schema(
                    SchemaIssue(SchemaIssueKind.integer_range)
                )
        else:
            var integer = unsigned_integer(content)
            if not integer:
                raise BinaryError.schema(
                    SchemaIssue(
                        SchemaIssueKind.type_mismatch,
                        0,
                        ValueKind.integer,
                        value.kind,
                    )
                )
            if (
                integer.value() < shape.minimum_u64
                or integer.value() > shape.maximum_u64
            ):
                raise BinaryError.schema(
                    SchemaIssue(SchemaIssueKind.integer_range)
                )
    elif (
        shape.kind == ShapeKind.string_length
        or shape.kind == ShapeKind.string_pattern
    ):
        if value.kind != ValueKind.string:
            raise BinaryError.schema(
                SchemaIssue(
                    SchemaIssueKind.type_mismatch,
                    0,
                    ValueKind.string,
                    value.kind,
                )
            )
        var content = _text(document, index)
        if shape.kind == ShapeKind.string_length:
            if shape.length_unit == StringLengthUnit.graphemes:
                raise BinaryError(BinaryError.unsupported_grapheme_length)
            var length = len(content)
            if shape.length_unit == StringLengthUnit.unicode_scalars:
                length = 0
                for byte in content:
                    length += Int((byte & UInt8(192)) != UInt8(128))
            if length < shape.minimum_length or length > shape.maximum_length:
                raise BinaryError.schema(
                    SchemaIssue(SchemaIssueKind.out_of_range)
                )
        else:
            var pattern = shape.name.value().as_span()
            var matches = False
            if len(pattern) <= len(content):
                if shape.pattern_kind == 0:
                    matches = _equal(pattern, content[: len(pattern)])
                elif shape.pattern_kind == 2:
                    matches = _equal(
                        pattern, content[len(content) - len(pattern) :]
                    )
                elif shape.pattern_kind == 3:
                    matches = _equal(pattern, content)
                else:
                    for position in range(len(content) - len(pattern) + 1):
                        if _equal(
                            pattern, content[position : position + len(pattern)]
                        ):
                            matches = True
                            break
            if not matches:
                raise BinaryError.schema(SchemaIssue(SchemaIssueKind.pattern))


def _child_index(
    document: PreparedJsonDocument, parent: Int, index: Int
) raises BinaryError -> Int:
    var node = _view(document, parent)
    if index < 0 or index >= node.count:
        raise BinaryError.schema(
            SchemaIssue(SchemaIssueKind.invalid_definition)
        )
    var current = node.first
    for _ in range(index):
        current = _view(document, current).next
    return current


def _field_index(
    document: PreparedJsonDocument, parent: Int, name: Span[mut=False, UInt8, _]
) raises BinaryError -> Optional[Int]:
    var current = _view(document, parent).first
    while current >= 0:
        var value = _view(document, current)
        var key: type_of(
            document._document.value().text_span(
                value.key_start, value.key_length
            )
        )
        try:
            key = document._document.value().text_span(
                value.key_start, value.key_length
            )
        except issue:
            raise BinaryError.backing_issue(issue^)
        if _equal(key, name):
            return current
        current = value.next
    return None


def push_decode(
    mut stack: Traversal, var schema: SchemaAst, depth: Int, charge: Bool
) raises BinaryError:
    var frame = _Control(20, depth, charge)
    frame.schema = schema^
    stack.push(frame^)


def _step[
    origin: ImmOrigin
](
    var frame: _Control,
    mut cursor: Cursor[origin],
    mut stack: Traversal,
    mut budget: Budget,
    mut document: PreparedJsonDocument,
    mut current: Optional[Int],
    memory: PreparedMemory,
    diagnostics: Diagnostics,
) raises BinaryError:
    if frame.mode == 27:
        if not current:
            raise BinaryError.schema(
                SchemaIssue(SchemaIssueKind.invalid_definition)
            )
        var value = current.take()
        if frame.count == 0:
            try:
                document.append(
                    frame.parent,
                    value,
                    Span[mut=False, UInt8, ImmStaticOrigin](),
                )
            except issue:
                raise BinaryError.backing_issue(issue^)
        elif frame.count == 1:
            var name = cursor.input[frame.start : frame.start + frame.next]
            var duplicate: Bool
            try:
                duplicate = document.find(frame.parent, name)
            except issue:
                raise BinaryError.backing_issue(issue^)
            if duplicate:
                raise diagnostics.duplicate(name, memory)
            try:
                document.append(frame.parent, value, name)
            except issue:
                raise BinaryError.backing_issue(issue^)
        else:
            ref property = (
                frame.schema.value()
                ._unsafe_shape.value()
                .children.value()
                ._unsafe_at(frame.next)
            )
            try:
                document.append(frame.parent, value, property.name())
            except issue:
                raise BinaryError.backing_issue(issue^)
        return
    if frame.mode == 28:
        if not current:
            raise BinaryError.schema(
                SchemaIssue(SchemaIssueKind.invalid_definition)
            )
        _check(frame.schema.value(), document, current.value())
        return
    if frame.mode == 29:
        if not current:
            raise BinaryError.schema(
                SchemaIssue(SchemaIssueKind.invalid_definition)
            )
        var compare = _Control(30, 0, False)
        compare.node = current.value()
        compare.literal = retained(
            frame.schema.value()._unsafe_shape.value().literal.value()
        )
        stack.push(compare^)
        return
    if frame.mode == 30:
        var value = _view(document, frame.node)
        ref literal = frame.literal.value()
        var expected = kind(literal)
        var equal = value.kind == expected
        if equal and expected == ValueKind.boolean:
            var boolean: Bool
            try:
                boolean = literal.as_bool()
            except issue:
                raise BinaryError.backing_issue(issue^)
            equal = boolean == value.boolean
        elif equal and expected == ValueKind.string:
            equal = _equal(_text(document, frame.node), text(literal))
        elif equal and expected == ValueKind.number:
            equal = normalized_equal(_text(document, frame.node), text(literal))
        elif equal and (
            expected == ValueKind.array or expected == ValueKind.object
        ):
            frame.count = value.count
            equal = value.count == count(literal)
            if equal:
                frame.mode = 31 if expected == ValueKind.array else 32
                frame.start = _first_child_index(literal)
                frame.parent = value.first
                stack.push(frame^)
                return
        if not equal:
            raise BinaryError.schema(SchemaIssue(SchemaIssueKind.literal))
        return
    if frame.mode == 31 or frame.mode == 32:
        if frame.next == frame.count:
            return
        var lit_cursor = frame.start
        var literal = _next_node(frame.literal.value(), lit_cursor)
        frame.start = lit_cursor
        var index: Int
        if frame.mode == 31:
            index = frame.parent
            if index < 0:
                raise BinaryError.schema(
                    SchemaIssue(SchemaIssueKind.invalid_definition)
                )
            frame.parent = _view(document, index).next
        else:
            var found = _field_index(document, frame.node, member(literal))
            if not found:
                raise BinaryError.schema(SchemaIssue(SchemaIssueKind.literal))
            index = found.value()
        frame.next += 1
        var compare = _Control(30, 0, False)
        compare.node = index
        compare.literal = literal^
        stack.push(frame^)
        stack.push(compare^)
        return
    if frame.mode >= 22 and frame.mode <= 26:
        if frame.next == frame.count:
            current = frame.node
            return
        var index = frame.next
        frame.next += 1
        var append = _Control(27, frame.depth, False)
        append.parent = frame.node
        append.start = index
        var schema: Optional[SchemaAst] = None
        if frame.mode == 24:
            ref property = (
                frame.schema.value()
                ._unsafe_shape.value()
                .children.value()
                ._unsafe_at(index)
            )
            var present = cursor.byte()
            if present == UInt8(0):
                if property.required() and not property._default:
                    raise missing(property)
                stack.push(frame^)
                return
            if present != UInt8(1):
                raise BinaryError(
                    BinaryError.invalid_tag, actual=UInt64(present)
                )
            schema = shape_retained(property.schema())
            append.count = 2
            append.next = index
            append.schema = shape_retained(frame.schema.value())
        elif frame.mode == 26:
            var name = cursor.text()
            # The lexical input is retained by Cursor throughout traversal.
            # Store validated offsets, never an erased borrowed Span.
            append.count = 1
            append.start = cursor.offset - len(name)
            append.next = len(name)
        elif frame.mode == 22:
            schema = schema_child(frame.schema.value(), 0)
        elif frame.mode == 23:
            schema = schema_child(frame.schema.value(), index)
        var child_frame = _Control(21, frame.depth + 1, True)
        if schema:
            child_frame.mode = 20
            child_frame.schema = schema.take()
        stack.push(frame^)
        stack.push(append^)
        stack.push(child_frame^)
        return
    if frame.charge:
        budget.value(frame.depth)
    budget.step()
    var empty = Span[mut=False, UInt8, ImmStaticOrigin]()
    if frame.mode == 21:
        var tag = cursor.byte()
        if tag == UInt8(0):
            current = _make(document, ValueKind.null, frame.depth, empty)
        elif tag == UInt8(1) or tag == UInt8(2):
            current = _make(
                document, ValueKind.boolean, frame.depth, empty, tag == UInt8(2)
            )
        elif tag >= UInt8(3) and tag <= UInt8(5):
            current = _numeric(
                tag - UInt8(3), True, frame.depth, cursor, document
            )
        elif tag == UInt8(6):
            current = _make(
                document, ValueKind.string, frame.depth, cursor.text()
            )
        elif tag == UInt8(7) or tag == UInt8(8):
            frame.count = cursor.length()
            budget.collection(frame.count)
            frame.node = _make(
                document,
                ValueKind.array if tag == UInt8(7) else ValueKind.object,
                frame.depth,
                empty,
            )
            frame.mode = 25 if tag == UInt8(7) else 26
            stack.push(frame^)
        else:
            raise BinaryError(BinaryError.invalid_tag, actual=UInt64(tag))
        return
    ref schema = frame.schema.value()
    ref shape = schema._unsafe_shape.value()
    var sk = shape.kind
    if sk == ShapeKind.opaque:
        raise BinaryError(BinaryError.unsupported_opaque)
    if sk == ShapeKind.primitive:
        var primitive = shape.primitive
        if primitive == PrimitiveShape.any:
            frame.mode = 21
            frame.charge = False
            stack.push(frame^)
        elif primitive == PrimitiveShape.null:
            current = _make(document, ValueKind.null, frame.depth, empty)
        elif primitive == PrimitiveShape.boolean:
            var tag = cursor.byte()
            if tag > UInt8(1):
                raise BinaryError(BinaryError.invalid_tag, actual=UInt64(tag))
            current = _make(
                document, ValueKind.boolean, frame.depth, empty, tag == UInt8(1)
            )
        elif primitive == PrimitiveShape.string:
            current = _make(
                document, ValueKind.string, frame.depth, cursor.text()
            )
        elif (
            primitive == PrimitiveShape.integer
            or primitive == PrimitiveShape.number
        ):
            current = _numeric(
                cursor.byte(),
                primitive == PrimitiveShape.number,
                frame.depth,
                cursor,
                document,
            )
        elif primitive == PrimitiveShape.binary:
            var size = cursor.length()
            budget.collection(size)
            var bytes = cursor.raw(size)
            var array = _make(document, ValueKind.array, frame.depth, empty)
            for byte in bytes:
                var formatted = NumberText()
                byte.write_to(formatted)
                var node = _make(
                    document,
                    ValueKind.number,
                    frame.depth + 1,
                    formatted.as_slice(),
                )
                try:
                    document.append(array, node, empty)
                except issue:
                    raise BinaryError.backing_issue(issue^)
            current = array
        else:
            raise BinaryError.schema(
                SchemaIssue(SchemaIssueKind.invalid_definition)
            )
    elif sk == ShapeKind.literal:
        var check = _Control(29, frame.depth, False)
        check.schema = shape_retained(schema)
        frame.mode = 21
        frame.charge = False
        stack.push(check^)
        stack.push(frame^)
    elif sk == ShapeKind.reference:
        var resolved: Optional[SchemaAst]
        try:
            resolved = shape.reference.value().resolve()
        except error:
            raise BinaryError.backing(error)
        if not resolved:
            raise BinaryError(BinaryError.unresolved_reference)
        frame.schema = resolved.take()
        frame.charge = False
        stack.push(frame^)
    elif sk == ShapeKind.union:
        budget.collection(schema.child_count())
        var index = cursor.u64()
        if index >= UInt64(schema.child_count()):
            raise BinaryError(BinaryError.invalid_union_index, actual=index)
        frame.schema = schema_child(schema, Int(index))
        frame.charge = False
        stack.push(frame^)
    elif sk >= ShapeKind.checked:
        var needs_check = (
            sk != ShapeKind.checked and sk != ShapeKind.encoded_view
        )
        if needs_check:
            var check = _Control(28, frame.depth, False)
            check.schema = shape_retained(schema)
            stack.push(check^)
        frame.schema = schema_child(schema, 0)
        frame.charge = False
        stack.push(frame^)
    else:
        if sk == ShapeKind.sequence:
            frame.count = cursor.length()
            budget.collection(frame.count)
            if shape.maximum and frame.count > shape.maximum.value():
                raise BinaryError.limited(BinaryResource.Width)
            frame.mode = 22
        else:
            frame.count = schema.child_count()
            budget.collection(frame.count)
            frame.mode = 23 if sk == ShapeKind.tuple else 24
        frame.node = _make(
            document,
            ValueKind.object if sk == ShapeKind.object else ValueKind.array,
            frame.depth,
            empty,
        )
        stack.push(frame^)


def decode_payload[
    origin: ImmOrigin
](
    schema: SchemaAst,
    mut cursor: Cursor[origin],
    limits: BinaryLimits,
    memory: PreparedMemory,
    mut stack: Traversal,
    mut document: PreparedJsonDocument,
    diagnostics: Diagnostics,
) raises BinaryError -> Int:
    var budget = Budget(limits)
    var current: Optional[Int] = None
    var failure: Optional[BinaryError] = None
    push_decode(stack, shape_retained(schema), 1, True)
    while len(stack):
        var popped = stack.pop()
        var frame = popped.take()
        if failure:
            if frame.mode == 27:
                if frame.count == 0:
                    failure = diagnostics.index(
                        failure.take(), frame.start, memory
                    )
                elif frame.count == 1:
                    failure = diagnostics.field(
                        failure.take(),
                        cursor.input[frame.start : frame.start + frame.next],
                        memory,
                    )
                else:
                    ref property = (
                        frame.schema.value()
                        ._unsafe_shape.value()
                        .children.value()
                        ._unsafe_at(frame.next)
                    )
                    try:
                        failure = diagnostics.field(
                            failure.take(), property.name(), memory
                        )
                    except issue:
                        failure = BinaryError.schema(issue^)
            continue
        try:
            _step(
                frame^,
                cursor,
                stack,
                budget,
                document,
                current,
                memory,
                diagnostics,
            )
        except error:
            failure = error^
    if failure:
        raise failure.take()
    if not current:
        raise BinaryError.schema(
            SchemaIssue(SchemaIssueKind.invalid_definition)
        )
    return current.value()
