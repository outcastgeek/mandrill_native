"""Checked regex policies and actual prepared matcher ownership; compile only."""
from std.testing import assert_equal, assert_true
from std.sys import size_of
from effect import CheckedPattern
from effect.schema.constraints.pattern_policy import PatternPolicy
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaPolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.issue import SchemaIssueKind, SchemaResource
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    Region,
    RegionKey,
)


def selected_policy() raises -> PatternPolicy:
    return PatternPolicy(1048576, 64, 16777216)


def parse_policy() raises -> ParsePolicy:
    return ParsePolicy(
        ParseLimits(4096, 32, 256, 32, 32),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )


def matching(
    source: StringSpan, text: StringSpan, expected: Bool, memory: PreparedMemory
) raises:
    var pattern = CheckedPattern.new(source, selected_policy(), memory)
    assert_true(pattern.source() == source)
    assert_true(not pattern.has_prepared_cache())
    assert_equal(pattern.policy().compiled_bytes(), UInt(1048576))
    assert_equal(pattern.matches(text.as_bytes()), expected)
    var cloned = pattern.try_clone()
    assert_true(cloned.source() == source)
    assert_equal(cloned.matches(text.as_bytes()), expected)


def invalid(
    source: StringSpan, policy: PatternPolicy, memory: PreparedMemory
) raises:
    var rejected = False
    try:
        _ = CheckedPattern.new(source, policy, memory)
    except issue:
        rejected = issue.kind == SchemaIssueKind.invalid_definition
    assert_true(rejected)


def grammar(memory: PreparedMemory) raises:
    matching("", "anything", True, memory)
    matching("a+", "before aaa after", True, memory)
    matching("a+", "bbb", False, memory)
    matching("^a+$", "aaa", True, memory)
    matching("^a+$", "before aaa after", False, memory)
    matching("(?:ab){2,3}", "xabababx", True, memory)
    matching("^(cat|dog)s?$", "dogs", True, memory)
    matching("^(cat|dog)s?$", "birds", False, memory)
    matching("^[a-z&&[^aeiou]]+$", "bcdf", True, memory)
    matching("^[a-z&&[^aeiou]]+$", "aei", False, memory)
    matching("^\\p{Greek}+$", "Ωλ", True, memory)
    matching("^\\p{Greek}+$", "abc", False, memory)
    matching("^\\d+$", "٤", True, memory)
    matching("^\\w+$", "é", True, memory)
    matching("\\bélan\\b", " élan!", True, memory)
    matching(".", "\n", False, memory)
    matching("(?s:.)", "\n", True, memory)
    matching("(?m)^a$", "x\na\ny", True, memory)
    matching("(?i)^k$", "K", True, memory)
    matching("\\Aab\\z", "ab", True, memory)
    matching("\\Aab\\z", "cab", False, memory)
    invalid("(", selected_policy(), memory)
    invalid("[", selected_policy(), memory)
    invalid("\\", selected_policy(), memory)
    invalid("*", selected_policy(), memory)
    invalid("a{3,2}", selected_policy(), memory)
    invalid("(?=a)", selected_policy(), memory)
    invalid("(a)\\1", selected_policy(), memory)
    invalid("\\p{DefinitelyNotAProperty}", selected_policy(), memory)


