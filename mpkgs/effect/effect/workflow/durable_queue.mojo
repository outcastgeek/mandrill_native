"""Typed queue handoff: record a deferred result before fenced acknowledgement."""
from std.utils import Variant
from ..persistence.queue_descriptor import (
    PersistedQueue,
    PersistedQueueError,
    QueueDecodeFailure,
    DecodedQueueClaim,
    QueueSettlement,
    QueueScan,
    QueueRequeue,
    QueueRequeueOutcome,
    _equal,
)
from ..persistence.queue_store import (
    HasPersistedQueueStore,
    DurablePersistedQueueStore,
)
from ..persistence.queue_types import (
    QueueOfferOutcome,
    QueueClaimOptions,
    QueueClaim,
    QueueClaimToken,
    QueueRetry,
    QueueDeadLetterReason,
    QueueSettlementAction,
    QueueRecord,
)
from ..data.primary_key import KeyDomain, StableKey
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError, PreparedMemory, SharedSlot
from ..memory.buffer import PreparedValues
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.outcome import Outcome
from ..core.encoded import EncodedBytes
from .signals import RecordedSignal
from ..time.duration import UtcMillis
from .types import HasWorkflowEngine, DurableWorkflowEngine
from .durable_deferred import DurableDeferred, DurableSignalError


@fieldwise_init
struct _Queue[Q: Movable & Deinitable](Movable):
    var cause: PersistedQueueError[Self.Q]

    def take(deinit self) -> PersistedQueueError[Self.Q]:
        return self.cause^


@fieldwise_init
struct _Signal[E: Movable & Deinitable](Movable):
    var cause: DurableSignalError[Self.E]

    def take(deinit self) -> DurableSignalError[Self.E]:
        return self.cause^


