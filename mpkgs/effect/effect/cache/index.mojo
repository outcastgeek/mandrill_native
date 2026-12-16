"""Ordered cache indexes with ordinary growth and preprovisioned row loans."""
from std.sys import size_of, align_of
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
    SlotPool,
    PoolLease,
    _checked_add,
    _checked_mul,
)
from ..memory.buffer import PreparedValues
from .entry import IndexEntry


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


struct CacheRevision(ImplicitlyCopyable):
    var version: UInt128
    var exhausted: Bool

    def __init__(out self):
        self.version = 0
        self.exhausted = False

    def matches(self, other: Self) -> Bool:
        return (
            not self.exhausted
            and not other.exhausted
            and self.version == other.version
        )

    def next(self) -> Self:
        var result = self
        if self.version == UInt128.max:
            result.exhausted = True
        elif not self.exhausted:
            result.version += 1
        return result


struct CacheList[T: Movable & Deinitable](Movable, Sized, UnsafeAuditedCapture):
    var ordinary: PreparedValues[Self.T]
    var memory: Optional[PreparedMemory]
    var prepared: Optional[PoolLease[PreparedValues[Self.T]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(out self):
        self.ordinary = PreparedValues[Self.T]()
        self.memory = None
        self.prepared = None

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self.ordinary = PreparedValues[Self.T]()
        self.memory = memory.try_clone()
        self.prepared = None

    def __init__(out self, *, var loan: PoolLease[PreparedValues[Self.T]]):
        self.ordinary = PreparedValues[Self.T]()
        self.memory = None
        self.prepared = loan^

    def __deinit__(deinit self):
        if self.prepared:
            while len(self.prepared.value().value()):
                var retired = self.prepared.value().value().pop()
                _ = retired^

    @staticmethod
    def checkout(
        pool: SlotPool[PreparedValues[Self.T]],
    ) raises MemoryError -> Self:
        return Self(loan=pool.try_checkout())

    def __len__(self) -> Int:
        if self.prepared:
            return len(self.prepared.value().value())
        return len(self.ordinary)

    def remaining(self) -> Int:
        if self.prepared:
            return self.prepared.value().value().capacity() - len(self)
        return Int.max

    def get(self, index: Int) -> ref[self] Self.T:
        # Internal index selections prove the initialized-prefix bound.
        if self.prepared:
            return Pointer[Self.T, origin_of(self)](
                unsafe_from_address=Int(
                    Pointer(to=self.prepared.value().value()._unsafe_at(index))
                )
            )[]
        return Pointer[Self.T, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.ordinary._unsafe_at(index)))
        )[]

    def try_reserve_additional(mut self, count: Int) raises MemoryError:
        if count < 0:
            raise MemoryError(MemoryError.InvalidRange)
        if count > self.remaining():
            raise MemoryError(MemoryError.NoSlot, count, self.remaining())
        if not self.prepared:
            var required = _checked_add(len(self), count)
            if required > self.ordinary.capacity():
                if not self.memory:
                    raise MemoryError(MemoryError.NoSlot)
                _reserve_geometric(self.ordinary, self.memory.value(), required)

    def push_reserved(mut self, var value: Self.T):
        if self.prepared:
            self.prepared.value().value()._unsafe_append_reserved(value^)
        else:
            self.ordinary._unsafe_append_reserved(value^)

    def append(mut self, var value: Self.T) raises MemoryError:
        self.try_reserve_additional(1)
        self.push_reserved(value^)

    def remove(mut self, index: Int) -> Optional[Self.T]:
        if index < 0 or index >= len(self):
            return None
        if not self.prepared:
            return Self._remove(self.ordinary, index)
        return Self._remove(self.prepared.value().value(), index)

    @staticmethod
    def _remove(
        mut values: PreparedValues[Self.T], index: Int
    ) -> Optional[Self.T]:
        var pointer = values._unsafe_ptr()
        var removed = pointer.unsafe_offset(index).unsafe_take_pointee()
        for offset in range(index + 1, len(values)):
            pointer.unsafe_offset(offset - 1).unsafe_write(
                pointer.unsafe_offset(offset).unsafe_take_pointee()
            )
        values._unsafe_length -= 1
        return removed^

    def pop_front(mut self) -> Optional[Self.T]:
        return self.remove(0)

    def touch(mut self, index: Int):
        # LRU order: oldest first, most recently selected last.
        if case .some(var owner) = self.remove(index):
            self.push_reserved(owner^)

    def clear(mut self):
        if not self.prepared:
            Self._clear(self.ordinary)
        else:
            Self._clear(self.prepared.value().value())

    @staticmethod
    def _clear(mut values: PreparedValues[Self.T]):
        var length = len(values)
        if length == 0:
            return
        var pointer = values._unsafe_ptr()
        for index in range(length):
            var removed = pointer.unsafe_offset(index).unsafe_take_pointee()
            _ = removed^
        values._unsafe_length = 0

    def retain[F: def(Self.T) -> Bool](mut self, choose: F):
        if not self.prepared:
            Self._retain[F](self.ordinary, choose)
        else:
            Self._retain[F](self.prepared.value().value(), choose)

    @staticmethod
    def _retain[
        F: def(Self.T) -> Bool
    ](mut values: PreparedValues[Self.T], choose: F):
        var length = len(values)
        if length == 0:
            return
        var pointer = values._unsafe_ptr()
        var write_index = 0
        for read_index in range(length):
            if choose(pointer.unsafe_offset(read_index)[]):
                if write_index != read_index:
                    pointer.unsafe_offset(write_index).unsafe_write(
                        pointer.unsafe_offset(read_index).unsafe_take_pointee()
                    )
                write_index += 1
            else:
                var retired = pointer.unsafe_offset(
                    read_index
                ).unsafe_take_pointee()
                _ = retired^
        values._unsafe_length = write_index


