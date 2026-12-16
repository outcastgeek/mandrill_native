"""Reentrant transaction ownership uses stable logical execution identity."""
from std.utils import Variant
from std.builtin.comparable import Comparable, Equatable
from std.hash import Hashable, Hasher
from ..core.identity import _less
from ..core.capture import UnsafeAuditedCapture
from ..core.outcome import Outcome
from ..data.primary_key import KeyDomain, StableKey
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    BufferLease,
)
from .core import (
    TxRef,
    TxValue,
    TransactionDomain,
    TransactionDomainError,
    Journal,
    JournalError,
)
from .transaction import Transaction


@fieldwise_init
struct TxExecutionId(
    Comparable, Hashable, Movable, TxValue, UnsafeAuditedCapture
):
    var _unsafe_bytes: SharedSlot[BufferLease]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Owned canonical identity bytes; mutation requires unsafe access.

    @staticmethod
    def audit_tx_value():
        pass

    @staticmethod
    def from_stable[D: KeyDomain](var key: StableKey[D]) -> Self:
        return Self(key^.into_bytes())

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=self._unsafe_bytes.value().address()
            ),
            length=len(self._unsafe_bytes.value()),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_bytes.try_clone())

    def equals(self, other: Self) -> Bool:
        var left = self.as_bytes()
        var right = other.as_bytes()
        if len(left) != len(right):
            return False
        for index in range(len(left)):
            if left[index] != right[index]:
                return False
        return True

    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)

    def __lt__(self, other: Self) -> Bool:
        return _less(self.as_bytes(), other.as_bytes())

    def __hash__(self, mut hasher: Some[Hasher]):
        hasher.update(self.as_bytes())


@fieldwise_init
struct _LockState(Movable, TxValue, UnsafeAuditedCapture):
    var owner: Optional[TxExecutionId]
    var depth: UInt

    @staticmethod
    @inline(.always)
    def audit_capture():
        TxExecutionId.audit_capture()

    @staticmethod
    def audit_tx_value():
        TxExecutionId.audit_tx_value()


@fieldwise_init
struct _LockFailure[tag: Int](ImplicitlyCopyable):
    pass


struct TxLockError(Copyable, Equatable, Writable):
    comptime NotHeld = 1
    comptime WrongOwner = 2
    comptime DepthExhausted = 3
    var _arm: Variant[_LockFailure[1], _LockFailure[2], _LockFailure[3]]

    def __init__(
        out self,
        var arm: Variant[_LockFailure[1], _LockFailure[2], _LockFailure[3]],
    ):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def not_held() -> Self:
        return Self(_LockFailure[1]())

    @staticmethod
    def wrong_owner() -> Self:
        return Self(_LockFailure[2]())

    @staticmethod
    def depth_exhausted() -> Self:
        return Self(_LockFailure[3]())

    def code(self) -> Int:
        if self._arm.isa[_LockFailure[1]]():
            return Self.NotHeld
        if self._arm.isa[_LockFailure[2]]():
            return Self.WrongOwner
        return Self.DepthExhausted

    def __eq__(self, other: Self) -> Bool:
        return self.code() == other.code()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("transaction lock error ", self.code())


