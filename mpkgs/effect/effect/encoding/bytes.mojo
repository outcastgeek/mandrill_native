"""Startup-backed encoding byte cells; escaped outputs occupy actual storage."""
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    BufferLease,
    PreparedMemory,
    Region,
    RegionKey,
    SlotPool,
    PoolLease,
    SharedSlot,
    MemoryError,
    _checked_add,
)
from std.memory import unsafe_memcpy
from std.sys import size_of
from .output import JsonOutput


@fieldwise_init
struct PreparedByteCapacity(ImplicitlyCopyable):
    var buffers: Int
    var bytes_per_buffer: Int

    def storage_bytes(self) raises MemoryError -> Int:
        return PreparedBytePool.storage_bytes(
            self.buffers, self.bytes_per_buffer
        )


struct ByteBuffer(Movable, Sized):
    """An initialized byte prefix within one owning prepared allocation."""

    var _storage: BufferLease
    var _used: Int

    def __init__(out self, var storage: BufferLease):
        self._storage = storage^
        self._used = 0

    def __len__(self) -> Int:
        return min(max(self._used, 0), len(self._storage))

    def capacity(self) -> Int:
        return len(self._storage)

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        # SAFETY: the origin borrows this owning buffer; len is clamped to its
        # actual allocation even if application code changed a metadata field.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=self._storage.address()
            ),
            length=len(self),
        )

    def clear(mut self):
        self._used = 0

    def truncate(mut self, length: Int) raises MemoryError:
        if length < 0 or length > len(self):
            raise MemoryError(MemoryError.InvalidRange, length, len(self))
        self._used = length

    def extend(mut self, input: Span[mut=False, UInt8, _]) raises MemoryError:
        var start = len(self)
        var count = len(input)
        var length = _checked_add(start, count)
        if length > self.capacity():
            raise MemoryError(
                MemoryError.ValueTooLarge, length, self.capacity()
            )
        if count > 0:
            var dest = Pointer[UInt8, MutUnsafeUntrackedOrigin](
                unsafe_from_address=self._storage.address()
            ).unsafe_offset(start)
            unsafe_memcpy(dest=dest, src=input.unsafe_ptr(), count=count)
            _ = self._storage.address()
        self._used = length

    def append(mut self, byte: UInt8) raises MemoryError:
        var start = len(self)
        if start == self.capacity():
            raise MemoryError(
                MemoryError.ValueTooLarge, start + 1, self.capacity()
            )
        var dest = Pointer[UInt8, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._storage.address()
        )
        dest[unsafe_offset=start] = byte
        _ = self._storage.address()
        self._used = start + 1

    def get(self, index: Int) raises MemoryError -> UInt8:
        if index < 0 or index >= len(self):
            raise MemoryError(MemoryError.InvalidRange, index, len(self))
        var src = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=self._storage.address()
        )
        var byte = src[unsafe_offset=index]
        _ = self._storage.address()
        return byte

    def set(mut self, index: Int, byte: UInt8) raises MemoryError:
        if index < 0 or index >= len(self):
            raise MemoryError(MemoryError.InvalidRange, index, len(self))
        var dest = Pointer[UInt8, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._storage.address()
        )
        dest[unsafe_offset=index] = byte
        _ = self._storage.address()

    def replace_range(
        mut self, start: Int, end: Int, input: Span[mut=False, UInt8, _]
    ) raises MemoryError:
        """Replace a range after all checks; mutable exclusivity excludes input aliasing.
        """
        var used = len(self)
        if start < 0 or end < start or end > used:
            raise MemoryError(MemoryError.InvalidRange, end, used)
        var retained = used - (end - start)
        var input_len = len(input)
        var new_length = _checked_add(retained, input_len)
        if new_length > self.capacity():
            raise MemoryError(
                MemoryError.ValueTooLarge, new_length, self.capacity()
            )
        var delta = new_length - used
        var tail_len = used - end
        # All indices are now inside actual backing; moving right goes
        # backwards and moving left goes forwards, preserving overlapping tail.
        var base = Pointer[UInt8, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._storage.address()
        )
        if tail_len > 0 and delta != 0:
            if delta >= tail_len or delta <= -tail_len:
                unsafe_memcpy(
                    dest=base.unsafe_offset(end + delta),
                    src=base.unsafe_offset(end),
                    count=tail_len,
                )
            elif delta > 0:
                for index in range(used - 1, end - 1, -1):
                    base[unsafe_offset=index + delta] = base[
                        unsafe_offset=index
                    ]
            else:
                for index in range(end, used):
                    base[unsafe_offset=index + delta] = base[
                        unsafe_offset=index
                    ]
        if input_len > 0:
            unsafe_memcpy(
                dest=base.unsafe_offset(start),
                src=input.unsafe_ptr(),
                count=input_len,
            )
        _ = self._storage.address()
        self._used = new_length


