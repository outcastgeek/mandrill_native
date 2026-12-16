"""Persisted queue identity, delivery fences, retained state and explicit policy."""
from std.collections.string import StringSpan
from std.utils import Variant
from std.sys import size_of
from ..encoding.bytes import SharedPreparedBytes, PreparedBytePool, ByteBuffer
from ..data.primary_key import KeyDomain, StableKey, KeyError
from ..memory.storage import (
    MemoryError,
    PreparedMemory,
    SharedSlot,
    BufferLease,
    MemoryPlan,
    Partition,
    _checked_add,
)
from ..time.duration import UtcMillis, TimeError
from ..time.schedule import Duration
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .keys import store_key
from ..core.text_validation import validated_nonblank


@fieldwise_init
struct _DefinitionFailure[tag: Int](ImplicitlyCopyable):
    pass


struct PersistedQueueDefinitionError(Copyable, Movable, Writable):
    """The four logical definition failures; allocation is a separate channel.
    """

    comptime Arm = Variant[
        _DefinitionFailure[0],
        _DefinitionFailure[1],
        _DefinitionFailure[2],
        _DefinitionFailure[3],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def empty_name() -> Self:
        return Self(_DefinitionFailure[0]())

    @staticmethod
    def empty_owner() -> Self:
        return Self(_DefinitionFailure[1]())

    @staticmethod
    def lease_not_after_claim() -> Self:
        return Self(_DefinitionFailure[2]())

    @staticmethod
    def retry_before_settlement() -> Self:
        return Self(_DefinitionFailure[3]())

    def is_empty_name(self) -> Bool:
        return self._arm.isa[_DefinitionFailure[0]]()

    def is_empty_owner(self) -> Bool:
        return self._arm.isa[_DefinitionFailure[1]]()

    def is_lease_not_after_claim(self) -> Bool:
        return self._arm.isa[_DefinitionFailure[2]]()

    def is_retry_before_settlement(self) -> Bool:
        return self._arm.isa[_DefinitionFailure[3]]()

    def write_to(self, mut writer: Some[Writer]):
        if self.is_empty_name():
            writer.write("persisted queue name is empty")
        elif self.is_empty_owner():
            writer.write("persisted queue owner is empty")
        elif self.is_lease_not_after_claim():
            writer.write("lease must end after claim")
        else:
            writer.write("retry precedes settlement")


struct QueueDefinitionConstructionError(Movable):
    """Logical rejection or the original caller-selected allocation refusal."""

    comptime Arm = Variant[PersistedQueueDefinitionError, MemoryError]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def definition(var error: PersistedQueueDefinitionError) -> Self:
        return Self(error^)

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(error^)

    def is_definition(self) -> Bool:
        return self._arm.isa[PersistedQueueDefinitionError]()

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()

    def take_definition(
        deinit self,
    ) raises Self -> PersistedQueueDefinitionError:
        if not self.is_definition():
            raise self^
        return self._arm^.unwrap[PersistedQueueDefinitionError]()

    def take_memory(deinit self) raises Self -> MemoryError:
        if not self.is_memory():
            raise self^
        return self._arm^.unwrap[MemoryError]()


struct _QueueText:
    pass


def _queue_bytes(
    bytes: Span[mut=False, UInt8, _], memory: PreparedMemory
) raises MemoryError -> SharedPreparedBytes:
    """One immutable text/payload owner, fully funded by the selected R."""
    var shape = Partition[_QueueText](1, size_of[ByteBuffer]())
    var plan = MemoryPlan(
        _checked_add(PreparedMemory.storage_bytes(0, 0), shape.storage_bytes()),
        backing=memory,
    )
    var pool = PreparedBytePool(
        plan.partition(shape), memory, memory, len(bytes)
    )
    var output = pool.checkout()
    output.extend(bytes)
    return output^.share(memory)


struct QueueError(ImplicitlyCopyable, Movable, Writable):
    comptime EmptyName = 1
    comptime EmptyOwner = 2
    comptime InvalidUtf8 = 3
    comptime LeaseNotAfterClaim = 4
    comptime RetryBeforeSettlement = 5
    comptime InvalidPolicy = 6
    comptime CapacityExceeded = 10
    comptime SequenceOverflow = 11
    comptime GenerationOverflow = 12
    comptime AttemptOverflow = 13
    comptime InconsistentState = 14
    comptime Time = 15
    comptime MemoryRefused = 16
    var code: Int
    var detail: Int
    var requested: Int
    var available: Int

    def __init__(
        out self,
        code: Int,
        detail: Int = 0,
        requested: Int = 0,
        available: Int = 0,
    ):
        self.code = code
        self.detail = detail
        self.requested = requested
        self.available = available

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(
            Self.MemoryRefused, error.code, error.requested, error.available
        )


def _name(bytes: SharedPreparedBytes, empty: Int) raises QueueError:
    var valid: Bool
    try:
        _ = StringSpan(from_utf8=bytes.as_span())
        valid = validated_nonblank(bytes.as_span())
    except:
        raise QueueError(QueueError.InvalidUtf8)
    if not valid:
        raise QueueError(empty)


struct PersistedQueueName(Movable):
    var _bytes: SharedPreparedBytes

    @staticmethod
    def new(
        name: StringSpan, memory: PreparedMemory
    ) raises QueueDefinitionConstructionError -> Self:
        if not validated_nonblank(name.as_bytes()):
            raise QueueDefinitionConstructionError.definition(.empty_name())
        try:
            return Self(unsafe_validated=_queue_bytes(name.as_bytes(), memory))
        except error:
            raise QueueDefinitionConstructionError.memory(error^)

    def __init__(out self, var bytes: SharedPreparedBytes) raises QueueError:
        _name(bytes, QueueError.EmptyName)
        self._bytes = bytes^

    def __init__(out self, *, var unsafe_validated: SharedPreparedBytes):
        self._bytes = unsafe_validated^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_validated=self._bytes.try_clone())

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self._bytes.as_span()

    def as_str(self) -> StringSpan[origin_of(self)]:
        return StringSpan(unsafe_from_utf8=self.as_bytes())


