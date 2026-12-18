"""Atomic volatile queue transitions over a caller-admitted bounded index."""
from std.utils.lock import BlockingSpinLock
from std.utils import Variant
from std.builtin.rebind import rebind_var
from ..cache.index import CacheList
from .queue_types import (
    QueueError,
    PersistedQueueName,
    QueueOwner,
    QueueMessageId,
    QueueMessagePolicy,
    QueueOffer,
    QueueOfferOutcome,
    QueueClaimOptions,
    QueueClaimToken,
    QueueClaim,
    QueueRecord,
    QueueRecordState,
    QueueDeadLetterReason,
    QueueSettlementAction,
)
from .memory import _equal
from .queue_store import PersistedQueueStore, QueueRequest, QueueResponse
from ..runtime.poll import PendingOperation, RunContext
from ..core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    Refusal,
    LibraryDefect,
)
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError
from ..memory.buffer import PreparedValues
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..time.duration import UtcMillis, TimeError
from ..scope.layer import Layer
from ..scope.owner import ScopeOwner


from .queue_capacity import QueueStoreCapacity, MemoryQueueStoreError

comptime _QueueProviderError[
    capacity: Int
] = QueueError if capacity > 0 else MemoryQueueStoreError


def _queue_failure[
    capacity: Int
](error: QueueError) -> FailureReason[_QueueProviderError[capacity]]:
    comptime if capacity > 0:
        return rebind_var[FailureReason[_QueueProviderError[capacity]]](
            FailureReason[QueueError].expected(error)
        )
    else:
        if error.code == QueueError.MemoryRefused:
            return .refused(
                Refusal(error.requested, error.available, 0, error.detail)
            )
        if error.code == QueueError.CapacityExceeded:
            return .expected(MemoryQueueStoreError.capacity_exceeded())
        if error.code == QueueError.SequenceOverflow:
            return .expected(MemoryQueueStoreError.sequence_overflow())
        if error.code == QueueError.GenerationOverflow:
            return .expected(MemoryQueueStoreError.generation_overflow())
        if error.code == QueueError.AttemptOverflow:
            return .expected(MemoryQueueStoreError.attempt_overflow())
        if error.code == QueueError.Time:
            return .expected(
                MemoryQueueStoreError.time(TimeError(error.detail))
            )
        return .expected(MemoryQueueStoreError.inconsistent_state())


struct _QueueState[capacity: Int](Movable, UnsafeAuditedCapture):
    var lock: BlockingSpinLock
    var rows: CacheList[QueueRecord]
    var memory: PreparedMemory
    var limits: QueueStoreCapacity
    var sequence: UInt64
    var generation: UInt64

    def __init__(
        out self, var limits: QueueStoreCapacity, memory: PreparedMemory
    ) raises MemoryError:
        self.lock = BlockingSpinLock()
        self.memory = memory.try_clone()
        self.limits = limits^
        comptime if Self.capacity > 0:
            var rows = CacheList[QueueRecord]()
            rows.ordinary = PreparedValues[QueueRecord](memory, Self.capacity)
            self.rows = rows^
        else:
            self.rows = CacheList[QueueRecord](memory)
        self.sequence = 0
        self.generation = 0

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[QueueRecord]()


@fieldwise_init
struct _Change(Movable):
    var index: Int
    var record: QueueRecord

    def into_parts(deinit self) -> Tuple[Int, QueueRecord]:
        return self.index, self.record^


def _replace(
    mut rows: CacheList[QueueRecord], index: Int, var replacement: QueueRecord
) -> QueueRecord:
    # The gate proves an initialized index; this provider never loans other rows.
    var pointer = rows.ordinary._unsafe_ptr().unsafe_offset(index)
    var previous = pointer.unsafe_take_pointee()
    pointer.unsafe_write(replacement^)
    return previous^


