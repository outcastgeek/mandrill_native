"""Owned runtime-capacity typed buffers with initialized-prefix retirement."""
from std.sys import size_of, align_of
from .storage import PreparedMemory, BufferLease, MemoryError
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


struct PreparedValues[T: Movable & Deinitable](
    Movable, Sized, UnsafeAuditedCapture
):
    comptime _InteriorOrigin[origin: Origin] = origin._get_owned_interior[
        "element"
    ]

    var _unsafe_buffer: Optional[BufferLease]
    var _unsafe_length: Int
    var _unsafe_capacity: Int
    var _unsafe_head: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    @staticmethod
    @inline(.always)
    def empty() -> Self:
        """Construct zero-capacity ownership without requesting memory."""
        return Self()

    @inline(.always)
    def __init__(out self):
        require_owned_capture[Self.T]()
        self._unsafe_buffer = None
        self._unsafe_length = 0
        self._unsafe_capacity = 0
        self._unsafe_head = 0

    def __init__(
        out self, memory: PreparedMemory, capacity: Int
    ) raises MemoryError:
        require_owned_capture[Self.T]()
        if capacity < 0:
            raise MemoryError(MemoryError.InvalidRange)
        comptime stride = size_of[Self.T]()
        if stride != 0 and capacity > Int.max // max(1, stride):
            raise MemoryError(MemoryError.ArithmeticOverflow)
        self._unsafe_buffer = None
        self._unsafe_length = 0
        self._unsafe_capacity = capacity
        self._unsafe_head = 0
        if capacity:
            self._unsafe_buffer = memory.allocate_bytes(
                max(1, capacity * stride), alignment=align_of[Self.T]()
            )

    def __deinit__(deinit self):
        if self._unsafe_buffer:
            var pointer = Pointer[Self.T, MutUnsafeUntrackedOrigin](
                unsafe_from_address=self._unsafe_buffer.value().address()
            ).unsafe_offset(self._unsafe_head)
            for index in range(self._unsafe_length - 1, -1, -1):
                var value = pointer.unsafe_offset(index).unsafe_take_pointee()
                _ = value^
        _ = self._unsafe_buffer^

    @inline(.always)
    def __len__(self) -> Int:
        return self._unsafe_length

    @inline(.always)
    def capacity(self) -> Int:
        return self._unsafe_capacity

    @inline(.always)
    def _unsafe_ptr[
        origin: Origin, //
    ](ref[origin] self) -> Pointer[Self.T, Self._InteriorOrigin[origin]]:
        # The owner retains this admitted allocation. Match std List/Allocation:
        # use an owned interior origin so mutating the owner invalidates views.
        var raw = Pointer[Self.T, MutUnsafeUntrackedOrigin].unsafe_dangling()
        if self._unsafe_buffer:
            raw = Pointer[Self.T, MutUnsafeUntrackedOrigin](
                unsafe_from_address=self._unsafe_buffer.value().address()
            ).unsafe_offset(self._unsafe_head)
        return Pointer(
            to=raw._get_ref_with_unsafe_interior_origin["element", origin]()
        )

    @inline(.always)
    def as_span(
        ref self,
    ) -> Span[Self.T, Self._InteriorOrigin[origin_of(self)]]:
        return Span(unsafe_ptr=self._unsafe_ptr(), length=self._unsafe_length)

    @inline(.always)
    def mutable_span[
        origin: MutOrigin
    ](ref[origin] self) -> Span[mut=True, Self.T, Self._InteriorOrigin[origin]]:
        """Borrow the initialized prefix using the stock owned-interior origin.
        """
        return Span(unsafe_ptr=self._unsafe_ptr(), length=self._unsafe_length)

    @inline(.always)
    def _unsafe_at(
        ref self, index: Int
    ) -> ref[Self._InteriorOrigin[origin_of(self)]] Self.T:
        # Caller derives index from the initialized prefix.
        return self._unsafe_ptr().unsafe_offset(index)[]

    @inline(.always)
    def get(
        ref self, index: Int
    ) raises MemoryError -> ref[Self._InteriorOrigin[origin_of(self)]] Self.T:
        if index < 0 or index >= self._unsafe_length:
            raise MemoryError(MemoryError.InvalidRange)
        return self._unsafe_at(index)

    def _unsafe_compact(mut self):
        # Shift live elements [head .. head + length) down to [0 .. length).
        var head = self._unsafe_head
        if head == 0:
            return
        if self._unsafe_length > 0:
            var base = Pointer[Self.T, MutUnsafeUntrackedOrigin](
                unsafe_from_address=self._unsafe_buffer.value().address()
            )
            for index in range(self._unsafe_length):
                var value = base.unsafe_offset(
                    head + index
                ).unsafe_take_pointee()
                base.unsafe_offset(index).unsafe_write(value^)
        self._unsafe_head = 0

    @inline(.always)
    def append(mut self, var value: Self.T) raises MemoryError:
        if self._unsafe_length == self._unsafe_capacity:
            raise MemoryError(MemoryError.NoSlot)
        self._unsafe_append_reserved(value^)

    def _unsafe_append_reserved(mut self, var value: Self.T):
        # Caller proves an unused initialized-prefix position is admitted.
        if self._unsafe_length == 0:
            self._unsafe_head = 0
        elif self._unsafe_head + self._unsafe_length == self._unsafe_capacity:
            self._unsafe_compact()
        var pointer = Pointer[Self.T, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._unsafe_buffer.value().address()
        )
        pointer.unsafe_offset(
            self._unsafe_head + self._unsafe_length
        ).unsafe_write(value^)
        self._unsafe_length += 1

    def reserve_capacity(
        mut self, memory: PreparedMemory, new_capacity: Int
    ) raises MemoryError:
        """Grow using R-selected replacement storage; refusal preserves self.

        Replacement admission and all layout checks precede the first move.
        Moving an initialized prefix cannot raise. The previous byte owner
        retires once after custody has transferred to the replacement.
        """
        if new_capacity < 0:
            raise MemoryError(MemoryError.InvalidRange)
        if new_capacity <= self._unsafe_capacity:
            return
        var replacement = Self(memory, new_capacity)
        var length = self._unsafe_length
        if length:
            var pointer = Pointer[Self.T, MutUnsafeUntrackedOrigin](
                unsafe_from_address=self._unsafe_buffer.value().address()
            ).unsafe_offset(self._unsafe_head)
            for index in range(length):
                replacement._unsafe_append_reserved(
                    pointer.unsafe_offset(index).unsafe_take_pointee()
                )
        self._unsafe_length = 0
        self._unsafe_head = 0
        var previous: Optional[BufferLease] = None
        if self._unsafe_buffer:
            previous = self._unsafe_buffer.take()
        self._unsafe_buffer = replacement._unsafe_buffer.take()
        self._unsafe_capacity = new_capacity
        self._unsafe_length = length
        replacement._unsafe_length = 0
        _ = previous^

    @inline(.always)
    def pop(mut self) -> Optional[Self.T]:
        """Transfer the last initialized value without allocating or copying."""
        if self._unsafe_length == 0:
            return None
        self._unsafe_length -= 1
        var pointer = Pointer[Self.T, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._unsafe_buffer.value().address()
        )
        var value = pointer.unsafe_offset(
            self._unsafe_head + self._unsafe_length
        ).unsafe_take_pointee()
        if self._unsafe_length == 0:
            self._unsafe_head = 0
        return value^

    @inline(.always)
    def pop_front(mut self) -> Optional[Self.T]:
        """Transfer FIFO ownership in O(1), compacting lazily on append.

        Remaining elements stay contiguous for spans and retire exactly once.
        """
        if self._unsafe_length == 0:
            return None
        var pointer = Pointer[Self.T, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._unsafe_buffer.value().address()
        )
        var first = pointer.unsafe_offset(
            self._unsafe_head
        ).unsafe_take_pointee()
        self._unsafe_length -= 1
        if self._unsafe_length == 0:
            self._unsafe_head = 0
        else:
            self._unsafe_head += 1
        return first^

    def truncate(mut self, length: Int) raises MemoryError:
        """Retire a suffix once; increasing the initialized prefix is rejected.
        """
        if length < 0 or length > self._unsafe_length:
            raise MemoryError(MemoryError.InvalidRange)
        while self._unsafe_length > length:
            var removed = self.pop()
            _ = removed^
