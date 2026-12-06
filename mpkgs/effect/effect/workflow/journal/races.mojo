"""Recorded race inspection/publication; caller holds the canonical journal gate."""
from ...core.encoded import EncodedValue
from ...memory.storage import MemoryError
from ..types import (
    StoredRecordedRace as RecordedRace,
    WorkflowError,
    StoredWorkflowStatus as WorkflowStatus,
)
from .state import _State


def inspect_race_now[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](
    state: _State[K, B, D, R, H], run: K, identity: K
) raises WorkflowError -> Optional[RecordedRace[K]]:
    for index in range(R):
        if case .some(ref record) = state.run_table[index]:
            if not record.handle.run.equals(run):
                continue
            for offset in range(H):
                if case .some(ref race) = record.races[offset]:
                    if race.identity.equals(identity):
                        try:
                            return race.try_clone()
                        except error:
                            raise WorkflowError.from_memory(error)
            return None
    raise WorkflowError(WorkflowError.MissingRun)


def record_race_now[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](
    mut state: _State[K, B, D, R, H], run: K, race: RecordedRace[K]
) raises WorkflowError -> RecordedRace[K]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    if (
        race.attempt <= 0
        or race.attempt > Int(UInt32.max)
        or race.identity.byte_length() == 0
        or race.winner.byte_length() == 0
    ):
        raise WorkflowError(WorkflowError.InvalidIdentity)
    for index in range(R):
        if case .some(ref record) = state.run_table[index]:
            if not record.handle.run.equals(run):
                continue
            var vacant = -1
            for offset in range(H):
                if case .some(ref prior) = record.races[offset]:
                    if prior.identity.equals(race.identity):
                        if (
                            not prior.winner.equals(race.winner)
                            or prior.attempt != race.attempt
                        ):
                            raise WorkflowError(WorkflowError.RaceConflict)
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
            var winner_exists = False
            for offset in range(H):
                if case .some(ref activity) = record.activities[offset]:
                    if (
                        activity.identity.equals(race.winner)
                        and activity.attempt == race.attempt
                    ):
                        winner_exists = True
                        break
            if not winner_exists:
                raise WorkflowError(WorkflowError.RaceWinnerMissing)
            if vacant < 0:
                raise WorkflowError.from_memory(MemoryError(MemoryError.NoSlot))
            var id_bytes = race.identity.byte_length()
            var winner_bytes = race.winner.byte_length()
            if (
                id_bytes > state.identity_limit
                or winner_bytes > state.identity_limit
            ):
                raise WorkflowError.from_memory(
                    MemoryError(MemoryError.ValueTooLarge)
                )
            if id_bytes > Int.max - winner_bytes:
                raise WorkflowError.from_memory(
                    MemoryError(MemoryError.ArithmeticOverflow)
                )
            var charge = id_bytes + winner_bytes
            if (
                charge > state.run_limit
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
                var installed = race.try_clone()
                var output = race.try_clone()
                record.races[vacant] = installed^
                record.retained_bytes += charge
                record.revision += 1
                return output^
            except error:
                raise WorkflowError.from_memory(error)
    raise WorkflowError(WorkflowError.MissingRun)
