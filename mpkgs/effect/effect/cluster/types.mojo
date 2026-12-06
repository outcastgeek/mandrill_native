"""Generic provider records; checked domain identities live in `typed`.

Provider records carry encoded keys and integer instants. The typed facade
checks identity roles and converts UTC instants at its erasure boundary.
"""
from ..core.encoded import EncodedValue
from ..time.schedule import Duration
from ..memory.storage import MemoryError, SharedErasedLease, PoolLease
from ..memory.buffer import PreparedValues


struct ClusterError(ImplicitlyCopyable, Movable):
    comptime LeaseNotAfterClaim = 1
    comptime RetentionOverflow = 2
    comptime SequenceExhausted = 3
    comptime ClaimGenerationExhausted = 4
    comptime AttemptExhausted = 5
    comptime CapacityExceeded = 6
    comptime InputConsumed = 7
    comptime MissingRequest = 8
    comptime WrongOwner = 9
    comptime StaleClaim = 10
    comptime AlreadyCompleted = 11
    comptime ChunkGap = 12
    comptime ChunkConflict = 13
    comptime ReplyConflict = 14
    comptime InvalidAcknowledgement = 15
    comptime PayloadConflict = 16
    comptime ActivationLeaseExpired = 17
    comptime ActivationGenerationExhausted = 18
    comptime LeaseRegression = 19
    comptime Storage = 20
    var code: Int
    var memory_code: Int
    var _requested: Int
    var _available: Int
    var _resource: Int
    var _control: Bool
    var _key: UInt64
    var _region: UInt64

    def __init__(out self, code: Int, memory_code: Int = 0):
        self.code = code
        self.memory_code = memory_code
        self._requested = 0
        self._available = 0
        self._resource = 0
        self._control = False
        self._key = 0
        self._region = 0

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        var result = Self(Self.Storage, error.code)
        result._requested = error.requested
        result._available = error.available
        result._resource = error.resource
        result._control = error.control
        result._key = error.key
        result._region = error.region
        return result

    def memory_failure(self) -> Optional[MemoryError]:
        """Retain the complete physical refusal across the legacy facade."""
        if self.code != Self.Storage or self.memory_code == 0:
            return None
        return MemoryError(
            self.memory_code,
            self._requested,
            self._available,
            resource=self._resource,
            control=self._control,
            key=self._key,
            region=self._region,
        )


@fieldwise_init
struct ProviderClusterAddress[K: EncodedValue](Movable):
    var entity_type: Self.K
    var entity: Self.K
    var shard: Self.K

    def into_parts(deinit self) -> Tuple[Self.K, Self.K, Self.K]:
        return (self.entity_type^, self.entity^, self.shard^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.entity_type.try_clone(),
            self.entity.try_clone(),
            self.shard.try_clone(),
        )

    def equals(self, other: Self) -> Bool:
        return (
            self.entity_type.equals(other.entity_type)
            and self.entity.equals(other.entity)
            and self.shard.equals(other.shard)
        )


@fieldwise_init
struct ProviderClusterOwner[K: EncodedValue](Movable):
    var address: ProviderClusterAddress[Self.K]
    var activation: Self.K
    var generation: UInt64

    def into_parts(
        deinit self,
    ) -> Tuple[ProviderClusterAddress[Self.K], Self.K, UInt64]:
        return (self.address^, self.activation^, self.generation)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.address.try_clone(),
            self.activation.try_clone(),
            self.generation,
        )

    def equals(self, other: Self) -> Bool:
        return (
            self.generation == other.generation
            and self.address.equals(other.address)
            and self.activation.equals(other.activation)
        )


@fieldwise_init
struct ProviderActivationLease[K: EncodedValue](Movable):
    var owner: ProviderClusterOwner[Self.K]
    var lease_until: Int

    def into_parts(deinit self) -> Tuple[ProviderClusterOwner[Self.K], Int]:
        return (self.owner^, self.lease_until)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.lease_until)


