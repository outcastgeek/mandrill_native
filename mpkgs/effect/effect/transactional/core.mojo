"""Prepared immutable transaction values and one optimistic domain journal."""
from std.atomic import Atomic, Ordering
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
    ErasedLease,
    Reservation,
)
from ..runtime.wake import _RunWake
from ..runtime.poll import RunContext
from ..memory.storage import (
    SlotPool,
    PoolLease,
    MemoryPlan,
    Partition,
    _checked_mul,
    _checked_add,
)
from std.sys import size_of, align_of


trait TxValue(Deinitable, Movable):
    """Unsafe opt-in: aliases cannot mutate the value outside transactions.

    Implementations audit every application field recursively. This is an
    immutability promise, stronger than ownership and not inferred from it.
    """

    @staticmethod
    def audit_tx_value():
        ...


def require_tx_value[T: Movable & Deinitable]():
    from .value_shapes import _stdlib_tx_value

    require_owned_capture[T]()
    comptime if (
        T == NoneType
        or T == Bool
        or T == Int
        or T == UInt
        or T == Int8
        or T == Int16
        or T == Int32
        or T == Int64
        or T == UInt8
        or T == UInt16
        or T == UInt32
        or T == UInt64
        or T == UInt128
        or T == Int128
        or T == Float32
        or T == Float64
        or T == StaticString
        or T == String
    ):
        pass
    elif conforms_to(T, TxValue):
        T.audit_tx_value()
    elif _stdlib_tx_value[T]():
        pass
    else:
        comptime assert (
            False
        ), "transaction values require immutable TxValue evidence"


@fieldwise_init
struct JournalError(Movable, Writable):
    comptime MixedDomain = 1
    comptime Conflict = 2
    comptime VersionExhausted = 3
    comptime Memory = 4
    comptime Retry = 5
    comptime Cancelled = 6
    var code: Int
    var memory: Optional[MemoryError]

    def write_to(self, mut writer: Some[Writer]):
        writer.write("transaction journal error ", self.code)


@fieldwise_init
struct PreparedTransactionCapacity(ImplicitlyCopyable, Movable):
    var cells: Int
    var reads: Int
    var writes: Int
    var journals: Int
    var retry_waiters: Int


@fieldwise_init
struct TransactionDomainError(Movable, Writable):
    comptime Capacity = 1
    comptime IdentityExhausted = 2
    comptime Memory = 3
    var code: Int
    var memory: Optional[MemoryError]

    def write_to(self, mut writer: Some[Writer]):
        writer.write("transaction domain error ", self.code)


@fieldwise_init
struct _RetryRecord(Movable):
    var previous: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var next: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var linked: Bool
    var signaled: Bool
    var wake: Optional[_RunWake]
    var notified_epoch: UInt64
    var admitted: Bool


struct _Domain(Movable):
    var gate: BlockingSpinLock
    var epoch: Atomic[UInt64]
    var next_id: UInt64
    var waiters: Optional[Pointer[_RetryRecord, MutUnsafeUntrackedOrigin]]
    var capacity: PreparedTransactionCapacity
    var prepared: Bool
    var cells: Int
    var journals: Int
    var retry_waiters: Int

    def __init__(
        out self, capacity: PreparedTransactionCapacity, prepared: Bool = True
    ):
        self.gate = BlockingSpinLock()
        self.epoch = Atomic[UInt64](0)
        self.next_id = 0
        self.waiters = None
        self.capacity = capacity
        self.prepared = prepared
        self.cells = 0
        self.journals = 0
        self.retry_waiters = 0

    def unlink(mut self, record: Pointer[_RetryRecord, MutUnsafeUntrackedOrigin]):
        if not record[].linked:
            return
        if case .some(previous) = record[].previous:
            previous[].next = record[].next
        else:
            self.waiters = record[].next
        if case .some(next_record) = record[].next:
            next_record[].previous = record[].previous
        record[].linked = False
        record[].previous = None
        record[].next = None


struct _JournalRows:
    pass


struct _JournalRecords:
    pass


struct _CellRows:
    pass


struct _RetryRows:
    pass


def _prepare_cell_memory(
    memory: PreparedMemory, count: Int
) raises MemoryError -> PreparedMemory:
    var shape = Partition[_CellRows](
        count,
        size_of[_Cell[NoneType]](),
        max(CACHE_LINE_ALIGNMENT, align_of[_Cell[NoneType]]()),
    )
    var plan = MemoryPlan(
        _checked_add(PreparedMemory.storage_bytes(0, 0), shape.storage_bytes()),
        backing=memory,
    )
    var region = plan.partition(shape)
    return region._memory.try_clone()


def _prepare_retry_memory(
    memory: PreparedMemory, count: Int
) raises MemoryError -> PreparedMemory:
    var shape = Partition[_RetryRows](
        count,
        size_of[_RetryRecord](),
        max(CACHE_LINE_ALIGNMENT, align_of[_RetryRecord]()),
    )
    var plan = MemoryPlan(
        _checked_add(PreparedMemory.storage_bytes(0, 0), shape.storage_bytes()),
        backing=memory,
    )
    var region = plan.partition(shape)
    return region._memory.try_clone()


