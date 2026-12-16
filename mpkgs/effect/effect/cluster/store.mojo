"""Prepared volatile acceptance and activation/claim fencing on one locked state."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.encoded import EncodedValue
from ..time.duration import UtcMillis
from .types import (
    ClusterError,
    ClusterAddress,
    ClusterOwner,
    ActivationLease,
    ActivationOutcome,
    AcceptancePolicy,
    AcceptedRequest,
    MessageDisposition,
    MessageAcceptance,
    ClaimToken,
    PreparedClusterClaim,
    PreparedClusterClaims,
    ClusterMessageStore,
    SavedChunk,
    SavedReply,
    ObserverCursor,
    StoreObservation,
    ChunkSequence,
    StoreMutation,
)
from .activation_table import (
    ActivationTable,
    PreparedClusterActivationCapacity,
    ClusterActivationStore,
    ActivationStatus,
    ActivationOutcome as ActivationDecision,
    PassivationOutcome,
)


@fieldwise_init
struct _Message[K: EncodedValue, B: EncodedValue, chunks: Int, observers: Int](
    Movable
):
    var request: AcceptedRequest[Self.K, Self.B]
    var order: UInt64
    var disposition: Int
    var attempts: UInt32
    var token: Optional[ClaimToken[Self.K]]
    var reply: Optional[Self.B]
    var reply_kind: Int
    var retained_until: Int
    var completed_at: Int
    var chunk_table: Array[Optional[SavedChunk[Self.B]], Self.chunks]
    var chunk_count: Int
    var observer_table: Array[Optional[ObserverCursor[Self.K]], Self.observers]

    def acknowledged(self) -> Bool:
        for index in range(Self.observers):
            if case .some(ref cursor) = self.observer_table[index]:
                if not cursor.reply_acknowledged:
                    return False
        return True


struct _State[
    K: EncodedValue,
    B: EncodedValue,
    records: Int,
    addresses: Int,
    chunks: Int,
    observers: Int,
](Movable):
    var gate: BlockingSpinLock
    var messages: Array[
        Optional[_Message[Self.K, Self.B, Self.chunks, Self.observers]],
        Self.records,
    ]
    var activations: ActivationTable[Self.K]
    var next_order: UInt64
    var next_claim: UInt64
    var identity_limit: Int
    var payload_limit: Int

    def __init__(
        out self,
        identity_limit: Int,
        payload_limit: Int,
        var activations: ActivationTable[Self.K],
    ):
        self.gate = BlockingSpinLock()
        self.messages = Array[
            Optional[_Message[Self.K, Self.B, Self.chunks, Self.observers]],
            Self.records,
        ]()
        self.activations = activations^
        self.next_order = UInt64(1)
        self.next_claim = UInt64(1)
        self.identity_limit = identity_limit
        self.payload_limit = payload_limit


struct PreparedClusterStore[
    K: EncodedValue,
    B: EncodedValue,
    records: Int,
    addresses: Int,
    chunks: Int = records,
    observers: Int = records,
](ClusterActivationStore, ClusterMessageStore, UnsafeAuditedCapture):
    """Volatile message authority with remembered ownership generations.

    Accepted payloads and delivered replies retain their prepared byte owners.
    The store makes no physical durability or distributed-membership promise.
    """

    comptime Error = ClusterError
    comptime Key = Self.K
    comptime Bytes = Self.B
    comptime ClaimCapacity = Self.records
    comptime ChunkCapacity = Self.chunks
    comptime ObserverCapacity = Self.observers
    var _state: SharedSlot[
        _State[
            Self.K,
            Self.B,
            Self.records,
            Self.addresses,
            Self.chunks,
            Self.observers,
        ]
    ]

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[
            _State[
                Self.K,
                Self.B,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
            ]
        ],
    ):
        self._state = unsafe_state^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: prepare installs the complete locked state and counted owner.
        require_owned_capture[Self.K]()
        require_owned_capture[Self.B]()

    @staticmethod
    def prepare(
        memory: PreparedMemory, identity_limit: Int, payload_limit: Int
    ) raises MemoryError -> Self:
        comptime assert (
            Self.records > 0
            and Self.addresses > 0
            and Self.chunks > 0
            and Self.observers > 0
        ), "cluster capacities must be positive"
        if identity_limit <= 0 or payload_limit < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var activations = ActivationTable[Self.K].prepare(
            memory,
            PreparedClusterActivationCapacity(
                UInt(Self.addresses), UInt(identity_limit)
            ),
        )
        var slot = memory.reserve[
            _State[
                Self.K,
                Self.B,
                Self.records,
                Self.addresses,
                Self.chunks,
                Self.observers,
            ]
        ]()
        return Self(
            unsafe_state=slot
            ^.initialize(
                _State[
                    Self.K,
                    Self.B,
                    Self.records,
                    Self.addresses,
                    Self.chunks,
                    Self.observers,
                ](identity_limit, payload_limit, activations^)
            ).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._state.try_clone())

    def activation_acquire_now(
        self,
        address: ClusterAddress[Self.K],
        activation: Self.K,
        now: Int,
        lease_until: Int,
    ) raises ClusterError -> ActivationDecision[Self.K]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var recoverable = UInt(0)
            for index in range(Self.records):
                if case .some(ref message) = state[].messages[index]:
                    if (
                        message.request.address.equals(address)
                        and message.disposition == MessageDisposition.Claimed
                    ):
                        recoverable += 1
            return state[].activations.activate(
                address, activation, now, lease_until, recoverable
            )

    def activate_now(
        self,
        address: ClusterAddress[Self.K],
        activation: Self.K,
        now: Int,
        lease_until: Int,
    ) raises ClusterError -> ActivationOutcome[Self.K]:
        var result = self.activation_acquire_now(
            address, activation, now, lease_until
        )
        var kind = 0 if result.is_activated() else (
            1 if result.is_already_active() else 2
        )
        var recoverable = result.recoverable_claims().or_else(UInt(0))
        return ActivationOutcome[Self.K](
            kind, result^.take_lease(), Int(recoverable)
        )

    def activation_renew_now(
        self, owner: ClusterOwner[Self.K], now: Int, lease_until: Int
    ) raises ClusterError -> ActivationLease[Self.K]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return state[].activations.renew(owner, now, lease_until)

    def renew_now(
        self, owner: ClusterOwner[Self.K], now: Int, lease_until: Int
    ) raises ClusterError -> ActivationLease[Self.K]:
        return self.activation_renew_now(owner, now, lease_until)

    def accept_now(
        self, request: AcceptedRequest[Self.K, Self.B]
    ) raises ClusterError -> MessageAcceptance:
        # SAFETY: compare, retained byte admission and publication share the gate.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if request.policy.maximum_attempts.value() == 0 or (
                request.policy.payload_conflict.value()
                != AcceptancePolicy.Reject
                and request.policy.payload_conflict.value()
                != AcceptancePolicy.ReportExisting
            ):
                raise ClusterError(ClusterError.CapacityExceeded)
            var slot = -1
            for index in range(Self.records):
                if case .some(ref prior) = state[].messages[index]:
                    if prior.request.address.equals(
                        request.address
                    ) and prior.request.identity.equals(request.identity):
                        if (
                            prior.disposition == MessageDisposition.Completed
                            and request.accepted_at >= prior.retained_until
                            and prior.acknowledged()
                        ):
                            slot = index
                            break
                        if prior.request.same_payload(request):
                            return MessageAcceptance(
                                MessageAcceptance.Duplicate,
                                prior.order,
                                prior.disposition,
                            )
                        if (
                            request.policy.payload_conflict.value()
                            == AcceptancePolicy.ReportExisting
                        ):
                            return MessageAcceptance(
                                MessageAcceptance.PayloadConflict,
                                prior.order,
                                prior.disposition,
                            )
                        raise ClusterError(ClusterError.PayloadConflict)
                elif slot < 0:
                    slot = index
            if slot < 0:
                raise ClusterError(ClusterError.CapacityExceeded)
            if state[].next_order == 0:
                raise ClusterError(ClusterError.SequenceExhausted)
            if (
                request.payload.byte_length() < 0
                or request.payload.byte_length() > state[].payload_limit
            ):
                raise ClusterError(ClusterError.CapacityExceeded)
            if case .some(ref key) = request.idempotency_key:
                if (
                    key.byte_length() < 0
                    or key.byte_length() > state[].payload_limit
                ):
                    raise ClusterError(ClusterError.CapacityExceeded)
            var remaining = state[].identity_limit
            for length in [
                request.address.entity_type.byte_length(),
                request.address.entity.byte_length(),
                request.address.shard.byte_length(),
                request.identity.byte_length(),
            ]:
                if length < 0 or length > remaining:
                    raise ClusterError(ClusterError.CapacityExceeded)
                remaining -= length
            try:
                var owned = request.try_clone()
                var order = state[].next_order
                state[].messages[slot] = _Message[
                    Self.K, Self.B, Self.chunks, Self.observers
                ](
                    owned^,
                    order,
                    MessageDisposition.Pending,
                    0,
                    None,
                    None,
                    0,
                    0,
                    0,
                    Array[Optional[SavedChunk[Self.B]], Self.chunks](),
                    0,
                    Array[Optional[ObserverCursor[Self.K]], Self.observers](),
                )
                state[].next_order = order + 1 if order < UInt64.max else 0
                return MessageAcceptance(0, order, MessageDisposition.Pending)
            except error:
                raise ClusterError.from_memory(error)

    def claim_now(
        self,
        owner: ClusterOwner[Self.K],
        now: Int,
        lease_until: Int,
        limit: Int,
    ) raises ClusterError -> PreparedClusterClaims[
        Self.K, Self.B, Self.records
    ]:
        if lease_until <= now:
            raise ClusterError(ClusterError.LeaseNotAfterClaim)
        if limit <= 0 or limit > Self.records:
            raise ClusterError(ClusterError.CapacityExceeded)
        # SAFETY: all payload/token retentions are staged before any mutation.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var valid_owner = False
            for index in range(len(state[].activations.statuses)):
                ref activation = state[].activations.statuses._unsafe_at(index)
                if (
                    activation.phase.is_active()
                    and activation.lease.owner.equals(owner)
                    and now < activation.lease.lease_until
                ):
                    if lease_until > activation.lease.lease_until:
                        raise ClusterError(ClusterError.ActivationLeaseExpired)
                    valid_owner = True
                    break
            if not valid_owner:
                raise ClusterError(ClusterError.WrongOwner)
            var staged = Array[
                Optional[
                    Tuple[
                        PreparedClusterClaim[Self.K, Self.B], ClaimToken[Self.K]
                    ]
                ],
                Self.records,
            ]()
            var dead = Array[Bool, Self.records]()
            var selected = 0
            var generation = state[].next_claim
            for index in range(Self.records):
                if selected == limit:
                    break
                if case .some(ref record) = state[].messages[index]:
                    if not record.request.address.equals(owner.address):
                        continue
                    var candidate = (
                        record.disposition == MessageDisposition.Pending
                    )
                    if record.disposition == MessageDisposition.Claimed:
                        candidate = (
                            not record.token.value().owner.equals(owner)
                            or now >= record.token.value().lease_until
                        )
                    if not candidate:
                        continue
                    selected += 1
                    if (
                        record.attempts
                        >= record.request.policy.maximum_attempts.value()
                    ):
                        dead[index] = True
                        continue
                    if generation == 0:
                        raise ClusterError(
                            ClusterError.ClaimGenerationExhausted
                        )
                    try:
                        var token = ClaimToken(
                            owner.address.try_clone(),
                            record.request.identity.try_clone(),
                            owner.try_clone(),
                            generation,
                            record.attempts + 1,
                            lease_until,
                        )
                        var installed = token.try_clone()
                        var claim = PreparedClusterClaim(
                            token^,
                            record.request.payload.try_clone(),
                            record.request.accepted_at,
                        )
                        staged[index] = (claim^, installed^)
                    except error:
                        raise ClusterError.from_memory(error)
                    generation = (
                        generation + 1 if generation < UInt64.max else 0
                    )
            var output = PreparedClusterClaims[Self.K, Self.B, Self.records]()
            for index in range(Self.records):
                if dead[index]:
                    state[].messages[
                        index
                    ].value().disposition = MessageDisposition.DeadLetter
                elif staged[index]:
                    var claim, installed = staged[index].take()
                    ref record = state[].messages[index].value()
                    record.attempts = installed.attempt
                    record.disposition = MessageDisposition.Claimed
                    record.token = installed^
                    output.entries[output.length] = claim^
                    output.length += 1
            state[].next_claim = generation
            return output^

    def complete_now(
        self, token: ClaimToken[Self.K], kind: Int, payload: Self.B, now: Int
    ) raises ClusterError -> Bool:
        if kind < 0 or kind > 3:
            raise ClusterError(ClusterError.ReplyConflict)
        # SAFETY: the gate covers current-owner fencing and completion commit.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var valid_owner = False
            for index in range(len(state[].activations.statuses)):
                ref activation = state[].activations.statuses._unsafe_at(index)
                valid_owner = valid_owner or (
                    activation.phase.is_active()
                    and activation.lease.owner.equals(token.owner)
                    and now < activation.lease.lease_until
                )
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if not record.request.address.equals(
                        token.address
                    ) or not record.request.identity.equals(token.request):
                        continue
                    if record.disposition == MessageDisposition.Completed:
                        if (
                            record.token.value().equals(token)
                            and record.reply_kind == kind
                            and record.reply.value().equals(payload)
                        ):
                            return False
                        raise ClusterError(ClusterError.ReplyConflict)
                    if not valid_owner:
                        raise ClusterError(ClusterError.WrongOwner)
                    if (
                        record.disposition != MessageDisposition.Claimed
                        or not record.token.value().equals(token)
                        or now >= token.lease_until
                    ):
                        raise ClusterError(ClusterError.StaleClaim)
                    var retention = record.request.policy.dedup_retention
                    if retention < record.request.policy.reply_retention:
                        retention = record.request.policy.reply_retention
                    var retained_until: Int
                    try:
                        retained_until = Int(
                            UtcMillis(Int64(now)).checked_add(retention).value()
                        )
                    except error:
                        raise ClusterError(ClusterError.RetentionOverflow)
                    if (
                        payload.byte_length() < 0
                        or payload.byte_length() > state[].payload_limit
                    ):
                        raise ClusterError(ClusterError.CapacityExceeded)
                    try:
                        var owned = payload.try_clone()
                        record.reply = owned^
                        record.reply_kind = kind
                        record.retained_until = retained_until
                        record.completed_at = now
                        record.disposition = MessageDisposition.Completed
                        return True
                    except error:
                        raise ClusterError.from_memory(error)
            if not valid_owner:
                raise ClusterError(ClusterError.WrongOwner)
            raise ClusterError(ClusterError.MissingRequest)

    def save_chunk_now(
        self, token: ClaimToken[Self.K], chunk: SavedChunk[Self.B], now: Int
    ) raises ClusterError -> StoreMutation:
        # SAFETY: the gate holds the owner and claim fences through publication.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var valid_owner = False
            for index in range(len(state[].activations.statuses)):
                ref activation = state[].activations.statuses._unsafe_at(index)
                valid_owner = valid_owner or (
                    activation.phase.is_active()
                    and activation.lease.owner.equals(token.owner)
                    and now < activation.lease.lease_until
                )
            if not valid_owner:
                raise ClusterError(ClusterError.WrongOwner)
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if not record.request.address.equals(
                        token.address
                    ) or not record.request.identity.equals(token.request):
                        continue
                    if record.disposition == MessageDisposition.Completed:
                        raise ClusterError(ClusterError.AlreadyCompleted)
                    if (
                        record.disposition != MessageDisposition.Claimed
                        or not record.token.value().equals(token)
                        or now >= token.lease_until
                    ):
                        raise ClusterError(ClusterError.StaleClaim)
                    var sequence = chunk.sequence.value()
                    if sequence <= UInt64(record.chunk_count):
                        var offset = Int(sequence) - 1
                        if (
                            record.chunk_table[offset]
                            .value()
                            .payload.equals(chunk.payload)
                        ):
                            return StoreMutation(False)
                        raise ClusterError(ClusterError.ChunkConflict)
                    if sequence != UInt64(record.chunk_count) + 1:
                        raise ClusterError(ClusterError.ChunkGap)
                    if record.chunk_count == Self.chunks:
                        raise ClusterError(ClusterError.CapacityExceeded)
                    if (
                        chunk.payload.byte_length() < 0
                        or chunk.payload.byte_length() > state[].payload_limit
                    ):
                        raise ClusterError(ClusterError.CapacityExceeded)
                    try:
                        var retained = chunk.try_clone()
                        record.chunk_table[record.chunk_count] = retained^
                        record.chunk_count += 1
                        return StoreMutation(True)
                    except error:
                        raise ClusterError.from_memory(error)
            raise ClusterError(ClusterError.MissingRequest)

    def observe_now(
        self,
        address: ClusterAddress[Self.K],
        request: Self.K,
        observer: Self.K,
        after: Optional[ChunkSequence],
    ) raises ClusterError -> StoreObservation[Self.B, Self.chunks]:
        # SAFETY: output and cursor owners are staged before observer publication.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if not record.request.address.equals(
                        address
                    ) or not record.request.identity.equals(request):
                        continue
                    var vacant = -1
                    var exists = False
                    for offset in range(Self.observers):
                        if case .some(ref cursor) = record.observer_table[
                            offset
                        ]:
                            exists = exists or cursor.identity.equals(observer)
                        elif vacant < 0:
                            vacant = offset
                    if not exists:
                        if (
                            vacant < 0
                            or observer.byte_length() < 0
                            or observer.byte_length() > state[].identity_limit
                        ):
                            raise ClusterError(ClusterError.CapacityExceeded)
                    var chunks = Array[
                        Optional[SavedChunk[Self.B]], Self.chunks
                    ]()
                    var count = 0
                    var reply: Optional[SavedReply[Self.B]] = None
                    try:
                        for offset in range(record.chunk_count):
                            ref chunk = record.chunk_table[offset].value()
                            if (
                                after
                                and chunk.sequence.value()
                                <= after.value().value()
                            ):
                                continue
                            chunks[count] = chunk.try_clone()
                            count += 1
                        if record.disposition == MessageDisposition.Completed:
                            reply = SavedReply(
                                record.reply_kind,
                                record.reply.value().try_clone(),
                            )
                        var cursor: Optional[ObserverCursor[Self.K]] = None
                        if not exists:
                            cursor = ObserverCursor(
                                observer.try_clone(), None, False
                            )
                        var result = StoreObservation[Self.B, Self.chunks](
                            chunks^, count, reply^, record.disposition
                        )
                        if not exists:
                            record.observer_table[vacant] = cursor^
                        return result^
                    except error:
                        raise ClusterError.from_memory(error)
            raise ClusterError(ClusterError.MissingRequest)

    def acknowledge_chunk_now(
        self,
        address: ClusterAddress[Self.K],
        request: Self.K,
        observer: Self.K,
        sequence: ChunkSequence,
    ) raises ClusterError -> StoreMutation:
        # SAFETY: cursor validation and monotonic update are serialized.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if not record.request.address.equals(
                        address
                    ) or not record.request.identity.equals(request):
                        continue
                    if sequence.value() > UInt64(record.chunk_count):
                        raise ClusterError(ClusterError.InvalidAcknowledgement)
                    for offset in range(Self.observers):
                        if case .some(ref cursor) = record.observer_table[
                            offset
                        ]:
                            if not cursor.identity.equals(observer):
                                continue
                            if (
                                cursor.last_acknowledged
                                and sequence.value()
                                <= cursor.last_acknowledged.value().value()
                            ):
                                return StoreMutation(False)
                            cursor.last_acknowledged = sequence
                            return StoreMutation(True)
                    raise ClusterError(ClusterError.InvalidAcknowledgement)
            raise ClusterError(ClusterError.MissingRequest)

    def acknowledge_reply_now(
        self, address: ClusterAddress[Self.K], request: Self.K, observer: Self.K
    ) raises ClusterError -> StoreMutation:
        # SAFETY: terminal state, chunk cursor and reply acknowledgement share a gate.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if not record.request.address.equals(
                        address
                    ) or not record.request.identity.equals(request):
                        continue
                    if record.disposition != MessageDisposition.Completed:
                        raise ClusterError(ClusterError.InvalidAcknowledgement)
                    for offset in range(Self.observers):
                        if case .some(ref cursor) = record.observer_table[
                            offset
                        ]:
                            if not cursor.identity.equals(observer):
                                continue
                            if record.chunk_count > 0 and (
                                not cursor.last_acknowledged
                                or cursor.last_acknowledged.value().value()
                                < UInt64(record.chunk_count)
                            ):
                                raise ClusterError(
                                    ClusterError.InvalidAcknowledgement
                                )
                            if cursor.reply_acknowledged:
                                return StoreMutation(False)
                            cursor.reply_acknowledged = True
                            return StoreMutation(True)
                    raise ClusterError(ClusterError.InvalidAcknowledgement)
            raise ClusterError(ClusterError.MissingRequest)

    def detach_observer_now(
        self, address: ClusterAddress[Self.K], request: Self.K, observer: Self.K
    ) raises ClusterError -> Bool:
        # SAFETY: removing one cursor destroys exactly its retained owner under the gate.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if not record.request.address.equals(
                        address
                    ) or not record.request.identity.equals(request):
                        continue
                    for offset in range(Self.observers):
                        if case .some(ref cursor) = record.observer_table[
                            offset
                        ]:
                            if cursor.identity.equals(observer):
                                record.observer_table[offset] = None
                                return True
                    return False
            raise ClusterError(ClusterError.MissingRequest)

    def cleanup_now(self, now: Int) raises ClusterError -> Int:
        # SAFETY: only expired, fully acknowledged terminal records are reclaimed.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var removed = 0
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if (
                        record.disposition == MessageDisposition.Completed
                        and now >= record.retained_until
                        and record.acknowledged()
                    ):
                        state[].messages[index] = None
                        removed += 1
            return removed

    def inspect_reply_now(
        self, address: ClusterAddress[Self.K], request: Self.K
    ) raises ClusterError -> Optional[Self.B]:
        # SAFETY: payload owner is retained while holding the message gate.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if record.request.address.equals(
                        address
                    ) and record.request.identity.equals(request):
                        if case .some(ref reply) = record.reply:
                            try:
                                return reply.try_clone()
                            except error:
                                raise ClusterError.from_memory(error)
                        return None
            raise ClusterError(ClusterError.MissingRequest)

    def activation_passivate_now(
        self, owner: ClusterOwner[Self.K], now: Int
    ) raises ClusterError -> PassivationOutcome:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var outstanding = UInt(0)
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if (
                        record.request.address.equals(owner.address)
                        and record.disposition == MessageDisposition.Claimed
                    ):
                        ref token = record.token.value()
                        if (
                            token.owner.equals(owner)
                            and now < token.lease_until
                        ):
                            outstanding += 1
            return state[].activations.passivate(owner, now, outstanding)

    def passivate_now(
        self, owner: ClusterOwner[Self.K], now: Int
    ) raises ClusterError -> Int:
        var result = self.activation_passivate_now(owner, now)
        if result.is_already_passivated():
            return -1
        return Int(result.outstanding_claims().or_else(UInt(0)))

    def activation_abandon_now(
        self, owner: ClusterOwner[Self.K], now: Int
    ) raises ClusterError -> Bool:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return state[].activations.abandon(owner, now)

    def abandon_now(
        self, owner: ClusterOwner[Self.K], now: Int
    ) raises ClusterError -> Bool:
        return self.activation_abandon_now(owner, now)

    def activation_inspect_now(
        self, address: ClusterAddress[Self.K]
    ) raises ClusterError -> Optional[ActivationStatus[Self.K]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return state[].activations.inspect(address)

    def inspect_activation_now(
        self, address: ClusterAddress[Self.K]
    ) raises ClusterError -> Optional[ActivationLease[Self.K]]:
        var result = self.activation_inspect_now(address)
        if not result:
            return None
        var status = result.take()
        var lease, phase = status^.into_parts()
        _ = phase^
        return lease^
