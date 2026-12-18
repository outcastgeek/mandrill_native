"""Clone actual canonical demand; refusal moves existing source custody."""
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..core.computation import Exit
from ..core.outcome import FailureReason, Outcome
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
)
from ._request_roles import RequestResolverError
from ._request_index import _PendingEntry
from .request_mapping import RuntimeErrorMapTarget


@fieldwise_init
struct _ObservationSource[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var entry: SharedSlot[_PendingEntry[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def reason(
        source: Pointer[UInt8, MutUnsafeUntrackedOrigin]
    ) -> Optional[Pointer[UInt8, ImmUnsafeUntrackedOrigin]]:
        # This descriptor is installed only with this exact initialized source.
        # Entry's completion is first-write and has no consuming reader exposed
        # by the resolver. The retained entry keeps its canonical exit alive.
        var owner = source.unsafe_bitcast[Self]()
        ref cell = owner[].entry.value().completion._unsafe_state.value()
        if not cell.outcome:
            return None
        comptime Reason = FailureReason[RequestResolverError[Self.E]]
        comptime Result = Optional[Pointer[UInt8, ImmUnsafeUntrackedOrigin]]
        return cell.outcome.value().visit(
            lambda (value: SharedSlot[Self.A]) -> Result: None,
            lambda (reason: Reason) -> Result: Pointer[
                UInt8, ImmUnsafeUntrackedOrigin
            ](unsafe_from_address=Int(Pointer(to=reason))),
        )


def _clone_entry_outcome[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    var entry: SharedSlot[_PendingEntry[A, E]],
    memory: PreparedMemory,
    var source: Reservation[_ObservationSource[A, E]],
    var prepared: Optional[
        RuntimeErrorMapTarget[RequestResolverError[E]]
    ] = None,
) -> Exit[SharedSlot[A], RequestResolverError[E]]:
    """Called after publication with one invocation's already-admitted entry.

    The source reservation precedes loader work. Target cleanup demand is the
    complete actual source count, rather than a compile-time/configured bound.
    No new ownership is acquired after a refusal: the existing entry alias is
    transferred into the diagnostic owner.
    """
    require_owned_capture[A]()
    require_owned_capture[E]()
    comptime Error = RequestResolverError[E]
    comptime Cloned = Outcome[Exit[SharedSlot[A], Error], MemoryError]

    def success(value: SharedSlot[A]) -> Cloned:
        try:
            return Cloned.success(
                Exit[SharedSlot[A], Error].success(value.try_clone())
            )
        except error:
            return Cloned.failure(error^)

    def failure(reason: FailureReason[Error]) {memory, mut prepared} -> Cloned:
        try:
            var target: RuntimeErrorMapTarget[Error]
            if prepared:
                target = prepared.take()
            else:
                target = RuntimeErrorMapTarget[Error](
                    memory, reason.cleanup_count()
                )
            var cloned = reason.try_clone_target_with[
                RuntimeErrorMapTarget[Error]
            ](
                lambda (
                    value: Error
                ) raises MemoryError -> Error: value.try_clone(),
                target,
            )
            return Cloned.success(Exit[SharedSlot[A], Error].failure(cloned^))
        except error:
            return Cloned.failure(error^)

    ref state = entry.value().completion._unsafe_state.value()
    if not state.outcome:
        return Exit[SharedSlot[A], Error].failure(
            FailureReason[Error].expected(Error.uncompleted())
        )
    var observed = state.outcome.value().visit(success, failure)
    try:
        return observed^.take()
    except refusal:
        var retained = (
            source^.initialize(_ObservationSource[A, E](entry^)).erase().share()
        )
        return Exit[SharedSlot[A], Error].failure(
            FailureReason[Error].expected(
                Error._memory_with_source(
                    refusal^, retained^, _ObservationSource[A, E].reason
                )
            )
        )