struct _Inventory(Movable):
    var buffers: SlotPool[ByteBuffer]

    def __init__(out self, var buffers: SlotPool[ByteBuffer]):
        self.buffers = buffers^

    def __deinit__(deinit self):
        self.buffers.close()


struct PreparedBytePool(Movable):
    """Preinitialize physical payload cells in caller-selected regions."""

    var _inventory: SharedSlot[_Inventory]

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        capacity: PreparedByteCapacity,
    ) raises MemoryError -> Self:
        _ = capacity.storage_bytes()
        var actual = slots.select(RegionKey[Tag]()).usage().capacity
        if actual != capacity.buffers:
            raise MemoryError(
                MemoryError.InvalidLayout, capacity.buffers, actual
            )
        return Self(slots^, backing, controls, capacity.bytes_per_buffer)

    @staticmethod
    def storage_bytes(
        count: Int, bytes_per_buffer: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        """Demand for matching standalone cell, backing and control regions.

        Includes each region's real header/records and alignment. A containing
        MemoryPlan's own bookkeeping and a different backing geometry are
        separate; the constructor accepts those explicit caller-owned regions.
        """
        if count < 0 or bytes_per_buffer < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        return _checked_add(
            _checked_add(
                PreparedMemory.storage_bytes(
                    count, size_of[ByteBuffer](), alignment
                ),
                PreparedMemory.storage_bytes(
                    count, bytes_per_buffer, alignment
                ),
            ),
            PreparedMemory.storage_bytes(1, size_of[_Inventory](), alignment),
        )

    def __init__[
        Tag: AnyType
    ](
        out self,
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        bytes_per_buffer: Int,
    ) raises MemoryError:
        if bytes_per_buffer < 0:
            raise MemoryError(MemoryError.InvalidLayout)

        def initialize(
            index: Int,
        ) raises MemoryError {backing, bytes_per_buffer} -> ByteBuffer:
            return ByteBuffer(backing.allocate_bytes(bytes_per_buffer))

        var pool = slots^.prepare_pool[ByteBuffer](initialize)
        self._inventory = (
            controls.reserve[_Inventory]().initialize(_Inventory(pool^)).share()
        )

    def __init__(out self, *, var _inventory: SharedSlot[_Inventory]):
        self._inventory = _inventory^

    def try_clone(self) raises MemoryError -> Self:
        return Self(_inventory=self._inventory.try_clone())

    def checkout(self) raises MemoryError -> PreparedBytes:
        var slot = self._inventory.value().buffers.try_checkout()
        slot.value().clear()
        return PreparedBytes(slot^)

    def close(self):
        self._inventory.value().buffers.close()


struct PreparedBytes(JsonOutput, Movable, Sized, Writer):
    """One occupied byte cell; empty() carries no payload-storage charge."""

    var _slot: Optional[PoolLease[ByteBuffer]]
    var _write_failure: Optional[MemoryError]

    def __init__(out self, var slot: PoolLease[ByteBuffer]):
        self._slot = slot^
        self._write_failure = None

    def __init__(out self):
        self._slot = None
        self._write_failure = None

    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        """Stock Writer sink; retain an exact refusal until check_write()."""
        if self._write_failure:
            return
        try:
            self.extend(bytes)
        except error:
            self._write_failure = error^

    def write_string(mut self, text: StringSpan):
        self.write_bytes(text.as_bytes())

    def check_write(self) raises MemoryError:
        if case .some(ref error) = self._write_failure:
            raise error.copy()

    def clear_write_error(mut self):
        self._write_failure = None

    def __deinit__(deinit self):
        if case .some(ref slot) = self._slot:
            slot.value().clear()
        _ = self._slot^

    def __len__(self) -> Int:
        if case .some(ref slot) = self._slot:
            return len(slot.value())
        return 0

    def capacity(self) -> Int:
        if case .some(ref slot) = self._slot:
            return slot.value().capacity()
        return 0

    def as_slice(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self.as_span()

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if case .some(ref slot) = self._slot:
            # SAFETY: this lease retains the pool cell and its byte allocation.
            # Tie the view to the outer owner rather than an Optional projection.
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=slot.value()._storage.address(),
                ),
                length=len(slot.value()),
            )
        return Span[mut=False, UInt8, origin_of(self)]()

    def extend(mut self, input: Span[mut=False, UInt8, _]) raises MemoryError:
        if len(input) == 0:
            return
        guard case .some(ref slot) = self._slot else:
            raise MemoryError(MemoryError.NoSlot)
        slot.value().extend(input)

    def append(mut self, byte: UInt8) raises MemoryError:
        guard case .some(ref slot) = self._slot else:
            raise MemoryError(MemoryError.NoSlot)
        slot.value().append(byte)

    def truncate(mut self, length: Int) raises MemoryError:
        if length == 0 and not self._slot:
            return
        guard case .some(ref slot) = self._slot else:
            raise MemoryError(MemoryError.InvalidRange)
        slot.value().truncate(length)

    def get(self, index: Int) raises MemoryError -> UInt8:
        guard case .some(ref slot) = self._slot else:
            raise MemoryError(MemoryError.InvalidRange, index, 0)
        return slot.value().get(index)

    def set(mut self, index: Int, byte: UInt8) raises MemoryError:
        guard case .some(ref slot) = self._slot else:
            raise MemoryError(MemoryError.InvalidRange, index, 0)
        slot.value().set(index, byte)

    def replace_range(
        mut self, start: Int, end: Int, input: Span[mut=False, UInt8, _]
    ) raises MemoryError:
        guard case .some(ref slot) = self._slot else:
            if start == 0 and end == 0 and len(input) == 0:
                return
            raise MemoryError(MemoryError.InvalidRange)
        slot.value().replace_range(start, end, input)

    def share(
        deinit self, controls: PreparedMemory
    ) raises MemoryError -> SharedPreparedBytes:
        return SharedPreparedBytes(
            unsafe_bytes=controls.reserve[Self]().initialize(self^).share()
        )


struct SharedPreparedBytes(Movable, Sized):
    """Checked immutable owners retain the original occupied payload cell."""

    var _unsafe_bytes: SharedSlot[PreparedBytes]

    def __init__(out self, *, var unsafe_bytes: SharedSlot[PreparedBytes]):
        """Unsafe: no mutable alias may change this frozen byte allocation."""
        self._unsafe_bytes = unsafe_bytes^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_bytes=self._unsafe_bytes.try_clone())

    def __len__(self) -> Int:
        return len(self._unsafe_bytes.value())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if case .some(ref slot) = self._unsafe_bytes.value()._slot:
            # SAFETY: the shared owner retains the immutable occupied cell.
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=slot.value()._storage.address(),
                ),
                length=len(slot.value()),
            )
        return Span[mut=False, UInt8, origin_of(self)]()
