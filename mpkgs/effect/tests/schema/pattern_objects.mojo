"""Full checked patterns route ordinary/prepared objects through canonical codecs."""
from std.testing import assert_equal, assert_true
from effect.schema.constraints.checked_pattern import CheckedPattern
from effect.schema.constraints.pattern_policy import PatternPolicy
from effect.schema.constraints.object import (
    ObjectConstraints,
    PreparedObjectConstraints,
    DeclaredProperty,
    PatternProperty,
    MultiplePatternPolicy,
    json_object_constraints,
    json_prepared_object_constraints,
)
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.strings import SchemaString
from effect.schema.scalar import json_string, json_i64
from effect.schema.prepared_scalar import json_prepared_string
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
    SchemaPolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArrayCapacity,
)
from effect.schema.records.object_values import PreparedObjectEntry
from effect.schema.records.owned_object import OwnedObjectValue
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
from effect.memory.storage import MemoryPlan, PreparedMemory, MemoryError
from effect.memory.buffer import PreparedValues
from effect.cache.index import _prepare_rows


struct Entries:
    pass


struct Routes:
    pass


def pattern_routes(
    first: CheckedPattern, second: CheckedPattern, memory: PreparedMemory
) raises -> PreparedValues[PatternProperty[Int64, CheckedPattern]]:
    var patterns = PreparedValues[PatternProperty[Int64, CheckedPattern]](
        memory, 2
    )
    patterns.append(
        PatternProperty[Int64, CheckedPattern](
            first.try_clone(),
            BoxedPureCodec[Int64, JsonValue].from_codec(
                json_i64(memory), memory
            ),
        )
    )
    patterns.append(
        PatternProperty[Int64, CheckedPattern](
            second.try_clone(),
            BoxedPureCodec[Int64, JsonValue].from_codec(
                json_i64(memory), memory
            ),
        )
    )
    return patterns^


def declared_routes(
    memory: PreparedMemory,
) raises -> PreparedValues[DeclaredProperty[Int64]]:
    var declared = PreparedValues[DeclaredProperty[Int64]](memory, 1)
    declared.append(
        DeclaredProperty[Int64](
            SchemaString.from_text("user_α", memory),
            BoxedPureCodec[Int64, JsonValue].from_codec(
                json_i64(memory), memory
            ),
        )
    )
    return declared^


