"""R-backed replica checkpoints with exact compare-and-swap decisions."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.utils import Variant
from .types import ReplicaId, JournalStream, JournalCursor


struct ReplicaLimit(ImplicitlyCopyable):
    var _value: Int

    def __init__(out self, value: Int) raises MemoryError:
        if value <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        self._value = value

    def value(self) -> Int:
        return self._value


from ..cache.index import CacheList
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome


@fieldwise_init
struct ReplicaCursorKey(Movable, UnsafeAuditedCapture):
    var source: ReplicaId
    var stream: JournalStream

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaId]()
        require_owned_capture[JournalStream]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.source.try_clone(), self.stream.try_clone())

    def equals(self, other: Self) -> Bool:
        return self.source == other.source and self.stream.equals(other.stream)


struct MemoryReplicaCursorError(ImplicitlyCopyable):
    var _regression: Bool

    def __init__(out self, *, regression: Bool):
        self._regression = regression

    @staticmethod
    def capacity() -> Self:
        return Self(regression=False)

    @staticmethod
    def regression() -> Self:
        return Self(regression=True)

    def is_capacity(self) -> Bool:
        return not self._regression

    def is_regression(self) -> Bool:
        return self._regression


@fieldwise_init
struct _Advance[tag: Int](ImplicitlyCopyable):
    var cursor: JournalCursor


struct ReplicaCursorAdvance(Copyable, Movable):
    var _arm: Variant[_Advance[0], _Advance[1], _Advance[2]]

    def __init__(
        out self, var arm: Variant[_Advance[0], _Advance[1], _Advance[2]]
    ):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def advanced(cursor: JournalCursor) -> Self:
        return Self(_Advance[0](cursor))

    @staticmethod
    def already_advanced(cursor: JournalCursor) -> Self:
        return Self(_Advance[1](cursor))

    @staticmethod
    def conflict(cursor: JournalCursor) -> Self:
        return Self(_Advance[2](cursor))

    def is_advanced(self) -> Bool:
        return self._arm.isa[_Advance[0]]()

    def is_already_advanced(self) -> Bool:
        return self._arm.isa[_Advance[1]]()

    def is_conflict(self) -> Bool:
        return self._arm.isa[_Advance[2]]()

    def cursor(self) -> JournalCursor:
        if self.is_advanced():
            return self._arm[_Advance[0]].cursor
        if self.is_already_advanced():
            return self._arm[_Advance[1]].cursor
        return self._arm[_Advance[2]].cursor


@fieldwise_init
struct _Checkpoint(Movable):
    var key: ReplicaCursorKey
    var cursor: JournalCursor


struct _State(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var rows: CacheList[_Checkpoint]
    var capacity: Int

    def __init__(
        out self, capacity: ReplicaLimit, memory: PreparedMemory
    ) raises MemoryError:
        self.gate = BlockingSpinLock()
        self.rows = CacheList[_Checkpoint](memory)
        self.capacity = capacity.value()

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaCursorKey]()


trait ReplicaCursorStore(Movable):
    comptime Error: Movable & Deinitable
    comptime Load: PendingOperation
    comptime Advance: PendingOperation

    def load(
        self, var key: ReplicaCursorKey, controls: PreparedMemory
    ) raises MemoryError -> Self.Load:
        ...

    def advance(
        self,
        var key: ReplicaCursorKey,
        expected: JournalCursor,
        next: JournalCursor,
        controls: PreparedMemory,
    ) raises MemoryError -> Self.Advance:
        ...


trait HasReplicaCursorStore:
    comptime Store: ReplicaCursorStore

    def replica_cursor_store(ref self) -> ref[self] Self.Store:
        ...


@fieldwise_init
struct MemoryReplicaCursorStore(
    Movable, ReplicaCursorStore, UnsafeAuditedCapture
):
    comptime Error = MemoryReplicaCursorError
    comptime Load = _Ready[JournalCursor]
    comptime Advance = _Ready[ReplicaCursorAdvance]
    var _state: SharedSlot[_State]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_State]()

    @staticmethod
    def new(
        capacity: ReplicaLimit, controls: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(
            controls.reserve[_State]()
            .initialize(_State(capacity, controls))
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def load(
        self, var key: ReplicaCursorKey, controls: PreparedMemory
    ) raises MemoryError -> Self.Load:
        return Self.Load(
            Exit[JournalCursor, MemoryReplicaCursorError].success(
                self.load_now(key)
            )
        )

    def advance(
        self,
        var key: ReplicaCursorKey,
        expected: JournalCursor,
        next: JournalCursor,
        controls: PreparedMemory,
    ) raises MemoryError -> Self.Advance:
        var result = self.advance_now(key, expected, next)
        try:
            return Self.Advance(
                Exit[ReplicaCursorAdvance, MemoryReplicaCursorError].success(
                    result^.take()
                )
            )
        except error:
            return Self.Advance(
                Exit[ReplicaCursorAdvance, MemoryReplicaCursorError].failure(
                    .expected(error)
                )
            )

    def load_now(self, key: ReplicaCursorKey) -> JournalCursor:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            for index in range(len(state[].rows)):
                ref row = state[].rows.get(index)
                if row.key.equals(key):
                    return row.cursor
            return JournalCursor(0)

    def advance_now(
        self,
        key: ReplicaCursorKey,
        expected: JournalCursor,
        next: JournalCursor,
    ) raises MemoryError -> Outcome[
        ReplicaCursorAdvance, MemoryReplicaCursorError
    ]:
        if next.value() < expected.value():
            return .failure(.regression())
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            var found = -1
            var current = JournalCursor(0)
            for index in range(len(state[].rows)):
                ref row = state[].rows.get(index)
                if row.key.equals(key):
                    found = index
                    current = row.cursor
                    break
            if current == next:
                return .success(.already_advanced(current))
            if current != expected:
                return .success(.conflict(current))
            if found < 0 and len(state[].rows) >= state[].capacity:
                return .failure(.capacity())
            # Pre-admit the key and row before changing a live checkpoint.
            var replacement = _Checkpoint(key.try_clone(), next)
            ref rows = state[].rows
            rows.try_reserve_additional(Int(found < 0))
            if found >= 0:
                var old = rows.remove(found)
                _ = old^
            rows.push_reserved(replacement^)
            return .success(.advanced(next))


from ..runtime.poll import PendingOperation, RunContext
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import FailureReason, Defect
from ..core.defect import LibraryDefect


@fieldwise_init
struct _Ready[Value: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Self.Value
    comptime E = FailureReason[MemoryReplicaCursorError]
    var result: Optional[Exit[Self.Value, MemoryReplicaCursorError]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Value]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.Value, MemoryReplicaCursorError]]:
        if self.result:
            return self.result.take()
        return None

    def settle_driver_loss_outcome(
        mut self,
    ) -> Exit[Self.Value, MemoryReplicaCursorError]:
        if self.result:
            return self.result.take()
        return .failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var result = self.settle_driver_loss_outcome()
        if result.is_success():
            return self.driver_lost()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()


@fieldwise_init
struct _CursorInput(Movable, UnsafeAuditedCapture):
    var key: ReplicaCursorKey
    var expected: JournalCursor
    var next: JournalCursor

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaCursorKey]()


def _load[
    R: HasMemory & HasReplicaCursorStore
](
    input: SharedSlot[_CursorInput], mut env: R, context: RunContext
) raises MemoryError -> R.Store.Load:
    comptime assert R.Store.Load.A == JournalCursor
    comptime assert R.Store.Load.E == FailureReason[R.Store.Error]
    return env.replica_cursor_store().load(
        input.value().key.try_clone(), env.memory()
    )


def _advance[
    R: HasMemory & HasReplicaCursorStore
](
    input: SharedSlot[_CursorInput], mut env: R, context: RunContext
) raises MemoryError -> R.Store.Advance:
    comptime assert R.Store.Advance.A == ReplicaCursorAdvance
    comptime assert R.Store.Advance.E == FailureReason[R.Store.Error]
    return env.replica_cursor_store().advance(
        input.value().key.try_clone(),
        input.value().expected,
        input.value().next,
        env.memory(),
    )


def cursor_load_with_capture[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory & HasReplicaCursorStore,
    map: def(C, var R.Store.Error) thin -> T,
](
    construction: EffectConstruction[T, R],
    var key: ReplicaCursorKey,
    var capture: C,
) -> Effect[JournalCursor, T, R]:
    try:
        var input = (
            construction.memory()
            .reserve[_CursorInput]()
            .initialize(_CursorInput(key^, JournalCursor(0), JournalCursor(0)))
            .share()
        )
        var raw = Effect[
            JournalCursor, R.Store.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_CursorInput], R.Store.Load, _load[R]
        ](
            input^, construction.memory()
        )
        return raw^.map_error_with_storage[C, T, map](construction, capture^)
    except error:
        return .construction_refused(construction, error^)


def cursor_advance_with_capture[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory & HasReplicaCursorStore,
    map: def(C, var R.Store.Error) thin -> T,
](
    construction: EffectConstruction[T, R],
    var key: ReplicaCursorKey,
    expected: JournalCursor,
    next: JournalCursor,
    var capture: C,
) -> Effect[ReplicaCursorAdvance, T, R]:
    try:
        var input = (
            construction.memory()
            .reserve[_CursorInput]()
            .initialize(_CursorInput(key^, expected, next))
            .share()
        )
        var raw = Effect[
            ReplicaCursorAdvance, R.Store.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_CursorInput], R.Store.Advance, _advance[R]
        ](
            input^, construction.memory()
        )
        return raw^.map_error_with_storage[C, T, map](construction, capture^)
    except error:
        return .construction_refused(construction, error^)
