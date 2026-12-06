"""One affine pair of fixed decimal division vectors per admitted operation."""
from ...memory.storage import (
    MemoryError,
    MemoryPlan,
    PreparedMemory,
    SlotPool,
    PoolLease,
    SlotLease,
    _checked_add,
    _checked_mul,
)
from ...memory.buffer import PreparedValues
from ...cache.index import _prepare_rows, _row_bytes
from std.utils import Variant


struct _NumericRows:
    pass


@fieldwise_init
struct PreparedNumericScratchDemand(ImplicitlyCopyable):
    var region_bytes: Int


@fieldwise_init
struct PreparedNumericScratchCapacity(ImplicitlyCopyable):
    var operations: Int
    var digits: Int

    def demand(self) raises MemoryError -> PreparedNumericScratchDemand:
        if self.operations < 0 or self.digits < 0:
            raise MemoryError(MemoryError.InvalidRange)
        return PreparedNumericScratchDemand(
            _row_bytes[UInt8](
                self.operations, _checked_mul(_checked_add(self.digits, 1), 2)
            )
        )


struct NumericScratchLease(Movable):
    var _owner: Variant[
        PoolLease[PreparedValues[UInt8]], SlotLease[PreparedValues[UInt8]]
    ]
    var width: Int

    def __init__(
        out self,
        var owner: Variant[
            PoolLease[PreparedValues[UInt8]], SlotLease[PreparedValues[UInt8]]
        ],
        width: Int,
    ):
        self._owner = owner^
        self.width = width

    def _values(ref self) -> ref[self] PreparedValues[UInt8]:
        if self._owner.isa[PoolLease[PreparedValues[UInt8]]]():
            ref values = self._owner[PoolLease[PreparedValues[UInt8]]].value()
            return Pointer[PreparedValues[UInt8], origin_of(self)](
                unsafe_from_address=Int(Pointer(to=values))
            )[]
        ref values = self._owner[SlotLease[PreparedValues[UInt8]]].value()
        return Pointer[PreparedValues[UInt8], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=values))
        )[]

    def __deinit__(deinit self):
        self._values()._unsafe_length = 0

    def data(mut self) -> Span[mut=True, UInt8, origin_of(self)]:
        var data = self._values().mutable_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(data.unsafe_ptr())
            ),
            length=len(data),
        )


trait NumericScratchSource(Deinitable, Movable):
    def try_clone(self) raises MemoryError -> Self:
        ...

    def checkout(self, needed: Int) raises MemoryError -> NumericScratchLease:
        ...


@fieldwise_init
struct OrdinaryNumericScratch(NumericScratchSource):
    var memory: PreparedMemory

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.memory.try_clone())

    def checkout(self, needed: Int) raises MemoryError -> NumericScratchLease:
        if needed <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        var reservation = self.memory.reserve[PreparedValues[UInt8]]()
        var values = PreparedValues[UInt8](self.memory, _checked_mul(needed, 2))
        for _ in range(needed * 2):
            values._unsafe_append_reserved(UInt8(0))
        var owner = reservation^.initialize(values^)
        return NumericScratchLease(
            Variant[
                PoolLease[PreparedValues[UInt8]],
                SlotLease[PreparedValues[UInt8]],
            ](owner^),
            needed,
        )


@fieldwise_init
struct PreparedNumericScratchPool(NumericScratchSource):
    var _pool: SlotPool[PreparedValues[UInt8]]
    var digits: Int

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PreparedNumericScratchCapacity
    ) raises MemoryError -> Self:
        _ = capacity.demand()
        var width = _checked_add(capacity.digits, 1)
        return Self(
            _prepare_rows[UInt8, _NumericRows](
                plan, capacity.operations, _checked_mul(width, 2)
            ),
            capacity.digits,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._pool.try_clone(), self.digits)

    def checkout(
        self, needed: Int = 0
    ) raises MemoryError -> NumericScratchLease:
        var owner = self._pool.try_checkout()
        if needed > self.digits + 1:
            raise MemoryError(
                MemoryError.ValueTooLarge, needed, self.digits + 1
            )
        for _ in range((self.digits + 1) * 2):
            owner.value()._unsafe_append_reserved(UInt8(0))
        return NumericScratchLease(
            Variant[
                PoolLease[PreparedValues[UInt8]],
                SlotLease[PreparedValues[UInt8]],
            ](owner^),
            self.digits + 1,
        )
