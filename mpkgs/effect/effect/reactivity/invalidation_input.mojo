"""Affine key inputs normalized into the selected batch owner only on evaluation."""
from std.builtin.rebind import rebind_var
from .prepared_invalidation import InvalidationKey, InvalidationKeys
from ..memory.storage import (
    PreparedMemory,
    PoolLease,
    MemoryError,
    _checked_add,
)
from ..memory.buffer import PreparedValues
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


def _reserve_geometric[
    T: Movable & Deinitable
](
    mut values: PreparedValues[T], memory: PreparedMemory, required: Int
) raises MemoryError:
    if required < 0:
        raise MemoryError(MemoryError.InvalidRange)
    var cap = values.capacity()
    if required <= cap:
        return
    var doubled = cap * 2 if cap <= Int.max // 2 else required
    var target = max(required, doubled)
    if target > required:
        try:
            values.reserve_capacity(memory, target)
            return
        except:
            pass
    values.reserve_capacity(memory, required)


trait InvalidationInput(Deinitable, Movable):
    def normalize(
        deinit self,
        var row: Optional[PoolLease[PreparedValues[InvalidationKey]]],
        memory: PreparedMemory,
    ) raises MemoryError -> InvalidationKeys:
        ...


@fieldwise_init
struct SnapshotInput(InvalidationInput):
    var keys: InvalidationKeys

    def normalize(
        deinit self,
        var row: Optional[PoolLease[PreparedValues[InvalidationKey]]],
        memory: PreparedMemory,
    ) raises MemoryError -> InvalidationKeys:
        if row:
            return InvalidationKeys.from_pool(
                self.keys.as_span(), row.take(), Int.max
            )
        return self.keys^


@fieldwise_init
struct OwnedInput[I: IterableOwned & Movable & Deinitable](
    InvalidationInput, UnsafeAuditedCapture
):
    var keys: Self.I

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.I]()
        comptime assert (
            Self.I.IteratorOwnedType.Element == InvalidationKey
        ), "invalidation inputs must yield owned stable keys"
        comptime assert conforms_to(
            Self.I.IteratorOwnedType, Movable
        ) and conforms_to(
            Self.I.IteratorOwnedType, Deinitable
        ), "invalidation iterator must own its traversal state"

    def into_keys(deinit self) -> Self.I:
        return self.keys^

    def normalize(
        deinit self,
        var row: Optional[PoolLease[PreparedValues[InvalidationKey]]],
        memory: PreparedMemory,
    ) raises MemoryError -> InvalidationKeys:
        comptime assert (
            Self.I.IteratorOwnedType.Element == InvalidationKey
        ), "invalidation inputs must yield owned stable keys"
        var keys = self^.into_keys()
        if row:
            return InvalidationKeys.from_pool_iter(keys^, row.take(), Int.max)
        # Ordinary growth retains the selected allocator. No fixed key count is
        # introduced for an arbitrary native iterator.
        var values = PreparedValues[InvalidationKey]()
        for key in keys^:
            var exact = rebind_var[InvalidationKey](key^)
            var present = False
            for index in range(len(values)):
                if values._unsafe_at(index).equals(exact):
                    present = True
                    break
            if not present:
                _reserve_geometric(values, memory, _checked_add(len(values), 1))
                values._unsafe_append_reserved(exact^)
        var ordered = values.mutable_span()
        for index in range(1, len(ordered)):
            var position = index
            while position > 0 and ordered[position].less(
                ordered[position - 1]
            ):
                ordered.unsafe_swap_elements(position, position - 1)
                position -= 1
        _ = ordered
        return InvalidationKeys(
            unsafe_owner=memory.reserve[PreparedValues[InvalidationKey]]()
            .initialize(values^)
            .share()
        )