def _journal_backing_bytes(
    capacity: PreparedTransactionCapacity, count: Int
) raises MemoryError -> Int:
    var root = PreparedMemory.storage_bytes(0, 0)
    var rows = Partition[_JournalRows](
        count,
        size_of[_JournalBacking](),
        max(CACHE_LINE_ALIGNMENT, align_of[_JournalBacking]()),
    )
    var records = Partition[_JournalRecords](
        _checked_mul(capacity.reads, 2),
        max(size_of[_Entry](), size_of[_Visit[NoneType]]()),
        max(
            CACHE_LINE_ALIGNMENT,
            max(align_of[_Entry](), align_of[_Visit[NoneType]]()),
        ),
    )
    return _checked_add(
        _checked_add(root, rows.storage_bytes()),
        _checked_mul(count, _checked_add(root, records.storage_bytes())),
    )


@fieldwise_init
struct _JournalBacking(Movable):
    var memory: PreparedMemory


def _prepare_journal_backings(
    memory: PreparedMemory,
    capacity: PreparedTransactionCapacity,
    count: Optional[Int] = None,
) raises MemoryError -> SlotPool[_JournalBacking]:
    var instances = capacity.journals if not count else count.value()
    var rows = Partition[_JournalRows](
        instances,
        size_of[_JournalBacking](),
        max(CACHE_LINE_ALIGNMENT, align_of[_JournalBacking]()),
    )
    var plan = MemoryPlan(
        _checked_add(PreparedMemory.storage_bytes(0, 0), rows.storage_bytes()),
        backing=memory,
    )
    var region = plan.partition(rows)
    var slots = _checked_mul(capacity.reads, 2)
    var width = max(size_of[_Entry](), size_of[_Visit[NoneType]]())
    var alignment = max(
        CACHE_LINE_ALIGNMENT,
        max(align_of[_Entry](), align_of[_Visit[NoneType]]()),
    )

    def initialize(
        index: Int,
    ) raises MemoryError {memory, slots, width, alignment} -> _JournalBacking:
        var records = Partition[_JournalRecords](slots, width, alignment)
        var backing = MemoryPlan(
            _checked_add(
                PreparedMemory.storage_bytes(0, 0), records.storage_bytes()
            ),
            backing=memory,
        )
        var selected = backing.partition(records)
        return _JournalBacking(selected._memory.try_clone())

    return region^.prepare_pool[_JournalBacking](initialize)


