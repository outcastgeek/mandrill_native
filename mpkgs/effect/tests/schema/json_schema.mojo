from effect.schema.json_schema import (
    json_schema,
    RepresentationLimits,
    RepresentationPrecision,
    RepresentationError,
)
from effect.schema.ast import (
    SchemaAst,
    SchemaShape,
    SchemaProperty,
    SchemaReference,
    PrimitiveShape,
    StringPattern,
)
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
    JsonValue,
)
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.encoding.bytes import (
    PreparedBytePool,
    ByteBuffer,
    SharedPreparedBytes,
)
from effect.memory.storage import PreparedMemory, Region, RegionKey
from effect.memory.buffer import PreparedValues
from std.sys import size_of
from std.testing import assert_equal, assert_true


struct Docs:
    pass


struct Bytes:
    pass


struct Names:
    pass


def text(
    value: String, pool: PreparedBytePool, controls: PreparedMemory
) raises -> SharedPreparedBytes:
    var buffer = pool.checkout()
    buffer.extend(value.as_bytes())
    return buffer^.share(controls)


def field(value: JsonValue, name: String) raises -> JsonValue:
    var result = value.field(name.as_bytes())
    assert_true(Bool(result))
    return result.take()


def main() raises:
    var memory = PreparedMemory(48, 2048)
    var controls = PreparedMemory(64, 1024)
    var names = PreparedBytePool(
        Region[Names](RegionKey[Names](), 8, size_of[ByteBuffer]()),
        PreparedMemory(8, 128),
        controls,
        128,
    )
    var buffers = PreparedBytePool(
        Region[Bytes](RegionKey[Bytes](), 8, size_of[ByteBuffer]()),
        PreparedMemory(8, 8192),
        controls,
        8192,
    )
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 3, 256),
        PreparedMemory(9, 32768),
        controls,
        PreparedJsonParserCapacity(256, 4096, 32),
    )
    var writers = PreparedJsonWriterPool(buffers, PreparedMemory(16, 8192), 32)
    parser = parser^.with_writers(writers.try_clone())
    var context = ParseContext(
        ParsePolicy(
            ParseLimits(8192, 32, 256, 64, 8),
            SchemaErrorMode.first(),
            UnknownFields.reject(),
            DuplicateFields.reject(),
        ),
        buffers,
        controls,
    )
    var age_range = SchemaAst.new(
        SchemaShape.integer_range(
            SchemaAst.primitive(PrimitiveShape.integer, memory),
            Int64(-2),
            Int64(7),
            memory,
        ),
        memory,
    )
    var properties = PreparedValues[SchemaProperty](memory, 1)
    properties.append(
        SchemaProperty.named(
            text("age", names, controls), age_range^, True, None
        )
    )
    var object = SchemaAst.new(
        SchemaShape.object(properties^, UnknownFields.reject()), memory
    )
    var root = object.annotate(
        text("title", names, controls), text("Person", names, controls), memory
    )
    var limits = RepresentationLimits(16, 128, 8)
    var scratch = PreparedMemory(8, 16384)
    var definitions = PreparedMemory(4, 8192)
    var document = json_schema(
        root, limits, scratch, definitions, writers, parser, context
    )
    assert_equal(document.precision(), RepresentationPrecision.Approximate)
    var properties_json = field(document.value(), "properties")
    var age = field(properties_json, "age")
    assert_equal(field(age, "minimum").as_i64(), Int64(-2))
    assert_equal(field(age, "maximum").as_i64(), Int64(7))
    assert_equal(
        field(document.value(), "additionalProperties").as_bool(), False
    )
    var title = field(document.value(), "title")
    var title_text = title.as_string()
    assert_equal(title_text.as_span()[0], UInt8(80))
    var short = RepresentationLimits(1, 128, 8)
    var code = 0
    try:
        _ = json_schema(
            root, short, scratch, definitions, writers, parser, context
        )
    except issue:
        code = issue.kind
    assert_equal(code, RepresentationError.DepthLimit)
    var absent = PreparedMemory(0, 512)
    try:
        _ = json_schema(
            root, limits, absent, definitions, writers, parser, context
        )
    except issue:
        code = issue.kind
    assert_equal(code, RepresentationError.Memory)
    _ = document^
    _ = properties_json^
    _ = age^
    _ = title^

    def build(
        var reference: SchemaReference,
    ) raises SchemaIssue {memory} -> SchemaShape:
        var recursive = SchemaAst.new(SchemaShape.reference(reference^), memory)
        return SchemaShape.sequence(recursive^, None, memory)

    var recursive = SchemaAst.recursive(
        text("Node/~", names, controls), build, memory
    )
    var recursive_document = json_schema(
        recursive, limits, scratch, definitions, writers, parser, context
    )
    var definitions_json = field(recursive_document.value(), "$defs")
    assert_true(Bool(definitions_json.field("Node/~".as_bytes())))
    var items = field(recursive_document.value(), "items")
    var reference = field(items, "$ref")
    var expected = String("#/$defs/Node~1~0")
    var ref_text = reference.as_string()
    var ref_bytes = ref_text.as_span()
    assert_equal(len(ref_bytes), expected.byte_length())
    for index in range(len(ref_bytes)):
        assert_equal(ref_bytes[index], expected.as_bytes()[index])
    var ref_schema = recursive.child(0)
    _ = recursive^
    try:
        _ = json_schema(
            ref_schema, limits, scratch, definitions, writers, parser, context
        )
    except issue:
        code = issue.kind
        assert_equal(issue.name.value().as_span()[0], UInt8(78))
    assert_equal(code, RepresentationError.UnresolvedReference)
    _ = recursive_document^
    _ = definitions_json^
    _ = items^
    _ = reference^
    _ = ref_text^

    def self_reference(
        var reference: SchemaReference,
    ) raises SchemaIssue -> SchemaShape:
        return SchemaShape.reference(reference^)

    var first = SchemaAst.recursive(
        text("Same", names, controls), self_reference, memory
    )
    var second = SchemaAst.recursive(
        text("Same", names, controls), self_reference, memory
    )
    var alternatives = PreparedValues[SchemaProperty](memory, 2)
    alternatives.append(SchemaProperty.child(first^))
    alternatives.append(SchemaProperty.child(second^))
    var conflicting = SchemaAst.new(SchemaShape.union(alternatives^), memory)
    try:
        _ = json_schema(
            conflicting, limits, scratch, definitions, writers, parser, context
        )
    except issue:
        code = issue.kind
        assert_equal(issue.name.value().as_span()[0], UInt8(83))
    assert_equal(code, RepresentationError.ConflictingReference)
    var patterned = SchemaAst.new(
        SchemaShape.string_pattern(
            SchemaAst.primitive(PrimitiveShape.string, memory),
            StringPattern(0, text("a.b", names, controls)),
            memory,
        ),
        memory,
    )
    var pattern_document = json_schema(
        patterned, limits, scratch, definitions, writers, parser, context
    )
    assert_equal(pattern_document.precision(), RepresentationPrecision.Exact)
    var pattern = field(pattern_document.value(), "pattern")
    var pattern_text = pattern.as_string()
    var pattern_bytes = pattern_text.as_span()
    var expected_pattern = String("^a\\.b")
    assert_equal(len(pattern_bytes), expected_pattern.byte_length())
    for index in range(len(pattern_bytes)):
        assert_equal(pattern_bytes[index], expected_pattern.as_bytes()[index])
    print(
        "JSON Schema: object/range/title, source precision, flattened"
        " constraints, escaped recursive refs, unresolved/conflicting names,"
        " pattern and actual limits PASS"
    )
