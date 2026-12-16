"""Sequence-retained publications whose visibility is the transaction commit."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
    ErrorMapAdmission,
)
from ..core.computation import Effect, Exit, HasMemory, EffectConstruction
from ..memory.cleanup import PreparedCleanupConfig
from ..stream.cold import Stream
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..runtime.poll import PendingOperation, RunContext
from .core import (
    TxRef,
    TxValue,
    require_tx_value,
    PreparedTxValue,
    TransactionDomain,
    TransactionDomainError,
    Journal,
    JournalError,
)
from .transaction import Transaction
from .values import _Values
from .subscription import (
    TxSubscriptionRef,
    TxSubscription,
    _Next,
    TxSubscriptionError,
)


struct TxPubSubOverflow(Equatable, ImplicitlyCopyable):
    var _drop_oldest: Bool

    def __init__(out self, *, drop_oldest: Bool):
        self._drop_oldest = drop_oldest

    def __init__(out self, value: Self):
        self._drop_oldest = value._drop_oldest

    comptime Reject = Self(drop_oldest=False)
    comptime DropOldest = Self(drop_oldest=True)

    def __eq__(self, other: Self) -> Bool:
        return self._drop_oldest == other._drop_oldest

    def is_reject(self) -> Bool:
        return not self._drop_oldest

    def is_drop_oldest(self) -> Bool:
        return self._drop_oldest


@fieldwise_init
struct _PublicationFailure[tag: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Lagged(ImplicitlyCopyable):
    var first_available: UInt64


struct TxPubSubError(Copyable, Equatable, Movable, Writable):
    comptime Full = 1
    comptime SequenceExhausted = 2
    comptime Lagged = 3
    comptime MissingCell = 4
    comptime Cancelled = 5
    comptime Disposed = 6
    var _arm: Variant[
        _PublicationFailure[0],
        _PublicationFailure[1],
        _Lagged,
        _PublicationFailure[2],
        _PublicationFailure[3],
        _PublicationFailure[4],
    ]

    def __init__(
        out self,
        var arm: Variant[
            _PublicationFailure[0],
            _PublicationFailure[1],
            _Lagged,
            _PublicationFailure[2],
            _PublicationFailure[3],
            _PublicationFailure[4],
        ],
    ):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def full() -> Self:
        return Self(_PublicationFailure[0]())

    @staticmethod
    def sequence_exhausted() -> Self:
        return Self(_PublicationFailure[1]())

    @staticmethod
    def lagged(first_available: UInt64) raises MemoryError -> Self:
        if first_available == 0:
            raise MemoryError(MemoryError.InvalidRange)
        return Self(_Lagged(first_available))

    @staticmethod
    def missing_cell() -> Self:
        return Self(_PublicationFailure[2]())

    @staticmethod
    def cancelled() -> Self:
        return Self(_PublicationFailure[3]())

    @staticmethod
    def disposed() -> Self:
        return Self(_PublicationFailure[4]())

    def code(self) -> Int:
        if self._arm.isa[_PublicationFailure[0]]():
            return Self.Full
        if self._arm.isa[_PublicationFailure[1]]():
            return Self.SequenceExhausted
        if self._arm.isa[_Lagged]():
            return Self.Lagged
        if self._arm.isa[_PublicationFailure[2]]():
            return Self.MissingCell
        if self._arm.isa[_PublicationFailure[3]]():
            return Self.Cancelled
        return Self.Disposed

    def __eq__(self, other: Self) -> Bool:
        return (
            self.code() == other.code()
            and self.first_available() == other.first_available()
        )

    def is_lagged(self) -> Bool:
        return self._arm.isa[_Lagged]()

    def is_disposed(self) -> Bool:
        return self._arm.isa[_PublicationFailure[4]]()

    def first_available(self) -> Optional[UInt64]:
        if self.is_lagged():
            return self._arm[_Lagged].first_available
        return None

    def write_to(self, mut writer: Some[Writer]):
        writer.write("transactional publication error ", self.code())


struct TxPublishReceipt(Equatable, ImplicitlyCopyable):
    var sequence: UInt64
    var dropped_oldest: Bool

    def __init__(
        out self, sequence: UInt64, dropped_oldest: Bool
    ) raises MemoryError:
        if sequence == 0:
            raise MemoryError(MemoryError.InvalidRange)
        self.sequence = sequence
        self.dropped_oldest = dropped_oldest

    def __eq__(self, other: Self) -> Bool:
        return (
            self.sequence == other.sequence
            and self.dropped_oldest == other.dropped_oldest
        )

    def __init__(out self, *, unsafe_sequence: UInt64, dropped_oldest: Bool):
        self.sequence = unsafe_sequence
        self.dropped_oldest = dropped_oldest


@fieldwise_init
struct _Publication[T: Movable & Deinitable](
    Movable, TxValue, UnsafeAuditedCapture
):
    var sequence: UInt64
    var value: PreparedTxValue[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def audit_tx_value():
        require_tx_value[Self.T]()


@fieldwise_init
struct _State[T: Movable & Deinitable](Movable, TxValue, UnsafeAuditedCapture):
    var last_sequence: UInt64
    var retained: _Values[_Publication[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def audit_tx_value():
        require_tx_value[Self.T]()


@fieldwise_init
struct TxPubSub[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _unsafe_cell: TxRef[_State[Self.T]]
    var _unsafe_snapshots: PreparedMemory
    var _capacity: Int
    var _overflow: TxPubSubOverflow

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def prepare(
        domain: TransactionDomain,
        snapshots: PreparedMemory,
        capacity: Int,
        overflow: TxPubSubOverflow,
    ) raises TransactionDomainError -> Self:
        if capacity <= 0:
            raise TransactionDomainError(
                TransactionDomainError.Memory,
                MemoryError(MemoryError.InvalidRange),
            )
        var retained: _Values[_Publication[Self.T]]
        var memory: PreparedMemory
        try:
            retained = _Values[_Publication[Self.T]](snapshots, 0)
            memory = snapshots.try_clone()
        except error:
            raise TransactionDomainError(TransactionDomainError.Memory, error^)
        var result = domain.reference[_State[Self.T]](
            _State[Self.T](0, retained^)
        )
        try:
            return Self(result^.take(), memory^, capacity, overflow)
        except refused:
            var reason, original = refused^.take_parts()
            _ = original^
            raise reason^

    @staticmethod
    def new(
        domain: TransactionDomain,
        capacity: Int,
        overflow: TxPubSubOverflow,
        snapshots: PreparedMemory,
    ) raises TransactionDomainError -> Self:
        return Self.prepare(domain, snapshots, capacity, overflow)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._unsafe_cell.try_clone(),
            self._unsafe_snapshots.try_clone(),
            self._capacity,
            self._overflow,
        )

    def publish_now(
        self, mut journal: Journal, value: PreparedTxValue[Self.T]
    ) raises JournalError -> Outcome[TxPublishReceipt, TxPubSubError]:
        var current = self._unsafe_cell.read(journal)
        if current.value().last_sequence == UInt64.max:
            return Outcome[TxPublishReceipt, TxPubSubError].failure(
                TxPubSubError.sequence_exhausted()
            )
        var length = len(current.value().retained)
        var dropped = length >= self._capacity
        if dropped and self._overflow.is_reject():
            return Outcome[TxPublishReceipt, TxPubSubError].failure(
                TxPubSubError.full()
            )
        var sequence = current.value().last_sequence + 1
        var next: _Values[_Publication[Self.T]]
        try:
            next = _Values[_Publication[Self.T]](
                self._unsafe_snapshots, length + Int(not dropped)
            )
            for position in range(Int(dropped), length):
                ref publication = current.value().retained._unsafe_at(position)
                next.append(
                    _Publication[Self.T](
                        publication.sequence, publication.value.try_clone()
                    )
                )
            next.append(_Publication[Self.T](sequence, value.try_clone()))
        except error:
            raise JournalError(JournalError.Memory, error^)
        self._unsafe_cell.write(journal, _State[Self.T](sequence, next^))
        return Outcome[TxPublishReceipt, TxPubSubError].success(
            TxPublishReceipt(unsafe_sequence=sequence, dropped_oldest=dropped)
        )

    def publish(
        self, value: PreparedTxValue[Self.T], construction: PreparedMemory
    ) raises MemoryError -> Transaction[TxPublishReceipt, TxPubSubError]:
        return Transaction[TxPublishReceipt, TxPubSubError].from_body[
            Tuple[Self, PreparedTxValue[Self.T]], Self._publish
        ]((self.try_clone(), value.try_clone()), construction)

    @staticmethod
    def _publish(
        capture: Tuple[Self, PreparedTxValue[Self.T]], mut journal: Journal
    ) raises JournalError -> Outcome[TxPublishReceipt, TxPubSubError]:
        return capture[0].publish_now(journal, capture[1])

    def subscription_after(
        self, after: UInt64, memory: PreparedMemory
    ) raises MemoryError -> TxPubSubSubscription[Self.T]:
        var initial, changed = TxSubscriptionRef[_State[Self.T]](
            self._unsafe_cell.try_clone()
        ).subscribe_now(memory)
        _ = initial^
        return TxPubSubSubscription[Self.T](
            changed^,
            memory.reserve[_Sequence]().initialize(_Sequence(after)).share(),
        )

    def subscribe_now(
        self, memory: PreparedMemory
    ) raises MemoryError -> TxPubSubSubscription[Self.T]:
        var initial, changed = TxSubscriptionRef[_State[Self.T]](
            self._unsafe_cell.try_clone()
        ).subscribe_now(memory)
        var sequence = initial.value().last_sequence
        return TxPubSubSubscription[Self.T](
            changed^,
            memory.reserve[_Sequence]().initialize(_Sequence(sequence)).share(),
        )

    def stream[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[TxPubSubError, R],
        cleanup: PreparedCleanupConfig[TxPubSubError],
    ) -> Stream[Tuple[UInt64, PreparedTxValue[Self.T]], TxPubSubError, R]:
        from .pub_sub_stream import stream

        return stream[Self.T, R](self, construction, cleanup)

    def subscribe_with_storage[
        R: HasMemory
    ](self, construction: EffectConstruction[TxPubSubError, R]) -> Effect[
        TxPubSubSubscription[Self.T], TxPubSubError, R
    ]:
        try:
            return Effect[
                TxPubSubSubscription[Self.T], TxPubSubError, R
            ].leaf_reason_with_storage[Self, Self._subscribe[R]](
                construction, self.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    def subscribe[
        R: HasMemory, on_memory: def(MemoryError) thin -> TxPubSubError
    ](
        self,
        mut construction: PreparedMemory,
    ) raises MemoryError -> Effect[
        TxPubSubSubscription[Self.T], TxPubSubError, R
    ]:
        return Effect[
            TxPubSubSubscription[Self.T], TxPubSubError, R
        ].leaf_reason[Self, Self._subscribe[R], on_memory](
            self.try_clone(), construction
        )

    @staticmethod
    def _subscribe[
        R: HasMemory
    ](source: Self, mut env: R) -> Exit[
        TxPubSubSubscription[Self.T], TxPubSubError
    ]:
        try:
            return Exit[TxPubSubSubscription[Self.T], TxPubSubError].success(
                source.subscribe_now(env.memory())
            )
        except error:
            return Exit[TxPubSubSubscription[Self.T], TxPubSubError].failure(
                FailureReason[TxPubSubError].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )


struct _Sequence(Movable):
    var gate: BlockingSpinLock
    var after: UInt64

    def __init__(out self, after: UInt64):
        self.gate = BlockingSpinLock()
        self.after = after


@fieldwise_init
struct TxPubSubSubscription[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _unsafe_changed: TxSubscription[_State[Self.T]]
    var _unsafe_sequence: SharedSlot[_Sequence]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._unsafe_changed.try_clone(), self._unsafe_sequence.try_clone()
        )

    def dispose(self) -> Bool:
        return self._unsafe_changed.dispose()

    def next_operation(
        self, memory: PreparedMemory
    ) raises MemoryError -> _PubSubNext[Self.T]:
        return _PubSubNext[Self.T](self.try_clone(), memory.try_clone())

    def next[
        R: HasMemory, on_memory: def(MemoryError) thin -> TxPubSubError
    ](
        self,
        mut construction: PreparedMemory,
    ) raises MemoryError -> Effect[
        Tuple[UInt64, PreparedTxValue[Self.T]], TxPubSubError, R
    ]:
        return Effect[
            Tuple[UInt64, PreparedTxValue[Self.T]], TxPubSubError, R
        ].pending_reason[
            Self, _PubSubNext[Self.T], _PubSubNext[Self.T].create[R], on_memory
        ](
            self.try_clone(), construction
        )

    def try_next_now(
        self,
    ) raises MemoryError -> Optional[
        Outcome[Tuple[UInt64, PreparedTxValue[Self.T]], TxPubSubError]
    ]:
        var cursor = self._unsafe_changed._unsafe_owner._unsafe_mut_pointer()
        with BlockingScopedLock(cursor[].gate):
            if cursor[].disposed:
                return Outcome[
                    Tuple[UInt64, PreparedTxValue[Self.T]], TxPubSubError
                ].failure(TxPubSubError.disposed())
        var version, current = cursor[].cell.inspect_committed()
        _ = version
        var sequence = self._unsafe_sequence._unsafe_mut_pointer()
        with BlockingScopedLock(sequence[].gate):
            if len(current.value().retained) > 0:
                var first = current.value().retained._unsafe_at(0).sequence
                if (
                    sequence[].after < UInt64.max
                    and sequence[].after + 1 < first
                ):
                    sequence[].after = first - 1
                    return Outcome[
                        Tuple[UInt64, PreparedTxValue[Self.T]], TxPubSubError
                    ].failure(TxPubSubError.lagged(first))
                for position in range(len(current.value().retained)):
                    ref entry = current.value().retained._unsafe_at(position)
                    if entry.sequence > sequence[].after:
                        var value = entry.value.try_clone()
                        sequence[].after = entry.sequence
                        return Outcome[
                            Tuple[UInt64, PreparedTxValue[Self.T]],
                            TxPubSubError,
                        ].success((entry.sequence, value^))
        _ = self._unsafe_changed._unsafe_owner.value().version
        return None


def _subscription_error(var error: TxSubscriptionError) -> TxPubSubError:
    if error.is_disposed():
        return TxPubSubError.disposed()
    if error.is_cancelled():
        return TxPubSubError.cancelled()
    return TxPubSubError.missing_cell()


struct _PubSubNext[T: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Tuple[UInt64, PreparedTxValue[Self.T]]
    comptime E = FailureReason[TxPubSubError]
    var _subscription: Optional[TxPubSubSubscription[Self.T]]
    var _memory: Optional[PreparedMemory]
    var _pending: Optional[_Next[_State[Self.T]]]
    var _mapping: Optional[ErrorMapAdmission[TxPubSubError, 0]]
    var _initial: Optional[Self.E]
    var _interrupted: Bool
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    def __init__(out self):
        self._subscription = None
        self._memory = None
        self._pending = None
        self._mapping = None
        self._initial = None
        self._interrupted = False
        self._done = False

    def __init__(
        out self,
        var subscription: TxPubSubSubscription[Self.T],
        var memory: PreparedMemory,
    ) raises MemoryError:
        self._mapping = ErrorMapAdmission[TxPubSubError, 0](memory)
        self._pending = subscription._unsafe_changed.next_operation(memory)
        self._subscription = subscription^
        self._memory = memory^
        self._initial = None
        self._interrupted = False
        self._done = False

    @staticmethod
    def create[
        R: HasMemory
    ](source: TxPubSubSubscription[Self.T], mut env: R) -> Self:
        try:
            return source.next_operation(env.memory())
        except error:
            var operation = Self()
            operation._initial = Self.E.refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
            return operation^

    def request_interrupt(mut self):
        self._interrupted = True
        if self._pending:
            self._pending.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.expected(TxPubSubError.cancelled())

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self._pending = None
        self._done = True
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, TxPubSubError]]:
        if self._done:
            return None
        if self._initial:
            self._done = True
            return Exit[Self.A, TxPubSubError].failure(self._initial.take())
        if context.interrupted() or self._interrupted:
            self._pending = None
            self._done = True
            return Exit[Self.A, TxPubSubError].failure(self.cancelled())
        for attempt in range(2):
            _ = attempt
            try:
                var available = self._subscription.value().try_next_now()
                if available:
                    self._pending = None
                    self._done = True
                    try:
                        return Exit[Self.A, TxPubSubError].success(
                            available.take().take()
                        )
                    except error:
                        return Exit[Self.A, TxPubSubError].failure(
                            Self.E.expected(error^)
                        )
                if not self._pending:
                    self._pending = self._subscription.value()._unsafe_changed.next_operation(
                        self._memory.value()
                    )
            except error:
                self._pending = None
                self._done = True
                return Exit[Self.A, TxPubSubError].failure(
                    Self.E.refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
            var changed = self._pending.value().poll(context)
            if not changed:
                return None
            self._pending = None
            try:
                _ = changed.take().take()
            except reason:
                self._done = True
                # This concrete _Next provider can emit only base reasons.
                # It never owns finalizers, so its checked cleanup demand is 0.
                return Exit[Self.A, TxPubSubError].failure(
                    reason
                    ^._unsafe_map_error_admitted[
                        TxPubSubError, _subscription_error, 0
                    ](self._mapping.value())
                )
        return None
