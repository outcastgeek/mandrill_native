"""Owning persisted-queue operations and R-selected asynchronous providers."""
from .queue_types import (
    QueueError,
    QueueOffer,
    QueueOfferOutcome,
    PersistedQueueName,
    QueueMessageId,
    QueueClaimOptions,
    QueueClaimToken,
    QueueSettlementAction,
    QueueClaim,
    QueueRecord,
)
from ..memory.storage import PreparedMemory, MemoryError
from ..memory.buffer import PreparedValues
from ..time.duration import UtcMillis
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory
from ..core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    Refusal,
    LibraryDefect,
)
from ..runtime.poll import PendingOperation, RunContext
from std.builtin.rebind import rebind_var


struct QueueRequest(Movable, UnsafeAuditedCapture):
    comptime Offer = 1
    comptime Claim = 2
    comptime Settle = 3
    comptime Inspect = 4
    comptime DeadLetters = 5
    comptime Requeue = 6
    comptime Cleanup = 7
    var kind: Int
    var offer_value: Optional[QueueOffer]
    var queue: Optional[PersistedQueueName]
    var id: Optional[QueueMessageId]
    var options: Optional[QueueClaimOptions]
    var token: Optional[QueueClaimToken]
    var action: Optional[QueueSettlementAction]
    var output: Optional[PreparedMemory]
    var now: UtcMillis
    var available_at: UtcMillis
    var after: UInt64
    var limit: Int
    var reset_attempts: Bool

    def __init__(out self, kind: Int):
        self.kind = kind
        self.offer_value = None
        self.queue = None
        self.id = None
        self.options = None
        self.token = None
        self.action = None
        self.output = None
        self.now = UtcMillis(0)
        self.available_at = UtcMillis(0)
        self.after = 0
        self.limit = 0
        self.reset_attempts = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[QueueOffer]()
        require_owned_capture[QueueClaimOptions]()
        require_owned_capture[QueueClaimToken]()
        require_owned_capture[QueueSettlementAction]()
        require_owned_capture[PreparedMemory]()

    @staticmethod
    def offer(var value: QueueOffer) -> Self:
        var result = Self(Self.Offer)
        result.offer_value = value^
        return result^

    @staticmethod
    def claim(
        var queue: PersistedQueueName,
        var options: QueueClaimOptions,
        var output: PreparedMemory,
    ) -> Self:
        var result = Self(Self.Claim)
        result.queue = queue^
        result.options = options^
        result.output = output^
        return result^

    @staticmethod
    def settle(
        var token: QueueClaimToken, var action: QueueSettlementAction
    ) -> Self:
        var result = Self(Self.Settle)
        result.token = token^
        result.action = action^
        return result^

    @staticmethod
    def inspect(var queue: PersistedQueueName, var id: QueueMessageId) -> Self:
        var result = Self(Self.Inspect)
        result.queue = queue^
        result.id = id^
        return result^

    @staticmethod
    def dead_letters(
        var queue: PersistedQueueName,
        after: UInt64,
        limit: Int,
        var output: PreparedMemory,
    ) -> Self:
        var result = Self(Self.DeadLetters)
        result.queue = queue^
        result.after = after
        result.limit = limit
        result.output = output^
        return result^

    @staticmethod
    def requeue(
        var queue: PersistedQueueName,
        var id: QueueMessageId,
        now: UtcMillis,
        available_at: UtcMillis,
        *,
        reset_attempts: Bool,
    ) -> Self:
        var result = Self(Self.Requeue)
        result.queue = queue^
        result.id = id^
        result.now = now
        result.available_at = available_at
        result.reset_attempts = reset_attempts
        return result^

    @staticmethod
    def cleanup(var queue: PersistedQueueName, now: UtcMillis) -> Self:
        var result = Self(Self.Cleanup)
        result.queue = queue^
        result.now = now
        return result^


struct QueueResponse(Movable, UnsafeAuditedCapture):
    var kind: Int
    var offered: Optional[QueueOfferOutcome]
    var claims: Optional[PreparedValues[QueueClaim]]
    var record: Optional[QueueRecord]
    var records: Optional[PreparedValues[QueueRecord]]
    var next_after: Optional[UInt64]
    var settlement: Int
    var count: Int

    def __init__(out self, kind: Int):
        self.kind = kind
        self.offered = None
        self.claims = None
        self.record = None
        self.records = None
        self.next_after = None
        self.settlement = 0
        self.count = 0

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[QueueClaim]()
        require_owned_capture[QueueRecord]()


