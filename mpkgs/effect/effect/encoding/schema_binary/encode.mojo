"""Iterative format-1 payload encoding over admitted continuation storage."""
from .types import BinaryError, BinaryIdentity, BinaryLimits
from .budget import Budget, BinaryResource
from .numeric import number_parts, normalized_equal
from .traversal import Traversal, _Control
from ...schema.ast import (
    SchemaAst,
    SchemaProperty,
    ShapeKind,
    PrimitiveShape,
    StringLengthUnit,
    _equal,
    _compare,
)
from ...schema.json import JsonValue, ValueKind
from ...schema.issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..output import JsonOutput
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from ..frame_decoder import _append
from .bank import Bank
from ...schema.prepared_array import PreparedJsonArrayPool
from std.sys import size_of
from .diagnostics import Diagnostics


@fieldwise_init
struct UnionSources[
    errors_origin: ImmOrigin = ImmStaticOrigin,
    bank_origin: ImmOrigin = ImmStaticOrigin,
](Movable):
    # These lexical pointers never enter continuation or Effect capture storage.
    # Continuations retain actual builders (and their bank owner), not pointers.
    var errors: Optional[
        Pointer[PreparedJsonArrayPool[BinaryError], Self.errors_origin]
    ]
    var bank: Optional[Pointer[Bank, Self.bank_origin]]
    var diagnostics: Diagnostics


def _union_admit[
    EO: ImmOrigin, BO: ImmOrigin
](mut frame: _Control, sources: UnionSources[EO, BO]) raises BinaryError:
    try:
        var capacity: Int
        if sources.bank:
            frame.bank_errors = sources.bank.value()[].checkout()
            capacity = frame.bank_errors.value().capacity()
        elif sources.errors:
            frame.prepared_errors = sources.errors.value()[].reserve_shared()
            capacity = frame.prepared_errors.value().capacity()
        else:
            frame.errors = PreparedValues[BinaryError].empty()
            return
        if capacity < frame.count:
            raise MemoryError(
                MemoryError.ValueTooLarge,
                frame.count * size_of[BinaryError](),
                capacity * size_of[BinaryError](),
            )
    except error:
        raise BinaryError.backing(error)


def _union_failure(mut frame: _Control) raises BinaryError -> BinaryError:
    var error = BinaryError(BinaryError.no_union_variant)
    if frame.bank_errors:
        error.code = BinaryError.prepared_no_union_variant
        try:
            error.prepared_failures = frame.bank_errors.take().publish()
        except backing:
            raise BinaryError.backing(backing)
    elif frame.prepared_errors:
        error.code = BinaryError.prepared_no_union_variant
        error.prepared_failures = frame.prepared_errors.take().publish()
    else:
        error.failures = frame.errors.take()
    return error^


def _union_push(
    mut frame: _Control, var failure: BinaryError, memory: PreparedMemory
) raises MemoryError:
    if frame.bank_errors:
        var result = frame.bank_errors.value().try_push(failure^)
        if result.is_failure():
            raise MemoryError(MemoryError.NoSlot)
    elif frame.prepared_errors:
        frame.prepared_errors.value().append(failure^)
    else:
        _append(frame.errors.value(), failure^, memory)


def retained(value: JsonValue) raises BinaryError -> JsonValue:
    try:
        return value.try_clone()
    except error:
        raise BinaryError.backing(error)


def shape_retained(value: SchemaAst) raises BinaryError -> SchemaAst:
    try:
        return value.try_clone()
    except error:
        raise BinaryError.backing(error)


def kind(value: JsonValue) raises BinaryError -> Int:
    try:
        return value.kind()
    except issue:
        raise BinaryError.schema(issue^)


def count(value: JsonValue) raises BinaryError -> Int:
    try:
        return value.count()
    except issue:
        raise BinaryError.schema(issue^)


def child(value: JsonValue, index: Int) raises BinaryError -> JsonValue:
    try:
        return value.child(index)
    except issue:
        raise BinaryError.backing_issue(issue^)


