"""Checked public catalog projections over the canonical raw catalog append."""
from std.utils import Variant
from ..core.encoded import EncodedValue
from ..core.identity import _ErasedIdentity
from ..memory.storage import PreparedMemory, MemoryError
from ..memory.buffer import PreparedValues
from .types import WorkflowError, StoredWorkflowRegistration as RawRegistration
from .history import StoredWorkflowSnapshot as RawSnapshot
from .typed import WorkflowRegistration
from .snapshot import WorkflowSnapshot
from .catalog import _preflight


def snapshot_all[
    B: EncodedValue
](
    var raw: PreparedValues[RawSnapshot[_ErasedIdentity, B]],
    mut output: PreparedValues[WorkflowSnapshot[B]],
    memory: PreparedMemory,
) raises Variant[WorkflowError, MemoryError]:
    # The existing provider performs its locked capacity preflight and ordered
    # full-history materialization. Nothing reaches the caller until every role
    # projection and every selected-memory allocation has succeeded.
    _preflight(output, len(raw))
    var staged = PreparedValues[WorkflowSnapshot[B]](memory, len(raw))
    while case .some(var value) = raw.pop_front():
        staged._unsafe_append_reserved(
            WorkflowSnapshot[B].project(value^, memory)
        )
    while case .some(var value) = staged.pop_front():
        output._unsafe_append_reserved(value^)


def definitions[
    B: EncodedValue
](
    var raw: PreparedValues[RawRegistration[_ErasedIdentity, B]],
    mut output: PreparedValues[WorkflowRegistration[B]],
    memory: PreparedMemory,
) raises Variant[WorkflowError, MemoryError]:
    _preflight(output, len(raw))
    var staged = PreparedValues[WorkflowRegistration[B]](memory, len(raw))
    while case .some(var value) = raw.pop_front():
        staged._unsafe_append_reserved(
            WorkflowRegistration[B]._from_raw(value^)
        )
    while case .some(var value) = staged.pop_front():
        output._unsafe_append_reserved(value^)
