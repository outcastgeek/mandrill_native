"""Selected-memory compensation reads; caller holds the journal gate."""
from ...core.encoded import EncodedValue
from ...memory.storage import PreparedMemory
from ...memory.buffer import PreparedValues
from ..types import (
    StoredRecordedCompensation as RecordedCompensation,
    WorkflowError,
)
from .state import _State
from .children import _find


@fieldwise_init
struct _Order(ImplicitlyCopyable, Movable):
    var order: Int
    var index: Int


def _descending(left: _Order, right: _Order) -> Bool:
    return left.order > right.order


def pending[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](
    state: _State[K, B, D, R, H], run: K, memory: PreparedMemory
) raises WorkflowError -> PreparedValues[RecordedCompensation[K, B]]:
    var index = _find(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = state.run_table[index].value()
    var count = 0
    var order = Array[_Order, H](
        fill_with=lambda (index: Int) -> _Order: _Order(-1, -1)
    )
    for offset in range(H):
        if (
            record.compensations[offset]
            and record.compensations[offset].value().state.is_pending()
        ):
            order[count] = _Order(
                record.compensations[offset].value().order, offset
            )
            count += 1
    sort(Span(order), _descending)
    try:
        var result = PreparedValues[RecordedCompensation[K, B]](memory, count)
        for position in range(count):
            result.append(
                record.compensations[order[position].index].value().try_clone()
            )
        return result^
    except error:
        raise WorkflowError.from_memory(error)