def _first_child_index(value: JsonValue) raises BinaryError -> Int:
    try:
        var first = value.view().first_child()
        if first:
            return first.value()._index
        return -1
    except issue:
        raise BinaryError.backing_issue(issue^)


def _next_node(
    value: JsonValue, mut cursor: Int
) raises BinaryError -> JsonValue:
    if cursor < 0:
        raise BinaryError.schema(
            SchemaIssue(SchemaIssueKind.invalid_definition)
        )
    var current_index = cursor
    try:
        var view = value._view_at(current_index)
        var following = view.next_sibling()
        cursor = following.value()._index if following else -1
        return value._materialize(view)
    except issue:
        raise BinaryError.backing_issue(issue^)


def schema_child(value: SchemaAst, index: Int) raises BinaryError -> SchemaAst:
    try:
        return value.child(index)
    except issue:
        raise BinaryError.backing_issue(issue^)


def field(
    value: JsonValue, name: Span[mut=False, UInt8, _]
) raises BinaryError -> Optional[JsonValue]:
    try:
        return value.field(name)
    except issue:
        raise BinaryError.backing_issue(issue^)


def text(
    value: JsonValue,
) raises BinaryError -> Span[mut=False, UInt8, origin_of(value)]:
    try:
        return value.text()
    except issue:
        raise BinaryError.schema(issue^)


def member(
    value: JsonValue,
) raises BinaryError -> Span[mut=False, UInt8, origin_of(value)]:
    try:
        return value.member_name()
    except issue:
        raise BinaryError.schema(issue^)


def mismatch(expected: Int, value: JsonValue) raises BinaryError -> BinaryError:
    var actual = kind(value)
    if actual == ValueKind.number:
        try:
            _ = value.as_i64()
            actual = ValueKind.integer
        except:
            try:
                _ = value.as_u64()
                actual = ValueKind.integer
            except:
                pass
    return BinaryError.schema(
        SchemaIssue(SchemaIssueKind.type_mismatch, 0, expected, actual)
    )


def missing(property: SchemaProperty) -> BinaryError:
    var issue = SchemaIssue(SchemaIssueKind.missing_field)
    try:
        var name = property._name.value().try_clone()
        issue.detail = IssueSegment.from_schema_text(0, name^)
    except refused:
        return BinaryError.backing(refused)
    return BinaryError.schema(issue^)


def raw[
    O: JsonOutput
](
    mut output: O,
    bytes: Span[mut=False, UInt8, _],
    initial: Int,
    limits: BinaryLimits,
) raises BinaryError:
    if len(bytes) > Int.max - (len(output) - initial):
        raise BinaryError(BinaryError.length_overflow)
    if len(output) - initial + len(bytes) > limits.bytes:
        raise BinaryError.limited(BinaryResource.Bytes)
    try:
        output.extend(bytes)
    except error:
        raise BinaryError.backing(error)


def byte[
    O: JsonOutput
](
    mut output: O, value: UInt8, initial: Int, limits: BinaryLimits
) raises BinaryError:
    var one = Array[UInt8, 1](fill=value)
    raw(output, Span(one), initial, limits)


def u64[
    O: JsonOutput
](
    mut output: O, value: UInt64, initial: Int, limits: BinaryLimits
) raises BinaryError:
    var bytes = Array[UInt8, 8](fill=0)
    var remaining = value
    for index in range(8):
        bytes[7 - index] = UInt8(remaining & UInt64(255))
        remaining >>= 8
    raw(output, Span(bytes), initial, limits)


def string[
    O: JsonOutput
](
    mut output: O,
    value: Span[mut=False, UInt8, _],
    initial: Int,
    limits: BinaryLimits,
) raises BinaryError:
    u64(output, UInt64(len(value)), initial, limits)
    raw(output, value, initial, limits)


def push_shape(
    mut stack: Traversal,
    var schema: SchemaAst,
    var value: JsonValue,
    depth: Int,
    charge: Bool,
    managed: Bool = True,
) raises BinaryError:
    var frame = _Control(0, depth, charge)
    frame.schema = schema^
    frame.value = value^
    frame.parent = Int(managed)
    stack.push(frame^)


