"""Transactional FIFO and chunk snapshots sharing immutable admitted items."""
from ..core.capture import UnsafeAuditedCapture
from ..core.outcome import Outcome
from ..memory.storage import PreparedMemory, MemoryError
from .core import (
    TransactionDomain,
    TransactionDomainError,
    TxRef,
    Journal,
    JournalError,
    PreparedTxValue,
    PreparedTxValueRefusal,
    require_tx_value,
)
from .transaction import Transaction
from .values import _Values


@fieldwise_init
struct PreparedTxQueueCapacity(ImplicitlyCopyable, Movable):
    var items: Int
    var snapshots: Int
    var items_per_snapshot: Int


@fieldwise_init
struct TxQueue[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _unsafe_cell: TxRef[_Values[PreparedTxValue[Self.T]]]
    var _unsafe_items: PreparedMemory
    var _unsafe_snapshots: PreparedMemory
    var _unsafe_limit: Optional[Int]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def prepare(
        domain: TransactionDomain,
        items: PreparedMemory,
        snapshots: PreparedMemory,
        limit: Optional[Int] = None,
    ) raises TransactionDomainError -> Self:
        require_tx_value[Self.T]()
        if limit and limit.value() <= 0:
            raise TransactionDomainError(
                TransactionDomainError.Memory,
                MemoryError(MemoryError.InvalidRange),
            )
        var snapshot: _Values[PreparedTxValue[Self.T]]
        var item_memory: PreparedMemory
        var snapshot_memory: PreparedMemory
        try:
            snapshot = _Values[PreparedTxValue[Self.T]](snapshots, 0)
            item_memory = items.try_clone()
            snapshot_memory = snapshots.try_clone()
        except error:
            raise TransactionDomainError(TransactionDomainError.Memory, error^)
        var prepared = TxRef[_Values[PreparedTxValue[Self.T]]].prepare(
            domain, snapshot^
        )
        try:
            return Self(prepared^.take(), item_memory^, snapshot_memory^, limit)
        except refused:
            var reason, original = refused^.take_parts()
            _ = original^
            raise reason^

    @staticmethod
    def new(domain: TransactionDomain) raises TransactionDomainError -> Self:
        return Self.prepare(
            domain, domain._unsafe_values, domain._unsafe_values
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._unsafe_cell.try_clone(),
            self._unsafe_items.try_clone(),
            self._unsafe_snapshots.try_clone(),
            self._unsafe_limit,
        )

    def prepare_item(
        self, var value: Self.T
    ) -> Outcome[PreparedTxValue[Self.T], PreparedTxValueRefusal[Self.T]]:
        try:
            var slot = self._unsafe_items.reserve[Self.T]()
            return Outcome[
                PreparedTxValue[Self.T], PreparedTxValueRefusal[Self.T]
            ].success(PreparedTxValue[Self.T](slot^.initialize(value^).share()))
        except error:
            return Outcome[
                PreparedTxValue[Self.T], PreparedTxValueRefusal[Self.T]
            ].failure(PreparedTxValueRefusal[Self.T](error^, value^))

    def snapshot_now(
        self, mut journal: Journal
    ) raises JournalError -> PreparedTxValue[_Values[PreparedTxValue[Self.T]]]:
        return self._unsafe_cell.read(journal)

    def len_now(self, mut journal: Journal) raises JournalError -> Int:
        var snapshot = self.snapshot_now(journal)
        return len(snapshot.value())

    def _insert_now(
        self, mut journal: Journal, item: PreparedTxValue[Self.T], index: Int
    ) raises JournalError:
        var snapshot = self.snapshot_now(journal)
        var length = len(snapshot.value())
        if index < 0 or index > length:
            raise JournalError(
                JournalError.Memory, MemoryError(MemoryError.InvalidRange)
            )
        if length == Int.max or (
            self._unsafe_limit and length == self._unsafe_limit.value()
        ):
            raise JournalError(
                JournalError.Memory, MemoryError(MemoryError.NoSlot)
            )
        var next: _Values[PreparedTxValue[Self.T]]
        try:
            next = _Values[PreparedTxValue[Self.T]](
                self._unsafe_snapshots, length + 1
            )
            for position in range(length + 1):
                if position == index:
                    next.append(item.try_clone())
                else:
                    var source = position if position < index else position - 1
                    next.append(snapshot.value()._unsafe_at(source).try_clone())
        except error:
            raise JournalError(JournalError.Memory, error^)
        self._unsafe_cell.write(journal, next^)

    def offer_now(
        self, mut journal: Journal, item: PreparedTxValue[Self.T]
    ) raises JournalError:
        self._insert_now(journal, item, self.len_now(journal))

    def _remove_now(
        self, mut journal: Journal, index: Int
    ) raises JournalError -> PreparedTxValue[Self.T]:
        var snapshot = self.snapshot_now(journal)
        var length = len(snapshot.value())
        if index < 0 or index >= length:
            raise JournalError(
                JournalError.Memory, MemoryError(MemoryError.InvalidRange)
            )
        var selected: PreparedTxValue[Self.T]
        var next: _Values[PreparedTxValue[Self.T]]
        try:
            selected = snapshot.value()._unsafe_at(index).try_clone()
            next = _Values[PreparedTxValue[Self.T]](
                self._unsafe_snapshots, length - 1
            )
            for position in range(length):
                if position != index:
                    next.append(
                        snapshot.value()._unsafe_at(position).try_clone()
                    )
        except error:
            raise JournalError(JournalError.Memory, error^)
        self._unsafe_cell.write(journal, next^)
        return selected^

    def take_now(
        self, mut journal: Journal
    ) raises JournalError -> PreparedTxValue[Self.T]:
        if self.len_now(journal) == 0:
            raise JournalError(JournalError.Retry, None)
        return self._remove_now(journal, 0)

    def offer[
        E: Movable & Deinitable
    ](
        self, item: PreparedTxValue[Self.T], construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, E]:
        return Transaction[NoneType, E].from_body[
            Tuple[Self, PreparedTxValue[Self.T]], Self._offer[E]
        ]((self.try_clone(), item.try_clone()), construction)

    @staticmethod
    def _offer[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, PreparedTxValue[Self.T]], mut journal: Journal
    ) raises JournalError -> Outcome[NoneType, E]:
        capture[0].offer_now(journal, capture[1])
        return Outcome[NoneType, E].success(None)

    def take[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        PreparedTxValue[Self.T], E
    ]:
        return Transaction[PreparedTxValue[Self.T], E].from_body[
            Self, Self._take[E]
        ](self.try_clone(), construction)

    @staticmethod
    def _take[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        PreparedTxValue[Self.T], E
    ]:
        return Outcome[PreparedTxValue[Self.T], E].success(
            source.take_now(journal)
        )

    def len[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        Int, E
    ]:
        return self.length[E](construction)

    def length[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        Int, E
    ]:
        return Transaction[Int, E].from_body[Self, Self._length[E]](
            self.try_clone(), construction
        )

    @staticmethod
    def _length[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        Int, E
    ]:
        return Outcome[Int, E].success(source.len_now(journal))

    def snapshot[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        PreparedTxValue[_Values[PreparedTxValue[Self.T]]], E
    ]:
        return Transaction[
            PreparedTxValue[_Values[PreparedTxValue[Self.T]]], E
        ].from_body[Self, Self._snapshot[E]](self.try_clone(), construction)

    @staticmethod
    def _snapshot[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        PreparedTxValue[_Values[PreparedTxValue[Self.T]]], E
    ]:
        return Outcome[
            PreparedTxValue[_Values[PreparedTxValue[Self.T]]], E
        ].success(source.snapshot_now(journal))


