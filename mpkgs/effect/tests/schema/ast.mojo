from effect.schema.ast import (
    SchemaAst,
    SchemaShape,
    SchemaProperty,
    SchemaReference,
    PrimitiveShape,
)
from effect.schema.context import ParseLimits
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from effect.memory.buffer import PreparedValues
from std.sys import size_of
from std.testing import assert_equal, assert_true


struct Names:
    pass


def main() raises:
    var memory = PreparedMemory(24, 1024)
    var scratch = PreparedMemory(1, 4096)
    var controls = PreparedMemory(2, 512)
    var names = PreparedBytePool(
        Region[Names](RegionKey[Names](), 1, size_of[ByteBuffer]()),
        PreparedMemory(1, 64),
        controls,
        64,
    )
    var name = names.checkout()
    var text = String("Recursive")
    name.extend(text.as_bytes())

    def build(
        var reference: SchemaReference,
    ) raises SchemaIssue {memory} -> SchemaShape:
        var live: Bool
        try:
            var early = reference.resolve()
            live = Bool(early)
        except error:
            raise SchemaIssue.backing(error)
        if live:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var leaf = SchemaAst.primitive(PrimitiveShape.null, memory)
        var recursive = SchemaAst.new(SchemaShape.reference(reference^), memory)
        try:
            var children = PreparedValues[SchemaProperty](memory, 2)
            children.append(SchemaProperty.child(leaf^))
            children.append(SchemaProperty.child(recursive^))
            return SchemaShape.union(children^)
        except error:
            raise SchemaIssue.backing(error)

    var tree = SchemaAst.recursive(name^.share(controls), build, memory)
    var small = ParseLimits(1024, 2, 16, 8, 4)
    var limit = 0
    try:
        tree.prepare(small, scratch)
    except issue:
        limit = issue.kind
    assert_equal(limit, SchemaIssueKind.depth_limit)
    var enough = ParseLimits(1024, 8, 16, 8, 4)
    tree.prepare(enough, scratch)
    # Successful analysis is shared and checked without needing scratch again.
    var held_scratch = scratch.allocate_bytes(4096)
    tree.prepare(enough, scratch)
    _ = held_scratch^
    var clone = tree.try_clone()
    assert_equal(clone.identity(), tree.identity())
    _ = clone^
    var child = tree.child(1)
    var weak = child.reference()
    var live = weak.resolve()
    assert_true(Bool(live))
    assert_equal(live.value().identity(), tree.identity())
    _ = live^
    _ = child^
    _ = tree^
    var expired = weak.resolve()
    assert_true(not Bool(expired))
    assert_equal(memory.usage().active, 0)
    print(
        "Schema AST: real weak recursion, unresolved during construction,"
        " failed-small-budget retry, shared cache and complete graph retirement"
        " PASS"
    )
