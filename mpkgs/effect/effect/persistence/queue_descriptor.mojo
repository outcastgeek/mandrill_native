"""Typed inert queue descriptions over existing codecs and queue providers."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.sys import size_of
from .queue_types import (
    PersistedQueueName,
    QueueMessageId,
    QueueMessagePolicy,
    QueueOffer,
    QueueOfferOutcome,
    QueueClaim,
    QueueClaimToken,
    QueueClaimOptions,
    QueueSettlementAction,
    QueueRecord,
    QueueError,
    PersistedQueueDefinitionError,
    _queue_bytes,
)
from .queue_store import (
    HasPersistedQueueStore,
    PersistedQueueStore,
    QueueRequest,
    QueueResponse,
    _QueueCall,
)
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
    RuntimeErrorMapTarget,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..schema.codec_parts.boxed import BoxedPureCodec
from ..schema.json import JsonValue
from ..encoding.schema_binary.codec import SchemaBinary
from ..encoding.schema_binary.types import (
    BinaryIdentity,
    BinaryLimits,
    BinaryError,
)
from ..encoding.bytes import SharedPreparedBytes, PreparedBytePool, ByteBuffer
from ..data.primary_key import KeyDomain, StableKey, KeyError
from ..memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
    SharedSlot,
    Reservation,
    _checked_add,
)
from ..memory.buffer import PreparedValues
from ..runtime.poll import RunContext
from ..time.duration import UtcMillis


@fieldwise_init
struct _Applied(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _StaleClaim(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Missing(ImplicitlyCopyable):
    pass


struct QueueSettlement(Copyable, Movable):
    comptime Arm = Variant[_Applied, _StaleClaim, _Missing]
    var _arm: Self.Arm

    def __init__(out self, *, var arm: Self.Arm):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def applied() -> Self:
        return Self(arm=Self.Arm(_Applied()))

    @staticmethod
    def stale_claim() -> Self:
        return Self(arm=Self.Arm(_StaleClaim()))

    @staticmethod
    def missing() -> Self:
        return Self(arm=Self.Arm(_Missing()))

    def is_applied(self) -> Bool:
        return self._arm.isa[_Applied]()

    def is_stale_claim(self) -> Bool:
        return self._arm.isa[_StaleClaim]()

    def is_missing(self) -> Bool:
        return self._arm.isa[_Missing]()

    def kind(self) -> Int:
        if self.is_applied():
            return 1
        if self.is_stale_claim():
            return 2
        return 3


struct QueueScan(ImplicitlyCopyable):
    var after_sequence: Optional[UInt64]
    var limit: Int

    def __init__(
        out self, after_sequence: Optional[UInt64], limit: Int
    ) raises QueueError:
        if limit <= 0 or (after_sequence and after_sequence.value() == 0):
            raise QueueError(QueueError.InvalidPolicy)
        self.after_sequence = after_sequence
        self.limit = limit


struct QueueRequeueAttempts(ImplicitlyCopyable):
    var _reset: Bool

    def __init__(out self, *, unsafe_reset: Bool):
        self._reset = unsafe_reset

    @staticmethod
    def preserve() -> Self:
        return Self(unsafe_reset=False)

    @staticmethod
    def reset() -> Self:
        return Self(unsafe_reset=True)

    def is_reset(self) -> Bool:
        return self._reset


struct QueueRequeue(ImplicitlyCopyable):
    var _now: UtcMillis
    var _available_at: UtcMillis
    var _attempts: QueueRequeueAttempts

    @staticmethod
    def new(
        now: UtcMillis, available_at: UtcMillis, attempts: QueueRequeueAttempts
    ) raises PersistedQueueDefinitionError -> Self:
        if available_at.value() < now.value():
            raise PersistedQueueDefinitionError.retry_before_settlement()
        return Self(
            unsafe_now=now, available_at=available_at, attempts=attempts
        )

    def __init__(
        out self,
        *,
        unsafe_now: UtcMillis,
        available_at: UtcMillis,
        attempts: QueueRequeueAttempts,
    ):
        self._now = unsafe_now
        self._available_at = available_at
        self._attempts = attempts

    def __init__(
        out self,
        now: UtcMillis,
        available_at: UtcMillis,
        attempts: QueueRequeueAttempts,
    ) raises QueueError:
        if available_at.value() < now.value():
            raise QueueError(QueueError.RetryBeforeSettlement)
        self._now = now
        self._available_at = available_at
        self._attempts = attempts

    def now(self) -> UtcMillis:
        return self._now

    def available_at(self) -> UtcMillis:
        return self._available_at

    def attempts(self) -> QueueRequeueAttempts:
        return self._attempts


@fieldwise_init
struct _Requeued(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Exhausted(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _NotDeadLetter(ImplicitlyCopyable):
    pass


struct QueueRequeueOutcome(Copyable, Movable):
    comptime Arm = Variant[_Requeued, _Exhausted, _NotDeadLetter, _Missing]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def requeued() -> Self:
        return Self(_Requeued())

    @staticmethod
    def attempts_exhausted() -> Self:
        return Self(_Exhausted())

    @staticmethod
    def not_dead_letter() -> Self:
        return Self(_NotDeadLetter())

    @staticmethod
    def missing() -> Self:
        return Self(_Missing())

    def is_requeued(self) -> Bool:
        return self._arm.isa[_Requeued]()

    def is_attempts_exhausted(self) -> Bool:
        return self._arm.isa[_Exhausted]()

    def is_not_dead_letter(self) -> Bool:
        return self._arm.isa[_NotDeadLetter]()

    def is_missing(self) -> Bool:
        return self._arm.isa[_Missing]()


struct QueueOperation(ImplicitlyCopyable):
    var _kind: Int

    def __init__(out self, *, unsafe_kind: Int):
        self._kind = unsafe_kind

    comptime Offer = Self(unsafe_kind=0)
    comptime Claim = Self(unsafe_kind=1)
    comptime Settle = Self(unsafe_kind=2)
    comptime Requeue = Self(unsafe_kind=3)
    comptime Cleanup = Self(unsafe_kind=4)

    def kind(self) -> Int:
        return self._kind


@fieldwise_init
struct QueueUncertain[B: Movable & Deinitable](Movable):
    var operation: QueueOperation
    var queue: PersistedQueueName
    var id: Optional[QueueMessageId]
    var source: Self.B

    def into_parts(
        deinit self,
    ) -> Tuple[
        QueueOperation, PersistedQueueName, Optional[QueueMessageId], Self.B
    ]:
        return self.operation, self.queue^, self.id^, self.source^


@fieldwise_init
struct _Encoding(Movable):
    var error: BinaryError

    def take(deinit self) -> BinaryError:
        return self.error^


@fieldwise_init
struct _Backend[B: Movable & Deinitable](Movable):
    var error: Self.B

    def take(deinit self) -> Self.B:
        return self.error^


@fieldwise_init
struct _WrongQueue(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Consumed(ImplicitlyCopyable):
    pass


struct PersistedQueueError[B: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        _Encoding,
        _WrongQueue,
        _Consumed,
        _Backend[Self.B],
        QueueUncertain[Self.B],
    ]
    var _arm: Self.Arm

    def __init__(out self, *, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()

    @staticmethod
    def encoding(var error: BinaryError) -> Self:
        return Self(arm=Self.Arm(_Encoding(error^)))

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.encoding(BinaryError.backing(error))

    @staticmethod
    def wrong_queue() -> Self:
        return Self(arm=Self.Arm(_WrongQueue()))

    @staticmethod
    def input_consumed() -> Self:
        return Self(arm=Self.Arm(_Consumed()))

    @staticmethod
    def backend(var error: Self.B) -> Self:
        return Self(arm=Self.Arm(_Backend(error^)))

    @staticmethod
    def uncertain(
        var queue: PersistedQueueName,
        var id: Optional[QueueMessageId],
        var source: Self.B,
        operation: QueueOperation = QueueOperation.Offer,
    ) -> Self:
        return Self(
            arm=Self.Arm(QueueUncertain(operation, queue^, id^, source^))
        )

    def is_encoding(self) -> Bool:
        return self._arm.isa[_Encoding]()

    def is_wrong_queue(self) -> Bool:
        return self._arm.isa[_WrongQueue]()

    def is_input_consumed(self) -> Bool:
        return self._arm.isa[_Consumed]()

    def is_backend(self) -> Bool:
        return self._arm.isa[_Backend[Self.B]]()

    def is_uncertain(self) -> Bool:
        return self._arm.isa[QueueUncertain[Self.B]]()

    def take_encoding(deinit self) raises Self -> BinaryError:
        if not self.is_encoding():
            raise self^
        return self._arm^.unwrap[_Encoding]().take()

    def take_uncertain(deinit self) raises Self -> QueueUncertain[Self.B]:
        if not self.is_uncertain():
            raise self^
        return self._arm^.unwrap[QueueUncertain[Self.B]]()

    def take_backend(deinit self) raises Self -> Self.B:
        if not self.is_backend():
            raise self^
        return self._arm^.unwrap[_Backend[Self.B]]().take()


def _freeze(
    bytes: Span[mut=False, UInt8, _], memory: PreparedMemory
) raises MemoryError -> SharedPreparedBytes:
    return _queue_bytes(bytes, memory)


@fieldwise_init
struct _TypedQueue[P: Movable & Deinitable, D: KeyDomain](
    Movable, UnsafeAuditedCapture
):
    var name: PersistedQueueName
    var payload: BoxedPureCodec[Self.P, JsonValue]
    var binary: SchemaBinary
    var policy: QueueMessagePolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        # These codec/binary metadata owners contain no application borrows.
        require_owned_capture[Self.P]()
        require_owned_capture[BoxedPureCodec[Self.P, JsonValue]]()


@fieldwise_init
struct PersistedQueue[P: Movable & Deinitable, D: KeyDomain](
    Movable, UnsafeAuditedCapture
):
    var _inner: SharedSlot[_TypedQueue[Self.P, Self.D]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_TypedQueue[Self.P, Self.D]]()

    @staticmethod
    def new(
        var name: PersistedQueueName,
        var payload: BoxedPureCodec[Self.P, JsonValue],
        var identity: BinaryIdentity,
        limits: BinaryLimits,
        policy: QueueMessagePolicy,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        var ast = payload.ast().try_clone()
        var binary = SchemaBinary.new(ast^, identity^, limits)
        return Self(
            memory.reserve[_TypedQueue[Self.P, Self.D]]()
            .initialize(
                _TypedQueue[Self.P, Self.D](name^, payload^, binary^, policy)
            )
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._inner.try_clone())

    def name(ref self) -> ref[self] PersistedQueueName:
        return Pointer[PersistedQueueName, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self._inner.value().name))
        )[]

    def encode_payload(
        self, value: Self.P, memory: PreparedMemory
    ) raises BinaryError -> SharedPreparedBytes:
        var json: JsonValue
        try:
            json = self._inner.value().payload.encode_unconfigured(value)
        except issue:
            raise BinaryError.schema(issue^)
        var bytes = self._inner.value().binary.encode_json(json, memory)
        try:
            return _freeze(bytes.as_slice(), memory)
        except error:
            raise BinaryError.backing(error)

    def decode_payload(
        self, bytes: Span[mut=False, UInt8, _], memory: PreparedMemory
    ) raises BinaryError -> Self.P:
        var json = self._inner.value().binary.decode_json(bytes, memory)
        try:
            return self._inner.value().payload.decode_unconfigured(json)
        except issue:
            raise BinaryError.schema(issue^)

    def offer[
        R: HasMemory & HasPersistedQueueStore, F: def() -> Self.P
    ](
        self,
        construction: EffectConstruction[
            PersistedQueueError[R.QueueStore.Error], R
        ],
        var id: StableKey[Self.D],
        var payload: F,
        offered_at: UtcMillis,
        available_at: UtcMillis,
    ) -> Effect[QueueOfferOutcome, PersistedQueueError[R.QueueStore.Error], R]:
        require_owned_capture[F]()
        try:
            var input = _Offer[Self.P, Self.D, F, R](
                self.try_clone(),
                id^,
                payload^,
                offered_at,
                available_at,
                construction.try_clone(),
            )
            var next = construction.try_clone()
            var encoded = Effect[
                QueueOffer, PersistedQueueError[R.QueueStore.Error], R
            ]._leaf_with_storage[
                _Offer[Self.P, Self.D, F, R], _encode[Self.P, Self.D, F, R]
            ](
                construction, input^
            )
            return encoded^.flat_map_with_storage[
                EffectConstruction[PersistedQueueError[R.QueueStore.Error], R],
                QueueOfferOutcome,
                _dispatch[R],
            ](construction, next^)
        except error:
            return .construction_refused(construction, error^)

    def claim[
        R: HasMemory & HasPersistedQueueStore
    ](
        self,
        construction: EffectConstruction[
            PersistedQueueError[R.QueueStore.Error], R
        ],
        var options: QueueClaimOptions,
    ) -> Effect[
        PreparedValues[QueueClaim], PersistedQueueError[R.QueueStore.Error], R
    ]:
        try:
            return (
                Effect[NoneType, PersistedQueueError[R.QueueStore.Error], R]
                .sync_with_storage[NoneType, _unit](construction, None)
                .flat_map_with_storage[
                    _Claim[R], PreparedValues[QueueClaim], _claim[R]
                ](
                    construction,
                    _Claim[R](
                        self.name().try_clone(),
                        options^,
                        construction.try_clone(),
                    ),
                )
            )
        except error:
            return .construction_refused(construction, error^)

    def settle[
        R: HasMemory & HasPersistedQueueStore
    ](
        self,
        construction: EffectConstruction[
            PersistedQueueError[R.QueueStore.Error], R
        ],
        var token: QueueClaimToken,
        var action: QueueSettlementAction,
    ) -> Effect[QueueSettlement, PersistedQueueError[R.QueueStore.Error], R]:
        if not _equal(self.name().as_bytes(), token.queue.as_bytes()):
            return .fail_with_storage[
                NoneType, _wrong_queue[R.QueueStore.Error]
            ](construction, None)
        try:
            var input = (
                construction.memory()
                .reserve[_Action]()
                .initialize(_Action(BlockingSpinLock(), Optional(action^)))
                .share()
            )
            return (
                Effect[NoneType, PersistedQueueError[R.QueueStore.Error], R]
                .sync_with_storage[NoneType, _unit](construction, None)
                .flat_map_with_storage[_Settle[R], QueueSettlement, _settle[R]](
                    construction,
                    _Settle[R](token^, input^, construction.try_clone()),
                )
            )
        except error:
            return .construction_refused(construction, error^)

    def inspect[
        R: HasMemory & HasPersistedQueueStore
    ](
        self,
        construction: EffectConstruction[
            PersistedQueueError[R.QueueStore.Error], R
        ],
        var id: StableKey[Self.D],
    ) -> Effect[
        Optional[QueueRecord], PersistedQueueError[R.QueueStore.Error], R
    ]:
        try:
            var capture = _Inspect[Self.D, R](
                self.name().try_clone(), id^, construction.try_clone()
            )
            return (
                Effect[NoneType, PersistedQueueError[R.QueueStore.Error], R]
                .sync_with_storage[NoneType, _unit](construction, None)
                .flat_map_with_storage[
                    _Inspect[Self.D, R],
                    Optional[QueueRecord],
                    _inspect[Self.D, R],
                ](construction, capture^)
            )
        except error:
            return .construction_refused(construction, error^)

    def dead_letters[
        R: HasMemory & HasPersistedQueueStore
    ](
        self,
        construction: EffectConstruction[
            PersistedQueueError[R.QueueStore.Error], R
        ],
        scan: QueueScan,
    ) -> Effect[
        PreparedValues[QueueRecord], PersistedQueueError[R.QueueStore.Error], R
    ]:
        try:
            var capture = _DeadLetters[R](
                self.name().try_clone(), scan, construction.try_clone()
            )
            return (
                Effect[NoneType, PersistedQueueError[R.QueueStore.Error], R]
                .sync_with_storage[NoneType, _unit](construction, None)
                .flat_map_with_storage[
                    _DeadLetters[R],
                    PreparedValues[QueueRecord],
                    _dead_letters[R],
                ](construction, capture^)
            )
        except error:
            return .construction_refused(construction, error^)

    def requeue[
        R: HasMemory & HasPersistedQueueStore
    ](
        self,
        construction: EffectConstruction[
            PersistedQueueError[R.QueueStore.Error], R
        ],
        var id: StableKey[Self.D],
        request: QueueRequeue,
    ) -> Effect[
        QueueRequeueOutcome, PersistedQueueError[R.QueueStore.Error], R
    ]:
        try:
            var once = construction.capture(
                _RequeueInput(BlockingSpinLock(), Optional(request))
            )
            var capture = _Requeue[Self.D, R](
                self.name().try_clone(), id^, once^, construction.try_clone()
            )
            return (
                Effect[NoneType, PersistedQueueError[R.QueueStore.Error], R]
                .sync_with_storage[NoneType, _unit](construction, None)
                .flat_map_with_storage[
                    _Requeue[Self.D, R],
                    QueueRequeueOutcome,
                    _requeue[Self.D, R],
                ](construction, capture^)
            )
        except error:
            return .construction_refused(construction, error^)

    def decode_claim(
        self, var claim: QueueClaim, memory: PreparedMemory
    ) raises QueueDecodeFailure -> DecodedQueueClaim[Self.P]:
        if not _equal(self.name().as_bytes(), claim.token.queue.as_bytes()):
            raise QueueDecodeFailure(claim^, QueueClaimError.wrong_queue())
        try:
            StableKey[Self.D].validate_encoded(claim.token.id.as_bytes())
        except error:
            raise QueueDecodeFailure(
                claim^, QueueClaimError.invalid_identity(error)
            )
        var payload: Self.P
        try:
            payload = self.decode_payload(claim.payload.as_span(), memory)
        except error:
            raise QueueDecodeFailure(claim^, QueueClaimError.decode(error^))
        return DecodedQueueClaim[Self.P](claim^, payload^)

    def cleanup[
        R: HasMemory & HasPersistedQueueStore
    ](
        self,
        construction: EffectConstruction[
            PersistedQueueError[R.QueueStore.Error], R
        ],
        now: UtcMillis,
    ) -> Effect[Int, PersistedQueueError[R.QueueStore.Error], R]:
        try:
            var capture = _Cleanup[R](
                self.name().try_clone(), now, construction.try_clone()
            )
            return (
                Effect[NoneType, PersistedQueueError[R.QueueStore.Error], R]
                .sync_with_storage[NoneType, _unit](construction, None)
                .flat_map_with_storage[_Cleanup[R], Int, _cleanup[R]](
                    construction, capture^
                )
            )
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _Offer[
    P: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> P,
    R: HasMemory & HasPersistedQueueStore,
](Movable, UnsafeAuditedCapture):
    var queue: PersistedQueue[Self.P, Self.D]
    var id: StableKey[Self.D]
    var payload: Self.F
    var offered: UtcMillis
    var available: UtcMillis
    var construction: EffectConstruction[
        PersistedQueueError[Self.R.QueueStore.Error], Self.R
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.F]()


def _encode[
    P: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> P,
    R: HasMemory & HasPersistedQueueStore,
](capture: _Offer[P, D, F, R], mut env: R) -> Outcome[
    QueueOffer, PersistedQueueError[R.QueueStore.Error]
]:
    comptime Error = PersistedQueueError[R.QueueStore.Error]
    var value = capture.payload()
    var bytes: SharedPreparedBytes
    try:
        bytes = capture.queue.encode_payload(value, env.memory())
    except error:
        return .failure(Error.encoding(error^))
    try:
        var name = capture.queue.name().try_clone()
        var id = QueueMessageId.from_key(capture.id.try_clone())
        return .success(
            QueueOffer(
                name^,
                id^,
                bytes^,
                capture.queue._inner.value().policy,
                capture.offered,
                capture.available,
            )
        )
    except error:
        return .failure(Error.memory(error))


@fieldwise_init
struct _Input(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var request: Optional[QueueRequest]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[QueueRequest]()


def _start[
    R: HasMemory & HasPersistedQueueStore
](
    input: SharedSlot[_Input], mut env: R, context: RunContext
) raises MemoryError -> _QueueCall[R.QueueStore]:
    var request: QueueRequest
    var pointer = input._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if not pointer[].request:
            return _QueueCall[R.QueueStore](
                None,
                FailureReason[R.QueueStore.Error].defected(
                    Defect.library(LibraryDefect.BindingConsumed)
                ),
            )
        request = pointer[].request.take()
    return _QueueCall[R.QueueStore](
        env.persisted_queue_store().start(request^), None
    )


@fieldwise_init
struct _Alias(Movable, UnsafeAuditedCapture):
    var queue: PersistedQueueName
    var id: Optional[QueueMessageId]
    var operation: QueueOperation

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def into_parts(
        deinit self,
    ) -> Tuple[PersistedQueueName, Optional[QueueMessageId], QueueOperation]:
        return self.queue^, self.id^, self.operation


@fieldwise_init
struct _Mapping[B: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var metadata: _Alias
    var memory: PreparedMemory
    var original: Optional[Reservation[Exit[QueueResponse, Self.B]]]
    var uncertain: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()


def _map_response[
    B: Movable & Deinitable,
    A: Movable & Deinitable,
    extract: def(var QueueResponse) thin -> Optional[A],
](capture: SharedSlot[_Mapping[B]], var exit: Exit[QueueResponse, B]) -> Exit[
    A, PersistedQueueError[B]
]:
    comptime Error = PersistedQueueError[B]
    var reason: FailureReason[B]
    try:
        var response = exit^.take()
        var value = extract(response^)
        if value:
            return .success(value.take())
        return .failure(
            FailureReason[Error].defected(
                Defect.library(LibraryDefect.MissingInterpreterOutcome)
            )
        )
    except failure:
        reason = failure^
    var pointer = capture._unsafe_mut_pointer()
    var original: Optional[Reservation[Exit[QueueResponse, B]]] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].original:
            original = pointer[].original.take()
    if not original:
        return .failure(
            FailureReason[Error].defected(
                Defect.library(LibraryDefect.BindingConsumed)
            )
        )
    if not capture.value().uncertain:
        var target: RuntimeErrorMapTarget[Error]
        try:
            target = RuntimeErrorMapTarget[Error](
                capture.value().memory, reason.cleanup_count()
            )
        except error:
            var source = (
                original.take()
                .initialize(Exit[QueueResponse, B].failure(reason^))
                .erase()
            )
            return .failure(
                .refused(
                    Refusal.with_source_cause(
                        error.requested,
                        error.available,
                        0,
                        error.code,
                        unsafe_source=source^,
                    )
                )
            )

        def backend(var error: B) -> Error:
            return Error.backend(error^)

        return .failure(reason^._unsafe_map_error_target_with(target, backend))
    var needed = reason.cleanup_count()
    var aliases: PreparedValues[_Alias]
    var target: RuntimeErrorMapTarget[Error]
    try:
        aliases = PreparedValues[_Alias](
            capture.value().memory, _checked_add(needed, 1)
        )
        for _ in range(needed + 1):
            var id: Optional[QueueMessageId] = None
            if capture.value().metadata.id:
                id = capture.value().metadata.id.value().try_clone()
            aliases.append(
                _Alias(
                    capture.value().metadata.queue.try_clone(),
                    id^,
                    capture.value().metadata.operation,
                )
            )
        target = RuntimeErrorMapTarget[Error](capture.value().memory, needed)
    except error:
        var source = (
            original.take()
            .initialize(Exit[QueueResponse, B].failure(reason^))
            .erase()
        )
        return .failure(
            FailureReason[Error].refused(
                Refusal.with_source_cause(
                    error.requested,
                    error.available,
                    0,
                    error.code,
                    unsafe_source=source^,
                )
            )
        )

    def map_error(var error: B) {mut aliases} -> Error:
        var alias = aliases.pop_front()
        var queue, id, operation = alias.take().into_parts()
        return Error.uncertain(queue^, id^, error^, operation)

    return .failure(reason^._unsafe_map_error_target_with(target, map_error))


def _offered(var response: QueueResponse) -> Optional[QueueOfferOutcome]:
    return response.offered.take()


def _claimed(
    var response: QueueResponse,
) -> Optional[PreparedValues[QueueClaim]]:
    return response.claims.take()


def _settled(var response: QueueResponse) -> Optional[QueueSettlement]:
    if response.kind != QueueRequest.Settle:
        return None
    if response.settlement == 1:
        return QueueSettlement.applied()
    if response.settlement == 2:
        return QueueSettlement.stale_claim()
    if response.settlement == 3:
        return QueueSettlement.missing()
    return None


def _dispatch_request[
    R: HasMemory & HasPersistedQueueStore,
    A: Movable & Deinitable,
    extract: def(var QueueResponse) thin -> Optional[A],
](
    construction: EffectConstruction[
        PersistedQueueError[R.QueueStore.Error], R
    ],
    var request: QueueRequest,
    var metadata: _Alias,
    uncertain: Bool = True,
) -> Effect[A, PersistedQueueError[R.QueueStore.Error], R]:
    try:
        var memory = construction.memory().try_clone()
        var original = memory.reserve[Exit[QueueResponse, R.QueueStore.Error]]()
        var mapping = (
            memory.reserve[_Mapping[R.QueueStore.Error]]()
            .initialize(
                _Mapping[R.QueueStore.Error](
                    BlockingSpinLock(),
                    metadata^,
                    memory.try_clone(),
                    Optional(original^),
                    uncertain,
                )
            )
            .share()
        )
        var input = (
            memory.reserve[_Input]()
            .initialize(_Input(BlockingSpinLock(), Optional(request^)))
            .share()
        )
        var backend = Effect[
            QueueResponse, R.QueueStore.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_Input], _QueueCall[R.QueueStore], _start[R]
        ](
            input^, memory
        )
        return backend^.fold_exit_with_storage[
            SharedSlot[_Mapping[R.QueueStore.Error]],
            A,
            PersistedQueueError[R.QueueStore.Error],
            _map_response[R.QueueStore.Error, A, extract],
        ](construction, mapping^)
    except error:
        return .construction_refused(construction, error^)


def _dispatch[
    R: HasMemory & HasPersistedQueueStore
](
    construction: EffectConstruction[
        PersistedQueueError[R.QueueStore.Error], R
    ],
    var offer: QueueOffer,
    mut env: R,
) -> Effect[QueueOfferOutcome, PersistedQueueError[R.QueueStore.Error], R]:
    try:
        var metadata = _Alias(
            offer.queue.try_clone(),
            Optional(offer.id.try_clone()),
            QueueOperation.Offer,
        )
        return _dispatch_request[R, QueueOfferOutcome, _offered](
            construction, QueueRequest.offer(offer^), metadata^
        )
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _Claim[R: HasMemory & HasPersistedQueueStore](Movable):
    var queue: PersistedQueueName
    var options: QueueClaimOptions
    var construction: EffectConstruction[
        PersistedQueueError[Self.R.QueueStore.Error], Self.R
    ]


def _claim[
    R: HasMemory & HasPersistedQueueStore
](capture: _Claim[R], var unused: NoneType, mut env: R) -> Effect[
    PreparedValues[QueueClaim], PersistedQueueError[R.QueueStore.Error], R
]:
    var owner: type_of(capture.options.owner)
    try:
        owner = capture.options.owner.try_clone()
    except error:
        return .construction_refused(capture.construction, error^)
    var options: QueueClaimOptions
    try:
        # The saved options are immutable; each evaluation acquires a fresh owner alias.
        options = QueueClaimOptions(
            owner^,
            capture.options.now,
            capture.options.lease_until,
            capture.options.limit,
        )
    except error:
        return .from_exit_once_with_storage(
            capture.construction,
            .failure(
                FailureReason[PersistedQueueError[R.QueueStore.Error]].defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
        )
    try:
        var metadata = _Alias(
            capture.queue.try_clone(), None, QueueOperation.Claim
        )
        return _dispatch_request[R, PreparedValues[QueueClaim], _claimed](
            capture.construction,
            QueueRequest.claim(
                capture.queue.try_clone(), options^, env.memory().try_clone()
            ),
            metadata^,
        )
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct _Settle[R: HasMemory & HasPersistedQueueStore](Movable):
    var token: QueueClaimToken
    var action: SharedSlot[_Action]
    var construction: EffectConstruction[
        PersistedQueueError[Self.R.QueueStore.Error], Self.R
    ]


@fieldwise_init
struct _Action(Movable):
    var gate: BlockingSpinLock
    var value: Optional[QueueSettlementAction]


def _consumed[
    B: Movable & Deinitable
](unused: NoneType) -> PersistedQueueError[B]:
    return .input_consumed()


def _wrong_queue[
    B: Movable & Deinitable
](unused: NoneType) -> PersistedQueueError[B]:
    return .wrong_queue()


def _settle[
    R: HasMemory & HasPersistedQueueStore
](capture: _Settle[R], var unused: NoneType, mut env: R) -> Effect[
    QueueSettlement, PersistedQueueError[R.QueueStore.Error], R
]:
    var action: Optional[QueueSettlementAction] = None
    var pointer = capture.action._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            action = pointer[].value.take()
    if not action:
        return .fail_with_storage[NoneType, _consumed[R.QueueStore.Error]](
            capture.construction, None
        )
    try:
        var metadata = _Alias(
            capture.token.queue.try_clone(),
            Optional(capture.token.id.try_clone()),
            QueueOperation.Settle,
        )
        return _dispatch_request[R, QueueSettlement, _settled](
            capture.construction,
            QueueRequest.settle(capture.token.try_clone(), action.take()),
            metadata^,
        )
    except error:
        return .construction_refused(capture.construction, error^)


def _equal(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    if len(left) != len(right):
        return False
    for index in range(len(left)):
        if left[index] != right[index]:
            return False
    return True


struct QueueClaimError(Movable):
    var _arm: Variant[_WrongQueue, KeyError, BinaryError]

    def __init__(
        out self, var arm: Variant[_WrongQueue, KeyError, BinaryError]
    ):
        self._arm = arm^

    @staticmethod
    def wrong_queue() -> Self:
        return Self(_WrongQueue())

    @staticmethod
    def invalid_identity(error: KeyError) -> Self:
        return Self(error.copy())

    @staticmethod
    def decode(var error: BinaryError) -> Self:
        return Self(error^)

    def is_wrong_queue(self) -> Bool:
        return self._arm.isa[_WrongQueue]()

    def is_invalid_identity(self) -> Bool:
        return self._arm.isa[KeyError]()

    def is_decode(self) -> Bool:
        return self._arm.isa[BinaryError]()

    def take_invalid_identity(deinit self) raises Self -> KeyError:
        if not self.is_invalid_identity():
            raise self^
        return self._arm^.unwrap[KeyError]()

    def take_decode(deinit self) raises Self -> BinaryError:
        if not self.is_decode():
            raise self^
        return self._arm^.unwrap[BinaryError]()


@fieldwise_init
struct QueueDecodeFailure(Movable):
    var claim: QueueClaim
    var error: QueueClaimError

    def into_parts(deinit self) -> Tuple[QueueClaim, QueueClaimError]:
        return self.claim^, self.error^


@fieldwise_init
struct DecodedQueueClaim[P: Movable & Deinitable](Movable):
    var claim: QueueClaim
    var payload: Self.P

    def into_parts(deinit self) -> Tuple[QueueClaim, Self.P]:
        return self.claim^, self.payload^


def _unit(unused: NoneType) -> NoneType:
    return None


__extension QueueResponse:
    def into_record(deinit self) -> Optional[QueueRecord]:
        return self.record^

    def into_records(deinit self) -> Optional[PreparedValues[QueueRecord]]:
        return self.records^


def _inspected(var response: QueueResponse) -> Optional[Optional[QueueRecord]]:
    if response.kind != QueueRequest.Inspect:
        return None
    return Optional[Optional[QueueRecord]](response^.into_record())


def _dead_records(
    var response: QueueResponse,
) -> Optional[PreparedValues[QueueRecord]]:
    if response.kind != QueueRequest.DeadLetters:
        return None
    return response^.into_records()


def _requeued(var response: QueueResponse) -> Optional[QueueRequeueOutcome]:
    if response.kind != QueueRequest.Requeue:
        return None
    if response.settlement == 1:
        return QueueRequeueOutcome.requeued()
    if response.settlement == 5:
        return QueueRequeueOutcome.attempts_exhausted()
    if response.settlement == 4:
        return QueueRequeueOutcome.not_dead_letter()
    if response.settlement == 3:
        return QueueRequeueOutcome.missing()
    return None


@fieldwise_init
struct _Inspect[D: KeyDomain, R: HasMemory & HasPersistedQueueStore](Movable):
    var queue: PersistedQueueName
    var id: StableKey[Self.D]
    var construction: EffectConstruction[
        PersistedQueueError[Self.R.QueueStore.Error], Self.R
    ]


def _inspect[
    D: KeyDomain, R: HasMemory & HasPersistedQueueStore
](capture: _Inspect[D, R], var unused: NoneType, mut env: R) -> Effect[
    Optional[QueueRecord], PersistedQueueError[R.QueueStore.Error], R
]:
    try:
        var id = QueueMessageId.from_key(capture.id.try_clone())
        var metadata = _Alias(
            capture.queue.try_clone(), None, QueueOperation.Offer
        )
        return _dispatch_request[R, Optional[QueueRecord], _inspected](
            capture.construction,
            QueueRequest.inspect(capture.queue.try_clone(), id^),
            metadata^,
            False,
        )
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct _DeadLetters[R: HasMemory & HasPersistedQueueStore](Movable):
    var queue: PersistedQueueName
    var scan: QueueScan
    var construction: EffectConstruction[
        PersistedQueueError[Self.R.QueueStore.Error], Self.R
    ]


def _dead_letters[
    R: HasMemory & HasPersistedQueueStore
](capture: _DeadLetters[R], var unused: NoneType, mut env: R) -> Effect[
    PreparedValues[QueueRecord], PersistedQueueError[R.QueueStore.Error], R
]:
    var after = UInt64(0)
    if capture.scan.after_sequence:
        after = capture.scan.after_sequence.value()
    try:
        var request = QueueRequest.dead_letters(
            capture.queue.try_clone(),
            after,
            capture.scan.limit,
            env.memory().try_clone(),
        )
        var metadata = _Alias(
            capture.queue.try_clone(), None, QueueOperation.Offer
        )
        return _dispatch_request[R, PreparedValues[QueueRecord], _dead_records](
            capture.construction, request^, metadata^, False
        )
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct _RequeueInput(Movable):
    var gate: BlockingSpinLock
    var request: Optional[QueueRequeue]


@fieldwise_init
struct _Requeue[D: KeyDomain, R: HasMemory & HasPersistedQueueStore](Movable):
    var queue: PersistedQueueName
    var id: StableKey[Self.D]
    var request: SharedSlot[_RequeueInput]
    var construction: EffectConstruction[
        PersistedQueueError[Self.R.QueueStore.Error], Self.R
    ]


def _requeue[
    D: KeyDomain, R: HasMemory & HasPersistedQueueStore
](capture: _Requeue[D, R], var unused: NoneType, mut env: R) -> Effect[
    QueueRequeueOutcome, PersistedQueueError[R.QueueStore.Error], R
]:
    var request: Optional[QueueRequeue] = None
    var pointer = capture.request._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].request:
            request = pointer[].request.take()
    if not request:
        return .fail_with_storage[NoneType, _consumed[R.QueueStore.Error]](
            capture.construction, None
        )
    var selected = request.take()
    try:
        var id = QueueMessageId.from_key(capture.id.try_clone())
        var metadata = _Alias(
            capture.queue.try_clone(),
            Optional(id.try_clone()),
            QueueOperation.Requeue,
        )
        var input = QueueRequest.requeue(
            capture.queue.try_clone(),
            id^,
            selected.now(),
            selected.available_at(),
            reset_attempts=selected.attempts().is_reset(),
        )
        return _dispatch_request[R, QueueRequeueOutcome, _requeued](
            capture.construction, input^, metadata^
        )
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct _Cleanup[R: HasMemory & HasPersistedQueueStore](Movable):
    var queue: PersistedQueueName
    var now: UtcMillis
    var construction: EffectConstruction[
        PersistedQueueError[Self.R.QueueStore.Error], Self.R
    ]


def _cleaned(var response: QueueResponse) -> Optional[Int]:
    if response.kind != QueueRequest.Cleanup or response.count < 0:
        return None
    return response.count


def _cleanup[
    R: HasMemory & HasPersistedQueueStore
](capture: _Cleanup[R], var unused: NoneType, mut env: R) -> Effect[
    Int, PersistedQueueError[R.QueueStore.Error], R
]:
    try:
        var metadata = _Alias(
            capture.queue.try_clone(), None, QueueOperation.Cleanup
        )
        return _dispatch_request[R, Int, _cleaned](
            capture.construction,
            QueueRequest.cleanup(capture.queue.try_clone(), capture.now),
            metadata^,
        )
    except error:
        return .construction_refused(capture.construction, error^)
