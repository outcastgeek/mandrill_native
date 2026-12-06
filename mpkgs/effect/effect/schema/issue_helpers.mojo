"""Public diagnostic adapters retain the selected text and path owners."""
from .context import ParseContext
from .issue import SchemaIssue, SchemaIssueKind, IssueSegment
from .issue_memory import PreparedIssueMemory, selected_issue_at
from .issue_text import PreparedDiagnosticText, PreparedDiagnosticTextBuilder
from std.collections.string import StringSpan
from .validation_pool import physical_cause
from ..memory.storage import PreparedMemory, MemoryError


def format_diagnostic_text(
    memory: Optional[PreparedIssueMemory], value: Some[Writable]
) raises SchemaIssue -> PreparedDiagnosticText:
    if not memory:
        raise SchemaIssue.backing(
            MemoryError(MemoryError.UnsupportedRunContract)
        )
    var builder: PreparedDiagnosticTextBuilder
    try:
        builder = memory.value().reserve_text()
    except error:
        raise SchemaIssue.backing(error)
    try:
        builder.write_format(value)
        return builder^.finish()
    except error:
        var backing = error.memory_error()
        if backing:
            raise SchemaIssue.backing(backing.value())
        raise SchemaIssue(SchemaIssueKind.invalid_definition)


def _unknown(
    memory: Optional[PreparedIssueMemory], name: StringSpan
) -> SchemaIssue:
    try:
        var text = format_diagnostic_text(memory, name)
        var issue = SchemaIssue(SchemaIssueKind.unknown_field)
        issue.detail = IssueSegment.diagnostic_text(0, text^.into_bytes())
        return issue^
    except issue:
        return issue^


def prepared_unknown_field(
    context: Optional[ParseContext],
    fallback: Optional[PreparedIssueMemory],
    name: StringSpan,
) -> SchemaIssue:
    if (
        context
        and context.value()._storage
        and context.value()._storage.value().issue_memory
    ):
        return _unknown(context.value()._storage.value().issue_memory, name)
    return _unknown(fallback, name)


def _at_owned(
    memory: PreparedMemory, var issue: SchemaIssue, var segment: IssueSegment
) -> SchemaIssue:
    try:
        issue.prepend_owned(segment^, memory)
        return issue^
    except error:
        if physical_cause(issue):
            return issue^
        return SchemaIssue.backing(error)


def prepared_issue_at(
    context: Optional[ParseContext],
    var issue: SchemaIssue,
    var segment: IssueSegment,
    fallback: Optional[PreparedMemory] = None,
) -> SchemaIssue:
    if context:
        if context.value()._storage:
            return selected_issue_at(
                context.value()._storage.value().issue_memory, issue^, segment^
            )
        if context.value()._ordinary_memory:
            return _at_owned(
                context.value()._ordinary_memory.value(), issue^, segment^
            )
    if fallback:
        return _at_owned(fallback.value(), issue^, segment^)
    if physical_cause(issue):
        return issue^
    return SchemaIssue.backing(MemoryError(MemoryError.UnsupportedRunContract))
