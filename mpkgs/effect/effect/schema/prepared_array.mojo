"""Fixed typed arrays with separately admitted destruction-ordered owners."""
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    Region,
    RegionKey,
    SlotPool,
    PoolLease,
    SlotLease,
    Reservation,
    SharedSlot,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ..memory.buffer import PreparedValues
from ..core.outcome import Outcome
from std.sys import size_of, align_of
from ..encoding.result_sink import AppendableResults


@fieldwise_init
struct ArrayFrameLayout(ImplicitlyCopyable):
    var _size: Int
    var _alignment: Int

    def size(self) -> Int:
        return self._size

    def align(self) -> Int:
        return self._alignment


@fieldwise_init
struct PreparedJsonArrayDemand(ImplicitlyCopyable):
    var region_bytes: Int
    var frame_layout: ArrayFrameLayout
    var frames: Int


@fieldwise_init
struct PreparedJsonArrayCapacity(ImplicitlyCopyable):
    var arrays: Int
    var elements: Int

    def demand[
        T: Movable & Deinitable
    ](self) raises MemoryError -> PreparedJsonArrayDemand:
        if self.arrays < 0 or self.elements < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var bytes = _checked_add(
            PreparedMemory.storage_bytes(
                self.arrays, size_of[PreparedValues[T]]()
            ),
            PreparedMemory.storage_bytes(
                self.arrays,
                _checked_mul(self.elements, size_of[T]()),
                max(CACHE_LINE_ALIGNMENT, align_of[T]()),
            ),
        )
        return PreparedJsonArrayDemand(
            bytes,
            ArrayFrameLayout(
                size_of[_ArrayOwner[T]](), align_of[_ArrayOwner[T]]()
            ),
            self.arrays,
        )


@fieldwise_init
struct PreparedArrayItems[T: Movable & Deinitable, origin: ImmOrigin](
    ImplicitlyCopyable, Iterator
):
    """Borrowed element references; iteration never copies a move-only T."""

    comptime Element = Pointer[Self.T, Self.origin]
    var _values: Span[mut=False, Self.T, Self.origin]
    var _position: Int

    def __iter__(self) -> Self:
        return self

    def next(mut self) -> Optional[Self.Element]:
        if self._position >= len(self._values):
            return None
        # The checked index lies inside the initialized owner-borrowed prefix.
        var pointer = self._values.unsafe_ptr().unsafe_offset(self._position)
        self._position += 1
        return pointer

    def __next__(mut self) raises StopIteration -> Self.Element:
        var value = self.next()
        if not value:
            raise StopIteration()
        return value.take()


@fieldwise_init
struct _ArrayOwner[T: Movable & Deinitable](Movable):
    var vector: PoolLease[PreparedValues[Self.T]]

    def __deinit__(deinit self):
        # This destructor runs only after the ordinary frame's atomic last
        # strong-owner retirement. T retires outside the pool gate, while this
        # exact exclusive vector owner remains anchored through every drop.
        while len(self.vector.value()):
            var element = self.vector.value().pop()
            _ = element^
        _ = self.vector^


struct PreparedJsonArrayPool[T: Movable & Deinitable](Movable):
    var _vectors: SlotPool[PreparedValues[Self.T]]
    var _frames: PreparedMemory
    var _elements: Int

    def __init__[
        Tag: AnyType
    ](
        out self,
        var vectors: Region[Tag],
        backing: PreparedMemory,
        capacity: PreparedJsonArrayCapacity,
        frames: PreparedMemory,
    ) raises MemoryError:
        _ = capacity.demand[Self.T]()
        var actual = vectors.select(RegionKey[Tag]()).usage().capacity
        if actual != capacity.arrays:
            raise MemoryError(
                MemoryError.InvalidLayout, capacity.arrays, actual
            )

        def initialize(
            index: Int,
        ) raises MemoryError {backing, capacity} -> PreparedValues[Self.T]:
            return PreparedValues[Self.T](backing, capacity.elements)

        self._vectors = vectors^.prepare_pool[PreparedValues[Self.T]](
            initialize
        )
        self._frames = frames.try_clone()
        self._elements = capacity.elements

    def __init__(
        out self,
        *,
        var vectors: SlotPool[PreparedValues[Self.T]],
        var frames: PreparedMemory,
        elements: Int,
    ):
        self._vectors = vectors^
        self._frames = frames^
        self._elements = elements

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var vectors: Region[Tag],
        backing: PreparedMemory,
        capacity: PreparedJsonArrayCapacity,
        frames: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(vectors^, backing, capacity, frames)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            vectors=self._vectors.try_clone(),
            frames=self._frames.try_clone(),
            elements=self._elements,
        )

    def reserve_shared(
        self,
    ) raises MemoryError -> PreparedJsonArrayBuilder[Self.T]:
        var vector = self._vectors.try_checkout()
        var frame = self._frames.reserve[_ArrayOwner[Self.T]]()
        return PreparedJsonArrayBuilder[Self.T](
            unsafe_vector=vector^, unsafe_frame=frame^
        )

    def reserve(self) raises MemoryError -> PreparedJsonArray[Self.T]:
        return self.reserve_shared()^.into_unique()

    def close(self):
        self._vectors.close()