@fieldwise_init
struct _RunMismatch(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _WrongQueue(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _StaleClaim(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _MissingClaim(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _ResultMissing(ImplicitlyCopyable):
    pass


struct DurableQueueError[Q: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        _Queue[Self.Q],
        _Signal[Self.E],
        _RunMismatch,
        _WrongQueue,
        _StaleClaim,
        _MissingClaim,
        _ResultMissing,
    ]
    var _arm: Self.Arm

    def __init__(out self, *, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.E]()

    @staticmethod
    def queue(var cause: PersistedQueueError[Self.Q]) -> Self:
        return Self(arm=Self.Arm(_Queue(cause^)))

    @staticmethod
    def signal(var cause: DurableSignalError[Self.E]) -> Self:
        return Self(arm=Self.Arm(_Signal(cause^)))

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.queue(PersistedQueueError[Self.Q].memory(error))

    @staticmethod
    def run_identity_mismatch() -> Self:
        return Self(arm=Self.Arm(_RunMismatch()))

    @staticmethod
    def wrong_queue() -> Self:
        return Self(arm=Self.Arm(_WrongQueue()))

    @staticmethod
    def stale_claim() -> Self:
        return Self(arm=Self.Arm(_StaleClaim()))

    @staticmethod
    def missing_claim() -> Self:
        return Self(arm=Self.Arm(_MissingClaim()))

    @staticmethod
    def result_not_recorded() -> Self:
        return Self(arm=Self.Arm(_ResultMissing()))

    def is_queue(self) -> Bool:
        return self._arm.isa[_Queue[Self.Q]]()

    def is_signal(self) -> Bool:
        return self._arm.isa[_Signal[Self.E]]()

    def is_run_identity_mismatch(self) -> Bool:
        return self._arm.isa[_RunMismatch]()

    def is_wrong_queue(self) -> Bool:
        return self._arm.isa[_WrongQueue]()

    def is_stale_claim(self) -> Bool:
        return self._arm.isa[_StaleClaim]()

    def is_missing_claim(self) -> Bool:
        return self._arm.isa[_MissingClaim]()

    def is_result_not_recorded(self) -> Bool:
        return self._arm.isa[_ResultMissing]()

    def take_queue(deinit self) raises Self -> PersistedQueueError[Self.Q]:
        if not self.is_queue():
            raise self^
        return self._arm^.unwrap[_Queue[Self.Q]]().take()

    def take_signal(deinit self) raises Self -> DurableSignalError[Self.E]:
        if not self.is_signal():
            raise self^
        return self._arm^.unwrap[_Signal[Self.E]]().take()


comptime DurableQueueEffect[
    A: Movable & Deinitable,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
] = Effect[A, DurableQueueError[R.QueueStore.Error, R.Engine.Error], R]


def _queue_error[
    Q: Movable & Deinitable, E: Movable & Deinitable
](unused: NoneType, var cause: PersistedQueueError[Q]) -> DurableQueueError[
    Q, E
]:
    return DurableQueueError[Q, E].queue(cause^)


def _run_mismatch[
    Q: Movable & Deinitable, E: Movable & Deinitable
](unused: NoneType) -> DurableQueueError[Q, E]:
    return DurableQueueError[Q, E].run_identity_mismatch()


@fieldwise_init
struct DurableQueue[P: Movable & Deinitable, D: KeyDomain](
    Movable, UnsafeAuditedCapture
):
    var _queue: PersistedQueue[Self.P, Self.D]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PersistedQueue[Self.P, Self.D]]()

    @staticmethod
    def new(var queue: PersistedQueue[Self.P, Self.D]) -> Self:
        return Self(queue^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._queue.try_clone())

    def queue(ref self) -> ref[self] PersistedQueue[Self.P, Self.D]:
        return self._queue

    def enqueue[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
        T: Movable & Deinitable,
        F: def() -> Self.P,
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ],
        var id: StableKey[Self.D],
        var payload: F,
        deferred: DurableDeferred[T],
        offered_at: UtcMillis,
        available_at: UtcMillis,
    ) -> DurableQueueEffect[QueueOfferOutcome, R]:
        var expected = deferred.run.as_bytes()
        var actual = id.as_bytes()
        var matches = len(expected) == len(actual)
        if matches:
            for index in range(len(actual)):
                if actual[index] != expected[index]:
                    matches = False
        if not matches:
            return DurableQueueEffect[QueueOfferOutcome, R].fail_with_storage[
                NoneType, _run_mismatch[R.QueueStore.Error, R.Engine.Error]
            ](construction, None)
        try:
            var memory = construction.memory().try_clone()
            var selected = EffectConstruction[
                PersistedQueueError[R.QueueStore.Error], R
            ](memory^, PersistedQueueError[R.QueueStore.Error].memory)
            var offered = self._queue.offer[R, F](
                selected, id^, payload^, offered_at, available_at
            )
            return offered^.map_error_with_storage[
                NoneType,
                DurableQueueError[R.QueueStore.Error, R.Engine.Error],
                _queue_error[R.QueueStore.Error, R.Engine.Error],
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)

    def claim[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ],
        var options: QueueClaimOptions,
    ) -> DurableQueueEffect[PreparedValues[QueueClaim], R]:
        try:
            var selected = EffectConstruction[
                PersistedQueueError[R.QueueStore.Error], R
            ](
                construction.memory().try_clone(),
                PersistedQueueError[R.QueueStore.Error].memory,
            )
            var program = self._queue.claim[R](selected, options^)
            return program^.map_error_with_storage[
                NoneType,
                DurableQueueError[R.QueueStore.Error, R.Engine.Error],
                _queue_error[R.QueueStore.Error, R.Engine.Error],
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)

    def inspect[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ],
        var id: StableKey[Self.D],
    ) -> DurableQueueEffect[Optional[QueueRecord], R]:
        try:
            var selected = EffectConstruction[
                PersistedQueueError[R.QueueStore.Error], R
            ](
                construction.memory().try_clone(),
                PersistedQueueError[R.QueueStore.Error].memory,
            )
            var program = self._queue.inspect[R](selected, id^)
            return program^.map_error_with_storage[
                NoneType,
                DurableQueueError[R.QueueStore.Error, R.Engine.Error],
                _queue_error[R.QueueStore.Error, R.Engine.Error],
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)

    def dead_letters[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ],
        scan: QueueScan,
    ) -> DurableQueueEffect[PreparedValues[QueueRecord], R]:
        try:
            var selected = EffectConstruction[
                PersistedQueueError[R.QueueStore.Error], R
            ](
                construction.memory().try_clone(),
                PersistedQueueError[R.QueueStore.Error].memory,
            )
            var program = self._queue.dead_letters[R](selected, scan)
            return program^.map_error_with_storage[
                NoneType,
                DurableQueueError[R.QueueStore.Error, R.Engine.Error],
                _queue_error[R.QueueStore.Error, R.Engine.Error],
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)

    def requeue[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ],
        var id: StableKey[Self.D],
        request: QueueRequeue,
    ) -> DurableQueueEffect[QueueRequeueOutcome, R]:
        try:
            var selected = EffectConstruction[
                PersistedQueueError[R.QueueStore.Error], R
            ](
                construction.memory().try_clone(),
                PersistedQueueError[R.QueueStore.Error].memory,
            )
            var program = self._queue.requeue[R](selected, id^, request)
            return program^.map_error_with_storage[
                NoneType,
                DurableQueueError[R.QueueStore.Error, R.Engine.Error],
                _queue_error[R.QueueStore.Error, R.Engine.Error],
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)

    def decode_claim(
        self, var claim: QueueClaim, memory: PreparedMemory
    ) raises QueueDecodeFailure -> DecodedQueueClaim[Self.P]:
        return self._queue.decode_claim(claim^, memory)

    def retry[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ],
        var claim: QueueClaimToken,
        retry: QueueRetry,
    ) -> DurableQueueEffect[QueueSettlement, R]:
        return self._settle[R](
            construction, claim^, QueueSettlementAction.retry(retry)
        )

    def dead_letter[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ],
        var claim: QueueClaimToken,
        at: UtcMillis,
        var reason: QueueDeadLetterReason,
    ) -> DurableQueueEffect[QueueSettlement, R]:
        return self._settle[R](
            construction, claim^, QueueSettlementAction.dead_letter(at, reason^)
        )

    def _settle[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ],
        var claim: QueueClaimToken,
        var action: QueueSettlementAction,
    ) -> DurableQueueEffect[QueueSettlement, R]:
        try:
            var selected = EffectConstruction[
                PersistedQueueError[R.QueueStore.Error], R
            ](
                construction.memory().try_clone(),
                PersistedQueueError[R.QueueStore.Error].memory,
            )
            var program = self._queue.settle[R](selected, claim^, action^)
            return program^.map_error_with_storage[
                NoneType,
                DurableQueueError[R.QueueStore.Error, R.Engine.Error],
                _queue_error[R.QueueStore.Error, R.Engine.Error],
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)

    def complete[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
        T: Movable & Deinitable,
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ],
        var claim: QueueClaimToken,
        deferred: DurableDeferred[T],
        var result: T,
        at: UtcMillis,
    ) -> DurableQueueEffect[QueueSettlement, R]:
        var mismatch = self._claim_mismatch(claim, deferred.run.as_bytes())
        if mismatch:
            return .fail_with_storage[
                Int, _queue_failure[R.QueueStore.Error, R.Engine.Error]
            ](construction, mismatch)
        try:
            var capture = _Completion[Self.P, Self.D, R](
                self._queue.try_clone(), claim^, at, construction.try_clone()
            )
            var selected = EffectConstruction[
                DurableSignalError[R.Engine.Error], R
            ](
                construction.memory().try_clone(),
                DurableSignalError[R.Engine.Error].memory,
            )
            # Only the successful recorded signal unlocks acknowledgement.
            # Cancellation and handler failures flow through the existing graph.
            var recorded = deferred.complete[R](result^, selected)
            var mapped = recorded^.map_error_with_storage[
                NoneType,
                DurableQueueError[R.QueueStore.Error, R.Engine.Error],
                _signal_error[R.QueueStore.Error, R.Engine.Error],
            ](construction, None)
            return mapped^.flat_map_with_storage[
                _Completion[Self.P, Self.D, R],
                QueueSettlement,
                _after_complete[Self.P, Self.D, R],
            ](construction, capture^)
        except error:
            return .construction_refused(construction, error^)

    def acknowledge_recorded[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
        T: Movable & Deinitable,
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ],
        var claim: QueueClaimToken,
        deferred: DurableDeferred[T],
        at: UtcMillis,
    ) -> DurableQueueEffect[QueueSettlement, R]:
        var mismatch = self._claim_mismatch(claim, deferred.run.as_bytes())
        if mismatch:
            return .fail_with_storage[
                Int, _queue_failure[R.QueueStore.Error, R.Engine.Error]
            ](construction, mismatch)
        try:
            var capture = _Completion[Self.P, Self.D, R](
                self._queue.try_clone(), claim^, at, construction.try_clone()
            )
            var selected = EffectConstruction[
                DurableSignalError[R.Engine.Error], R
            ](
                construction.memory().try_clone(),
                DurableSignalError[R.Engine.Error].memory,
            )
            var recorded = deferred.inspect[R](selected)
            var mapped = recorded^.map_error_with_storage[
                NoneType,
                DurableQueueError[R.QueueStore.Error, R.Engine.Error],
                _signal_error[R.QueueStore.Error, R.Engine.Error],
            ](construction, None)
            return mapped^.flat_map_with_storage[
                _Completion[Self.P, Self.D, R],
                QueueSettlement,
                _after_inspect[Self.P, Self.D, T, R],
            ](construction, capture^)
        except error:
            return .construction_refused(construction, error^)

    def _claim_mismatch(
        self, claim: QueueClaimToken, run: Span[mut=False, UInt8, _]
    ) -> Int:
        if not _equal(self._queue.name().as_bytes(), claim.queue.as_bytes()):
            return 1
        if not _equal(claim.id.as_bytes(), run):
            return 2
        return 0

    def handle[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
        T: Movable & Deinitable,
        H: Movable & Deinitable,
        F: def(var Self.P) -> Effect[T, H, R],
    ](
        self,
        construction: EffectConstruction[
            DurableQueueWorkerError[R.QueueStore.Error, R.Engine.Error, H], R
        ],
        var delivery: DecodedQueueClaim[Self.P],
        deferred: DurableDeferred[T],
        var handler: F,
        at: UtcMillis,
    ) -> DurableQueueWorkerEffect[QueueSettlement, H, R]:
        require_owned_capture[F]()
        var mismatch = self._claim_mismatch(
            delivery.claim.token, deferred.run.as_bytes()
        )
        if mismatch:
            return .fail_with_storage[
                Int, _worker_failure[R.QueueStore.Error, R.Engine.Error, H]
            ](construction, mismatch)
        try:
            var token = delivery.claim.token.try_clone()
            var _, payload = delivery^.into_parts()
            var input = (
                construction.memory()
                .reserve[_Payload[Self.P]]()
                .initialize(
                    _Payload[Self.P](BlockingSpinLock(), Optional(payload^))
                )
                .share()
            )
            var function = (
                construction.memory().reserve[F]().initialize(handler^).share()
            )
            var capture = _Handle[Self.P, Self.D, T, H, R, F](
                self.try_clone(),
                token^,
                deferred.try_clone(),
                function^,
                at,
                construction.try_clone(),
            )
            # The payload is affine; a second evaluation reports InputConsumed.
            var program = Effect[
                Self.P,
                DurableQueueWorkerError[R.QueueStore.Error, R.Engine.Error, H],
                R,
            ]._leaf_with_storage[
                SharedSlot[_Payload[Self.P]], _take_payload[Self.P, H, R]
            ](
                construction, input^
            )
            return program^.flat_map_with_storage[
                _Handle[Self.P, Self.D, T, H, R, F],
                QueueSettlement,
                _handle[Self.P, Self.D, T, H, R, F],
            ](construction, capture^)
        except error:
            return .construction_refused(construction, error^)

    def handle_claim[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
        T: Movable & Deinitable,
        H: Movable & Deinitable,
        F: def(var Self.P) -> Effect[T, H, R],
    ](
        self,
        construction: EffectConstruction[
            DurableQueueWorkerError[R.QueueStore.Error, R.Engine.Error, H], R
        ],
        var claim: QueueClaim,
        deferred: DurableDeferred[T],
        var handler: F,
        at: UtcMillis,
    ) -> DurableQueueWorkerEffect[QueueSettlement, H, R]:
        var delivery: DecodedQueueClaim[Self.P]
        try:
            delivery = self.decode_claim(claim^, construction.memory())
        except error:
            return .try_sync_once_with_storage[
                QueueDecodeFailure,
                QueueDecodeFailure,
                _raise_decode,
                _worker_decode[R.QueueStore.Error, R.Engine.Error, H],
            ](construction, error^)
        return self.handle[R, T, H, F](
            construction, delivery^, deferred, handler^, at
        )

    def require_physical_durability[
        R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine
    ](deinit self) -> DurableRequiredQueue[Self.P, Self.D, R]:
        comptime assert conforms_to(
            R.QueueStore, DurablePersistedQueueStore
        ), "durable queue store required"
        comptime assert conforms_to(
            R.Engine, DurableWorkflowEngine
        ), "durable workflow engine required"
        return DurableRequiredQueue[Self.P, Self.D, R](self^)