trait PersistedQueueStore(Movable):
    comptime Error: Movable & Deinitable
    comptime Operation: PendingOperation

    def start(
        self, var request: QueueRequest
    ) raises MemoryError -> Self.Operation:
        ...


trait DurablePersistedQueueStore(PersistedQueueStore):
    """External provider warrants persisted claims/records survive its recovery boundary.
    """

    pass


trait HasPersistedQueueStore(Movable):
    comptime QueueStore: PersistedQueueStore

    def persisted_queue_store(ref self) -> ref[self] Self.QueueStore:
        ...


@fieldwise_init
struct _QueueCall[S: PersistedQueueStore](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = QueueResponse
    comptime E = FailureReason[Self.S.Error]
    var operation: Optional[Self.S.Operation]
    var initial: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.S.Operation.A == QueueResponse
        ), "provider response must match"
        comptime assert (
            Self.S.Operation.E == FailureReason[Self.S.Error]
        ), "provider error must match"
        require_owned_capture[Self.S.Operation]()
        require_owned_capture[Self.S.Error]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if case .some(ref operation) = self.operation:
            operation.request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        comptime assert (
            Self.S.Operation.A == QueueResponse
        ), "provider response must match"
        comptime assert (
            Self.S.Operation.E == FailureReason[Self.S.Error]
        ), "provider error must match"
        if case .some(ref operation) = self.operation:
            return rebind_var[Self.E](operation.settle_driver_loss())
        return self.driver_lost()

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        comptime assert (
            Self.S.Operation.A == QueueResponse
        ), "provider response must match"
        comptime assert (
            Self.S.Operation.E == FailureReason[Self.S.Error]
        ), "provider error must match"
        if case .some(ref operation) = self.operation:
            return rebind_var[Outcome[Self.A, Self.E]](
                operation.settle_driver_loss_outcome()
            )
        if self.initial:
            return .failure(self.initial.take())
        return .failure(self.driver_lost())

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[QueueResponse, Self.E]]:
        comptime assert (
            Self.S.Operation.A == QueueResponse
        ), "provider response must match"
        comptime assert (
            Self.S.Operation.E == FailureReason[Self.S.Error]
        ), "provider error must match"
        if self.initial:
            return Outcome[QueueResponse, Self.E].failure(self.initial.take())
        if case .some(ref operation) = self.operation:
            return rebind_var[Optional[Outcome[QueueResponse, Self.E]]](
                operation.poll(context)
            )
        return None


def _start_queue[
    C: Movable & Deinitable,
    R: HasMemory & HasPersistedQueueStore,
    request: def(C, mut R) thin -> Outcome[QueueRequest, R.QueueStore.Error],
](capture: C, mut env: R,) -> _QueueCall[R.QueueStore]:
    var made = request(capture, env)
    var input: QueueRequest
    try:
        input = made^.take()
    except error:
        return _QueueCall[R.QueueStore](
            None, FailureReason[R.QueueStore.Error].expected(error^)
        )
    try:
        return _QueueCall[R.QueueStore](
            env.persisted_queue_store().start(input^), None
        )
    except error:
        return _QueueCall[R.QueueStore](
            None,
            FailureReason[R.QueueStore.Error].refused(
                Refusal(error.requested, error.available, 0, error.code)
            ),
        )


def queue_call[
    C: Movable & Deinitable,
    R: HasMemory & HasPersistedQueueStore,
    request: def(C, mut R) thin -> Outcome[QueueRequest, R.QueueStore.Error],
    on_memory: def(MemoryError) thin -> R.QueueStore.Error,
](
    var capture: C,
    mut construction: PreparedMemory,
) -> Effect[
    QueueResponse, R.QueueStore.Error, R
]:
    comptime assert (
        R.QueueStore.Operation.A == QueueResponse
    ), "queue response must match"
    comptime assert (
        R.QueueStore.Operation.E == FailureReason[R.QueueStore.Error]
    ), "queue error must match backend"
    require_owned_capture[R.QueueStore.Operation]()
    return Effect[QueueResponse, R.QueueStore.Error, R].pending_reason[
        C, _QueueCall[R.QueueStore], _start_queue[C, R, request], on_memory
    ](capture^, construction)
