"""Full Unicode patterns with caller-selected storage and prepared search caches.

The ordinary constraint owns decoded text independently of its JSON document.
Prepared caches are provisioned once and reused by the same checked pattern.
"""
from effect.schema.constraints.checked_pattern import CheckedPattern
from effect.schema.constraints.pattern_policy import PatternPolicy
from effect.schema.constraints.string import (
    StringConstraints,
    json_string_constraints,
)
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.json import JsonParser
from effect.schema.owned_writer import JsonWriter
from effect.schema.writer_state import JsonWriterPolicy
from effect.memory.storage import PreparedMemory, MemoryPlan


def main() raises:
    var memory = PreparedMemory(256, 16384)
    var policy = ParsePolicy(
        ParseLimits(4096, 16, 256, 16, 8),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var pattern = CheckedPattern.new(
        "(?i)^(?P<team>[\\p{Greek}\\p{Latin}]+)-(?:dev|ops){1,2}$",
        PatternPolicy(1024 * 1024, 64, 1024 * 1024),
        memory,
    )
    # The same full engine handles Unicode properties, captures, flags,
    # alternation and bounded repetition; no application-side regex parser.
    var matches = pattern.matches("Δelta-DEV".as_bytes())
    print("Ordinary search: ", matches)
    var plan = MemoryPlan(16 * 1024 * 1024)
    var demand = pattern.prepared_cache_demand(2)
    _ = demand^
    var prepared = pattern.with_prepared_caches(plan, 2)
    var context = ParseContext(policy, memory)
    print(
        "Prepared search: ",
        prepared.matches_in("Δelta-OPS".as_bytes(), context),
    )

    var constraints = StringConstraints[CheckedPattern](
        1, 64, prepared.try_clone(), False
    )
    var codec = json_string_constraints(constraints^, memory)
    var parser = JsonParser(memory)
    var input = parser.parse('"Δelta-dev"'.as_bytes(), policy)
    var team = codec.decode(input, context)
    _ = input^
    # team retains its selected ordinary text owner after input is dropped.
    codec.validate(team, context)
    var writer = JsonWriter.new(JsonWriterPolicy(4096, 16), memory)
    codec.write_json_ref(team, writer)
    var output = writer^.finish()
    print("Encoded bytes: ", len(output))
