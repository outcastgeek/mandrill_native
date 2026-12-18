"""Complete prepared JSON policy checks without encoding or native allocation."""
from .json import JsonValue, ValueKind, _Document
from .context import ParseContext, ParsePolicy, SchemaPolicy
from .issue import SchemaIssue, SchemaIssueKind, SchemaResource
from ..memory.storage import MemoryError


def _add(current: Int, count: Int, maximum: Int) raises SchemaIssue -> Int:
    if count > maximum - current:
        var observed = Int.max if count > Int.max - current else current + count
        raise SchemaIssue(SchemaIssueKind.byte_limit, 0, maximum, observed)
    return current + count


def _quoted(
    current: Int, text: Span[mut=False, UInt8, _], maximum: Int
) raises SchemaIssue -> Int:
    var result = _add(current, 2, maximum)
    for byte in text:
        var count = 1
        if (
            byte == UInt8(34)
            or byte == UInt8(92)
            or byte == UInt8(8)
            or byte == UInt8(12)
            or byte == UInt8(10)
            or byte == UInt8(13)
            or byte == UInt8(9)
        ):
            count = 2
        elif byte < UInt8(32):
            count = 6
        result = _add(result, count, maximum)
    return result


def _scalars(text: Span[mut=False, UInt8, _], maximum: Int) raises SchemaIssue:
    # JSON document strings have already passed stock UTF-8 validation. Count
    # scalar starts, rather than UTF-8 bytes or grapheme clusters.
    var count = 0
    for byte in text:
        if (byte & UInt8(192)) != UInt8(128):
            count += 1
    if count > maximum:
        raise SchemaIssue.demand(SchemaResource.StringLength, maximum, count)


def _scan(
    document: Pointer[_Document, MutUnsafeUntrackedOrigin],
    root: Int,
    policy: ParsePolicy,
    configured: Optional[SchemaPolicy],
    physical_depth: Int = Int.max,
) raises SchemaIssue:
    var failure_index = root
    var property_name = False
    _scan_located(
        document,
        root,
        policy,
        configured,
        physical_depth,
        failure_index,
        property_name,
    )


