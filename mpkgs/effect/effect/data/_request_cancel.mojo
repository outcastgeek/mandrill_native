"""Prepared per-loader cancellation generations and actual listener storage."""
from std.sys import size_of, align_of
from ..memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    SlotPool,
    MemoryError,
    _aligned,
)
from ..runtime.cancellation import PreparedCancellationBank
from ._request_storage import _add, _mul


struct _RequestCancellationTag:
    pass


def _cancellation_alignment() -> Int:
    return max(
        PreparedCancellationBank.detached_partition_alignment(),
        align_of[PreparedCancellationBank](),
    )


def _cancellation_bytes(groups: Int, listeners: Int) raises MemoryError -> Int:
    var alignment = _cancellation_alignment()
    var total = PreparedMemory.storage_bytes(0, 0, alignment)
    var banks = Partition[_RequestCancellationTag](
        groups, size_of[PreparedCancellationBank](), alignment
    )
    total = _add(_aligned(total, banks.alignment), banks.storage_bytes())
    # Each group partitions one _State region and one _Observer region at the
    # same alignment; each partition's storage_bytes is already an exact
    # multiple of that alignment, so cursor advancement needs zero guesswork.
    var per_group = PreparedCancellationBank.detached_storage_bytes(
        1, listeners, alignment
    )
    return _add(total, _mul(groups, per_group))


def _prepare_cancellations(
    memory: PreparedMemory, groups: Int, listeners: Int
) raises MemoryError -> SlotPool[PreparedCancellationBank]:
    var alignment = _cancellation_alignment()
    var total = _cancellation_bytes(groups, listeners)
    var plan = MemoryPlan(total, alignment=alignment, backing=memory)
    var region = plan.partition(
        Partition[_RequestCancellationTag](
            groups, size_of[PreparedCancellationBank](), alignment
        )
    )

    def initialize(
        index: Int,
    ) raises MemoryError {
        plan, listeners, alignment
    } -> PreparedCancellationBank:
        return PreparedCancellationBank.prepare_detached(
            plan, 1, listeners, alignment
        )

    return region^.prepare_pool[PreparedCancellationBank](initialize)
