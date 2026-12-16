"""Physical, fixed-capacity storage. Admission never calls the system allocator.

The slab contains its control record, every slot record and aligned payloads.
Reservations admit storage before construction. All owners retain the slab;
closing admission leaves existing values alive until their final owner retires.
"""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .layout import MemoryLayout
from std.math import align_up
from std.memory import unsafe_memset, unsafe_memset_zero
from std.memory.memory import _malloc, _free
from std.sys import size_of, align_of
from std.utils.lock import BlockingSpinLock


struct MemoryError(Copyable, Movable, Writable):
    """Allocation-free refusal code and requested/available quantities."""

    var code: Int
    var requested: Int
    var available: Int
    var resource: Int
    var control: Bool
    var key: UInt64
    var region: UInt64

    def __init__(
        out self,
        code: Int,
        requested: Int = 0,
        available: Int = 0,
        *,
        resource: Int = 0,
        control: Bool = False,
        key: UInt64 = 0,
        region: UInt64 = 0,
    ):
        self.code = code
        self.requested = requested
        self.available = available
        self.resource = resource
        self.control = control
        self.key = key
        self.region = region

    comptime InvalidLayout = 1
    comptime BackingAllocationFailed = 2
    comptime NoSlot = 3
    comptime ValueTooLarge = 4
    comptime Closed = 5
    comptime Sealed = 6
    comptime OwnerLimit = 7
    comptime UnsupportedAlignment = 8
    comptime ArithmeticOverflow = 9
    comptime InvalidRange = 10
    comptime Busy = 11
    comptime UnsupportedRunContract = 12
    comptime CollectionReservationFailed = 13
    comptime CapacityExceeded = 14
    comptime InvalidUtf8Boundary = 15
    comptime MissingRuntimeStorage = 16
    comptime ConstructionAlreadyBound = 17
    comptime ConstructionUnbound = 18
    comptime ConstructionDuplicateKey = 19
    comptime ConstructionMissingKey = 20
    comptime ConstructionTypeMismatch = 21
    comptime ConstructionAlreadyClaimed = 22
    comptime ControlPoolAlias = 23
    comptime DuplicateRegion = 24
    comptime UnknownRegion = 25
    comptime BudgetExceeded = 26
    comptime BackingExceedsBudget = 27
    comptime NotSealed = 28
    comptime PreparedOnly = 29
    comptime Exhausted = 30
    comptime ReasonCount = 31


comptime _MAX = Int.max
# Authoritative CPU cache-line alignment (64 bytes on arm64/x86_64) used when
# callers opt into cache-line-isolated slab/partition geometry.
comptime CACHE_LINE_ALIGNMENT: Int = 64
# Distinct from a retiring owner (-1) and a reserved span continuation (-2).
comptime _PROGRAM_ALLOCATION = -3
# Exclusive resize custody; competing raw operations must refuse.
comptime _PROGRAM_RESIZING = -4
comptime _BytePointer = Pointer[UInt8, MutUntrackedOrigin]
comptime _StaticBackingOrigin = ImmStaticOrigin.unsafe_mut_cast[True]()
comptime _Drop = def(_BytePointer) thin -> None


def _allocate_backing(
    total: Int, alignment: Int
) raises MemoryError -> _BytePointer:
    """Pinned stdlib adapter: unlike alloc, _malloc returns nullable failure.

    This is an internal stdlib API on Mojo 1.3.0.dev2026120405. It lowers target
    aligned allocation without aborting on null; upgrades must rerun refusal,
    alignment and supported-runtime qualification.
    """
    var pointer = _malloc[UInt8](total, alignment=alignment)
    guard case .some(value) = pointer else:
        raise MemoryError(MemoryError.BackingAllocationFailed, total)
    return value


def _free_backing(pointer: _BytePointer):
    """Match the pinned stdlib allocation provider for exactly this block."""
    _free(pointer)


def _noop(pointer: _BytePointer):
    pass


def _checked_add(a: Int, b: Int) raises MemoryError -> Int:
    if a < 0 or b < 0 or a > _MAX - b:
        raise MemoryError(MemoryError.ArithmeticOverflow)
    return a + b


