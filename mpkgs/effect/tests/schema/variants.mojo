"""Typed enum/literal/alternative/outcome consumer contracts."""
from effect.schema.variants.tagged import tagged_enum, VariantProjection
from effect.schema.variants.literals import (
    LiteralEnumValue,
    UnknownLiteralPolicy,
    json_literal_enum,
)
from effect.schema.variants.outcome_values import (
    StoredOutcome,
    StoredPrimary,
    StoredCleanup,
    StoredFinalization,
    StoredDefect,
)
from std.testing import assert_equal, assert_true


def main() raises:
    _ = StoredOutcome[Int, Int].interrupted()
    _ = StoredCleanup[Int].failed(17)
    assert_true(LiteralEnumValue.known(2).known_index().or_else(-1) == 2)
    tagged_consumer()


from std.utils import Variant
from std.sys import size_of
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.json import (
    JsonValue,
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
)
from effect.schema.scalar import json_i64, json_bool, json_null
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.owned_writer import JsonWriter
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.encoding.bytes import (
    PreparedBytePool,
    ByteBuffer,
    SharedPreparedBytes,
)
from effect.memory.storage import PreparedMemory, Region, RegionKey
from effect.memory.buffer import PreparedValues


struct Docs:
    pass


struct Text:
    pass


@fieldwise_init
struct Choice(Movable):
    var arm: Variant[Int64, Bool]


@fieldwise_init
struct IntProjection(VariantProjection):
    comptime Container = Choice
    comptime Payload = Int64

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.Container, origin]) -> Optional[
        Pointer[Self.Payload, origin]
    ]:
        if value[].arm.isa[Int64]():
            return Pointer[Self.Payload, origin](
                unsafe_from_address=Int(Pointer(to=value[].arm[Int64]))
            )
        return None


@fieldwise_init
struct BoolProjection(VariantProjection):
    comptime Container = Choice
    comptime Payload = Bool

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.Container, origin]) -> Optional[
        Pointer[Self.Payload, origin]
    ]:
        if value[].arm.isa[Bool]():
            return Pointer[Self.Payload, origin](
                unsafe_from_address=Int(Pointer(to=value[].arm[Bool]))
            )
        return None


def integer(var value: Int64) -> Choice:
    return Choice(Variant[Int64, Bool](value))


def boolean(var value: Bool) -> Choice:
    return Choice(Variant[Int64, Bool](value))


def name(
    value: StringSpan, pool: PreparedBytePool, memory: PreparedMemory
) raises -> SharedPreparedBytes:
    var bytes = pool.checkout()
    bytes.extend(value.as_bytes())
    return bytes^.share(memory)