struct _QueueGate[capacity: Int, origin: ImmOrigin](Movable):
    var state: Pointer[_QueueState[Self.capacity], MutUnsafeUntrackedOrigin]
    var owner: ImmPointer[SharedSlot[_QueueState[Self.capacity]], Self.origin]
    var token: Int

    def __init__(
        out self,
        owner: ImmPointer[SharedSlot[_QueueState[Self.capacity]], Self.origin],
    ):
        self.owner = owner
        self.state = owner[]._unsafe_mut_pointer()
        var marker = 0
        self.token = Int(Pointer(to=marker)) | 1
        self.state[].lock.lock(self.token)

    def __deinit__(deinit self):
        _ = self.state[].lock.unlock(self.token)
        _ = self.owner[]._unsafe_index


def _address(
    record: QueueRecord, queue: PersistedQueueName, id: QueueMessageId
) -> Bool:
    return _equal(record.queue.as_bytes(), queue.as_bytes()) and _equal(
        record.id.as_bytes(), id.as_bytes()
    )


def _due(
    record: QueueRecord, queue: PersistedQueueName, now: UtcMillis
) raises QueueError -> Bool:
    if (
        not _equal(record.queue.as_bytes(), queue.as_bytes())
        or record.available_at.value() > now.value()
    ):
        return False
    return record.state.kind() == QueueRecordState.Ready or (
        record.state.kind() == QueueRecordState.Claimed
        and record.state.lease_until().value() <= now.value()
    )


def _copy_record(record: QueueRecord) raises QueueError -> QueueRecord:
    try:
        return record.try_clone()
    except error:
        raise QueueError.memory(error)


@fieldwise_init
struct QueueScanPage(Movable, UnsafeAuditedCapture):
    """Provider result page and cursor for a dead-letter scan."""

    var records: PreparedValues[QueueRecord]
    var next_after: Optional[UInt64]

    def _take_parts(
        deinit self,
    ) -> Tuple[PreparedValues[QueueRecord], Optional[UInt64]]:
        return self.records^, self.next_after.copy()

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[QueueRecord]()


