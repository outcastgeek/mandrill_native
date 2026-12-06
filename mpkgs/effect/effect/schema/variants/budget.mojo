"""Alternative-family adapter over the canonical invocation issue counters."""
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind
from ..validation_pool import PreparedJsonValidationPool, IssueScan, _resource


struct Budget(Movable):
    var _context: Optional[ParseContext]
    var _spent: Int
    var _maximum: Int

    def __init__(
        out self, *, var context: Optional[ParseContext], maximum: Int
    ):
        self._context = context^
        self._spent = 0
        self._maximum = maximum

    @staticmethod
    def new(
        context: Optional[ParseContext], policy: ParsePolicy
    ) raises SchemaIssue -> Self:
        var selected: Optional[ParseContext] = None
        if context:
            try:
                selected = context.value().try_clone()
            except error:
                raise SchemaIssue.backing(error)
        return Self(context=selected^, maximum=policy.limits.issues)

    def used(self) -> Int:
        if self._context:
            return self._context.value().issue_used()
        return self._spent

    def available(self) raises SchemaIssue:
        if self._context:
            self._context.value().issue_available()
            return
        if self._spent >= self._maximum:
            raise SchemaIssue(SchemaIssueKind.issue_limit)

    def record(mut self, before: Int, count: Int) raises SchemaIssue:
        if self._context:
            self._context.value().record_precounted(before, count)
            return
        if before < 0 or count < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var additional = max(0, count - max(0, self._spent - before))
        self._spent = (
            Int.max if additional
            > Int.max - self._spent else self._spent + additional
        )
        if self._spent > self._maximum:
            raise SchemaIssue(SchemaIssueKind.issue_limit)


def root_resource(issue: SchemaIssue) -> Bool:
    return _resource(issue)


def scan_issue(
    issue: SchemaIssue, validation: PreparedJsonValidationPool
) raises SchemaIssue -> IssueScan:
    return validation.scan_issue(issue)


def count_issue(
    issue: SchemaIssue, validation: PreparedJsonValidationPool
) raises SchemaIssue -> Int:
    return validation.count_issue(issue)