struct PreparedJsonArrayBuilder[T: Movable & Deinitable](Movable, Sized):
    var _unsafe_vector: Optional[PoolLease[PreparedValues[Self.T]]]
    var _unsafe_frame: Optional[Reservation[_ArrayOwner[Self.T]]]

    def __init__(
        out self,
        *,
        var unsafe_vector: PoolLease[PreparedValues[Self.T]],
        var unsafe_frame: Reservation[_ArrayOwner[Self.T]],
    ):
        self._unsafe_vector = unsafe_vector^
        self._unsafe_frame = unsafe_frame^

    def __deinit__(deinit self):
        if self._unsafe_vector:
            while len(self._unsafe_vector.value().value()):
                var element = self._unsafe_vector.value().value().pop()
                _ = element^
        _ = self._unsafe_vector^
        _ = self._unsafe_frame^

    def __len__(self) -> Int:
        return len(self._unsafe_vector.value().value())

    def is_empty(self) -> Bool:
        return len(self) == 0

    def capacity(self) -> Int:
        return self._unsafe_vector.value().value().capacity()

    def as_slice(self) -> Span[mut=False, Self.T, origin_of(self)]:
        var elements = self._unsafe_vector.value().value().as_span()
        # SAFETY: this builder owns the initialized vector for this borrow.
        return Span(
            unsafe_ptr=Pointer[Self.T, origin_of(self)](
                unsafe_from_address=Int(elements.unsafe_ptr())
            ),
            length=len(elements),
        )

    def get(self, index: Int) raises MemoryError -> ref[self] Self.T:
        ref element = self._unsafe_vector.value().value().get(index)
        return Pointer[Self.T, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=element))
        )[]

    def try_push(mut self, var value: Self.T) -> Outcome[NoneType, Self.T]:
        if len(self) == self.capacity():
            return Outcome[NoneType, Self.T].failure(value^)
        self._unsafe_vector.value().value()._unsafe_append_reserved(value^)
        return Outcome[NoneType, Self.T].success(None)

    def append(mut self, var value: Self.T) raises MemoryError:
        if len(self) == self.capacity():
            raise MemoryError(MemoryError.NoSlot)
        self._unsafe_vector.value().value()._unsafe_append_reserved(value^)

    def remove_first(mut self) -> Optional[Self.T]:
        return self._unsafe_vector.value().value().pop_front()

    def clear(mut self):
        while len(self):
            var element = self._unsafe_vector.value().value().pop()
            _ = element^

    def publish(deinit self) -> SharedPreparedJsonArray[Self.T]:
        var frame = self._unsafe_frame.take()
        var vector = self._unsafe_vector.take()
        return SharedPreparedJsonArray[Self.T](
            unsafe_owner=frame^.initialize(_ArrayOwner[Self.T](vector^)).share()
        )

    def into_unique(deinit self) -> PreparedJsonArray[Self.T]:
        var frame = self._unsafe_frame.take()
        var vector = self._unsafe_vector.take()
        return PreparedJsonArray[Self.T](
            unsafe_owner=frame^.initialize(_ArrayOwner[Self.T](vector^))
        )


struct PreparedJsonArray[T: Movable & Deinitable](
    AppendableResults, Movable, Sized
):
    comptime Item = Self.T
    var _unsafe_owner: SlotLease[_ArrayOwner[Self.T]]

    def __init__(out self, *, var unsafe_owner: SlotLease[_ArrayOwner[Self.T]]):
        self._unsafe_owner = unsafe_owner^

    def __len__(self) -> Int:
        return len(self._unsafe_owner.value().vector.value())

    def capacity(self) -> Int:
        return self._unsafe_owner.value().vector.value().capacity()

    def as_slice(self) -> Span[mut=False, Self.T, origin_of(self)]:
        var values = self._unsafe_owner.value().vector.value().as_span()
        return Span(
            unsafe_ptr=Pointer[Self.T, origin_of(self)](
                unsafe_from_address=Int(values.unsafe_ptr())
            ),
            length=len(values),
        )

    def iter(self) -> PreparedArrayItems[Self.T, origin_of(self)]:
        return PreparedArrayItems(self.as_slice(), 0)

    def get(self, index: Int) raises MemoryError -> ref[self] Self.T:
        ref value = self._unsafe_owner.value().vector.value().get(index)
        return Pointer[Self.T, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=value))
        )[]

    def append(mut self, var value: Self.T) raises MemoryError:
        if len(self) == self.capacity():
            raise MemoryError(MemoryError.NoSlot)
        self._unsafe_owner.value().vector.value()._unsafe_append_reserved(
            value^
        )

    def remove_first(mut self) -> Optional[Self.T]:
        return self._unsafe_owner.value().vector.value().pop_front()


struct SharedPreparedJsonArray[T: Movable & Deinitable](Movable, Sized):
    var _unsafe_owner: SharedSlot[_ArrayOwner[Self.T]]

    def __init__(
        out self, *, var unsafe_owner: SharedSlot[_ArrayOwner[Self.T]]
    ):
        self._unsafe_owner = unsafe_owner^

    def __len__(self) -> Int:
        return len(self._unsafe_owner.value().vector.value())

    def as_slice(self) -> Span[mut=False, Self.T, origin_of(self)]:
        var values = self._unsafe_owner.value().vector.value().as_span()
        return Span(
            unsafe_ptr=Pointer[Self.T, origin_of(self)](
                unsafe_from_address=Int(values.unsafe_ptr())
            ),
            length=len(values),
        )

    def iter(self) -> PreparedArrayItems[Self.T, origin_of(self)]:
        return PreparedArrayItems(self.as_slice(), 0)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._unsafe_owner.try_clone())
