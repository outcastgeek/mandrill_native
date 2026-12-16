"""Transactional permit accounting and one-shot immutable completion."""
from ..core.capture import UnsafeAuditedCapture
from ..core.outcome import Outcome
from ..memory.storage import PreparedMemory, MemoryError
from .core import (
    TransactionDomain,
    TransactionDomainError,
    TxRef,
    TxValue,
    Journal,
    JournalError,
    PreparedTxValue,
    require_tx_value,
)
from .transaction import (
    Transaction,
    HasTransactionDomain,
    TransactionError,
    TransactionPolicy,
)
from ..core.computation import Effect, EffectConstruction
from ..memory.cleanup import PreparedCleanupConfig
from ..scope.shared import SharedScope
from ..scope.owner import ResourceValue


struct TxSemaphoreError(ImplicitlyCopyable, Movable, Writable):
    comptime Overflow = 1
    var code: Int

    def __init__(out self):
        self.code = Self.Overflow

    @staticmethod
    def overflow() -> Self:
        return Self()


@fieldwise_init
struct TxPermitsError(ImplicitlyCopyable, Movable, Writable):
    """The standard nonzero-count precondition failed before a transaction."""

    def write_to(self, mut writer: Some[Writer]):
        writer.write("transaction permits must be nonzero")


struct TxPermits(ImplicitlyCopyable, Movable):
    """Checked full-width unsigned count corresponding to NonZeroUsize."""

    var _value: UInt

    def __init__(out self, value: UInt) raises TxPermitsError:
        if value == 0:
            raise TxPermitsError()
        self._value = value

    def value(self) -> UInt:
        return self._value


@fieldwise_init
struct TxSemaphore(Movable, UnsafeAuditedCapture):
    var _unsafe_cell: TxRef[UInt]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # The only payload is an immutable unsigned permit count.

    @staticmethod
    def prepare(
        domain: TransactionDomain, permits: UInt
    ) raises TransactionDomainError -> Self:
        var result = TxRef[UInt].prepare(domain, permits)
        try:
            return Self(result^.take())
        except refused:
            var reason, initial = refused^.take_parts()
            _ = initial
            raise reason^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_cell.try_clone())

    @staticmethod
    def new(
        domain: TransactionDomain, permits: UInt
    ) raises TransactionDomainError -> Self:
        return Self.prepare(domain, permits)

    def acquire[
        E: Movable & Deinitable
    ](
        self, permits: TxPermits, construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, E]:
        return self.acquire[E](permits.value(), construction)

    def release(
        self, permits: TxPermits, construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, TxSemaphoreError]:
        return self.release(permits.value(), construction)

    def acquire_scoped[
        R: HasTransactionDomain & Deinitable
    ](
        self,
        scope: SharedScope[TransactionError[TxSemaphoreError]],
        permits: TxPermits,
        policy: TransactionPolicy,
        construction: EffectConstruction[TransactionError[TxSemaphoreError], R],
        cleanup: Optional[
            PreparedCleanupConfig[TransactionError[TxSemaphoreError]]
        ] = None,
    ) -> Effect[ResourceValue[NoneType], TransactionError[TxSemaphoreError], R]:
        # Transaction.acquire_scoped owns the same journal commit and protected
        # release protocol. This adapter adds no independent permit lifecycle.
        try:
            var selected = construction.memory().try_clone()
            var acquire = self.acquire[TxSemaphoreError](permits, selected)
            var release = self.release(permits, selected)
            return acquire.acquire_scoped[R](
                scope, release, policy, construction, cleanup
            )
        except error:
            return .construction_refused(construction, error^)

    def available_now(self, mut journal: Journal) raises JournalError -> UInt:
        var current = self._unsafe_cell.read(journal)
        return current.value()

    def acquire_now(
        self, mut journal: Journal, permits: UInt
    ) raises JournalError:
        if permits == 0:
            raise JournalError(
                JournalError.Memory, MemoryError(MemoryError.InvalidRange)
            )
        var current = self.available_now(journal)
        if current < permits:
            raise JournalError(JournalError.Retry, None)
        self._unsafe_cell.write(journal, current - permits)

    def release_now(
        self, mut journal: Journal, permits: UInt
    ) raises JournalError -> Outcome[NoneType, TxSemaphoreError]:
        if permits == 0:
            raise JournalError(
                JournalError.Memory, MemoryError(MemoryError.InvalidRange)
            )
        var current = self.available_now(journal)
        if permits > UInt.max - current:
            return Outcome[NoneType, TxSemaphoreError].failure(
                TxSemaphoreError.overflow()
            )
        self._unsafe_cell.write(journal, current + permits)
        return Outcome[NoneType, TxSemaphoreError].success(None)

    def available[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        UInt, E
    ]:
        return Transaction[UInt, E].from_body[Self, Self._available[E]](
            self.try_clone(), construction
        )

    @staticmethod
    def _available[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        UInt, E
    ]:
        return Outcome[UInt, E].success(source.available_now(journal))

    def acquire[
        E: Movable & Deinitable
    ](
        self, permits: UInt, construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, E]:
        if permits == 0:
            raise MemoryError(MemoryError.InvalidRange)
        return Transaction[NoneType, E].from_body[
            Tuple[Self, UInt], Self._acquire[E]
        ]((self.try_clone(), permits), construction)

    @staticmethod
    def _acquire[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, UInt], mut journal: Journal
    ) raises JournalError -> Outcome[NoneType, E]:
        capture[0].acquire_now(journal, capture[1])
        return Outcome[NoneType, E].success(None)

    def release(
        self, permits: UInt, construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, TxSemaphoreError]:
        if permits == 0:
            raise MemoryError(MemoryError.InvalidRange)
        return Transaction[NoneType, TxSemaphoreError].from_body[
            Tuple[Self, UInt], Self._release
        ]((self.try_clone(), permits), construction)

    @staticmethod
    def _release(
        capture: Tuple[Self, UInt], mut journal: Journal
    ) raises JournalError -> Outcome[NoneType, TxSemaphoreError]:
        return capture[0].release_now(journal, capture[1])


