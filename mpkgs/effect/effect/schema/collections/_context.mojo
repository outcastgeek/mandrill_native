"""Collection child scopes retain the canonical invocation and issue services."""
from ..context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from ..issue import SchemaIssue, IssueSegment


def unbounded_policy() raises SchemaIssue -> ParsePolicy:
    return ParsePolicy(
        ParseLimits(Int.max, Int.max, Int.max, Int.max, Int.max),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )


def child_at(
    context: Optional[ParseContext], index: Int
) raises SchemaIssue -> Optional[ParseContext]:
    if context:
        return context.value().child(IssueSegment.index(index))
    return None


def retain_context(
    context: ParseContext,
) raises SchemaIssue -> Optional[ParseContext]:
    try:
        return context.try_clone()
    except error:
        raise SchemaIssue.backing(error)


def json_policy(
    context: Optional[ParseContext], fallback: ParsePolicy
) -> ParsePolicy:
    if not context:
        return fallback
    var policy = context.value().policy
    if context.value()._schema_policy:
        policy.limits.depth = context.value()._schema_policy.value().json_depth
    return policy


def descended(
    context: Optional[ParseContext],
) raises SchemaIssue -> Optional[ParseContext]:
    if context:
        return context.value().descend()
    return None
