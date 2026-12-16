"""Selected payload and observation inventories on the canonical store authority."""
from std.sys import size_of
from std.utils.lock import BlockingScopedLock
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    MemoryError,
    SlotPool,
    PoolLease,
    _checked_mul,
    _checked_add,
    _aligned,
)
from ...encoding.bytes import PreparedBytePool, ByteBuffer
from ...core.encoded import EncodedValue, EncodedBytes
from ..types import (
    PreparedClusterClaims as _OrdinaryClaims,
    PreparedClusterClaim as _OrdinaryClaim,
    ClusterHistory,
    ClusterOwner,
    ActivationOutcome,
)
from .claims import PreparedClusterClaims
from ...memory.storage import Reservation
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..types import ClusterMessageStore
from ..store import PreparedClusterStore, _Message
from ..types import (
    ClusterAddress,
    ClusterError,
    AcceptedRequest,
    AcceptancePolicy,
    MessageAcceptance,
    MessageDisposition,
    ObserverCursor,
    SavedChunk,
    SavedReply,
    StoreObservation,
    ChunkSequence,
    ClaimOptions,
    ClaimToken,
    StoreCompletion,
    StoreMutation,
    ReplyKind,
)
from ...memory.buffer import PreparedValues
from ...core.outcome import Outcome
from ...time.duration import UtcMillis
from .claims import PreparedClusterClaim, PreparedClusterClaims
from .snapshots import (
    PreparedClusterStoreCapacity,
    PreparedClusterSnapshotMemory,
)
from .payload import (
    PreparedClusterStoreError,
    PreparedAcceptedRequest,
    PreparedClusterPayloadReservation,
    PreparedClusterObservation,
    PreparedClusterObservationRow,
)


struct _Payloads:
    pass


struct _Bytes:
    pass


struct _Observations:
    pass


