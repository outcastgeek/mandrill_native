"""Compensation journal transitions; caller holds the canonical state gate."""
from ...core.encoded import EncodedValue
from ...memory.storage import MemoryError
from ..types import (
    WorkflowError,
    StoredWorkflowStatus as WorkflowStatus,
    CompensationState,
    StoredRecordedCompensation as RecordedCompensation,
    EncodedWorkflowOutcome,
)
from .state import _State


def register_compensation_now[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](
    mut state: _State[K, B, D, R, H], run: K, identity: K, order: Int
) raises WorkflowError -> RecordedCompensation[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    if order <= 0 or order > Int(UInt32.max) or identity.byte_length() == 0:
        raise WorkflowError(WorkflowError.InvalidIdentity)
    for index in range(R):
        if case .some(ref record) = state.run_table[index]:
            if not record.handle.run.equals(run):
                continue
            var vacant = -1
            for offset in range(H):
                if case .some(ref prior) = record.compensations[offset]:
                    if prior.identity.equals(identity):
                        if prior.order != order:
                            raise WorkflowError(
                                WorkflowError.CompensationConflict
                            )
                        try:
                            return prior.try_clone()
                        except error:
                            raise WorkflowError.from_memory(error)
                elif vacant < 0:
                    vacant = offset
            if (
                record.status == WorkflowStatus.Completed
                or record.status == WorkflowStatus.Cancelled
                or record.status == WorkflowStatus.Abandoned
            ):
                raise WorkflowError(WorkflowError.TerminalRun)
            for offset in range(H):
                if case .some(ref prior) = record.compensations[offset]:
                    if prior.order == order:
                        raise WorkflowError(WorkflowError.CompensationConflict)
            if vacant < 0:
                raise WorkflowError.from_memory(MemoryError(MemoryError.NoSlot))
            var charge = identity.byte_length()
            if (
                charge > state.identity_limit
                or charge > state.run_limit
                or record.retained_bytes > state.run_limit - charge
            ):
                raise WorkflowError.from_memory(
                    MemoryError(MemoryError.ValueTooLarge)
                )
            if record.revision == UInt64.max:
                raise WorkflowError.from_memory(
                    MemoryError(MemoryError.ArithmeticOverflow)
                )
            try:
                var installed = RecordedCompensation[K, B](
                    identity.try_clone(), order, CompensationState[B].pending()
                )
                var output = installed.try_clone()
                record.compensations[vacant] = installed^
                record.retained_bytes += charge
                record.revision += 1
                return output^
            except error:
                raise WorkflowError.from_memory(error)
    raise WorkflowError(WorkflowError.MissingRun)


def finish_compensation_now[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](
    mut state: _State[K, B, D, R, H],
    run: K,
    identity: K,
    outcome: EncodedWorkflowOutcome[B],
) raises WorkflowError -> RecordedCompensation[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    if (
        outcome.kind != EncodedWorkflowOutcome[B].Succeeded
        and outcome.kind != EncodedWorkflowOutcome[B].Failed
    ):
        raise WorkflowError(WorkflowError.InvalidTransition)
    for index in range(R):
        if case .some(ref record) = state.run_table[index]:
            if not record.handle.run.equals(run):
                continue
            for offset in range(H):
                if case .some(ref prior) = record.compensations[offset]:
                    if not prior.identity.equals(identity):
                        continue
                    if prior.state.outcome():
                        if not prior.state.outcome().value().equals(outcome):
                            raise WorkflowError(
                                WorkflowError.CompensationConflict
                            )
                        try:
                            return prior.try_clone()
                        except error:
                            raise WorkflowError.from_memory(error)
                    var charge = outcome.payload.byte_length()
                    if (
                        charge > state.payload_limit
                        or charge > state.run_limit
                        or record.retained_bytes > state.run_limit - charge
                    ):
                        raise WorkflowError.from_memory(
                            MemoryError(MemoryError.ValueTooLarge)
                        )
                    if record.revision == UInt64.max:
                        raise WorkflowError.from_memory(
                            MemoryError(MemoryError.ArithmeticOverflow)
                        )
                    try:
                        var installed = RecordedCompensation[K, B](
                            prior.identity.try_clone(),
                            prior.order,
                            CompensationState[B].completed(outcome.try_clone()),
                        )
                        var output = installed.try_clone()
                        record.compensations[offset] = installed^
                        record.retained_bytes += charge
                        record.revision += 1
                        return output^
                    except error:
                        raise WorkflowError.from_memory(error)
            raise WorkflowError(WorkflowError.CompensationConflict)
    raise WorkflowError(WorkflowError.MissingRun)
