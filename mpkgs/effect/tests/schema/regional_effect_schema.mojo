"""Deferred schema text retains selected regional bytes instead of native String."""
from std.collections.string import StringSpan
from effect.schema.codec_parts.effect_schema import as_effect_schema
from effect.schema.effect import into_effect
from effect.schema.scalar import json_i64
from effect.schema.context import (
    ParseLimits,
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.encoding.text import RegionalText
from effect.memory.storage import PreparedMemory
from effect.core.computation import HasMemory
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


struct Errors(FailurePolicy):
    comptime E = SchemaIssue

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> SchemaIssue:
        return SchemaIssue(SchemaIssueKind.memory_refused)

    def interruption(self) -> SchemaIssue:
        return SchemaIssue(201)

    def defect(self, var reason: Defect) -> SchemaIssue:
        return SchemaIssue(401)

    def provider_failure(self, reason: ProviderFailure) -> SchemaIssue:
        return SchemaIssue(301)

    def finalization(
        self, var reason: Finalization[SchemaIssue]
    ) -> SchemaIssue:
        return SchemaIssue(501)


def main() raises:
    var metadata = PreparedMemory(64, 4096)
    var construction = PreparedMemory(64, 4096)
    var text_memory = PreparedMemory(16, 256)
    var view = as_effect_schema(
        into_effect[_, Environment, Environment](json_i64(metadata))
    )
    var policy = ParsePolicy(
        ParseLimits(1024, 8, 64, 16, 8),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var original = String("42")
    var text = RegionalText.from_text(StringSpan(original), text_memory)
    _ = original^
    var pending = view.parse(text^, policy, construction)
    assert_true(text_memory.usage().active > 0)
    var env = Environment(PreparedMemory(64, 4096))
    assert_equal(pending.run(env, Errors()).take(), Int64(42))
    assert_equal(pending.run(env, Errors()).take(), Int64(42))
    _ = pending^
    assert_equal(text_memory.usage().active, 0)
    # The native String convenience path copies before constructing a deferred leaf.
    var compatibility = view.parse(String("17"), policy, construction)
    assert_equal(compatibility.run(env, Errors()).take(), Int64(17))
    _ = compatibility^
    var unavailable = Environment(PreparedMemory(0, 512))
    var refused = view.parse(String("31"), policy, construction)
    var failure = 0
    try:
        _ = refused.run(unavailable, Errors()).take()
    except issue:
        failure = issue.kind
    assert_equal(failure, SchemaIssueKind.memory_refused)