@fieldwise_init
struct TxChunk[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var queue: TxQueue[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def prepare(
        domain: TransactionDomain,
        items: PreparedMemory,
        snapshots: PreparedMemory,
    ) raises TransactionDomainError -> Self:
        return Self(TxQueue[Self.T].prepare(domain, items, snapshots))

    @staticmethod
    def new(domain: TransactionDomain) raises TransactionDomainError -> Self:
        return Self(TxQueue[Self.T].new(domain))

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.queue.try_clone())

    def append[
        E: Movable & Deinitable
    ](
        self, item: PreparedTxValue[Self.T], construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, E]:
        return self.queue.offer[E](item, construction)

    def snapshot[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        PreparedTxValue[_Values[PreparedTxValue[Self.T]]], E
    ]:
        return self.queue.snapshot[E](construction)

    def pop_now(
        self, mut journal: Journal
    ) raises JournalError -> Optional[PreparedTxValue[Self.T]]:
        var length = self.queue.len_now(journal)
        if length == 0:
            var next: _Values[PreparedTxValue[Self.T]]
            try:
                next = _Values[PreparedTxValue[Self.T]](
                    self.queue._unsafe_snapshots, 0
                )
            except error:
                raise JournalError(JournalError.Memory, error^)
            self.queue._unsafe_cell.write(journal, next^)
            return None
        return self.queue._remove_now(journal, length - 1)

    def pop[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        Optional[PreparedTxValue[Self.T]], E
    ]:
        return Transaction[Optional[PreparedTxValue[Self.T]], E].from_body[
            Self, Self._pop[E]
        ](self.try_clone(), construction)

    @staticmethod
    def _pop[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        Optional[PreparedTxValue[Self.T]], E
    ]:
        return Outcome[Optional[PreparedTxValue[Self.T]], E].success(
            source.pop_now(journal)
        )


from std.sys import size_of, align_of
from .core import PreparedTxValuePool, TxValue
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    RegionKey,
    SlotPool,
    PoolLease,
    _checked_add,
    _aligned,
)
from ..memory.buffer import PreparedValues
from ..cache.index import _prepare_rows, _row_bytes