@fieldwise_init
struct ProviderMessageActivationResult[K: EncodedValue](Movable):
    comptime Activated = 0
    comptime AlreadyActive = 1
    comptime Busy = 2
    var kind: Int
    var lease: ProviderActivationLease[Self.K]
    var recoverable_claims: Int

    def into_parts(
        deinit self,
    ) -> Tuple[Int, ProviderActivationLease[Self.K], Int]:
        return (self.kind, self.lease^, self.recoverable_claims)


struct PositiveAttempts(ImplicitlyCopyable, Movable):
    var _value: UInt32

    def __init__(out self, value: UInt32) raises ClusterError:
        if value == 0:
            raise ClusterError(ClusterError.CapacityExceeded)
        self._value = value

    def value(self) -> UInt32:
        return self._value


struct PayloadConflictPolicy(Equatable, ImplicitlyCopyable, Movable):
    var _report_existing: Bool

    def __init__(out self, *, report_existing: Bool):
        self._report_existing = report_existing

    @staticmethod
    def reject() -> Self:
        return Self(report_existing=False)

    @staticmethod
    def report_existing() -> Self:
        return Self(report_existing=True)

    @staticmethod
    def from_raw(value: Int) raises ClusterError -> Self:
        if value == 0:
            return Self.reject()
        if value == 1:
            return Self.report_existing()
        raise ClusterError(ClusterError.CapacityExceeded)

    def value(self) -> Int:
        return 1 if self._report_existing else 0

    def __eq__(self, other: Self) -> Bool:
        return self._report_existing == other._report_existing


struct AcceptancePolicy(ImplicitlyCopyable, Movable):
    comptime Reject = 0
    comptime ReportExisting = 1
    var dedup_retention: Duration
    var reply_retention: Duration
    var maximum_attempts: PositiveAttempts
    var payload_conflict: PayloadConflictPolicy

    def __init__(
        out self,
        dedup_retention: Duration,
        reply_retention: Duration,
        maximum_attempts: PositiveAttempts,
        payload_conflict: PayloadConflictPolicy,
    ):
        self.dedup_retention = dedup_retention
        self.reply_retention = reply_retention
        self.maximum_attempts = maximum_attempts
        self.payload_conflict = payload_conflict

    def __init__(
        out self,
        dedup_retention: Duration,
        reply_retention: Duration,
        maximum_attempts: UInt32,
        payload_conflict: Int,
    ) raises ClusterError:
        self = Self(
            dedup_retention,
            reply_retention,
            PositiveAttempts(maximum_attempts),
            PayloadConflictPolicy.from_raw(payload_conflict),
        )

    @staticmethod
    def new(
        dedup_retention: Duration,
        reply_retention: Duration,
        maximum_attempts: PositiveAttempts,
        payload_conflict: PayloadConflictPolicy,
    ) -> Self:
        return Self(
            dedup_retention, reply_retention, maximum_attempts, payload_conflict
        )

    def equals(self, other: Self) -> Bool:
        return (
            self.dedup_retention == other.dedup_retention
            and self.reply_retention == other.reply_retention
            and self.maximum_attempts.value() == other.maximum_attempts.value()
            and self.payload_conflict == other.payload_conflict
        )


@fieldwise_init
struct ProviderAcceptedRequest[K: EncodedValue, B: EncodedValue](Movable):
    var address: ProviderClusterAddress[Self.K]
    var identity: Self.K
    var payload: Self.B
    var idempotency_key: Optional[Self.B]
    var accepted_at: Int
    var policy: AcceptancePolicy

    def try_clone(self) raises MemoryError -> Self:
        var key: Optional[Self.B] = None
        if case .some(ref retained) = self.idempotency_key:
            key = retained.try_clone()
        return Self(
            self.address.try_clone(),
            self.identity.try_clone(),
            self.payload.try_clone(),
            key^,
            self.accepted_at,
            self.policy,
        )

    def same_payload(self, other: Self) -> Bool:
        if not self.payload.equals(other.payload) or not self.policy.equals(
            other.policy
        ):
            return False
        if Bool(self.idempotency_key) != Bool(other.idempotency_key):
            return False
        if case .some(ref key) = self.idempotency_key:
            return key.equals(other.idempotency_key.value())
        return True


