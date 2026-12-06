"""Ordinary/prepared heterogeneous object routing and original-owner contracts."""
from std.testing import assert_equal, assert_true
from effect.schema.constraints.object import (
    ObjectConstraints,
    PreparedObjectConstraints,
    DeclaredProperty,
    PatternProperty,
    MultiplePatternPolicy,
    json_object_constraints,
    json_prepared_object_constraints,
)
from effect.schema.constraints.string import NoStringPattern
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.strings import SchemaString
from effect.schema.scalar import json_string, json_i64
from effect.schema.prepared_scalar import (
    json_prepared_string,
    json_prepared_i64,
)
from effect.schema.json import (
    JsonValue,
    PreparedJsonString,
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
)
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArrayCapacity,
)
from effect.schema.records.object_values import (
    PreparedObjectEntry,
    PreparedObjectValue,
    PreparedObjectEntryIterator,
)
from effect.schema.writer import (
    PreparedJsonWriterPool,
    PreparedJsonWriterCapacity,
)
from effect.schema.owned_writer import JsonWriter
from effect.schema.writer_state import JsonWriterPolicy
from effect.schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
from effect.schema.issue_memory import (
    PreparedIssueMemory,
    PreparedIssueMemoryCapacity,
)
from effect.schema.issue import SchemaIssueKind
from effect.schema.document import admit_document
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    SharedSlot,
    MemoryError,
)
from std.atomic import Atomic
from effect.memory.buffer import PreparedValues
from effect.cache.index import _prepare_rows


struct Entries:
    pass


struct Routes:
    pass


def main() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var memory = PreparedMemory(512, 16384)
    var writers = PreparedJsonWriterPool.prepare(
        plan,
        PreparedJsonWriterCapacity(32, 8192, 4096, 128, 32, 32, 64),
        memory,
    )
    var parser = PreparedJsonParserPool.prepare(
        plan, PreparedJsonParserCapacity(256, 4096, 32, 64), memory, writers
    )
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(16, 32), writers
    )
    var issues = PreparedIssueMemory.prepare(
        plan,
        PreparedIssueMemoryCapacity(
            PreparedJsonArrayCapacity(32, 16),
            PreparedJsonArrayCapacity(16, 16),
            PreparedJsonArrayCapacity(32, 256),
            32,
            8,
            16,
        ),
        memory,
        memory,
        memory,
    )
    var policy = ParsePolicy(
        ParseLimits(8192, 32, 1024, 8, 16),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var names = BoxedPureCodec[SchemaString, JsonValue].from_codec(
        json_string(memory), memory
    )
    var declared = PreparedValues[DeclaredProperty[Int64]](memory, 2)
    declared.append(
        DeclaredProperty[Int64](
            SchemaString.from_text("a", memory),
            BoxedPureCodec[Int64, JsonValue].from_codec(
                json_i64(memory), memory
            ),
        )
    )
    declared.append(
        DeclaredProperty[Int64](
            SchemaString.from_text("b", memory),
            BoxedPureCodec[Int64, JsonValue].from_codec(
                json_prepared_i64(parser, policy), memory
            ),
        )
    )
    var patterns = PreparedValues[PatternProperty[Int64, NoStringPattern]](
        memory, 0
    )
    var additional = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(memory), memory
    )
    var constraints = ObjectConstraints[Int64](
        names^,
        declared^,
        patterns^,
        additional^,
        0,
        8,
        MultiplePatternPolicy.reject(),
    )
    var ordinary = json_object_constraints(constraints^, policy, memory)
    var parsing = admit_document(parser, policy)
    var input = parsing^.parse_bytes('{"z":3,"b":2,"a":1}'.as_bytes())
    var original = input._unsafe_owner.downgrade()
    var value = ordinary.decode_unconfigured(input)
    _ = input^
    assert_true(not original.upgrade())
    assert_equal(len(value), 3)
    assert_true(value.name(0).as_str() == "a")
    assert_equal(value.value(2), Int64(3))
    var no_context: Optional[ParseContext] = None
    ordinary.validate_in_ref(value, no_context)
    var output = ordinary.encode_unconfigured(value)
    assert_equal(output.count(), 3)
    var direct = writers.admit_buffered(JsonWriterPolicy(8192, 32))
    ordinary.write_json_ref(value, direct)
    var direct_output = direct^.finish_prepared()
    assert_true(len(direct_output.as_span()) > 0)
    var prepared_names = BoxedPureCodec[
        PreparedJsonString, JsonValue
    ].from_codec(json_prepared_string(parser, policy), memory)
    var prepared_declared = PreparedValues[DeclaredProperty[Int64]](memory, 1)
    prepared_declared.append(
        DeclaredProperty[Int64](
            SchemaString.from_text("a", memory),
            BoxedPureCodec[Int64, JsonValue].from_codec(
                json_i64(parser, writers), memory
            ),
        )
    )
    var prepared_patterns = PreparedValues[
        PatternProperty[Int64, NoStringPattern]
    ](memory, 0)
    var prepared_definition = PreparedObjectConstraints[Int64](
        prepared_names^,
        prepared_declared^,
        prepared_patterns^,
        None,
        0,
        8,
        MultiplePatternPolicy.validate_all(),
    )
    var rows = _prepare_rows[PreparedObjectEntry[Int64], Entries](plan, 1, 8)
    var entries = PreparedJsonArrayPool[PreparedObjectEntry[Int64]](
        vectors=rows^, frames=memory.try_clone(), elements=8
    )
    var selected_rows = _prepare_rows[Int, Routes](plan, 1, 1)
    var routes = PreparedJsonArrayPool[Int](
        vectors=selected_rows^, frames=memory.try_clone(), elements=1
    )
    var prepared = json_prepared_object_constraints(
        prepared_definition^,
        policy,
        entries,
        routes,
        parser,
        validation,
        issues,
    )
    var parsing_prepared = admit_document(parser, policy)
    var encoded = parsing_prepared^.parse_bytes('{"a":7}'.as_bytes())
    var prepared_value = prepared.decode_unconfigured(encoded)
    assert_equal(prepared_value.entries()[0].value(), Int64(7))
    var refused = False
    try:
        _ = prepared.decode_unconfigured(encoded)
    except issue:
        refused = issue.kind == SchemaIssueKind.memory_refused
    assert_true(refused)
    prepared.validate_in_ref(prepared_value, no_context)
    var prepared_output = prepared.encode_unconfigured(prepared_value)
    var prepared_direct = writers.admit_buffered(JsonWriterPolicy(8192, 32))
    prepared.write_json_ref(prepared_value, prepared_direct)
    _ = prepared_direct^.finish_prepared()
    _ = prepared_value^
    var reused = prepared.decode_unconfigured(encoded)
    assert_equal(reused.entries()[0].value(), Int64(7))
    try_from_iter_contract(plan, memory, parser, policy)