comptime CacheIndex[T: Movable & Deinitable] = CacheList[IndexEntry[T]]


struct _Rows[Tag: AnyType]:
    pass


struct _Bytes[Tag: AnyType]:
    pass


struct _Live:
    pass


struct _Active:
    pass


struct _Maintenance:
    pass


struct _Shutdown:
    pass


struct _Diagnostics:
    pass


struct _Permits:
    pass


struct _Observers:
    pass


def _row_bytes[
    T: Movable & Deinitable
](count: Int, width: Int) raises MemoryError -> Int:
    return _checked_add(
        PreparedMemory.storage_bytes(
            count,
            max(1, _checked_mul(width, size_of[T]())),
            max(CACHE_LINE_ALIGNMENT, align_of[T]()),
        ),
        PreparedMemory.storage_bytes(count, size_of[PreparedValues[T]]()),
    )


def _prepare_rows[
    T: Movable & Deinitable, Tag: AnyType
](plan: MemoryPlan, count: Int, width: Int) raises MemoryError -> SlotPool[
    PreparedValues[T]
]:
    var bytes = plan.partition(
        Partition[_Bytes[Tag]](
            count,
            max(1, _checked_mul(width, size_of[T]())),
            max(CACHE_LINE_ALIGNMENT, align_of[T]()),
        )
    )
    var rows = plan.partition(
        Partition[_Rows[Tag]](count, size_of[PreparedValues[T]]())
    )

    def initialize(
        index: Int,
    ) raises MemoryError {bytes, width} -> PreparedValues[T]:
        return PreparedValues[T](bytes._memory, width)

    return rows^.prepare_pool[PreparedValues[T]](initialize)


