"""Atomic caller-buffer catalog appends over the existing workflow inventories."""
from std.utils.lock import BlockingScopedLock
from std.builtin.rebind import rebind
from std.builtin.comparable import Comparable
from ..core.encoded import EncodedValue, EncodedBytes
from ..core.identity import _ErasedIdentity
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..memory.buffer import PreparedValues
from .types import StoredWorkflowRegistration as WorkflowRegistration
from .history import StoredWorkflowSnapshot as WorkflowSnapshot, snapshot_record
from .journal.state import _State as FixedState
from .memory_engine.state import _State as OrdinaryState
from .memory_engine.observation import memory_run_snapshot


def _less_bytes(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    for index in range(min(len(left), len(right))):
        if left[index] != right[index]:
            return left[index] < right[index]
    return len(left) < len(right)


def _comparable[K: Comparable](left: K, right: K) -> Bool:
    return left < right


def _less[K: EncodedValue](left: K, right: K) -> Bool:
    comptime if K == _ErasedIdentity:
        return _less_bytes(
            rebind[_ErasedIdentity](left).as_bytes(),
            rebind[_ErasedIdentity](right).as_bytes(),
        )
    elif K == EncodedBytes:
        return _less_bytes(
            rebind[EncodedBytes](left).as_span(),
            rebind[EncodedBytes](right).as_span(),
        )
    else:
        comptime assert conforms_to(
            K, Comparable
        ), "workflow catalog keys must expose their canonical ordering"
        return _comparable[K](left, right)


def _preflight[
    T: Movable & Deinitable
](output: PreparedValues[T], count: Int) raises MemoryError:
    var available = output.capacity() - len(output)
    if count > available:
        raise MemoryError(MemoryError.NoSlot, count, available)


def _append[
    T: Movable & Deinitable,
    C: Copyable & Deinitable,
    less: def(C, Int, Int) thin -> Bool,
    materialize: def(C, Int, PreparedMemory) thin raises MemoryError -> T,
](
    context: C,
    var indices: PreparedValues[Int],
    mut output: PreparedValues[T],
    memory: PreparedMemory,
) raises MemoryError:
    var ordered = indices.mutable_span()

    def before(left: Int, right: Int) {context} -> Bool:
        return less(context, left, right)

    sort(ordered, before)
    var staged = PreparedValues[T](memory, len(indices))
    # Reverse staging permits an infallible pop-and-publish in forward key order.
    for position in range(len(indices) - 1, -1, -1):
        staged.append(materialize(context, ordered[position], memory))
    while len(staged) > 0:
        var next = staged.pop()
        output._unsafe_append_reserved(next.take())


def _fixed_run_less[
    K: EncodedValue, B: EncodedValue, D: Int, N: Int, H: Int
](
    state: Pointer[FixedState[K, B, D, N, H], MutUnsafeUntrackedOrigin],
    left: Int,
    right: Int,
) -> Bool:
    return _less(
        state[].run_table[left].value().handle.run,
        state[].run_table[right].value().handle.run,
    )


def _fixed_snapshot[
    K: EncodedValue, B: EncodedValue, D: Int, N: Int, H: Int
](
    state: Pointer[FixedState[K, B, D, N, H], MutUnsafeUntrackedOrigin],
    index: Int,
    memory: PreparedMemory,
) raises MemoryError -> WorkflowSnapshot[K, B]:
    return snapshot_record(state[].run_table[index].value(), memory)


def _fixed_definition_less[
    K: EncodedValue, B: EncodedValue, D: Int, N: Int, H: Int
](
    state: Pointer[FixedState[K, B, D, N, H], MutUnsafeUntrackedOrigin],
    left: Int,
    right: Int,
) -> Bool:
    ref first = state[].definitions_table[left].value()
    ref second = state[].definitions_table[right].value()
    if _less(first.identity, second.identity):
        return True
    if _less(second.identity, first.identity):
        return False
    return first.version < second.version


def _fixed_definition[
    K: EncodedValue, B: EncodedValue, D: Int, N: Int, H: Int
](
    state: Pointer[FixedState[K, B, D, N, H], MutUnsafeUntrackedOrigin],
    index: Int,
    memory: PreparedMemory,
) raises MemoryError -> WorkflowRegistration[K, B]:
    ref record = state[].definitions_table[index].value()
    return WorkflowRegistration[K, B](
        record.identity.try_clone(),
        record.version,
        record.compatibility.try_clone(),
    )


def snapshot_all_fixed[
    K: EncodedValue, B: EncodedValue, D: Int, N: Int, H: Int
](
    owner: SharedSlot[FixedState[K, B, D, N, H]],
    mut output: PreparedValues[WorkflowSnapshot[K, B]],
    memory: PreparedMemory,
) raises MemoryError:
    var state = owner._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=state[].gate)):
        var count = 0
        for index in range(N):
            count += Int(Bool(state[].run_table[index]))
        _preflight(output, count)
        var indices = PreparedValues[Int](memory, count)
        for index in range(N):
            if state[].run_table[index]:
                indices.append(index)
        _append[
            WorkflowSnapshot[K, B],
            type_of(state),
            _fixed_run_less[K, B, D, N, H],
            _fixed_snapshot[K, B, D, N, H],
        ](state, indices^, output, memory)