struct MessageDisposition:
    comptime Pending = 0
    comptime Claimed = 1
    comptime Completed = 2
    comptime DeadLetter = 3


@fieldwise_init
struct MessageAcceptance(ImplicitlyCopyable, Movable):
    comptime Accepted = 0
    comptime Duplicate = 1
    comptime PayloadConflict = 2
    var kind: Int
    var order: UInt64
    var disposition: Int


@fieldwise_init
struct ProviderClaimToken[K: EncodedValue](Movable):
    var address: ProviderClusterAddress[Self.K]
    var request: Self.K
    var owner: ProviderClusterOwner[Self.K]
    var generation: UInt64
    var attempt: UInt32
    var lease_until: Int

    def into_parts(
        deinit self,
    ) -> Tuple[
        ProviderClusterAddress[Self.K],
        Self.K,
        ProviderClusterOwner[Self.K],
        UInt64,
        UInt32,
        Int,
    ]:
        return (
            self.address^,
            self.request^,
            self.owner^,
            self.generation,
            self.attempt,
            self.lease_until,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.address.try_clone(),
            self.request.try_clone(),
            self.owner.try_clone(),
            self.generation,
            self.attempt,
            self.lease_until,
        )

    def equals(self, other: Self) -> Bool:
        return (
            self.generation == other.generation
            and self.attempt == other.attempt
            and self.lease_until == other.lease_until
            and self.address.equals(other.address)
            and self.request.equals(other.request)
            and self.owner.equals(other.owner)
        )


@fieldwise_init
struct ClusterHistory[B: EncodedValue](Movable):
    """A prepared history loan whose retained chunks retire before pool return.
    """

    var row: PoolLease[PreparedValues[SavedChunk[Self.B]]]

    def __deinit__(deinit self):
        while len(self.row.value()):
            _ = self.row.value().pop()
        _ = self.row^

    def chunks(
        ref self,
    ) -> Span[
        mut=False,
        SavedChunk[Self.B],
        PreparedValues[SavedChunk[Self.B]]._InteriorOrigin[origin_of(self.row)],
    ]:
        return self.row.value().as_span()


struct ProviderClusterClaim[K: EncodedValue, B: EncodedValue](Movable):
    var token: ProviderClaimToken[Self.K]
    var payload: Self.B
    var accepted_at: Int
    var history: Optional[ClusterHistory[Self.B]]

    def __init__(
        out self,
        var token: ProviderClaimToken[Self.K],
        var payload: Self.B,
        accepted_at: Int,
        var history: Optional[ClusterHistory[Self.B]] = None,
    ):
        self.token = token^
        self.payload = payload^
        self.accepted_at = accepted_at
        self.history = history^

    def into_parts_with_history(
        deinit self,
    ) -> Tuple[
        ProviderClaimToken[Self.K],
        Self.B,
        Int,
        Optional[ClusterHistory[Self.B]],
    ]:
        var accepted_at = self.accepted_at
        return self.token^, self.payload^, accepted_at, self.history^

    def into_parts(
        deinit self,
    ) -> Tuple[ProviderClaimToken[Self.K], Self.B, Int]:
        var accepted_at = self.accepted_at
        return (self.token^, self.payload^, accepted_at)

    def take_token(deinit self) -> ProviderClaimToken[Self.K]:
        return self.token^


struct ProviderClusterClaims[K: EncodedValue, B: EncodedValue, capacity: Int](
    Movable
):
    var entries: Array[
        Optional[ProviderClusterClaim[Self.K, Self.B]], Self.capacity
    ]
    var length: Int
    var receipt: Optional[SharedErasedLease]

    def __init__(out self):
        self.entries = Array[
            Optional[ProviderClusterClaim[Self.K, Self.B]], Self.capacity
        ]()
        self.length = 0
        self.receipt = None

    def take(
        mut self, index: Int
    ) raises ClusterError -> ProviderClusterClaim[Self.K, Self.B]:
        if index < 0 or index >= self.length or not self.entries[index]:
            raise ClusterError(ClusterError.MissingRequest)
        return self.entries[index].take()


