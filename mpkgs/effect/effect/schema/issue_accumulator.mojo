"""Issue arrays admitted before record/field callbacks, with terminal policy."""
from std.sys import size_of
from .issue import SchemaIssue, SchemaIssueKind
from .context import ParsePolicy
from .prepared_array import PreparedJsonArrayPool, PreparedJsonArrayBuilder
from .validation_pool import PreparedJsonValidationPool, physical_cause
from ..memory.storage import MemoryError, _checked_mul


@fieldwise_init
struct PreparedIssueAccumulator(Movable):
    var _issues: PreparedJsonArrayBuilder[SchemaIssue]
    var _validation: PreparedJsonValidationPool
    var _policy: ParsePolicy
    var _nodes: Int
    var _stopped: Bool
    var _terminal: Bool
    var _fatal: Optional[SchemaIssue]

    @staticmethod
    def admit(
        pool: PreparedJsonArrayPool[SchemaIssue],
        validation: PreparedJsonValidationPool,
        policy: ParsePolicy,
    ) raises MemoryError -> Self:
        var issues = pool.reserve_shared()
        if issues.capacity() < policy.limits.issues:
            raise MemoryError(
                MemoryError.ValueTooLarge,
                _checked_mul(policy.limits.issues, size_of[SchemaIssue]()),
                _checked_mul(issues.capacity(), size_of[SchemaIssue]()),
            )
        return Self(
            issues^, validation.try_clone(), policy, 0, False, False, None
        )

    def is_stopped(self) -> Bool:
        return self._stopped

    def unknown_stopped(self) -> Bool:
        return self._terminal

    def require_entries(self, required: Int) raises MemoryError:
        if required < 0:
            raise MemoryError(MemoryError.InvalidRange)
        if required > self._issues.capacity():
            raise MemoryError(
                MemoryError.ValueTooLarge,
                _checked_mul(required, size_of[SchemaIssue]()),
                _checked_mul(self._issues.capacity(), size_of[SchemaIssue]()),
            )

    def begin_fields(mut self):
        if not self._terminal:
            self._stopped = False

    def record_unknown(mut self, var issue: SchemaIssue) raises SchemaIssue:
        self.begin_fields()
        self.record(issue^)

    def _append(mut self, var issue: SchemaIssue) raises SchemaIssue:
        var result = self._issues.try_push(issue^)
        try:
            _ = result^.take()
        except refused:
            raise refused^

    def record(mut self, var issue: SchemaIssue) raises SchemaIssue:
        if self._stopped:
            raise issue^
        var direct = physical_cause(issue)
        if direct:
            self._append(issue^)
            self._fatal = direct^
            self._stopped = True
            self._terminal = True
            return
        var count = 0
        var resource = False
        var fatal: Optional[SchemaIssue] = None
        try:
            var scan = self._validation.scan_issue(issue)
            count = scan.count
            resource = scan.resource
            if scan.physical:
                fatal = scan.physical.take()
        except failure:
            fatal = failure^
        if fatal:
            self._append(issue^)
            self._fatal = fatal^
            self._stopped = True
            self._terminal = True
            return
        var nodes = (
            Int.max if count > Int.max - self._nodes else self._nodes + count
        )
        var wrapper = Int(not self._issues.is_empty())
        if nodes > self._policy.limits.issues - wrapper:
            self._issues.clear()
            self._append(SchemaIssue(SchemaIssueKind.issue_limit))
            self._nodes = 1
            self._stopped = True
            self._terminal = True
            return
        self._append(issue^)
        self._nodes = nodes
        self._terminal = not self._policy.errors.accumulate or resource
        self._stopped = self._terminal or nodes >= self._policy.limits.issues

    def finish(deinit self) -> Optional[SchemaIssue]:
        if self._fatal:
            var fatal = self._fatal.take()
            fatal.with_prepared_children(self._issues^.publish())
            return fatal^
        if len(self._issues) == 0:
            return None
        if len(self._issues) == 1:
            return self._issues.remove_first()
        var issue = SchemaIssue(SchemaIssueKind.multiple)
        issue.with_prepared_children(self._issues^.publish())
        return issue^
