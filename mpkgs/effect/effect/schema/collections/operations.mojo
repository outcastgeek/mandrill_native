"""Physical collection invocation rows; callbacks run outside the row gate."""
from std.sys import size_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind
from ..owned_writer import JsonWriter
from ..prepared_array import (
    PreparedJsonArray,
    PreparedJsonArrayBuilder,
    PreparedJsonArrayPool,
)
from ..validation_pool import PreparedJsonValidationPool
from ..issue_memory import PreparedIssueMemory
from ..variants.budget import Budget, root_resource, scan_issue, count_issue
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    Region,
    RegionKey,
    SlotPool,
    PoolLease,
    SharedSlot,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct SequenceRunState[
    A: Movable & Deinitable, I: Movable & Deinitable, W: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.I]()
        require_owned_capture[Self.W]()

    var input: Optional[Self.I]
    var values: Optional[PreparedJsonArray[Self.A]]
    var assembly: Optional[Self.W]
    var writer: Optional[JsonWriter]
    var errors: Optional[PreparedJsonArrayBuilder[SchemaIssue]]
    var context: Optional[ParseContext]
    var policy: ParsePolicy
    var budget: Budget
    var initial: Int
    var before: Int
    var index: Int
    var count: Int
    var stop: Optional[SchemaIssue]
    var direction: Int

    def __init__(
        out self,
        var input: Optional[Self.I],
        var values: Optional[PreparedJsonArray[Self.A]],
        var assembly: Optional[Self.W],
        var writer: Optional[JsonWriter],
        var errors: Optional[PreparedJsonArrayBuilder[SchemaIssue]],
        var context: Optional[ParseContext],
        policy: ParsePolicy,
        count: Int,
        direction: Int,
    ) raises SchemaIssue:
        self.budget = Budget.new(context, policy)
        self.initial = self.budget.used()
        self.input = input^
        self.values = values^
        self.assembly = assembly^
        self.writer = writer^
        self.errors = errors^
        self.context = context^
        self.policy = policy
        self.before = 0
        self.index = 0
        self.count = count
        self.stop = None
        self.direction = direction

    def more(self) -> Bool:
        return not self.stop and self.index < self.count

    def begin_child(mut self) raises SchemaIssue -> Int:
        if self.policy.errors.accumulate:
            self.budget.available()
        self.before = self.budget.used()
        return self.index

    def record_failure(
        mut self, var issue: SchemaIssue, validation: PreparedJsonValidationPool
    ) raises SchemaIssue:
        if not self.policy.errors.accumulate or root_resource(issue):
            self.stop = issue^
        else:
            var scan = scan_issue(issue, validation)
            if scan.resource:
                self.stop = issue^
            else:
                self.budget.record(self.before, scan.count)
                if not self.errors:
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                try:
                    self.errors.value().append(issue^)
                except error:
                    raise SchemaIssue.backing(error)
        self.index += 1

    def finish_errors(
        mut self, validation: PreparedJsonValidationPool
    ) raises SchemaIssue:
        if self.stop:
            raise self.stop.take()
        if self.errors and len(self.errors.value()):
            var errors = self.errors.take()
            var issue: SchemaIssue
            if len(errors) == 1:
                var first = errors.remove_first()
                issue = first.take()
            else:
                issue = SchemaIssue(SchemaIssueKind.multiple)
                issue.with_prepared_children(errors^.publish())
            var count = count_issue(issue, validation)
            self.budget.record(self.initial, count)
            raise issue^


from .operation import OperationPool, OperationHandle, StateAccess

comptime SequenceRunHandle[
    A: Movable & Deinitable, I: Movable & Deinitable, W: Movable & Deinitable
] = OperationHandle[SequenceRunState[A, I, W]]
comptime PreparedSequenceOperationPool[
    A: Movable & Deinitable, I: Movable & Deinitable, W: Movable & Deinitable
] = OperationPool[SequenceRunState[A, I, W]]


@fieldwise_init
struct PreparedSequenceOperationCapacity(ImplicitlyCopyable):
    var operations: Int

    def demand[
        A: Movable & Deinitable,
        I: Movable & Deinitable,
        W: Movable & Deinitable,
    ](self) raises MemoryError -> Int:
        return PreparedSequenceOperationPool[A, I, W].storage_bytes(
            self.operations
        )


@fieldwise_init
struct PreparedSequenceCodecResources[
    A: Movable & Deinitable, I: Movable & Deinitable, W: Movable & Deinitable
](Movable):
    var arrays: PreparedJsonArrayPool[Self.A]
    var operations: PreparedSequenceOperationPool[Self.A, Self.I, Self.W]
    var issues: PreparedIssueMemory
    var validation: PreparedJsonValidationPool

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.arrays.try_clone(),
            self.operations.try_clone(),
            self.issues.try_clone(),
            self.validation.try_clone(),
        )