def main() raises:
    var plan = MemoryPlan(128 * 1024 * 1024)
    var memory = PreparedMemory(1024, 65536)
    var policy = ParsePolicy(
        ParseLimits(8192, 32, 1024, 8, 32),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var schema_policy = SchemaPolicy(policy, 32, 256, 128, 1 << 24)
    var first = CheckedPattern.new(
        "^(?:user|member)_[\\p{L}\\p{N}]+$",
        PatternPolicy(1 << 20, 64, 1 << 24),
        memory,
    )
    var second = CheckedPattern.new(
        "^user_.+$", PatternPolicy(1 << 20, 64, 1 << 24), memory
    )
    var names = BoxedPureCodec[SchemaString, JsonValue].from_codec(
        json_string(memory), memory
    )
    var additional = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(memory), memory
    )
    var definition = ObjectConstraints[Int64, CheckedPattern](
        names^,
        declared_routes(memory),
        pattern_routes(first, second, memory),
        additional^,
        0,
        8,
        MultiplePatternPolicy.validate_all(),
    )
    var ordinary = json_object_constraints(definition^, policy, memory)
    # Boxing invokes ObjectConstraintsCodec.audit_capture, including the actual
    # compiled pattern/cache ownership rather than only the application value.
    var boxed = BoxedPureCodec[OwnedObjectValue[Int64], JsonValue].from_codec(
        ordinary.try_clone(), memory
    )
    var writers = PreparedJsonWriterPool.prepare(
        plan,
        PreparedJsonWriterCapacity(32, 8192, 4096, 128, 32, 32, 64),
        memory,
    )
    var parser = PreparedJsonParserPool.prepare(
        plan, PreparedJsonParserCapacity(256, 4096, 32, 64), memory, writers
    )
    var context = ParseContext(schema_policy, memory)
    var parsing = admit_document(parser, policy)
    var input = parsing^.parse_bytes(
        '{"user_α":7,"member_9":8,"other":9}'.as_bytes()
    )
    var values = ordinary.decode(input, context)
    assert_equal(len(values), 3)
    var validating_context: Optional[ParseContext] = context.try_clone()
    ordinary.validate_in_ref(values, validating_context)
    var output = ordinary.encode(values, context)
    assert_equal(output.count(), 3)
    var direct = JsonWriter.new(JsonWriterPolicy(8192, 32), memory)
    ordinary.write_json_ref(values, direct)
    _ = direct^.finish()
    var no_context: Optional[ParseContext] = None
    boxed.validate_in_ref(values, no_context)

    var cached_first = first.with_prepared_caches(plan, 1)
    var cached_second = second.with_prepared_caches(plan, 1)
    var prepared_names = BoxedPureCodec[
        PreparedJsonString, JsonValue
    ].from_codec(json_prepared_string(parser, policy), memory)
    var prepared_additional = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(memory), memory
    )
    var prepared_definition = PreparedObjectConstraints[Int64, CheckedPattern](
        prepared_names^,
        declared_routes(memory),
        pattern_routes(cached_first, cached_second, memory),
        prepared_additional^,
        0,
        8,
        MultiplePatternPolicy.validate_all(),
    )
    var rows = _prepare_rows[PreparedObjectEntry[Int64], Entries](plan, 2, 8)
    var entries = PreparedJsonArrayPool[PreparedObjectEntry[Int64]](
        vectors=rows^, frames=memory.try_clone(), elements=8
    )
    var selected_rows = _prepare_rows[Int, Routes](plan, 2, 3)
    var routes = PreparedJsonArrayPool[Int](
        vectors=selected_rows^, frames=memory.try_clone(), elements=3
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
    var prepared = json_prepared_object_constraints(
        prepared_definition^,
        policy,
        entries,
        routes,
        parser,
        validation,
        issues,
    )
    var prepared_context = ParseContext(schema_policy, memory)
    var prepared_values = prepared.decode(input, prepared_context)
    assert_equal(len(prepared_values), 3)
    var prepared_validating_context: Optional[
        ParseContext
    ] = prepared_context.try_clone()
    prepared.validate_in_ref(prepared_values, prepared_validating_context)
    var prepared_output = prepared.encode(prepared_values, prepared_context)
    assert_equal(prepared_output.count(), 3)
    var prepared_direct = writers.admit_buffered(JsonWriterPolicy(8192, 32))
    prepared.write_json_ref(prepared_values, prepared_direct)
    _ = prepared_direct^.finish_prepared()

    # Cache-less full patterns cannot silently select an ordinary matcher for a
    # prepared object, even though the same pattern serves ordinary routing.
    var refused_names = BoxedPureCodec[
        PreparedJsonString, JsonValue
    ].from_codec(json_prepared_string(parser, policy), memory)
    var refused_definition = PreparedObjectConstraints[Int64, CheckedPattern](
        refused_names^,
        declared_routes(memory),
        pattern_routes(first, second, memory),
        None,
        0,
        8,
        MultiplePatternPolicy.validate_all(),
    )
    var rejected = False
    try:
        _ = json_prepared_object_constraints(
            refused_definition^,
            policy,
            entries,
            routes,
            parser,
            validation,
            issues,
        )
    except issue:
        rejected = (
            issue.kind == SchemaIssueKind.memory_refused
            and Bool(issue.memory)
            and issue.memory.value().code == MemoryError.UnsupportedRunContract
        )
    assert_true(rejected)
