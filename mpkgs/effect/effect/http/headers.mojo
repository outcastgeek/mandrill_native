"""Startup-prepared immutable HTTP fields and transactional bounded insertion."""
from effect.memory.storage import (
    BufferLease,
    PreparedMemory,
    Region,
    SlotPool,
    PoolLease,
    SharedSlot,
    Reservation,
    MemoryError,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture


@fieldwise_init
struct HttpHeadersCapacity(Copyable):
    var tables: Int
    var headers: Int
    var key_bytes: Int
    var value_bytes: Int


struct _HeaderCell(Movable):
    var bytes: BufferLease
    var fields: Int
    var key_bytes: Int
    var value_bytes: Int
    var used: Int

    def __init__(
        out self,
        *,
        var unsafe_bytes: BufferLease,
        fields: Int,
        key_bytes: Int,
        value_bytes: Int,
    ):
        # Unsafe: physical table geometry must match this allocation. Only the
        # checked startup preparation path constructs cells for public headers.
        self.bytes = unsafe_bytes^
        self.fields = fields
        self.key_bytes = key_bytes
        self.value_bytes = value_bytes
        self.used = 0

    def stride(self) -> Int:
        return 16 + self.key_bytes + self.value_bytes

    def read_number(self, offset: Int) -> Int:
        var value = UInt64(0)
        for i in range(8):
            # Offsets are constructed from the admitted fixed table layout.
            value = (value << 8) | UInt64(
                self.bytes._unsafe_lease._unsafe_data()[
                    unsafe_offset=offset + i
                ]
            )
        return Int(value)

    def write_number(mut self, offset: Int, value: Int):
        var bits = UInt64(value)
        for i in range(8):
            self.bytes._unsafe_lease._unsafe_data()[
                unsafe_offset=offset + 7 - i
            ] = UInt8(bits & 255)
            bits >>= 8

    def order(self, index: Int) -> Int:
        return self.read_number(self.fields * self.stride() + index * 8)

    def set_order(mut self, index: Int, entry: Int):
        self.write_number(self.fields * self.stride() + index * 8, entry)

    def key(self, entry: Int) -> Span[mut=False, UInt8, origin_of(self)]:
        var offset = entry * self.stride()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=self.bytes.address() + offset + 16
            ),
            length=self.read_number(offset),
        )

    def value(self, entry: Int) -> Span[mut=False, UInt8, origin_of(self)]:
        var offset = entry * self.stride()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=self.bytes.address()
                + offset
                + 16
                + self.key_bytes
            ),
            length=self.read_number(offset + 8),
        )

    def insert(mut self, key: StringSpan, value: StringSpan) raises MemoryError:
        var existing = -1
        for i in range(self.used):
            var candidate = self.key(self.order(i))
            if len(candidate) == key.byte_length():
                var equal = True
                for j in range(len(candidate)):
                    equal = equal and candidate[j] == key.as_bytes()[j]
                if equal:
                    existing = self.order(i)
                    break
        if existing < 0 and self.used == self.fields:
            raise MemoryError(MemoryError.NoSlot)
        if key.byte_length() > self.key_bytes:
            raise MemoryError(
                MemoryError.ValueTooLarge, key.byte_length(), self.key_bytes
            )
        if value.byte_length() > self.value_bytes:
            raise MemoryError(
                MemoryError.ValueTooLarge, value.byte_length(), self.value_bytes
            )
        # No mutation precedes complete key/value/entry admission.
        var entry = self.used if existing < 0 else existing
        var offset = entry * self.stride()
        for i in range(key.byte_length()):
            self.bytes._unsafe_lease._unsafe_data()[
                unsafe_offset=offset + 16 + i
            ] = key.as_bytes()[i]
        for i in range(value.byte_length()):
            self.bytes._unsafe_lease._unsafe_data()[
                unsafe_offset=offset + 16 + self.key_bytes + i
            ] = value.as_bytes()[i]
        self.write_number(offset, key.byte_length())
        self.write_number(offset + 8, value.byte_length())
        if existing < 0:
            self.set_order(self.used, entry)
            self.used += 1
        for i in range(1, self.used):
            var j = i
            while j > 0:
                var left = StringSpan(
                    unsafe_from_utf8=self.key(self.order(j - 1))
                )
                var right = StringSpan(unsafe_from_utf8=self.key(self.order(j)))
                if not (right < left):
                    break
                var previous = self.order(j - 1)
                self.set_order(j - 1, self.order(j))
                self.set_order(j, previous)
                j -= 1


@fieldwise_init
struct _HeadersInventory(Movable):
    var cells: SlotPool[_HeaderCell]
    var controls: PreparedMemory

    def __deinit__(deinit self):
        self.cells.close()


