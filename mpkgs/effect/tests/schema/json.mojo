from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
    ValueKind,
)
from effect.schema.context import (
    ParseLimits,
    ParsePolicy,
    ParseContext,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.issue import SchemaIssueKind, SchemaResource
from effect.schema.validation import check_prepared_json
from effect.schema.writer import (
    PreparedJsonWriterPool,
    PreparedJsonWriterCapacity,
)
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import (
    PreparedMemory,
    Region,
    RegionKey,
    MemoryError,
    MemoryPlan,
)
from std.sys import size_of
from std.testing import assert_equal, assert_true


struct Docs:
    pass


struct Issues:
    pass


def main() raises:
    var backing = PreparedMemory(6, 4096)
    # Seven independent invocation roots, pool inventories and live document
    # publications share this selected control authority.
    var controls = PreparedMemory(16, 512)
    var plan = MemoryPlan(1024 * 1024)
    var writers = PreparedJsonWriterPool.prepare(
        plan, PreparedJsonWriterCapacity(1, 0, 128, 16, 8, 8, 0), controls
    )
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 2, 256),
        backing,
        controls,
        PreparedJsonParserCapacity(32, 1024, 8),
    ).with_writers(writers.try_clone())
    var issues = PreparedBytePool(
        Region[Issues](RegionKey[Issues](), 3, size_of[ByteBuffer]()),
        PreparedMemory(3, 128),
        controls,
        128,
    )
    var policy = ParsePolicy(
        ParseLimits(1024, 8, 32, 8, 3),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var context = ParseContext(policy, issues)
    var text = String(
        '{"name":"a\\uD83D\\uDE00","values":[-9223372036854775808,true,null]}'
    )
    var root = parser.parse(text.as_bytes(), context)
    assert_equal(root.kind(), ValueKind.object)
    assert_equal(root.count(), 2)
    check_prepared_json(root, context)
    var strict = policy
    strict.limits.bytes = 2
    var strict_context = ParseContext(strict, issues)
    var strict_error = 0
    try:
        check_prepared_json(root, strict_context)
    except issue:
        strict_error = issue.kind
    assert_equal(strict_error, SchemaIssueKind.byte_limit)
    var name = String("name")
    var selected = root.field(name.as_bytes())
    var held = selected.take().as_string()
    assert_equal(len(held.as_span()), 5)
    assert_equal(held.as_span()[0], UInt8(97))
    assert_equal(held.as_span()[1], UInt8(0xF0))
    var key = String("values")
    var found = root.field(key.as_bytes())
    var values = found.take()
    assert_equal(values.child(0).as_i64(), Int64.min)
    assert_equal(values.child(1).as_bool(), True)
    assert_equal(values.child(2).kind(), ValueKind.null)
    _ = values^
    _ = root^
    # A held subtree retains its entire actual document after root retirement.
    var another_text = String("1")
    var other = parser.parse(another_text.as_bytes(), context)
    var refusal = 0
    try:
        _ = parser.parse(another_text.as_bytes(), context)
    except issue:
        if (
            issue.kind == SchemaIssueKind.limit_exceeded
            and issue.resource == SchemaResource.JsonDocuments
        ):
            refusal = MemoryError.NoSlot
        elif issue.memory:
            refusal = issue.memory.value().code
    assert_equal(refusal, MemoryError.NoSlot)
    _ = other^
    _ = held^
    var duplicate = String('{"x":1,"x":2}')
    var duplicate_code = 0
    var duplicate_context = ParseContext(policy, issues)
    try:
        _ = parser.parse(duplicate.as_bytes(), duplicate_context)
    except issue:
        duplicate_code = issue.kind
        assert_equal(len(issue.path()), 2)
        assert_equal(issue.path()[0], UInt8(47))
        assert_equal(issue.path()[1], UInt8(120))
    assert_equal(duplicate_code, SchemaIssueKind.duplicate_field)
    var last_policy = policy
    last_policy.duplicate_fields = DuplicateFields.keep_last()
    var last_context = ParseContext(last_policy, issues)
    var last = parser.parse(duplicate.as_bytes(), last_context)
    assert_equal(last.count(), 1)
    assert_equal(last.child(0).as_i64(), Int64(2))
    _ = last^
    var bad: Array[UInt8, 4] = [UInt8(34), UInt8(0xC0), UInt8(0xAF), UInt8(34)]
    var invalid = 0
    var bad_context = ParseContext(policy, issues)
    try:
        _ = parser.parse(Span(bad), bad_context)
    except issue:
        invalid = issue.kind
    assert_equal(invalid, SchemaIssueKind.invalid_utf8)
    var physical = 0
    var shallow = policy
    shallow.limits.depth = 1
    var shallow_context = ParseContext(shallow, issues)
    var nested = String("[[0]]")
    try:
        _ = parser.parse(nested.as_bytes(), shallow_context)
    except issue:
        physical = issue.kind
    assert_equal(physical, SchemaIssueKind.depth_limit)
    parser.close()
    _ = parser^
    assert_equal(backing.usage().active, 0)
    print(
        "JSON: prepared iterative grammar, Unicode, exact i64, duplicate"
        " policies/path, real document exhaustion/reuse and depth/UTF8"
        " rejection PASS"
    )