def _primitive[
    O: JsonOutput
](
    primitive: PrimitiveShape,
    value: JsonValue,
    mut budget: Budget,
    mut output: O,
    initial: Int,
    memory: PreparedMemory,
    managed: Bool,
    diagnostics: Diagnostics,
) raises BinaryError:
    var actual = kind(value)
    if primitive == PrimitiveShape.null:
        if actual != ValueKind.null:
            raise mismatch(ValueKind.null, value)
    elif primitive == PrimitiveShape.boolean:
        if actual != ValueKind.boolean:
            raise mismatch(ValueKind.boolean, value)
        var boolean: Bool
        try:
            boolean = value.as_bool()
        except issue:
            raise BinaryError.schema(issue^)
        byte(output, UInt8(boolean), initial, budget.limits)
    elif primitive == PrimitiveShape.string:
        if actual != ValueKind.string:
            raise mismatch(ValueKind.string, value)
        string(output, text(value), initial, budget.limits)
    elif (
        primitive == PrimitiveShape.integer
        or primitive == PrimitiveShape.number
    ):
        var tag, bits = number_parts(
            value,
            memory,
            managed,
            ValueKind.integer if primitive
            == PrimitiveShape.integer else ValueKind.number,
        )
        if primitive == PrimitiveShape.integer and tag == UInt8(2):
            raise mismatch(ValueKind.integer, value)
        byte(output, tag, initial, budget.limits)
        u64(output, bits, initial, budget.limits)
    elif primitive == PrimitiveShape.binary:
        if actual != ValueKind.array:
            raise mismatch(ValueKind.binary, value)
        var size = count(value)
        budget.collection(size)
        u64(output, UInt64(size), initial, budget.limits)
        var view = value.view()
        var cursor: Optional[type_of(view)]
        try:
            cursor = view.first_child()
        except issue:
            raise BinaryError.backing_issue(issue^)
        for index in range(size):
            if not cursor:
                raise BinaryError.schema(
                    SchemaIssue(
                        SchemaIssueKind.collection_limit, 0, size, index
                    )
                )
            var item = cursor.take()
            var integer: UInt64
            try:
                integer = item.as_u64()
            except:
                raise diagnostics.index(
                    BinaryError.schema(
                        SchemaIssue(SchemaIssueKind.integer_range)
                    ),
                    index,
                    memory,
                )
            if integer > UInt64(255):
                raise diagnostics.index(
                    BinaryError.schema(
                        SchemaIssue(SchemaIssueKind.integer_range)
                    ),
                    index,
                    memory,
                )
            byte(output, UInt8(integer), initial, budget.limits)
            try:
                cursor = item.next_sibling()
            except issue:
                raise BinaryError.backing_issue(issue^)
    else:
        raise BinaryError.schema(
            SchemaIssue(SchemaIssueKind.invalid_definition)
        )


def _constraint(schema: SchemaAst, value: JsonValue) raises BinaryError:
    ref node = schema._unsafe_shape.value()
    if node.kind == ShapeKind.integer_range:
        var integer: Int64
        try:
            integer = value.as_i64()
        except:
            raise mismatch(ValueKind.integer, value)
        if integer < node.minimum_i64 or integer > node.maximum_i64:
            raise BinaryError.schema(SchemaIssue(SchemaIssueKind.integer_range))
    elif node.kind == ShapeKind.unsigned_range:
        var integer: UInt64
        try:
            integer = value.as_u64()
        except:
            raise mismatch(ValueKind.integer, value)
        if integer < node.minimum_u64 or integer > node.maximum_u64:
            raise BinaryError.schema(SchemaIssue(SchemaIssueKind.integer_range))
    elif (
        node.kind == ShapeKind.string_length
        or node.kind == ShapeKind.string_pattern
    ):
        if kind(value) != ValueKind.string:
            raise mismatch(ValueKind.string, value)
        var content = text(value)
        if node.kind == ShapeKind.string_length:
            if node.length_unit == StringLengthUnit.graphemes:
                raise BinaryError(BinaryError.unsupported_grapheme_length)
            var length = len(content)
            if node.length_unit == StringLengthUnit.unicode_scalars:
                length = 0
                for unit in content:
                    length += Int((unit & UInt8(192)) != UInt8(128))
            if length < node.minimum_length or length > node.maximum_length:
                raise BinaryError.schema(
                    SchemaIssue(SchemaIssueKind.out_of_range)
                )
        else:
            var pattern = node.name.value().as_span()
            var matches = False
            if len(pattern) <= len(content):
                if node.pattern_kind == 0:
                    matches = _equal(pattern, content[: len(pattern)])
                elif node.pattern_kind == 2:
                    matches = _equal(
                        pattern, content[len(content) - len(pattern) :]
                    )
                elif node.pattern_kind == 3:
                    matches = _equal(pattern, content)
                else:
                    for start in range(len(content) - len(pattern) + 1):
                        if _equal(
                            pattern, content[start : start + len(pattern)]
                        ):
                            matches = True
                            break
            if not matches:
                raise BinaryError.schema(SchemaIssue(SchemaIssueKind.pattern))