@fieldwise_init
struct _QueueSnapshot[T: Movable & Deinitable](
    Movable, Sized, TxValue, UnsafeAuditedCapture
):
    var row: PoolLease[PreparedValues[PreparedTxValue[Self.T]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def audit_tx_value():
        require_tx_value[Self.T]()

    def __len__(self) -> Int:
        return len(self.row.value())

    def capacity(self) -> Int:
        return self.row.value().capacity()

    def get(
        ref self, index: Int
    ) raises MemoryError -> ref[
        PreparedValues[PreparedTxValue[Self.T]]._InteriorOrigin[
            origin_of(self.row)
        ]
    ] PreparedTxValue[Self.T]:
        return self.row.value().get(index)

    def __deinit__(deinit self):
        while len(self.row.value()):
            _ = self.row.value().pop()
        _ = self.row^


struct _Items[T: Movable & Deinitable]:
    pass


struct _Versions[T: Movable & Deinitable]:
    pass


struct _Rows[T: Movable & Deinitable]:
    pass


@fieldwise_init
struct PreparedTxQueueStorage[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var items: PreparedTxValuePool[Self.T]
    var versions: PreparedTxValuePool[_QueueSnapshot[Self.T]]
    var snapshots: SlotPool[PreparedValues[PreparedTxValue[Self.T]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def storage_bytes(
        capacity: PreparedTxQueueCapacity,
    ) raises MemoryError -> Int:
        if (
            min(capacity.items, capacity.snapshots, capacity.items_per_snapshot)
            <= 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var total = PreparedMemory.storage_bytes(0, 0)
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            PreparedMemory.storage_bytes(
                capacity.items,
                size_of[Self.T](),
                max(CACHE_LINE_ALIGNMENT, align_of[Self.T]()),
            ),
        )
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            PreparedMemory.storage_bytes(
                capacity.snapshots,
                size_of[_QueueSnapshot[Self.T]](),
                max(CACHE_LINE_ALIGNMENT, align_of[_QueueSnapshot[Self.T]]()),
            ),
        )
        return _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            _row_bytes[PreparedTxValue[Self.T]](
                capacity.snapshots, capacity.items_per_snapshot
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PreparedTxQueueCapacity
    ) raises MemoryError -> Self:
        require_tx_value[Self.T]()
        _ = Self.storage_bytes(capacity)
        var items = plan.partition(
            Partition[_Items[Self.T]](
                capacity.items,
                size_of[Self.T](),
                max(CACHE_LINE_ALIGNMENT, align_of[Self.T]()),
            )
        )
        var versions = plan.partition(
            Partition[_Versions[Self.T]](
                capacity.snapshots,
                size_of[_QueueSnapshot[Self.T]](),
                max(CACHE_LINE_ALIGNMENT, align_of[_QueueSnapshot[Self.T]]()),
            )
        )
        var rows = _prepare_rows[PreparedTxValue[Self.T], _Rows[Self.T]](
            plan, capacity.snapshots, capacity.items_per_snapshot
        )
        return Self(
            PreparedTxValuePool[Self.T](
                items.select(RegionKey[_Items[Self.T]]()).try_clone()
            ),
            PreparedTxValuePool[_QueueSnapshot[Self.T]](
                versions.select(RegionKey[_Versions[Self.T]]()).try_clone()
            ),
            rows^,
        )

    def into_parts(
        deinit self,
    ) -> Tuple[
        PreparedTxValuePool[Self.T],
        PreparedTxValuePool[_QueueSnapshot[Self.T]],
        SlotPool[PreparedValues[PreparedTxValue[Self.T]]],
    ]:
        return self.items^, self.versions^, self.snapshots^


@fieldwise_init
struct PreparedTxQueue[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _cell: TxRef[_QueueSnapshot[Self.T]]
    var _items: PreparedTxValuePool[Self.T]
    var _snapshots: SlotPool[PreparedValues[PreparedTxValue[Self.T]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def new(
        domain: TransactionDomain, var storage: PreparedTxQueueStorage[Self.T]
    ) raises TransactionDomainError -> Self:
        var items, versions, snapshots = storage^.into_parts()
        var initial: _QueueSnapshot[Self.T]
        try:
            initial = _QueueSnapshot[Self.T](snapshots.try_checkout())
        except error:
            raise TransactionDomainError(TransactionDomainError.Memory, error^)
        var prepared = TxRef[_QueueSnapshot[Self.T]].prepare_in(
            domain, versions, initial^
        )
        var cell: TxRef[_QueueSnapshot[Self.T]]
        try:
            cell = prepared^.take()
        except refused:
            var reason, original = refused^.take_parts()
            _ = original^
            raise reason^
        return Self(cell^, items^, snapshots^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._cell.try_clone(),
            self._items.try_clone(),
            self._snapshots.try_clone(),
        )

    def prepare_item(
        self, var value: Self.T
    ) -> Outcome[PreparedTxValue[Self.T], PreparedTxValueRefusal[Self.T]]:
        return self._items.try_store(value^)

    def _owns(self, item: PreparedTxValue[Self.T]) -> Bool:
        return (
            item._unsafe_owner._unsafe_header
            == self._items.memory._unsafe_header
        )

    def snapshot_now(
        self, mut journal: Journal
    ) raises JournalError -> PreparedTxValue[_QueueSnapshot[Self.T]]:
        return self._cell.read(journal)

    def len_now(self, mut journal: Journal) raises JournalError -> Int:
        var current = self.snapshot_now(journal)
        return len(current.value())

    def offer_now(
        self, mut journal: Journal, item: PreparedTxValue[Self.T]
    ) raises JournalError:
        if not self._owns(item):
            raise JournalError(
                JournalError.Memory,
                MemoryError(MemoryError.UnsupportedRunContract),
            )
        var current = self.snapshot_now(journal)
        if len(current.value()) == current.value().capacity():
            raise JournalError(
                JournalError.Memory,
                MemoryError(MemoryError.CollectionReservationFailed),
            )
        var next: _QueueSnapshot[Self.T]
        try:
            next = _QueueSnapshot[Self.T](self._snapshots.try_checkout())
            for index in range(len(current.value())):
                next.row.value().append(
                    current.value().row.value()._unsafe_at(index).try_clone()
                )
            next.row.value().append(item.try_clone())
        except error:
            raise JournalError(JournalError.Memory, error^)
        self._cell.write(journal, next^)

    def take_now(
        self, mut journal: Journal
    ) raises JournalError -> PreparedTxValue[Self.T]:
        var current = self.snapshot_now(journal)
        if not len(current.value()):
            raise JournalError(JournalError.Retry, None)
        var next: _QueueSnapshot[Self.T]
        var first: PreparedTxValue[Self.T]
        try:
            next = _QueueSnapshot[Self.T](self._snapshots.try_checkout())
            for index in range(1, len(current.value())):
                next.row.value().append(
                    current.value().row.value()._unsafe_at(index).try_clone()
                )
            first = current.value().row.value()._unsafe_at(0).try_clone()
        except error:
            raise JournalError(JournalError.Memory, error^)
        self._cell.write(journal, next^)
        return first^

    def offer[
        E: Movable & Deinitable
    ](
        self, item: PreparedTxValue[Self.T], construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, E]:
        if not self._owns(item):
            raise MemoryError(MemoryError.UnsupportedRunContract)
        return Transaction[NoneType, E].from_body[
            Tuple[Self, PreparedTxValue[Self.T]], Self._offer[E]
        ]((self.try_clone(), item.try_clone()), construction)

    @staticmethod
    def _offer[
        E: Movable & Deinitable
    ](
        capture: Tuple[Self, PreparedTxValue[Self.T]], mut journal: Journal
    ) raises JournalError -> Outcome[NoneType, E]:
        capture[0].offer_now(journal, capture[1])
        return .success(None)

    def take[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        PreparedTxValue[Self.T], E
    ]:
        return Transaction[PreparedTxValue[Self.T], E].from_body[
            Self, Self._take[E]
        ](self.try_clone(), construction)

    @staticmethod
    def _take[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        PreparedTxValue[Self.T], E
    ]:
        return .success(source.take_now(journal))

    def len[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        Int, E
    ]:
        return Transaction[Int, E].from_body[Self, Self._len[E]](
            self.try_clone(), construction
        )

    def length[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        Int, E
    ]:
        return self.len[E](construction)

    @staticmethod
    def _len[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        Int, E
    ]:
        return .success(source.len_now(journal))

    def snapshot[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        PreparedTxValue[_QueueSnapshot[Self.T]], E
    ]:
        return Transaction[
            PreparedTxValue[_QueueSnapshot[Self.T]], E
        ].from_body[Self, Self._snapshot[E]](self.try_clone(), construction)

    @staticmethod
    def _snapshot[
        E: Movable & Deinitable
    ](source: Self, mut journal: Journal) raises JournalError -> Outcome[
        PreparedTxValue[_QueueSnapshot[Self.T]], E
    ]:
        return .success(source.snapshot_now(journal))