def tagged_consumer() raises:
    var memory = PreparedMemory(512, 32768)
    var parser = PreparedJsonParserPool(
        Region[Docs](RegionKey[Docs](), 32, 256),
        PreparedMemory(96, 8192),
        memory,
        PreparedJsonParserCapacity(64, 2048, 16),
    )
    var buffers = PreparedBytePool(
        Region[Text](RegionKey[Text](), 64, size_of[ByteBuffer]()),
        PreparedMemory(64, 2048),
        memory,
        2048,
    )
    var writers = PreparedJsonWriterPool(buffers, PreparedMemory(8, 2048), 16)
    parser = parser^.with_writers(writers.try_clone())
    var policy = ParsePolicy(
        ParseLimits(4096, 16, 256, 16, 16),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var context = ParseContext(policy, buffers, memory)
    var builder = tagged_enum[Choice](
        name("kind", buffers, memory),
        name("content", buffers, memory),
        memory,
        parser,
    )
    var first = builder^.variant(
        name("integer", buffers, memory),
        json_i64(parser, writers),
        IntProjection(),
        integer,
    )
    var complete = first^.variant(
        name("boolean", buffers, memory),
        json_bool(parser, writers),
        BoolProjection(),
        boolean,
    )
    var codec = complete^.finish(policy)
    var input = parser.parse(
        String('{"kind":"integer","content":7}').as_bytes(), context
    )
    var value = codec.decode(input, context)
    assert_equal(value.arm[Int64], Int64(7))
    codec.validate(value, context)
    var encoded = codec.encode(value, context)
    assert_equal(encoded.count(), 2)
    var direct = JsonWriter.prepared(writers, context.try_clone())
    codec.write_into(value, direct)
    var output = direct^.finish_prepared()
    assert_true(len(output) > 0)
    var literals = PreparedValues[JsonValue](memory, 2)
    literals.append(parser.parse(String("1").as_bytes(), context))
    literals.append(parser.parse(String("2").as_bytes(), context))
    var enumeration = json_literal_enum(
        literals^, UnknownLiteralPolicy.Preserve, memory, writers
    )
    var unknown = enumeration.decode(
        parser.parse(String("3").as_bytes(), context), context
    )
    enumeration.validate(unknown, context)
    _ = enumeration.encode(unknown, context)
    alternative_consumer(parser, writers, buffers, memory, context)
    prepared_consumer(parser, writers, buffers, memory, context)
    outcome_consumer(parser, writers, memory, context)
    runtime_consumer(parser, writers, buffers, memory, context)
    alternative_failures(parser, writers, buffers, memory, policy)
    enum_failures(parser, writers, buffers, memory, policy)
    unit_alternative(parser, writers, buffers, memory, policy)
    unit_option(parser, writers, buffers, memory, policy)


from effect.schema.variants.views import json_result, json_option
from effect.schema.variants.outcomes import stored_outcome_codec
from effect.schema.variants.alternatives import (
    alternatives,
    alternative,
    AlternativeResources,
    json_any_of,
    json_one_of,
    json_all_of,
)
from effect.schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
from effect.memory.storage import MemoryPlan
from effect.core.outcome import Outcome


def alternative_consumer(
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    buffers: PreparedBytePool,
    memory: PreparedMemory,
    mut context: ParseContext,
) raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(16, 32), writers
    )
    var resources = AlternativeResources[Int64](
        memory.try_clone(),
        parser.try_clone(),
        writers.try_clone(),
        validation^,
        None,
        None,
    )
    var cases = alternative(
        alternative(alternatives[Int64](), json_i64(parser, writers)),
        json_i64(parser, writers),
    )
    var any = json_any_of(cases^, context.policy, resources)
    var input = parser.parse(String("7").as_bytes(), context)
    var matched = any.decode(input, context)
    assert_equal(len(matched.matches()), 2)
    assert_equal(matched.matches()[0].index, 0)
    assert_equal(matched.matches()[1].value, Int64(7))
    any.validate(matched, context)
    var retained = any.encode(matched, context)
    assert_equal(retained.kind(), input.kind())
    var one_cases = alternative(
        alternatives[Int64](), json_i64(parser, writers)
    )
    var one = json_one_of(
        one_cases^, lambda (value: Int64) -> Int: 0, context.policy, resources
    )
    assert_equal(one.decode(input, context), Int64(7))
    var encoded = one.encode(Int64(7), context)
    assert_equal(one.decode(encoded, context), Int64(7))
    one.validate(Int64(7), context)
    assert_equal(one.decode_unconfigured(input), Int64(7))
    _ = one.encode_unconfigured(Int64(7))
    one.validate_unconfigured(Int64(7))
    var direct_one = JsonWriter.prepared(writers, context.try_clone())
    one.write_json_ref(Int64(7), direct_one)
    _ = direct_one^.finish_prepared()
    var all_cases = alternative(
        alternative(alternatives[Int64](), json_i64(parser, writers)),
        json_i64(parser, writers),
    )
    var all = json_all_of(all_cases^, 1, context.policy, resources)
    assert_equal(all.decode(input, context), Int64(7))
    _ = all.encode(Int64(7), context)
    all.validate(Int64(7), context)
    assert_equal(all.decode_unconfigured(input), Int64(7))
    _ = all.encode_unconfigured(Int64(7))
    all.validate_unconfigured(Int64(7))
    var direct_all = JsonWriter.prepared(writers, context.try_clone())
    all.write_json_ref(Int64(7), direct_all)
    _ = direct_all^.finish_prepared()
    var outcome = stored_outcome_codec(
        json_i64(parser, writers),
        json_bool(parser, writers),
        context.policy.limits,
        memory,
        parser,
    )
    var stored = StoredOutcome[Int64, Bool].interrupted()
    var document = outcome.encode(stored, context)
    _ = outcome.decode(document, context)
    var result_codec = json_result(
        json_i64(parser, writers),
        json_bool(parser, writers),
        name("kind", buffers, memory),
        name("value", buffers, memory),
        name("ok", buffers, memory),
        name("error", buffers, memory),
        context.policy,
        memory,
        parser,
    )
    _ = result_codec.encode(Outcome[Int64, Bool].success(7), context)
    var option_codec = json_option(
        json_i64(parser, writers),
        name("kind", buffers, memory),
        name("value", buffers, memory),
        name("some", buffers, memory),
        name("none", buffers, memory),
        context.policy,
        memory,
        parser,
        writers,
    )
    _ = option_codec.encode(Optional[Int64](7), context)


