"""Immutable transactional keyed snapshots in selected prepared storage.

The table uses a linear index: key equality and observable replacement semantics
match the Rust map, while allocation remains in the caller-selected region.
"""
from ..core.capture import UnsafeAuditedCapture
from ..core.outcome import Outcome
from ..memory.storage import PreparedMemory, MemoryError
from .core import (
    TxValue,
    require_tx_value,
    TxRef,
    PreparedTxValue,
    TransactionDomain,
    TransactionDomainError,
    Journal,
    JournalError,
)
from .transaction import Transaction
from .values import _Values
from .collections import TxQueue
from std.builtin.comparable import Comparable


@fieldwise_init
struct _Entry[K: Movable & Deinitable, V: Movable & Deinitable](
    Movable, TxValue, UnsafeAuditedCapture
):
    var key: PreparedTxValue[Self.K]
    var value: PreparedTxValue[Self.V]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.K]()
        require_tx_value[Self.V]()

    @staticmethod
    def audit_tx_value():
        Self.audit_capture()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.key.try_clone(), self.value.try_clone())


@fieldwise_init
struct TxHashMap[
    K: Movable & Deinitable & Equatable & Hashable, V: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _unsafe_cell: TxRef[_Values[_Entry[Self.K, Self.V]]]
    var _unsafe_snapshots: PreparedMemory

    @staticmethod
    def new(domain: TransactionDomain) raises TransactionDomainError -> Self:
        return Self.prepare(domain, domain._unsafe_values)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.K]()
        require_tx_value[Self.V]()

    @staticmethod
    def prepare(
        domain: TransactionDomain, snapshots: PreparedMemory
    ) raises TransactionDomainError -> Self:
        var memory: PreparedMemory
        var empty: _Values[_Entry[Self.K, Self.V]]
        try:
            memory = snapshots.try_clone()
            empty = _Values[_Entry[Self.K, Self.V]](snapshots, 0)
        except error:
            raise TransactionDomainError(TransactionDomainError.Memory, error^)
        var result = TxRef[_Values[_Entry[Self.K, Self.V]]].prepare(
            domain, empty^
        )
        try:
            return Self(result^.take(), memory^)
        except refused:
            var reason, original = refused^.take_parts()
            _ = original^
            raise reason^

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._unsafe_cell.try_clone(), self._unsafe_snapshots.try_clone()
        )

    @staticmethod
    def _find(entries: _Values[_Entry[Self.K, Self.V]], key: Self.K) -> Int:
        for index in range(len(entries)):
            if entries._unsafe_at(index).key.value() == key:
                return index
        return -1

    def get_now(
        self, mut journal: Journal, key: Self.K
    ) raises JournalError -> Optional[PreparedTxValue[Self.V]]:
        var snapshot = self._unsafe_cell.read(journal)
        var index = Self._find(snapshot.value(), key)
        if index < 0:
            return None
        try:
            return snapshot.value()._unsafe_at(index).value.try_clone()
        except error:
            raise JournalError(JournalError.Memory, error^)

    def len_now(self, mut journal: Journal) raises JournalError -> Int:
        var snapshot = self._unsafe_cell.read(journal)
        return len(snapshot.value())

    def insert_now(
        self,
        mut journal: Journal,
        key: PreparedTxValue[Self.K],
        value: PreparedTxValue[Self.V],
    ) raises JournalError -> Optional[PreparedTxValue[Self.V]]:
        var snapshot = self._unsafe_cell.read(journal)
        var index = Self._find(snapshot.value(), key.value())
        var previous: Optional[PreparedTxValue[Self.V]] = None
        var next: _Values[_Entry[Self.K, Self.V]]
        var length = len(snapshot.value())
        if length == Int.max and index < 0:
            raise JournalError(
                JournalError.Memory, MemoryError(MemoryError.InvalidRange)
            )
        try:
            next = _Values[_Entry[Self.K, Self.V]](
                self._unsafe_snapshots, length + Int(index < 0)
            )
            for position in range(length):
                ref entry = snapshot.value()._unsafe_at(position)
                if position == index:
                    previous = entry.value.try_clone()
                    # HashMap insertion retains the first equal key object.
                    next.append(
                        _Entry[Self.K, Self.V](
                            entry.key.try_clone(), value.try_clone()
                        )
                    )
                else:
                    next.append(entry.try_clone())
            if index < 0:
                next.append(
                    _Entry[Self.K, Self.V](key.try_clone(), value.try_clone())
                )
        except error:
            raise JournalError(JournalError.Memory, error^)
        self._unsafe_cell.write(journal, next^)
        return previous^

    def remove_now(
        self, mut journal: Journal, key: Self.K
    ) raises JournalError -> Optional[PreparedTxValue[Self.V]]:
        var snapshot = self._unsafe_cell.read(journal)
        var index = Self._find(snapshot.value(), key)
        var next: _Values[_Entry[Self.K, Self.V]]
        var previous: Optional[PreparedTxValue[Self.V]] = None
        # Rust stages a replacement snapshot even when no key is found.
        try:
            next = _Values[_Entry[Self.K, Self.V]](
                self._unsafe_snapshots, len(snapshot.value()) - Int(index >= 0)
            )
            for position in range(len(snapshot.value())):
                ref entry = snapshot.value()._unsafe_at(position)
                if position == index:
                    previous = entry.value.try_clone()
                else:
                    next.append(entry.try_clone())
        except error:
            raise JournalError(JournalError.Memory, error^)
        self._unsafe_cell.write(journal, next^)
        return previous^

    def get[
        E: Movable & Deinitable
    ](
        self, key: PreparedTxValue[Self.K], construction: PreparedMemory
    ) raises MemoryError -> Transaction[Optional[PreparedTxValue[Self.V]], E]:
        return Transaction[Optional[PreparedTxValue[Self.V]], E].from_body[
            Tuple[Self, PreparedTxValue[Self.K]], Self._get[E]
        ]((self.try_clone(), key.try_clone()), construction)

    @staticmethod
    def _get[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, PreparedTxValue[Self.K]], mut journal: Journal
    ) raises JournalError -> Outcome[Optional[PreparedTxValue[Self.V]], E]:
        return Outcome[Optional[PreparedTxValue[Self.V]], E].success(
            capture[0].get_now(journal, capture[1].value())
        )

    def insert[
        E: Movable & Deinitable
    ](
        self,
        key: PreparedTxValue[Self.K],
        value: PreparedTxValue[Self.V],
        construction: PreparedMemory,
    ) raises MemoryError -> Transaction[Optional[PreparedTxValue[Self.V]], E]:
        return Transaction[Optional[PreparedTxValue[Self.V]], E].from_body[
            Tuple[Self, PreparedTxValue[Self.K], PreparedTxValue[Self.V]],
            Self._insert[E],
        ]((self.try_clone(), key.try_clone(), value.try_clone()), construction)

    @staticmethod
    def _insert[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, PreparedTxValue[Self.K], PreparedTxValue[Self.V]],
        mut journal: Journal,
    ) raises JournalError -> Outcome[Optional[PreparedTxValue[Self.V]], E]:
        return Outcome[Optional[PreparedTxValue[Self.V]], E].success(
            capture[0].insert_now(journal, capture[1], capture[2])
        )

    def remove[
        E: Movable & Deinitable
    ](
        self, key: PreparedTxValue[Self.K], construction: PreparedMemory
    ) raises MemoryError -> Transaction[Optional[PreparedTxValue[Self.V]], E]:
        return Transaction[Optional[PreparedTxValue[Self.V]], E].from_body[
            Tuple[Self, PreparedTxValue[Self.K]], Self._remove[E]
        ]((self.try_clone(), key.try_clone()), construction)

    @staticmethod
    def _remove[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, PreparedTxValue[Self.K]], mut journal: Journal
    ) raises JournalError -> Outcome[Optional[PreparedTxValue[Self.V]], E]:
        return Outcome[Optional[PreparedTxValue[Self.V]], E].success(
            capture[0].remove_now(journal, capture[1].value())
        )

    def length[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        Int, E
    ]:
        return Transaction[Int, E].from_body[Self, Self._length[E]](
            self.try_clone(), construction
        )

    def len[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        Int, E
    ]:
        return self.length[E](construction)

    @staticmethod
    def _length[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        Int, E
    ]:
        return Outcome[Int, E].success(source.len_now(journal))