def definitions_fixed[
    K: EncodedValue, B: EncodedValue, D: Int, N: Int, H: Int
](
    owner: SharedSlot[FixedState[K, B, D, N, H]],
    mut output: PreparedValues[WorkflowRegistration[K, B]],
    memory: PreparedMemory,
) raises MemoryError:
    var state = owner._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=state[].gate)):
        var count = 0
        for index in range(D):
            count += Int(Bool(state[].definitions_table[index]))
        _preflight(output, count)
        var indices = PreparedValues[Int](memory, count)
        for index in range(D):
            if state[].definitions_table[index]:
                indices.append(index)
        _append[
            WorkflowRegistration[K, B],
            type_of(state),
            _fixed_definition_less[K, B, D, N, H],
            _fixed_definition[K, B, D, N, H],
        ](state, indices^, output, memory)


def _ordinary_run_less[
    K: EncodedValue, B: EncodedValue
](
    state: Pointer[OrdinaryState[K, B], MutUnsafeUntrackedOrigin],
    left: Int,
    right: Int,
) -> Bool:
    return _less(
        state[].runs.get(left).handle.run, state[].runs.get(right).handle.run
    )


def _ordinary_snapshot[
    K: EncodedValue, B: EncodedValue
](
    state: Pointer[OrdinaryState[K, B], MutUnsafeUntrackedOrigin],
    index: Int,
    memory: PreparedMemory,
) raises MemoryError -> WorkflowSnapshot[K, B]:
    return memory_run_snapshot(state[].runs.get(index), memory)


def _ordinary_definition_less[
    K: EncodedValue, B: EncodedValue
](
    state: Pointer[OrdinaryState[K, B], MutUnsafeUntrackedOrigin],
    left: Int,
    right: Int,
) -> Bool:
    ref first = state[].definitions.get(left)
    ref second = state[].definitions.get(right)
    if _less(first.identity, second.identity):
        return True
    if _less(second.identity, first.identity):
        return False
    return first.version < second.version


def _ordinary_definition[
    K: EncodedValue, B: EncodedValue
](
    state: Pointer[OrdinaryState[K, B], MutUnsafeUntrackedOrigin],
    index: Int,
    memory: PreparedMemory,
) raises MemoryError -> WorkflowRegistration[K, B]:
    ref record = state[].definitions.get(index)
    return WorkflowRegistration[K, B](
        record.identity.try_clone(),
        record.version,
        record.compatibility.try_clone(),
    )


def snapshot_all_ordinary[
    K: EncodedValue, B: EncodedValue
](
    owner: SharedSlot[OrdinaryState[K, B]],
    mut output: PreparedValues[WorkflowSnapshot[K, B]],
    memory: PreparedMemory,
) raises MemoryError:
    var state = owner._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=state[].gate)):
        var count = len(state[].runs)
        _preflight(output, count)
        var indices = PreparedValues[Int](memory, count)
        for index in range(count):
            indices.append(index)
        _append[
            WorkflowSnapshot[K, B],
            type_of(state),
            _ordinary_run_less[K, B],
            _ordinary_snapshot[K, B],
        ](state, indices^, output, memory)


def definitions_ordinary[
    K: EncodedValue, B: EncodedValue
](
    owner: SharedSlot[OrdinaryState[K, B]],
    mut output: PreparedValues[WorkflowRegistration[K, B]],
    memory: PreparedMemory,
) raises MemoryError:
    var state = owner._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=state[].gate)):
        var count = len(state[].definitions)
        _preflight(output, count)
        var indices = PreparedValues[Int](memory, count)
        for index in range(count):
            indices.append(index)
        _append[
            WorkflowRegistration[K, B],
            type_of(state),
            _ordinary_definition_less[K, B],
            _ordinary_definition[K, B],
        ](state, indices^, output, memory)