struct TransactionDomain(Movable, UnsafeAuditedCapture):
    var _unsafe_state: SharedSlot[_Domain]
    var _unsafe_cells: PreparedMemory
    var _unsafe_values: PreparedMemory
    var _unsafe_journals: PreparedMemory
    var _unsafe_journal_pool: Optional[SlotPool[_JournalBacking]]
    var _unsafe_cleanup_pool: Optional[SlotPool[_ReleaseControl]]
    var _unsafe_observed_pool: Optional[SlotPool[_JournalBacking]]
    var _unsafe_retry_memory: Optional[PreparedMemory]

    def __init__(
        out self,
        var state: SharedSlot[_Domain],
        var cells: PreparedMemory,
        var values: PreparedMemory,
        var journals: PreparedMemory,
        var backing: Optional[SlotPool[_JournalBacking]] = None,
        var cleanup: Optional[SlotPool[_ReleaseControl]] = None,
        var observed: Optional[SlotPool[_JournalBacking]] = None,
        var retry: Optional[PreparedMemory] = None,
    ):
        self._unsafe_state = state^
        self._unsafe_cells = cells^
        self._unsafe_values = values^
        self._unsafe_journals = journals^
        self._unsafe_journal_pool = backing^
        self._unsafe_cleanup_pool = cleanup^
        self._unsafe_observed_pool = observed^
        self._unsafe_retry_memory = retry^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Counted domain metadata and selected memories own all record links.
        pass

    @staticmethod
    def storage_bytes(
        capacity: PreparedTransactionCapacity,
    ) raises MemoryError -> Int:
        """Startup metadata/backing only; application T payload storage is separate.
        """
        if (
            capacity.cells <= 0
            or capacity.reads <= 0
            or capacity.writes <= 0
            or capacity.journals <= 0
            or capacity.retry_waiters <= 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        var root = PreparedMemory.storage_bytes(0, 0)
        var cells = Partition[_CellRows](
            capacity.cells,
            size_of[_Cell[NoneType]](),
            max(CACHE_LINE_ALIGNMENT, align_of[_Cell[NoneType]]()),
        )
        var cleanup = Partition[_CleanupRows](
            capacity.journals,
            size_of[_ReleaseControl](),
            max(CACHE_LINE_ALIGNMENT, align_of[_ReleaseControl]()),
        )
        var retry = Partition[_RetryRows](
            capacity.retry_waiters,
            size_of[_RetryRecord](),
            max(CACHE_LINE_ALIGNMENT, align_of[_RetryRecord]()),
        )
        var total = PreparedMemory.storage_bytes(
            1,
            size_of[_Domain](),
            max(CACHE_LINE_ALIGNMENT, align_of[_Domain]()),
        )
        total = _checked_add(total, _checked_add(root, cells.storage_bytes()))
        total = _checked_add(
            total, _journal_backing_bytes(capacity, capacity.journals)
        )
        total = _checked_add(total, _checked_add(root, cleanup.storage_bytes()))
        total = _checked_add(
            total, _journal_backing_bytes(capacity, capacity.retry_waiters)
        )
        return _checked_add(total, _checked_add(root, retry.storage_bytes()))

    @staticmethod
    def prepare(
        control: PreparedMemory,
        cells: PreparedMemory,
        values: PreparedMemory,
        journals: PreparedMemory,
        capacity: PreparedTransactionCapacity,
    ) raises MemoryError -> Self:
        if (
            capacity.cells <= 0
            or capacity.reads <= 0
            or capacity.writes <= 0
            or capacity.journals <= 0
            or capacity.retry_waiters <= 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        var cell_memory = _prepare_cell_memory(cells, capacity.cells)
        var value_memory = values.try_clone()
        var journal_memory = journals.try_clone()
        var backing = _prepare_journal_backings(journals, capacity)
        var cleanup = _prepare_cleanup_controls(journals, capacity.journals)
        var observed = _prepare_journal_backings(
            journals, capacity, capacity.retry_waiters
        )
        var retry = _prepare_retry_memory(journals, capacity.retry_waiters)
        return Self(
            control.reserve[_Domain]()
            .initialize(_Domain(capacity, True))
            .share(),
            cell_memory^,
            value_memory^,
            journal_memory^,
            backing^,
            cleanup^,
            observed^,
            retry^,
        )

    @staticmethod
    def new(capacity: Int, memory: PreparedMemory) raises MemoryError -> Self:
        if capacity <= 0:
            raise MemoryError(MemoryError.InvalidRange, capacity, 0)
        var cells = memory.try_clone()
        var values = memory.try_clone()
        var journals = memory.try_clone()
        # Only the cell bound applies to an ordinary domain. Zero metadata in
        # the other fields represents absent prepared limits, never a quota.
        var limits = PreparedTransactionCapacity(capacity, 0, 0, 0, 0)
        return Self(
            memory.reserve[_Domain]()
            .initialize(_Domain(limits, False))
            .share(),
            cells^,
            values^,
            journals^,
        )

    def is_prepared(self) -> Bool:
        return self._unsafe_state.value().prepared

    def reference[
        T: Movable & Deinitable
    ](self, var initial: T) -> Outcome[TxRef[T], TxRefRefusal[T]]:
        return TxRef[T].prepare(self, initial^)

    def try_clone(self) raises MemoryError -> Self:
        var backing: Optional[SlotPool[_JournalBacking]] = None
        if self._unsafe_journal_pool:
            backing = self._unsafe_journal_pool.value().try_clone()
        var cleanup: Optional[SlotPool[_ReleaseControl]] = None
        if self._unsafe_cleanup_pool:
            cleanup = self._unsafe_cleanup_pool.value().try_clone()
        var observed: Optional[SlotPool[_JournalBacking]] = None
        if self._unsafe_observed_pool:
            observed = self._unsafe_observed_pool.value().try_clone()
        var retry: Optional[PreparedMemory] = None
        if self._unsafe_retry_memory:
            retry = self._unsafe_retry_memory.value().try_clone()
        return Self(
            self._unsafe_state.try_clone(),
            self._unsafe_cells.try_clone(),
            self._unsafe_values.try_clone(),
            self._unsafe_journals.try_clone(),
            backing^,
            cleanup^,
            observed^,
            retry^,
        )

    def reserve_retry_record(
        self,
    ) raises MemoryError -> Reservation[_RetryRecord]:
        if self._unsafe_retry_memory:
            return self._unsafe_retry_memory.value().reserve[_RetryRecord]()
        return self._unsafe_journals.reserve[_RetryRecord]()

    def reserve_cleanup(self) raises MemoryError -> Optional[ReleaseJournal]:
        if not self.is_prepared():
            return None
        if not self._unsafe_cleanup_pool:
            raise MemoryError(MemoryError.InvalidLayout)
        var slot = self._unsafe_cleanup_pool.value().try_checkout()
        var journal = Journal(self)
        slot.value().journal = journal^
        return ReleaseJournal(slot^.share())

    def epoch(self) -> UInt64:
        return self._unsafe_state.value().epoch.load[
            ordering=Ordering.acquire
        ]()

    def _notify(self):
        # Detach registrations before resuming their owning coroutines. Never
        # carry an unpinned next pointer across a reentrant notification.
        comptime _NOTIFY_BATCH = 16
        var state = self._unsafe_state._unsafe_mut_pointer()
        var target = self.epoch()
        var wakes = Array[Optional[_RunWake], _NOTIFY_BATCH]()
        while True:
            var count = 0
            var more = False
            with BlockingScopedLock(state[].gate):
                var cursor = state[].waiters
                while cursor:
                    var record = cursor.value()
                    cursor = record[].next
                    if record[].notified_epoch >= target:
                        continue
                    if count == _NOTIFY_BATCH:
                        more = True
                        break
                    state[].unlink(record)
                    record[].signaled = True
                    record[].notified_epoch = target
                    if record[].wake:
                        wakes[count] = record[].wake.take()
                        count += 1
            for index in range(count):
                var ready = wakes[index].take()
                ready.notify()
                _ = ready^
            if not more:
                return


@fieldwise_init
struct PreparedTxValue[T: Movable & Deinitable](
    Movable, TxValue, UnsafeAuditedCapture
):
    var _unsafe_owner: SharedSlot[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def audit_tx_value():
        require_tx_value[Self.T]()

    def value(self) -> ref[self] Self.T:
        return self._unsafe_owner.value()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_owner.try_clone())


@fieldwise_init
struct PreparedTxValuePool[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def storage_bytes(
        values: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        from std.sys import size_of, align_of
        from ..memory.storage import (
            Partition,
            _checked_add,
            _validate_alignment,
        )

        if values <= 0:
            raise MemoryError(MemoryError.InvalidRange, values, 0)
        _validate_alignment(alignment, align_of[Self.T]())
        var shape = Partition[_PreparedPayloads[Self.T]](
            values, size_of[Self.T](), alignment
        )
        return _checked_add(
            PreparedMemory.storage_bytes(0, 0, alignment),
            shape.storage_bytes(),
        )

    @staticmethod
    def prepare(
        memory: PreparedMemory,
        values: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        from std.sys import size_of, align_of
        from ..memory.storage import (
            MemoryPlan,
            Partition,
            RegionKey,
            _validate_alignment,
        )

        require_tx_value[Self.T]()
        _validate_alignment(alignment, align_of[Self.T]())
        var plan = MemoryPlan(
            Self.storage_bytes(values, alignment),
            alignment=alignment,
            backing=memory,
        )
        var region = plan.partition(
            Partition[_PreparedPayloads[Self.T]](
                values, size_of[Self.T](), alignment
            )
        )
        return Self(
            region.select(RegionKey[_PreparedPayloads[Self.T]]()).try_clone()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.memory.try_clone())

    def try_store(
        self, var value: Self.T
    ) -> Outcome[PreparedTxValue[Self.T], PreparedTxValueRefusal[Self.T]]:
        require_tx_value[Self.T]()
        var slot: Reservation[Self.T]
        try:
            slot = self.memory.reserve[Self.T]()
        except error:
            return Outcome[
                PreparedTxValue[Self.T], PreparedTxValueRefusal[Self.T]
            ].failure(PreparedTxValueRefusal[Self.T](error^, value^))
        return Outcome[
            PreparedTxValue[Self.T], PreparedTxValueRefusal[Self.T]
        ].success(PreparedTxValue[Self.T](slot^.initialize(value^).share()))

    def store(
        self, var value: Self.T
    ) raises MemoryError -> PreparedTxValue[Self.T]:
        require_tx_value[Self.T]()
        return PreparedTxValue[Self.T](
            self.memory.reserve[Self.T]().initialize(value^).share()
        )


@fieldwise_init
struct PreparedTxValueRefusal[T: Movable & Deinitable](Movable):
    var reason: MemoryError
    var value: Self.T

    def take_parts(deinit self) -> Tuple[MemoryError, Self.T]:
        return self.reason^, self.value^


@fieldwise_init
struct _Cell[T: Movable & Deinitable](Movable):
    var domain: SharedSlot[_Domain]
    var id: UInt64
    var version: UInt64
    var current: SharedSlot[Self.T]

    def __deinit__(deinit self):
        var state = self.domain._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            state[].cells -= 1
        _ = self.domain

    def replace(
        mut self, var next: SharedSlot[Self.T], version: UInt64
    ) -> SharedSlot[Self.T]:
        var previous = self.current^
        self.current = next^
        self.version = version
        return previous^


@fieldwise_init
struct TxRefRefusal[T: Movable & Deinitable](Movable):
    var reason: TransactionDomainError
    var initial: Self.T

    def take_parts(deinit self) -> Tuple[TransactionDomainError, Self.T]:
        return self.reason^, self.initial^


@fieldwise_init
struct TxRef[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _unsafe_cell: SharedSlot[_Cell[Self.T]]
    var _unsafe_values: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def prepare(
        domain: TransactionDomain, var initial: Self.T
    ) -> Outcome[Self, TxRefRefusal[Self.T]]:
        return Self._prepare(domain, domain._unsafe_values, initial^)

    @staticmethod
    def prepare_in(
        domain: TransactionDomain,
        values: PreparedTxValuePool[Self.T],
        var initial: Self.T,
    ) -> Outcome[Self, TxRefRefusal[Self.T]]:
        return Self._prepare(domain, values.memory, initial^)

    @staticmethod
    def _prepare(
        domain: TransactionDomain, values: PreparedMemory, var initial: Self.T
    ) -> Outcome[Self, TxRefRefusal[Self.T]]:
        require_tx_value[Self.T]()
        comptime assert (
            size_of[_Cell[Self.T]]() == size_of[_Cell[NoneType]]()
        ), "cell storage layout is independent of the retained payload type"
        comptime assert (
            align_of[_Cell[Self.T]]() == align_of[_Cell[NoneType]]()
        ), "cell storage alignment is independent of the retained payload type"
        try:
            var value = values.reserve[Self.T]()
            var memory = values.try_clone()
            var owner = domain._unsafe_state.try_clone()
            var state = domain._unsafe_state._unsafe_mut_pointer()
            var id: UInt64
            var cell: Reservation[_Cell[Self.T]]
            with BlockingScopedLock(state[].gate):
                if state[].cells == state[].capacity.cells:
                    return Outcome[Self, TxRefRefusal[Self.T]].failure(
                        TxRefRefusal[Self.T](
                            TransactionDomainError(
                                TransactionDomainError.Capacity, None
                            ),
                            initial^,
                        )
                    )
                if state[].next_id == UInt64.max:
                    return Outcome[Self, TxRefRefusal[Self.T]].failure(
                        TxRefRefusal[Self.T](
                            TransactionDomainError(
                                TransactionDomainError.IdentityExhausted, None
                            ),
                            initial^,
                        )
                    )
                # The cell reservation does not initialize or destroy T. Keep
                # the logical capacity/identity checks and cell admission in
                # the same authoritative gate before assigning its identity.
                cell = domain._unsafe_cells.reserve[_Cell[Self.T]]()
                state[].next_id += 1
                id = state[].next_id
                state[].cells += 1
            var current = value^.initialize(initial^).share()
            return Outcome[Self, TxRefRefusal[Self.T]].success(
                Self(
                    cell
                    ^.initialize(
                        _Cell[Self.T](owner^, id, 0, current^)
                    ).share(),
                    memory^,
                )
            )
        except error:
            return Outcome[Self, TxRefRefusal[Self.T]].failure(
                TxRefRefusal[Self.T](
                    TransactionDomainError(
                        TransactionDomainError.Memory, error^
                    ),
                    initial^,
                )
            )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._unsafe_cell.try_clone(), self._unsafe_values.try_clone()
        )

    def id(self) -> UInt64:
        return self._unsafe_cell.value().id

    def inspect_committed(
        self,
    ) raises MemoryError -> Tuple[UInt64, PreparedTxValue[Self.T]]:
        var state = self._unsafe_cell.value().domain._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            return self._unsafe_cell.value().version, PreparedTxValue[Self.T](
                self._unsafe_cell.value().current.try_clone()
            )

    def read(
        self, mut journal: Journal
    ) raises JournalError -> PreparedTxValue[Self.T]:
        var visit = journal._unsafe_visit(self)
        try:
            if visit[].staged:
                return PreparedTxValue[Self.T](
                    visit[].staged.value().try_clone()
                )
            return PreparedTxValue[Self.T](visit[].snapshot.value().try_clone())
        except error:
            raise JournalError(JournalError.Memory, error^)

    def write(
        self, mut journal: Journal, var value: Self.T
    ) raises JournalError:
        var visit = journal._unsafe_visit(self)
        var fresh = not Bool(visit[].staged)
        journal._admit_write(fresh)
        try:
            var replacement = (
                self._unsafe_values.reserve[Self.T]().initialize(value^).share()
            )
            visit[].staged = replacement^
            journal._unsafe_writes += Int(fresh)
        except error:
            raise JournalError(JournalError.Memory, error^)

    def write_prepared(
        self, mut journal: Journal, value: PreparedTxValue[Self.T]
    ) raises JournalError:
        var visit = journal._unsafe_visit(self)
        var fresh = not Bool(visit[].staged)
        journal._admit_write(fresh)
        try:
            visit[].staged = value._unsafe_owner.try_clone()
            journal._unsafe_writes += Int(fresh)
        except error:
            raise JournalError(JournalError.Memory, error^)


struct _PreparedPayloads[T: Movable & Deinitable]:
    pass


@fieldwise_init
struct _Visit[T: Movable & Deinitable](Movable):
    var cell: SharedSlot[_Cell[Self.T]]
    var version: UInt64
    var snapshot: Optional[SharedSlot[Self.T]]
    var staged: Optional[SharedSlot[Self.T]]


@fieldwise_init
struct _Entry(Movable):
    var id: UInt64
    var capture: ErasedLease
    var valid: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> Bool
    var written: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> Bool
    var incrementable: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> Bool
    var commit: def(Pointer[UInt8, MutUnsafeUntrackedOrigin], UInt64) thin -> NoneType
    var copy: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], PreparedMemory, Bool
    ) thin raises MemoryError -> ErasedLease
    var observe: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], PreparedMemory
    ) thin raises MemoryError -> ErasedLease
    var clear: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> NoneType
    var release_snapshot: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin]
    ) thin -> NoneType
    var next: Optional[SlotLease[Self]]


