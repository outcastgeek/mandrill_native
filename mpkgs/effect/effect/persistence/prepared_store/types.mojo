"""Independent physical capacities and retained prepared key/value read owners."""
from std.utils import Variant
from ...encoding.bytes import ByteBuffer
from ...memory.storage import MemoryError, SharedSlot, PoolLease
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...time.duration import UtcMillis
from ..types import StoreRevision


@fieldwise_init
struct PreparedStoreCapacity(ImplicitlyCopyable):
    var entries: Int
    var key_slots: Int
    var key_bytes: Int
    var value_slots: Int
    var value_bytes: Int
    var batches: Int
    var keys_per_batch: Int

    def validate(self) raises MemoryError:
        if (
            min(
                self.entries,
                self.key_slots,
                self.value_slots,
                self.batches,
                self.keys_per_batch,
            )
            <= 0
            or min(self.key_bytes, self.value_bytes) < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)

    def storage_bytes(self) raises MemoryError -> Int:
        from .storage import storage_bytes

        return storage_bytes(self)


@fieldwise_init
struct _Bytes(Movable):
    var owner: SharedSlot[ByteBuffer]

    def as_span(ref self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self.owner.value().as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone())


@fieldwise_init
struct PreparedStoredValue(Movable):
    var _bytes: _Bytes
    var expires_at: Optional[UtcMillis]

    def bytes(ref self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self._bytes.as_span()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._bytes.try_clone(), self.expires_at.copy())

    def expired(self, now: UtcMillis) -> Bool:
        if self.expires_at:
            return now.value() >= self.expires_at.value().value()
        return False


@fieldwise_init
struct PreparedStoreEntry(Movable):
    var value: PreparedStoredValue
    var revision: StoreRevision

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.value.try_clone(), self.revision)


@fieldwise_init
struct _Missing(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Entry[tag: Int](Movable):
    var value: PreparedStoreEntry

    def take(deinit self) -> PreparedStoreEntry:
        return self.value^


struct PreparedStoreRead(Movable):
    comptime Arm = Variant[_Missing, _Entry[1], _Entry[2]]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def missing() -> Self:
        return Self(_Missing())

    @staticmethod
    def expired(var entry: PreparedStoreEntry) -> Self:
        return Self(_Entry[1](entry^))

    @staticmethod
    def found(var entry: PreparedStoreEntry) -> Self:
        return Self(_Entry[2](entry^))

    def is_missing(self) -> Bool:
        return self._arm.isa[_Missing]()

    def is_expired(self) -> Bool:
        return self._arm.isa[_Entry[1]]()

    def is_found(self) -> Bool:
        return self._arm.isa[_Entry[2]]()

    def with_entry[
        B: Movable & Deinitable, F: def(PreparedStoreEntry) -> B
    ](self, var inspect: F) -> Optional[B]:
        if self.is_expired():
            return Optional[B](value=inspect(self._arm[_Entry[1]].value))
        if self.is_found():
            return Optional[B](value=inspect(self._arm[_Entry[2]].value))
        return None

    def take_entry(deinit self) raises Self -> PreparedStoreEntry:
        if self.is_expired():
            return self._arm^.unwrap[_Entry[1]]().take()
        if self.is_found():
            return self._arm^.unwrap[_Entry[2]]().take()
        raise self^


@fieldwise_init
struct PreparedBatchReadItem(Movable):
    var _key: _Bytes
    var result: PreparedStoreRead

    def key(ref self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self._key.as_span()


@fieldwise_init
struct PreparedStoreBatch(Movable, Sized):
    var _row: PoolLease[PreparedValues[PreparedBatchReadItem]]

    def __len__(self) -> Int:
        return len(self._row.value())

    def items(
        ref self,
    ) -> Span[mut=False, PreparedBatchReadItem, origin_of(self)]:
        var items = self._row.value().as_span()
        return Span(
            unsafe_ptr=Pointer[PreparedBatchReadItem, origin_of(self)](
                unsafe_from_address=Int(items.unsafe_ptr())
            ),
            length=len(items),
        )

    def __deinit__(deinit self):
        while len(self._row.value()):
            _ = self._row.value().pop()
        _ = self._row^


@fieldwise_init
struct _RevisionOverflow(ImplicitlyCopyable):
    pass


struct PreparedStoreError(Copyable, Movable):
    var _arm: Variant[MemoryError, _RevisionOverflow]

    def __init__(out self, var arm: Variant[MemoryError, _RevisionOverflow]):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        if copy.is_memory():
            self._arm = copy._arm[MemoryError].copy()
        else:
            self._arm = _RevisionOverflow()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    @staticmethod
    def revision_overflow() -> Self:
        return Self(_RevisionOverflow())

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()

    def is_revision_overflow(self) -> Bool:
        return self._arm.isa[_RevisionOverflow]()

    def into_parts(deinit self) -> Variant[MemoryError, _RevisionOverflow]:
        return self._arm^
