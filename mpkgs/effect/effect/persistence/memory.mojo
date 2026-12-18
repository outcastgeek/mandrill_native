"""A physically admitted volatile key/value index with retained immutable bytes.

This provider implements logical KV/CAS contracts, not physical durability.
"""
from std.utils.lock import BlockingSpinLock
from .types import (
    StoreError,
    StoreRevision,
    StoredValue,
    StoreEntry,
    StoreRead,
    StoreRequest,
    StoreResponse,
    CompareExchangeRequest,
    CompareExchange,
)
from .store import ConditionalKeyValueStore
from .batch import _Batch, StoreBatch, LegacyBatchReadItem
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError
from ..runtime.poll import PendingOperation, RunContext
from ..encoding.bytes import SharedPreparedBytes
from ..time.duration import UtcMillis


@fieldwise_init
struct _Record(Movable, UnsafeAuditedCapture):
    var key: SharedPreparedBytes
    var entry: StoreEntry

    def _take_parts(deinit self) -> Tuple[SharedPreparedBytes, StoreEntry]:
        return self.key^, self.entry^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()
        require_owned_capture[StoreEntry]()


struct _State[capacity: Int](Movable, UnsafeAuditedCapture):
    var lock: BlockingSpinLock
    var rows: Array[Optional[_Record], Self.capacity]
    var revision: UInt64

    def __init__(out self):
        comptime assert (
            Self.capacity > 0
        ), "store index capacity must be positive"
        self.lock = BlockingSpinLock()
        self.rows = Array[Optional[_Record], Self.capacity]()
        self.revision = 0

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Record]()


struct _Gate[capacity: Int, origin: ImmOrigin](Movable):
    var state: Pointer[_State[Self.capacity], MutUnsafeUntrackedOrigin]
    var owner: ImmPointer[SharedSlot[_State[Self.capacity]], Self.origin]
    var token: Int

    def __init__(
        out self,
        owner: ImmPointer[SharedSlot[_State[Self.capacity]], Self.origin],
    ):
        self.owner = owner
        self.state = owner[]._unsafe_mut_pointer()
        var marker = 0
        self.token = Int(Pointer(to=marker)) | 1
        self.state[].lock.lock(self.token)

    def __deinit__(deinit self):
        _ = self.state[].lock.unlock(self.token)
        _ = self.owner[]._unsafe_index


def _equal(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    if len(left) != len(right):
        return False
    for index in range(len(left)):
        if left[index] != right[index]:
            return False
    return True


def _find[
    capacity: Int
](state: _State[capacity], key: SharedPreparedBytes) -> Int:
    for index in range(capacity):
        if case .some(record) = state.rows[index]:
            if _equal(record.key.as_span(), key.as_span()):
                return index
    return -1


def _vacant[capacity: Int](state: _State[capacity]) -> Int:
    for index in range(capacity):
        if not state.rows[index]:
            return index
    return -1


def _next_revision[
    capacity: Int
](mut state: _State[capacity]) raises StoreError -> StoreRevision:
    if state.revision == UInt64.max:
        raise StoreError(StoreError.RevisionOverflow)
    var next = state.revision + 1
    var revision = StoreRevision(next)
    state.revision = next
    return revision


def _execute[
    capacity: Int
](
    owner: SharedSlot[_State[capacity]], var request: StoreRequest
) raises StoreError -> StoreResponse[StoreError]:
    var gate = _Gate(Pointer(to=owner))
    var state = gate.state
    if request.command == StoreRequest.CleanupExpired:
        var retired = Array[Optional[_Record], capacity]()
        var count = 0
        for index in range(capacity):
            if case .some(record) = state[].rows[index]:
                if record.entry.value.expired(request.now):
                    retired[index] = state[].rows[index].take()
                    count += 1
        _ = gate^
        _ = retired^
        return StoreResponse(StoreResponse.Cleaned, count=count)
    if not request.key:
        raise StoreError(StoreError.InvalidRequest)
    var index = _find(state[], request.key.value())
    if request.command == StoreRequest.Get:
        if index < 0:
            return StoreResponse(StoreResponse.Read, StoreRead.missing())
        var entry: StoreEntry
        try:
            entry = state[].rows[index].value().entry.try_clone()
        except error:
            raise StoreError.memory(error)
        var read: StoreRead
        if entry.value.expired(request.now):
            read = StoreRead.expired(entry^)
        else:
            read = StoreRead.found(entry^)
        _ = gate^
        return StoreResponse(StoreResponse.Read, read^)
    if request.command == StoreRequest.Remove:
        var removed: Optional[_Record] = None
        if index >= 0 and state[].rows[index]:
            removed = state[].rows[index].take()
        _ = gate^
        if removed:
            var record = removed.take()
            var key, entry = record^._take_parts()
            _ = key^
            return StoreResponse(StoreResponse.Removed, removed=entry^)
        return StoreResponse(StoreResponse.Removed)
    if request.command != StoreRequest.Put or not request.value:
        raise StoreError(StoreError.InvalidRequest)
    if index < 0:
        index = _vacant(state[])
        if index < 0:
            raise StoreError(StoreError.CapacityExceeded)
    var revision = _next_revision(state[])
    var previous: Optional[_Record] = None
    if state[].rows[index]:
        previous = state[].rows[index].take()
    state[].rows[index] = _Record(
        request.key.take(), StoreEntry(request.value.take(), revision)
    )
    _ = gate^
    _ = previous^
    return StoreResponse(StoreResponse.Written, revision=revision)


def _compare_exchange[
    capacity: Int
](
    owner: SharedSlot[_State[capacity]], var request: CompareExchangeRequest
) raises StoreError -> StoreResponse[StoreError]:
    var key, expected, replacement = request^._take_parts()
    var gate = _Gate(Pointer(to=owner))
    var state = gate.state
    var index = _find(state[], key)
    var actual: Optional[StoreRevision] = None
    if index >= 0:
        actual = state[].rows[index].value().entry.revision
    var matches = Bool(actual) == Bool(expected)
    if matches and actual:
        matches = actual.value() == expected.value()
    if not matches:
        _ = gate^
        return StoreResponse(
            StoreResponse.Conditional,
            conditional=CompareExchange.conflict(actual.copy()),
        )
    if replacement and index < 0:
        index = _vacant(state[])
        if index < 0:
            raise StoreError(StoreError.CapacityExceeded)
    var revision = _next_revision(state[])
    var previous: Optional[_Record] = None
    if index >= 0 and state[].rows[index]:
        previous = state[].rows[index].take()
    if replacement:
        state[].rows[index] = _Record(
            key^, StoreEntry(replacement.take(), revision)
        )
    _ = gate^
    _ = previous^
    return StoreResponse(
        StoreResponse.Conditional,
        conditional=CompareExchange.written_at(revision),
    )


@fieldwise_init
struct LegacyMemoryStoreOperation[capacity: Int](
    PendingOperation, UnsafeAuditedCapture
):
    """Fixed-capacity store polling; failures use the legacy StoreError role."""

    comptime A = StoreResponse[StoreError]
    comptime E = FailureReason[StoreError]
    var state: SharedSlot[_State[Self.capacity]]
    var request: Optional[StoreRequest]
    var conditional: Optional[CompareExchangeRequest]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[StoreRequest]()
        require_owned_capture[CompareExchangeRequest]()
        require_owned_capture[_State[Self.capacity]]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[StoreResponse[StoreError], Self.E]]:
        if self.done:
            return None
        self.done = True
        if context.interrupted():
            return Outcome[StoreResponse[StoreError], Self.E].failure(
                Self.E.interrupted()
            )
        try:
            if self.conditional:
                return Outcome[StoreResponse[StoreError], Self.E].success(
                    _compare_exchange(self.state, self.conditional.take())
                )
            if self.request:
                return Outcome[StoreResponse[StoreError], Self.E].success(
                    _execute(self.state, self.request.take())
                )
            return Outcome[StoreResponse[StoreError], Self.E].failure(
                Self.E.expected(StoreError(StoreError.InputConsumed))
            )
        except error:
            return Outcome[StoreResponse[StoreError], Self.E].failure(
                Self.E.expected(error^)
            )