from effect.schema.variants.alternatives import (
    json_prepared_any_of,
    json_prepared_one_of,
    json_prepared_all_of,
    AlternativeMatch,
)
from effect.schema.variants.literals import json_prepared_literal_enum
from effect.schema.prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArrayCapacity,
)
from effect.schema.issue_memory import (
    PreparedIssueMemory,
    PreparedIssueMemoryCapacity,
)
from effect.core.outcome import (
    FailureReason,
    Finalization,
    PrimaryOutcome,
    ReadyCleanup,
    CleanupRecord,
    CleanupFailure,
    Defect,
)
from effect.core.defect import LibraryDefect, DefectKind
from effect.schema.numbers.literal import json_equal


struct Matches:
    pass


def prepared_consumer(
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    buffers: PreparedBytePool,
    memory: PreparedMemory,
    mut context: ParseContext,
) raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(8, 32), writers
    )
    var issues = PreparedIssueMemory.prepare(
        plan,
        PreparedIssueMemoryCapacity(
            PreparedJsonArrayCapacity(16, 16),
            PreparedJsonArrayCapacity(8, 4),
            PreparedJsonArrayCapacity(8, 128),
            8,
            4,
            32,
        ),
        memory,
        memory,
        memory,
    )
    var rows = PreparedJsonArrayPool[AlternativeMatch[Int64]].prepare(
        Region[Matches](
            RegionKey[Matches](),
            1,
            size_of[PreparedValues[AlternativeMatch[Int64]]](),
        ),
        PreparedMemory(1, 512),
        PreparedJsonArrayCapacity(1, 2),
        memory,
    )
    var resources = AlternativeResources[Int64](
        memory.try_clone(),
        parser.try_clone(),
        writers.try_clone(),
        validation.try_clone(),
        rows.try_clone(),
        issues.try_clone(),
    )
    var cases = alternative(
        alternative(alternatives[Int64](), json_i64(parser, writers)),
        json_i64(parser, writers),
    )
    var any = json_prepared_any_of(cases^, context.policy, resources)
    var input = parser.parse(String("7").as_bytes(), context)
    var matched = any.decode(input, context)
    assert_equal(len(matched.matches()), 2)
    var refused = False
    try:
        _ = any.decode(input, context)
    except issue:
        refused = issue.kind == SchemaIssueKind.memory_refused
    assert_true(refused)
    assert_equal(matched.matches()[1].value, Int64(7))
    _ = matched^
    var reused = any.decode(input, context)
    assert_equal(reused.matches()[0].index, 0)
    any.validate(reused, context)
    var output = JsonWriter.prepared(writers, context.try_clone())
    any.write_into(reused, output)
    _ = output^.finish_prepared()
    _ = reused^
    var one_resources = AlternativeResources[Int64](
        memory.try_clone(),
        parser.try_clone(),
        writers.try_clone(),
        validation.try_clone(),
        rows.try_clone(),
        issues.try_clone(),
    )
    var one_cases = alternative(
        alternatives[Int64](), json_i64(parser, writers)
    )
    var one = json_prepared_one_of(
        one_cases^,
        lambda (value: Int64) -> Int: 0,
        context.policy,
        one_resources,
    )
    assert_equal(one.decode(input, context), Int64(7))
    _ = one.encode(Int64(7), context)
    one.validate(Int64(7), context)
    var all_cases = alternative(
        alternative(alternatives[Int64](), json_i64(parser, writers)),
        json_i64(parser, writers),
    )
    var all = json_prepared_all_of(all_cases^, 1, context.policy, one_resources)
    assert_equal(all.decode(input, context), Int64(7))
    _ = all.encode(Int64(7), context)
    all.validate(Int64(7), context)
    var builder = tagged_enum[Choice](
        name("kind", buffers, memory),
        name("content", buffers, memory),
        memory,
        parser,
        Optional(validation.try_clone()),
    )
    var variant = builder^.variant(
        name("integer", buffers, memory),
        json_i64(parser, writers),
        IntProjection(),
        integer,
    )
    var codec = variant^.finish(context.policy)
    var encoded = codec.encode(integer(7), context)
    var decoded = codec.decode(encoded, context)
    assert_equal(decoded.arm[Int64], Int64(7))
    var literals = PreparedValues[JsonValue](memory, 1)
    literals.append(parser.parse(String("1").as_bytes(), context))
    var enumeration = json_prepared_literal_enum(
        literals^,
        UnknownLiteralPolicy.Reject,
        parser,
        context.policy,
        memory,
        writers,
    )
    var known = enumeration.decode(
        parser.parse(String("1.0").as_bytes(), context), context
    )
    assert_equal(known.known_index().or_else(-1), 0)
    assert_equal(enumeration.encode(known, context).kind(), input.kind())