@fieldwise_init
struct ProviderClaimOptions[K: EncodedValue](Movable):
    var owner: ProviderClusterOwner[Self.K]
    var now: Int
    var lease_until: Int
    var limit: Int


@fieldwise_init
struct ProviderCompletedReply[K: EncodedValue, B: EncodedValue](Movable):
    var token: ProviderClaimToken[Self.K]
    var kind: Int
    var payload: Self.B
    var completed_at: Int


struct ChunkSequence(ImplicitlyCopyable, Movable):
    var _value: UInt64

    def __init__(out self, value: UInt64) raises ClusterError:
        if value == 0:
            raise ClusterError(ClusterError.ChunkGap)
        self._value = value

    def value(self) -> UInt64:
        return self._value


@fieldwise_init
struct SavedChunk[B: EncodedValue](Movable):
    var sequence: ChunkSequence
    var payload: Self.B

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.sequence, self.payload.try_clone())


struct StoreMutation(ImplicitlyCopyable, Movable):
    var _stored: Bool

    def __init__(out self, stored: Bool):
        self._stored = stored

    def is_stored(self) -> Bool:
        return self._stored


struct StoreCompletion(Equatable, ImplicitlyCopyable, Movable):
    """A newly recorded reply or an exact retry of its existing completion."""

    var _completed: Bool
    comptime Completed = Self(True)
    comptime AlreadyCompleted = Self(False)

    def __init__(out self, completed: Bool):
        self._completed = completed

    def is_completed(self) -> Bool:
        return self._completed

    def __eq__(self, other: Self) -> Bool:
        return self._completed == other._completed

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct ObserverCursor[K: EncodedValue](Movable):
    var identity: Self.K
    var last_acknowledged: Optional[ChunkSequence]
    var reply_acknowledged: Bool

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.identity.try_clone(),
            self.last_acknowledged,
            self.reply_acknowledged,
        )


@fieldwise_init
struct SavedReply[B: EncodedValue](Movable):
    var kind: Int
    var payload: Self.B

    def into_parts(deinit self) -> Tuple[Int, Self.B]:
        return (self.kind, self.payload^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.kind, self.payload.try_clone())


struct ReplyKind(Equatable, ImplicitlyCopyable, Movable):
    """Four terminal reply kinds; arbitrary integer tags are not accepted."""

    var _high: Bool
    var _low: Bool
    comptime Success = Self(False, False)
    comptime DomainError = Self(False, True)
    comptime Defect = Self(True, False)
    comptime Interrupted = Self(True, True)

    def __init__(out self, high: Bool, low: Bool):
        self._high = high
        self._low = low

    def code(self) -> Int:
        return Int(self._high) * 2 + Int(self._low)

    def __eq__(self, other: Self) -> Bool:
        return self._high == other._high and self._low == other._low

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct StoreObservation[B: EncodedValue, capacity: Int](Movable):
    var chunks: Array[Optional[SavedChunk[Self.B]], Self.capacity]
    var count: Int
    var reply: Optional[SavedReply[Self.B]]
    var disposition: Int
    var receipt: Optional[SharedErasedLease]

    def __init__(
        out self,
        var chunks: Array[Optional[SavedChunk[Self.B]], Self.capacity],
        count: Int,
        var reply: Optional[SavedReply[Self.B]],
        disposition: Int,
        var receipt: Optional[SharedErasedLease] = None,
    ):
        self.chunks = chunks^
        self.count = count
        self.reply = reply^
        self.disposition = disposition
        self.receipt = receipt^

    def into_reply(deinit self) -> Optional[SavedReply[Self.B]]:
        return self.reply^


