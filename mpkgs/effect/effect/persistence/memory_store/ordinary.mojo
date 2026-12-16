"""Ordinary volatile KV storage grows from R, with explicit logical capacity."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..types import (
    StoreCapacity,
    MemoryStoreError,
    StoreRevision,
    StoredValue,
    StoreEntry,
    StoreRead,
    StoreRequest,
    StoreResponse,
    CompareExchangeRequest,
    CompareExchange,
)
from ..store import ConditionalKeyValueStore
from ..types import BatchReadItem
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...memory.buffer import PreparedValues
from ...encoding.bytes import SharedPreparedBytes
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import HasMemory
from ...scope.layer import Layer
from ...scope.owner import ScopeOwner
from ...core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
)
from ...runtime.poll import PendingOperation, RunContext
from ...time.duration import UtcMillis


def _reserve_geometric[
    T: Movable & Deinitable
](
    mut values: PreparedValues[T], memory: PreparedMemory, required: Int
) raises MemoryError:
    if required < 0:
        raise MemoryError(MemoryError.InvalidRange)
    var cap = values.capacity()
    if required <= cap:
        return
    var doubled = cap * 2 if cap <= Int.max // 2 else required
    var target = max(required, doubled)
    if target > required:
        try:
            values.reserve_capacity(memory, target)
            return
        except:
            pass
    values.reserve_capacity(memory, required)


@fieldwise_init
struct _Record(Movable):
    var key: SharedPreparedBytes
    var entry: StoreEntry

    def into_parts(deinit self) -> Tuple[SharedPreparedBytes, StoreEntry]:
        return self.key^, self.entry^


struct _State(Movable):
    var gate: BlockingSpinLock
    var rows: PreparedValues[_Record]
    var revision: UInt64
    var capacity: StoreCapacity
    var memory: PreparedMemory

    def __init__(
        out self, capacity: StoreCapacity, memory: PreparedMemory
    ) raises MemoryError:
        self.gate = BlockingSpinLock()
        self.rows = PreparedValues[_Record]()
        self.revision = 0
        self.capacity = capacity
        self.memory = memory.try_clone()

    def find(self, key: SharedPreparedBytes) -> Int:
        for index in range(len(self.rows)):
            var left = self.rows.as_span()[index].key.as_span()
            var right = key.as_span()
            if len(left) != len(right):
                continue
            var equal = True
            for offset in range(len(left)):
                if left[offset] != right[offset]:
                    equal = False
                    break
            if equal:
                return index
        return -1

    def fits(self, index: Int) -> Bool:
        return (
            index >= 0
            or not self.capacity.limit()
            or len(self.rows) < self.capacity.limit().value()
        )

    def next_revision(self) raises MemoryStoreError -> StoreRevision:
        if self.revision == UInt64.max:
            raise MemoryStoreError.revision_overflow()
        # The existing checked revision role rejects zero; this checked addition
        # is strictly positive, so that rejection cannot occur here.
        try:
            return StoreRevision(self.revision + 1)
        except:
            raise MemoryStoreError.revision_overflow()

    def take_row(mut self, index: Int) -> _Record:
        var selected: Optional[_Record] = None
        var count = len(self.rows)
        for offset in range(count):
            var first = self.rows.pop_front()
            var row = first.take()
            if offset == index:
                selected = row^
            else:
                self.rows._unsafe_append_reserved(row^)
        return selected.take()


@fieldwise_init
struct MemoryKeyValueStore(ConditionalKeyValueStore, UnsafeAuditedCapture):
    comptime Error = MemoryStoreError
    comptime Operation = MemoryStoreOperation
    var _state: SharedSlot[_State]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()
        require_owned_capture[StoreEntry]()

    @staticmethod
    def new(
        capacity: StoreCapacity, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(
            memory.reserve[_State]()
            .initialize(_State(capacity, memory))
            .share()
        )

    @staticmethod
    def layer[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        on_memory: def(MemoryError) thin -> E,
    ](capacity: StoreCapacity, memory: PreparedMemory) -> Layer[R, E, Self]:
        """Admit a cold reusable constructor; each build uses its actual R memory.
        """
        return Layer[R, E, Self].make[
            StoreCapacity, _make_layer[E, R, on_memory], on_memory
        ](capacity, memory)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def start(
        self, var request: StoreRequest
    ) raises MemoryError -> Self.Operation:
        return Self.Operation(self.try_clone(), request^, None, False)

    def start_compare_exchange(
        self, var request: CompareExchangeRequest
    ) raises MemoryError -> Self.Operation:
        return Self.Operation(self.try_clone(), None, request^, False)

    def _execute(
        self, var request: StoreRequest
    ) raises Variant[MemoryStoreError, MemoryError] -> StoreResponse[
        MemoryStoreError
    ]:
        var retired = PreparedValues[_Record]()
        var state = self._state._unsafe_mut_pointer()
        var response: StoreResponse[MemoryStoreError]
        with BlockingScopedLock(state[].gate):
            response = self._execute_locked(state[], request^, retired)
        _ = retired^
        return response^

    def _execute_locked(
        self,
        mut state: _State,
        var request: StoreRequest,
        mut retired: PreparedValues[_Record],
    ) raises Variant[MemoryStoreError, MemoryError] -> StoreResponse[
        MemoryStoreError
    ]:
        if (
            request.command == StoreRequest.GetMany
            and request.keys
            and request.output
        ):
            var keys = request.keys.take()
            var response = StoreResponse[MemoryStoreError](StoreResponse.Batch)
            response.batch = self._get_many_locked(
                state, keys.as_span(), request.now, request.output.value()
            )
            return response^
        if request.command == StoreRequest.CleanupExpired:
            var count = 0
            for index in range(len(state.rows)):
                if state.rows.as_span()[index].entry.value.expired(request.now):
                    count += 1
            retired.reserve_capacity(state.memory, count)
            var length = len(state.rows)
            for _ in range(length):
                var first = state.rows.pop_front()
                var row = first.take()
                if row.entry.value.expired(request.now):
                    retired._unsafe_append_reserved(row^)
                else:
                    state.rows._unsafe_append_reserved(row^)
            return StoreResponse[MemoryStoreError](
                StoreResponse.Cleaned, count=count
            )
        if not request.key:
            raise MemoryStoreError.input_consumed()
        var index = state.find(request.key.value())
        if request.command == StoreRequest.Get:
            if index < 0:
                return StoreResponse[MemoryStoreError](
                    StoreResponse.Read, StoreRead.missing()
                )
            var entry = state.rows.as_span()[index].entry.try_clone()
            var read: StoreRead
            if entry.value.expired(request.now):
                read = StoreRead.expired(entry^)
            else:
                read = StoreRead.found(entry^)
            return StoreResponse[MemoryStoreError](StoreResponse.Read, read^)
        if request.command == StoreRequest.Remove:
            if index < 0:
                return StoreResponse[MemoryStoreError](StoreResponse.Removed)
            var row = state.take_row(index)
            var key, entry = row^.into_parts()
            _ = key^
            return StoreResponse[MemoryStoreError](
                StoreResponse.Removed, removed=entry^
            )
        if request.command != StoreRequest.Put or not request.value:
            raise MemoryStoreError.input_consumed()
        if not state.fits(index):
            raise MemoryStoreError.capacity_exceeded()
        var revision = state.next_revision()
        _reserve_geometric(
            state.rows, state.memory, len(state.rows) + Int(index < 0)
        )
        retired.reserve_capacity(state.memory, Int(index >= 0))
        if index >= 0:
            retired._unsafe_append_reserved(state.take_row(index))
        state.rows._unsafe_append_reserved(
            _Record(
                request.key.take(), StoreEntry(request.value.take(), revision)
            )
        )
        state.revision = revision.value()
        return StoreResponse[MemoryStoreError](
            StoreResponse.Written, revision=revision
        )

    def _conditional(
        self, var request: CompareExchangeRequest
    ) raises Variant[MemoryStoreError, MemoryError] -> StoreResponse[
        MemoryStoreError
    ]:
        var retired = PreparedValues[_Record]()
        var state = self._state._unsafe_mut_pointer()
        var response: StoreResponse[MemoryStoreError]
        with BlockingScopedLock(state[].gate):
            response = self._conditional_locked(state[], request^, retired)
        _ = retired^
        return response^

    def _conditional_locked(
        self,
        mut state: _State,
        var request: CompareExchangeRequest,
        mut retired: PreparedValues[_Record],
    ) raises Variant[MemoryStoreError, MemoryError] -> StoreResponse[
        MemoryStoreError
    ]:
        var key, expected, replacement = request^._take_parts()
        var index = state.find(key)
        var actual: Optional[StoreRevision] = None
        if index >= 0:
            actual = state.rows.as_span()[index].entry.revision
        if actual != expected:
            return StoreResponse[MemoryStoreError](
                StoreResponse.Conditional,
                conditional=CompareExchange.conflict(actual),
            )
        if replacement and not state.fits(index):
            raise MemoryStoreError.capacity_exceeded()
        var revision = state.next_revision()
        if replacement:
            _reserve_geometric(
                state.rows, state.memory, len(state.rows) + Int(index < 0)
            )
        retired.reserve_capacity(state.memory, Int(index >= 0))
        if index >= 0:
            retired._unsafe_append_reserved(state.take_row(index))
        if replacement:
            state.rows._unsafe_append_reserved(
                _Record(key^, StoreEntry(replacement.take(), revision))
            )
        state.revision = revision.value()
        return StoreResponse[MemoryStoreError](
            StoreResponse.Conditional,
            conditional=CompareExchange.written_at(revision),
        )

    def get_many(
        self,
        keys: Span[mut=False, SharedPreparedBytes, _],
        now: UtcMillis,
        output: PreparedMemory,
    ) raises MemoryError -> PreparedValues[BatchReadItem[MemoryStoreError]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            return self._get_many_locked(state[], keys, now, output)

    def _get_many_locked(
        self,
        state: _State,
        keys: Span[mut=False, SharedPreparedBytes, _],
        now: UtcMillis,
        output: PreparedMemory,
    ) raises MemoryError -> PreparedValues[BatchReadItem[MemoryStoreError]]:
        # A single locked snapshot, preserving caller order and duplicate keys.
        var rows = PreparedValues[BatchReadItem[MemoryStoreError]](
            output, len(keys)
        )
        for offset in range(len(keys)):
            var key = keys[offset].try_clone()
            var index = state.find(key)
            var read = StoreRead.missing()
            if index >= 0:
                var entry = state.rows.as_span()[index].entry.try_clone()
                if entry.value.expired(now):
                    read = StoreRead.expired(entry^)
                else:
                    read = StoreRead.found(entry^)
            rows._unsafe_append_reserved(
                BatchReadItem[MemoryStoreError](
                    key^, Outcome[StoreRead, MemoryStoreError].success(read^)
                )
            )
        return rows^


@fieldwise_init
struct MemoryStoreOperation(PendingOperation, UnsafeAuditedCapture):
    comptime A = StoreResponse[MemoryStoreError]
    comptime E = FailureReason[MemoryStoreError]
    var store: MemoryKeyValueStore
    var request: Optional[StoreRequest]
    var conditional: Optional[CompareExchangeRequest]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[StoreRequest]()
        require_owned_capture[CompareExchangeRequest]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        pass

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        self.done = True
        if context.interrupted():
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        try:
            if self.conditional:
                return Outcome[Self.A, Self.E].success(
                    self.store._conditional(self.conditional.take())
                )
            if self.request:
                return Outcome[Self.A, Self.E].success(
                    self.store._execute(self.request.take())
                )
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(.input_consumed())
            )
        except error:
            if error.isa[MemoryStoreError]():
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(error[MemoryStoreError].copy())
                )
            return Outcome[Self.A, Self.E].failure(
                Self.E.refused(Refusal.from_memory(error[MemoryError]))
            )


def _make_layer[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](capacity: StoreCapacity, mut scope: ScopeOwner[E], mut env: R) -> Outcome[
    MemoryKeyValueStore, E
]:
    try:
        return .success(MemoryKeyValueStore.new(capacity, env.memory()))
    except error:
        return .failure(on_memory(error))