def outcome_consumer(
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    memory: PreparedMemory,
    mut context: ParseContext,
) raises:
    var codec = stored_outcome_codec(
        json_i64(parser, writers),
        json_bool(parser, writers),
        context.policy.limits,
        memory,
        parser,
    )
    var success = StoredOutcome[Int64, Bool].from_exit(
        Outcome[Int64, FailureReason[Bool]].success(9), memory
    )
    var encoded = codec.encode(success, context)
    var decoded = codec.decode(encoded, context)
    var reencoded = codec.encode(decoded, context)
    assert_true(json_equal(encoded, reencoded))
    var defect = StoredDefect.from_defect(
        Defect.library(LibraryDefect.cleanup_overflow(5, True)), memory
    )
    var stored = StoredOutcome[Int64, Bool].defect(defect^)
    var diagnostic = codec.encode(stored, context)
    var decoded_diagnostic = codec.decode(diagnostic, context)
    assert_true(
        json_equal(diagnostic, codec.encode(decoded_diagnostic, context))
    )
    var report = Finalization[Bool](
        PrimaryOutcome[Bool].failed(True),
        ReadyCleanup(
            memory.reserve[CleanupRecord[Bool]](),
            CleanupFailure[Bool].failure(False),
        ),
    )
    report.append_cleanup(
        ReadyCleanup(
            memory.reserve[CleanupRecord[Bool]](),
            CleanupFailure[Bool].interrupted(),
        )
    )
    var terminal = Outcome[Int64, FailureReason[Bool]].failure(
        FailureReason[Bool].finalization_failed(report^)
    )
    var saved = StoredOutcome[Int64, Bool].from_exit(terminal^, memory)
    var saved_json = codec.encode(saved, context)
    var restored = codec.decode(saved_json, context)
    assert_true(json_equal(saved_json, codec.encode(restored, context)))
    var future_version = parser.parse(
        String('{"version":2,"kind":"interrupted"}').as_bytes(), context
    )
    var wrong_version = False
    try:
        _ = codec.decode(future_version, context)
    except issue:
        wrong_version = (
            issue.kind == SchemaIssueKind.version_mismatch
            and issue.version_expected == 1
            and issue.version_actual.or_else(0) == 2
        )
    assert_true(wrong_version)
    var unknown_field = parser.parse(
        String('{"version":1,"kind":"interrupted","extra":0}').as_bytes(),
        context,
    )
    var rejected = False
    try:
        _ = codec.decode(unknown_field, context)
    except issue:
        rejected = issue.kind == SchemaIssueKind.unknown_field
    assert_true(rejected)


from effect.schema.variants.runtime_tagged import (
    TaggedEnumBuilder as RuntimeTaggedEnumBuilder,
    PreparedTaggedEnumBuilder,
)
from effect.schema.variants.alternatives import alternative_list
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.ast_text import SchemaText