@fieldwise_init
struct HttpHeadersMemory(Movable):
    var _inventory: SharedSlot[_HeadersInventory]

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        capacity: HttpHeadersCapacity,
    ) raises MemoryError -> Self:
        if (
            capacity.tables < 0
            or capacity.headers < 0
            or capacity.key_bytes < 0
            or capacity.value_bytes < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        if capacity.tables != slots._memory.usage().capacity:
            raise MemoryError(MemoryError.InvalidLayout)
        if (
            capacity.key_bytes > Int.max - 24
            or capacity.value_bytes > Int.max - 24 - capacity.key_bytes
        ):
            raise MemoryError(MemoryError.ArithmeticOverflow)
        var stride = 24 + capacity.key_bytes + capacity.value_bytes
        if capacity.headers > Int.max // stride:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        var size = max(1, capacity.headers * stride)

        def initialize(
            index: Int,
        ) raises MemoryError {backing, capacity, size} -> _HeaderCell:
            return _HeaderCell(
                unsafe_bytes=backing.allocate_bytes(size),
                fields=capacity.headers,
                key_bytes=capacity.key_bytes,
                value_bytes=capacity.value_bytes,
            )

        var pool = slots^.prepare_pool[_HeaderCell](initialize)
        var selected = controls.try_clone()
        var owner = controls.reserve[_HeadersInventory]()
        return Self(
            owner^.initialize(_HeadersInventory(pool^, selected^)).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._inventory.try_clone())

    def builder(self) raises MemoryError -> HttpHeadersBuilder:
        var cell = self._inventory.value().cells.try_checkout()
        cell.value().used = 0
        return HttpHeadersBuilder(
            cell^, self._inventory.value().controls.try_clone()
        )

    def copy(
        self, source: HttpHeaders
    ) raises MemoryError -> HttpHeadersBuilder:
        var builder = self.builder()
        for index in range(len(source)):
            builder.insert(source.key_at(index), source.value_at(index))
        return builder^

    def close(self):
        self._inventory.value().cells.close()


@fieldwise_init
struct HttpHeadersBuilder(Movable):
    var _cell: PoolLease[_HeaderCell]
    var _controls: PreparedMemory

    def __deinit__(deinit self):
        self._cell.value().used = 0

    def insert(mut self, key: StringSpan, value: StringSpan) raises MemoryError:
        self._cell.value().insert(key, value)

    def seal(deinit self) raises MemoryError -> HttpHeaders:
        var control = self._controls.reserve[Self]()
        return self^.seal_reserved(control^)

    def finish(deinit self) raises MemoryError -> HttpHeaders:
        return self^.seal()

    def seal_reserved(
        deinit self, var control: Reservation[Self]
    ) -> HttpHeaders:
        """Bind a header control admitted before native acquisition."""
        return HttpHeaders(control^.initialize(self^).share())


struct HttpHeaders(Iterable, Movable, Sized, UnsafeAuditedCapture):
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = HttpHeadersIter[ImmOrigin(iterable_origin)]
    var _owner: Optional[SharedSlot[HttpHeadersBuilder]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Immutable typed table and retained pool lease; all bytes are owned.
        pass

    def __init__(out self):
        self._owner = None

    def __init__(out self, var owner: SharedSlot[HttpHeadersBuilder]):
        self._owner = owner^

    def __len__(self) -> Int:
        if case .some(ref owner) = self._owner:
            return owner.value()._cell.value().used
        return 0

    def is_empty(self) -> Bool:
        return len(self) == 0

    def try_clone(self) raises MemoryError -> Self:
        if case .some(ref owner) = self._owner:
            return Self(owner.try_clone())
        return Self()

    def key_at(self, index: Int) -> StringSpan[origin_of(self)]:
        if index >= 0 and index < len(self):
            ref cell = self._owner.value().value()._cell.value()
            var bytes = cell.key(cell.order(index))
            # Reanchor the view to this retaining immutable header owner.
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        return StringSpan[origin_of(self)]()

    def value_at(self, index: Int) -> StringSpan[origin_of(self)]:
        if index >= 0 and index < len(self):
            ref cell = self._owner.value().value()._cell.value()
            var bytes = cell.value(cell.order(index))
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        return StringSpan[origin_of(self)]()

    def get(self, key: StringSpan) -> Optional[StringSpan[origin_of(self)]]:
        for i in range(len(self)):
            if self.key_at(i) == key:
                return self.value_at(i)
        return None

    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        return HttpHeadersIter(Pointer(to=self).as_imm(), 0)

    def iter(self) -> HttpHeadersIter[origin_of(self)]:
        return self.__iter__()


@fieldwise_init
struct HttpHeadersIter[origin: ImmOrigin](ImplicitlyCopyable, Iterator):
    comptime Element = Tuple[StringSpan[Self.origin], StringSpan[Self.origin]]
    var _headers: Pointer[HttpHeaders, Self.origin]
    var _index: Int

    def _entry(self, index: Int) -> Self.Element:
        var key = self._headers[].key_at(index)
        var value = self._headers[].value_at(index)
        # The iterator borrows this exact retaining header owner. Reanchor the
        # projected StringSpans to that same origin before wrapping the tuple.
        var left = StringSpan[Self.origin](
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Self.origin](
                    unsafe_from_address=Int(key.as_bytes().unsafe_ptr())
                ),
                length=key.byte_length(),
            )
        )
        var right = StringSpan[Self.origin](
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Self.origin](
                    unsafe_from_address=Int(value.as_bytes().unsafe_ptr())
                ),
                length=value.byte_length(),
            )
        )
        return left, right

    def __next__(mut self) raises StopIteration -> Self.Element:
        if self._index >= len(self._headers[]):
            raise StopIteration()
        var index = self._index
        self._index += 1
        return self._entry(index)

    def next(mut self) -> Optional[Self.Element]:
        if self._index >= len(self._headers[]):
            return None
        var index = self._index
        self._index += 1
        return Optional[Self.Element](self._entry(index))