def _checked_mul(a: Int, b: Int) raises MemoryError -> Int:
    if a < 0 or b < 0 or (b != 0 and a > _MAX // b):
        raise MemoryError(MemoryError.ArithmeticOverflow)
    return a * b


def _aligned(n: Int, alignment: Int) raises MemoryError -> Int:
    _ = _checked_add(n, alignment - 1)
    return align_up(n, alignment)


def _validate_alignment(alignment: Int, required: Int) raises MemoryError:
    if (
        alignment <= 0
        or alignment & (alignment - 1) != 0
        or required <= 0
        or required & (required - 1) != 0
    ):
        raise MemoryError(MemoryError.InvalidLayout)
    if alignment < required:
        raise MemoryError(MemoryError.UnsupportedAlignment, required, alignment)


@fieldwise_init
struct MemoryUsage(Copyable, Movable):
    var committed: Int
    var metadata: Int
    var active: Int
    var active_payload: Int
    var retained_payload: Int
    var peak_payload: Int
    var attempts: Int
    var refusals: Int
    var closed: Bool
    var sealed: Bool
    var active_backing: Int
    var retained_backing: Int
    var peak_backing: Int
    var capacity: Int
    var rejection_reasons: Array[Int, MemoryError.ReasonCount]

    def rejected(self, code: Int) -> Int:
        if code < 0 or code >= MemoryError.ReasonCount:
            return 0
        return self.rejection_reasons[code]


@fieldwise_init
struct _Header:
    var gate: BlockingSpinLock
    var owners: Int
    var capacity: Int
    var slot_bytes: Int
    var stride: Int
    var start: Int
    var alignment: Int
    var committed: Int
    var active: Int
    var payload: Int
    var retained: Int
    var peak: Int
    var attempts: Int
    var refusals: Int
    var closed: Bool
    var sealed: Bool
    var bounded: Bool
    var owned: Bool
    var persistent: Bool
    var stride_shift: UInt8
    var pool_owners: Int
    var free_head: Int
    var active_cells: Int
    var retained_cells: Int
    var peak_cells: Int
    var owner_limit: Int
    var parent: Int
    var parent_slot: Int
    var cursor: Int
    var rejection_reasons: Array[Int, MemoryError.ReasonCount]
    var first_child: Int
    var next_child: Int
    var return_listeners: Optional[ReturnListenerPool]


@fieldwise_init
struct _Record:
    # Free-list successor while free. A live byte allocation stores its
    # requested alignment here until its cells return to the free list.
    var next: Int
    var span: Int
    var owners: Int
    var generation: Int
    var bytes: Int
    var initialized: Bool
    var shared: Bool
    var drop: _Drop


comptime _HeaderPointer = Pointer[_Header, MutUntrackedOrigin]
comptime _RecordPointer = Pointer[_Record, MutUntrackedOrigin]


@inline(.always)
def _power_of_two_shift(value: Int) -> UInt8:
    if value <= 0 or (value & (value - 1)) != 0:
        return UInt8(0)
    var shift: UInt8 = 0
    var v = value
    while v > 1:
        v >>= 1
        shift += 1
    return shift


@inline(.always)
def _cells_for_size(header: _HeaderPointer, size: Int) -> Int:
    if size == 0:
        return 1
    var shift = header[].stride_shift
    if shift != 0:
        return ((size - 1) >> Int(shift)) + 1
    return ((size - 1) // header[].stride) + 1


@inline(.always)
def _record(header: _HeaderPointer, index: Int) -> _RecordPointer:
    return _RecordPointer(
        unsafe_from_address=Int(header)
        + size_of[_Header]()
        + index * size_of[_Record]()
    )


@inline(.always)
def _data(header: _HeaderPointer, index: Int) -> _BytePointer:
    return _BytePointer(
        unsafe_from_address=Int(header)
        + header[].start
        + index * header[].stride
    )


@inline(.always)
def _count_reason(header: _HeaderPointer, code: Int):
    var count = header[].rejection_reasons[code]
    header[].rejection_reasons[code] = count + Int(count < _MAX)


def _retain(header: _HeaderPointer) raises MemoryError:
    if header[].owners == header[].owner_limit:
        header[].refusals += Int(header[].refusals < _MAX)
        _count_reason(header, MemoryError.OwnerLimit)
        raise MemoryError(MemoryError.OwnerLimit)
    header[].owners += 1


@inline(.always)
def _lock(header: _HeaderPointer) -> Int:
    # Standard-library lock stores its state in this charged header. On the
    # pinned host, its SpinWaiter is a caller-owned word with no heap state.
    var marker = 0
    var key = Int(Pointer(to=marker)) | 1
    header[].gate.lock(key)
    return key


@inline(.always)
def _unlock(header: _HeaderPointer, key: Int):
    _ = header[].gate.unlock(key)


struct _Gate:
    var header: _HeaderPointer
    var token: Int

    @inline(.always)
    def __init__(out self, header: _HeaderPointer):
        self.header = header
        self.token = _lock(header)

    @inline(.always)
    def __init__(
        out self, *, unsafe_locked_header: _HeaderPointer, unsafe_token: Int
    ):
        # Internal transfer of the single lock acquisition below.
        self.header = unsafe_locked_header
        self.token = unsafe_token

    @staticmethod
    def try_acquire(header: _HeaderPointer) -> Optional[Self]:
        # The pinned stock lock has no try_lock method. Use its public atomic
        # state with a per-thread owner token and acquire ordering as lock().
        var marker = 0
        var key = Int(Pointer(to=marker)) | 1
        var expected = Int64(BlockingSpinLock.unlocked)
        if not header[].gate.counter.compare_exchange[
            success_ordering=.acquire, failure_ordering=.relaxed
        ](expected, Int64(key)):
            return None
        return Self(unsafe_locked_header=header, unsafe_token=key)

    @inline(.always)
    def __deinit__(deinit self):
        _unlock(self.header, self.token)


@inline(.always)
def _return_cells_locked(header: _HeaderPointer, index: Int) -> Int:
    # Caller holds header lock and has unique custody of this cell span.
    var record = _record(header, index)
    var span = record[].span
    header[].active -= 1
    header[].active_cells -= span
    header[].payload -= record[].bytes
    if record[].shared:
        header[].retained -= record[].bytes
        header[].retained_cells -= span
    record[].bytes = 0
    record[].shared = False
    if span == 1:
        record[].owners = 0
        record[].next = header[].free_head
        header[].free_head = index
    else:
        for offset in range(span):
            var freed = _record(header, index + offset)
            freed[].owners = 0
            freed[].next = header[].free_head
            header[].free_head = index + offset
        record[].span = 1
    if header[].return_listeners:
        return header[].return_listeners.value().capacity()
    return 0


@inline(.always)
def _rollback_slot_locked(header: _HeaderPointer, index: Int):
    # Internal: undo a single-cell uninitialized reservation under header lock.
    var record = _record(header, index)
    header[].active -= 1
    header[].active_cells -= 1
    header[].payload -= record[].bytes
    record[].bytes = 0
    record[].shared = False
    record[].owners = 0
    record[].span = 1
    record[].next = header[].free_head
    header[].free_head = index
    header[].owners -= 1


def _retire_header_after_zero(
    var header: _HeaderPointer, var listeners: Optional[ReturnListenerPool]
):
    while True:
        # No other handle exists; every initialized idle pool value retires.
        for offset in range(header[].capacity):
            var index = header[].capacity - offset - 1
            var record = _record(header, index)
            if record[].initialized:
                record[].initialized = False
                record[].drop(_data(header, index))
        var parent = header[].parent
        var parent_slot = header[].parent_slot
        # The final watched owner cannot coexist with a live subscription.
        # Retire this preinitialized bank outside the watched gate, before its
        # header backing can disappear. Parent/footer links were copied above.
        var retired_listeners = listeners^
        listeners = None
        _ = retired_listeners^
        if header[].owned:
            _free_backing(header.unsafe_bitcast[UInt8]())
        if parent == 0:
            return
        header = _HeaderPointer(unsafe_from_address=parent)
        if parent_slot >= 0:
            # A nested plan consumed the exclusive, uninitialized byte lease.
            # Return its cells and retire the lease's header count in this loop.
            var key = _lock(header)
            var listener_count = _return_cells_locked(header, parent_slot)
            if listener_count == 0:
                header[].owners -= 1
                var release = header[].owners == 0
                if release:
                    listeners = _take_return_bank(header[])
                _unlock(header, key)
                if not release:
                    return
                continue
            _unlock(header, key)
            _notify_returns_with_count(header, listener_count)
        elif parent_slot < -1:
            # An initialized ordinary footer owns this plan's backing. Its
            # payload must retire before the frame cell returns. All child
            # links were copied above: destroying the footer may return/reuse
            # that backing, so do not access the old child header afterwards.
            var index = -(parent_slot + 2)
            var footer_key = _lock(header)
            var footer = _record(header, index)
            footer[].owners = -1
            var initialized = footer[].initialized
            var destroy = footer[].drop
            footer[].initialized = False
            _unlock(header, footer_key)
            if initialized:
                destroy(_data(header, index))
            var key = _lock(header)
            var listener_count = _return_cells_locked(header, index)
            if listener_count == 0:
                header[].owners -= 1
                var release = header[].owners == 0
                if release:
                    listeners = _take_return_bank(header[])
                _unlock(header, key)
                if not release:
                    return
                continue
            _unlock(header, key)
            _notify_returns_with_count(header, listener_count)
        var key = _lock(header)
        header[].owners -= 1
        var release = header[].owners == 0
        if release:
            listeners = _take_return_bank(header[])
        _unlock(header, key)
        if not release:
            return


@inline(.always)
def _release_locked(header: _HeaderPointer, key: Int):
    header[].owners -= 1
    var release = header[].owners == 0
    var listeners: Optional[ReturnListenerPool] = None
    if release:
        listeners = _take_return_bank(header[])
    _unlock(header, key)
    if release:
        _retire_header_after_zero(header, listeners^)


def _release(var header: _HeaderPointer):
    var key = _lock(header)
    _release_locked(header, key)


def _allocation_root(var header: _HeaderPointer) -> _HeaderPointer:
    # Parent links are immutable after publication and retained by each child.
    while header[].parent != 0:
        header = _HeaderPointer(unsafe_from_address=header[].parent)
    return header


def _return_cells(header: _HeaderPointer, index: Int):
    # Caller has unique custody and no outstanding observer can access payload.
    var key = _lock(header)
    var listener_count = _return_cells_locked(header, index)
    _unlock(header, key)
    # Publish physical reuse before detaching and dispatching any readiness.
    # The returning lease still retains this header through notification.
    if listener_count > 0:
        _notify_returns_with_count(header, listener_count)


@inline(.always)
def _finish_return_locked(header: _HeaderPointer, key: Int, index: Int):
    var listener_count = _return_cells_locked(header, index)
    if listener_count == 0:
        _release_locked(header, key)
        return
    _unlock(header, key)
    _notify_returns_with_count(header, listener_count)
    _release(header)


def _finish_return(header: _HeaderPointer, index: Int):
    var key = _lock(header)
    _finish_return_locked(header, key, index)


def _return(header: _HeaderPointer, index: Int):
    var key = _lock(header)
    var record = _record(header, index)
    record[].owners -= 1
    if record[].owners > 0:
        _release_locked(header, key)
        return
    var initialized = record[].initialized and (
        not header[].persistent or header[].closed
    )
    if initialized:
        # -1 prevents concurrent/reentrant checkout until destruction finishes.
        record[].owners = -1
        record[].initialized = False
        var drop_fn = record[].drop
        _unlock(header, key)
        drop_fn(_data(header, index))
        _finish_return(header, index)
        return
    _finish_return_locked(header, key, index)


def _return_trivial(header: _HeaderPointer, index: Int):
    var key = _lock(header)
    var record = _record(header, index)
    record[].owners -= 1
    if record[].owners > 0:
        _release_locked(header, key)
        return
    if not header[].persistent or header[].closed:
        record[].initialized = False
    _finish_return_locked(header, key, index)


def _retire_idle_pool_values(header: _HeaderPointer):
    # Admission is already closed. Claim each idle value under the existing
    # header gate, then run user destruction outside it; active leases retire
    # their value on their final return. No list or extra allocation is needed.
    for index in range(header[].capacity):
        var key = _lock(header)
        var record = _record(header, index)
        var retire = record[].owners == 0 and record[].initialized
        if retire:
            record[].owners = -1
            record[].initialized = False
        _unlock(header, key)
        if retire:
            record[].drop(_data(header, index))
            var reset_key = _lock(header)
            record[].owners = 0
            _unlock(header, reset_key)


def _destroy[T: Movable & Deinitable](pointer: _BytePointer):
    # Only installed by Reservation[T].initialize after constructing exactly T.
    # Retire in place so pinned records keep their initialized address.
    Pointer[T, MutUntrackedOrigin](
        unsafe_from_address=Int(pointer)
    ).unsafe_deinit_pointee()


struct PreparedMemory(Movable, UnsafeAuditedCapture):
    """Owning fixed slab. Preparation is fallible; checkout only reuses cells.

    `bounded=False` refuses fresh reservations after seal. Existing reservations
    and their outputs remain valid. `bounded=True` allows fixed-cell admission
    after seal, without increasing the physical backing.
    """

    var _unsafe_header: _HeaderPointer

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning header; only checked construction or explicit unsafe input.
        """
        pass

    @staticmethod
    def storage_bytes(
        capacity: Int,
        slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        if (
            capacity < 0
            or slot_bytes < 0
            or alignment < align_of[_Header]()
            or alignment & (alignment - 1) != 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var stride = _aligned(slot_bytes, alignment)
        if stride == 0:
            stride = alignment
        var metadata = _checked_add(
            size_of[_Header](), _checked_mul(capacity, size_of[_Record]())
        )
        return _checked_add(
            _aligned(metadata, alignment), _checked_mul(capacity, stride)
        )

    def __init__(
        out self,
        capacity: Int,
        slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
        bounded: Bool = True,
        owner_limit: Int = _MAX,
    ) raises MemoryError:
        if (
            owner_limit < 1
            or capacity < 0
            or slot_bytes < 0
            or alignment < align_of[_Header]()
            or alignment & (alignment - 1) != 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var stride = _aligned(slot_bytes, alignment)
        # A zero-size payload still needs a distinct physical cell.
        if stride == 0:
            stride = alignment
        var metadata = _checked_add(
            size_of[_Header](), _checked_mul(capacity, size_of[_Record]())
        )
        var start = _aligned(metadata, alignment)
        var total = _checked_add(start, _checked_mul(capacity, stride))
        var backing = _allocate_backing(total, alignment)
        self._unsafe_header = backing.unsafe_bitcast[_Header]()
        self._unsafe_header.unsafe_write(
            _Header(
                BlockingSpinLock(),
                1,
                capacity,
                slot_bytes,
                stride,
                start,
                alignment,
                total,
                0,
                0,
                0,
                0,
                0,
                0,
                False,
                False,
                bounded,
                True,
                False,
                _power_of_two_shift(stride),
                0,
                0 if capacity else -1,
                0,
                0,
                0,
                owner_limit,
                0,
                -1,
                start,
                Array[Int, MemoryError.ReasonCount](fill=0),
                0,
                0,
                None,
            )
        )
        for index in range(capacity):
            _record(self._unsafe_header, index).unsafe_write(
                _Record(
                    index + 1 if index + 1 < capacity else -1,
                    1,
                    0,
                    0,
                    0,
                    False,
                    False,
                    _noop,
                )
            )

    def __init__(out self, *, unsafe_header: _HeaderPointer):
        # Internal constructor. Caller has initialized and owns one slab handle.
        self._unsafe_header = unsafe_header

    def __deinit__(deinit self):
        _release(self._unsafe_header)

    def _validate_slot_layout_raw(
        self, size: Int, alignment: Int
    ) raises MemoryError:
        # These layout fields are immutable for the life of the slab.
        var header = self._unsafe_header
        if alignment > header[].alignment:
            raise MemoryError(
                MemoryError.UnsupportedAlignment,
                alignment,
                header[].alignment,
            )
        if size > header[].slot_bytes:
            raise MemoryError(
                MemoryError.ValueTooLarge, size, header[].slot_bytes
            )

    @inline(.always)
    def _validate_slot_layout[T: AnyType](self) raises MemoryError:
        self._validate_slot_layout_raw(size_of[T](), align_of[T]())

    def _reserve_slot_locked_raw(
        self, size: Int, alignment: Int
    ) raises MemoryError -> Int:
        # Internal: caller MUST hold _Gate(self._unsafe_header).
        var header = self._unsafe_header
        header[].attempts += Int(header[].attempts < _MAX)
        if header[].closed:
            header[].refusals += Int(header[].refusals < _MAX)
            _count_reason(header, MemoryError.Closed)
            raise MemoryError(MemoryError.Closed)
        if header[].sealed and not header[].bounded and not header[].persistent:
            header[].refusals += Int(header[].refusals < _MAX)
            _count_reason(header, MemoryError.Sealed)
            raise MemoryError(MemoryError.Sealed)
        try:
            self._validate_slot_layout_raw(size, alignment)
        except error:
            header[].refusals += Int(header[].refusals < _MAX)
            _count_reason(header, error.code)
            raise error^
        while header[].free_head != -1:
            var index = header[].free_head
            var record = _record(header, index)
            if record[].generation != _MAX:
                _retain(header)
                header[].free_head = record[].next
                record[].owners = 1
                record[].span = 1
                record[].generation += 1
                record[].bytes = size
                header[].active += 1
                header[].active_cells += 1
                if header[].active_cells > header[].peak_cells:
                    header[].peak_cells = header[].active_cells
                header[].payload += size
                if header[].payload > header[].peak:
                    header[].peak = header[].payload
                return index
            header[].free_head = record[].next
        header[].refusals += Int(header[].refusals < _MAX)
        _count_reason(header, MemoryError.NoSlot)
        raise MemoryError(MemoryError.NoSlot)

    def _reserve_index_with_gate(
        self, size: Int, alignment: Int, var gate: _Gate
    ) raises MemoryError -> Int:
        # Both admission paths own exactly one guard through every return.
        var index = self._reserve_slot_locked_raw(size, alignment)
        _ = gate^
        return index

    def _reserve_index_blocking(
        self, size: Int, alignment: Int
    ) raises MemoryError -> Int:
        var gate = _Gate(self._unsafe_header)
        return self._reserve_index_with_gate(size, alignment, gate^)

    def _try_reserve_index_nonblocking(
        self, size: Int, alignment: Int
    ) raises MemoryError -> Int:
        var gate = _Gate.try_acquire(self._unsafe_header)
        if not gate:
            # Statistics are guarded by this same gate. A Busy observation
            # cannot mutate them without defeating nonblocking admission.
            raise MemoryError(MemoryError.Busy)
        return self._reserve_index_with_gate(size, alignment, gate.take())

    @inline(.always)
    def reserve[
        T: Movable & Deinitable
    ](self) raises MemoryError -> Reservation[T]:
        var index = self._reserve_index_blocking(size_of[T](), align_of[T]())
        return Reservation[T](
            unsafe_header=self._unsafe_header, unsafe_index=index
        )

    @inline(.always)
    def _try_reserve_nonblocking[
        T: Movable & Deinitable
    ](self) raises MemoryError -> Reservation[T]:
        var index = self._try_reserve_index_nonblocking(
            size_of[T](), align_of[T]()
        )
        return Reservation[T](
            unsafe_header=self._unsafe_header, unsafe_index=index
        )

    @inline(.always)
    def _reserve_slot_locked[
        T: Movable & Deinitable
    ](self) raises MemoryError -> Int:
        return self._reserve_slot_locked_raw(size_of[T](), align_of[T]())

    @inline(.always)
    def _reserve_with_gate[
        T: Movable & Deinitable
    ](self, var gate: _Gate) raises MemoryError -> Reservation[T]:
        var index = self._reserve_index_with_gate(
            size_of[T](), align_of[T](), gate^
        )
        return Reservation[T](
            unsafe_header=self._unsafe_header, unsafe_index=index
        )

    def _reserve_shared[
        T: Movable & Deinitable
    ](self, var value: T) raises MemoryError -> SharedSlot[T]:
        """Internal: reserve, initialize, and share one slot under 1 gate lock.
        """
        var header = self._unsafe_header
        var key = _lock(header)
        var index: Int
        try:
            index = self._reserve_slot_locked[T]()
        except error:
            # Unlock before destroying `value`: ASAP destruction would otherwise
            # drop `value` at the top of `except` while holding `header`'s gate,
            # self-deadlocking if `value` holds handles into this same pool.
            _unlock(header, key)
            _ = value^
            raise error^
        var record = _record(header, index)
        Pointer[T, MutUntrackedOrigin](
            unsafe_from_address=Int(_data(header, index))
        ).unsafe_write(value^)
        record[].drop = _destroy[T]
        record[].initialized = True
        record[].shared = True
        header[].retained += record[].bytes
        header[].retained_cells += 1
        _unlock(header, key)
        return SharedSlot[T](unsafe_header=header, unsafe_index=index)

    def _reserve_shared_with_memory[
        T: Movable & Deinitable,
        make: def(var PreparedMemory) thin -> T,
    ](self) raises MemoryError -> SharedSlot[T]:
        """Internal: clone self, reserve, initialize, and share under 1 lock."""
        var header = self._unsafe_header
        var key = _lock(header)
        try:
            _retain(header)
        except error:
            _unlock(header, key)
            raise error^
        var index: Int
        try:
            index = self._reserve_slot_locked[T]()
        except error:
            header[].owners -= 1
            _unlock(header, key)
            raise error^
        var record = _record(header, index)
        Pointer[T, MutUntrackedOrigin](
            unsafe_from_address=Int(_data(header, index))
        ).unsafe_write(make(PreparedMemory(unsafe_header=header)))
        record[].drop = _destroy[T]
        record[].initialized = True
        record[].shared = True
        header[].retained += record[].bytes
        header[].retained_cells += 1
        _unlock(header, key)
        return SharedSlot[T](unsafe_header=header, unsafe_index=index)

    def _reserve_shared_pair[
        T: Movable & Deinitable
    ](self, var value: T) raises MemoryError -> Tuple[
        SharedSlot[T], SharedSlot[T]
    ]:
        """Internal: reserve, initialize, share, and clone once under 1 lock."""
        var header = self._unsafe_header
        var key = _lock(header)
        var index: Int
        try:
            index = self._reserve_slot_locked[T]()
        except error:
            _unlock(header, key)
            _ = value^
            raise error^
        try:
            _retain(header)
        except error:
            _rollback_slot_locked(header, index)
            _unlock(header, key)
            _ = value^
            raise error^
        var record = _record(header, index)
        Pointer[T, MutUntrackedOrigin](
            unsafe_from_address=Int(_data(header, index))
        ).unsafe_write(value^)
        record[].drop = _destroy[T]
        record[].initialized = True
        record[].shared = True
        record[].owners = 2
        header[].retained += record[].bytes
        header[].retained_cells += 1
        _unlock(header, key)
        return (
            SharedSlot[T](unsafe_header=header, unsafe_index=index),
            SharedSlot[T](unsafe_header=header, unsafe_index=index),
        )

    def _reserve_run_admission[
        A: Movable & Deinitable,
        B: Movable & Deinitable,
        C: Movable & Deinitable,
    ](self, var shared_b_value: B) raises MemoryError -> Tuple[
        Reservation[A], SharedSlot[B], SharedSlot[B], Reservation[C]
    ]:
        """Internal: batch 3 slot reservations + shared B + clone under 1 lock.
        """
        var header = self._unsafe_header
        var key = _lock(header)
        var idx_a: Int
        try:
            idx_a = self._reserve_slot_locked[A]()
        except error:
            _unlock(header, key)
            _ = shared_b_value^
            raise error^
        var idx_b: Int
        try:
            idx_b = self._reserve_slot_locked[B]()
        except error:
            _rollback_slot_locked(header, idx_a)
            _unlock(header, key)
            _ = shared_b_value^
            raise error^
        var idx_c: Int
        try:
            idx_c = self._reserve_slot_locked[C]()
        except error:
            _rollback_slot_locked(header, idx_b)
            _rollback_slot_locked(header, idx_a)
            _unlock(header, key)
            _ = shared_b_value^
            raise error^
        try:
            _retain(header)
        except error:
            _rollback_slot_locked(header, idx_c)
            _rollback_slot_locked(header, idx_b)
            _rollback_slot_locked(header, idx_a)
            _unlock(header, key)
            _ = shared_b_value^
            raise error^
        var rec_b = _record(header, idx_b)
        Pointer[B, MutUntrackedOrigin](
            unsafe_from_address=Int(_data(header, idx_b))
        ).unsafe_write(shared_b_value^)
        rec_b[].drop = _destroy[B]
        rec_b[].initialized = True
        rec_b[].shared = True
        rec_b[].owners = 2
        header[].retained += rec_b[].bytes
        header[].retained_cells += 1
        _unlock(header, key)
        return (
            Reservation[A](unsafe_header=header, unsafe_index=idx_a),
            SharedSlot[B](unsafe_header=header, unsafe_index=idx_b),
            SharedSlot[B](unsafe_header=header, unsafe_index=idx_b),
            Reservation[C](unsafe_header=header, unsafe_index=idx_c),
        )

    def _reserve_run_admission_with_memory[
        A: Movable & Deinitable,
        B: Movable & Deinitable,
        C: Movable & Deinitable,
    ](self, var shared_b_value: B) raises MemoryError -> Tuple[
        Reservation[A],
        SharedSlot[B],
        SharedSlot[B],
        Reservation[C],
        PreparedMemory,
        PreparedMemory,
    ]:
        """Internal: batch run admission + 2 memory clones under 1 lock."""
        var header = self._unsafe_header
        var key = _lock(header)
        var idx_a: Int
        try:
            idx_a = self._reserve_slot_locked[A]()
        except error:
            _unlock(header, key)
            _ = shared_b_value^
            raise error^
        var idx_b: Int
        try:
            idx_b = self._reserve_slot_locked[B]()
        except error:
            _rollback_slot_locked(header, idx_a)
            _unlock(header, key)
            _ = shared_b_value^
            raise error^
        var idx_c: Int
        try:
            idx_c = self._reserve_slot_locked[C]()
        except error:
            _rollback_slot_locked(header, idx_b)
            _rollback_slot_locked(header, idx_a)
            _unlock(header, key)
            _ = shared_b_value^
            raise error^
        var retained_extra = 0
        try:
            _retain(header)
            retained_extra += 1
            _retain(header)
            retained_extra += 1
            _retain(header)
            retained_extra += 1
        except error:
            header[].owners -= retained_extra
            _rollback_slot_locked(header, idx_c)
            _rollback_slot_locked(header, idx_b)
            _rollback_slot_locked(header, idx_a)
            _unlock(header, key)
            _ = shared_b_value^
            raise error^
        var rec_b = _record(header, idx_b)
        Pointer[B, MutUntrackedOrigin](
            unsafe_from_address=Int(_data(header, idx_b))
        ).unsafe_write(shared_b_value^)
        rec_b[].drop = _destroy[B]
        rec_b[].initialized = True
        rec_b[].shared = True
        rec_b[].owners = 2
        header[].retained += rec_b[].bytes
        header[].retained_cells += 1
        _unlock(header, key)
        return (
            Reservation[A](unsafe_header=header, unsafe_index=idx_a),
            SharedSlot[B](unsafe_header=header, unsafe_index=idx_b),
            SharedSlot[B](unsafe_header=header, unsafe_index=idx_b),
            Reservation[C](unsafe_header=header, unsafe_index=idx_c),
            PreparedMemory(unsafe_header=header),
            PreparedMemory(unsafe_header=header),
        )

    def allocate_bytes(
        self, size: Int, alignment: Int = 1
    ) raises MemoryError -> BufferLease:
        """Fallible variable-sized allocation from contiguous physical cells.

        Charges complete occupied cells. Fragmentation can refuse a request
        even when the sum of free bytes is sufficient. No backing grows.
        """
        return Self._allocate_bytes_in(self._unsafe_header, size, alignment)

    @staticmethod
    def _byte_request_error(
        header: _HeaderPointer,
        size: Int,
        alignment: Int,
        preparation: Optional[Bool],
    ) -> Optional[MemoryError]:
        """Check admission while the caller holds the retained header's gate."""
        if header[].closed:
            return MemoryError(MemoryError.Closed)
        if case .some(startup) = preparation:
            if header[].persistent:
                return MemoryError(MemoryError.PreparedOnly)
            if startup and header[].sealed:
                return MemoryError(MemoryError.Sealed)
            if not startup and not header[].sealed:
                return MemoryError(MemoryError.NotSealed)
            if not startup and not header[].bounded:
                return MemoryError(MemoryError.PreparedOnly)
        elif header[].sealed and not header[].bounded:
            # Preserve the existing mixed-phase PreparedMemory interface.
            return MemoryError(MemoryError.Sealed)
        if alignment < 1 or alignment & (alignment - 1) != 0 or size < 0:
            return MemoryError(MemoryError.InvalidLayout)
        if alignment > header[].alignment:
            return MemoryError(
                MemoryError.UnsupportedAlignment, alignment, header[].alignment
            )
        return None

    @staticmethod
    def _allocate_cells_locked(
        header: _HeaderPointer,
        size: Int,
        alignment: Int,
        retained: Bool = False,
    ) raises MemoryError -> Int:
        # Caller holds _Gate(header) and has validated the byte request.
        var cells = _cells_for_size(header, size)
        var first = -1
        if cells == 1:
            while header[].free_head != -1:
                var index = header[].free_head
                var record = _record(header, index)
                if record[].generation != _MAX:
                    _retain(header)
                    header[].free_head = record[].next
                    record[].next = alignment
                    record[].owners = 1
                    record[].span = 1
                    record[].generation += 1
                    record[].bytes = size
                    record[].initialized = False
                    record[].shared = retained
                    header[].active += 1
                    header[].active_cells += 1
                    if header[].active_cells > header[].peak_cells:
                        header[].peak_cells = header[].active_cells
                    header[].payload += size
                    if header[].payload > header[].peak:
                        header[].peak = header[].payload
                    if retained:
                        header[].retained += size
                        header[].retained_cells += 1
                    first = index
                    break
                header[].free_head = record[].next
        else:
            var consecutive = 0
            for index in range(header[].capacity):
                var record = _record(header, index)
                if record[].owners == 0 and record[].generation < _MAX:
                    consecutive += 1
                else:
                    consecutive = 0
                if consecutive == cells:
                    _retain(header)
                    first = index + 1 - cells
                    for offset in range(cells):
                        _record(header, first + offset)[].owners = -2
                    var head = _record(header, first)
                    head[].next = alignment
                    head[].owners = 1
                    head[].span = cells
                    head[].generation += 1
                    head[].bytes = size
                    head[].initialized = False
                    head[].shared = retained
                    # Rebuild the intrusive free list, excluding every admitted cell.
                    header[].free_head = -1
                    for offset in range(header[].capacity):
                        var candidate = header[].capacity - offset - 1
                        var item = _record(header, candidate)
                        if item[].owners == 0:
                            item[].next = header[].free_head
                            header[].free_head = candidate
                    header[].active += 1
                    header[].active_cells += cells
                    if header[].active_cells > header[].peak_cells:
                        header[].peak_cells = header[].active_cells
                    header[].payload += size
                    if header[].payload > header[].peak:
                        header[].peak = header[].payload
                    if retained:
                        header[].retained += size
                        header[].retained_cells += cells
                    break
        if first == -1:
            header[].refusals += Int(header[].refusals < _MAX)
            _count_reason(header, MemoryError.NoSlot)
            raise MemoryError(MemoryError.NoSlot, size)
        return first

    @staticmethod
    def _allocate_region_bytes(
        header: _HeaderPointer,
        size: Int,
        alignment: Int,
        preparation: Bool,
        *,
        retained: Bool = False,
    ) raises MemoryError -> Optional[BufferLease]:
        """Admit a phase-specific byte request; an empty payload uses no cell.

        Caller retains the header. The same gate serializes phase/closure checks
        with admission, so a startup alias cannot race sealing into execution.
        """
        if size != 0:
            return Self._allocate_bytes_in(
                header,
                size,
                alignment,
                preparation=preparation,
                retained=retained,
            )
        var gate = _Gate(header)
        header[].attempts += Int(header[].attempts < _MAX)
        var error = Self._byte_request_error(
            header, size, alignment, preparation
        )
        if error:
            var reason = error.take()
            header[].refusals += Int(header[].refusals < _MAX)
            _count_reason(header, reason.code)
            _ = gate^
            raise reason^
        _ = gate^
        return None

    @staticmethod
    def _retain_and_allocate_region_bytes(
        header: _HeaderPointer,
        size: Int,
        alignment: Int,
        preparation: Bool,
    ) raises MemoryError -> Tuple[PreparedMemory, Optional[BufferLease]]:
        """Retain the region owner and admit phase-specific bytes under 1 lock.
        """
        var gate = _Gate(header)
        _retain(header)
        header[].attempts += Int(header[].attempts < _MAX)
        var error = Self._byte_request_error(
            header, size, alignment, preparation
        )
        if error:
            var reason = error.take()
            header[].owners -= 1
            header[].refusals += Int(header[].refusals < _MAX)
            _count_reason(header, reason.code)
            _ = gate^
            raise reason^
        if size == 0:
            _ = gate^
            return (PreparedMemory(unsafe_header=header), None)
        var first: Int
        try:
            first = Self._allocate_cells_locked(header, size, alignment)
        except refusal:
            header[].owners -= 1
            _ = gate^
            raise refusal^
        _ = gate^
        # Byte payloads are zeroed outside the gate before publication, also on reuse.
        unsafe_memset_zero(_data(header, first), size)
        return (
            PreparedMemory(unsafe_header=header),
            Optional(
                BufferLease(
                    unsafe_bytes=ErasedLease(
                        unsafe_header=header, unsafe_index=first
                    )
                )
            ),
        )

    @staticmethod
    def _allocate_bytes_in(
        header: _HeaderPointer,
        size: Int,
        alignment: Int,
        *,
        preparation: Optional[Bool] = None,
        retained: Bool = False,
    ) raises MemoryError -> BufferLease:
        # The caller retains this header through admission.
        var gate = _Gate(header)
        header[].attempts += Int(header[].attempts < _MAX)
        var error = Self._byte_request_error(
            header, size, alignment, preparation
        )
        if error:
            var reason = error.take()
            header[].refusals += Int(header[].refusals < _MAX)
            _count_reason(header, reason.code)
            _ = gate^
            raise reason^
        var first = Self._allocate_cells_locked(
            header, size, alignment, retained
        )
        _ = gate^
        # Byte payloads are zeroed outside the gate before publication, also on reuse.
        if size > 0:
            unsafe_memset_zero(_data(header, first), size)
        return BufferLease(
            unsafe_bytes=ErasedLease(unsafe_header=header, unsafe_index=first)
        )

    def try_clone(self) raises MemoryError -> Self:
        """Retain the same allocation authority for a projected environment."""
        var gate = _Gate(self._unsafe_header)
        _retain(self._unsafe_header)
        var result = Self(unsafe_header=self._unsafe_header)
        _ = gate^
        return result^

    @inline(.always)
    def same_backing(self, other: Self) -> Bool:
        """Whether two service views retain the identical physical owner."""
        return self._unsafe_header == other._unsafe_header

    def _shares_allocation(self, other: Self) -> Bool:
        """Whether both regions use the same root allocation."""
        return self._shares_header_allocation(other._unsafe_header)

    def _allocation_identity(self) -> Int:
        """Identity for comparisons while an owner retains the root."""
        return Int(_allocation_root(self._unsafe_header))

    def _shares_header_allocation(self, header: _HeaderPointer) -> Bool:
        if self._unsafe_header == header:
            return True
        return _allocation_root(self._unsafe_header) == _allocation_root(header)

    @inline(.always)
    def identity(self) -> Int:
        return Int(self._unsafe_header)

    def seal(self):
        var gate = _Gate(self._unsafe_header)
        self._unsafe_header[].sealed = True
        var child_address = self._unsafe_header[].first_child
        while child_address != 0:
            var child = _HeaderPointer(unsafe_from_address=child_address)
            var child_key = _lock(child)
            child[].sealed = True
            child_address = child[].next_child
            _unlock(child, child_key)
        _ = gate

    def prepare_return_listeners(
        self, var bank: ReturnListenerPool
    ) raises MemoryError:
        """Install one explicit startup bank before aliases, sealing or admission.

        A descendant bank would own its watched ancestor and form an ownership
        cycle. Independent banks and sibling regions in one plan are accepted.
        """
        var header = self._unsafe_header
        var parent = bank._pool._unsafe_memory._unsafe_header
        while True:
            if parent == header:
                raise MemoryError(MemoryError.InvalidLayout)
            if parent[].parent == 0:
                break
            parent = _HeaderPointer(unsafe_from_address=parent[].parent)
        var gate = _Gate(header)
        if (
            header[].owners != 1
            or header[].active != 0
            or header[].return_listeners
        ):
            raise MemoryError(MemoryError.Busy)
        if header[].closed or header[].sealed:
            raise MemoryError(MemoryError.Sealed)
        _install_return_bank(header[], bank^)
        _ = gate^
        _ = self._unsafe_header

    def subscribe_returns(self) raises MemoryError -> ReturnSubscription:
        """Retain the watched owner and admit one unique startup listener slot.
        """
        var owner = self.try_clone()
        # The bank is immutable after preparation; owner prevents its retirement.
        if not self._unsafe_header[].return_listeners:
            raise MemoryError(MemoryError.NoSlot)
        var listener = (
            self._unsafe_header[].return_listeners.value()._pool.try_checkout()
        )
        var result = ReturnSubscription(
            unsafe_owner=owner^, unsafe_listener=listener^
        )
        _ = result.reset()
        _ = self._unsafe_header
        return result^

    def close(self):
        var gate = _Gate(self._unsafe_header)
        self._unsafe_header[].closed = True
        var child_address = self._unsafe_header[].first_child
        while child_address != 0:
            var child = _HeaderPointer(unsafe_from_address=child_address)
            var child_key = _lock(child)
            child[].closed = True
            child_address = child[].next_child
            _unlock(child, child_key)
        _ = gate
        # User destructors can re-enter this allocation. Run them only after
        # both the parent and child gates used for publication are released.
        _retire_idle_pool_values(self._unsafe_header)
        _notify_returns(self._unsafe_header)
        child_address = self._unsafe_header[].first_child
        while child_address != 0:
            var child = _HeaderPointer(unsafe_from_address=child_address)
            var next_child = child[].next_child
            _retire_idle_pool_values(child)
            _notify_returns(child)
            child_address = next_child
        _ = self._unsafe_header

    def reusable_capacity(self) -> Int:
        """Count cells whose generation still permits another admission."""
        var header = self._unsafe_header
        var gate = _Gate(header)
        var count = 0
        for index in range(header[].capacity):
            count += Int(_record(header, index)[].generation < _MAX)
        _ = gate^
        _ = self._unsafe_header
        return count

    def available(self) raises MemoryError -> Int:
        """Observe currently free reusable cells under the admission gate."""
        var header = self._unsafe_header
        var gate = _Gate(header)
        if header[].closed:
            raise MemoryError(MemoryError.Closed)
        var count = 0
        for index in range(header[].capacity):
            var record = _record(header, index)
            count += Int(record[].owners == 0 and record[].generation < _MAX)
        _ = gate^
        _ = self._unsafe_header
        return count

    def usage(self) -> MemoryUsage:
        var p = self._unsafe_header
        var gate = _Gate(p)
        var result = MemoryUsage(
            p[].committed,
            p[].start,
            p[].active,
            p[].payload,
            p[].retained,
            p[].peak,
            p[].attempts,
            p[].refusals,
            p[].closed,
            p[].sealed,
            p[].active_cells * p[].stride,
            p[].retained_cells * p[].stride,
            p[].peak_cells * p[].stride,
            p[].capacity,
            p[].rejection_reasons.copy(),
        )
        _ = gate
        return result^


struct Reservation[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Admitted uninitialized cell; dropping it rolls admission back."""

    var _unsafe_header: _HeaderPointer
    var _unsafe_index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Recursively validate the retained payload before stored erasure."""
        require_owned_capture[Self.T]()

    def __init__(out self, *, unsafe_header: _HeaderPointer, unsafe_index: Int):
        """Unsafe: transfer exactly one live admitted owner at this valid index.

        The caller must not duplicate the ownership count or weaken a backing
        origin. For typed leases the initialized cell must contain exactly T.
        """
        self._unsafe_header = unsafe_header
        self._unsafe_index = unsafe_index

    def __deinit__(deinit self):
        _return(self._unsafe_header, self._unsafe_index)

    def erase_uninitialized(deinit self) -> UninitializedSlot:
        """Transfer accepted empty storage without installing a T destructor."""
        var header = self._unsafe_header
        var index = self._unsafe_index
        _ = self._unsafe_header
        _ = self._unsafe_index
        return UninitializedSlot(unsafe_header=header, unsafe_index=index)

    def _unsafe_assume_initialized(deinit self) -> SlotLease[Self.T]:
        var header = self._unsafe_header
        var index = self._unsafe_index
        _ = self._unsafe_header
        _ = self._unsafe_index
        return SlotLease[Self.T](unsafe_header=header, unsafe_index=index)

    def _unsafe_external_pointer(self) -> Pointer[Self.T, MutUntrackedOrigin]:
        """Unsafe: borrow uninitialized storage only for an external T producer.

        The caller retains this reservation through completion, permits no read
        before the producer initializes exactly T, and commits its witness only
        after that producer has completely written the value.
        """
        return _data(self._unsafe_header, self._unsafe_index).unsafe_bitcast[
            Self.T
        ]()

    @inline(.always)
    def _unsafe_finish_external_write(deinit self) -> SlotLease[Self.T]:
        """Unsafe: commit the exact T already written by the paired producer.

        This transfers one admitted owner; it does not readmit storage. Closure
        cannot invalidate an already accepted write. No T destructor is installed
        until the external producer has completed initialization.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        var record = _record(header, index)
        record[].drop = _destroy[Self.T]
        record[].initialized = True
        _ = gate^
        _ = self._unsafe_header
        _ = self._unsafe_index
        return SlotLease[Self.T](unsafe_header=header, unsafe_index=index)

    @inline(.always)
    def initialize(deinit self, var value: Self.T) -> SlotLease[Self.T]:
        var header = self._unsafe_header
        var index = self._unsafe_index
        Pointer[Self.T, MutUntrackedOrigin](
            unsafe_from_address=Int(_data(header, index))
        ).unsafe_write(value^)
        _record(header, index)[].drop = _destroy[Self.T]
        _record(header, index)[].initialized = True
        # All fields are copied scalars; skip the reservation destructor because
        # its admitted ownership moves into the initialized lease.
        _ = self._unsafe_header
        _ = self._unsafe_index
        return SlotLease[Self.T](unsafe_header=header, unsafe_index=index)


struct SlotLease[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Exclusive stable value, destroyed once on its last owning handle."""

    var _unsafe_header: _HeaderPointer
    var _unsafe_index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Recursively validate the retained payload before stored erasure."""
        require_owned_capture[Self.T]()

    @inline(.always)
    def __init__(out self, *, unsafe_header: _HeaderPointer, unsafe_index: Int):
        """Unsafe: transfer exactly one live admitted owner at this valid index.

        The caller must not duplicate the ownership count or weaken a backing
        origin. For typed leases the initialized cell must contain exactly T.
        """
        self._unsafe_header = unsafe_header
        self._unsafe_index = unsafe_index

    @inline(.always)
    def __deinit__(deinit self):
        comptime if conforms_to(Self.T, TrivialRegisterPassable):
            _return_trivial(self._unsafe_header, self._unsafe_index)
        else:
            _return(self._unsafe_header, self._unsafe_index)

    @inline(.always)
    def value(ref self) -> ref[self] Self.T:
        return Pointer[Self.T, origin_of(self)](
            unsafe_from_address=Int(
                _data(self._unsafe_header, self._unsafe_index)
            )
        )[]

    @inline(.always)
    def address(self) -> Int:
        return Int(_data(self._unsafe_header, self._unsafe_index))

    @inline(.always)
    def generation(self) -> Int:
        return _record(self._unsafe_header, self._unsafe_index)[].generation

    def share(deinit self) -> SharedSlot[Self.T]:
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        _record(header, index)[].shared = True
        header[].retained += _record(header, index)[].bytes
        header[].retained_cells += _record(header, index)[].span
        _ = self._unsafe_header
        _ = self._unsafe_index
        _ = gate
        return SharedSlot[Self.T](unsafe_header=header, unsafe_index=index)

    def _unsafe_retire_pool_value(deinit self):
        """Internal: permanently retire one exclusive persistent inventory cell.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        var record = _record(header, index)
        record[].owners = -1
        record[].generation = _MAX
        var initialized = record[].initialized
        record[].initialized = False
        _ = gate
        if initialized:
            record[].drop(_data(header, index))
        _finish_return(header, index)
        _ = self._unsafe_header
        _ = self._unsafe_index

    @inline(.always)
    def erase(deinit self) -> ErasedLease:
        """Forget T only after its stored ownership evidence has been checked.
        """
        require_owned_capture[Self.T]()
        return self^._unsafe_erase()

    @inline(.always)
    def _unsafe_erase(deinit self) -> ErasedLease:
        """Unsafe: caller proves payload origins remain valid through retirement.

        This bypass is for reviewed internal records or explicit unsafe opt-in.
        Keeping the backing alone does not prove pointee-origin independence.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        _ = self._unsafe_header
        _ = self._unsafe_index
        return ErasedLease(unsafe_header=header, unsafe_index=index)


struct SharedSlot[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Immutable aliases retaining one physical slot until last retirement."""

    var _unsafe_header: _HeaderPointer
    var _unsafe_index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Recursively validate the retained payload before stored erasure."""
        require_owned_capture[Self.T]()

    def __init__(out self, *, unsafe_header: _HeaderPointer, unsafe_index: Int):
        """Unsafe: transfer exactly one live admitted owner at this valid index.

        The caller must not duplicate the ownership count or weaken a backing
        origin. For typed leases the initialized cell must contain exactly T.
        """
        self._unsafe_header = unsafe_header
        self._unsafe_index = unsafe_index

    def __deinit__(deinit self):
        comptime if conforms_to(Self.T, TrivialRegisterPassable):
            _return_trivial(self._unsafe_header, self._unsafe_index)
        else:
            _return(self._unsafe_header, self._unsafe_index)

    @inline(.always)
    def value(self) -> ref[self] Self.T:
        return Pointer[Self.T, origin_of(self)](
            unsafe_from_address=Int(
                _data(self._unsafe_header, self._unsafe_index)
            )
        )[]

    def erase(deinit self) -> SharedErasedLease:
        """Transfer this same shared generation after checking its owned payload.
        """
        require_owned_capture[Self.T]()
        var header = self._unsafe_header
        var index = self._unsafe_index
        _ = self._unsafe_header
        _ = self._unsafe_index
        return SharedErasedLease(unsafe_header=header, unsafe_index=index)

    def _shares_allocation(self, memory: PreparedMemory) -> Bool:
        """Whether this slot and the supplied region use the same allocation."""
        return memory._shares_header_allocation(self._unsafe_header)

    def is_unique(self) -> Bool:
        """Observe whether this is the only owning alias of the physical cell.
        """
        var gate = _Gate(self._unsafe_header)
        var unique = (
            _record(self._unsafe_header, self._unsafe_index)[].owners == 1
        )
        _ = gate
        return unique

    def downgrade(self) raises MemoryError -> WeakSlot[Self.T]:
        """Retain the backing and this generation, without retaining T."""
        var header = self._unsafe_header
        var gate = _Gate(header)
        _retain(header)
        var generation = _record(header, self._unsafe_index)[].generation
        _ = gate
        return WeakSlot[Self.T](
            unsafe_header=header,
            unsafe_index=self._unsafe_index,
            unsafe_generation=generation,
        )

    def try_into_unique(
        deinit self,
    ) -> Tuple[Optional[SlotLease[Self.T]], Optional[Self]]:
        """Transfer the sole strong owner to an exclusive lease without dropping T.

        Refusal preserves this alias. Weak upgrades return None during exclusive
        ownership; resharing this still-live value permits upgrades again.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        var record = _record(header, index)
        if record[].owners != 1:
            _ = gate^
            return None, Optional(self^)
        record[].shared = False
        header[].retained -= record[].bytes
        header[].retained_cells -= record[].span
        _ = gate^
        _ = self._unsafe_header
        _ = self._unsafe_index
        return (
            Optional(
                SlotLease[Self.T](unsafe_header=header, unsafe_index=index)
            ),
            None,
        )

    def try_unwrap(deinit self) -> Tuple[Optional[Self.T], Optional[Self]]:
        """Extract a unique ordinary value, preserving this alias on refusal.

        Unlike into_inner, a competing strong owner does not consume this alias.
        The same gate excludes a concurrent weak upgrade before extraction.
        Persistent inventories retain T and return the original alias unchanged.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        var record = _record(header, index)
        if record[].owners != 1 or header[].persistent:
            _ = gate^
            return None, Optional(self^)
        record[].owners = -1
        record[].initialized = False
        _ = gate^
        _ = self._unsafe_header
        _ = self._unsafe_index
        var value = Pointer[Self.T, MutUntrackedOrigin](
            unsafe_from_address=Int(_data(header, index))
        ).unsafe_take_pointee()
        _finish_return(header, index)
        return Optional(value^), None

    def into_last(deinit self) -> Optional[SlotLease[Self.T]]:
        """Atomically retire an alias or transfer the last owner exclusively.

        The last owner retains initialized T, including a persistent pool value,
        until its caller finishes retirement. Weak upgrades cannot revive that
        exclusive generation. No new backing retain or allocation is needed.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        _ = self._unsafe_header
        _ = self._unsafe_index
        var key = _lock(header)
        var record = _record(header, index)
        if record[].owners == 1:
            record[].shared = False
            header[].retained -= record[].bytes
            header[].retained_cells -= record[].span
            _unlock(header, key)
            return SlotLease[Self.T](unsafe_header=header, unsafe_index=index)
        record[].owners -= 1
        _release_locked(header, key)
        return None

    def into_inner(deinit self) -> Optional[Self.T]:
        """Atomically retire this alias; the last ordinary owner extracts T.

        An open persistent pool retains its initialized value and returns None.
        A closed pool destroys its value on the last return. The cell returns
        before the moved T is published, allowing iterative graph retirement.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        _ = self._unsafe_header
        _ = self._unsafe_index
        var key = _lock(header)
        var record = _record(header, index)
        if record[].owners != 1:
            record[].owners -= 1
            _release_locked(header, key)
            return None
        var extract = not header[].persistent
        var destroy = (
            header[].persistent and header[].closed and record[].initialized
        )
        if not extract and not destroy:
            _finish_return_locked(header, key, index)
            return None
        record[].owners = -1
        record[].initialized = False
        var drop_fn = record[].drop
        _unlock(header, key)
        if extract:
            var value = Pointer[Self.T, MutUntrackedOrigin](
                unsafe_from_address=Int(_data(header, index))
            ).unsafe_take_pointee()
            _finish_return(header, index)
            return Optional(value^)
        drop_fn(_data(header, index))
        _finish_return(header, index)
        return None

    @inline(.always)
    def _unsafe_mut_pointer(self) -> Pointer[Self.T, MutUntrackedOrigin]:
        """Internal: caller must synchronize every access across aliases."""
        return Pointer[Self.T, MutUntrackedOrigin](
            unsafe_from_address=Int(
                _data(self._unsafe_header, self._unsafe_index)
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        var gate = _Gate(self._unsafe_header)
        var record = _record(self._unsafe_header, self._unsafe_index)
        if record[].owners == _MAX:
            self._unsafe_header[].refusals += Int(
                self._unsafe_header[].refusals < _MAX
            )
            _count_reason(self._unsafe_header, MemoryError.OwnerLimit)
            _ = gate
            raise MemoryError(MemoryError.OwnerLimit)
        _retain(self._unsafe_header)
        record[].owners += 1
        _ = gate
        return Self(
            unsafe_header=self._unsafe_header, unsafe_index=self._unsafe_index
        )


struct WeakSlot[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Generation-checked weak ownership. Only the physical backing is retained.
    """

    var _unsafe_header: _HeaderPointer
    var _unsafe_index: Int
    var _unsafe_generation: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(
        out self,
        *,
        unsafe_header: _HeaderPointer,
        unsafe_index: Int,
        unsafe_generation: Int,
    ):
        """Unsafe: transfer one counted backing owner and the exact typed generation.
        """
        self._unsafe_header = unsafe_header
        self._unsafe_index = unsafe_index
        self._unsafe_generation = unsafe_generation

    def __deinit__(deinit self):
        _release(self._unsafe_header)

    def try_clone(self) raises MemoryError -> Self:
        var gate = _Gate(self._unsafe_header)
        _retain(self._unsafe_header)
        _ = gate
        return Self(
            unsafe_header=self._unsafe_header,
            unsafe_index=self._unsafe_index,
            unsafe_generation=self._unsafe_generation,
        )

    def upgrade(self) raises MemoryError -> Optional[SharedSlot[Self.T]]:
        """Retain the live matching value, or None after its strong generation ends.

        A retain refusal leaves this weak handle and all strong owners unchanged.
        Retirement claims and admission reuse share this gate, so an upgrade can
        never publish a value whose destructor has begun.
        """
        var header = self._unsafe_header
        var gate = _Gate(header)
        var record = _record(header, self._unsafe_index)
        if (
            record[].generation != self._unsafe_generation
            or record[].owners <= 0
            or not record[].initialized
            or not record[].shared
        ):
            _ = gate
            return None
        _retain(header)
        record[].owners += 1
        _ = gate
        return SharedSlot[Self.T](
            unsafe_header=header, unsafe_index=self._unsafe_index
        )

    def into_shared(deinit self) -> Optional[SharedSlot[Self.T]]:
        """Transfer this weak owner's backing retain into a live strong view.

        Consuming the weak handle needs no new header retain or allocation.
        Generation and retirement checks share the ordinary upgrade gate.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        var generation = self._unsafe_generation
        _ = self._unsafe_header
        _ = self._unsafe_index
        _ = self._unsafe_generation
        var key = _lock(header)
        var record = _record(header, index)
        var live = (
            record[].generation == generation
            and record[].owners > 0
            and record[].initialized
            and record[].shared
        )
        if live:
            # The counted weak backing owner becomes this strong owner. Since
            # it was not already strong, record owners cannot overflow here.
            record[].owners += 1
            _unlock(header, key)
            return SharedSlot[Self.T](unsafe_header=header, unsafe_index=index)
        _release_locked(header, key)
        return None


struct ErasedLease(Movable, UnsafeAuditedCapture):
    """Opaque initialized ownership; constructor-paired destructor is retained.
    """

    var _unsafe_header: _HeaderPointer
    var _unsafe_index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning header; only checked construction or explicit unsafe input.
        """
        pass

    def __init__(out self, *, unsafe_header: _HeaderPointer, unsafe_index: Int):
        """Unsafe: transfer exactly one live admitted owner at this valid index.

        The caller must not duplicate the ownership count or weaken a backing
        origin. For typed leases the initialized cell must contain exactly T.
        """
        self._unsafe_header = unsafe_header
        self._unsafe_index = unsafe_index

    def __deinit__(deinit self):
        _return(self._unsafe_header, self._unsafe_index)

    @inline(.always)
    def _unsafe_data(self) -> _BytePointer:
        """Internal unsafe pointer: caller must match the constructor's type."""
        return _data(self._unsafe_header, self._unsafe_index)

    def is_unique(self) -> Bool:
        """Observe whether this is the only owning alias of the physical cell.
        """
        var gate = _Gate(self._unsafe_header)
        var unique = (
            _record(self._unsafe_header, self._unsafe_index)[].owners == 1
        )
        _ = gate
        return unique

    def into_uninitialized(deinit self) raises MemoryError -> UninitializedSlot:
        """Transfer an exclusive byte record only when no payload is live."""
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        var record = _record(header, index)
        if (
            record[].owners != 1
            or record[].initialized
            or record[].shared
            or record[].span <= 0
        ):
            _ = gate^
            _ = self._unsafe_header
            raise MemoryError(MemoryError.InvalidLayout)
        _ = gate^
        _ = self._unsafe_header
        _ = self._unsafe_index
        return UninitializedSlot(unsafe_header=header, unsafe_index=index)

    def _unsafe_transfer_to_plan(deinit self, plan: _HeaderPointer):
        """Move an exclusive byte owner to the plan stored in its payload."""
        plan[].parent = Int(self._unsafe_header)
        plan[].parent_slot = self._unsafe_index
        _ = self._unsafe_header
        _ = self._unsafe_index

    def _unsafe_transfer_initialized_to_plan(
        deinit self, plan: _HeaderPointer
    ) raises MemoryError:
        """Retain an initialized ordinary backing footer until the last child.

        Unsafe: the plan lies in backing owned by this exact payload and is not
        yet published. The unique footer's installed destructor retires that
        backing before its own cell returns. Persistent pool values instead
        use _unsafe_transfer_to_plan so their payload remains reusable.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        var record = _record(header, index)
        if (
            header[].persistent
            or record[].owners != 1
            or not record[].initialized
            or record[].shared
            or record[].span <= 0
            or index > Int.max - 2
        ):
            _ = gate^
            _ = self._unsafe_header
            raise MemoryError(MemoryError.InvalidLayout)
        plan[].parent = Int(header)
        plan[].parent_slot = -(index + 2)
        _ = gate^
        _ = self._unsafe_header
        _ = self._unsafe_index

    def _unsafe_transfer_bytes_to_program_allocator(
        deinit self,
    ) -> _BytePointer:
        """Consume a sole byte owner; the record must have no live destructor.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        _record(header, index)[].owners = _PROGRAM_ALLOCATION
        var pointer = _data(header, index)
        _ = gate
        # Both the occupied cells and the retained backing move to the record.
        _ = self._unsafe_header
        _ = self._unsafe_index
        return pointer

    def _unsafe_try_clone_shared(self) raises MemoryError -> Self:
        """Unsafe: every alias must treat T as immutable until final retirement.

        No alias may take T or publish unsynchronized mutation. Retention is
        checked before changing either ownership or retained-byte accounting.
        """
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        _retain(header)
        var record = _record(header, index)
        record[].owners += 1
        if not record[].shared:
            record[].shared = True
            header[].retained += record[].bytes
            header[].retained_cells += record[].span
        _ = gate
        return Self(unsafe_header=header, unsafe_index=index)

    def share(deinit self) -> SharedErasedLease:
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        if not _record(header, index)[].shared:
            _record(header, index)[].shared = True
            header[].retained += _record(header, index)[].bytes
            header[].retained_cells += _record(header, index)[].span
        _ = self._unsafe_header
        _ = self._unsafe_index
        _ = gate
        return SharedErasedLease(unsafe_header=header, unsafe_index=index)

    def _begin_transform_raw(
        mut self, size: Int, alignment: Int
    ) raises MemoryError:
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        var record = _record(header, index)
        if header[].persistent:
            raise MemoryError(MemoryError.InvalidLayout)
        if (
            record[].owners != 1
            or record[].shared
            or not record[].initialized
            or record[].span != 1
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        if alignment > header[].alignment:
            raise MemoryError(
                MemoryError.UnsupportedAlignment,
                alignment,
                header[].alignment,
            )
        if size > header[].slot_bytes:
            raise MemoryError(
                MemoryError.ValueTooLarge, size, header[].slot_bytes
            )
        var payload = _checked_add(header[].payload - record[].bytes, size)
        record[].initialized = False
        record[].bytes = size
        header[].payload = payload
        header[].peak = max(header[].peak, payload)
        _ = gate

    def _finish_transform_raw(mut self, drop: _Drop):
        var header = self._unsafe_header
        var index = self._unsafe_index
        var publish = _Gate(header)
        var record = _record(header, index)
        record[].drop = drop
        record[].initialized = True
        _ = publish

    @inline(.always)
    def _unsafe_transform[
        T: Movable & Deinitable,
        U: Movable & Deinitable,
        Transform: def(var T) -> U,
    ](mut self, transform: Transform) raises MemoryError:
        """Replace one uniquely owned initialized value without readmission.

        Unsafe: the caller pairs T with the current constructor and ensures no
        references to T remain. The nonraising callback runs outside the gate.
        Layout refusal leaves the original value and witness untouched; region
        closure prevents new admission but does not invalidate this live owner.
        """
        self._begin_transform_raw(size_of[U](), align_of[U]())
        var value = (
            self._unsafe_data().unsafe_bitcast[T]().unsafe_take_pointee()
        )
        var converted = transform(value^)
        self._unsafe_data().unsafe_bitcast[U]().unsafe_write(converted^)
        self._finish_transform_raw(_destroy[U])
        # Keep this owner live until the untracked publication guard releases.
        _ = self._unsafe_header

    @inline(.always)
    def unsafe_take[T: Movable & Deinitable](deinit self) -> T:
        """Internal: T must equal the initialization type; consumes the value.
        """
        _record(self._unsafe_header, self._unsafe_index)[].initialized = False
        var value = Pointer[T, MutUntrackedOrigin](
            unsafe_from_address=Int(self._unsafe_data())
        ).unsafe_take_pointee()
        _return(self._unsafe_header, self._unsafe_index)
        _ = self._unsafe_header
        _ = self._unsafe_index
        return value^


def _prepare_pool_header[
    T: Movable & Deinitable
](header: _HeaderPointer) raises MemoryError:
    # A helper boundary releases its gate before constructor-owned fields can
    # unwind. No owning field is initialized while validation can raise.
    var gate = _Gate(header)
    # No aliases or admitted cells can coexist with preparing persistent T.
    if header[].owners != 1 or header[].active != 0 or header[].persistent:
        raise MemoryError(MemoryError.Busy)
    if header[].sealed or header[].closed:
        raise MemoryError(MemoryError.Sealed)
    if size_of[T]() > header[].slot_bytes:
        raise MemoryError(
            MemoryError.ValueTooLarge,
            size_of[T](),
            header[].slot_bytes,
        )
    if align_of[T]() > header[].alignment:
        raise MemoryError(
            MemoryError.UnsupportedAlignment,
            align_of[T](),
            header[].alignment,
        )
    header[].persistent = True
    header[].pool_owners = 1
    _ = gate


struct SlotPool[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Typed preinitialized cells. Values persist across checkout and return.

    Factory calls occur only during preparation, never during checkout. A failed
    factory rolls back already constructed cells in reverse initialization order.
    """

    var _unsafe_memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Recursively validate the retained payload before stored erasure."""
        require_owned_capture[Self.T]()

    def __init__[
        F: def(Int) raises MemoryError -> Self.T
    ](
        out self, count: Int, factory: F, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError:
        self._unsafe_memory = PreparedMemory(
            count, size_of[Self.T](), alignment
        )
        self._unsafe_memory._unsafe_header[].persistent = True
        self._unsafe_memory._unsafe_header[].pool_owners = 1
        for index in range(count):
            var value = factory(index)
            Pointer[Self.T, MutUntrackedOrigin](
                unsafe_from_address=Int(
                    _data(self._unsafe_memory._unsafe_header, index)
                )
            ).unsafe_write(value^)
            var record = _record(self._unsafe_memory._unsafe_header, index)
            record[].drop = _destroy[Self.T]
            record[].initialized = True

    def __init__[
        F: def(Int) raises MemoryError -> Self.T
    ](
        out self, *, var unsafe_memory: PreparedMemory, factory: F
    ) raises MemoryError:
        """Unsafe: transfer an exclusive idle preparing region with matching layout.
        """
        var header = unsafe_memory._unsafe_header
        _prepare_pool_header[Self.T](header)
        self._unsafe_memory = unsafe_memory^
        for index in range(header[].capacity):
            var value = factory(index)
            Pointer[Self.T, MutUntrackedOrigin](
                unsafe_from_address=Int(_data(header, index))
            ).unsafe_write(value^)
            var record = _record(header, index)
            record[].drop = _destroy[Self.T]
            record[].initialized = True

    def __init__(out self, *, var unsafe_shared_memory: PreparedMemory):
        """Unsafe: transfer a checked pool-root retain with exact initialized T.
        """
        self._unsafe_memory = unsafe_shared_memory^

    def try_clone(self) raises MemoryError -> Self:
        var header = self._unsafe_memory._unsafe_header
        var gate = _Gate(header)
        _retain(header)
        header[].pool_owners += 1
        _ = gate
        return Self(unsafe_shared_memory=PreparedMemory(unsafe_header=header))

    def __deinit__(deinit self):
        var header = self._unsafe_memory._unsafe_header
        var gate = _Gate(header)
        header[].pool_owners -= 1
        var last_pool = header[].pool_owners == 0
        _ = gate^
        if last_pool:
            self._unsafe_memory.close()

    def try_checkout(self) raises MemoryError -> PoolLease[Self.T]:
        var reservation = self._unsafe_memory.reserve[Self.T]()
        return PoolLease[Self.T](reservation^._unsafe_assume_initialized())

    def try_checkout_nonblocking(self) raises MemoryError -> PoolLease[Self.T]:
        """Attempt admission once. Busy never waits or changes pool contents.

        A successfully acquired gate uses the ordinary checked reservation
        path, preserving Closed, NoSlot, OwnerLimit and reclamation semantics.
        """
        var reservation = self._unsafe_memory._try_reserve_nonblocking[Self.T]()
        return PoolLease[Self.T](reservation^._unsafe_assume_initialized())

    def _unsafe_checkout_index(
        self, index: Int
    ) raises MemoryError -> PoolLease[Self.T]:
        """Internal: select one initialized pool entry under its physical gate.
        """
        var header = self._unsafe_memory._unsafe_header
        var gate = _Gate(header)
        header[].attempts += Int(header[].attempts < _MAX)
        var refusal = 0
        if header[].closed:
            refusal = MemoryError.Closed
        elif (
            header[].sealed and not header[].bounded and not header[].persistent
        ):
            refusal = MemoryError.Sealed
        elif index < 0 or index >= header[].capacity:
            refusal = MemoryError.InvalidRange
        if refusal != 0:
            header[].refusals += Int(header[].refusals < _MAX)
            _count_reason(header, refusal)
            raise MemoryError(refusal)
        var record = _record(header, index)
        if record[].owners != 0 or record[].generation == _MAX:
            header[].refusals += Int(header[].refusals < _MAX)
            _count_reason(header, MemoryError.NoSlot)
            raise MemoryError(MemoryError.NoSlot)
        var previous = -1
        var current = header[].free_head
        while current != -1 and current != index:
            previous = current
            current = _record(header, current)[].next
        if current == -1:
            raise MemoryError(MemoryError.NoSlot)
        _retain(header)
        if previous == -1:
            header[].free_head = record[].next
        else:
            _record(header, previous)[].next = record[].next
        record[].owners = 1
        record[].generation += 1
        record[].bytes = size_of[Self.T]()
        record[].span = 1
        record[].shared = False
        header[].active += 1
        header[].active_cells += 1
        header[].payload += record[].bytes
        header[].peak = max(header[].peak, header[].payload)
        header[].peak_cells = max(header[].peak_cells, header[].active_cells)
        _ = gate
        return PoolLease[Self.T](
            SlotLease[Self.T](unsafe_header=header, unsafe_index=index)
        )

    def prepare_return_listeners(
        self, var bank: ReturnListenerPool
    ) raises MemoryError:
        self._unsafe_memory.prepare_return_listeners(bank^)

    def subscribe_returns(self) raises MemoryError -> ReturnSubscription:
        return self._unsafe_memory.subscribe_returns()

    def reusable_capacity(self) -> Int:
        return self._unsafe_memory.reusable_capacity()

    def available(self) raises MemoryError -> Int:
        return self._unsafe_memory.available()

    @staticmethod
    def storage_bytes_with_return_listeners(
        count: Int, listeners: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        if listeners < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var base = PreparedMemory.storage_bytes(
            count, size_of[Self.T](), alignment
        )
        if listeners == 0:
            return base
        return _checked_add(
            base, ReturnListenerPool.storage_bytes(listeners, alignment)
        )

    def close(self):
        """Close admission and retire idle T; active values live until return.
        """
        self._unsafe_memory.close()
        _ = self._unsafe_memory

    def seal(self):
        self._unsafe_memory.seal()

    def usage(self) -> MemoryUsage:
        return self._unsafe_memory.usage()


trait HasMemory(Movable):
    """R explicitly selects the memory authority carried by a service view."""

    def memory(ref self) -> ref[self] PreparedMemory:
        ...


struct RegionKey[Tag: AnyType](Copyable, Movable):
    """Compile-time region identity; two different tags cannot be substituted.
    """

    def __init__(out self):
        pass


struct Region[Tag: AnyType](Movable):
    """An independently backed region selected with its exact typed key."""

    var _memory: PreparedMemory

    def __init__(
        out self,
        key: RegionKey[Self.Tag],
        capacity: Int,
        slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
        bounded: Bool = True,
        owner_limit: Int = _MAX,
    ) raises MemoryError:
        self._memory = PreparedMemory(
            capacity, slot_bytes, alignment, bounded, owner_limit
        )

    def __init__(out self, *, var unsafe_memory: PreparedMemory):
        """Unsafe: transfer the already initialized region's unique owner."""
        self._memory = unsafe_memory^

    def prepare_pool[
        T: Movable & Deinitable, F: def(Int) raises MemoryError -> T
    ](deinit self, factory: F) raises MemoryError -> SlotPool[T]:
        """Consume this disjoint preparing region into a typed reusable pool.

        Initialization uses only its already admitted payload cells. This call
        performs no system allocation; failed initialization destroys completed T.
        """
        return SlotPool[T](unsafe_memory=self._memory^, factory=factory)

    def finish(deinit self) -> SealedRegion[Self.Tag]:
        return SealedRegion[Self.Tag](self^)

    def _seal_backing(deinit self) -> PreparedMemory:
        self._memory.seal()
        return self._memory^

    @inline(.always)
    def select(ref self, key: RegionKey[Self.Tag]) -> ref[self] PreparedMemory:
        return self._memory


@fieldwise_init
struct PhysicalPoolLease[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Exclusive borrow of a reusable initialized cell; return preserves T."""

    var _lease: SlotLease[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Recursively validate the retained payload before stored erasure."""
        require_owned_capture[Self.T]()

    @inline(.always)
    def value(ref self) -> ref[self] Self.T:
        return self._lease.value()

    def retire(deinit self):
        """Destroy this value and permanently remove its fixed cell from reuse.
        """
        self._lease^._unsafe_retire_pool_value()

    def share(deinit self) -> SharedSlot[Self.T]:
        return self._lease^.share()

    def _unsafe_transfer_to_plan(deinit self, plan: _HeaderPointer):
        """Keep this exact reusable backing cell until the nested plan retires.

        Unsafe: the plan lies in backing owned by this initialized T, all child
        owners retain that plan, and no other checkout can overwrite it early.
        The persistent value stays initialized for reuse after the plan ends.
        """
        self._lease^._unsafe_erase()._unsafe_transfer_to_plan(plan)

    @inline(.always)
    def address(self) -> Int:
        return self._lease.address()

    @inline(.always)
    def generation(self) -> Int:
        return self._lease.generation()


# Compatibility spelling for the physical initialized-cell lease.
comptime PoolLease = PhysicalPoolLease


struct BorrowedMemory[origin: MutOrigin](Movable):
    """Caller-owned backing whose origin follows every admitted output.

    The backing must be exclusively borrowed. Layout and alignment are checked
    before any byte is touched; initialized control and payload live in it.
    """

    var _backing: Pointer[UInt8, Self.origin]
    var _unsafe_memory: PreparedMemory

    def __init__(
        out self,
        backing: Pointer[UInt8, Self.origin],
        length: Int,
        capacity: Int,
        slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
        bounded: Bool = True,
        owner_limit: Int = _MAX,
    ) raises MemoryError:
        if (
            owner_limit < 1
            or capacity < 0
            or slot_bytes < 0
            or alignment < align_of[_Header]()
            or alignment & (alignment - 1) != 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        if Int(backing) & (alignment - 1) != 0:
            raise MemoryError(MemoryError.UnsupportedAlignment, alignment)
        var stride = _aligned(slot_bytes, alignment)
        if stride == 0:
            stride = alignment
        var metadata = _checked_add(
            size_of[_Header](), _checked_mul(capacity, size_of[_Record]())
        )
        var start = _aligned(metadata, alignment)
        var total = _checked_add(start, _checked_mul(capacity, stride))
        if length < total:
            raise MemoryError(MemoryError.ValueTooLarge, total, length)
        var header = _HeaderPointer(unsafe_from_address=Int(backing))
        header.unsafe_write(
            _Header(
                BlockingSpinLock(),
                1,
                capacity,
                slot_bytes,
                stride,
                start,
                alignment,
                total,
                0,
                0,
                0,
                0,
                0,
                0,
                False,
                False,
                bounded,
                False,
                False,
                _power_of_two_shift(stride),
                0,
                0 if capacity else -1,
                0,
                0,
                0,
                owner_limit,
                0,
                -1,
                start,
                Array[Int, MemoryError.ReasonCount](fill=0),
                0,
                0,
                None,
            )
        )
        for index in range(capacity):
            _record(header, index).unsafe_write(
                _Record(
                    index + 1 if index + 1 < capacity else -1,
                    1,
                    0,
                    0,
                    0,
                    False,
                    False,
                    _noop,
                )
            )
        self._unsafe_memory = PreparedMemory(unsafe_header=header)
        self._backing = backing

    def _unsafe_into_memory(deinit self) -> PreparedMemory:
        """Unsafe: caller replaces the backing-origin proof with retained ownership.
        """
        return self._unsafe_memory^

    @inline(.always)
    def reserve[
        T: Movable & Deinitable
    ](self) raises MemoryError -> BorrowedReservation[T, Self.origin]:
        return BorrowedReservation[T, Self.origin](
            self._unsafe_memory.reserve[T](), self._backing
        )

    def close(self):
        self._unsafe_memory.close()

    def seal(self):
        self._unsafe_memory.seal()

    def usage(self) -> MemoryUsage:
        return self._unsafe_memory.usage()


@fieldwise_init
struct BorrowedReservation[T: Movable & Deinitable, origin: MutOrigin](Movable):
    var _unsafe_reservation: Reservation[Self.T]
    var _backing: Pointer[UInt8, Self.origin]

    @inline(.always)
    def initialize(
        deinit self, var value: Self.T
    ) -> BorrowedLease[Self.T, Self.origin]:
        return BorrowedLease[Self.T, Self.origin](
            self._unsafe_reservation^.initialize(value^), self._backing
        )


@fieldwise_init
struct BorrowedLease[T: Movable & Deinitable, origin: MutOrigin](Movable):
    """An exclusive initialized cell that cannot outlive the caller's backing.
    """

    var _unsafe_lease: SlotLease[Self.T]
    var _backing: Pointer[UInt8, Self.origin]

    @inline(.always)
    def value(ref self) -> ref[self] Self.T:
        return self._unsafe_lease.value()

    @inline(.always)
    def share(deinit self) -> BorrowedSharedSlot[Self.T, Self.origin]:
        return BorrowedSharedSlot[Self.T, Self.origin](
            self._unsafe_lease^.share(), self._backing
        )


@fieldwise_init
struct BorrowedSharedSlot[T: Movable & Deinitable, origin: MutOrigin](Movable):
    var _unsafe_shared: SharedSlot[Self.T]
    var _backing: Pointer[UInt8, Self.origin]

    @inline(.always)
    def value(self) -> ref[self] Self.T:
        return self._unsafe_shared.value()

    @inline(.always)
    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_shared.try_clone(), self._backing)


struct UninitializedSlot(Movable, UnsafeAuditedCapture):
    """Exclusive accepted empty storage with checked later type selection."""

    var _unsafe_header: _HeaderPointer
    var _unsafe_index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Owns allocation metadata; no application payload exists yet.

    def __init__(out self, *, unsafe_header: _HeaderPointer, unsafe_index: Int):
        """Unsafe: transfer the unique owner of a live uninitialized record."""
        self._unsafe_header = unsafe_header
        self._unsafe_index = unsafe_index

    def __deinit__(deinit self):
        _return(self._unsafe_header, self._unsafe_index)

    def _fits_raw(self, size: Int, alignment: Int) -> Bool:
        var header = self._unsafe_header
        var index = self._unsafe_index
        var gate = _Gate(header)
        var record = _record(header, index)
        var result = (
            record[].owners == 1
            and not record[].initialized
            and not record[].shared
            and record[].span > 0
            and record[].bytes >= size
            and (Int(_data(header, index)) & (alignment - 1)) == 0
        )
        _ = gate^
        _ = self._unsafe_header
        return result

    @inline(.always)
    def fits[T: Movable & Deinitable](self) -> Bool:
        return self._fits_raw(size_of[T](), align_of[T]())

    @inline(.always)
    def into_reservation[
        T: Movable & Deinitable
    ](deinit self) raises MemoryError -> Reservation[T]:
        """Retype only empty accepted storage; closure does not revoke admission.
        """
        if not self._fits_raw(size_of[T](), align_of[T]()):
            raise MemoryError(MemoryError.InvalidLayout)
        var header = self._unsafe_header
        var index = self._unsafe_index
        _ = self._unsafe_header
        _ = self._unsafe_index
        return Reservation[T](unsafe_header=header, unsafe_index=index)


struct BufferLease(Movable, Sized, UnsafeAuditedCapture):
    """Exclusive variable-size byte owner retaining its fixed slab."""

    var _unsafe_lease: ErasedLease

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning header; only checked construction or explicit unsafe input.
        """
        pass

    def __init__(out self, *, var unsafe_bytes: ErasedLease):
        """Unsafe: transfer one untyped byte allocation with no initialized T.
        """
        self._unsafe_lease = unsafe_bytes^

    @inline(.always)
    def __len__(self) -> Int:
        return _record(
            self._unsafe_lease._unsafe_header, self._unsafe_lease._unsafe_index
        )[].bytes

    @inline(.always)
    def get(self, index: Int) raises MemoryError -> UInt8:
        if index < 0 or index >= len(self):
            raise MemoryError(MemoryError.InvalidRange, index, len(self))
        return self._unsafe_lease._unsafe_data()[unsafe_offset=index]

    @inline(.always)
    def set(mut self, index: Int, value: UInt8) raises MemoryError:
        if index < 0 or index >= len(self):
            raise MemoryError(MemoryError.InvalidRange, index, len(self))
        self._unsafe_lease._unsafe_data()[unsafe_offset=index] = value

    def fill(mut self, value: UInt8):
        unsafe_memset(self._unsafe_lease._unsafe_data(), value, len(self))

    @inline(.always)
    def address(self) -> Int:
        return Int(self._unsafe_lease._unsafe_data())

    def into_uninitialized(deinit self) raises MemoryError -> UninitializedSlot:
        """Use this already accepted byte allocation for checked typed creation.
        """
        return self._unsafe_lease^.into_uninitialized()

    def _unsafe_transfer_to_plan(deinit self, plan: _HeaderPointer):
        """Keep the backing lease with the plan for as long as it is live."""
        self._unsafe_lease^._unsafe_transfer_to_plan(plan)

    def _unsafe_transfer_to_program_allocator(deinit self) -> _BytePointer:
        """Transfer the live byte owner to its region's raw allocation record.
        """
        return self._unsafe_lease^._unsafe_transfer_bytes_to_program_allocator()


struct SharedErasedLease(Movable, UnsafeAuditedCapture):
    """Shared opaque ownership of exactly one initialized slot generation."""

    var _unsafe_header: _HeaderPointer
    var _unsafe_index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning header; only checked construction or explicit unsafe input.
        """
        pass

    def __init__(out self, *, unsafe_header: _HeaderPointer, unsafe_index: Int):
        """Unsafe: transfer one already shared, counted slot owner."""
        self._unsafe_header = unsafe_header
        self._unsafe_index = unsafe_index

    def __deinit__(deinit self):
        _return(self._unsafe_header, self._unsafe_index)

    @inline(.always)
    def _unsafe_data(self) -> _BytePointer:
        """Unsafe: caller matches exact T and synchronizes mutation."""
        return _data(self._unsafe_header, self._unsafe_index)

    def try_clone(self) raises MemoryError -> Self:
        var gate = _Gate(self._unsafe_header)
        _retain(self._unsafe_header)
        _record(self._unsafe_header, self._unsafe_index)[].owners += 1
        _ = gate
        return Self(
            unsafe_header=self._unsafe_header, unsafe_index=self._unsafe_index
        )


struct SealedRegion[Tag: AnyType](Movable):
    """Execution authority with preparation consumed; backing policy remains checked.
    """

    var _memory: PreparedMemory

    def __init__(out self, var region: Region[Self.Tag]):
        self._memory = region^._seal_backing()

    @inline(.always)
    def select(ref self, key: RegionKey[Self.Tag]) -> ref[self] PreparedMemory:
        return self._memory


struct Partition[Tag: AnyType](Copyable, Movable):
    """A typed region layout whose complete physical charge is derived."""

    var capacity: Int
    var slot_bytes: Int
    var alignment: Int
    var bounded: Bool
    var owner_limit: Int

    def __init__(
        out self,
        capacity: Int,
        slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
        bounded: Bool = True,
        owner_limit: Int = _MAX,
    ):
        self.capacity = capacity
        self.slot_bytes = slot_bytes
        self.alignment = alignment
        self.bounded = bounded
        self.owner_limit = owner_limit

    def storage_bytes(self) raises MemoryError -> Int:
        return PreparedMemory.storage_bytes(
            self.capacity, self.slot_bytes, self.alignment
        )


@fieldwise_init
struct MemoryReport(Copyable, Movable):
    """Complete allocator-visible single-root budget breakdown."""

    var committed: Int
    var root_control: Int
    var partition_storage: Int
    var padding: Int
    var unassigned: Int
    var native_blocks: Int


def _plan_report(root: _HeaderPointer) -> MemoryReport:
    var gate = _Gate(root)
    var partitions = 0
    var child_address = root[].first_child
    while child_address != 0:
        var child = _HeaderPointer(unsafe_from_address=child_address)
        partitions += child[].committed
        child_address = child[].next_child
    var control = size_of[_Header]()
    var result = MemoryReport(
        root[].committed,
        control,
        partitions,
        root[].cursor - control - partitions,
        root[].committed - root[].cursor,
        Int(root[].owned),
    )
    _ = gate
    return result^


struct MemoryPlan(Movable):
    """Preparation authority for disjoint typed regions in one fixed byte budget.

    The budget includes root control, each region's control/records, padding and
    all payload cells. Creating a partition never obtains another native block.
    """

    var _root: PreparedMemory

    def __init__(
        out self,
        total_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
        owner_limit: Int = _MAX,
    ) raises MemoryError:
        if owner_limit < 1:
            raise MemoryError(MemoryError.InvalidLayout)
        var minimum = PreparedMemory.storage_bytes(0, 0, alignment)
        if total_bytes < minimum:
            raise MemoryError(MemoryError.ValueTooLarge, minimum, total_bytes)
        var backing = _allocate_backing(total_bytes, alignment)
        try:
            var borrowed = BorrowedMemory[MutUntrackedOrigin](
                backing, total_bytes, 0, 0, alignment, owner_limit=owner_limit
            )
            self._root = borrowed^._unsafe_into_memory()
        except error:
            _free_backing(backing)
            raise error^
        self._root._unsafe_header[].owned = True
        self._root._unsafe_header[].committed = total_bytes

    def __init__(
        out self,
        *,
        unsafe_static_backing: Pointer[UInt8, _StaticBackingOrigin],
        total_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
        owner_limit: Int = _MAX,
    ) raises MemoryError:
        """Prepare a plan without allocating a native backing block.

        The caller grants exclusive use of the aligned static storage until
        all regions and admitted owners retire. Effect never frees the block.
        """
        var borrowed = BorrowedMemory[_StaticBackingOrigin](
            unsafe_static_backing,
            total_bytes,
            0,
            0,
            alignment,
            owner_limit=owner_limit,
        )
        self._root = borrowed^._unsafe_into_memory()
        self._root._unsafe_header[].committed = total_bytes

    def __init__(
        out self,
        total_bytes: Int,
        *,
        backing: PreparedMemory,
        alignment: Int = CACHE_LINE_ALIGNMENT,
        owner_limit: Int = _MAX,
    ) raises MemoryError:
        """Charge a plan to an existing region and retain its backing lease."""
        if owner_limit < 1:
            raise MemoryError(MemoryError.InvalidLayout)
        var minimum = PreparedMemory.storage_bytes(0, 0, alignment)
        if total_bytes < minimum:
            raise MemoryError(MemoryError.ValueTooLarge, minimum, total_bytes)
        var lease = backing.allocate_bytes(total_bytes, alignment)
        var borrowed = BorrowedMemory[MutUntrackedOrigin](
            lease._unsafe_lease._unsafe_data(),
            total_bytes,
            0,
            0,
            alignment,
            owner_limit=owner_limit,
        )
        self._root = borrowed^._unsafe_into_memory()
        var root = self._root._unsafe_header
        root[].committed = total_bytes
        lease^._unsafe_transfer_to_plan(root)

    def partition[
        Tag: AnyType
    ](self, shape: Partition[Tag]) raises MemoryError -> Region[Tag]:
        var root = self._root._unsafe_header
        var gate = _Gate(root)
        root[].attempts += Int(root[].attempts < _MAX)
        if root[].sealed or root[].closed:
            _count_reason(root, MemoryError.Sealed)
            root[].refusals += Int(root[].refusals < _MAX)
            _ = gate
            raise MemoryError(MemoryError.Sealed)
        if shape.alignment > root[].alignment:
            _count_reason(root, MemoryError.UnsupportedAlignment)
            root[].refusals += Int(root[].refusals < _MAX)
            _ = gate
            raise MemoryError(
                MemoryError.UnsupportedAlignment,
                shape.alignment,
                root[].alignment,
            )
        var charge: Int
        var start: Int
        var end: Int
        try:
            if shape.owner_limit < 1:
                raise MemoryError(MemoryError.InvalidLayout)
            charge = shape.storage_bytes()
            start = _aligned(root[].cursor, shape.alignment)
            end = _checked_add(start, charge)
        except error:
            root[].refusals += Int(root[].refusals < _MAX)
            _count_reason(root, error.code)
            _ = gate
            raise error^
        if end > root[].committed:
            _count_reason(root, MemoryError.ValueTooLarge)
            root[].refusals += Int(root[].refusals < _MAX)
            _ = gate
            raise MemoryError(MemoryError.ValueTooLarge, end, root[].committed)
        # Retention is checked before modifying root cursor or child bytes.
        _retain(root)
        var pointer = _BytePointer(unsafe_from_address=Int(root) + start)
        var borrowed: BorrowedMemory[MutUntrackedOrigin]
        try:
            borrowed = BorrowedMemory[MutUntrackedOrigin](
                pointer,
                charge,
                shape.capacity,
                shape.slot_bytes,
                shape.alignment,
                shape.bounded,
                shape.owner_limit,
            )
        except error:
            root[].owners -= 1
            root[].refusals += Int(root[].refusals < _MAX)
            _count_reason(root, error.code)
            _ = gate
            raise error^
        var memory = borrowed^._unsafe_into_memory()
        memory._unsafe_header[].parent = Int(root)
        memory._unsafe_header[].next_child = root[].first_child
        root[].first_child = Int(memory._unsafe_header)
        root[].cursor = end
        _ = gate
        return Region[Tag](unsafe_memory=memory^)

    def seal(deinit self) -> SealedPlan:
        return SealedPlan(self^)

    def _seal_backing(deinit self) -> PreparedMemory:
        self._root.seal()
        return self._root^

    def report(self) -> MemoryReport:
        return _plan_report(self._root._unsafe_header)

    def committed(self) -> Int:
        return self._root.usage().committed

    def assigned(self) -> Int:
        var gate = _Gate(self._root._unsafe_header)
        var result = self._root._unsafe_header[].cursor
        _ = gate
        return result


struct SealedPlan(Movable):
    """Owned execution backing; partition creation authority has been consumed.
    """

    var _root: PreparedMemory

    def __init__(out self, var plan: MemoryPlan):
        self._root = plan^._seal_backing()

    def close(self):
        """Close all partition admission while retaining their live owners."""
        self._root.close()

    def report(self) -> MemoryReport:
        return _plan_report(self._root._unsafe_header)

    def committed(self) -> Int:
        return self._root.usage().committed


struct ReturnWaker(Movable, UnsafeAuditedCapture):
    """Preheld, typed owning readiness; notification never retains or allocates.
    """

    var _unsafe_owner: SharedErasedLease
    var _unsafe_notify: def(_BytePointer) thin -> None

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Safe factory checks the concrete T before paired erasure. The only
        # alternative constructor explicitly transfers that unsafe invariant.
        pass

    def __init__(
        out self,
        *,
        var unsafe_owner: SharedErasedLease,
        unsafe_notify: def(_BytePointer) thin -> None,
    ):
        """Unsafe: the thin callback borrows exactly this owner's immutable T.
        """
        self._unsafe_owner = unsafe_owner^
        self._unsafe_notify = unsafe_notify

    @staticmethod
    def from_shared[
        T: Movable & Deinitable, notify: def(T) thin -> None
    ](var owner: SharedSlot[T]) -> Self:
        require_owned_capture[T]()
        return Self(
            unsafe_owner=owner^.erase(), unsafe_notify=Self._invoke[T, notify]
        )

    @staticmethod
    def _invoke[
        T: Movable & Deinitable, notify: def(T) thin -> None
    ](pointer: _BytePointer):
        notify(pointer.unsafe_bitcast[T]()[])

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_owner=self._unsafe_owner.try_clone(),
            unsafe_notify=self._unsafe_notify,
        )

    def notify(self):
        self._unsafe_notify(self._unsafe_owner._unsafe_data())
        _ = self._unsafe_owner


struct _ReturnListener(Movable, UnsafeAuditedCapture):
    var epoch: UInt64
    var notified: Bool
    var target: Optional[ReturnWaker]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReturnWaker]()

    def __init__(out self):
        self.epoch = 0
        self.notified = False
        self.target = None

    def take_target(mut self) -> Optional[ReturnWaker]:
        var target: Optional[ReturnWaker] = None
        if self.target:
            target = self.target.take()
        return target^

    def published(mut self) -> Optional[ReturnWaker]:
        if self.epoch != UInt64.max:
            self.epoch += 1
        self.notified = True
        return self.take_target()

    def install(
        mut self, var target: ReturnWaker, closed: Bool, since: Optional[UInt64]
    ) -> Tuple[Bool, Optional[ReturnWaker], Optional[ReturnWaker]]:
        var previous = self.take_target()
        var ready = (
            closed or self.notified or (since and since.value() != self.epoch)
        )
        self.notified = False
        if ready:
            # Return the incoming owner to the caller for dispatch after unlock.
            return (True, target^, previous^)
        self.target = target^
        return (False, None, previous^)


struct ReturnListenerPool(Movable, UnsafeAuditedCapture):
    """Fixed preinitialized listener inventory; it has no recursive listener bank.
    """

    var _pool: SlotPool[_ReturnListener]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SlotPool[_ReturnListener]]()

    def __init__(out self, *, var unsafe_pool: SlotPool[_ReturnListener]):
        self._pool = unsafe_pool^

    @staticmethod
    def prepare[
        Tag: AnyType
    ](var region: Region[Tag]) raises MemoryError -> Self:
        def initialize(index: Int) raises MemoryError -> _ReturnListener:
            return _ReturnListener()

        return Self(
            unsafe_pool=region^.prepare_pool[_ReturnListener](initialize)
        )

    @staticmethod
    def layout() -> MemoryLayout:
        return MemoryLayout.of[_ReturnListener]()

    @staticmethod
    def storage_bytes(
        count: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        return PreparedMemory.storage_bytes(
            count, size_of[_ReturnListener](), alignment
        )

    @inline(.always)
    def capacity(self) -> Int:
        return self._pool._unsafe_memory._unsafe_header[].capacity


struct ReturnSubscription(Movable, UnsafeAuditedCapture):
    """Unique admitted listener. Its watched owner outlives listener retirement.
    """

    var _owner: PreparedMemory
    var _listener: PoolLease[_ReturnListener]

    def __init__(
        out self,
        *,
        var unsafe_owner: PreparedMemory,
        var unsafe_listener: PoolLease[_ReturnListener],
    ):
        """Unsafe: the listener belongs to this watched owner's installed bank.
        """
        self._owner = unsafe_owner^
        self._listener = unsafe_listener^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[PoolLease[_ReturnListener]]()

    def __deinit__(deinit self):
        var detached = self.take_waker()
        _ = detached^
        _ = self._listener^
        _ = self._owner^

    def reset(self) -> UInt64:
        var bank = self._listener._lease._unsafe_header
        var target: Optional[ReturnWaker]
        var epoch: UInt64
        var gate = _Gate(bank)
        ref listener = _data(
            bank, self._listener._lease._unsafe_index
        ).unsafe_bitcast[_ReturnListener]()[]
        target = listener.take_target()
        listener.notified = False
        epoch = listener.epoch
        _ = gate^
        _ = self._listener
        _ = self._owner
        _ = target^
        return epoch

    def take_waker(self) -> Optional[ReturnWaker]:
        var bank = self._listener._lease._unsafe_header
        var gate = _Gate(bank)
        ref listener = _data(
            bank, self._listener._lease._unsafe_index
        ).unsafe_bitcast[_ReturnListener]()[]
        var target = listener.take_target()
        _ = gate^
        _ = self._listener
        _ = self._owner
        return target^

    def register(self, var target: ReturnWaker, since: Optional[UInt64] = None):
        # Lock order is watched header, then listener bank. Destruction of an
        # exchanged target and callback dispatch both happen after both unlock.
        var watched = self._owner._unsafe_header
        var bank = self._listener._lease._unsafe_header
        var outer = _Gate(watched)
        var inner = _Gate(bank)
        ref listener = _data(
            bank, self._listener._lease._unsafe_index
        ).unsafe_bitcast[_ReturnListener]()[]
        var result = listener.install(target^, watched[].closed, since)
        _ = inner^
        _ = outer^
        _ = self._listener
        _ = self._owner
        if result[0] and result[1]:
            result[1].value().notify()


def _install_return_bank(mut header: _Header, var bank: ReturnListenerPool):
    header.return_listeners = bank^


def _take_return_bank(mut header: _Header) -> Optional[ReturnListenerPool]:
    var bank: Optional[ReturnListenerPool] = None
    if header.return_listeners:
        bank = header.return_listeners.take()
    return bank^


def _notify_returns_with_count(header: _HeaderPointer, count: Int):
    for index in range(count):
        var target: Optional[ReturnWaker] = None
        var watched = _Gate(header)
        if header[].return_listeners:
            var bank = (
                header[]
                .return_listeners.value()
                ._pool._unsafe_memory._unsafe_header
            )
            var listener_gate = _Gate(bank)
            if _record(bank, index)[].owners > 0:
                ref listener = _data(bank, index).unsafe_bitcast[
                    _ReturnListener
                ]()[]
                target = listener.published()
            _ = listener_gate^
        _ = watched^
        if target:
            target.value().notify()


def _notify_returns(header: _HeaderPointer):
    # The returning lease or close caller retains the watched header. A root
    # plan's close also scans fixed child-header metadata in its retained arena.
    var count = 0
    var gate = _Gate(header)
    if header[].return_listeners:
        count = header[].return_listeners.value().capacity()
    _ = gate^
    if count > 0:
        _notify_returns_with_count(header, count)