struct MemoryPersistedQueueStore[capacity: Int = 0](
    PersistedQueueStore, UnsafeAuditedCapture
):
    """Process-local logical contracts; no durable-provider marker."""

    comptime Error = _QueueProviderError[Self.capacity]
    comptime Operation = MemoryQueueOperation[Self.capacity]
    var _state: SharedSlot[_QueueState[Self.capacity]]
    comptime Applied = 1
    comptime StaleClaim = 2
    comptime Missing = 3
    comptime NotDeadLetter = 4
    comptime AttemptsExhausted = 5

    def __init__(out self, var state: SharedSlot[_QueueState[Self.capacity]]):
        self._state = state^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[QueueRecord]()

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        comptime assert Self.capacity > 0, (
            "prepare selects an explicit fixed record inventory; use new for"
            " runtime capacity"
        )
        var limits: QueueStoreCapacity
        try:
            limits = QueueStoreCapacity.bounded(Self.capacity)
        except:
            raise MemoryError(MemoryError.InvalidRange)
        return Self(
            memory.reserve[_QueueState[Self.capacity]]()
            .initialize(_QueueState[Self.capacity](limits^, memory))
            .share()
        )

    @staticmethod
    def new(
        var limits: QueueStoreCapacity, controls: PreparedMemory
    ) raises MemoryError -> Self:
        comptime assert Self.capacity == 0, (
            "runtime capacity uses MemoryPersistedQueueStore without a static"
            " inventory"
        )
        return Self(
            controls.reserve[_QueueState[Self.capacity]]()
            .initialize(_QueueState[Self.capacity](limits^, controls))
            .share()
        )

    @staticmethod
    def layer[
        I: Movable & Deinitable,
        E: Movable & Deinitable,
        on_memory: def(MemoryError) thin -> E,
    ](
        limits: QueueStoreCapacity, controls: PreparedMemory
    ) raises MemoryError -> Layer[I, E, Self]:
        comptime assert (
            Self.capacity == 0
        ), "runtime queue layers use the runtime capacity provider"
        comptime Factory = _QueueLayerFactory[Self.capacity]
        return Layer[I, E, Self].make[
            Factory, Factory.build[I, E, on_memory], on_memory
        ](Factory(limits.copy(), controls.try_clone()), controls)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def start(
        self, var request: QueueRequest
    ) raises MemoryError -> Self.Operation:
        return Self.Operation(self._state.try_clone(), request^, False)

    def offer(
        self, var offer: QueueOffer
    ) raises QueueError -> QueueOfferOutcome:
        var queue, id, payload, policy, offered, available = offer^.into_parts()
        if policy.maximum_attempts == 0:
            raise QueueError(QueueError.InvalidPolicy)
        var previous: Optional[QueueRecord] = None
        var gate = _QueueGate(Pointer(to=self._state))
        var index = -1
        for offset in range(len(gate.state[].rows)):
            ref record = gate.state[].rows.get(offset)
            if _address(record, queue, id):
                index = offset
                break
        if index >= 0:
            ref record = gate.state[].rows.get(index)
            var elapsed = (
                record.state.kind() == QueueRecordState.Acknowledged
                and record.state.retained_until().value() <= offered.value()
            )
            if not elapsed:
                if (
                    not _equal(record.payload.as_span(), payload.as_span())
                    or record.policy != policy
                ):
                    return QueueOfferOutcome.conflicting_id()
                return QueueOfferOutcome.duplicate(record.state.disposition())
        else:
            var maximum = gate.state[].limits.maximum()
            if maximum and len(gate.state[].rows) >= maximum.value():
                raise QueueError(QueueError.CapacityExceeded)
        if gate.state[].sequence == UInt64.max:
            raise QueueError(QueueError.SequenceOverflow)
        var next = gate.state[].sequence + 1
        if index < 0:
            try:
                gate.state[].rows.try_reserve_additional(1)
            except error:
                raise QueueError.memory(error)
        var outcome = QueueOfferOutcome.accepted(next)
        var replacement = QueueRecord(
            queue^,
            id^,
            payload^,
            policy,
            next,
            offered,
            available,
            0,
            QueueRecordState.ready(),
        )
        if index >= 0:
            previous = _replace(gate.state[].rows, index, replacement^)
        else:
            gate.state[].rows.push_reserved(replacement^)
        gate.state[].sequence = next
        _ = gate^
        _ = previous^
        return outcome^

    def claim(
        self,
        queue: PersistedQueueName,
        options: QueueClaimOptions,
        output: PreparedMemory,
    ) raises QueueError -> PreparedValues[QueueClaim]:
        if (
            options.limit <= 0
            or options.lease_until.value() <= options.now.value()
        ):
            raise QueueError(QueueError.LeaseNotAfterClaim)
        var gate = _QueueGate(Pointer(to=self._state))
        var possible = 0
        for index in range(len(gate.state[].rows)):
            ref record = gate.state[].rows.get(index)
            if (
                _due(record, queue, options.now)
                and record.attempts < record.policy.maximum_attempts
            ):
                possible += 1
        possible = min(possible, options.limit)
        if UInt64(possible) > UInt64.max - gate.state[].generation:
            raise QueueError(QueueError.GenerationOverflow)
        var claims: PreparedValues[QueueClaim]
        var staged: PreparedValues[_Change]
        var discarded: PreparedValues[QueueRecord]
        var visited: PreparedValues[Bool]
        try:
            claims = PreparedValues[QueueClaim](output, possible)
            staged = PreparedValues[_Change](
                gate.state[].memory, len(gate.state[].rows)
            )
            discarded = PreparedValues[QueueRecord](
                gate.state[].memory, len(gate.state[].rows)
            )
            visited = PreparedValues[Bool](
                gate.state[].memory, len(gate.state[].rows)
            )
            for _ in range(len(gate.state[].rows)):
                visited.append(False)
        except error:
            raise QueueError.memory(error)
        var generation = gate.state[].generation
        for _ in range(len(gate.state[].rows)):
            var selected = -1
            for index in range(len(gate.state[].rows)):
                if visited._unsafe_at(index):
                    continue
                ref record = gate.state[].rows.get(index)
                if not _due(record, queue, options.now):
                    continue
                if selected < 0:
                    selected = index
                else:
                    ref earlier = gate.state[].rows.get(selected)
                    if (
                        record.available_at.value()
                        < earlier.available_at.value()
                        or (
                            record.available_at == earlier.available_at
                            and record.sequence < earlier.sequence
                        )
                    ):
                        selected = index
            if selected < 0:
                break
            visited.mutable_span()[selected] = True
            ref original = gate.state[].rows.get(selected)
            if original.attempts >= original.policy.maximum_attempts:
                var exhausted = _copy_record(original)
                exhausted.state = QueueRecordState.dead_letter(
                    QueueDeadLetterReason.attempts_exhausted()
                )
                try:
                    staged.append(_Change(selected, exhausted^))
                except error:
                    raise QueueError.memory(error)
                continue
            if len(claims) == options.limit:
                continue
            if original.attempts == UInt32.max:
                raise QueueError(QueueError.AttemptOverflow)
            var changed = _copy_record(original)
            generation += 1
            var cloned_queue: PersistedQueueName
            var cloned_id: QueueMessageId
            var cloned_owner: QueueOwner
            try:
                cloned_queue = queue.try_clone()
                cloned_id = original.id.try_clone()
                cloned_owner = options.owner.try_clone()
            except error:
                raise QueueError.memory(error)
            var token = QueueClaimToken(
                cloned_queue^, cloned_id^, cloned_owner^, generation
            )
            try:
                changed.state = QueueRecordState.claimed(
                    token.try_clone(), options.now, options.lease_until
                )
                changed.attempts += 1
                claims.append(
                    QueueClaim(
                        unsafe_token=token^,
                        payload=original.payload.try_clone(),
                        attempt=changed.attempts,
                        offered_at=original.offered_at,
                        available_at=original.available_at,
                        claimed_at=options.now,
                        lease_until=options.lease_until,
                    )
                )
                staged.append(_Change(selected, changed^))
            except error:
                raise QueueError.memory(error)
        # All retained outputs and scratch are admitted before committing any row.
        while len(staged):
            var selected_change = staged.pop()
            var change = selected_change.take()
            var index, replacement = change^.into_parts()
            discarded._unsafe_append_reserved(
                _replace(gate.state[].rows, index, replacement^)
            )
        gate.state[].generation = generation
        _ = gate^
        _ = discarded^
        return claims^

    def settle(
        self, token: QueueClaimToken, var action: QueueSettlementAction
    ) raises QueueError -> Int:
        var gate = _QueueGate(Pointer(to=self._state))
        var index = -1
        for offset in range(len(gate.state[].rows)):
            if _address(gate.state[].rows.get(offset), token.queue, token.id):
                index = offset
                break
        if index < 0:
            return Self.Missing
        ref record = gate.state[].rows.get(index)
        if record.state.kind() != QueueRecordState.Claimed:
            return Self.StaleClaim
        ref current = record.state.token()
        if (
            current.generation != token.generation
            or not _equal(current.owner.as_bytes(), token.owner.as_bytes())
            or action.at().value() < record.state.claimed_at().value()
            or action.at().value() >= record.state.lease_until().value()
        ):
            return Self.StaleClaim
        var next: QueueRecordState
        var action_kind = action.kind()
        var action_at = action.at()
        var next_available: Optional[UtcMillis] = None
        if action_kind == QueueSettlementAction.Acknowledge:
            var retained: UtcMillis
            try:
                retained = action_at.checked_add(
                    record.policy.acknowledged_retention
                )
            except error:
                raise QueueError(QueueError.Time, error.code)
            next = QueueRecordState.acknowledged(retained)
        elif action_kind == QueueSettlementAction.Retry:
            var available = action.available_at()
            if available.value() < action_at.value():
                raise QueueError(QueueError.RetryBeforeSettlement)
            next_available = available
            next = QueueRecordState.ready()
        elif action_kind == QueueSettlementAction.DeadLetter:
            next = QueueRecordState.dead_letter(action^.take_reason())
        else:
            raise QueueError(QueueError.InvalidPolicy)
        var removed = gate.state[].rows.remove(index)
        var changed = removed.take()
        var discarded = changed.state^
        changed.state = next^
        if next_available:
            changed.available_at = next_available.value()
        gate.state[].rows.push_reserved(changed^)
        _ = gate^
        _ = discarded^
        return Self.Applied

    def inspect(
        self, queue: PersistedQueueName, id: QueueMessageId
    ) raises QueueError -> Optional[QueueRecord]:
        var gate = _QueueGate(Pointer(to=self._state))
        for index in range(len(gate.state[].rows)):
            ref record = gate.state[].rows.get(index)
            if _address(record, queue, id):
                var copied = _copy_record(record)
                _ = gate^
                return copied^
        return None

    def dead_letters(
        self,
        queue: PersistedQueueName,
        after: UInt64,
        limit: Int,
        output: PreparedMemory,
    ) raises QueueError -> QueueScanPage:
        if limit <= 0:
            raise QueueError(QueueError.InvalidPolicy)
        var gate = _QueueGate(Pointer(to=self._state))
        var records: PreparedValues[QueueRecord]
        try:
            records = PreparedValues[QueueRecord](
                output, min(limit, len(gate.state[].rows))
            )
        except error:
            raise QueueError.memory(error)
        var cursor = after
        while len(records) < limit:
            var selected = -1
            for index in range(len(gate.state[].rows)):
                ref record = gate.state[].rows.get(index)
                if (
                    record.state.kind() != QueueRecordState.DeadLetter
                    or record.sequence <= cursor
                    or not _equal(record.queue.as_bytes(), queue.as_bytes())
                ):
                    continue
                if selected < 0:
                    selected = index
                elif record.sequence < gate.state[].rows.get(selected).sequence:
                    selected = index
            if selected < 0:
                break
            ref original = gate.state[].rows.get(selected)
            cursor = original.sequence
            var copied = _copy_record(original)
            try:
                records.append(copied^)
            except error:
                raise QueueError.memory(error)
        _ = gate^
        var next: Optional[UInt64] = None
        if len(records):
            next = cursor
        return QueueScanPage(records^, next.copy())

    def requeue(
        self,
        queue: PersistedQueueName,
        id: QueueMessageId,
        now: UtcMillis,
        available_at: UtcMillis,
        *,
        reset_attempts: Bool,
    ) raises QueueError -> Int:
        if available_at.value() < now.value():
            raise QueueError(QueueError.RetryBeforeSettlement)
        var gate = _QueueGate(Pointer(to=self._state))
        for index in range(len(gate.state[].rows)):
            ref record = gate.state[].rows.get(index)
            if not _address(record, queue, id):
                continue
            if record.state.kind() != QueueRecordState.DeadLetter:
                return Self.NotDeadLetter
            if (
                not reset_attempts
                and record.attempts >= record.policy.maximum_attempts
            ):
                return Self.AttemptsExhausted
            var removed = gate.state[].rows.remove(index)
            var changed = removed.take()
            var discarded = changed.state^
            changed.state = QueueRecordState.ready()
            if reset_attempts:
                changed.attempts = 0
            changed.available_at = available_at
            gate.state[].rows.push_reserved(changed^)
            _ = gate^
            _ = discarded^
            return Self.Applied
        return Self.Missing

    def cleanup(
        self, queue: PersistedQueueName, now: UtcMillis
    ) raises QueueError -> Int:
        var gate = _QueueGate(Pointer(to=self._state))
        var count = 0
        for index in range(len(gate.state[].rows)):
            ref record = gate.state[].rows.get(index)
            if (
                record.state.kind() == QueueRecordState.Acknowledged
                and record.state.retained_until().value() <= now.value()
                and _equal(record.queue.as_bytes(), queue.as_bytes())
            ):
                count += 1
        var discarded: PreparedValues[QueueRecord]
        try:
            discarded = PreparedValues[QueueRecord](gate.state[].memory, count)
        except error:
            raise QueueError.memory(error)
        for index in range(len(gate.state[].rows) - 1, -1, -1):
            ref record = gate.state[].rows.get(index)
            if (
                record.state.kind() == QueueRecordState.Acknowledged
                and record.state.retained_until().value() <= now.value()
                and _equal(record.queue.as_bytes(), queue.as_bytes())
            ):
                var removed = gate.state[].rows.remove(index)
                discarded._unsafe_append_reserved(removed.take())
        _ = gate^
        _ = discarded^
        return count


