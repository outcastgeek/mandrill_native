"""Concrete typed record construction, ownership and policy consumers; compile only."""
from std.testing import assert_equal, assert_true
from effect.schema.records.pure import (
    RecordBuilder,
    RecordGetter,
    RecordResources,
    RecordUnit,
)
from effect.schema.scalar import json_i64
from effect.schema.context import ParseContext, UnknownFields
from effect.schema.issue import SchemaIssueKind
from effect.schema.json import JsonValue
from effect.memory.storage import MemoryError
from std.sys import size_of
from effect.schema.context import (
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    DuplicateFields,
)
from effect.schema.issue import SchemaIssue
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
)
from effect.schema.prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArrayCapacity,
)
from effect.schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
from effect.schema.issue_memory import (
    PreparedIssueMemory,
    PreparedIssueMemoryCapacity,
)
from effect.schema.writer import PreparedJsonWriterPool
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import PreparedMemory, MemoryPlan, Region, RegionKey
from effect.memory.buffer import PreparedValues


@fieldwise_init
struct Model(Movable):
    var number: Int64


@fieldwise_init
struct NumberGetter(RecordGetter):
    comptime Record = Model
    comptime Field = Int64

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Model, origin]) -> Pointer[Int64, origin]:
        return Pointer(to=value[].number)


def construct(var values: Tuple[Int64, RecordUnit]) -> Model:
    var number, tail = values^
    _ = tail^
    return Model(number)


def missing() -> Int64:
    return 11


def omit(number: Int64) -> Bool:
    return number == 11


@export
def typed_record_contract(
    var resources: RecordResources, var context: ParseContext
) raises:
    var scalar = json_i64(
        resources.output.value(), resources.validation.value()._writers
    )
    var builder = RecordBuilder[Model].new()
    var named = builder^.field["n"](NumberGetter(), scalar^)
    var policy = resources.policy
    policy.unknown_fields = UnknownFields.reject()
    var codec = named^.finish(policy, resources.try_clone(), construct)
    var input = resources.output.value().parse('{"n":7}'.as_bytes(), context)
    var decoded = codec.decode(input, context)
    assert_equal(decoded.number, 7)
    var encoded = codec.encode(decoded, context)
    var roundtrip = codec.decode(encoded, context)
    assert_equal(roundtrip.number, 7)
    codec.validate(roundtrip, context)
    var bytes = resources.validation.value()._writers.checkout()
    codec.write(roundtrip, bytes, context)
    var written = resources.output.value().parse(bytes.as_span(), context)
    assert_equal(codec.decode(written, context).number, 7)
    var unknown = resources.output.value().parse(
        '{"n":7,"extra":0}'.as_bytes(), context
    )
    var rejected = False
    try:
        _ = codec.decode(unknown, context)
    except issue:
        rejected = issue.kind == SchemaIssueKind.unknown_field
    assert_true(rejected)
    var absent = resources.output.value().parse("{}".as_bytes(), context)
    rejected = False
    try:
        _ = codec.decode(absent, context)
    except issue:
        rejected = (
            issue.kind == SchemaIssueKind.missing_field
            and len(issue.path_segments()) == 1
        )
    assert_true(rejected)
    var optional_scalar = json_i64(
        resources.output.value(), resources.validation.value()._writers
    )
    var optional_builder = RecordBuilder[Model].new()
    var optional_field = optional_builder^.optional["n"](
        NumberGetter(), optional_scalar^, missing, omit
    )
    var optional_codec = optional_field^.finish(
        policy, resources.try_clone(), construct
    )
    assert_equal(optional_codec.decode(absent, context).number, 11)
    var omitted = optional_codec.encode(Model(11), context)
    assert_equal(omitted.count(), 0)


struct Docs:
    pass


struct Bytes:
    pass


struct Issues:
    pass


def main() raises:
    var memory = PreparedMemory(1024, 65536)
    var plan = MemoryPlan(32 * 1024 * 1024)
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 32, 256),
        PreparedMemory(96, 8192),
        memory,
        PreparedJsonParserCapacity(64, 2048, 16),
    )
    var buffers = PreparedBytePool(
        Region[Bytes](RegionKey[Bytes](), 64, size_of[ByteBuffer]()),
        PreparedMemory(64, 2048),
        memory,
        2048,
    )
    var writers = PreparedJsonWriterPool(buffers, PreparedMemory(8, 2048), 16)
    parser = parser^.with_writers(writers.try_clone())
    var policy = ParsePolicy(
        ParseLimits(4096, 16, 512, 16, 16),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(8, 64), writers
    )
    var issues = PreparedIssueMemory.prepare(
        plan,
        PreparedIssueMemoryCapacity(
            PreparedJsonArrayCapacity(16, 32),
            PreparedJsonArrayCapacity(8, 8),
            PreparedJsonArrayCapacity(8, 128),
            8,
            8,
            32,
        ),
        memory,
        memory,
        memory,
    )
    var entries = PreparedJsonArrayPool[SchemaIssue].prepare(
        Region[Issues](
            RegionKey[Issues](), 8, size_of[PreparedValues[SchemaIssue]]()
        ),
        PreparedMemory(8, 32768),
        PreparedJsonArrayCapacity(8, 32),
        memory,
    )
    var context = ParseContext(policy, buffers, memory)
    var resources = RecordResources(
        parser^,
        entries^,
        validation^,
        issues^,
        buffers.try_clone(),
        memory.try_clone(),
        policy,
    )
    typed_record_contract(resources^, context^)