def runtime_consumer(
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    buffers: PreparedBytePool,
    memory: PreparedMemory,
    mut context: ParseContext,
    count: Int = 2,
) raises:
    var builder = RuntimeTaggedEnumBuilder[Choice].new(
        SchemaText.from_text("kind", memory),
        SchemaText.from_text("value", memory),
        memory,
        parser,
    )
    for index in range(count):
        if index == 0:
            builder = builder^.variant(
                SchemaText.from_text("integer", memory),
                json_i64(parser, writers),
                IntProjection(),
                integer,
            )
        else:
            builder = builder^.variant(
                SchemaText.from_text("boolean", memory),
                json_bool(parser, writers),
                BoolProjection(),
                boolean,
            )
    var codec = builder^.finish(context.policy)
    assert_true(codec.has_type_validator())
    assert_true(codec.has_writer())
    var value = integer(9)
    var encoded = codec.encode_unconfigured(value)
    var decoded = codec.decode_unconfigured(encoded)
    assert_equal(decoded.arm[Int64], Int64(9))
    codec.validate_unconfigured(value)
    var writer = JsonWriter.prepared(writers, context.try_clone())
    codec.write_json_ref(value, writer)
    _ = writer^.finish_prepared()
    var plan = MemoryPlan(16 * 1024 * 1024)
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(8, 32), writers
    )
    var resources = AlternativeResources[Int64](
        memory.try_clone(),
        parser.try_clone(),
        writers.try_clone(),
        validation^,
        None,
        None,
    )
    var cases = PreparedValues[BoxedPureCodec[Int64, JsonValue]](memory, count)
    for _ in range(count):
        cases.append(
            BoxedPureCodec[Int64, JsonValue].from_codec(
                json_i64(parser, writers), memory
            )
        )
    var any = json_any_of(
        alternative_list(cases^, memory), context.policy, resources
    )
    var input = parser.parse(String("9").as_bytes(), context)
    var matched = any.decode_unconfigured(input)
    assert_equal(len(matched.matches()), count)
    assert_true(any.has_type_validator())
    any.validate_unconfigured(matched)
    var output = JsonWriter.prepared(writers, context.try_clone())
    any.write_json_ref(matched, output)
    _ = output^.finish_prepared()


def alternative_failures(
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    buffers: PreparedBytePool,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(16, 32), writers
    )
    var resources = AlternativeResources[Int64](
        memory.try_clone(),
        parser.try_clone(),
        writers.try_clone(),
        validation^,
        None,
        None,
    )
    var context = ParseContext(policy, buffers, memory)
    var wrong = parser.parse(String("true").as_bytes(), context)
    var cases = alternative(
        alternative(alternatives[Int64](), json_i64(parser, writers)),
        json_i64(parser, writers),
    )
    var any = json_any_of(cases^, policy, resources)
    var none_matched = False
    try:
        _ = any.decode(wrong, context)
    except issue:
        none_matched = (
            issue.kind == SchemaIssueKind.no_alternative
            and len(issue.children()) == 2
        )
        if none_matched:
            assert_equal(issue.children()[0].path_segments()[0].position, 0)
            assert_equal(issue.children()[1].path_segments()[0].position, 1)
    assert_true(none_matched)
    assert_equal(context.issue_used(), 3)
    var another = ParseContext(policy, buffers, memory)
    var number = parser.parse(String("7").as_bytes(), another)
    var one_cases = alternative(
        alternative(alternatives[Int64](), json_i64(parser, writers)),
        json_i64(parser, writers),
    )
    var one = json_one_of(
        one_cases^, lambda (value: Int64) -> Int: 0, policy, resources
    )
    var ambiguous = False
    try:
        _ = one.decode_unconfigured(number)
    except issue:
        ambiguous = (
            issue.kind == SchemaIssueKind.ambiguous_alternatives
            and len(issue.matches()) == 2
        )
        if ambiguous:
            assert_equal(issue.matches()[0], 0)
            assert_equal(issue.matches()[1], 1)
    assert_true(ambiguous)
    var all_policy = ParsePolicy(
        policy.limits,
        SchemaErrorMode.all_issues(),
        policy.unknown_fields,
        policy.duplicate_fields,
    )
    var all_context = ParseContext(all_policy, buffers, memory)
    var all_cases = alternative(
        alternative(alternatives[Int64](), json_i64(parser, writers)),
        json_i64(parser, writers),
    )
    var all = json_all_of(all_cases^, 0, all_policy, resources)
    var combined = False
    try:
        _ = all.decode(wrong, all_context)
    except issue:
        combined = (
            issue.kind == SchemaIssueKind.multiple
            and len(issue.children()) == 2
        )
    assert_true(combined)
    assert_equal(all_context.issue_used(), 3)