def _ordered_next(
    value: JsonValue, mut last_index: Int
) raises BinaryError -> JsonValue:
    # Ordinary Rust JsonValue object maps have sorted keys; prepared documents
    # preserve input order. Tracking last_index selects each next key in O(N)
    # without cloning or spinlocks during the scan.
    var view = value.view()
    var best_index = -1
    try:
        var cursor = view.first_child()
        if last_index < 0:
            while cursor:
                var candidate = cursor.take()
                var name = candidate.member_name()
                if (
                    best_index < 0
                    or _compare(name, value._view_at(best_index).member_name())
                    < 0
                ):
                    best_index = candidate._index
                cursor = candidate.next_sibling()
        else:
            var prev_name = value._view_at(last_index).member_name()
            while cursor:
                var candidate = cursor.take()
                var name = candidate.member_name()
                var cmp = _compare(name, prev_name)
                if cmp == 0 and candidate._index != last_index:
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                if cmp > 0:
                    if (
                        best_index < 0
                        or _compare(
                            name, value._view_at(best_index).member_name()
                        )
                        < 0
                    ):
                        best_index = candidate._index
                cursor = candidate.next_sibling()
    except issue:
        raise BinaryError.backing_issue(issue^)
    if best_index < 0:
        raise BinaryError.schema(
            SchemaIssue(SchemaIssueKind.invalid_definition)
        )
    last_index = best_index
    try:
        return value._at_node(best_index)
    except issue:
        raise BinaryError.backing_issue(issue^)