@fieldwise_init
struct MemoryClusterMessageStore[
    K: EncodedValue,
    records: Int,
    addresses: Int,
    chunks: Int = records,
    observers: Int = records,
](ClusterMessageStore, UnsafeAuditedCapture):
    """Prepared storage; no ordinary constructor or physical durability claim.
    """

    comptime Error = PreparedClusterStoreError
    comptime Key = Self.K
    comptime Bytes = EncodedBytes
    comptime ClaimCapacity = Self.records
    comptime ChunkCapacity = Self.chunks
    comptime ObserverCapacity = Self.observers
    comptime Base = PreparedClusterStore[
        Self.K,
        EncodedBytes,
        Self.records,
        Self.addresses,
        Self.chunks,
        Self.observers,
    ]
    comptime Observation = PreparedClusterObservation[Self.chunks]
    var base: Self.Base
    var payloads: PreparedBytePool
    var observations: SlotPool[PreparedClusterObservationRow[Self.chunks]]
    var controls: PreparedMemory
    var observer_identity_limit: Int
    var snapshots: Optional[
        PreparedClusterSnapshotMemory[Self.K, Self.chunks, Self.observers]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    @staticmethod
    def storage_bytes(
        payloads: Int, bytes_per_payload: Int, observation_slots: Int
    ) raises MemoryError -> Int:
        if payloads < 1 or observation_slots < 1 or bytes_per_payload < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var total = PreparedMemory.storage_bytes(0, 0)
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_Bytes](payloads, bytes_per_payload).storage_bytes(),
        )
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_Payloads](
                payloads, size_of[ByteBuffer]()
            ).storage_bytes(),
        )
        return _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_Observations](
                observation_slots,
                size_of[PreparedClusterObservationRow[Self.chunks]](),
            ).storage_bytes(),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        controls: PreparedMemory,
        identity_bytes_per_record: Int,
        identity_bytes_per_observer: Int,
        payloads: Int,
        bytes_per_payload: Int,
        observation_slots: Int,
    ) raises MemoryError -> Self:
        if (
            payloads < 1
            or observation_slots < 1
            or identity_bytes_per_observer < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        _ = Self.storage_bytes(payloads, bytes_per_payload, observation_slots)
        var base = Self.Base.prepare(
            controls, identity_bytes_per_record, bytes_per_payload
        )
        var bytes_region = plan.partition(
            Partition[_Bytes](payloads, bytes_per_payload)
        )
        var backing = bytes_region.select(RegionKey[_Bytes]()).try_clone()
        var buffers = PreparedBytePool(
            plan.partition(
                Partition[_Payloads](payloads, size_of[ByteBuffer]())
            ),
            backing,
            controls,
            bytes_per_payload,
        )

        def initialize(
            index: Int,
        ) raises MemoryError -> PreparedClusterObservationRow[Self.chunks]:
            return PreparedClusterObservationRow[Self.chunks]()

        var observations = plan.partition(
            Partition[_Observations](
                observation_slots,
                size_of[PreparedClusterObservationRow[Self.chunks]](),
            )
        ).prepare_pool[PreparedClusterObservationRow[Self.chunks]](initialize)
        return Self(
            base^,
            buffers^,
            observations^,
            controls.try_clone(),
            identity_bytes_per_observer,
            None,
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        controls: PreparedMemory,
        capacity: PreparedClusterStoreCapacity,
    ) raises MemoryError -> Self:
        capacity.validate()
        if (
            capacity.records != Self.records
            or capacity.chunks_per_record != Self.chunks
            or capacity.observers_per_record != Self.observers
            or capacity.activation.addresses() != UInt(Self.addresses)
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var result = Self.prepare(
            plan,
            controls,
            capacity.identity_bytes_per_record,
            capacity.identity_bytes_per_observer,
            capacity.payloads,
            capacity.bytes_per_payload,
            _checked_mul(capacity.snapshots, capacity.records_per_page),
        )
        result.snapshots = PreparedClusterSnapshotMemory[
            Self.K, Self.chunks, Self.observers
        ].prepare(plan, capacity)
        return result^

    def try_clone(self) raises MemoryError -> Self:
        var snapshots: Optional[
            PreparedClusterSnapshotMemory[Self.K, Self.chunks, Self.observers]
        ] = None
        if self.snapshots:
            snapshots = self.snapshots.value().try_clone()
        return Self(
            self.base.try_clone(),
            self.payloads.try_clone(),
            self.observations.try_clone(),
            self.controls.try_clone(),
            self.observer_identity_limit,
            snapshots^,
        )

    def reserve_prepared_payload(
        self,
    ) raises MemoryError -> PreparedClusterPayloadReservation:
        var bytes = self.payloads.checkout()
        var owner = self.base._state.try_clone().erase()
        return PreparedClusterPayloadReservation.new(
            bytes^,
            owner^,
            Int(self.base._state._unsafe_mut_pointer()),
            self.controls,
        )

    def accept_prepared_now(
        self,
        info: PreparedAcceptedRequest[Self.K],
        var payload: PreparedClusterPayloadReservation,
    ) raises Self.Error -> MessageAcceptance:
        if payload.store_identity() != Int(
            self.base._state._unsafe_mut_pointer()
        ):
            raise Self.Error.memory(MemoryError(MemoryError.InvalidRange))
        var source = _PayloadSource(
            Span[mut=False, UInt8, origin_of(self)](), Optional(payload^)
        )
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return self._accept_prepared_locked(
                info.address,
                info.identity,
                info.idempotency_key,
                info.accepted_at,
                info.policy,
                source^,
            )

    def _accept_prepared_locked[
        origin: ImmOrigin
    ](
        self,
        address: ClusterAddress[Self.K],
        identity: Self.K,
        key: Optional[EncodedBytes],
        accepted_at: Int,
        policy: AcceptancePolicy,
        var source: _PayloadSource[origin],
    ) raises Self.Error -> MessageAcceptance:
        var state = self.base._state._unsafe_mut_pointer()
        var slot = -1
        for index in range(Self.records):
            if case .some(ref prior) = state[].messages[index]:
                if not prior.request.address.equals(
                    address
                ) or not prior.request.identity.equals(identity):
                    continue
                if (
                    prior.disposition == MessageDisposition.Completed
                    and accepted_at >= prior.retained_until
                    and prior.acknowledged()
                ):
                    slot = index
                    break
                var same = (
                    prior.request.policy.equals(policy)
                    and source.matches(prior.request.payload)
                    and Bool(prior.request.idempotency_key) == Bool(key)
                )
                if same and key:
                    same = prior.request.idempotency_key.value().equals(
                        key.value()
                    )
                if same:
                    return MessageAcceptance(
                        MessageAcceptance.Duplicate,
                        prior.order,
                        prior.disposition,
                    )
                if (
                    policy.payload_conflict.value()
                    == AcceptancePolicy.ReportExisting
                ):
                    return MessageAcceptance(
                        MessageAcceptance.PayloadConflict,
                        prior.order,
                        prior.disposition,
                    )
                raise Self.Error.store(
                    ClusterError(ClusterError.PayloadConflict)
                )
            elif slot < 0:
                slot = index
        if slot < 0:
            raise Self.Error.store(ClusterError(ClusterError.CapacityExceeded))
        if state[].next_order == 0:
            raise Self.Error.store(ClusterError(ClusterError.SequenceExhausted))
        var remaining = state[].identity_limit
        for length in [
            address.entity_type.byte_length(),
            address.entity.byte_length(),
            address.shard.byte_length(),
            identity.byte_length(),
        ]:
            if length < 0 or length > remaining:
                raise Self.Error.store(
                    ClusterError(ClusterError.CapacityExceeded)
                )
            remaining -= length
        try:
            var retained_payload = source^.retain(self)
            var retained_key: Optional[EncodedBytes] = None
            if key:
                var retained = self.reserve_prepared_payload()
                retained.extend(key.value().as_span())
                retained_key = retained^.into_encoded()
            var request = AcceptedRequest(
                address.try_clone(),
                identity.try_clone(),
                retained_payload^,
                retained_key^,
                accepted_at,
                policy,
            )
            var order = state[].next_order
            state[].messages[slot] = _Message[
                Self.K, EncodedBytes, Self.chunks, Self.observers
            ](
                request^,
                order,
                MessageDisposition.Pending,
                0,
                None,
                None,
                0,
                0,
                0,
                Array[Optional[SavedChunk[EncodedBytes]], Self.chunks](),
                0,
                Array[Optional[ObserverCursor[Self.K]], Self.observers](),
            )
            state[].next_order = order + 1 if order < UInt64.max else 0
            return MessageAcceptance(
                MessageAcceptance.Accepted, order, MessageDisposition.Pending
            )
        except error:
            raise Self.Error.memory(error)

    def observe_prepared_now(
        self,
        address: ClusterAddress[Self.K],
        request: Self.K,
        observer: Self.K,
        after: Optional[ChunkSequence],
    ) raises Self.Error -> Self.Observation:
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if not record.request.address.equals(
                        address
                    ) or not record.request.identity.equals(request):
                        continue
                    var row: PoolLease[
                        PreparedClusterObservationRow[Self.chunks]
                    ]
                    var chunks = Array[
                        Optional[SavedChunk[EncodedBytes]], Self.chunks
                    ]()
                    var count = 0
                    var reply: Optional[SavedReply[EncodedBytes]] = None
                    try:
                        row = self.observations.try_checkout()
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
                    except error:
                        raise Self.Error.memory(error)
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
                            or observer.byte_length()
                            > self.observer_identity_limit
                        ):
                            raise Self.Error.store(
                                ClusterError(ClusterError.CapacityExceeded)
                            )
                        try:
                            var cursor = ObserverCursor(
                                observer.try_clone(), None, False
                            )
                            state[].messages[index].value().observer_table[
                                vacant
                            ] = (cursor^)
                        except error:
                            raise Self.Error.memory(error)
                    row.value().value = StoreObservation(
                        chunks^, count, reply^, record.disposition
                    )
                    return Self.Observation(row^)
            raise Self.Error.store(ClusterError(ClusterError.MissingRequest))

    def _check_claim_locked(
        self, options: ClaimOptions[Self.K]
    ) raises Self.Error:
        if options.lease_until <= options.now:
            raise Self.Error.store(
                ClusterError(ClusterError.LeaseNotAfterClaim)
            )
        var state = self.base._state._unsafe_mut_pointer()
        for index in range(len(state[].activations.statuses)):
            ref activation = state[].activations.statuses._unsafe_at(index)
            if (
                activation.phase.is_active()
                and activation.lease.owner.equals(options.owner)
                and options.now < activation.lease.lease_until
            ):
                if options.lease_until > activation.lease.lease_until:
                    raise Self.Error.store(
                        ClusterError(ClusterError.ActivationLeaseExpired)
                    )
                return
        raise Self.Error.store(ClusterError(ClusterError.WrongOwner))

    def check_prepared_claim_options(
        self, options: ClaimOptions[Self.K]
    ) raises Self.Error:
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            self._check_claim_locked(options)

    def claim_prepared_now(
        self, options: ClaimOptions[Self.K]
    ) raises Self.Error -> PreparedClusterClaims[Self.K]:
        var claims, _ = self._claim_projected[
            NoneType, NoneType, _no_projection[Self.K]
        ](options, None)
        return claims^

    def claim_one_projected_now[
        C: Movable & Deinitable,
        P: Movable & Deinitable,
        project: def(mut C, ClaimToken[Self.K]) thin -> Outcome[
            P, PreparedClusterStoreError
        ],
    ](
        self, options: ClaimOptions[Self.K], var capture: C
    ) raises Self.Error -> Tuple[PreparedClusterClaims[Self.K], Optional[P]]:
        if options.limit != 1:
            raise Self.Error.store(ClusterError(ClusterError.CapacityExceeded))
        return self._claim_projected[C, P, project](options, capture^)

    def _claim_projected[
        C: Movable & Deinitable,
        P: Movable & Deinitable,
        project: def(mut C, ClaimToken[Self.K]) thin -> Outcome[
            P, PreparedClusterStoreError
        ],
    ](
        self, options: ClaimOptions[Self.K], var capture: C
    ) raises Self.Error -> Tuple[PreparedClusterClaims[Self.K], Optional[P]]:
        if not self.snapshots:
            raise Self.Error.memory(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            self._check_claim_locked(options)
            var page: PoolLease[PreparedValues[PreparedClusterClaim[Self.K]]]
            try:
                page = self.snapshots.value().claims.try_checkout()
            except error:
                raise Self.Error.memory(error)
            if options.limit < 1 or options.limit > page.value().capacity():
                raise Self.Error.store(
                    ClusterError(ClusterError.CapacityExceeded)
                )
            var output = PreparedClusterClaims[Self.K](page^)
            var installed = Array[Optional[ClaimToken[Self.K]], Self.records]()
            var dead = Array[Bool, Self.records]()
            var selected = 0
            var generation = state[].next_claim
            var previous_order = UInt64(0)
            # Select by acceptance order, including replacement records in reused slots.
            for _ in range(Self.records):
                if selected == options.limit:
                    break
                var position = -1
                var order = UInt64.max
                for offset in range(Self.records):
                    if case .some(ref candidate) = state[].messages[offset]:
                        if candidate.order > previous_order and (
                            position < 0 or candidate.order < order
                        ):
                            position = offset
                            order = candidate.order
                if position < 0:
                    break
                previous_order = order
                ref record = state[].messages[position].value()
                if not record.request.address.equals(options.owner.address):
                    continue
                var candidate = record.disposition == MessageDisposition.Pending
                if record.disposition == MessageDisposition.Claimed:
                    candidate = (
                        not record.token.value().owner.equals(options.owner)
                        or options.now >= record.token.value().lease_until
                    )
                if not candidate:
                    continue
                selected += 1
                if (
                    record.attempts
                    >= record.request.policy.maximum_attempts.value()
                ):
                    dead[position] = True
                    continue
                if generation == 0:
                    raise Self.Error.store(
                        ClusterError(ClusterError.ClaimGenerationExhausted)
                    )
                try:
                    var token = ClaimToken(
                        options.owner.address.try_clone(),
                        record.request.identity.try_clone(),
                        options.owner.try_clone(),
                        generation,
                        record.attempts + 1,
                        options.lease_until,
                    )
                    installed[position] = token.try_clone()
                    var history = self.snapshots.value().chunks.try_checkout()
                    for offset in range(record.chunk_count):
                        history.value().append(
                            record.chunk_table[offset].value().try_clone()
                        )
                    output.row.value().append(
                        PreparedClusterClaim(
                            token^,
                            record.request.payload.try_clone(),
                            record.request.accepted_at,
                            history^,
                        )
                    )
                except error:
                    raise Self.Error.memory(error)
                generation = generation + 1 if generation < UInt64.max else 0
            var projected: Optional[P] = None
            if len(output):
                var result = project(
                    capture, output.row.value().as_span()[0].token
                )
                try:
                    projected = result^.take()
                except error:
                    raise error^
            # All fallible output, history, token and runner diagnostic work is done.
            for index in range(Self.records):
                if dead[index]:
                    state[].messages[
                        index
                    ].value().disposition = MessageDisposition.DeadLetter
                elif installed[index]:
                    var token = installed[index].take()
                    ref record = state[].messages[index].value()
                    record.attempts = token.attempt
                    record.disposition = MessageDisposition.Claimed
                    record.token = token^
            state[].next_claim = generation
            return output^, projected^

    def _verify_claim_locked(
        self, token: ClaimToken[Self.K], now: Int
    ) raises Self.Error -> Int:
        var state = self.base._state._unsafe_mut_pointer()
        var owner = False
        for index in range(len(state[].activations.statuses)):
            ref activation = state[].activations.statuses._unsafe_at(index)
            owner = owner or (
                activation.phase.is_active()
                and activation.lease.owner.equals(token.owner)
                and now < activation.lease.lease_until
            )
        if not owner:
            raise Self.Error.store(ClusterError(ClusterError.WrongOwner))
        for index in range(Self.records):
            if case .some(ref record) = state[].messages[index]:
                if not record.request.address.equals(
                    token.address
                ) or not record.request.identity.equals(token.request):
                    continue
                if record.disposition == MessageDisposition.Completed:
                    raise Self.Error.store(
                        ClusterError(ClusterError.AlreadyCompleted)
                    )
                if (
                    record.disposition != MessageDisposition.Claimed
                    or not record.token.value().equals(token)
                    or now >= token.lease_until
                ):
                    raise Self.Error.store(
                        ClusterError(ClusterError.StaleClaim)
                    )
                return index
        raise Self.Error.store(ClusterError(ClusterError.MissingRequest))

    def complete_prepared_now(
        self,
        token: ClaimToken[Self.K],
        kind: ReplyKind,
        var payload: PreparedClusterPayloadReservation,
        completed_at: Int,
    ) raises Self.Error -> StoreCompletion:
        if payload.store_identity() != Int(
            self.base._state._unsafe_mut_pointer()
        ):
            raise Self.Error.memory(MemoryError(MemoryError.InvalidRange))
        var source = _PayloadSource(
            Span[mut=False, UInt8, origin_of(self)](), Optional(payload^)
        )
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return self._complete_prepared_locked(
                token, kind, source^, completed_at
            )

    def _complete_prepared_locked[
        origin: ImmOrigin
    ](
        self,
        token: ClaimToken[Self.K],
        kind: ReplyKind,
        var source: _PayloadSource[origin],
        completed_at: Int,
    ) raises Self.Error -> StoreCompletion:
        var state = self.base._state._unsafe_mut_pointer()
        for index in range(Self.records):
            if case .some(ref record) = state[].messages[index]:
                if not record.request.address.equals(
                    token.address
                ) or not record.request.identity.equals(token.request):
                    continue
                if record.disposition == MessageDisposition.Completed:
                    if (
                        record.token.value().equals(token)
                        and record.reply_kind == kind.code()
                        and source.matches(record.reply.value())
                    ):
                        return StoreCompletion.AlreadyCompleted
                    raise Self.Error.store(
                        ClusterError(ClusterError.ReplyConflict)
                    )
        var position = self._verify_claim_locked(token, completed_at)
        ref record = state[].messages[position].value()
        var retention = record.request.policy.dedup_retention
        if retention < record.request.policy.reply_retention:
            retention = record.request.policy.reply_retention
        var until: Int
        try:
            until = Int(
                UtcMillis(Int64(completed_at)).checked_add(retention).value()
            )
        except:
            raise Self.Error.store(ClusterError(ClusterError.RetentionOverflow))
        var bytes: EncodedBytes
        try:
            bytes = source^.retain(self)
        except error:
            raise Self.Error.memory(error)
        record.reply = bytes^
        record.reply_kind = kind.code()
        record.retained_until = until
        record.completed_at = completed_at
        record.disposition = MessageDisposition.Completed
        return StoreCompletion.Completed

    def save_chunk_prepared_now(
        self,
        token: ClaimToken[Self.K],
        sequence: ChunkSequence,
        var payload: PreparedClusterPayloadReservation,
        now: Int,
    ) raises Self.Error -> StoreMutation:
        if payload.store_identity() != Int(
            self.base._state._unsafe_mut_pointer()
        ):
            raise Self.Error.memory(MemoryError(MemoryError.InvalidRange))
        var source = _PayloadSource(
            Span[mut=False, UInt8, origin_of(self)](), Optional(payload^)
        )
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return self._save_chunk_prepared_locked(
                token, sequence, source^, now
            )

    def _save_chunk_prepared_locked[
        origin: ImmOrigin
    ](
        self,
        token: ClaimToken[Self.K],
        sequence: ChunkSequence,
        var source: _PayloadSource[origin],
        now: Int,
    ) raises Self.Error -> StoreMutation:
        var state = self.base._state._unsafe_mut_pointer()
        var position = self._verify_claim_locked(token, now)
        ref record = state[].messages[position].value()
        var current = sequence.value()
        if current <= UInt64(record.chunk_count):
            if source.matches(
                record.chunk_table[Int(current) - 1].value().payload
            ):
                return StoreMutation(False)
            raise Self.Error.store(ClusterError(ClusterError.ChunkConflict))
        if current != UInt64(record.chunk_count) + 1:
            raise Self.Error.store(ClusterError(ClusterError.ChunkGap))
        if record.chunk_count >= Self.chunks:
            raise Self.Error.store(ClusterError(ClusterError.CapacityExceeded))
        var bytes: EncodedBytes
        try:
            bytes = source^.retain(self)
        except error:
            raise Self.Error.memory(error)
        record.chunk_table[record.chunk_count] = SavedChunk(sequence, bytes^)
        record.chunk_count += 1
        return StoreMutation(True)

    def accept_now(
        self, request: AcceptedRequest[Self.Key, EncodedBytes]
    ) raises Self.Error -> MessageAcceptance:
        var source = _PayloadSource(
            request.payload.as_span(),
            Optional[PreparedClusterPayloadReservation](),
        )
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return self._accept_prepared_locked(
                request.address,
                request.identity,
                request.idempotency_key,
                request.accepted_at,
                request.policy,
                source^,
            )

    def activate_now(
        self,
        address: ClusterAddress[Self.Key],
        activation: Self.Key,
        now: Int,
        lease_until: Int,
    ) raises Self.Error -> ActivationOutcome[Self.Key]:
        try:
            return self.base.activate_now(address, activation, now, lease_until)
        except source:
            raise PreparedClusterStoreError.store(source)

    def complete_now(
        self,
        token: ClaimToken[Self.Key],
        kind: Int,
        payload: EncodedBytes,
        now: Int,
    ) raises Self.Error -> Bool:
        if kind < 0 or kind > 3:
            raise Self.Error.store(ClusterError(ClusterError.ReplyConflict))
        var source = _PayloadSource(
            payload.as_span(), Optional[PreparedClusterPayloadReservation]()
        )
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var decision = self._complete_prepared_locked(
                token, ReplyKind(kind >= 2, kind % 2 == 1), source^, now
            )
            return decision.is_completed()

    def complete_decision_now(
        self,
        token: ClaimToken[Self.Key],
        kind: Int,
        payload: EncodedBytes,
        now: Int,
    ) raises Self.Error -> StoreCompletion:
        var stored = self.complete_now(token, kind, payload, now)
        return (
            StoreCompletion.Completed if stored else StoreCompletion.AlreadyCompleted
        )

    def save_chunk_now(
        self,
        token: ClaimToken[Self.Key],
        chunk: SavedChunk[EncodedBytes],
        now: Int,
    ) raises Self.Error -> StoreMutation:
        var source = _PayloadSource(
            chunk.payload.as_span(),
            Optional[PreparedClusterPayloadReservation](),
        )
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return self._save_chunk_prepared_locked(
                token, chunk.sequence, source^, now
            )

    def claim_now(
        self,
        owner: ClusterOwner[Self.Key],
        now: Int,
        lease_until: Int,
        limit: Int,
    ) raises Self.Error -> _OrdinaryClaims[
        Self.Key, EncodedBytes, Self.records
    ]:
        # The receipt header is admitted before claim publication. Both page
        # and history loans stay attached to the ordinary owning result.
        var receipt: Reservation[PreparedClusterClaims[Self.Key]]
        var options: ClaimOptions[Self.Key]
        try:
            receipt = self.controls.reserve[PreparedClusterClaims[Self.Key]]()
            options = ClaimOptions[Self.Key](
                owner.try_clone(), now, lease_until, limit
            )
        except error:
            raise Self.Error.memory(error)
        var native = self.claim_prepared_now(options)
        var output = _OrdinaryClaims[Self.Key, EncodedBytes, Self.records]()
        while len(native):
            var next_item = native.pop_front()
            var item = next_item.take()
            var token, payload, accepted, history = item^.into_parts()
            output.entries[output.length] = _OrdinaryClaim[
                Self.Key, EncodedBytes
            ](
                token^,
                payload^,
                accepted,
                ClusterHistory[EncodedBytes](history^),
            )
            output.length += 1
        output.receipt = receipt^.initialize(native^).erase().share()
        return output^

    def observe_now(
        self,
        address: ClusterAddress[Self.Key],
        request: Self.Key,
        observer: Self.Key,
        after: Optional[ChunkSequence],
    ) raises Self.Error -> StoreObservation[EncodedBytes, Self.chunks]:
        # Keep the selected observation row until the ordinary view retires.
        var receipt: Reservation[PreparedClusterObservation[Self.chunks]]
        try:
            receipt = self.controls.reserve[
                PreparedClusterObservation[Self.chunks]
            ]()
        except error:
            raise Self.Error.memory(error)
        var native = self.observe_prepared_now(
            address, request, observer, after
        )
        var output = native.row.value().value.take()
        output.receipt = receipt^.initialize(native^).erase().share()
        return output^

    def acknowledge_chunk_now(
        self,
        address: ClusterAddress[Self.Key],
        request: Self.Key,
        observer: Self.Key,
        sequence: ChunkSequence,
    ) raises Self.Error -> StoreMutation:
        try:
            return self.base.acknowledge_chunk_now(
                address, request, observer, sequence
            )
        except source:
            raise PreparedClusterStoreError.store(source)

    def acknowledge_reply_now(
        self,
        address: ClusterAddress[Self.Key],
        request: Self.Key,
        observer: Self.Key,
    ) raises Self.Error -> StoreMutation:
        try:
            return self.base.acknowledge_reply_now(address, request, observer)
        except source:
            raise PreparedClusterStoreError.store(source)

    def detach_observer_now(
        self,
        address: ClusterAddress[Self.Key],
        request: Self.Key,
        observer: Self.Key,
    ) raises Self.Error -> Bool:
        try:
            return self.base.detach_observer_now(address, request, observer)
        except source:
            raise PreparedClusterStoreError.store(source)

    def cleanup_now(self, now: Int) raises Self.Error -> Int:
        try:
            return self.base.cleanup_now(now)
        except source:
            raise PreparedClusterStoreError.store(source)


def _same_bytes(value: EncodedBytes, bytes: Span[mut=False, UInt8, _]) -> Bool:
    var stored = value.as_span()
    if len(stored) != len(bytes):
        return False
    for index in range(len(bytes)):
        if stored[index] != bytes[index]:
            return False
    return True


def _no_projection[
    K: EncodedValue
](mut capture: NoneType, token: ClaimToken[K]) -> Outcome[
    NoneType, PreparedClusterStoreError
]:
    return .success(None)


@fieldwise_init
struct _PayloadSource[origin: ImmOrigin](Movable):
    """A borrowed ordinary input or an already-owned prepared reservation.

    This synchronous helper never escapes the locked transaction. Ordinary
    bytes stay borrowed from the caller until the actual retention boundary.
    """

    var ordinary: Span[mut=False, UInt8, Self.origin]
    var prepared: Optional[PreparedClusterPayloadReservation]

    def matches(self, stored: EncodedBytes) -> Bool:
        if self.prepared:
            return _same_bytes(stored, self.prepared.value().bytes.as_span())
        return _same_bytes(stored, self.ordinary)

    def retain[
        K: EncodedValue, n: Int, a: Int, c: Int, o: Int
    ](
        deinit self, store: MemoryClusterMessageStore[K, n, a, c, o]
    ) raises MemoryError -> EncodedBytes:
        if self.prepared:
            var payload = self.prepared.take()
            return payload^.into_encoded()
        var payload = store.reserve_prepared_payload()
        payload.extend(self.ordinary)
        return payload^.into_encoded()