struct PreparedCacheIndex[T: Movable & Deinitable, D: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var slots: SlotPool[PreparedValues[IndexEntry[Self.T]]]
    var active: SlotPool[PreparedValues[IndexEntry[Self.T]]]
    var maintenance: SlotPool[PreparedValues[IndexEntry[Self.T]]]
    var shutdown: SlotPool[PreparedValues[IndexEntry[Self.T]]]
    var diagnostics: SlotPool[PreparedValues[Self.D]]
    var diagnostic_permits: SlotPool[NoneType]
    var observers: SlotPool[NoneType]
    var width: Int
    var maximum_active: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.D]()

    @staticmethod
    def index_width(retention: Int, active: Int) raises MemoryError -> Int:
        if retention == -1:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        if retention < 0 or active <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        return _checked_add(retention, active)

    @staticmethod
    def storage_bytes(
        retention: Int,
        active: Int,
        lookups: Int,
        diagnostics: Int,
        observers: Int,
    ) raises MemoryError -> Int:
        var width = Self.index_width(retention, active)
        if lookups <= 0 or diagnostics <= 0 or observers <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        var total = _row_bytes[IndexEntry[Self.T]](
            _checked_add(lookups, 1), width
        )
        total = _checked_add(total, _row_bytes[IndexEntry[Self.T]](1, active))
        total = _checked_add(total, _row_bytes[IndexEntry[Self.T]](1, active))
        total = _checked_add(
            total,
            _row_bytes[IndexEntry[Self.T]](
                1, _checked_add(_checked_add(width, active), diagnostics)
            ),
        )
        total = _checked_add(total, _row_bytes[Self.D](2, diagnostics))
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(diagnostics, size_of[NoneType]()),
        )
        return _checked_add(
            total, PreparedMemory.storage_bytes(observers, size_of[NoneType]())
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        retention: Int,
        active: Int,
        lookups: Int,
        diagnostics: Int,
        observers: Int,
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(
            retention, active, lookups, diagnostics, observers
        )
        var width = Self.index_width(retention, active)
        var live = _prepare_rows[IndexEntry[Self.T], _Live](
            plan, lookups + 1, width
        )
        var work = _prepare_rows[IndexEntry[Self.T], _Active](plan, 1, active)
        var closing = _prepare_rows[IndexEntry[Self.T], _Shutdown](
            plan, 1, active
        )
        var maintenance = _prepare_rows[IndexEntry[Self.T], _Maintenance](
            plan, 1, width + active + diagnostics
        )
        var records = _prepare_rows[Self.D, _Diagnostics](plan, 2, diagnostics)
        var permit_region = plan.partition(
            Partition[_Permits](diagnostics, size_of[NoneType]())
        )
        var observer_region = plan.partition(
            Partition[_Observers](observers, size_of[NoneType]())
        )

        def empty(index: Int) -> NoneType:
            return None

        var permits = permit_region^.prepare_pool[NoneType](empty)
        var observing = observer_region^.prepare_pool[NoneType](empty)
        return Self(
            live^,
            work^,
            maintenance^,
            closing^,
            records^,
            permits^,
            observing^,
            width,
            active,
        )

    def __init__(
        out self,
        var slots: SlotPool[PreparedValues[IndexEntry[Self.T]]],
        var active: SlotPool[PreparedValues[IndexEntry[Self.T]]],
        var maintenance: SlotPool[PreparedValues[IndexEntry[Self.T]]],
        var shutdown: SlotPool[PreparedValues[IndexEntry[Self.T]]],
        var diagnostics: SlotPool[PreparedValues[Self.D]],
        var diagnostic_permits: SlotPool[NoneType],
        var observers: SlotPool[NoneType],
        width: Int,
        maximum_active: Int,
    ):
        self.slots = slots^
        self.active = active^
        self.maintenance = maintenance^
        self.shutdown = shutdown^
        self.diagnostics = diagnostics^
        self.diagnostic_permits = diagnostic_permits^
        self.observers = observers^
        self.width = width
        self.maximum_active = maximum_active

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.slots.try_clone(),
            self.active.try_clone(),
            self.maintenance.try_clone(),
            self.shutdown.try_clone(),
            self.diagnostics.try_clone(),
            self.diagnostic_permits.try_clone(),
            self.observers.try_clone(),
            self.width,
            self.maximum_active,
        )

    def reserve(self) raises MemoryError -> CacheIndex[Self.T]:
        return CacheIndex[Self.T].checkout(self.slots)

    def reserve_active(self) raises MemoryError -> CacheIndex[Self.T]:
        return CacheIndex[Self.T].checkout(self.active)

    def reserve_maintenance(self) raises MemoryError -> CacheIndex[Self.T]:
        return CacheIndex[Self.T].checkout(self.maintenance)

    def reserve_shutdown(self) raises MemoryError -> CacheIndex[Self.T]:
        return CacheIndex[Self.T].checkout(self.shutdown)

    def reserve_diagnostics(self) raises MemoryError -> CacheList[Self.D]:
        return CacheList[Self.D].checkout(self.diagnostics)

    def reserve_observer(self) raises MemoryError -> PoolLease[NoneType]:
        return self.observers.try_checkout()

    def reserve_diagnostic(self) raises MemoryError -> PoolLease[NoneType]:
        return self.diagnostic_permits.try_checkout()


def _retain_selected_values[
    T: Movable & Deinitable, F: def(IndexEntry[T]) -> Bool
](mut values: PreparedValues[IndexEntry[T]], choose: F):
    var length = len(values)
    if length == 0:
        return
    var pointer = values._unsafe_ptr()
    var write_index = 0
    for read_index in range(length):
        var keep = choose(pointer.unsafe_offset(read_index)[])
        if keep:
            for earlier in range(write_index):
                if pointer.unsafe_offset(earlier)[].same_entry(
                    pointer.unsafe_offset(read_index)[]
                ):
                    keep = False
                    break
        if keep:
            if write_index != read_index:
                pointer.unsafe_offset(write_index).unsafe_write(
                    pointer.unsafe_offset(read_index).unsafe_take_pointee()
                )
            write_index += 1
        else:
            var removed = pointer.unsafe_offset(
                read_index
            ).unsafe_take_pointee()
            _ = removed^
    values._unsafe_length = write_index


def retain_selected[
    T: Movable & Deinitable, F: def(IndexEntry[T]) -> Bool
](mut entries: CacheIndex[T], choose: F):
    if not entries.prepared:
        _retain_selected_values[T, F](entries.ordinary, choose)
    else:
        _retain_selected_values[T, F](entries.prepared.value().value(), choose)


def settlement_discard_position[
    T: Movable & Deinitable, F: def(T) -> Bool
](
    retained: CacheIndex[T],
    entry: IndexEntry[T],
    capacity: Int,
    drop_current: Bool,
    completed: F,
) -> Optional[Int]:
    if drop_current:
        for index in range(len(retained)):
            if retained.get(index).same_entry(entry):
                return index
        return None
    if capacity > 0:
        var count = 0
        var oldest: Optional[Int] = None
        for index in range(len(retained)):
            if completed(retained.get(index).value()):
                if not oldest:
                    oldest = index
                count += 1
        if count > capacity:
            return oldest^
    return None