def limits(memory: PreparedMemory) raises:
    var rejected = False
    try:
        _ = PatternPolicy(0, 16, 4096)
    except issue:
        rejected = issue.kind == SchemaIssueKind.invalid_definition
    assert_true(rejected)
    rejected = False
    try:
        _ = PatternPolicy(16384, 0, 4096)
    except issue:
        rejected = issue.kind == SchemaIssueKind.invalid_definition
    assert_true(rejected)
    rejected = False
    try:
        _ = PatternPolicy(16384, 16, 0)
    except issue:
        rejected = issue.kind == SchemaIssueKind.invalid_definition
    assert_true(rejected)
    invalid("a", PatternPolicy(1, 16, 4096), memory)
    invalid("((((a))))", PatternPolicy(1048576, 1, 4096), memory)
    invalid("a", PatternPolicy(1048576, UInt(UInt32.max) + 1, 4096), memory)
    var bounded = CheckedPattern.new("a+", PatternPolicy(16384, 16, 1), memory)
    var exhausted = False
    try:
        _ = bounded.matches("aaaa".as_bytes())
    except issue:
        exhausted = issue.kind == SchemaIssueKind.pattern_budget
    assert_true(exhausted)
    var arithmetic = PatternPolicy(16384, 16, 16)
    assert_equal(arithmetic.search_demand(3, 4), UInt(16))
    exhausted = False
    try:
        _ = arithmetic.search_demand(4, 4)
    except issue:
        exhausted = issue.kind == SchemaIssueKind.pattern_budget
    assert_true(exhausted)
    exhausted = False
    try:
        _ = arithmetic.search_demand(UInt.max, 1)
    except issue:
        exhausted = issue.kind == SchemaIssueKind.pattern_budget
    assert_true(exhausted)
    exhausted = False
    try:
        _ = arithmetic.search_demand(UInt.max // 2, 3)
    except issue:
        exhausted = issue.kind == SchemaIssueKind.pattern_budget
    assert_true(exhausted)


def shared_budget(memory: PreparedMemory) raises:
    var pattern = CheckedPattern.new(".", selected_policy(), memory)
    var demand = pattern.prepared_cache_demand(1)
    assert_equal(demand.active_state_ids_per_cache % 4, UInt(0))
    var states = demand.active_state_ids_per_cache // 4
    assert_true(states > 0)
    var work = (UInt(len("é".as_bytes())) + 1) * states
    var schema = SchemaPolicy(parse_policy(), 32, 1024, 64, Int(work))
    var context = ParseContext(schema, memory)
    assert_true(pattern.matches_in("é".as_bytes(), context))
    var cloned = context.try_clone()
    var exhausted = False
    try:
        _ = pattern.matches_in("é".as_bytes(), cloned)
    except issue:
        exhausted = (
            issue.kind == SchemaIssueKind.resource_demand
            and issue.resource == SchemaResource.PatternSteps
        )
        if exhausted:
            assert_equal(issue.expected, Int(work))
            assert_equal(issue.actual, Int(work * 2))
    assert_true(exhausted)
    exhausted = False
    try:
        _ = pattern.matches_in("é".as_bytes(), context)
    except issue:
        exhausted = (
            issue.kind == SchemaIssueKind.resource_demand
            and issue.actual == Int(work * 2)
        )
    assert_true(exhausted)
    var fresh = ParseContext(schema, memory)
    assert_true(pattern.matches_in("é".as_bytes(), fresh))


def prepared_patterns(memory: PreparedMemory) raises:
    var pattern = CheckedPattern.new("^(ab|cd)+$", selected_policy(), memory)
    var demand = pattern.prepared_cache_demand(2)
    assert_equal(demand.caches, UInt(2))
    assert_true(demand.region_bytes > 0)
    assert_true(demand.stack_entries_per_cache >= 1)
    assert_equal(demand.active_state_ids_per_cache % 4, UInt(0))
    assert_true(demand.capture_slots_per_cache >= 4)
    assert_equal(
        demand.warmup_fanout, max(UInt(2), demand.stack_entries_per_cache + 1)
    )
    assert_equal(demand.warmup_states, demand.warmup_fanout + 1)
    assert_equal(demand.native_vec_buffers_per_cache, UInt(7))
    assert_equal(demand.startup_arc_controls, UInt(0))
    var plan = MemoryPlan(1048576)
    var prepared = pattern.with_prepared_caches(plan, 1)
    var wrappers = prepared.prepared_wrapper_demand(2)
    assert_equal(
        UInt(wrappers.program.size()), CompiledPattern.native_storage_bytes()
    )
    assert_equal(
        UInt(wrappers.program.alignment()),
        CompiledPattern.native_storage_alignment(),
    )
    assert_equal(
        UInt(wrappers.warmup.size()), PatternWarmup.native_storage_bytes()
    )
    assert_equal(
        UInt(wrappers.warmup.alignment()),
        PatternWarmup.native_storage_alignment(),
    )
    assert_equal(
        UInt(wrappers.cache.size()), PatternCache.native_storage_bytes()
    )
    assert_equal(
        UInt(wrappers.cache.alignment()),
        PatternCache.native_storage_alignment(),
    )
    assert_equal(wrappers.cache_payload_bytes, 2 * wrappers.cache.size())
    assert_equal(
        wrappers.peak_payload_bytes(),
        wrappers.program.size()
        + wrappers.warmup.size()
        + wrappers.cache_payload_bytes,
    )
    assert_true(prepared.has_prepared_cache())
    assert_true(not pattern.has_prepared_cache())
    var cloned = prepared.try_clone()
    assert_true(cloned.has_prepared_cache())
    assert_true(prepared.matches("abcd".as_bytes()))
    assert_true(not cloned.matches("abx".as_bytes()))
    assert_true(cloned.matches("cdab".as_bytes()))
    var empty = pattern.with_prepared_caches(plan, 0)
    assert_true(empty.has_prepared_cache())
    var refused = False
    try:
        _ = empty.matches("ab".as_bytes())
    except issue:
        refused = issue.kind == SchemaIssueKind.memory_refused and Bool(
            issue.memory
        )
        if refused:
            assert_equal(issue.memory.value().code, MemoryError.NoSlot)
    assert_true(refused)
    var tiny = CheckedPattern.new("a+", PatternPolicy(16384, 16, 1), memory)
    var no_cache = tiny.with_prepared_caches(plan, 0)
    var budget_first = False
    try:
        _ = no_cache.matches("aaaa".as_bytes())
    except issue:
        budget_first = issue.kind == SchemaIssueKind.pattern_budget
    assert_true(budget_first)
    var context = ParseContext(
        SchemaPolicy(parse_policy(), 32, 1024, 64, 1), memory
    )
    budget_first = False
    try:
        _ = empty.matches_in("ab".as_bytes(), context)
    except issue:
        budget_first = (
            issue.kind == SchemaIssueKind.resource_demand
            and issue.resource == SchemaResource.PatternSteps
        )
    assert_true(budget_first)


def main() raises:
    var memory = PreparedMemory(512, 32768)
    grammar(memory)
    limits(memory)
    shared_budget(memory)
    prepared_patterns(memory)
    leased_caches(memory)
    string_constraints(memory)


from effect.schema.constraints.pattern_backend import (
    CompiledPattern,
    PatternWarmup,
    PatternCache,
)
from effect.schema.pattern_cache import (
    prepare_pattern_caches,
    prepared_pattern_wrapper_demand,
)
from effect.schema.constraints.string import (
    StringConstraints,
    json_string_constraints,
    json_prepared_string_constraints,
)
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
)
from effect.schema.writer import PreparedJsonWriterPool, JsonWriterPolicy
from effect.schema.owned_writer import JsonWriter
from effect.encoding.bytes import PreparedBytePool, ByteBuffer