struct MoveEntries:
    pass


@fieldwise_init
struct MoveItem(Movable):
    var number: Int
    var owner: SharedSlot[Int]


@fieldwise_init
struct CountedEntries(PreparedObjectEntryIterator):
    comptime Value = MoveItem
    var rows: PreparedValues[Tuple[PreparedJsonString, MoveItem]]
    var calls: SharedSlot[Atomic[Int64]]

    def take_next(mut self) -> Optional[Tuple[PreparedJsonString, MoveItem]]:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(1)
        return self.rows.pop_front()


def try_from_iter_contract(
    plan: MemoryPlan,
    memory: PreparedMemory,
    parser: PreparedJsonParserPool,
    policy: ParsePolicy,
) raises:
    var rows = _prepare_rows[PreparedObjectEntry[MoveItem], MoveEntries](
        plan, 1, 2
    )
    var pool = PreparedJsonArrayPool[PreparedObjectEntry[MoveItem]](
        vectors=rows^, frames=memory.try_clone(), elements=2
    )
    var input = PreparedValues[Tuple[PreparedJsonString, MoveItem]](memory, 3)
    var first_name = PreparedJsonString.copy_from(
        "b".as_bytes(), parser, policy
    )
    var first_name_owner = first_name._value._unsafe_owner.downgrade()
    var first_payload = memory.reserve[Int]().initialize(1).share()
    var retired_payload = first_payload.downgrade()
    input.append((first_name^, MoveItem(1, first_payload^)))
    input.append(
        (
            PreparedJsonString.copy_from("a".as_bytes(), parser, policy),
            MoveItem(2, memory.reserve[Int]().initialize(2).share()),
        )
    )
    var duplicate_name = PreparedJsonString.copy_from(
        "b".as_bytes(), parser, policy
    )
    var duplicate_owner = duplicate_name._value._unsafe_owner.downgrade()
    input.append(
        (
            duplicate_name^,
            MoveItem(3, memory.reserve[Int]().initialize(3).share()),
        )
    )
    var calls = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var value = PreparedObjectValue[MoveItem].try_from_iter(
        pool, CountedEntries(input^, calls.try_clone())
    )
    assert_equal(len(value), 2)
    assert_equal(value.entries()[0].name()[0], UInt8(98))
    assert_equal(value.entries()[0].value().number, 3)
    assert_equal(value.entries()[1].name()[0], UInt8(97))
    assert_equal(value.entries()[1].value().number, 2)
    assert_true(Bool(first_name_owner.upgrade()))
    assert_true(not duplicate_owner.upgrade())
    assert_true(not retired_payload.upgrade())
    assert_equal(calls.value().load(), 4)
    var untouched = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var refused_input = PreparedValues[Tuple[PreparedJsonString, MoveItem]](
        memory, 1
    )
    var refused_payload = memory.reserve[Int]().initialize(4).share()
    var refused_owner = refused_payload.downgrade()
    refused_input.append(
        (
            PreparedJsonString.copy_from("c".as_bytes(), parser, policy),
            MoveItem(4, refused_payload^),
        )
    )
    var rejected = False
    try:
        _ = PreparedObjectValue[MoveItem].try_from_iter(
            pool, CountedEntries(refused_input^, untouched.try_clone())
        )
    except error:
        rejected = error.code == MemoryError.NoSlot
    assert_true(rejected)
    assert_equal(untouched.value().load(), 0)
    assert_true(not refused_owner.upgrade())
    _ = value^
    assert_true(not first_name_owner.upgrade())
    var reused_input = PreparedValues[Tuple[PreparedJsonString, MoveItem]](
        memory, 1
    )
    reused_input.append(
        (
            PreparedJsonString.copy_from("c".as_bytes(), parser, policy),
            MoveItem(5, memory.reserve[Int]().initialize(5).share()),
        )
    )
    var reused = PreparedObjectValue[MoveItem].try_from_iter(
        pool, reused_input^
    )
    assert_equal(reused.entries()[0].value().number, 5)