@fieldwise_init
struct _WorkerQueue[Q: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var error: DurableQueueError[Self.Q, Self.E]

    def take(deinit self) -> DurableQueueError[Self.Q, Self.E]:
        return self.error^


@fieldwise_init
struct _Handler[H: Movable & Deinitable](Movable):
    var error: Self.H

    def take(deinit self) -> Self.H:
        return self.error^


struct DurableQueueWorkerError[
    Q: Movable & Deinitable, E: Movable & Deinitable, H: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _arm: Variant[
        _WorkerQueue[Self.Q, Self.E], QueueDecodeFailure, _Handler[Self.H]
    ]

    def __init__(
        out self,
        var arm: Variant[
            _WorkerQueue[Self.Q, Self.E], QueueDecodeFailure, _Handler[Self.H]
        ],
    ):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.H]()

    @staticmethod
    def queue(var error: DurableQueueError[Self.Q, Self.E]) -> Self:
        return Self(_WorkerQueue(error^))

    @staticmethod
    def decode(var error: QueueDecodeFailure) -> Self:
        return Self(error^)

    @staticmethod
    def handler(var error: Self.H) -> Self:
        return Self(_Handler(error^))

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.queue(DurableQueueError[Self.Q, Self.E].memory(error))

    def is_queue(self) -> Bool:
        return self._arm.isa[_WorkerQueue[Self.Q, Self.E]]()

    def is_decode(self) -> Bool:
        return self._arm.isa[QueueDecodeFailure]()

    def is_handler(self) -> Bool:
        return self._arm.isa[_Handler[Self.H]]()

    def take_decode(deinit self) raises Self -> QueueDecodeFailure:
        if not self.is_decode():
            raise self^
        return self._arm^.unwrap[QueueDecodeFailure]()

    def take_handler(deinit self) raises Self -> Self.H:
        if not self.is_handler():
            raise self^
        return self._arm^.unwrap[_Handler[Self.H]]().take()

    def take_queue(
        deinit self,
    ) raises Self -> DurableQueueError[Self.Q, Self.E]:
        if not self.is_queue():
            raise self^
        return self._arm^.unwrap[_WorkerQueue[Self.Q, Self.E]]().take()


comptime DurableQueueWorkerEffect[
    A: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
] = Effect[A, DurableQueueWorkerError[R.QueueStore.Error, R.Engine.Error, H], R]


def _signal_error[
    Q: Movable & Deinitable, E: Movable & Deinitable
](unused: NoneType, var error: DurableSignalError[E]) -> DurableQueueError[
    Q, E
]:
    return .signal(error^)


def _worker_queue[
    Q: Movable & Deinitable, E: Movable & Deinitable, H: Movable & Deinitable
](
    unused: NoneType, var error: DurableQueueError[Q, E]
) -> DurableQueueWorkerError[Q, E, H]:
    return .queue(error^)


def _worker_handler[
    Q: Movable & Deinitable, E: Movable & Deinitable, H: Movable & Deinitable
](unused: NoneType, var error: H) -> DurableQueueWorkerError[Q, E, H]:
    return .handler(error^)


def _queue_failure[
    Q: Movable & Deinitable, E: Movable & Deinitable
](kind: Int) -> DurableQueueError[Q, E]:
    if kind == 1:
        return .wrong_queue()
    if kind == 2:
        return .run_identity_mismatch()
    if kind == 3:
        return .stale_claim()
    if kind == 4:
        return .missing_claim()
    if kind == 5:
        return .result_not_recorded()
    return .queue(PersistedQueueError[Q].input_consumed())


def _worker_failure[
    Q: Movable & Deinitable, E: Movable & Deinitable, H: Movable & Deinitable
](kind: Int) -> DurableQueueWorkerError[Q, E, H]:
    return .queue(_queue_failure[Q, E](kind))


@fieldwise_init
struct _Completion[
    P: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
](Movable):
    var queue: PersistedQueue[Self.P, Self.D]
    var token: QueueClaimToken
    var at: UtcMillis
    var construction: EffectConstruction[
        DurableQueueError[Self.R.QueueStore.Error, Self.R.Engine.Error], Self.R
    ]


def _ack[
    P: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
](capture: _Completion[P, D, R], mut env: R) -> DurableQueueEffect[
    QueueSettlement, R
]:
    try:
        var selected = EffectConstruction[
            PersistedQueueError[R.QueueStore.Error], R
        ](
            capture.construction.memory().try_clone(),
            PersistedQueueError[R.QueueStore.Error].memory,
        )
        var settled = capture.queue.settle[R](
            selected,
            capture.token.try_clone(),
            QueueSettlementAction.acknowledge(capture.at),
        )
        var mapped = settled^.map_error_with_storage[
            NoneType,
            DurableQueueError[R.QueueStore.Error, R.Engine.Error],
            _queue_error[R.QueueStore.Error, R.Engine.Error],
        ](capture.construction, None)
        return mapped^.flat_map_with_storage[
            EffectConstruction[
                DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
            ],
            QueueSettlement,
            _check_settled[R],
        ](capture.construction, capture.construction.try_clone())
    except error:
        return .construction_refused(capture.construction, error^)


def _check_settled[
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine
](
    construction: EffectConstruction[
        DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
    ],
    var result: QueueSettlement,
    mut env: R,
) -> DurableQueueEffect[QueueSettlement, R]:
    if result.is_applied():
        return .sync_with_storage[QueueSettlement, _identity_settlement](
            construction, result.copy()
        )
    return .fail_with_storage[
        Int, _queue_failure[R.QueueStore.Error, R.Engine.Error]
    ](construction, 3 if result.is_stale_claim() else 4)


def _identity_settlement(value: QueueSettlement) -> QueueSettlement:
    return value.copy()


def _after_complete[
    P: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
](
    capture: _Completion[P, D, R],
    var signal: RecordedSignal[EncodedBytes],
    mut env: R,
) -> DurableQueueEffect[QueueSettlement, R]:
    return _ack(capture, env)


def _after_inspect[
    P: Movable & Deinitable,
    D: KeyDomain,
    T: Movable & Deinitable,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
](
    capture: _Completion[P, D, R], var recorded: Optional[T], mut env: R
) -> DurableQueueEffect[QueueSettlement, R]:
    if not recorded:
        return .fail_with_storage[
            Int, _queue_failure[R.QueueStore.Error, R.Engine.Error]
        ](capture.construction, 5)
    return _ack(capture, env)


@fieldwise_init
struct _Payload[P: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var value: Optional[Self.P]


def _take_payload[
    P: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
](capture: SharedSlot[_Payload[P]], mut env: R) -> Outcome[
    P, DurableQueueWorkerError[R.QueueStore.Error, R.Engine.Error, H]
]:
    var pointer = capture._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if not pointer[].value:
            return .failure(
                DurableQueueWorkerError[
                    R.QueueStore.Error, R.Engine.Error, H
                ].queue(
                    DurableQueueError[R.QueueStore.Error, R.Engine.Error].queue(
                        PersistedQueueError[R.QueueStore.Error].input_consumed()
                    )
                )
            )
        return .success(pointer[].value.take())


@fieldwise_init
struct _Handle[
    P: Movable & Deinitable,
    D: KeyDomain,
    T: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
    F: def(var P) -> Effect[T, H, R],
](Movable):
    var queue: DurableQueue[Self.P, Self.D]
    var token: QueueClaimToken
    var deferred: DurableDeferred[Self.T]
    var handler: SharedSlot[Self.F]
    var at: UtcMillis
    var construction: EffectConstruction[
        DurableQueueWorkerError[
            Self.R.QueueStore.Error, Self.R.Engine.Error, Self.H
        ],
        Self.R,
    ]

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.queue.try_clone(),
            self.token.try_clone(),
            self.deferred.try_clone(),
            self.handler.try_clone(),
            self.at,
            self.construction.try_clone(),
        )


def _handle[
    P: Movable & Deinitable,
    D: KeyDomain,
    T: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
    F: def(var P) -> Effect[T, H, R],
](
    capture: _Handle[P, D, T, H, R, F], var payload: P, mut env: R
) -> DurableQueueWorkerEffect[QueueSettlement, H, R]:
    var next: _Handle[P, D, T, H, R, F]
    try:
        next = capture.try_clone()
    except error:
        return .construction_refused(capture.construction, error^)
    var program = capture.handler.value()(payload^)
    var mapped = program^.map_error_with_storage[
        NoneType,
        DurableQueueWorkerError[R.QueueStore.Error, R.Engine.Error, H],
        _worker_handler[R.QueueStore.Error, R.Engine.Error, H],
    ](capture.construction, None)
    return mapped^.flat_map_with_storage[
        _Handle[P, D, T, H, R, F], QueueSettlement, _finish[P, D, T, H, R, F]
    ](capture.construction, next^)


def _finish[
    P: Movable & Deinitable,
    D: KeyDomain,
    T: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
    F: def(var P) -> Effect[T, H, R],
](
    capture: _Handle[P, D, T, H, R, F], var result: T, mut env: R
) -> DurableQueueWorkerEffect[QueueSettlement, H, R]:
    try:
        var selected = EffectConstruction[
            DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
        ](
            capture.construction.memory().try_clone(),
            DurableQueueError[R.QueueStore.Error, R.Engine.Error].memory,
        )
        var completed = capture.queue.complete[R, T](
            selected,
            capture.token.try_clone(),
            capture.deferred,
            result^,
            capture.at,
        )
        return completed^.map_error_with_storage[
            NoneType,
            DurableQueueWorkerError[R.QueueStore.Error, R.Engine.Error, H],
            _worker_queue[R.QueueStore.Error, R.Engine.Error, H],
        ](capture.construction, None)
    except error:
        return .construction_refused(capture.construction, error^)


def _raise_decode(
    var failure: QueueDecodeFailure,
) raises QueueDecodeFailure -> QueueSettlement:
    raise failure^


def _worker_decode[
    Q: Movable & Deinitable, E: Movable & Deinitable, H: Movable & Deinitable
](var failure: QueueDecodeFailure) -> DurableQueueWorkerError[Q, E, H]:
    return .decode(failure^)


struct DurableRequiredQueue[
    P: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
](Movable):
    var inner: DurableQueue[Self.P, Self.D]

    def __init__(out self, var inner: DurableQueue[Self.P, Self.D]):
        comptime assert conforms_to(
            Self.R.QueueStore, DurablePersistedQueueStore
        ), "durable queue store required"
        comptime assert conforms_to(
            Self.R.Engine, DurableWorkflowEngine
        ), "durable workflow engine required"
        self.inner = inner^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.inner.try_clone())

    def inspect(
        self,
        construction: EffectConstruction[
            DurableQueueError[Self.R.QueueStore.Error, Self.R.Engine.Error],
            Self.R,
        ],
        var id: StableKey[Self.D],
    ) -> DurableQueueEffect[Optional[QueueRecord], Self.R]:
        return self.inner.inspect[Self.R](construction, id^)

    def dead_letters(
        self,
        construction: EffectConstruction[
            DurableQueueError[Self.R.QueueStore.Error, Self.R.Engine.Error],
            Self.R,
        ],
        scan: QueueScan,
    ) -> DurableQueueEffect[PreparedValues[QueueRecord], Self.R]:
        return self.inner.dead_letters[Self.R](construction, scan)

    def requeue(
        self,
        construction: EffectConstruction[
            DurableQueueError[Self.R.QueueStore.Error, Self.R.Engine.Error],
            Self.R,
        ],
        var id: StableKey[Self.D],
        request: QueueRequeue,
    ) -> DurableQueueEffect[QueueRequeueOutcome, Self.R]:
        return self.inner.requeue[Self.R](construction, id^, request)

    def claim(
        self,
        construction: EffectConstruction[
            DurableQueueError[Self.R.QueueStore.Error, Self.R.Engine.Error],
            Self.R,
        ],
        var options: QueueClaimOptions,
    ) -> DurableQueueEffect[PreparedValues[QueueClaim], Self.R]:
        return self.inner.claim[Self.R](construction, options^)

    def handle_claim[
        T: Movable & Deinitable,
        H: Movable & Deinitable,
        F: def(var Self.P) -> Effect[T, H, Self.R],
    ](
        self,
        construction: EffectConstruction[
            DurableQueueWorkerError[
                Self.R.QueueStore.Error, Self.R.Engine.Error, H
            ],
            Self.R,
        ],
        var claim: QueueClaim,
        deferred: DurableDeferred[T],
        var handler: F,
        at: UtcMillis,
    ) -> DurableQueueWorkerEffect[QueueSettlement, H, Self.R]:
        return self.inner.handle_claim[Self.R, T, H, F](
            construction, claim^, deferred, handler^, at
        )

    def enqueue[
        T: Movable & Deinitable, F: def() -> Self.P
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[Self.R.QueueStore.Error, Self.R.Engine.Error],
            Self.R,
        ],
        var id: StableKey[Self.D],
        var payload: F,
        deferred: DurableDeferred[T],
        offered_at: UtcMillis,
        available_at: UtcMillis,
    ) -> DurableQueueEffect[QueueOfferOutcome, Self.R]:
        return self.inner.enqueue[Self.R, T, F](
            construction, id^, payload^, deferred, offered_at, available_at
        )

    def decode_claim(
        self, var claim: QueueClaim, memory: PreparedMemory
    ) raises QueueDecodeFailure -> DecodedQueueClaim[Self.P]:
        return self.inner.decode_claim(claim^, memory)

    def complete[
        T: Movable & Deinitable
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[Self.R.QueueStore.Error, Self.R.Engine.Error],
            Self.R,
        ],
        var claim: QueueClaimToken,
        deferred: DurableDeferred[T],
        var result: T,
        at: UtcMillis,
    ) -> DurableQueueEffect[QueueSettlement, Self.R]:
        return self.inner.complete[Self.R, T](
            construction, claim^, deferred, result^, at
        )

    def acknowledge_recorded[
        T: Movable & Deinitable
    ](
        self,
        construction: EffectConstruction[
            DurableQueueError[Self.R.QueueStore.Error, Self.R.Engine.Error],
            Self.R,
        ],
        var claim: QueueClaimToken,
        deferred: DurableDeferred[T],
        at: UtcMillis,
    ) -> DurableQueueEffect[QueueSettlement, Self.R]:
        return self.inner.acknowledge_recorded[Self.R, T](
            construction, claim^, deferred, at
        )

    def retry(
        self,
        construction: EffectConstruction[
            DurableQueueError[Self.R.QueueStore.Error, Self.R.Engine.Error],
            Self.R,
        ],
        var claim: QueueClaimToken,
        retry: QueueRetry,
    ) -> DurableQueueEffect[QueueSettlement, Self.R]:
        return self.inner.retry[Self.R](construction, claim^, retry)

    def dead_letter(
        self,
        construction: EffectConstruction[
            DurableQueueError[Self.R.QueueStore.Error, Self.R.Engine.Error],
            Self.R,
        ],
        var claim: QueueClaimToken,
        at: UtcMillis,
        var reason: QueueDeadLetterReason,
    ) -> DurableQueueEffect[QueueSettlement, Self.R]:
        return self.inner.dead_letter[Self.R](construction, claim^, at, reason^)

    def handle[
        T: Movable & Deinitable,
        H: Movable & Deinitable,
        F: def(var Self.P) -> Effect[T, H, Self.R],
    ](
        self,
        construction: EffectConstruction[
            DurableQueueWorkerError[
                Self.R.QueueStore.Error, Self.R.Engine.Error, H
            ],
            Self.R,
        ],
        var delivery: DecodedQueueClaim[Self.P],
        deferred: DurableDeferred[T],
        var handler: F,
        at: UtcMillis,
    ) -> DurableQueueWorkerEffect[QueueSettlement, H, Self.R]:
        return self.inner.handle[Self.R, T, H, F](
            construction, delivery^, deferred, handler^, at
        )