def leased_caches(memory: PreparedMemory) raises:
    var program = CompiledPattern.compile("a+", selected_policy(), memory)
    var plan = MemoryPlan(1048576)
    var wrappers = prepared_pattern_wrapper_demand(program, 1)
    assert_equal(wrappers.cache_payload_bytes, wrappers.cache.size())
    assert_equal(
        wrappers.peak_payload_bytes(),
        wrappers.program.size()
        + wrappers.warmup.size()
        + wrappers.cache.size(),
    )
    var service = prepare_pattern_caches(plan, program, 1, memory)
    var aliases = service.try_clone()
    var lease = service.checkout()
    var address = Int(Pointer(to=lease.value()))
    assert_true(program.search_with(lease.value(), "aaa".as_bytes()))
    var refused = False
    try:
        _ = aliases.checkout()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    _ = lease^
    var reused = aliases.checkout()
    assert_equal(Int(Pointer(to=reused.value())), address)
    assert_true(not program.search_with(reused.value(), "bbb".as_bytes()))
    assert_true(program.search_with(reused.value(), "aa".as_bytes()))


struct PatternDocuments:
    pass


struct PatternBytes:
    pass


def string_constraints(memory: PreparedMemory) raises:
    var parser = PreparedJsonParserPool(
        Region[PatternDocuments](RegionKey[PatternDocuments](), 32, 256),
        PreparedMemory(96, 8192),
        memory,
        PreparedJsonParserCapacity(64, 2048, 16),
    )
    var bytes = PreparedBytePool(
        Region[PatternBytes](
            RegionKey[PatternBytes](), 64, size_of[ByteBuffer]()
        ),
        PreparedMemory(64, 2048),
        memory,
        2048,
    )
    var writers = PreparedJsonWriterPool(bytes, PreparedMemory(8, 2048), 16)
    parser = parser^.with_writers(writers.try_clone())
    var policy = parse_policy()
    var context = ParseContext(policy, bytes, memory)
    var pattern = CheckedPattern.new("^a+$", selected_policy(), memory)
    var definition = StringConstraints[CheckedPattern](
        1, 8, Optional(pattern.try_clone()), False
    )
    var ordinary = json_string_constraints(definition^, memory)
    var input = parser.parse('"aa"'.as_bytes(), context)
    var value = ordinary.decode(input, context)
    assert_true(value.as_str() == "aa")
    var encoded = ordinary.encode(value, context)
    assert_true(ordinary.decode(encoded, context).as_str() == "aa")
    ordinary.validate(value, context)
    var writer = JsonWriter.new(JsonWriterPolicy(1024, 16), memory)
    ordinary.write_json_ref(value, writer)
    _ = writer^.finish()
    var mismatch = parser.parse('"ab"'.as_bytes(), context)
    var rejected = False
    try:
        _ = ordinary.decode(mismatch, context)
    except issue:
        rejected = issue.kind == SchemaIssueKind.pattern
    assert_true(rejected)
    var unprepared = StringConstraints[CheckedPattern](
        1, 8, Optional(pattern.try_clone()), False
    )
    rejected = False
    try:
        _ = json_prepared_string_constraints(unprepared^, parser, writers)
    except issue:
        rejected = issue.kind == SchemaIssueKind.memory_refused and Bool(
            issue.memory
        )
        if rejected:
            assert_equal(
                issue.memory.value().code, MemoryError.UnsupportedRunContract
            )
    assert_true(rejected)
    var plan = MemoryPlan(1048576)
    var prepared_pattern = pattern.with_prepared_caches(plan, 1, memory)
    var prepared_definition = StringConstraints[CheckedPattern](
        1, 8, Optional(prepared_pattern^), False
    )
    var prepared = json_prepared_string_constraints(
        prepared_definition^, parser, writers
    )
    var retained = prepared.decode(input, context)
    assert_true(StringSpan(unsafe_from_utf8=retained.as_span()) == "aa")
    var prepared_encoded = prepared.encode(retained, context)
    _ = prepared.decode(prepared_encoded, context)
    prepared.validate(retained, context)
    var direct = JsonWriter.new(JsonWriterPolicy(1024, 16), memory)
    prepared.write_json_ref(retained, direct)
    _ = direct^.finish()
    var absent_pattern = pattern.with_prepared_caches(plan, 0)
    var absent_definition = StringConstraints[CheckedPattern](
        1, 8, Optional(absent_pattern^), False
    )
    var absent = json_prepared_string_constraints(
        absent_definition^, parser, writers
    )
    rejected = False
    try:
        _ = absent.decode(input, context)
    except issue:
        rejected = issue.kind == SchemaIssueKind.memory_refused and Bool(
            issue.memory
        )
        if rejected:
            assert_equal(issue.memory.value().code, MemoryError.NoSlot)
    assert_true(rejected)
    var bounded = ParseContext(SchemaPolicy(policy, 32, 1024, 64, 1), memory)
    rejected = False
    try:
        _ = ordinary.decode(input, bounded)
    except issue:
        rejected = (
            issue.kind == SchemaIssueKind.resource_demand
            and issue.resource == SchemaResource.PatternSteps
        )
    assert_true(rejected)