trait ClusterMessageStore(Movable):
    comptime Error: Movable & Deinitable
    comptime Key: EncodedValue
    comptime Bytes: EncodedValue
    comptime ClaimCapacity: Int
    comptime ChunkCapacity: Int
    comptime ObserverCapacity: Int

    def accept_now(
        self, request: ProviderAcceptedRequest[Self.Key, Self.Bytes]
    ) raises Self.Error -> MessageAcceptance:
        ...

    def activate_now(
        self,
        address: ProviderClusterAddress[Self.Key],
        activation: Self.Key,
        now: Int,
        lease_until: Int,
    ) raises Self.Error -> ProviderMessageActivationResult[Self.Key]:
        ...

    def claim_now(
        self,
        owner: ProviderClusterOwner[Self.Key],
        now: Int,
        lease_until: Int,
        limit: Int,
    ) raises Self.Error -> ProviderClusterClaims[
        Self.Key, Self.Bytes, Self.ClaimCapacity
    ]:
        ...

    def complete_now(
        self,
        token: ProviderClaimToken[Self.Key],
        kind: Int,
        payload: Self.Bytes,
        now: Int,
    ) raises Self.Error -> Bool:
        ...

    def complete_decision_now(
        self,
        token: ProviderClaimToken[Self.Key],
        kind: Int,
        payload: Self.Bytes,
        now: Int,
    ) raises Self.Error -> StoreCompletion:
        """Preserve the decision while adapting the original Boolean facade."""
        return StoreCompletion(self.complete_now(token, kind, payload, now))

    def save_chunk_now(
        self,
        token: ProviderClaimToken[Self.Key],
        chunk: SavedChunk[Self.Bytes],
        now: Int,
    ) raises Self.Error -> StoreMutation:
        ...

    def observe_now(
        self,
        address: ProviderClusterAddress[Self.Key],
        request: Self.Key,
        observer: Self.Key,
        after: Optional[ChunkSequence],
    ) raises Self.Error -> StoreObservation[Self.Bytes, Self.ChunkCapacity]:
        ...

    def acknowledge_chunk_now(
        self,
        address: ProviderClusterAddress[Self.Key],
        request: Self.Key,
        observer: Self.Key,
        sequence: ChunkSequence,
    ) raises Self.Error -> StoreMutation:
        ...

    def acknowledge_reply_now(
        self,
        address: ProviderClusterAddress[Self.Key],
        request: Self.Key,
        observer: Self.Key,
    ) raises Self.Error -> StoreMutation:
        ...

    def detach_observer_now(
        self,
        address: ProviderClusterAddress[Self.Key],
        request: Self.Key,
        observer: Self.Key,
    ) raises Self.Error -> Bool:
        ...

    def cleanup_now(self, now: Int) raises Self.Error -> Int:
        ...


trait HasClusterMessageStore(Movable):
    comptime Store: ClusterMessageStore

    def cluster_message_store(ref self) -> ref[self] Self.Store:
        ...


trait DurableClusterMessageStore(ClusterMessageStore):
    """External provider warranty for acknowledged records across restart."""

    pass


# Compatibility imports name the same provider types, without nominal wrappers.
comptime ClusterAddress[K: EncodedValue] = ProviderClusterAddress[K]
comptime ClusterOwner[K: EncodedValue] = ProviderClusterOwner[K]
comptime ActivationLease[K: EncodedValue] = ProviderActivationLease[K]
comptime ActivationOutcome[K: EncodedValue] = ProviderMessageActivationResult[K]
comptime AcceptedRequest[
    K: EncodedValue, B: EncodedValue
] = ProviderAcceptedRequest[K, B]
comptime ClaimToken[K: EncodedValue] = ProviderClaimToken[K]
comptime PreparedClusterClaim[
    K: EncodedValue, B: EncodedValue
] = ProviderClusterClaim[K, B]
comptime PreparedClusterClaims[
    K: EncodedValue, B: EncodedValue, capacity: Int
] = ProviderClusterClaims[K, B, capacity]
comptime ClaimOptions[K: EncodedValue] = ProviderClaimOptions[K]
comptime CompletedReply[
    K: EncodedValue, B: EncodedValue
] = ProviderCompletedReply[K, B]