def _step[
    O: JsonOutput, EO: ImmOrigin, BO: ImmOrigin
](
    var frame: _Control,
    mut stack: Traversal,
    mut budget: Budget,
    mut output: O,
    initial: Int,
    memory: PreparedMemory,
    sources: UnionSources[EO, BO],
) raises BinaryError:
    if frame.mode == 7:
        # A successful alternative retires its unused ordered failure builder.
        return
    if frame.mode == 8:
        ref a = frame.value.value()
        ref b = frame.literal.value()
        var ak = kind(a)
        var bk = kind(b)
        var equal = ak == bk
        if equal and ak == ValueKind.boolean:
            try:
                equal = a.as_bool() == b.as_bool()
            except issue:
                raise BinaryError.schema(issue^)
        elif equal and ak == ValueKind.string:
            equal = _equal(text(a), text(b))
        elif equal and ak == ValueKind.number:
            equal = normalized_equal(
                text(a), text(b)
            ) if frame.parent == 1 else _equal(text(a), text(b))
        elif equal and (ak == ValueKind.array or ak == ValueKind.object):
            equal = count(a) == count(b)
            frame.count = count(b)
            frame.mode = 9 if ak == ValueKind.array else 10
            if equal:
                frame.node = _first_child_index(a)
                frame.start = _first_child_index(b)
                stack.push(frame^)
                return
        if not equal:
            raise BinaryError.schema(SchemaIssue(SchemaIssueKind.literal))
        return
    if frame.mode == 9 or frame.mode == 10:
        if frame.next == frame.count:
            return
        var b_cursor = frame.start
        var b = _next_node(frame.literal.value(), b_cursor)
        frame.start = b_cursor
        var a: JsonValue
        if frame.mode == 9:
            var a_cursor = frame.node
            a = _next_node(frame.value.value(), a_cursor)
            frame.node = a_cursor
        else:
            var found = field(frame.value.value(), member(b))
            if not found:
                raise BinaryError.schema(SchemaIssue(SchemaIssueKind.literal))
            a = found.take()
        frame.next += 1
        var compare = _Control(8, 0, False)
        compare.value = a^
        compare.literal = b^
        compare.parent = frame.parent
        stack.push(frame^)
        stack.push(compare^)
        return
    if frame.mode >= 2 and frame.mode <= 6:
        if frame.next == frame.count:
            return
        var index = frame.next
        frame.next += 1
        var next: JsonValue
        var schema: Optional[SchemaAst] = None
        if frame.mode == 4:
            ref property = (
                frame.schema.value()
                ._unsafe_shape.value()
                .children.value()
                ._unsafe_at(index)
            )
            var name: type_of(property.name())
            try:
                name = property.name()
            except issue:
                raise BinaryError.schema(issue^)
            var found = field(frame.value.value(), name)
            if not found:
                if property.required() and not property._default:
                    raise missing(property)
                byte(output, UInt8(0), initial, budget.limits)
                stack.push(frame^)
                return
            byte(output, UInt8(1), initial, budget.limits)
            next = found.take()
            schema = shape_retained(property.schema())
        else:
            if frame.mode == 6 and frame.parent == 0:
                var last = frame.start
                next = _ordered_next(frame.value.value(), last)
                frame.start = last
            else:
                var node_cursor = frame.node
                frame.start = node_cursor
                next = _next_node(frame.value.value(), node_cursor)
                frame.node = node_cursor
            if frame.mode == 6:
                string(output, member(next), initial, budget.limits)
            if frame.mode == 2:
                schema = schema_child(frame.schema.value(), 0)
            elif frame.mode == 3:
                schema = schema_child(frame.schema.value(), index)
        var child_frame = _Control(1, frame.depth + 1, True)
        if schema:
            child_frame.mode = 0
            child_frame.schema = schema.take()
        child_frame.value = next^
        child_frame.parent = frame.parent
        stack.push(frame^)
        stack.push(child_frame^)
        return
    if frame.charge:
        budget.value(frame.depth)
    budget.step()
    ref value = frame.value.value()
    if frame.mode == 1:
        var actual = kind(value)
        if actual == ValueKind.null:
            byte(output, UInt8(0), initial, budget.limits)
        elif actual == ValueKind.boolean:
            var boolean: Bool
            try:
                boolean = value.as_bool()
            except issue:
                raise BinaryError.schema(issue^)
            byte(output, UInt8(2 if boolean else 1), initial, budget.limits)
        elif actual == ValueKind.number:
            var tag, bits = number_parts(value, memory, frame.parent == 1)
            byte(output, UInt8(3) + tag, initial, budget.limits)
            u64(output, bits, initial, budget.limits)
        elif actual == ValueKind.string:
            byte(output, UInt8(6), initial, budget.limits)
            string(output, text(value), initial, budget.limits)
        else:
            frame.count = count(value)
            budget.collection(frame.count)
            frame.mode = 5 if actual == ValueKind.array else 6
            frame.node = _first_child_index(value)
            frame.start = -1
            byte(
                output,
                UInt8(7 if actual == ValueKind.array else 8),
                initial,
                budget.limits,
            )
            u64(output, UInt64(frame.count), initial, budget.limits)
            stack.push(frame^)
        return
    ref schema = frame.schema.value()
    ref node = schema._unsafe_shape.value()
    var sk = node.kind
    if sk == ShapeKind.opaque:
        raise BinaryError(BinaryError.unsupported_opaque)
    if sk == ShapeKind.primitive:
        if node.primitive == PrimitiveShape.any:
            frame.mode = 1
            frame.charge = False
            stack.push(frame^)
        else:
            _primitive(
                node.primitive,
                value,
                budget,
                output,
                initial,
                memory,
                frame.parent == 1,
                sources.diagnostics,
            )
    elif sk == ShapeKind.literal:
        var compare = _Control(8, 0, False)
        compare.value = retained(value)
        compare.literal = retained(node.literal.value())
        compare.parent = frame.parent
        frame.mode = 1
        frame.charge = False
        stack.push(frame^)
        stack.push(compare^)
    elif sk == ShapeKind.reference:
        var resolved: Optional[SchemaAst]
        try:
            resolved = node.reference.value().resolve()
        except error:
            raise BinaryError.backing(error)
        if not resolved:
            raise BinaryError(BinaryError.unresolved_reference)
        frame.schema = resolved.take()
        frame.charge = False
        stack.push(frame^)
    elif sk.is_wrapper():
        _constraint(schema, value)
        frame.schema = schema_child(schema, 0)
        frame.charge = False
        stack.push(frame^)
    elif sk == ShapeKind.sum:
        frame.count = schema.child_count()
        budget.collection(frame.count)
        _union_admit(frame, sources)
        if frame.count == 0:
            raise _union_failure(frame)
        frame.mode = 7
        frame.next = 1
        frame.start = len(output)
        var alternative = schema_child(frame.schema.value(), 0)
        var input = retained(frame.value.value())
        u64(output, UInt64(0), initial, budget.limits)
        var depth = frame.depth
        var managed = frame.parent == 1
        stack.push(frame^)
        push_shape(stack, alternative^, input^, depth, False, managed)
    else:
        var actual = kind(value)
        var expected = (
            ValueKind.object if sk == ShapeKind.object else ValueKind.array
        )
        if actual != expected:
            raise mismatch(expected, value)
        var size = count(value)
        budget.collection(size)
        if sk == ShapeKind.sequence:
            if node.maximum and size > node.maximum.value():
                raise BinaryError.limited(BinaryResource.Width)
            frame.mode = 2
            frame.count = size
            frame.node = _first_child_index(value)
            u64(output, UInt64(size), initial, budget.limits)
        elif sk == ShapeKind.tuple:
            frame.mode = 3
            frame.count = schema.child_count()
            frame.node = _first_child_index(value)
            budget.collection(frame.count)
            if size != frame.count:
                raise BinaryError.schema(
                    SchemaIssue(
                        SchemaIssueKind.length_mismatch, 0, frame.count, size
                    )
                )
        else:
            frame.mode = 4
            frame.count = schema.child_count()
            budget.collection(frame.count)
            if node.unknown_fields.rejects:
                var view = value.view()
                var cursor: Optional[type_of(view)]
                try:
                    cursor = view.first_child()
                except issue:
                    raise BinaryError.backing_issue(issue^)
                var unknown_index = -1
                while cursor:
                    var item = cursor.take()
                    var name: type_of(item.member_name())
                    try:
                        name = item.member_name()
                    except issue:
                        raise BinaryError.schema(issue^)
                    var found = False
                    for property_index in range(frame.count):
                        ref property = node.children.value()._unsafe_at(
                            property_index
                        )
                        var property_name: type_of(property.name())
                        try:
                            property_name = property.name()
                        except issue:
                            raise BinaryError.schema(issue^)
                        if _equal(name, property_name):
                            found = True
                            break
                    if not found:
                        if frame.parent != 0:
                            raise sources.diagnostics.unknown(name, memory)
                        if unknown_index < 0:
                            unknown_index = item._index
                        else:
                            var prev_name: type_of(item.member_name())
                            try:
                                prev_name = value._view_at(
                                    unknown_index
                                ).member_name()
                            except issue:
                                raise BinaryError.schema(issue^)
                            if _compare(name, prev_name) < 0:
                                unknown_index = item._index
                    try:
                        cursor = item.next_sibling()
                    except issue:
                        raise BinaryError.backing_issue(issue^)
                if unknown_index >= 0:
                    var unknown_view = value._view_at(unknown_index)
                    var unknown_name: type_of(unknown_view.member_name())
                    try:
                        unknown_name = unknown_view.member_name()
                    except issue:
                        raise BinaryError.schema(issue^)
                    raise sources.diagnostics.unknown(unknown_name, memory)
        stack.push(frame^)