struct QueueOwner(Movable):
    var _bytes: SharedPreparedBytes

    @staticmethod
    def new(
        name: StringSpan, memory: PreparedMemory
    ) raises QueueDefinitionConstructionError -> Self:
        if not validated_nonblank(name.as_bytes()):
            raise QueueDefinitionConstructionError.definition(.empty_owner())
        try:
            return Self(unsafe_validated=_queue_bytes(name.as_bytes(), memory))
        except error:
            raise QueueDefinitionConstructionError.memory(error^)

    def __init__(out self, var bytes: SharedPreparedBytes) raises QueueError:
        _name(bytes, QueueError.EmptyOwner)
        self._bytes = bytes^

    def __init__(out self, *, var unsafe_validated: SharedPreparedBytes):
        self._bytes = unsafe_validated^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_validated=self._bytes.try_clone())

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self._bytes.as_span()

    def as_str(self) -> StringSpan[origin_of(self)]:
        return StringSpan(unsafe_from_utf8=self.as_bytes())


struct QueueMessageId(Movable):
    var _bytes: Variant[SharedPreparedBytes, SharedSlot[BufferLease]]

    def __init__(out self, *, var unsafe_validated: SharedPreparedBytes):
        """Unsafe: bytes must retain a validated canonical StableKey identity.
        """
        self._bytes = unsafe_validated^

    def __init__(out self, *, var unsafe_key_owner: SharedSlot[BufferLease]):
        self._bytes = unsafe_key_owner^

    @staticmethod
    def from_key[D: KeyDomain](var key: StableKey[D]) -> Self:
        return Self(unsafe_key_owner=key^.into_bytes())

    @staticmethod
    def from_encoded[
        D: KeyDomain
    ](var encoded: SharedPreparedBytes) raises KeyError -> Self:
        StableKey[D].validate_encoded(encoded.as_span())
        return Self(unsafe_validated=encoded^)

    @staticmethod
    def from_encoded[
        D: KeyDomain
    ](var encoded: SharedSlot[BufferLease]) raises KeyError -> Self:
        var key = StableKey[D].from_bytes(encoded^)
        return Self.from_key(key^)

    @staticmethod
    def from_key[
        D: KeyDomain
    ](
        key: StableKey[D], pool: PreparedBytePool, controls: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(unsafe_validated=store_key(key, pool, controls))

    def try_clone(self) raises MemoryError -> Self:
        if self._bytes.isa[SharedPreparedBytes]():
            return Self(
                unsafe_validated=self._bytes[SharedPreparedBytes].try_clone()
            )
        return Self(
            unsafe_key_owner=self._bytes[SharedSlot[BufferLease]].try_clone()
        )

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self._bytes.isa[SharedPreparedBytes]():
            var bytes = self._bytes[SharedPreparedBytes].as_span()
            # The closed owner remains a field of self for this entire borrow.
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        ref owner = self._bytes[SharedSlot[BufferLease]]
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=owner.value().address()
            ),
            length=len(owner.value()),
        )