struct Journal(Movable):
    var _unsafe_domain: TransactionDomain
    var _unsafe_snapshot: UInt64
    var _unsafe_head: Optional[SlotLease[_Entry]]
    var _unsafe_reads: Int
    var _unsafe_writes: Int
    var _unsafe_context: Optional[Pointer[RunContext, MutUnsafeUntrackedOrigin]]
    var _unsafe_backing: Optional[PoolLease[_JournalBacking]]

    def __init__(out self, domain: TransactionDomain) raises MemoryError:
        self._unsafe_domain = domain.try_clone()
        self._unsafe_backing = None
        if domain._unsafe_journal_pool:
            self._unsafe_backing = (
                domain._unsafe_journal_pool.value().try_checkout()
            )
        var state = domain._unsafe_state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            if (
                state[].prepared
                and state[].journals == state[].capacity.journals
            ):
                raise MemoryError(MemoryError.NoSlot)
            self._unsafe_snapshot = state[].epoch.load[
                ordering=Ordering.relaxed
            ]()
            state[].journals += 1
        self._unsafe_head = None
        self._unsafe_reads = 0
        self._unsafe_writes = 0
        self._unsafe_context = None

    def __deinit__(deinit self):
        var head = self._unsafe_head^
        while head:
            var node = head.take()
            head = node.value().next.take() if node.value().next else None
            _ = node^
        # Every record/capture retires before its physical backing is reusable.
        _ = self._unsafe_backing^
        var state = self._unsafe_domain._unsafe_state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            state[].journals -= 1

    def has_reads(self) -> Bool:
        return self._unsafe_reads != 0

    def recycle(mut self):
        """Retire one attempt while retaining its admitted physical backing."""
        var head = self._unsafe_head^
        self._unsafe_head = None
        while head:
            var node = head.take()
            head = node.value().next.take() if node.value().next else None
            _ = node^
        self._unsafe_reads = 0
        self._unsafe_writes = 0
        self._unsafe_context = None
        self._unsafe_snapshot = self._unsafe_domain.epoch()

    def _admit_write(self, fresh: Bool) raises JournalError:
        if (
            self._unsafe_domain._unsafe_state.value().prepared
            and fresh
            and self._unsafe_writes
            == self._unsafe_domain._unsafe_state.value().capacity.writes
        ):
            raise JournalError(
                JournalError.Memory, MemoryError(MemoryError.NoSlot)
            )

    def _unsafe_find(
        self, id: UInt64
    ) -> Optional[Pointer[_Entry, MutUnsafeUntrackedOrigin]]:
        if not self._unsafe_head:
            return None
        var pointer = Pointer[_Entry, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(
                Pointer(to=self._unsafe_head.value().value())
            )
        )
        while True:
            if pointer[].id == id:
                return pointer
            if not pointer[].next:
                return None
            pointer = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(
                    Pointer(to=pointer[].next.value().value())
                )
            )

    @staticmethod
    def _valid[
        T: Movable & Deinitable
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin]) -> Bool:
        var visit = pointer.unsafe_bitcast[_Visit[T]]()
        return visit[].cell.value().version == visit[].version

    @staticmethod
    def _written[
        T: Movable & Deinitable
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin]) -> Bool:
        return Bool(pointer.unsafe_bitcast[_Visit[T]]()[].staged)

    @staticmethod
    def _incrementable[
        T: Movable & Deinitable
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin]) -> Bool:
        var visit = pointer.unsafe_bitcast[_Visit[T]]()
        return not visit[].staged or visit[].cell.value().version != UInt64.max

    @staticmethod
    def _commit[
        T: Movable & Deinitable
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin], version: UInt64):
        _ = version
        var visit = pointer.unsafe_bitcast[_Visit[T]]()
        if visit[].staged:
            var cell = visit[].cell._unsafe_mut_pointer()
            # Old committed ownership is retained in this journal and retires
            # after the commit gate, never inside an application destructor.
            var previous = cell[].replace(
                visit[].staged.take(), cell[].version + 1
            )
            visit[].staged = previous^

    @staticmethod
    def _copy[
        T: Movable & Deinitable
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        memory: PreparedMemory,
        writes: Bool,
    ) raises MemoryError -> ErasedLease:
        comptime assert (
            size_of[_Visit[T]]() == size_of[_Visit[NoneType]]()
        ), "journal visits contain only fixed-layout retained owners"
        comptime assert (
            align_of[_Visit[T]]() == align_of[_Visit[NoneType]]()
        ), "journal visit alignment must match its prepared geometry"
        var visit = pointer.unsafe_bitcast[_Visit[T]]()
        var slot = memory.reserve[_Visit[T]]()
        var cell = visit[].cell.try_clone()
        var snapshot: Optional[SharedSlot[T]] = None
        if visit[].snapshot:
            snapshot = visit[].snapshot.value().try_clone()
        var staged: Optional[SharedSlot[T]] = None
        if writes and visit[].staged:
            staged = visit[].staged.value().try_clone()
        return (
            slot
            ^.initialize(
                _Visit[T](cell^, visit[].version, snapshot^, staged^)
            )._unsafe_erase()
        )

    @staticmethod
    def _observe[
        T: Movable & Deinitable
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin], memory: PreparedMemory
    ) raises MemoryError -> ErasedLease:
        comptime assert (
            size_of[_Visit[T]]() == size_of[_Visit[NoneType]]()
        ), "observed visits retain only fixed-layout owners"
        comptime assert (
            align_of[_Visit[T]]() == align_of[_Visit[NoneType]]()
        ), "observed visit alignment must match its prepared geometry"
        var visit = pointer.unsafe_bitcast[_Visit[T]]()
        var slot = memory.reserve[_Visit[T]]()
        var cell = visit[].cell.try_clone()
        return (
            slot
            ^.initialize(
                _Visit[T](cell^, visit[].version, None, None)
            )._unsafe_erase()
        )

    @staticmethod
    def _clear[
        T: Movable & Deinitable
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin]):
        pointer.unsafe_bitcast[_Visit[T]]()[].staged = None

    @staticmethod
    def _release_snapshot[
        T: Movable & Deinitable
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin]):
        pointer.unsafe_bitcast[_Visit[T]]()[].snapshot = None

    def _unsafe_visit[
        T: Movable & Deinitable
    ](mut self, reference: TxRef[T]) raises JournalError -> Pointer[
        _Visit[T], MutUnsafeUntrackedOrigin
    ]:
        comptime assert (
            size_of[_Visit[T]]() == size_of[_Visit[NoneType]]()
        ), "journal visits contain only fixed-layout retained owners"
        comptime assert (
            align_of[_Visit[T]]() == align_of[_Visit[NoneType]]()
        ), "journal visit alignment must match its prepared geometry"
        self.checkpoint()
        var domain = self._unsafe_domain._unsafe_state._unsafe_mut_pointer()
        if Int(
            reference._unsafe_cell.value().domain._unsafe_mut_pointer()
        ) != Int(domain):
            raise JournalError(JournalError.MixedDomain, None)
        var id = reference._unsafe_cell.value().id
        var found = self._unsafe_find(id)
        if (
            domain[].epoch.load[ordering=Ordering.acquire]()
            != self._unsafe_snapshot
        ):
            raise JournalError(JournalError.Conflict, None)
        if found:
            # Unique domain cell identity fixes the stored T; only TxRef's
            # explicitly unsafe owner constructor can violate that identity.
            var visit = (
                found.value()[]
                .capture._unsafe_data()
                .unsafe_bitcast[_Visit[T]]()
            )
            if not visit[].snapshot:
                with BlockingScopedLock(domain[].gate):
                    if (
                        domain[].epoch.load[ordering=Ordering.relaxed]()
                        != self._unsafe_snapshot
                    ):
                        raise JournalError(JournalError.Conflict, None)
                    try:
                        visit[].snapshot = (
                            visit[].cell.value().current.try_clone()
                        )
                    except error:
                        raise JournalError(JournalError.Memory, error^)
            return visit
        if domain[].prepared and self._unsafe_reads == domain[].capacity.reads:
            raise JournalError(
                JournalError.Memory, MemoryError(MemoryError.NoSlot)
            )
        var entry: Reservation[_Entry]
        var capture: Reservation[_Visit[T]]
        var cell: SharedSlot[_Cell[T]]
        try:
            if self._unsafe_backing:
                ref memory = self._unsafe_backing.value().value().memory
                entry = memory.reserve[_Entry]()
                capture = memory.reserve[_Visit[T]]()
            else:
                entry = self._unsafe_domain._unsafe_journals.reserve[_Entry]()
                capture = self._unsafe_domain._unsafe_journals.reserve[
                    _Visit[T]
                ]()
            cell = reference._unsafe_cell.try_clone()
        except error:
            raise JournalError(JournalError.Memory, error^)
        var value: SharedSlot[T]
        var version: UInt64
        with BlockingScopedLock(domain[].gate):
            if (
                domain[].epoch.load[ordering=Ordering.relaxed]()
                != self._unsafe_snapshot
            ):
                raise JournalError(JournalError.Conflict, None)
            try:
                value = cell.value().current.try_clone()
            except error:
                raise JournalError(JournalError.Memory, error^)
            version = cell.value().version
        var held = (
            capture
            ^.initialize(
                _Visit[T](cell^, version, value^, None)
            )._unsafe_erase()
        )
        var pointer = held._unsafe_data().unsafe_bitcast[_Visit[T]]()
        self._unsafe_head = entry^.initialize(
            _Entry(
                id,
                held^,
                Self._valid[T],
                Self._written[T],
                Self._incrementable[T],
                Self._commit[T],
                Self._copy[T],
                Self._observe[T],
                Self._clear[T],
                Self._release_snapshot[T],
                self._unsafe_head^,
            )
        )
        self._unsafe_reads += 1
        return pointer

    def _unsafe_each_valid(self) -> Bool:
        if not self._unsafe_head:
            return True
        var node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(
                Pointer(to=self._unsafe_head.value().value())
            )
        )
        while True:
            if not node[].valid(node[].capture._unsafe_data()):
                return False
            if not node[].next:
                return True
            node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=node[].next.value().value()))
            )

    def commit(mut self) raises JournalError -> Bool:
        var domain = self._unsafe_domain._unsafe_state._unsafe_mut_pointer()
        var changed = False
        with BlockingScopedLock(domain[].gate):
            var current_epoch = domain[].epoch.load[ordering=Ordering.relaxed]()
            if (
                current_epoch != self._unsafe_snapshot
                or not self._unsafe_each_valid()
            ):
                raise JournalError(JournalError.Conflict, None)
            if self._unsafe_head:
                var node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(
                        Pointer(to=self._unsafe_head.value().value())
                    )
                )
                while True:
                    changed |= node[].written(node[].capture._unsafe_data())
                    if not node[].incrementable(node[].capture._unsafe_data()):
                        raise JournalError(JournalError.VersionExhausted, None)
                    if not node[].next:
                        break
                    node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                        unsafe_from_address=Int(
                            Pointer(to=node[].next.value().value())
                        )
                    )
                if changed:
                    if current_epoch == UInt64.max:
                        raise JournalError(JournalError.VersionExhausted, None)
                    var next_epoch = current_epoch + 1
                    node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                        unsafe_from_address=Int(
                            Pointer(to=self._unsafe_head.value().value())
                        )
                    )
                    while True:
                        node[].commit(node[].capture._unsafe_data(), next_epoch)
                        if not node[].next:
                            break
                        node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                            unsafe_from_address=Int(
                                Pointer(to=node[].next.value().value())
                            )
                        )
                    domain[].epoch.store[ordering=Ordering.release](next_epoch)
        if changed:
            self._unsafe_domain._notify()
            self.clear_writes()
        return changed

    def clear_writes(mut self):
        self._unsafe_writes = 0
        if not self._unsafe_head:
            return
        var node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(
                Pointer(to=self._unsafe_head.value().value())
            )
        )
        while True:
            node[].clear(node[].capture._unsafe_data())
            if not node[].next:
                return
            node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=node[].next.value().value()))
            )

    def retry(self) raises JournalError:
        self.checkpoint()
        raise JournalError(JournalError.Retry, None)

    def checkpoint(self) raises JournalError:
        # Installed only for the synchronous evaluate call and cleared before
        # returning to the poll adapter. No RunContext borrow crosses a poll.
        if (
            self._unsafe_context
            and self._unsafe_context.value()[].interrupted()
        ):
            raise JournalError(JournalError.Cancelled, None)

    def discard_snapshots(mut self):
        # Retry observations need cell custody + versions, not old payloads.
        # Releasing immutable values here matches Rust's observed-read set and
        # makes value slots reusable while the attempt waits for a change.
        if not self._unsafe_head:
            return
        var node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(
                Pointer(to=self._unsafe_head.value().value())
            )
        )
        while True:
            node[].release_snapshot(node[].capture._unsafe_data())
            if not node[].next:
                return
            node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=node[].next.value().value()))
            )

    def reserve_observed(self) raises MemoryError -> ObservedJournal:
        var domain = self._unsafe_domain.try_clone()
        var backing: Optional[PoolLease[_JournalBacking]] = None
        var memory: PreparedMemory
        if domain._unsafe_observed_pool:
            backing = domain._unsafe_observed_pool.value().try_checkout()
            memory = backing.value().value().memory.try_clone()
        else:
            memory = domain._unsafe_journals.try_clone()
        var result = ObservedJournal(domain^, None, backing^)
        if not self._unsafe_head:
            return result^
        var node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(
                Pointer(to=self._unsafe_head.value().value())
            )
        )
        while True:
            var slot = memory.reserve[_Entry]()
            var observed = node[].observe(node[].capture._unsafe_data(), memory)
            result._unsafe_head = slot^.initialize(
                _Entry(
                    node[].id,
                    observed^,
                    node[].valid,
                    node[].written,
                    node[].incrementable,
                    node[].commit,
                    node[].copy,
                    node[].observe,
                    node[].clear,
                    node[].release_snapshot,
                    result._unsafe_head^,
                )
            )
            if not node[].next:
                return result^
            node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=node[].next.value().value()))
            )

    def fork(self) raises MemoryError -> Self:
        var result = Self(self._unsafe_domain)
        result._unsafe_snapshot = self._unsafe_snapshot
        result._unsafe_context = self._unsafe_context
        result.merge(self, True)
        return result^

    def merge(
        mut self, observed: Self, writes: Bool = False
    ) raises MemoryError:
        if not observed._unsafe_head:
            return
        var node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(
                Pointer(to=observed._unsafe_head.value().value())
            )
        )
        while True:
            if not self._unsafe_find(node[].id):
                if (
                    self._unsafe_domain._unsafe_state.value().prepared
                    and self._unsafe_reads
                    == self._unsafe_domain._unsafe_state.value().capacity.reads
                ):
                    raise MemoryError(MemoryError.NoSlot)
                var slot: Reservation[_Entry]
                var copy: ErasedLease
                if self._unsafe_backing:
                    ref memory = self._unsafe_backing.value().value().memory
                    slot = memory.reserve[_Entry]()
                    copy = node[].copy(
                        node[].capture._unsafe_data(), memory, writes
                    )
                else:
                    slot = self._unsafe_domain._unsafe_journals.reserve[
                        _Entry
                    ]()
                    copy = node[].copy(
                        node[].capture._unsafe_data(),
                        self._unsafe_domain._unsafe_journals,
                        writes,
                    )
                self._unsafe_head = slot^.initialize(
                    _Entry(
                        node[].id,
                        copy^,
                        node[].valid,
                        node[].written,
                        node[].incrementable,
                        node[].commit,
                        node[].copy,
                        node[].observe,
                        node[].clear,
                        node[].release_snapshot,
                        self._unsafe_head^,
                    )
                )
                self._unsafe_reads += 1
                self._unsafe_writes += Int(
                    writes and node[].written(node[].capture._unsafe_data())
                )
            if not node[].next:
                return
            node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=node[].next.value().value()))
            )