@fieldwise_init
struct TxReentrantLock(Movable, UnsafeAuditedCapture):
    var _unsafe_cell: TxRef[_LockState]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _LockState.audit_capture()

    @staticmethod
    def prepare(
        domain: TransactionDomain,
    ) raises TransactionDomainError -> Self:
        var result = TxRef[_LockState].prepare(domain, _LockState(None, 0))
        try:
            return Self(result^.take())
        except refused:
            var reason, original = refused^.take_parts()
            _ = original^
            raise reason^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_cell.try_clone())

    def held_by_now(
        self, mut journal: Journal, owner: TxExecutionId
    ) raises JournalError -> Bool:
        var state = self._unsafe_cell.read(journal)
        return Bool(state.value().owner) and state.value().owner.value().equals(
            owner
        )

    def acquire_now(
        self, mut journal: Journal, owner: TxExecutionId
    ) raises JournalError -> Outcome[NoneType, TxLockError]:
        var state = self._unsafe_cell.read(journal)
        if state.value().owner and not state.value().owner.value().equals(
            owner
        ):
            journal.retry()
        if state.value().depth == UInt.max:
            return Outcome[NoneType, TxLockError].failure(
                TxLockError.depth_exhausted()
            )
        var next: TxExecutionId
        try:
            next = owner.try_clone()
        except error:
            raise JournalError(JournalError.Memory, error^)
        self._unsafe_cell.write(
            journal, _LockState(next^, state.value().depth + 1)
        )
        return Outcome[NoneType, TxLockError].success(None)

    def release_now(
        self, mut journal: Journal, owner: TxExecutionId
    ) raises JournalError -> Outcome[NoneType, TxLockError]:
        var state = self._unsafe_cell.read(journal)
        if not state.value().owner or state.value().depth == 0:
            return Outcome[NoneType, TxLockError].failure(
                TxLockError.not_held()
            )
        if not state.value().owner.value().equals(owner):
            return Outcome[NoneType, TxLockError].failure(
                TxLockError.wrong_owner()
            )
        var depth = state.value().depth - 1
        var next: Optional[TxExecutionId] = None
        if depth != 0:
            try:
                next = owner.try_clone()
            except error:
                raise JournalError(JournalError.Memory, error^)
        self._unsafe_cell.write(journal, _LockState(next^, depth))
        return Outcome[NoneType, TxLockError].success(None)

    def acquire(
        self, owner: TxExecutionId, construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, TxLockError]:
        return Transaction[NoneType, TxLockError].from_body[
            Tuple[Self, TxExecutionId], Self._acquire
        ]((self.try_clone(), owner.try_clone()), construction)

    @staticmethod
    def _acquire(
        capture: Tuple[Self, TxExecutionId], mut journal: Journal
    ) raises JournalError -> Outcome[NoneType, TxLockError]:
        return capture[0].acquire_now(journal, capture[1])

    def release(
        self, owner: TxExecutionId, construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, TxLockError]:
        return Transaction[NoneType, TxLockError].from_body[
            Tuple[Self, TxExecutionId], Self._release
        ]((self.try_clone(), owner.try_clone()), construction)

    @staticmethod
    def _release(
        capture: Tuple[Self, TxExecutionId], mut journal: Journal
    ) raises JournalError -> Outcome[NoneType, TxLockError]:
        return capture[0].release_now(journal, capture[1])

    def held_by[
        E: Movable & Deinitable
    ](
        self, owner: TxExecutionId, construction: PreparedMemory
    ) raises MemoryError -> Transaction[Bool, E]:
        return Transaction[Bool, E].from_body[
            Tuple[Self, TxExecutionId], Self._held_by[E]
        ]((self.try_clone(), owner.try_clone()), construction)

    @staticmethod
    def _held_by[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, TxExecutionId], mut journal: Journal
    ) raises JournalError -> Outcome[Bool, E]:
        return Outcome[Bool, E].success(
            capture[0].held_by_now(journal, capture[1])
        )


from .transaction import (
    HasTransactionDomain,
    TransactionPolicy,
    TransactionError,
)
from ..core.computation import EffectConstruction, Effect
from ..scope.shared import SharedScope
from ..scope.owner import ResourceValue
from ..memory.cleanup import PreparedCleanupConfig


__extension TxReentrantLock:
    @staticmethod
    def new(domain: TransactionDomain) raises TransactionDomainError -> Self:
        return Self.prepare(domain)

    def acquire_scoped[
        R: HasTransactionDomain & Deinitable
    ](
        self,
        scope: SharedScope[TransactionError[TxLockError]],
        owner: TxExecutionId,
        policy: TransactionPolicy,
        construction: EffectConstruction[TransactionError[TxLockError], R],
        var cleanup: Optional[
            PreparedCleanupConfig[TransactionError[TxLockError]]
        ] = None,
    ) -> Effect[ResourceValue[NoneType], TransactionError[TxLockError], R]:
        try:
            var acquire = self.acquire(owner, construction.memory())
            var release = self.release(owner, construction.memory())
            return acquire.acquire_scoped[R](
                scope, release, policy, construction, cleanup
            )
        except error:
            return .construction_refused(construction, error^)
