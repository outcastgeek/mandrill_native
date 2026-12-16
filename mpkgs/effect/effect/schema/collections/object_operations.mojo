"""Actual object entry inventories and canonical outside-gate operation rows."""
from .operations import SequenceRunState
from .operation import OperationPool, OperationHandle
from ..records.object_values import PreparedObjectEntry
from ..json import PreparedJsonString
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue
from ..owned_writer import JsonWriter
from ..prepared_array import (
    PreparedJsonArray,
    PreparedJsonArrayBuilder,
    PreparedJsonArrayPool,
)
from ..validation_pool import PreparedJsonValidationPool
from ..issue_memory import PreparedIssueMemory
from ...memory.storage import MemoryError
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct ObjectRunState[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    W: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var body: SequenceRunState[
        PreparedObjectEntry[Self.A],
        PreparedJsonArray[PreparedObjectEntry[Self.Encoded]],
        Self.W,
    ]
    var name: Optional[PreparedJsonString]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.Encoded]()
        require_owned_capture[Self.W]()

    def __init__(
        out self,
        var fields: Optional[
            PreparedJsonArray[PreparedObjectEntry[Self.Encoded]]
        ],
        var values: Optional[PreparedJsonArray[PreparedObjectEntry[Self.A]]],
        var assembly: Optional[Self.W],
        var writer: Optional[JsonWriter],
        var errors: Optional[PreparedJsonArrayBuilder[SchemaIssue]],
        var context: Optional[ParseContext],
        policy: ParsePolicy,
        count: Int,
        direction: Int,
    ) raises SchemaIssue:
        self.body = SequenceRunState[
            PreparedObjectEntry[Self.A],
            PreparedJsonArray[PreparedObjectEntry[Self.Encoded]],
            Self.W,
        ](
            fields^,
            values^,
            assembly^,
            writer^,
            errors^,
            context^,
            policy,
            count,
            direction,
        )
        self.name = None

    def more(self) -> Bool:
        return self.body.more()

    def begin_child(mut self) raises SchemaIssue -> Int:
        return self.body.begin_child()

    def record_failure(
        mut self, var issue: SchemaIssue, validation: PreparedJsonValidationPool
    ) raises SchemaIssue:
        self.body.record_failure(issue^, validation)

    def finish_errors(
        mut self, validation: PreparedJsonValidationPool
    ) raises SchemaIssue:
        self.body.finish_errors(validation)


comptime PreparedObjectOperationPool[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    W: Movable & Deinitable,
] = OperationPool[ObjectRunState[A, Encoded, W]]
comptime ObjectRunHandle[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    W: Movable & Deinitable,
] = OperationHandle[ObjectRunState[A, Encoded, W]]


@fieldwise_init
struct PreparedObjectOperationCapacity(ImplicitlyCopyable):
    var operations: Int

    def demand[
        A: Movable & Deinitable,
        Encoded: Movable & Deinitable,
        W: Movable & Deinitable,
    ](self) raises MemoryError -> Int:
        return PreparedObjectOperationPool[A, Encoded, W].storage_bytes(
            self.operations
        )


@fieldwise_init
struct PreparedObjectCodecResources[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    W: Movable & Deinitable,
](Movable):
    var entries: PreparedJsonArrayPool[PreparedObjectEntry[Self.A]]
    var fields: PreparedJsonArrayPool[PreparedObjectEntry[Self.Encoded]]
    var operations: PreparedObjectOperationPool[Self.A, Self.Encoded, Self.W]
    var issues: PreparedIssueMemory
    var validation: PreparedJsonValidationPool

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.entries.try_clone(),
            self.fields.try_clone(),
            self.operations.try_clone(),
            self.issues.try_clone(),
            self.validation.try_clone(),
        )
