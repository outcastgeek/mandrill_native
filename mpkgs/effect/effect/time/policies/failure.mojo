"""Shared preadmitted cleanup reporting for ordinary and prepared scheduling."""
from ...core.computation import Exit
from ...memory.storage import Reservation
from ...core.outcome import (
    CleanupRecord,
    CleanupFailure,
    ReadyCleanup,
    Defect,
    FailureReason,
    Finalization,
    PrimaryOutcome,
)


def _decision_failure[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    var previous: Exit[A, E],
    var admitted: Reservation[CleanupRecord[E]],
    var defect: Defect,
) -> Exit[A, E]:
    var ready = ReadyCleanup[E](admitted^, CleanupFailure[E].defect(defect^))
    var primary: PrimaryOutcome[E]
    try:
        var value = previous^.take()
        _ = value^
        primary = PrimaryOutcome[E].succeeded()
    except reason:
        try:
            primary = reason^.into_primary()
        except existing:
            existing.append_cleanup(ready^)
            return Exit[A, E].failure(
                FailureReason[E].finalization_failed(existing^)
            )
    return Exit[A, E].failure(
        FailureReason[E].finalization_failed(Finalization[E](primary^, ready^))
    )
