"""Admitted shared invocation counters and independently loaned immutable paths."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..encoding.bytes import PreparedBytePool, SharedPreparedBytes
from ..memory.buffer import PreparedValues
from ..memory.storage import (
    MemoryError,
    PreparedMemory,
    SharedSlot,
    SlotPool,
    _checked_add,
)
from .issue import SchemaIssue, SchemaIssueKind, IssueSegment
from .validation_pool import PreparedJsonValidationPool
from .issue_memory import PreparedIssueMemory


struct _ContextGate[T: Movable & Deinitable, origin: ImmOrigin]:
    var owner: Pointer[SharedSlot[Self.T], Self.origin]
    var lock: BlockingScopedLock[origin=MutUnsafeUntrackedOrigin]

    def __init__(
        out self,
        owner: Pointer[SharedSlot[Self.T], Self.origin],
        gate: Pointer[BlockingSpinLock, MutUnsafeUntrackedOrigin],
    ):
        self.owner = owner
        self.lock = BlockingScopedLock(gate)

    def __enter__(mut self):
        self.lock.__enter__()

    def __exit__(mut self):
        self.lock.__exit__()
        _ = self.owner[]


struct _ContextCounts(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var nodes: Int
    var pattern: UInt
    var issues: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Fixed stock lock plus three scalar counters.

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.nodes = 0
        self.pattern = 0
        self.issues = 0

    def reset(mut self):
        self.nodes = 0
        self.pattern = 0
        self.issues = 0


struct _ContextPath(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var _unsafe_loans: Int
    var _unsafe_values: PreparedValues[IssueSegment]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[IssueSegment]()

    def __init__(out self, var values: PreparedValues[IssueSegment]):
        self.gate = BlockingSpinLock()
        self._unsafe_loans = 0
        self._unsafe_values = values^


struct _ContextPathRef(Movable):
    var _unsafe_owner: SharedSlot[_ContextPath]

    def __init__(out self, *, var unsafe_owner: SharedSlot[_ContextPath]):
        self._unsafe_owner = unsafe_owner^

    def try_clone(self) raises MemoryError -> Self:
        var alias = self._unsafe_owner.try_clone()
        var pointer = self._unsafe_owner._unsafe_mut_pointer()
        var lock = _ContextGate(
            Pointer(to=self._unsafe_owner), Pointer(to=pointer[].gate)
        )
        with lock:
            if pointer[]._unsafe_loans == Int.max:
                raise MemoryError(MemoryError.ArithmeticOverflow)
            pointer[]._unsafe_loans += 1
        return Self(unsafe_owner=alias^)

    def __deinit__(deinit self):
        var pointer = self._unsafe_owner._unsafe_mut_pointer()
        var last: Bool
        var lock = _ContextGate(
            Pointer(to=self._unsafe_owner), Pointer(to=pointer[].gate)
        )
        with lock:
            pointer[]._unsafe_loans -= 1
            last = pointer[]._unsafe_loans == 0
        if last:
            # This final loan still owns the occupied cell, so no checkout can
            # reuse it while its retained segment owners retire outside the gate.
            ref path = pointer[]
            try:
                path._unsafe_values.truncate(0)
            except:
                pass
        _ = self._unsafe_owner^

    def count(self) -> Int:
        return len(self._unsafe_owner.value()._unsafe_values)

    def at(self, index: Int) raises MemoryError -> ref[self] IssueSegment:
        ref value = self._unsafe_owner.value()._unsafe_values.get(index)
        return Pointer[IssueSegment, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=value))
        )[]


@fieldwise_init
struct _ContextStorage(Movable):
    var roots: SlotPool[_ContextCounts]
    var paths: SlotPool[_ContextPath]
    var issues: Optional[PreparedBytePool]
    var segments: Int
    var json_validation: Optional[PreparedJsonValidationPool]
    var issue_memory: Optional[PreparedIssueMemory]
    var memory: Optional[PreparedMemory]

    def try_clone(self) raises MemoryError -> Self:
        var validation: Optional[PreparedJsonValidationPool] = None
        var issues: Optional[PreparedIssueMemory] = None
        var text: Optional[PreparedBytePool] = None
        var memory: Optional[PreparedMemory] = None
        if self.json_validation:
            validation = self.json_validation.value().try_clone()
        if self.issue_memory:
            issues = self.issue_memory.value().try_clone()
        if self.issues:
            text = self.issues.value().try_clone()
        if self.memory:
            memory = self.memory.value().try_clone()
        return Self(
            self.roots.try_clone(),
            self.paths.try_clone(),
            text^,
            self.segments,
            validation^,
            issues^,
            memory^,
        )

    def root(self) raises MemoryError -> SharedSlot[_ContextCounts]:
        var lease = self.roots.try_checkout()
        lease.value().reset()
        return lease^.share()

    def path(
        self,
        parent: Optional[_ContextPathRef],
        var segment: Optional[IssueSegment],
    ) raises MemoryError -> _ContextPathRef:
        var required = Int(Bool(segment))
        if parent:
            required = _checked_add(parent.value().count(), required)
        if required > self.segments:
            raise MemoryError(
                MemoryError.ValueTooLarge, required, self.segments
            )
        var lease = self.paths.try_checkout()
        ref path = lease.value()
        path._unsafe_values.truncate(0)
        try:
            if parent:
                for index in range(parent.value().count()):
                    path._unsafe_values.append(
                        parent.value().at(index).try_clone()
                    )
            if segment:
                path._unsafe_values.append(segment.take())
        except error:
            try:
                path._unsafe_values.truncate(0)
            except:
                pass
            raise error^
        path._unsafe_loans = 1
        return _ContextPathRef(unsafe_owner=lease^.share())