def encode_payload_with_sources[
    O: JsonOutput, EO: ImmOrigin, BO: ImmOrigin
](
    schema: SchemaAst,
    value: JsonValue,
    identity: BinaryIdentity,
    limits: BinaryLimits,
    memory: PreparedMemory,
    mut stack: Traversal,
    mut output: O,
    managed: Bool,
    sources: UnionSources[EO, BO],
) raises BinaryError:
    var initial = len(output)
    var budget = Budget(limits)
    var failure: Optional[BinaryError] = None
    try:
        byte(output, UInt8(1), initial, limits)
        u64(output, identity.version(), initial, limits)
        string(output, identity.name(), initial, limits)
        push_shape(
            stack, shape_retained(schema), retained(value), 1, True, managed
        )
        while len(stack):
            var popped = stack.pop()
            var frame = popped.take()
            if failure:
                if frame.mode >= 2 and frame.mode <= 6 and frame.next > 0:
                    var index = frame.next - 1
                    if frame.mode == 4:
                        ref property = (
                            frame.schema.value()
                            ._unsafe_shape.value()
                            .children.value()
                            ._unsafe_at(index)
                        )
                        try:
                            failure = sources.diagnostics.field(
                                failure.take(), property.name(), memory
                            )
                        except issue:
                            failure = BinaryError.schema(issue^)
                    elif frame.mode == 6:
                        var item_view = frame.value.value()._view_at(
                            frame.start
                        )
                        try:
                            failure = sources.diagnostics.field(
                                failure.take(), item_view.member_name(), memory
                            )
                        except issue:
                            failure = BinaryError.backing_issue(issue^)
                    else:
                        failure = sources.diagnostics.index(
                            failure.take(), index, memory
                        )
                if (
                    frame.mode != 7
                    or failure.value().code == BinaryError.limit_exceeded
                    or failure.value().code == BinaryError.memory_refused
                ):
                    continue
                try:
                    output.truncate(frame.start)
                    _union_push(frame, failure.take(), memory)
                except error:
                    failure = BinaryError.backing(error)
                    continue
                if frame.next == frame.count:
                    failure = _union_failure(frame)
                    continue
                var alternative = schema_child(frame.schema.value(), frame.next)
                var input = retained(frame.value.value())
                var depth = frame.depth
                var branch_managed = frame.parent == 1
                u64(output, UInt64(frame.next), initial, limits)
                frame.next += 1
                stack.push(frame^)
                push_shape(
                    stack, alternative^, input^, depth, False, branch_managed
                )
                continue
            try:
                _step(frame^, stack, budget, output, initial, memory, sources)
            except error:
                failure = error^
        if failure:
            raise failure.take()
    except error:
        try:
            output.truncate(initial)
        except:
            pass
        raise error^


def encode_payload[
    O: JsonOutput
](
    schema: SchemaAst,
    value: JsonValue,
    identity: BinaryIdentity,
    limits: BinaryLimits,
    memory: PreparedMemory,
    mut stack: Traversal,
    mut output: O,
    managed: Bool = True,
) raises BinaryError:
    var sources = UnionSources[ImmStaticOrigin, ImmStaticOrigin](
        None, None, Diagnostics(False, None)
    )
    encode_payload_with_sources(
        schema, value, identity, limits, memory, stack, output, managed, sources
    )


def encode_payload_banked[
    O: JsonOutput
](
    schema: SchemaAst,
    value: JsonValue,
    identity: BinaryIdentity,
    limits: BinaryLimits,
    memory: PreparedMemory,
    mut stack: Traversal,
    mut output: O,
    bank: Bank,
    var diagnostics: Diagnostics,
) raises BinaryError:
    var sources = UnionSources[ImmStaticOrigin, origin_of(bank)](
        None, Pointer(to=bank), diagnostics^
    )
    encode_payload_with_sources(
        schema, value, identity, limits, memory, stack, output, True, sources
    )