def _scan_located(
    document: Pointer[_Document, MutUnsafeUntrackedOrigin],
    root: Int,
    policy: ParsePolicy,
    configured: Optional[SchemaPolicy],
    physical_depth: Int,
    mut failure_index: Int,
    mut property_name: Bool,
) raises SchemaIssue:
    var index = root
    var depth = 0
    var nodes = 0
    var bytes = 0
    while True:
        failure_index = index
        property_name = False
        var node = document[].read(index)
        if case .some(ref selected) = configured:
            if depth + 1 > selected.json_depth:
                raise SchemaIssue.demand(
                    SchemaResource.JsonDepth, selected.json_depth, depth + 1
                )
            if node.kind == ValueKind.string:
                _scalars(
                    document[].text_span(node.start, node.length),
                    selected.string_length,
                )
            elif node.kind == ValueKind.number:
                var digits = 0
                for byte in document[].text_span(node.start, node.length):
                    if byte >= UInt8(48) and byte <= UInt8(57):
                        digits += 1
                if digits > selected.integer_digits:
                    raise SchemaIssue.demand(
                        SchemaResource.IntegerDigits,
                        selected.integer_digits,
                        digits,
                    )
        elif depth + 1 > policy.limits.depth:
            var issue = SchemaIssue(
                SchemaIssueKind.depth_limit, 0, policy.limits.depth, depth + 1
            )
            issue.resource = SchemaResource.Depth
            raise issue^
        nodes += 1
        if nodes > policy.limits.nodes:
            if configured:
                raise SchemaIssue.demand(
                    SchemaResource.Steps, policy.limits.nodes, nodes
                )
            raise SchemaIssue(
                SchemaIssueKind.node_limit, 0, policy.limits.nodes, nodes
            )
        if node.kind == ValueKind.string:
            bytes = _quoted(
                bytes,
                document[].text_span(node.start, node.length),
                policy.limits.bytes,
            )
        elif node.kind == ValueKind.number:
            var token = document[].text_span(node.start, node.length)
            bytes = _add(bytes, len(token), policy.limits.bytes)
            for position in range(len(token)):
                if (
                    (
                        token[position] == UInt8(69)
                        or token[position] == UInt8(101)
                    )
                    and token[position + 1] != UInt8(43)
                    and token[position + 1] != UInt8(45)
                ):
                    bytes = _add(bytes, 1, policy.limits.bytes)
        elif node.kind == ValueKind.boolean:
            bytes = _add(bytes, 4 if node.boolean else 5, policy.limits.bytes)
        elif node.kind == ValueKind.null:
            bytes = _add(bytes, 4, policy.limits.bytes)
        else:
            if node.count > policy.limits.collection:
                if configured:
                    raise SchemaIssue.demand(
                        SchemaResource.Width,
                        policy.limits.collection,
                        node.count,
                    )
                raise SchemaIssue(
                    SchemaIssueKind.collection_limit,
                    0,
                    policy.limits.collection,
                    node.count,
                )
            bytes = _add(bytes, 2, policy.limits.bytes)
            if node.count > 0:
                bytes = _add(bytes, node.count - 1, policy.limits.bytes)
            if node.kind == ValueKind.object:
                bytes = _add(bytes, node.count, policy.limits.bytes)
                var child = node.first
                while child >= 0:
                    var entry = document[].read(child)
                    failure_index = child
                    property_name = True
                    if case .some(ref selected) = configured:
                        _scalars(
                            document[].text_span(
                                entry.key_start, entry.key_length
                            ),
                            selected.string_length,
                        )
                    bytes = _quoted(
                        bytes,
                        document[].text_span(entry.key_start, entry.key_length),
                        policy.limits.bytes,
                    )
                    child = entry.next
                failure_index = index
                property_name = False
            if node.first >= 0:
                if depth >= physical_depth:
                    raise SchemaIssue.backing(MemoryError(MemoryError.NoSlot))
                index = node.first
                depth += 1
                continue
        while index != root:
            var completed = document[].read(index)
            if completed.next >= 0:
                index = completed.next
                break
            index = completed.parent
            depth -= 1
        else:
            return


def check_prepared_json(
    value: JsonValue, mut context: ParseContext
) raises SchemaIssue:
    """Use selected prepared validation custody when this is a prepared context.
    """
    if context._storage:
        if not context._storage.value().json_validation:
            raise SchemaIssue.limit(SchemaResource.RepresentationChecks)
        var pool: type_of(context._storage.value().json_validation.value())
        try:
            pool = context._storage.value().json_validation.value().try_clone()
        except error:
            raise SchemaIssue.backing(error)
        pool.check(value, context)
    else:
        check_json_policy(value, context)


def check_json_policy(
    value: JsonValue, mut context: ParseContext, physical_depth: Int = Int.max
) raises SchemaIssue:
    """Scan with existing custody; prepared callers supply admitted row capacity.
    """
    from .document import locate_json_issue

    ref document = value._unsafe_owner.value().value()
    var pointer = Pointer[_Document, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=document))
    )
    var failure_index = value._index
    var property_name = False
    try:
        _scan_located(
            pointer,
            value._index,
            context.policy,
            context._schema_policy,
            physical_depth,
            failure_index,
            property_name,
        )
    except issue:
        raise locate_json_issue(
            value, failure_index, issue^, context, property_name
        )
    _ = value


def check_json_limits(value: JsonValue, policy: ParsePolicy) raises SchemaIssue:
    """Check borrowed immutable JSON before representation callbacks run."""
    ref document = value._unsafe_owner.value().value()
    # The borrowed JsonValue keeps this immutable document alive for the
    # complete synchronous scan; no pointer is retained by the traversal.
    var pointer = Pointer[_Document, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=document)),
    )
    _scan(pointer, value._index, policy, None)
    _ = value