@fieldwise_init
struct _DeferredValue[T: Movable & Deinitable](
    Movable, TxValue, UnsafeAuditedCapture
):
    var completed: Optional[PreparedTxValue[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def audit_tx_value():
        require_tx_value[Self.T]()


@fieldwise_init
struct TxDeferred[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _unsafe_cell: TxRef[_DeferredValue[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def prepare(
        domain: TransactionDomain,
    ) raises TransactionDomainError -> Self:
        var result = TxRef[_DeferredValue[Self.T]].prepare(
            domain, _DeferredValue[Self.T](None)
        )
        try:
            return Self(result^.take())
        except refused:
            var reason, initial = refused^.take_parts()
            _ = initial^
            raise reason^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_cell.try_clone())

    @staticmethod
    def new(domain: TransactionDomain) raises TransactionDomainError -> Self:
        return Self.prepare(domain)

    def complete_now(
        self, mut journal: Journal, value: PreparedTxValue[Self.T]
    ) raises JournalError -> Bool:
        var current = self._unsafe_cell.read(journal)
        if current.value().completed:
            return False
        var retained: PreparedTxValue[Self.T]
        try:
            retained = value.try_clone()
        except error:
            raise JournalError(JournalError.Memory, error^)
        self._unsafe_cell.write(journal, _DeferredValue[Self.T](retained^))
        return True

    def await_value_now(
        self, mut journal: Journal
    ) raises JournalError -> PreparedTxValue[Self.T]:
        var current = self._unsafe_cell.read(journal)
        if not current.value().completed:
            raise JournalError(JournalError.Retry, None)
        try:
            return current.value().completed.value().try_clone()
        except error:
            raise JournalError(JournalError.Memory, error^)

    def complete[
        E: Movable & Deinitable
    ](
        self, value: PreparedTxValue[Self.T], construction: PreparedMemory
    ) raises MemoryError -> Transaction[Bool, E]:
        return Transaction[Bool, E].from_body[
            Tuple[Self, PreparedTxValue[Self.T]], Self._complete[E]
        ]((self.try_clone(), value.try_clone()), construction)

    @staticmethod
    def _complete[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, PreparedTxValue[Self.T]], mut journal: Journal
    ) raises JournalError -> Outcome[Bool, E]:
        return Outcome[Bool, E].success(
            capture[0].complete_now(journal, capture[1])
        )

    def await_value[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        PreparedTxValue[Self.T], E
    ]:
        return Transaction[PreparedTxValue[Self.T], E].from_body[
            Self, Self._await_value[E]
        ](self.try_clone(), construction)

    @staticmethod
    def _await_value[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        PreparedTxValue[Self.T], E
    ]:
        return Outcome[PreparedTxValue[Self.T], E].success(
            source.await_value_now(journal)
        )