@fieldwise_init
struct ObservedJournal(Movable):
    """Read owners and versions independent of the attempt's journal loan."""

    var _unsafe_domain: TransactionDomain
    var _unsafe_head: Optional[SlotLease[_Entry]]
    var _unsafe_backing: Optional[PoolLease[_JournalBacking]]

    def __deinit__(deinit self):
        var head = self._unsafe_head^
        while head:
            var node = head.take()
            head = node.value().next.take() if node.value().next else None
            _ = node^
        _ = self._unsafe_backing^
        _ = self._unsafe_domain^

    def _unsafe_each_valid(self) -> Bool:
        # Caller holds this observation's existing domain gate.
        if not self._unsafe_head:
            return True
        var node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(
                Pointer(to=self._unsafe_head.value().value())
            )
        )
        while True:
            if not node[].valid(node[].capture._unsafe_data()):
                return False
            if not node[].next:
                return True
            node = Pointer[_Entry, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=node[].next.value().value()))
            )


struct _CleanupRows:
    pass


struct _ReleaseControl(Movable):
    var gate: BlockingSpinLock
    var journal: Optional[Journal]

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.journal = None


def _prepare_cleanup_controls(
    memory: PreparedMemory, count: Int
) raises MemoryError -> SlotPool[_ReleaseControl]:
    var shape = Partition[_CleanupRows](
        count,
        size_of[_ReleaseControl](),
        max(CACHE_LINE_ALIGNMENT, align_of[_ReleaseControl]()),
    )
    var plan = MemoryPlan(
        _checked_add(PreparedMemory.storage_bytes(0, 0), shape.storage_bytes()),
        backing=memory,
    )
    var region = plan.partition(shape)

    def initialize(index: Int) raises MemoryError -> _ReleaseControl:
        return _ReleaseControl()

    return region^.prepare_pool[_ReleaseControl](initialize)


@fieldwise_init
struct ReleaseJournal(Movable, UnsafeAuditedCapture):
    """An affine cleanup branch in an actual startup control-pool cell."""

    var _control: SharedSlot[_ReleaseControl]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Reserved Journal owns its domain and backing. Its context is empty
        # here and is borrowed only while the existing atomic cursor evaluates.
        pass

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._control.try_clone())

    def take(self) raises MemoryError -> Journal:
        var control = self._control._unsafe_mut_pointer()
        with BlockingScopedLock(control[].gate):
            if not control[].journal:
                raise MemoryError(MemoryError.Closed)
            return control[].journal.take()

    def __deinit__(deinit self):
        var retired: Optional[Journal] = None
        if self._control.is_unique():
            var control = self._control._unsafe_mut_pointer()
            with BlockingScopedLock(control[].gate):
                if control[].journal:
                    retired = control[].journal.take()
        # Application values and branch owners retire outside the control gate.
        _ = retired^
