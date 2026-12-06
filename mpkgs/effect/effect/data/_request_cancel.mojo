"""Prepared per-loader cancellation generations and actual listener storage."""
from std.sys import size_of
from ..memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    SlotPool,
    MemoryError,
)
from ..runtime.cancellation import PreparedCancellationBank
from ._request_storage import _add, _mul, _partition_charge


struct _RequestCancellationTag:
    pass


def _cancellation_bytes(groups: Int, listeners: Int) raises MemoryError -> Int:
    var total = _partition_charge(
        PreparedMemory.storage_bytes(0, 0),
        groups,
        size_of[PreparedCancellationBank](),
    )
    return _add(
        total,
        _mul(
            groups,
            _add(
                PreparedCancellationBank.detached_storage_bytes(1, listeners),
                128,
            ),
        ),
    )


def _prepare_cancellations(
    memory: PreparedMemory, groups: Int, listeners: Int
) raises MemoryError -> SlotPool[PreparedCancellationBank]:
    var total = _cancellation_bytes(groups, listeners)
    var plan = MemoryPlan(total, backing=memory)
    var region = plan.partition(
        Partition[_RequestCancellationTag](
            groups, size_of[PreparedCancellationBank]()
        )
    )

    def initialize(
        index: Int,
    ) raises MemoryError {plan, listeners} -> PreparedCancellationBank:
        return PreparedCancellationBank.prepare_detached(plan, 1, listeners)

    return region^.prepare_pool[PreparedCancellationBank](initialize)