@fieldwise_init
struct TxHashSet[T: Movable & Deinitable & Equatable & Hashable](
    Movable, UnsafeAuditedCapture
):
    var _unsafe_map: TxHashMap[Self.T, Self.T]

    @staticmethod
    def new(domain: TransactionDomain) raises TransactionDomainError -> Self:
        return Self.prepare(domain, domain._unsafe_values)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def prepare(
        domain: TransactionDomain, snapshots: PreparedMemory
    ) raises TransactionDomainError -> Self:
        return Self(TxHashMap[Self.T, Self.T].prepare(domain, snapshots))

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_map.try_clone())

    def contains_now(
        self, mut journal: Journal, value: Self.T
    ) raises JournalError -> Bool:
        var found = self._unsafe_map.get_now(journal, value)
        return Bool(found)

    def insert_now(
        self, mut journal: Journal, value: PreparedTxValue[Self.T]
    ) raises JournalError -> Bool:
        var current = self._unsafe_map.get_now(journal, value.value())
        var inserted = not Bool(current)
        # Duplicate insertion keeps the original element owner, as HashSet does.
        if current:
            _ = self._unsafe_map.insert_now(
                journal, current.value(), current.value()
            )
        else:
            _ = self._unsafe_map.insert_now(journal, value, value)
        return inserted

    def remove_now(
        self, mut journal: Journal, value: Self.T
    ) raises JournalError -> Bool:
        var removed = self._unsafe_map.remove_now(journal, value)
        return Bool(removed)

    def contains[
        E: Movable & Deinitable
    ](
        self, value: PreparedTxValue[Self.T], construction: PreparedMemory
    ) raises MemoryError -> Transaction[Bool, E]:
        return Transaction[Bool, E].from_body[
            Tuple[Self, PreparedTxValue[Self.T]], Self._contains[E]
        ]((self.try_clone(), value.try_clone()), construction)

    @staticmethod
    def _contains[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, PreparedTxValue[Self.T]], mut journal: Journal
    ) raises JournalError -> Outcome[Bool, E]:
        return Outcome[Bool, E].success(
            capture[0].contains_now(journal, capture[1].value())
        )

    def insert[
        E: Movable & Deinitable
    ](
        self, value: PreparedTxValue[Self.T], construction: PreparedMemory
    ) raises MemoryError -> Transaction[Bool, E]:
        return Transaction[Bool, E].from_body[
            Tuple[Self, PreparedTxValue[Self.T]], Self._insert[E]
        ]((self.try_clone(), value.try_clone()), construction)

    @staticmethod
    def _insert[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, PreparedTxValue[Self.T]], mut journal: Journal
    ) raises JournalError -> Outcome[Bool, E]:
        return Outcome[Bool, E].success(
            capture[0].insert_now(journal, capture[1])
        )

    def remove[
        E: Movable & Deinitable
    ](
        self, value: PreparedTxValue[Self.T], construction: PreparedMemory
    ) raises MemoryError -> Transaction[Bool, E]:
        return Transaction[Bool, E].from_body[
            Tuple[Self, PreparedTxValue[Self.T]], Self._remove[E]
        ]((self.try_clone(), value.try_clone()), construction)

    @staticmethod
    def _remove[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, PreparedTxValue[Self.T]], mut journal: Journal
    ) raises JournalError -> Outcome[Bool, E]:
        return Outcome[Bool, E].success(
            capture[0].remove_now(journal, capture[1].value())
        )


