"""Affine full-body tokens and immutable aliases over the same prepared cell."""
from std.collections.string.error import UTF8Error
from std.sys import size_of
from std.utils import Variant
from effect.encoding.bytes import ByteBuffer
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    Region,
    SlotPool,
    PoolLease,
    SharedSlot,
    MemoryError,
    _checked_add,
)
from effect.core.outcome import Outcome, Defect
from effect.core.capture import UnsafeAuditedCapture


@fieldwise_init
struct HttpBodyMemoryCapacity(ImplicitlyCopyable):
    var retained_bodies: Int
    var body_bytes: Int


struct HttpBodyReadError(Movable, UnsafeAuditedCapture):
    comptime Memory = 1
    comptime Provider = 2
    var _arm: Variant[MemoryError, Defect]

    def __init__(out self, *, var unsafe_arm: Variant[MemoryError, Defect]):
        self._arm = unsafe_arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_memory(var error: MemoryError) -> Self:
        return Self(unsafe_arm=Variant[MemoryError, Defect](error^))

    @staticmethod
    def from_defect(var error: Defect) -> Self:
        return Self(unsafe_arm=Variant[MemoryError, Defect](error^))

    def kind(self) -> Int:
        return Self.Memory if self._arm.isa[MemoryError]() else Self.Provider

    def into_parts(deinit self) -> Variant[MemoryError, Defect]:
        return self._arm^


@fieldwise_init
struct _BodyOwner(Movable, UnsafeAuditedCapture):
    var cell: SharedSlot[ByteBuffer]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.cell.try_clone())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self.cell.value().as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def __deinit__(deinit self):
        var last = self.cell^.into_last()
        if last:
            last.value().value().clear()
        _ = last^


@fieldwise_init
struct HttpBodyBytes(Movable, Sized, UnsafeAuditedCapture):
    var _owner: _BodyOwner

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __len__(self) -> Int:
        return len(self._owner.cell.value())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self._owner.as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def as_slice(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self.as_span()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())


struct HttpBodyText(Movable, Sized, UnsafeAuditedCapture):
    var _owner: _BodyOwner

    def __init__(out self, *, var unsafe_owner: _BodyOwner):
        """Unsafe: this immutable cell already passed complete UTF-8 validation.
        """
        self._owner = unsafe_owner^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __len__(self) -> Int:
        return len(self._owner.cell.value())

    def as_str(self) -> StringSpan[origin_of(self)]:
        var bytes = self._owner.as_span()
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._owner.try_clone())

    def try_bytes(self) raises MemoryError -> HttpBodyBytes:
        return HttpBodyBytes(self._owner.try_clone())


@fieldwise_init
struct TextFailure(Movable):
    comptime Memory = 1
    comptime Utf8 = 2
    var kind: Int
    var memory: Optional[MemoryError]
    var utf8: Optional[UTF8Error]
    var body: Optional[HttpBodyStorage]


@fieldwise_init
struct HttpBodyStorage(Movable, Sized, UnsafeAuditedCapture):
    var _cell: Optional[PoolLease[ByteBuffer]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __len__(self) -> Int:
        if self._cell:
            return len(self._cell.value().value())
        return 0

    def capacity(self) -> Int:
        if self._cell:
            return self._cell.value().value().capacity()
        return 0

    def append(mut self, input: Span[mut=False, UInt8, _]) raises MemoryError:
        if not self._cell:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        self._cell.value().value().extend(input)

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self._cell:
            var bytes = self._cell.value().value().as_span()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        return Span[mut=False, UInt8, origin_of(self)]()

    def as_slice(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self.as_span()

    def _identity(self) -> Tuple[Int, Int]:
        if self._cell:
            return self._cell.value().address(), self._cell.value().generation()
        return 0, 0

    def finish_bytes(deinit self) raises MemoryError -> HttpBodyBytes:
        if not self._cell:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        return HttpBodyBytes(_BodyOwner(self._cell.take().share()))

    def finish_text(deinit self) -> Outcome[HttpBodyText, TextFailure]:
        if not self._cell:
            return Outcome[HttpBodyText, TextFailure].failure(
                TextFailure(
                    TextFailure.Memory,
                    MemoryError(MemoryError.UnsupportedRunContract),
                    None,
                    None,
                )
            )
        try:
            _ = StringSpan(from_utf8=self.as_span())
        except error:
            return Outcome[HttpBodyText, TextFailure].failure(
                TextFailure(TextFailure.Utf8, None, error, self^)
            )
        return Outcome[HttpBodyText, TextFailure].success(
            HttpBodyText(unsafe_owner=_BodyOwner(self._cell.take().share()))
        )

    def __deinit__(deinit self):
        if self._cell:
            self._cell.value().value().clear()
        _ = self._cell^


@fieldwise_init
struct ReadAuthority(Movable, UnsafeAuditedCapture):
    var _pool: SlotPool[ByteBuffer]
    var _address: Int
    var _generation: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def accepts(self, body: HttpBodyStorage) -> Bool:
        if not body._cell:
            return False
        var address, generation = body._identity()
        return (
            body._cell.value()._lease._unsafe_header
            == self._pool._unsafe_memory._unsafe_header
            and address == self._address
            and generation == self._generation
        )


struct _BodyCells:
    pass


struct _BodyBytes:
    pass


@fieldwise_init
struct HttpBodyMemory(Movable, UnsafeAuditedCapture):
    var _pool: SlotPool[ByteBuffer]
    var _controls: Optional[PreparedMemory]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def storage_bytes(
        capacity: HttpBodyMemoryCapacity,
    ) raises MemoryError -> Int:
        if capacity.retained_bodies < 0 or capacity.body_bytes < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        return _checked_add(
            PreparedMemory.storage_bytes(
                capacity.retained_bodies, size_of[ByteBuffer]()
            ),
            PreparedMemory.storage_bytes(
                capacity.retained_bodies, capacity.body_bytes
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: HttpBodyMemoryCapacity
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity)
        var bytes = plan.partition(
            Partition[_BodyBytes](capacity.retained_bodies, capacity.body_bytes)
        )
        var cells = plan.partition(
            Partition[_BodyCells](
                capacity.retained_bodies, size_of[ByteBuffer]()
            )
        )

        def initialize(
            index: Int,
        ) raises MemoryError {bytes, capacity} -> ByteBuffer:
            return ByteBuffer(bytes._memory.allocate_bytes(capacity.body_bytes))

        return Self(cells^.prepare_pool[ByteBuffer](initialize), None)

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        capacity: HttpBodyMemoryCapacity,
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity)
        if capacity.retained_bodies != slots._memory.usage().capacity:
            raise MemoryError(MemoryError.InvalidLayout)
        var retained = controls.try_clone()

        def initialize(
            index: Int,
        ) raises MemoryError {backing, capacity} -> ByteBuffer:
            return ByteBuffer(backing.allocate_bytes(capacity.body_bytes))

        return Self(slots^.prepare_pool[ByteBuffer](initialize), retained^)

    def try_clone(self) raises MemoryError -> Self:
        var controls: Optional[PreparedMemory] = None
        if self._controls:
            controls = self._controls.value().try_clone()
        return Self(self._pool.try_clone(), controls^)

    def reserve_read(
        self,
    ) raises MemoryError -> Tuple[HttpBodyStorage, ReadAuthority]:
        var pool = self._pool.try_clone()
        var cell = self._pool.try_checkout()
        cell.value().clear()
        var address = cell.address()
        var generation = cell.generation()
        return HttpBodyStorage(Optional(cell^)), ReadAuthority(
            pool^, address, generation
        )

    def close(self):
        self._pool.close()
