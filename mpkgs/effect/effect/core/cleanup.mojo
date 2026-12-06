"""Configured prepared cleanup projection, retaining source custody without allocation."""
from .outcome import (
    FailureReason,
    PrimaryOutcome,
    Finalization,
    CleanupFailure,
    CleanupCustody,
    ReadyCleanup,
    Defect,
    LibraryDefect,
    Refusal,
    ProviderFailure,
)


def _overflow(defect: Defect) -> Optional[LibraryDefect]:
    var kind = defect.kind()
    if (
        kind.reason
        and kind.reason.value().code() == LibraryDefect.CleanupOverflow.code()
    ):
        return kind.reason
    return None


def _retain_cleanup_suffix[
    E: Movable & Deinitable
](var reason: FailureReason[E], retained: Int) -> FailureReason[E]:
    """Keep first + retained ordinary suffix failures, merging overflow summaries.

    The caller validates retained >=0. Existing source cells carry all selected
    values; one omitted/summary cell carries the final exact overflow marker.
    No mapper runs here and no destination admission is needed.
    """
    var details: Finalization[E]
    try:
        var primary = reason^.into_primary()
        # An input FailureReason cannot contain PrimaryOutcome.Succeeded.
        var base = primary^.into_reason()
        return base.take()
    except finalized:
        details = finalized^
    var primary, source = details^._take_parts()
    var selected = CleanupCustody[E]()
    var first = source.pop_ready()
    selected.append(first.take())
    var count = 0
    var omitted = UInt(0)
    var saturated = False
    var summary: Optional[ReadyCleanup[E]] = None
    while source.count():
        var next = source.pop_ready()
        var ready = next.take()
        ref failure = ready._unsafe_owner.value()._unsafe_failure.value()
        var previous = failure.visit(
            lambda (value: E) -> Optional[LibraryDefect]: None,
            _overflow,
            lambda () -> Optional[LibraryDefect]: None,
            lambda (value: Refusal) -> Optional[LibraryDefect]: None,
            lambda (value: ProviderFailure) -> Optional[LibraryDefect]: None,
        )
        if not previous and count < retained:
            selected.append(ready^)
            count += 1
            continue
        var additional = UInt(1)
        if previous:
            additional = previous.value().omitted
            saturated = saturated or previous.value().saturated
        if additional > UInt.max - omitted:
            omitted = UInt.max
            saturated = True
        else:
            omitted += additional
        if not summary:
            summary = ready^
        # Other excluded cells retire here, outside metadata gates.
    if summary:
        var cell = summary.take()._take_owner()
        cell.value()._unsafe_failure = CleanupFailure[E].defect(
            Defect.library(LibraryDefect.cleanup_overflow(omitted, saturated))
        )
        selected.append(ReadyCleanup[E](initialized_owner=cell^))
    return FailureReason[E].finalization_failed(
        Finalization[E](primary=primary^, transferred_cleanups=selected^)
    )