struct QueueMessagePolicy(Equatable, ImplicitlyCopyable, Movable):
    var maximum_attempts: UInt32
    var acknowledged_retention: Duration

    def __init__(
        out self, maximum_attempts: UInt32, acknowledged_retention: Duration
    ) raises QueueError:
        if maximum_attempts == 0:
            raise QueueError(QueueError.InvalidPolicy)
        self.maximum_attempts = maximum_attempts
        self.acknowledged_retention = acknowledged_retention

    def __eq__(self, other: Self) -> Bool:
        return (
            self.maximum_attempts == other.maximum_attempts
            and self.acknowledged_retention == other.acknowledged_retention
        )


@fieldwise_init
struct QueueOffer(Movable):
    var queue: PersistedQueueName
    var id: QueueMessageId
    var payload: SharedPreparedBytes
    var policy: QueueMessagePolicy
    var offered_at: UtcMillis
    var available_at: UtcMillis

    def _take_parts(
        deinit self,
    ) -> Tuple[
        PersistedQueueName,
        QueueMessageId,
        SharedPreparedBytes,
        QueueMessagePolicy,
        UtcMillis,
        UtcMillis,
    ]:
        return (
            self.queue^,
            self.id^,
            self.payload^,
            self.policy,
            self.offered_at,
            self.available_at,
        )

    def into_parts(
        deinit self,
    ) -> Tuple[
        PersistedQueueName,
        QueueMessageId,
        SharedPreparedBytes,
        QueueMessagePolicy,
        UtcMillis,
        UtcMillis,
    ]:
        return self^._take_parts()


