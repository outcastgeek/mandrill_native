"""Bounded, ordered partition snapshots retired outside the index gate."""
from std.utils.lock import BlockingScopedLock
from ..memory.buffer import PreparedValues
from ..memory.storage import MemoryError, SharedSlot
from .partitioned_types import _PartitionEntry, _PartitionState


def _take_entry[
    K: Movable & Deinitable
](
    mut entries: PreparedValues[_PartitionEntry[K]], position: Int
) -> _PartitionEntry[K]:
    """Move an initialized entry and compact its suffix without destruction."""
    var pointer = entries._unsafe_ptr()
    var removed = pointer.unsafe_offset(position).unsafe_take_pointee()
    for index in range(position + 1, len(entries)):
        var next = pointer.unsafe_offset(index).unsafe_take_pointee()
        pointer.unsafe_offset(index - 1).unsafe_write(next^)
    entries._unsafe_length -= 1
    return removed^


def _validate_retirement[
    K: Movable & Deinitable
](state: _PartitionState[K]) raises MemoryError:
    # Validate all destination capacity before taking ownership or changing the
    # indexed snapshot. Prepared construction or ordinary growth has already
    # supplied the physical batch; retirement itself never requests storage.
    if not state.retirement:
        raise MemoryError(MemoryError.Busy)
    if (
        len(state.retirement.value()) != 0
        or state.retirement.value().capacity() < state.entries.capacity()
    ):
        raise MemoryError(MemoryError.InvalidLayout)


def _drain_retirement[
    K: Movable & Deinitable
](
    owner: SharedSlot[_PartitionState[K]],
    var batch: PreparedValues[_PartitionEntry[K]],
    close: Bool,
):
    # Semaphore.close_now and Mojo destructors are nonraising. Consequently
    # there is no recoverable release failure or Rust unwind payload to reserve.
    # No index gate is held during close, wake delivery, or either destructor.
    while case .some(var entry) = batch.pop_front():
        if close:
            _ = entry.semaphore.close_now()
        _ = entry^
    var state = owner._unsafe_mut_pointer()
    with BlockingScopedLock(state[].gate):
        # Ordinary growth cannot replace the index while this batch is out;
        # restoring it preserves the admitted index/scratch capacity pair.
        state[].retirement = batch^


def _prune_idle_now[
    K: Movable & Deinitable
](owner: SharedSlot[_PartitionState[K]]) raises MemoryError -> Int:
    """Remove the sorted idle snapshot using previously admitted scratch.

    A retained semaphore recipe, permit or waiter prevents idle retirement.
    Busy denotes an active retirement. As in Rust, an empty index returns zero
    without requiring the batch. Every rejection precedes index mutation.
    """
    var state = owner._unsafe_mut_pointer()
    var batch: PreparedValues[_PartitionEntry[K]]
    with BlockingScopedLock(state[].gate):
        if len(state[].entries) == 0:
            return 0
        _validate_retirement(state[])
        batch = state[].retirement.take()
        var position = 0
        while position < len(state[].entries):
            if state[].entries._unsafe_at(position).semaphore.is_idle_indexed():
                batch._unsafe_append_reserved(
                    _take_entry(state[].entries, position)
                )
            else:
                position += 1
    var count = len(batch)
    _drain_retirement(owner, batch^, False)
    return count


def _close_now[
    K: Movable & Deinitable
](owner: SharedSlot[_PartitionState[K]]) raises MemoryError -> Bool:
    """Close admission and retire the sorted snapshot, waking queued requests.

    Issued permits retain their own semaphore owner. A repeated close returns
    false, including while the first close drains, matching the Rust contract.
    """
    var state = owner._unsafe_mut_pointer()
    var batch: PreparedValues[_PartitionEntry[K]]
    with BlockingScopedLock(state[].gate):
        if state[].closed:
            return False
        _validate_retirement(state[])
        batch = state[].retirement.take()
        state[].closed = True
        while case .some(var entry) = state[].entries.pop_front():
            batch._unsafe_append_reserved(entry^)
    _drain_retirement(owner, batch^, True)
    return True
