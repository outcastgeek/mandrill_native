"""R-prepared reusable batches with affine values and origin-bound drains."""
from std.sys import size_of, align_of
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.buffer import PreparedValues
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryError,
    MemoryPlan,
    MemoryUsage,
    Partition,
    PreparedMemory,
    Region,
    RegionKey,
    SlotPool,
    PoolLease,
    _checked_add,
    _validate_alignment,
)


struct _ChunkCells[A: Movable & Deinitable]:
    pass


struct _ChunkItems[A: Movable & Deinitable]:
    pass


struct PreparedChunkPool[A: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Finite batch inventory whose inline element buffers are prepared once."""

    var _slots: SlotPool[PreparedValues[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[SlotPool[PreparedValues[Self.A]]]()

    def __init__(
        out self, *, var unsafe_slots: SlotPool[PreparedValues[Self.A]]
    ):
        """Unsafe: each exclusively pooled cell is empty with positive capacity.

        Buffers must be prepared in selected R storage, independently owned,
        and never exposed outside their affine checkout owner.
        """
        require_owned_capture[Self.A]()
        self._slots = unsafe_slots^

    @staticmethod
    def _item_bytes(items: Int) raises MemoryError -> Int:
        if items <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        comptime stride = size_of[Self.A]()
        if items > Int.max // max(1, stride):
            raise MemoryError(MemoryError.ArithmeticOverflow)
        return max(1, items * stride)

    @staticmethod
    def storage_bytes(
        batches: Int, items: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        if batches <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        _validate_alignment(
            alignment,
            max(align_of[PreparedValues[Self.A]](), align_of[Self.A]()),
        )
        var bytes = Self._item_bytes(items)
        var cells = PreparedMemory.storage_bytes(
            batches,
            size_of[PreparedValues[Self.A]](),
            alignment,
        )
        var payloads = PreparedMemory.storage_bytes(batches, bytes, alignment)
        return _checked_add(cells, payloads)

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        batches: Int,
        items: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(batches, items, alignment)
        var cells = plan.partition(
            Partition[_ChunkCells[Self.A]](
                batches,
                size_of[PreparedValues[Self.A]](),
                alignment=alignment,
            )
        )
        var payloads = plan.partition(
            Partition[_ChunkItems[Self.A]](
                batches,
                Self._item_bytes(items),
                alignment=alignment,
            )
        )
        return Self.prepare(
            cells^, payloads.select(RegionKey[_ChunkItems[Self.A]]()), items
        )

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var cells: Region[Tag], payloads: PreparedMemory, items: Int
    ) raises MemoryError -> Self:
        """Prepare pool cells and their buffers in caller-selected disjoint regions.
        """
        require_owned_capture[Self.A]()
        _ = Self._item_bytes(items)
        if cells._memory._unsafe_header[].capacity <= 0:
            raise MemoryError(MemoryError.InvalidLayout)

        def initialize(
            index: Int,
        ) raises MemoryError {payloads, items} -> PreparedValues[Self.A]:
            return PreparedValues[Self.A](payloads, items)

        return Self(
            unsafe_slots=cells^.prepare_pool[PreparedValues[Self.A]](initialize)
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_slots=self._slots.try_clone())

    def try_checkout(self) raises MemoryError -> PreparedChunkValues[Self.A]:
        return PreparedChunkValues[Self.A](
            unsafe_values=self._slots.try_checkout()
        )

    def usage(self) -> MemoryUsage:
        return self._slots.usage()

    def capacity(self) -> Int:
        return self._slots._unsafe_memory._unsafe_header[].capacity


struct PreparedChunkValues[A: Movable & Deinitable](
    Movable, Sized, UnsafeAuditedCapture
):
    """Exclusive initialized batch; destruction clears items before pool return.
    """

    comptime _InteriorOrigin[origin: Origin] = origin._get_owned_interior[
        "element"
    ]
    var _values: PoolLease[PreparedValues[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[PoolLease[PreparedValues[Self.A]]]()

    def __init__(
        out self, *, var unsafe_values: PoolLease[PreparedValues[Self.A]]
    ):
        """Unsafe: transfer a positive-capacity exclusive batch pool checkout.

        This owner clears all initialized items before returning the lease.
        The pool must not expose competing views into the element buffer.
        """
        require_owned_capture[Self.A]()
        self._values = unsafe_values^

    def __deinit__(deinit self):
        while case .some(var value) = self._values.value().pop():
            _ = value^

    def capacity(self) -> Int:
        return self._values.value().capacity()

    def __len__(self) -> Int:
        return len(self._values.value())

    def is_empty(self) -> Bool:
        return len(self) == 0

    def try_push(mut self, var value: Self.A) -> Optional[Self.A]:
        if len(self) == self.capacity():
            return value^
        self._values.value()._unsafe_append_reserved(value^)
        return None

    def pop_front(mut self) -> Optional[Self.A]:
        return self._values.value().pop_front()

    def _unsafe_ptr[
        origin: Origin, //
    ](ref[origin] self) -> Pointer[Self.A, Self._InteriorOrigin[origin]]:
        var raw = self._values.value()._unsafe_ptr()
        return Pointer(
            to=raw._get_ref_with_unsafe_interior_origin["element", origin]()
        )

    def as_span(
        ref self,
    ) -> Span[Self.A, Self._InteriorOrigin[origin_of(self)]]:
        return Span(unsafe_ptr=self._unsafe_ptr(), length=len(self))

    def mutable_span[
        origin: MutOrigin
    ](ref[origin] self) -> Span[mut=True, Self.A, Self._InteriorOrigin[origin]]:
        return Span(unsafe_ptr=self._unsafe_ptr(), length=len(self))

    def take_items(mut self) -> PreparedChunkDrain[Self.A, origin_of(self)]:
        return PreparedChunkDrain[Self.A, origin_of(self)](Pointer(to=self))

    def into_iter(deinit self) -> PreparedChunkIntoIter[Self.A]:
        return PreparedChunkIntoIter[Self.A](self^)


@fieldwise_init
struct PreparedChunkIntoIter[A: Movable & Deinitable](
    Iterator, Movable, Sized, UnsafeAuditedCapture
):
    """Own the batch slot and retire unread values on partial consumption."""

    comptime Element = Self.A
    var values: PreparedChunkValues[Self.A]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedChunkValues[Self.A]]()

    def __len__(self) -> Int:
        return len(self.values)

    def next(mut self) -> Optional[Self.A]:
        return self.values.pop_front()

    def __next__(mut self) raises StopIteration -> Self.A:
        if case .some(var value) = self.next():
            return value^
        raise StopIteration()


@fieldwise_init
struct PreparedChunkDrain[A: Movable & Deinitable, origin: MutOrigin](
    Iterator, Movable, Sized
):
    """Borrow the exact batch; dropping a partial drain retires unread items."""

    comptime Element = Self.A
    var values: Pointer[PreparedChunkValues[Self.A], Self.origin]

    def __deinit__(deinit self):
        while case .some(var value) = self.values[].pop_front():
            _ = value^

    def __len__(self) -> Int:
        return len(self.values[])

    def next(mut self) -> Optional[Self.A]:
        return self.values[].pop_front()

    def __next__(mut self) raises StopIteration -> Self.A:
        if case .some(var value) = self.next():
            return value^
        raise StopIteration()
