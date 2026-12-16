"""R-backed union diagnostic banks; retirement clears builders outside the gate."""
from .types import BinaryError
from ...schema.prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArrayBuilder,
    SharedPreparedJsonArray,
)
from ...memory.storage import (
    PreparedMemory,
    Region,
    RegionKey,
    SlotPool,
    PoolLease,
    SharedSlot,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.sys import size_of

comptime Builder = PreparedJsonArrayBuilder[BinaryError]


struct _Cell(Movable):
    var gate: BlockingSpinLock
    var values: Optional[PreparedValues[Builder]]

    def __init__(out self, var values: PreparedValues[Builder]):
        self.gate = BlockingSpinLock()
        self.values = values^


@fieldwise_init
struct _Owner(Movable):
    var cell: PoolLease[_Cell]

    def __deinit__(deinit self):
        # The ordinary owner frame's atomic last-strong retirement gives this
        # destructor exclusive ownership. Keep the exact pooled cell alive
        # until every nested builder has retired, with no gate held.
        var values = self.cell.value().values.take()
        while len(values):
            var builder = values.pop()
            _ = builder^
        self.cell.value().values = values^
        _ = self.cell^


@fieldwise_init
struct _Inventory(Movable):
    var cells: SlotPool[_Cell]

    def __deinit__(deinit self):
        self.cells.close()


@fieldwise_init
struct PreparedBinaryUnionCapacity(ImplicitlyCopyable):
    var banks: Int
    var builders_per_bank: Int

    def storage_bytes(self) raises MemoryError -> Int:
        if self.banks < 0 or self.builders_per_bank < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        return _checked_add(
            _checked_add(
                PreparedMemory.storage_bytes(self.banks, size_of[_Cell]()),
                PreparedMemory.storage_bytes(
                    self.banks,
                    _checked_mul(self.builders_per_bank, size_of[Builder]()),
                ),
            ),
            _checked_add(
                PreparedMemory.storage_bytes(self.banks, size_of[_Owner]()),
                PreparedMemory.storage_bytes(1, size_of[_Inventory]()),
            ),
        )


struct PreparedBinaryUnionPool(Movable, UnsafeAuditedCapture):
    var _unsafe_inventory: SharedSlot[_Inventory]
    var _frames: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Closed bank records retain only owned, recursively audited errors.
        require_owned_capture[BinaryError]()

    def __init__[
        Tag: AnyType
    ](
        out self,
        var cells: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        frames: PreparedMemory,
        capacity: PreparedBinaryUnionCapacity,
    ) raises MemoryError:
        _ = capacity.storage_bytes()
        var actual = cells.select(RegionKey[Tag]()).usage().capacity
        if actual != capacity.banks:
            raise MemoryError(MemoryError.InvalidLayout, capacity.banks, actual)

        def initialize(
            index: Int,
        ) raises MemoryError {backing, capacity} -> _Cell:
            return _Cell(
                PreparedValues[Builder](backing, capacity.builders_per_bank)
            )

        var pool = cells^.prepare_pool[_Cell](initialize)
        self._unsafe_inventory = (
            controls.reserve[_Inventory]().initialize(_Inventory(pool^)).share()
        )
        self._frames = frames.try_clone()

    def __init__(
        out self,
        *,
        var unsafe_inventory: SharedSlot[_Inventory],
        var frames: PreparedMemory,
    ):
        self._unsafe_inventory = unsafe_inventory^
        self._frames = frames^

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var cells: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        frames: PreparedMemory,
        capacity: PreparedBinaryUnionCapacity,
    ) raises MemoryError -> Self:
        return Self(cells^, backing, controls, frames, capacity)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_inventory=self._unsafe_inventory.try_clone(),
            frames=self._frames.try_clone(),
        )

    def admit(
        self, errors: PreparedJsonArrayPool[BinaryError]
    ) raises MemoryError -> Bank:
        var cell = self._unsafe_inventory.value().cells.try_checkout()
        var frame = self._frames.reserve[_Owner]()
        # No shared bank exists yet; initialize its complete builder inventory
        # before publication. Partial refusal drops builders before cell reuse.
        var owner = _Owner(cell^)
        var count = owner.cell.value().values.value().capacity()
        for _ in range(count):
            var builder = errors.reserve_shared()
            owner.cell.value().values.value()._unsafe_append_reserved(builder^)
        return Bank(unsafe_owner=frame^.initialize(owner^).share())

    def close(self):
        self._unsafe_inventory.value().cells.close()


struct Bank(Movable, UnsafeAuditedCapture):
    var _unsafe_owner: SharedSlot[_Owner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[BinaryError]()

    def __init__(out self, *, var unsafe_owner: SharedSlot[_Owner]):
        self._unsafe_owner = unsafe_owner^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._unsafe_owner.try_clone())

    def checkout(self) raises MemoryError -> BankBuilder:
        var retained = self.try_clone()
        # SAFETY: retained owns this exact bank and pooled cell throughout the
        # raw access. Stock gate protects every shared inventory mutation.
        var owner = retained._unsafe_owner._unsafe_mut_pointer()
        var cell = Pointer(to=owner[].cell.value())
        var builder: Optional[Builder] = None
        with BlockingScopedLock(cell[].gate):
            if cell[].values:
                builder = cell[].values.value().pop()
        if not builder:
            raise MemoryError(MemoryError.NoSlot)
        return BankBuilder(unsafe_builder=builder.take(), unsafe_bank=retained^)


struct BankBuilder(Movable):
    var _unsafe_builder: Optional[Builder]
    var _unsafe_bank: Bank

    def __init__(
        out self, *, var unsafe_builder: Builder, var unsafe_bank: Bank
    ):
        self._unsafe_builder = unsafe_builder^
        self._unsafe_bank = unsafe_bank^

    def __deinit__(deinit self):
        if self._unsafe_builder:
            var builder: Optional[Builder] = self._unsafe_builder.take()
            builder.value().clear()
            var owner = self._unsafe_bank._unsafe_owner._unsafe_mut_pointer()
            var cell = Pointer(to=owner[].cell.value())
            with BlockingScopedLock(cell[].gate):
                if (
                    cell[].values
                    and len(cell[].values.value())
                    < cell[].values.value().capacity()
                ):
                    cell[].values.value()._unsafe_append_reserved(
                        builder.take()
                    )
            # A rejected builder retires outside the gate. The bank is kept
            # alive explicitly until all raw accesses and payload drops finish.
            _ = builder^
        _ = self._unsafe_bank^

    def capacity(self) -> Int:
        return self._unsafe_builder.value().capacity()

    def try_push(
        mut self, var error: BinaryError
    ) -> Outcome[NoneType, BinaryError]:
        return self._unsafe_builder.value().try_push(error^)

    def publish(
        deinit self,
    ) raises MemoryError -> SharedPreparedJsonArray[BinaryError]:
        if not self._unsafe_builder:
            raise MemoryError(MemoryError.Closed)
        return self._unsafe_builder.take().publish()