struct LegacyPreparedMemoryKeyValueStore[capacity: Int](
    ConditionalKeyValueStore, UnsafeAuditedCapture
):
    """Fixed index retaining caller bytes, distinct from the pooled prepared store.
    """

    comptime Error = StoreError
    comptime Operation = LegacyMemoryStoreOperation[Self.capacity]
    var _state: SharedSlot[_State[Self.capacity]]

    def __init__(out self, var state: SharedSlot[_State[Self.capacity]]):
        self._state = state^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_State[Self.capacity]]()

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(
            memory.reserve[_State[Self.capacity]]()
            .initialize(_State[Self.capacity]())
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def get_many[
        limit: Int
    ](
        self,
        keys: Span[mut=False, SharedPreparedBytes, _],
        now: UtcMillis,
        output: PreparedMemory,
    ) raises MemoryError -> StoreBatch[limit]:
        """One snapshot; outer physical refusal publishes no partial batch."""
        if len(keys) > limit:
            raise MemoryError(MemoryError.ValueTooLarge, len(keys), limit)
        var slot = output.reserve[_Batch[limit]]()
        var staged = _Batch[limit]()
        var gate = _Gate(Pointer(to=self._state))
        for offset in range(len(keys)):
            var key = keys[offset].try_clone()
            var index = _find(gate.state[], key)
            var read = StoreRead.missing()
            if index >= 0:
                var entry = gate.state[].rows[index].value().entry.try_clone()
                if entry.value.expired(now):
                    read = StoreRead.expired(entry^)
                else:
                    read = StoreRead.found(entry^)
            staged.items[offset] = LegacyBatchReadItem(key^, read^)
            staged.count += 1
        _ = gate^
        return StoreBatch[limit](slot^.initialize(staged^))

    def start(
        self, var request: StoreRequest
    ) raises MemoryError -> Self.Operation:
        return Self.Operation(self._state.try_clone(), request^, None, False)

    def start_compare_exchange(
        self, var request: CompareExchangeRequest
    ) raises MemoryError -> Self.Operation:
        return Self.Operation(self._state.try_clone(), None, request^, False)


# The ordinary runtime-capacity provider is independent of the legacy fixed
# prepared prototype above; both retain the caller's selected memory authority.
from .memory_store.ordinary import MemoryKeyValueStore

# Compatibility names retain the fixed-capacity provider identity.
comptime PreparedMemoryKeyValueStore = LegacyPreparedMemoryKeyValueStore
comptime MemoryStoreOperation = LegacyMemoryStoreOperation