@fieldwise_init
struct MemoryQueueOperation[capacity: Int](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = QueueResponse
    comptime E = FailureReason[_QueueProviderError[Self.capacity]]
    var state: Optional[SharedSlot[_QueueState[Self.capacity]]]
    var request: Optional[QueueRequest]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[QueueRequest]()
        require_owned_capture[QueueRecord]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[QueueResponse, Self.E]]:
        if self.done:
            return None
        self.done = True
        if context.interrupted():
            return Outcome[QueueResponse, Self.E].failure(Self.E.interrupted())
        if not self.state or not self.request:
            return Outcome[QueueResponse, Self.E].failure(
                _queue_failure[Self.capacity](
                    QueueError(QueueError.InconsistentState)
                )
            )
        var store = MemoryPersistedQueueStore[Self.capacity](self.state.take())
        var input = self.request.take()
        var result = QueueResponse(input.kind)
        try:
            if input.kind == QueueRequest.Offer and input.offer_value:
                result.offered = store.offer(input.offer_value.take())
            elif (
                input.kind == QueueRequest.Claim
                and input.queue
                and input.options
                and input.output
            ):
                result.claims = store.claim(
                    input.queue.value(),
                    input.options.value(),
                    input.output.value(),
                )
            elif (
                input.kind == QueueRequest.Settle
                and input.token
                and input.action
            ):
                result.settlement = store.settle(
                    input.token.value(), input.action.take()
                )
            elif (
                input.kind == QueueRequest.Inspect and input.queue and input.id
            ):
                result.record = store.inspect(
                    input.queue.value(), input.id.value()
                )
            elif (
                input.kind == QueueRequest.DeadLetters
                and input.queue
                and input.output
            ):
                var scan = store.dead_letters(
                    input.queue.value(),
                    input.after,
                    input.limit,
                    input.output.value(),
                )
                var records, next_after = scan^._take_parts()
                result.records = records^
                result.next_after = next_after.copy()
            elif (
                input.kind == QueueRequest.Requeue and input.queue and input.id
            ):
                result.settlement = store.requeue(
                    input.queue.value(),
                    input.id.value(),
                    input.now,
                    input.available_at,
                    reset_attempts=input.reset_attempts,
                )
            elif input.kind == QueueRequest.Cleanup and input.queue:
                result.count = store.cleanup(input.queue.value(), input.now)
            else:
                return Outcome[QueueResponse, Self.E].failure(
                    _queue_failure[Self.capacity](
                        QueueError(QueueError.InconsistentState)
                    )
                )
            return Outcome[QueueResponse, Self.E].success(result^)
        except error:
            return Outcome[QueueResponse, Self.E].failure(
                _queue_failure[Self.capacity](error)
            )


@fieldwise_init
struct _QueueLayerFactory[capacity: Int](Movable, UnsafeAuditedCapture):
    var limits: QueueStoreCapacity
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()

    @staticmethod
    def build[
        I: Movable & Deinitable,
        E: Movable & Deinitable,
        on_memory: def(MemoryError) thin -> E,
    ](factory: Self, mut scope: ScopeOwner[E], mut input: I) -> Outcome[
        MemoryPersistedQueueStore[Self.capacity], E
    ]:
        try:
            return .success(
                MemoryPersistedQueueStore[Self.capacity].new(
                    factory.limits.copy(), factory.controls
                )
            )
        except error:
            return .failure(on_memory(error))


# Compatibility name for the provider page, distinct from the scan request.
comptime QueueScan = QueueScanPage