def enum_failures(
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    buffers: PreparedBytePool,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises:
    var builder = RuntimeTaggedEnumBuilder[Choice].new(
        SchemaText.from_text("kind", memory),
        SchemaText.from_text("content", memory),
        memory,
        parser,
    )
    builder = builder^.variant(
        SchemaText.from_text("integer", memory),
        json_i64(parser, writers),
        IntProjection(),
        integer,
    )
    var duplicate_name = SchemaText.from_text("integer", memory)
    var duplicate_codec = json_bool(parser, writers)
    var duplicate = False
    try:
        _ = builder^.variant(
            duplicate_name^, duplicate_codec^, BoolProjection(), boolean
        )
    except issue:
        duplicate = issue.kind == SchemaIssueKind.invalid_definition
    assert_true(duplicate)
    var invalid = RuntimeTaggedEnumBuilder[Choice].new(
        SchemaText.from_text("same", memory),
        SchemaText.from_text("same", memory),
        memory,
        parser,
    )
    invalid = invalid^.variant(
        SchemaText.from_text("integer", memory),
        json_i64(parser, writers),
        IntProjection(),
        integer,
    )
    var equal_names = False
    try:
        _ = invalid^.finish(policy)
    except issue:
        equal_names = issue.kind == SchemaIssueKind.invalid_definition
    assert_true(equal_names)
    var root = RuntimeTaggedEnumBuilder[Choice].new(
        SchemaText.from_text("kind", memory),
        SchemaText.from_text("content", memory),
        memory,
        parser,
    )
    root = root^.variant(
        SchemaText.from_text("integer", memory),
        json_i64(parser, writers),
        IntProjection(),
        integer,
    )
    var codec = root^.finish(policy)
    var context = ParseContext(policy, buffers, memory)
    var input = parser.parse(
        String('{"kind":"unknown","content":7}').as_bytes(), context
    )
    var invalid_tag = False
    try:
        _ = codec.decode(input, context)
    except issue:
        invalid_tag = (
            issue.kind == SchemaIssueKind.invalid_tag
            and len(issue.path_segments()) == 1
        )
    assert_true(invalid_tag)
    var payload = parser.parse(
        String('{"kind":"integer","content":true}').as_bytes(), context
    )
    var path = False
    try:
        _ = codec.decode(payload, context)
    except issue:
        path = (
            issue.kind == SchemaIssueKind.type_mismatch
            and len(issue.path_segments()) == 2
        )
        if path:
            assert_equal(issue.path_segments()[0].kind, 2)
            assert_equal(issue.path_segments()[1].kind, 0)
    assert_true(path)


def unit_alternative(
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    buffers: PreparedBytePool,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var validation = PreparedJsonValidationPool.prepare(
        plan, PreparedJsonValidationCapacity(8, 32), writers
    )
    var resources = AlternativeResources[NoneType](
        memory.try_clone(),
        parser.try_clone(),
        writers.try_clone(),
        validation^,
        None,
        None,
    )
    var cases = alternative(
        alternatives[NoneType](), json_null(parser, writers)
    )
    var any = json_any_of(cases^, policy, resources)
    var context = ParseContext(policy, buffers, memory)
    var input = parser.parse(String("null").as_bytes(), context)
    var result = any.decode_unconfigured(input)
    assert_equal(len(result.matches()), 1)
    any.validate_unconfigured(result)


def unit_option(
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    buffers: PreparedBytePool,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises:
    var codec = json_option(
        json_null(parser, writers),
        name("kind", buffers, memory),
        name("value", buffers, memory),
        name("some", buffers, memory),
        name("none", buffers, memory),
        policy,
        memory,
        parser,
        writers,
    )
    var context = ParseContext(policy, buffers, memory)
    var some_json = parser.parse(
        String('{"kind":"some","value":null}').as_bytes(), context
    )
    var none_json = parser.parse(
        String('{"kind":"none","value":null}').as_bytes(), context
    )
    var some = codec.decode(some_json, context)
    var absent = codec.decode(none_json, context)
    assert_true(Bool(some))
    assert_true(not absent)
    _ = codec.encode(some, context)
    _ = codec.encode(absent, context)
