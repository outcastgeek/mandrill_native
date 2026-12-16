"""Prepared payload ownership using the same domain journal and commit gate."""
from .core import (
    TxRef,
    TransactionDomain,
    TransactionDomainError,
    TxRefRefusal,
    PreparedTxValue,
    PreparedTxValuePool,
    require_tx_value,
)
from .transaction import Transaction, read, write, update
from ..core.capture import UnsafeAuditedCapture
from ..core.outcome import Outcome
from ..memory.storage import PreparedMemory, MemoryError


@fieldwise_init
struct PreparedTxRef[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """The selected pool funds updates; writes retain their input's own pool."""

    var _reference: TxRef[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def prepare_in(
        domain: TransactionDomain,
        values: PreparedTxValuePool[Self.T],
        var initial: Self.T,
    ) -> Outcome[Self, TxRefRefusal[Self.T]]:
        if not domain._unsafe_state.value().prepared:
            return .failure(
                TxRefRefusal[Self.T](
                    TransactionDomainError(
                        TransactionDomainError.Memory,
                        MemoryError(MemoryError.UnsupportedRunContract),
                    ),
                    initial^,
                )
            )
        var made = TxRef[Self.T].prepare_in(domain, values, initial^)
        try:
            return .success(Self(made^.take()))
        except error:
            return .failure(error^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._reference.try_clone())

    def id(self) -> UInt64:
        return self._reference.id()

    def inspect_committed(
        self,
    ) raises MemoryError -> Tuple[UInt64, PreparedTxValue[Self.T]]:
        return self._reference.inspect_committed()

    def read[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        PreparedTxValue[Self.T], E
    ]:
        return read[Self.T, E](self._reference, construction)

    def write[
        E: Movable & Deinitable
    ](
        self, value: PreparedTxValue[Self.T], construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, E]:
        return write[Self.T, E](self._reference, value, construction)

    def update[
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        transform: def(Self.T) thin -> Outcome[Tuple[Self.T, B], E],
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        B, E
    ]:
        return update[Self.T, B, E, transform](self._reference, construction)


__extension TransactionDomain:
    def reference_prepared[
        T: Movable & Deinitable
    ](
        self,
        var initial: T,
        values: PreparedTxValuePool[T],
    ) -> Outcome[
        PreparedTxRef[T], TxRefRefusal[T]
    ]:
        return PreparedTxRef[T].prepare_in(self, values, initial^)
