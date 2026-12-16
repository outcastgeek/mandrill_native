"""Owning cold message-store operations preserve the source one-shot boundary."""
from std.atomic import Atomic
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot, HasMemory
from ..core.computation import Effect, Exit
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .types import (
    HasClusterMessageStore,
    AcceptedRequest,
    MessageAcceptance,
    ClusterAddress,
    ActivationOutcome,
    ClaimOptions,
    PreparedClusterClaims,
    CompletedReply,
)


struct _Call[C: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var claim: Atomic[Int64]
    var value: Optional[Self.C]

    def __init__(out self, var value: Self.C):
        self.claim = Atomic[Int64](0)
        self.value = value^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: CAS admits one owner of the optional payload; all captures
        # remain retained by the graph until their invocation is complete.
        require_owned_capture[Self.C]()


def _apply[
    A: Movable & Deinitable,
    C: Movable & Deinitable,
    R: HasMemory & HasClusterMessageStore,
    apply: def(var C, mut R) thin -> Outcome[A, R.Store.Error],
](capture: SharedSlot[_Call[C]], mut env: R) -> Exit[A, R.Store.Error]:
    # SAFETY: the counted owner keeps the cell alive; successful CAS uniquely
    # owns payload mutation. A losing invocation never reads the payload.
    var cell = capture._unsafe_mut_pointer()
    var expected = Int64(0)
    if not cell[].claim.compare_exchange(expected, 1) or not cell[].value:
        return Exit[A, R.Store.Error].failure(
            FailureReason[R.Store.Error].defected(
                Defect.library(LibraryDefect.SyncCallbackConsumed)
            )
        )
    var request = cell[].value.take()
    var outcome = apply(request^, env)
    try:
        return Exit[A, R.Store.Error].success(outcome^.take())
    except error:
        return Exit[A, R.Store.Error].failure(
            FailureReason[R.Store.Error].expected(error^)
        )


def _once[
    A: Movable & Deinitable,
    C: Movable & Deinitable,
    R: HasMemory & HasClusterMessageStore,
    apply: def(var C, mut R) thin -> Outcome[A, R.Store.Error],
    on_memory: def(MemoryError) thin -> R.Store.Error,
](var request: C, mut construction: PreparedMemory) -> Effect[
    A, R.Store.Error, R
]:
    require_owned_capture[C]()
    try:
        var slot = construction.reserve[_Call[C]]()
        var captured = slot^.initialize(_Call[C](request^)).share()
        return Effect[A, R.Store.Error, R].leaf_reason[
            SharedSlot[_Call[C]], _apply[A, C, R, apply], on_memory
        ](captured^, construction)
    except error:
        return Effect[A, R.Store.Error, R].refused(error^, on_memory)


def _accept[
    R: HasMemory & HasClusterMessageStore
](
    var request: AcceptedRequest[R.Store.Key, R.Store.Bytes], mut env: R
) -> Outcome[MessageAcceptance, R.Store.Error]:
    try:
        return Outcome[MessageAcceptance, R.Store.Error].success(
            env.cluster_message_store().accept_now(request)
        )
    except error:
        return Outcome[MessageAcceptance, R.Store.Error].failure(error^)


def accept[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var request: AcceptedRequest[R.Store.Key, R.Store.Bytes],
    mut construction: PreparedMemory,
) -> Effect[MessageAcceptance, R.Store.Error, R]:
    return _once[
        MessageAcceptance,
        AcceptedRequest[R.Store.Key, R.Store.Bytes],
        R,
        _accept[R],
        on_memory,
    ](request^, construction)


def _activate[
    R: HasMemory & HasClusterMessageStore
](
    var request: Tuple[ClusterAddress[R.Store.Key], R.Store.Key, Int, Int],
    mut env: R,
) -> Outcome[ActivationOutcome[R.Store.Key], R.Store.Error]:
    try:
        return Outcome[ActivationOutcome[R.Store.Key], R.Store.Error].success(
            env.cluster_message_store().activate_now(
                request[0], request[1], request[2], request[3]
            )
        )
    except error:
        return Outcome[ActivationOutcome[R.Store.Key], R.Store.Error].failure(
            error^
        )


def activate[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var address: ClusterAddress[R.Store.Key],
    var activation: R.Store.Key,
    now: Int,
    lease_until: Int,
    mut construction: PreparedMemory,
) -> Effect[ActivationOutcome[R.Store.Key], R.Store.Error, R]:
    return _once[
        ActivationOutcome[R.Store.Key],
        Tuple[ClusterAddress[R.Store.Key], R.Store.Key, Int, Int],
        R,
        _activate[R],
        on_memory,
    ]((address^, activation^, now, lease_until), construction)


def _claim[
    R: HasMemory & HasClusterMessageStore
](var options: ClaimOptions[R.Store.Key], mut env: R) -> Outcome[
    PreparedClusterClaims[R.Store.Key, R.Store.Bytes, R.Store.ClaimCapacity],
    R.Store.Error,
]:
    try:
        return .success(
            env.cluster_message_store().claim_now(
                options.owner, options.now, options.lease_until, options.limit
            )
        )
    except error:
        return .failure(error^)


def claim[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var options: ClaimOptions[R.Store.Key], mut construction: PreparedMemory
) -> Effect[
    PreparedClusterClaims[R.Store.Key, R.Store.Bytes, R.Store.ClaimCapacity],
    R.Store.Error,
    R,
]:
    return _once[
        PreparedClusterClaims[
            R.Store.Key, R.Store.Bytes, R.Store.ClaimCapacity
        ],
        ClaimOptions[R.Store.Key],
        R,
        _claim[R],
        on_memory,
    ](options^, construction)


def _complete[
    R: HasMemory & HasClusterMessageStore
](
    var completion: CompletedReply[R.Store.Key, R.Store.Bytes], mut env: R
) -> Outcome[Bool, R.Store.Error]:
    try:
        return Outcome[Bool, R.Store.Error].success(
            env.cluster_message_store().complete_now(
                completion.token,
                completion.kind,
                completion.payload,
                completion.completed_at,
            )
        )
    except error:
        return Outcome[Bool, R.Store.Error].failure(error^)


def complete[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var completion: CompletedReply[R.Store.Key, R.Store.Bytes],
    mut construction: PreparedMemory,
) -> Effect[Bool, R.Store.Error, R]:
    return _once[
        Bool,
        CompletedReply[R.Store.Key, R.Store.Bytes],
        R,
        _complete[R],
        on_memory,
    ](completion^, construction)