@fieldwise_init
struct TxPriorityQueue[
    K: Movable & Deinitable & Comparable, V: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _unsafe_queue: TxQueue[_Entry[Self.K, Self.V]]

    @staticmethod
    def new(domain: TransactionDomain) raises TransactionDomainError -> Self:
        return Self.prepare(
            domain, domain._unsafe_values, domain._unsafe_values
        )

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.K]()
        require_tx_value[Self.V]()

    @staticmethod
    def prepare(
        domain: TransactionDomain,
        entries: PreparedMemory,
        snapshots: PreparedMemory,
    ) raises TransactionDomainError -> Self:
        return Self(
            TxQueue[_Entry[Self.K, Self.V]].prepare(domain, entries, snapshots)
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_queue.try_clone())

    def offer_now(
        self,
        mut journal: Journal,
        priority: PreparedTxValue[Self.K],
        value: PreparedTxValue[Self.V],
    ) raises JournalError:
        var snapshot = self._unsafe_queue.snapshot_now(journal)
        var index = len(snapshot.value())
        for position in range(len(snapshot.value())):
            if (
                priority.value()
                < snapshot.value()._unsafe_at(position).value().key.value()
            ):
                index = position
                break
        var entry: PreparedTxValue[_Entry[Self.K, Self.V]]
        try:
            var canonical_index = -1
            # BTreeMap::entry retains the first equal priority owner while its
            # bucket remains nonempty; snapshots clone handles, not K/V.
            for position in range(len(snapshot.value())):
                ref existing = snapshot.value()._unsafe_at(position).value().key
                if existing.value() == priority.value():
                    canonical_index = position
                    break
            var canonical = (
                snapshot.value()
                ._unsafe_at(canonical_index)
                .value()
                .key.try_clone() if canonical_index
                >= 0 else priority.try_clone()
            )
            var prepared = self._unsafe_queue.prepare_item(
                _Entry[Self.K, Self.V](canonical^, value.try_clone())
            )
            try:
                entry = prepared^.take()
            except refused:
                var reason, original = refused^.take_parts()
                _ = original^
                raise reason^
        except error:
            raise JournalError(JournalError.Memory, error^)
        self._unsafe_queue._insert_now(journal, entry, index)

    def take_now(
        self, mut journal: Journal
    ) raises JournalError -> Tuple[
        PreparedTxValue[Self.K], PreparedTxValue[Self.V]
    ]:
        var snapshot = self._unsafe_queue.snapshot_now(journal)
        if len(snapshot.value()) == 0:
            raise JournalError(JournalError.Retry, None)
        var result: Tuple[PreparedTxValue[Self.K], PreparedTxValue[Self.V]]
        try:
            ref selected = snapshot.value()._unsafe_at(0).value()
            result = selected.key.try_clone(), selected.value.try_clone()
        except error:
            raise JournalError(JournalError.Memory, error^)
        _ = self._unsafe_queue._remove_now(journal, 0)
        return result^

    def offer[
        E: Movable & Deinitable
    ](
        self,
        priority: PreparedTxValue[Self.K],
        value: PreparedTxValue[Self.V],
        construction: PreparedMemory,
    ) raises MemoryError -> Transaction[NoneType, E]:
        return Transaction[NoneType, E].from_body[
            Tuple[Self, PreparedTxValue[Self.K], PreparedTxValue[Self.V]],
            Self._offer[E],
        ](
            (self.try_clone(), priority.try_clone(), value.try_clone()),
            construction,
        )

    @staticmethod
    def _offer[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, PreparedTxValue[Self.K], PreparedTxValue[Self.V]],
        mut journal: Journal,
    ) raises JournalError -> Outcome[NoneType, E]:
        capture[0].offer_now(journal, capture[1], capture[2])
        return Outcome[NoneType, E].success(None)

    def take[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        Tuple[PreparedTxValue[Self.K], PreparedTxValue[Self.V]], E
    ]:
        return Transaction[
            Tuple[PreparedTxValue[Self.K], PreparedTxValue[Self.V]], E
        ].from_body[Self, Self._take[E]](self.try_clone(), construction)

    @staticmethod
    def _take[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        Tuple[PreparedTxValue[Self.K], PreparedTxValue[Self.V]], E
    ]:
        return Outcome[
            Tuple[PreparedTxValue[Self.K], PreparedTxValue[Self.V]], E
        ].success(source.take_now(journal))