@fieldwise_init
struct _Ready(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _ClaimedDisposition(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _AcknowledgedDisposition(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _DeadLetterDisposition(ImplicitlyCopyable):
    pass


struct QueueDisposition(Copyable, Movable):
    comptime Arm = Variant[
        _Ready,
        _ClaimedDisposition,
        _AcknowledgedDisposition,
        _DeadLetterDisposition,
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def ready() -> Self:
        return Self(_Ready())

    @staticmethod
    def claimed() -> Self:
        return Self(_ClaimedDisposition())

    @staticmethod
    def acknowledged() -> Self:
        return Self(_AcknowledgedDisposition())

    @staticmethod
    def dead_letter() -> Self:
        return Self(_DeadLetterDisposition())

    def kind(self) -> Int:
        if self._arm.isa[_Ready]():
            return 1
        if self._arm.isa[_ClaimedDisposition]():
            return 2
        if self._arm.isa[_AcknowledgedDisposition]():
            return 3
        return 4


@fieldwise_init
struct _Accepted(ImplicitlyCopyable):
    var sequence: UInt64


@fieldwise_init
struct _Duplicate(Copyable, Movable):
    var disposition: QueueDisposition


@fieldwise_init
struct _ConflictingId(ImplicitlyCopyable):
    pass


struct QueueOfferOutcome(Copyable, Movable):
    comptime Accepted = 1
    comptime Duplicate = 2
    comptime ConflictingId = 3
    comptime Arm = Variant[_Accepted, _Duplicate, _ConflictingId]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def accepted(sequence: UInt64) raises QueueError -> Self:
        if sequence == 0:
            raise QueueError(QueueError.InvalidPolicy)
        return Self(_Accepted(sequence))

    @staticmethod
    def duplicate(var disposition: QueueDisposition) -> Self:
        return Self(_Duplicate(disposition^))

    @staticmethod
    def conflicting_id() -> Self:
        return Self(_ConflictingId())

    def kind(self) -> Int:
        if self._arm.isa[_Accepted]():
            return Self.Accepted
        if self._arm.isa[_Duplicate]():
            return Self.Duplicate
        return Self.ConflictingId

    def sequence(self) -> Optional[UInt64]:
        if self._arm.isa[_Accepted]():
            return self._arm[_Accepted].sequence
        return None

    def disposition(self) -> Optional[QueueDisposition]:
        if self._arm.isa[_Duplicate]():
            return self._arm[_Duplicate].disposition.copy()
        return None


struct QueueClaimLimit(ImplicitlyCopyable):
    """The checked NonZeroUsize role accepted by canonical claim options."""

    var _value: Int

    def __init__(out self, value: Int) raises QueueError:
        if value <= 0:
            raise QueueError(QueueError.InvalidPolicy)
        self._value = value

    def value(self) -> Int:
        return self._value


struct QueueClaimOptions(Movable):
    var owner: QueueOwner
    var now: UtcMillis
    var lease_until: UtcMillis
    var limit: Int

    @staticmethod
    def new(
        var owner: QueueOwner,
        now: UtcMillis,
        lease_until: UtcMillis,
        limit: QueueClaimLimit,
    ) raises PersistedQueueDefinitionError -> Self:
        if lease_until.value() <= now.value():
            raise PersistedQueueDefinitionError.lease_not_after_claim()
        return Self(
            unsafe_owner=owner^,
            now=now,
            lease_until=lease_until,
            limit=limit.value(),
        )

    def __init__(
        out self,
        *,
        var unsafe_owner: QueueOwner,
        now: UtcMillis,
        lease_until: UtcMillis,
        limit: Int,
    ):
        """Internal retention after the lease and nonzero bound were checked."""
        self.owner = unsafe_owner^
        self.now = now
        self.lease_until = lease_until
        self.limit = limit

    def __init__(
        out self,
        var owner: QueueOwner,
        now: UtcMillis,
        lease_until: UtcMillis,
        limit: Int,
    ) raises QueueError:
        if lease_until.value() <= now.value():
            raise QueueError(QueueError.LeaseNotAfterClaim)
        if limit <= 0:
            raise QueueError(QueueError.InvalidPolicy)
        self.owner = owner^
        self.now = now
        self.lease_until = lease_until
        self.limit = limit


struct QueueClaimToken(Movable):
    var queue: PersistedQueueName
    var id: QueueMessageId
    var owner: QueueOwner
    var generation: UInt64

    def __init__(
        out self,
        var queue: PersistedQueueName,
        var id: QueueMessageId,
        var owner: QueueOwner,
        generation: UInt64,
    ) raises QueueError:
        if generation == 0:
            raise QueueError(QueueError.InvalidPolicy)
        self = Self(
            unsafe_queue=queue^, id=id^, owner=owner^, generation=generation
        )

    def __init__(
        out self,
        *,
        var unsafe_queue: PersistedQueueName,
        var id: QueueMessageId,
        var owner: QueueOwner,
        generation: UInt64,
    ):
        """Internal retention of an already validated positive fence."""
        self.queue = unsafe_queue^
        self.id = id^
        self.owner = owner^
        self.generation = generation

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_queue=self.queue.try_clone(),
            id=self.id.try_clone(),
            owner=self.owner.try_clone(),
            generation=self.generation,
        )


struct QueueClaim(Movable):
    var token: QueueClaimToken
    var payload: SharedPreparedBytes
    var attempt: UInt32
    var offered_at: UtcMillis
    var available_at: UtcMillis
    var claimed_at: UtcMillis
    var lease_until: UtcMillis

    def __init__(
        out self,
        var token: QueueClaimToken,
        var payload: SharedPreparedBytes,
        attempt: UInt32,
        offered_at: UtcMillis,
        available_at: UtcMillis,
        claimed_at: UtcMillis,
        lease_until: UtcMillis,
    ) raises QueueError:
        if attempt == 0:
            raise QueueError(QueueError.InvalidPolicy)
        self = Self(
            unsafe_token=token^,
            payload=payload^,
            attempt=attempt,
            offered_at=offered_at,
            available_at=available_at,
            claimed_at=claimed_at,
            lease_until=lease_until,
        )

    def __init__(
        out self,
        *,
        var unsafe_token: QueueClaimToken,
        var payload: SharedPreparedBytes,
        attempt: UInt32,
        offered_at: UtcMillis,
        available_at: UtcMillis,
        claimed_at: UtcMillis,
        lease_until: UtcMillis,
    ):
        """Internal construction after a provider proved a positive attempt."""
        self.token = unsafe_token^
        self.payload = payload^
        self.attempt = attempt
        self.offered_at = offered_at
        self.available_at = available_at
        self.claimed_at = claimed_at
        self.lease_until = lease_until


@fieldwise_init
struct _AttemptsExhausted(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _CorruptPayload(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _HandlerRejected(Movable):
    var detail: SharedPreparedBytes


@fieldwise_init
struct _Administrative(Movable):
    var detail: SharedPreparedBytes


struct QueueDeadLetterReason(Movable, UnsafeAuditedCapture):
    comptime AttemptsExhausted = 1
    comptime CorruptPayload = 2
    comptime HandlerRejected = 3
    comptime Administrative = 4
    comptime Arm = Variant[
        _AttemptsExhausted, _CorruptPayload, _HandlerRejected, _Administrative
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def attempts_exhausted() -> Self:
        return Self(_AttemptsExhausted())

    @staticmethod
    def corrupt_payload() -> Self:
        return Self(_CorruptPayload())

    @staticmethod
    def handler_rejected(
        var detail: SharedPreparedBytes,
    ) raises QueueError -> Self:
        try:
            _ = StringSpan(from_utf8=detail.as_span())
        except:
            raise QueueError(QueueError.InvalidUtf8)
        return Self(_HandlerRejected(detail^))

    @staticmethod
    def administrative(
        var detail: SharedPreparedBytes,
    ) raises QueueError -> Self:
        try:
            _ = StringSpan(from_utf8=detail.as_span())
        except:
            raise QueueError(QueueError.InvalidUtf8)
        return Self(_Administrative(detail^))

    def kind(self) -> Int:
        if self._arm.isa[_AttemptsExhausted]():
            return Self.AttemptsExhausted
        if self._arm.isa[_CorruptPayload]():
            return Self.CorruptPayload
        if self._arm.isa[_HandlerRejected]():
            return Self.HandlerRejected
        return Self.Administrative

    def detail(self) -> Optional[Span[mut=False, UInt8, origin_of(self)]]:
        if self._arm.isa[_HandlerRejected]():
            var bytes = self._arm[_HandlerRejected].detail.as_span()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        if self._arm.isa[_Administrative]():
            var bytes = self._arm[_Administrative].detail.as_span()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        return None

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[_HandlerRejected]():
            return Self(
                _HandlerRejected(self._arm[_HandlerRejected].detail.try_clone())
            )
        if self._arm.isa[_Administrative]():
            return Self(
                _Administrative(self._arm[_Administrative].detail.try_clone())
            )
        if self._arm.isa[_AttemptsExhausted]():
            return Self.attempts_exhausted()
        return Self.corrupt_payload()

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()


@fieldwise_init
struct _Claimed(Movable):
    var token: QueueClaimToken
    var claimed_at: UtcMillis
    var lease_until: UtcMillis


@fieldwise_init
struct _Acknowledged(ImplicitlyCopyable):
    var retained_until: UtcMillis


@fieldwise_init
struct _DeadLetter(Movable):
    var reason: QueueDeadLetterReason


struct QueueRecordState(Movable, UnsafeAuditedCapture):
    comptime Ready = 1
    comptime Claimed = 2
    comptime Acknowledged = 3
    comptime DeadLetter = 4
    comptime Arm = Variant[_Ready, _Claimed, _Acknowledged, _DeadLetter]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def ready() -> Self:
        return Self(_Ready())

    @staticmethod
    def claimed(
        var token: QueueClaimToken,
        claimed_at: UtcMillis,
        lease_until: UtcMillis,
    ) -> Self:
        return Self(_Claimed(token^, claimed_at, lease_until))

    @staticmethod
    def acknowledged(retained_until: UtcMillis) -> Self:
        return Self(_Acknowledged(retained_until))

    @staticmethod
    def dead_letter(var reason: QueueDeadLetterReason) -> Self:
        return Self(_DeadLetter(reason^))

    def kind(self) -> Int:
        if self._arm.isa[_Ready]():
            return Self.Ready
        if self._arm.isa[_Claimed]():
            return Self.Claimed
        if self._arm.isa[_Acknowledged]():
            return Self.Acknowledged
        return Self.DeadLetter

    def disposition(self) -> QueueDisposition:
        if self._arm.isa[_Ready]():
            return .ready()
        if self._arm.isa[_Claimed]():
            return .claimed()
        if self._arm.isa[_Acknowledged]():
            return .acknowledged()
        return .dead_letter()

    def token(
        ref self,
    ) raises QueueError -> ref[self._arm[_Claimed].token] QueueClaimToken:
        if not self._arm.isa[_Claimed]():
            raise QueueError(QueueError.InconsistentState)
        return self._arm[_Claimed].token

    def claimed_at(self) raises QueueError -> UtcMillis:
        if not self._arm.isa[_Claimed]():
            raise QueueError(QueueError.InconsistentState)
        return self._arm[_Claimed].claimed_at

    def lease_until(self) raises QueueError -> UtcMillis:
        if not self._arm.isa[_Claimed]():
            raise QueueError(QueueError.InconsistentState)
        return self._arm[_Claimed].lease_until

    def retained_until(self) raises QueueError -> UtcMillis:
        if not self._arm.isa[_Acknowledged]():
            raise QueueError(QueueError.InconsistentState)
        return self._arm[_Acknowledged].retained_until

    def reason(
        ref self,
    ) raises QueueError -> ref[
        self._arm[_DeadLetter].reason
    ] QueueDeadLetterReason:
        if not self._arm.isa[_DeadLetter]():
            raise QueueError(QueueError.InconsistentState)
        return self._arm[_DeadLetter].reason

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[QueueClaimToken]()
        require_owned_capture[QueueDeadLetterReason]()

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[_Claimed]():
            ref value = self._arm[_Claimed]
            return Self.claimed(
                value.token.try_clone(), value.claimed_at, value.lease_until
            )
        if self._arm.isa[_Acknowledged]():
            return Self.acknowledged(self._arm[_Acknowledged].retained_until)
        if self._arm.isa[_DeadLetter]():
            return Self.dead_letter(self._arm[_DeadLetter].reason.try_clone())
        return Self.ready()


struct QueueRecord(Movable):
    var queue: PersistedQueueName
    var id: QueueMessageId
    var payload: SharedPreparedBytes
    var policy: QueueMessagePolicy
    var sequence: UInt64
    var offered_at: UtcMillis
    var available_at: UtcMillis
    var attempts: UInt32
    var state: QueueRecordState

    def __init__(
        out self,
        var queue: PersistedQueueName,
        var id: QueueMessageId,
        var payload: SharedPreparedBytes,
        policy: QueueMessagePolicy,
        sequence: UInt64,
        offered_at: UtcMillis,
        available_at: UtcMillis,
        attempts: UInt32,
        var state: QueueRecordState,
    ) raises QueueError:
        if sequence == 0:
            raise QueueError(QueueError.InvalidPolicy)
        self = Self(
            unsafe_queue=queue^,
            id=id^,
            payload=payload^,
            policy=policy,
            sequence=sequence,
            offered_at=offered_at,
            available_at=available_at,
            attempts=attempts,
            state=state^,
        )

    def __init__(
        out self,
        *,
        var unsafe_queue: PersistedQueueName,
        var id: QueueMessageId,
        var payload: SharedPreparedBytes,
        policy: QueueMessagePolicy,
        sequence: UInt64,
        offered_at: UtcMillis,
        available_at: UtcMillis,
        attempts: UInt32,
        var state: QueueRecordState,
    ):
        """Internal retention of an already validated positive sequence."""
        self.queue = unsafe_queue^
        self.id = id^
        self.payload = payload^
        self.policy = policy
        self.sequence = sequence
        self.offered_at = offered_at
        self.available_at = available_at
        self.attempts = attempts
        self.state = state^

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_queue=self.queue.try_clone(),
            id=self.id.try_clone(),
            payload=self.payload.try_clone(),
            policy=self.policy,
            sequence=self.sequence,
            offered_at=self.offered_at,
            available_at=self.available_at,
            attempts=self.attempts,
            state=self.state.try_clone(),
        )


struct QueueRetry(ImplicitlyCopyable, Movable):
    var now: UtcMillis
    var available_at: UtcMillis

    @staticmethod
    def new(
        now: UtcMillis, available_at: UtcMillis
    ) raises PersistedQueueDefinitionError -> Self:
        if available_at.value() < now.value():
            raise PersistedQueueDefinitionError.retry_before_settlement()
        return Self(unsafe_now=now, available_at=available_at)

    def __init__(out self, *, unsafe_now: UtcMillis, available_at: UtcMillis):
        self.now = unsafe_now
        self.available_at = available_at

    def __init__(
        out self, now: UtcMillis, available_at: UtcMillis
    ) raises QueueError:
        if available_at.value() < now.value():
            raise QueueError(QueueError.RetryBeforeSettlement)
        self.now = now
        self.available_at = available_at


@fieldwise_init
struct _Acknowledge(ImplicitlyCopyable):
    var at: UtcMillis


@fieldwise_init
struct _DeadLetterAction(Movable):
    var at: UtcMillis
    var reason: QueueDeadLetterReason

    def take_reason(deinit self) -> QueueDeadLetterReason:
        return self.reason^


struct QueueSettlementAction(Movable, UnsafeAuditedCapture):
    comptime Acknowledge = 1
    comptime Retry = 2
    comptime DeadLetter = 3
    comptime Arm = Variant[_Acknowledge, QueueRetry, _DeadLetterAction]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def acknowledge(at: UtcMillis) -> Self:
        return Self(_Acknowledge(at))

    @staticmethod
    def retry(retry: QueueRetry) -> Self:
        return Self(retry)

    @staticmethod
    def dead_letter(at: UtcMillis, var reason: QueueDeadLetterReason) -> Self:
        return Self(_DeadLetterAction(at, reason^))

    def kind(self) -> Int:
        if self._arm.isa[_Acknowledge]():
            return Self.Acknowledge
        if self._arm.isa[QueueRetry]():
            return Self.Retry
        return Self.DeadLetter

    def at(self) -> UtcMillis:
        if self._arm.isa[_Acknowledge]():
            return self._arm[_Acknowledge].at
        if self._arm.isa[QueueRetry]():
            return self._arm[QueueRetry].now
        return self._arm[_DeadLetterAction].at

    def available_at(self) raises QueueError -> UtcMillis:
        if not self._arm.isa[QueueRetry]():
            raise QueueError(QueueError.InconsistentState)
        return self._arm[QueueRetry].available_at

    def take_reason(deinit self) raises QueueError -> QueueDeadLetterReason:
        if not self._arm.isa[_DeadLetterAction]():
            raise QueueError(QueueError.InconsistentState)
        return self._arm^.unwrap[_DeadLetterAction]().take_reason()

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[QueueDeadLetterReason]()
