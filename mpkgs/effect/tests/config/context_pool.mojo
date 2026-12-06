"""Config dependency: shared prepared invocation counts and immutable paths."""
from effect.schema.context import (
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
    SchemaPolicy,
)
from effect.schema.context_pool import (
    PreparedParseContextPool,
    PreparedParseContextCapacity,
    IssueSegment,
)
from effect.schema.issue import SchemaIssueKind, SchemaResource
from effect.schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
from effect.schema.writer import PreparedJsonWriterPool
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Region,
    RegionKey,
    MemoryError,
)
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from std.sys import size_of
from std.testing import assert_equal


struct Roots:
    pass


struct Paths:
    pass


struct Texts:
    pass


def main() raises:
    var controls = PreparedMemory(8, 1024)
    var bytes = PreparedBytePool(
        Region[Texts](RegionKey[Texts](), 3, size_of[ByteBuffer]()),
        PreparedMemory(3, 64),
        controls,
        64,
    )
    var backing = PreparedMemory(3, 1024)
    var pool = PreparedParseContextPool.prepare(
        Region[Roots](RegionKey[Roots](), 2, 256),
        Region[Paths](RegionKey[Paths](), 3, 256),
        backing,
        bytes,
        PreparedParseContextCapacity(2, 3, 2),
    )
    var policy = SchemaPolicy(
        ParsePolicy(
            ParseLimits(1024, 2, 2, 8, 1),
            SchemaErrorMode.first(),
            UnknownFields.reject(),
            DuplicateFields.reject(),
        ),
        8,
        64,
        20,
        2,
    )
    var unsupported = False
    try:
        _ = pool.try_json_context(policy)
    except error:
        unsupported = error.code == MemoryError.UnsupportedRunContract
    assert_equal(unsupported, True)
    var writers = PreparedJsonWriterPool(bytes, PreparedMemory(2, 1024), 2)
    var validation_capacity = PreparedJsonValidationCapacity(2, 2)
    var validation_plan = MemoryPlan(validation_capacity.storage_bytes())
    var validation = PreparedJsonValidationPool.prepare(
        validation_plan, validation_capacity, writers
    )
    var selected = pool^.with_json_validation(validation^)
    var alias = selected.try_clone()
    var context = selected.try_json_context(policy)
    var text = bytes.checkout()
    text.extend(StringSpan("field").as_bytes())
    var field = IssueSegment.prepared_field(text^.share(controls))
    var child = context.child(field^)
    var shared = child.try_clone()
    assert_equal(context.path_count(), 0)
    assert_equal(child.path_count(), 1)
    assert_equal(shared.path_segment(0).text() == "field", True)
    context.visit()
    child.visit()
    var node_failed = False
    try:
        shared.visit()
    except error:
        node_failed = (
            error.kind == SchemaIssueKind.resource_demand
            and error.resource == SchemaResource.Steps
            and error.actual == 3
        )
    assert_equal(node_failed, True)
    context.charge_pattern(1)
    child.charge_pattern(1)
    var pattern_failed = False
    try:
        shared.charge_pattern(1)
    except error:
        pattern_failed = (
            error.kind == SchemaIssueKind.resource_demand
            and error.resource == SchemaResource.PatternSteps
        )
    assert_equal(pattern_failed, True)
    var issue = child.reserve_issue()
    _ = issue^
    var issues_failed = False
    try:
        _ = context.reserve_issue()
    except error:
        issues_failed = error.kind == SchemaIssueKind.issue_limit
    assert_equal(issues_failed, True)
    var fresh = context.fresh()
    fresh.visit()
    var full = False
    try:
        _ = alias.try_context(policy)
    except error:
        full = error.code == MemoryError.NoSlot
    assert_equal(full, True)
    var path_full = False
    try:
        _ = child.child(IssueSegment.index(7))
    except error:
        path_full = (
            error.kind == SchemaIssueKind.limit_exceeded
            and error.resource == SchemaResource.ContextPaths
        )
    assert_equal(path_full, True)
    _ = fresh^
    var grandchild = child.child(IssueSegment.index(7))
    assert_equal(grandchild.path_segment(1).position, 7)
    var depth_failed = False
    try:
        grandchild.visit()
    except error:
        depth_failed = (
            error.kind == SchemaIssueKind.resource_demand
            and error.resource == SchemaResource.Depth
        )
    assert_equal(depth_failed, True)
    _ = child^
    assert_equal(shared.path_segment(0).text() == "field", True)
    _ = context^
    _ = shared^
    assert_equal(grandchild.path_segment(0).text() == "field", True)
    _ = grandchild^
    # Last path loans retire the actual field owner even while the pool remains.
    var first = bytes.checkout()
    var second = bytes.checkout()
    var third = bytes.checkout()
    _ = first^
    _ = second^
    _ = third^
    var reused = alias.try_context(policy)
    reused.visit()
    _ = reused^
    _ = alias^
    _ = selected^
    assert_equal(backing.usage().active, 0)
    print(
        "config contexts: shared root counts, immutable child paths, physical"
        " admission and last-loan retirement: PASS"
    )
