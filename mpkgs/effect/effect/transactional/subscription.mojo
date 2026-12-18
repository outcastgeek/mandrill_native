"""Committed-value subscriptions use the transaction domain's native wake list."""
from std.atomic import Ordering
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture
from ..core.computation import Effect, EffectConstruction, Exit, HasMemory
from ..memory.cleanup import PreparedCleanupConfig
from ..stream.cold import Stream
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
)
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot, SlotLease
from ..runtime.poll import PendingOperation, RunContext
from ..runtime.wake import _RunWake
from .core import (
    TxRef,
    PreparedTxValue,
    TransactionDomain,
    TransactionDomainError,
    require_tx_value,
    _RetryRecord,
)
from .transaction import Transaction, read, write


@fieldwise_init
struct _SubscriptionFailure[tag: Int](ImplicitlyCopyable):
    pass


struct TxSubscriptionError(Equatable, ImplicitlyCopyable, Movable, Writable):
    comptime Arm = Variant[
        _SubscriptionFailure[1],
        _SubscriptionFailure[2],
        _SubscriptionFailure[3],
        _SubscriptionFailure[4],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    def __init__(out self, error: Self):
        self._arm = error._arm.copy()

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    comptime MissingCell = Self(Self.Arm(_SubscriptionFailure[1]()))
    comptime WrongValueType = Self(Self.Arm(_SubscriptionFailure[2]()))
    comptime Cancelled = Self(Self.Arm(_SubscriptionFailure[3]()))
    comptime Disposed = Self(Self.Arm(_SubscriptionFailure[4]()))

    def is_missing_cell(self) -> Bool:
        return self._arm.isa[_SubscriptionFailure[1]]()

    def is_wrong_value_type(self) -> Bool:
        return self._arm.isa[_SubscriptionFailure[2]]()

    def is_cancelled(self) -> Bool:
        return self._arm.isa[_SubscriptionFailure[3]]()

    def is_disposed(self) -> Bool:
        return self._arm.isa[_SubscriptionFailure[4]]()

    def code(self) -> Int:
        if self.is_missing_cell():
            return 1
        if self.is_wrong_value_type():
            return 2
        if self.is_cancelled():
            return 3
        return 4

    def __eq__(self, other: Self) -> Bool:
        return self.code() == other.code()

    def write_to(self, mut writer: Some[Writer]):
        if self.is_missing_cell():
            writer.write("transaction subscription cell missing")
        elif self.is_wrong_value_type():
            writer.write("transaction subscription value type mismatch")
        elif self.is_cancelled():
            writer.write("transaction subscription cancelled")
        else:
            writer.write("transaction subscription disposed")


@fieldwise_init
struct _SubscriptionWaiter(Movable):
    var retry: _RetryRecord
    var previous: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var next: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var linked: Bool
    var close_notified: Bool


struct _Cursor[T: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var cell: TxRef[Self.T]
    var version: UInt64
    var disposed: Bool
    var waiters: Optional[Pointer[_SubscriptionWaiter, MutUnsafeUntrackedOrigin]]

    def __init__(out self, var cell: TxRef[Self.T], version: UInt64):
        self.gate = BlockingSpinLock()
        self.cell = cell^
        self.version = version
        self.disposed = False
        self.waiters = None

    def unlink(
        mut self, waiter: Pointer[_SubscriptionWaiter, MutUnsafeUntrackedOrigin]
    ):
        if not waiter[].linked:
            return
        if case .some(previous) = waiter[].previous:
            previous[].next = waiter[].next
        else:
            self.waiters = waiter[].next
        if case .some(next_waiter) = waiter[].next:
            next_waiter[].previous = waiter[].previous
        waiter[].previous = None
        waiter[].next = None
        waiter[].linked = False


@fieldwise_init
struct TxSubscription[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _unsafe_owner: SharedSlot[_Cursor[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    def try_clone(self) raises MemoryError -> Self:
        """Share the same cursor, matching Rust subscription clone semantics."""
        return Self(self._unsafe_owner.try_clone())

    def dispose(self) -> Bool:
        comptime _NOTIFY_BATCH = 16
        var cursor = self._unsafe_owner._unsafe_mut_pointer()
        var domain = (
            cursor[].cell._unsafe_cell.value().domain._unsafe_mut_pointer()
        )
        var first = False
        var wakes = Array[Optional[_RunWake], _NOTIFY_BATCH]()
        var initialized = False
        # Extract batches under locks and notify outside both gates so a
        # resumed operation may retire its waiter safely.
        while True:
            var count = 0
            var more = False
            with BlockingScopedLock(cursor[].gate):
                if not initialized:
                    first = not cursor[].disposed
                    cursor[].disposed = True
                    initialized = True
                if cursor[].waiters:
                    with BlockingScopedLock(domain[].gate):
                        var current = cursor[].waiters
                        while current:
                            var waiter = current.value()
                            current = waiter[].next
                            if waiter[].close_notified:
                                continue
                            if count == _NOTIFY_BATCH:
                                more = True
                                break
                            waiter[].close_notified = True
                            domain[].unlink(
                                Pointer[_RetryRecord, MutUnsafeUntrackedOrigin](
                                    unsafe_from_address=Int(
                                        Pointer(to=waiter[].retry)
                                    )
                                )
                            )
                            if waiter[].retry.wake:
                                wakes[count] = waiter[].retry.wake.take()
                                count += 1
            for index in range(count):
                var ready = wakes[index].take()
                ready.notify()
                _ = ready^
            if not more:
                break
        _ = self._unsafe_owner.value().version
        return first

    def next_operation(
        self, memory: PreparedMemory
    ) raises MemoryError -> _Next[Self.T]:
        var retained = self.try_clone()
        var waiter = memory.reserve[_SubscriptionWaiter]().initialize(
            _SubscriptionWaiter(
                _RetryRecord(None, None, False, False, None, 0, False),
                None,
                None,
                False,
                False,
            )
        )
        return _Next[Self.T](retained^, waiter^)

    def next[
        R: HasMemory, on_memory: def(MemoryError) thin -> TxSubscriptionError
    ](
        self,
        mut construction: PreparedMemory,
    ) raises MemoryError -> Effect[
        PreparedTxValue[Self.T], TxSubscriptionError, R
    ]:
        return Effect[
            PreparedTxValue[Self.T], TxSubscriptionError, R
        ].pending_reason[
            Self, _Next[Self.T], _Next[Self.T].create[R], on_memory
        ](
            self.try_clone(), construction
        )

    def next[
        R: HasMemory
    ](self, construction: EffectConstruction[TxSubscriptionError, R]) -> Effect[
        PreparedTxValue[Self.T], TxSubscriptionError, R
    ]:
        try:
            return Effect[
                PreparedTxValue[Self.T], TxSubscriptionError, R
            ].pending_reason_with_storage[
                Self, _Next[Self.T], Self._next_selected[R]
            ](
                construction, self.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def _next_selected[
        R: HasMemory
    ](
        source: Self, mut env: R, context: RunContext
    ) raises MemoryError -> _Next[Self.T]:
        var selected = context.work_memory(env.memory())
        return source.next_operation(selected)


struct _Next[T: Movable & Deinitable](PendingOperation, UnsafeAuditedCapture):
    comptime A = PreparedTxValue[Self.T]
    comptime E = FailureReason[TxSubscriptionError]
    var _subscription: Optional[TxSubscription[Self.T]]
    var _waiter: Optional[SlotLease[_SubscriptionWaiter]]
    var _initial: Optional[Self.E]
    var _interrupted: Bool
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    def __init__(out self):
        self._subscription = None
        self._waiter = None
        self._initial = None
        self._interrupted = False
        self._done = False

    def __init__(
        out self,
        var subscription: TxSubscription[Self.T],
        var waiter: SlotLease[_SubscriptionWaiter],
    ):
        self._subscription = subscription^
        self._waiter = waiter^
        self._initial = None
        self._interrupted = False
        self._done = False

    @staticmethod
    def create[
        R: HasMemory
    ](subscription: TxSubscription[Self.T], mut env: R) -> Self:
        try:
            return subscription.next_operation(env.memory())
        except error:
            var result = Self()
            result._initial = Self.E.refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
            return result^

    def _unlink(mut self):
        if self._subscription and self._waiter:
            var cursor = (
                self._subscription.value()._unsafe_owner._unsafe_mut_pointer()
            )
            var domain = (
                cursor[].cell._unsafe_cell.value().domain._unsafe_mut_pointer()
            )
            var waiter = Pointer[_SubscriptionWaiter, MutUnsafeUntrackedOrigin](
                unsafe_from_address=self._waiter.value().address()
            )
            with BlockingScopedLock(cursor[].gate):
                with BlockingScopedLock(domain[].gate):
                    domain[].unlink(
                        Pointer[_RetryRecord, MutUnsafeUntrackedOrigin](
                            unsafe_from_address=Int(Pointer(to=waiter[].retry))
                        )
                    )
                    if waiter[].retry.admitted:
                        domain[].retry_waiters -= 1
                        waiter[].retry.admitted = False
                cursor[].unlink(waiter)
            self._waiter = None

    def __deinit__(deinit self):
        self._unlink()

    def request_interrupt(mut self):
        self._interrupted = True
        self._unlink()

    def cancelled(self) -> Self.E:
        return Self.E.expected(TxSubscriptionError.Cancelled.copy())

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self._unlink()
        self._done = True
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, TxSubscriptionError]]:
        if self._done:
            return None
        if self._initial:
            self._done = True
            return Exit[Self.A, TxSubscriptionError].failure(
                self._initial.take()
            )
        if context.interrupted() or self._interrupted:
            self._unlink()
            self._done = True
            return Exit[Self.A, TxSubscriptionError].failure(self.cancelled())
        var cursor = (
            self._subscription.value()._unsafe_owner._unsafe_mut_pointer()
        )
        var domain = (
            cursor[].cell._unsafe_cell.value().domain._unsafe_mut_pointer()
        )
        var waiter = Pointer[_SubscriptionWaiter, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._waiter.value().address()
        )
        var result: Optional[Exit[Self.A, TxSubscriptionError]] = None
        with BlockingScopedLock(cursor[].gate):
            with BlockingScopedLock(domain[].gate):
                if cursor[].disposed:
                    result = Exit[Self.A, TxSubscriptionError].failure(
                        Self.E.expected(
                            TxSubscriptionError(TxSubscriptionError.Disposed)
                        )
                    )
                elif (
                    cursor[].cell._unsafe_cell.value().version
                    > cursor[].version
                ):
                    try:
                        var value = PreparedTxValue[Self.T](
                            cursor[]
                            .cell._unsafe_cell.value()
                            .current.try_clone()
                        )
                        cursor[].version = (
                            cursor[].cell._unsafe_cell.value().version
                        )
                        result = Exit[Self.A, TxSubscriptionError].success(
                            value^
                        )
                    except error:
                        result = Exit[Self.A, TxSubscriptionError].failure(
                            Self.E.refused(
                                Refusal(
                                    error.requested,
                                    error.available,
                                    0,
                                    error.code,
                                )
                            )
                        )
                else:
                    if not waiter[].retry.admitted:
                        if (
                            domain[].prepared
                            and domain[].retry_waiters
                            == domain[].capacity.retry_waiters
                        ):
                            result = Exit[Self.A, TxSubscriptionError].failure(
                                Self.E.refused(
                                    Refusal(0, 0, 0, MemoryError.NoSlot)
                                )
                            )
                        else:
                            domain[].retry_waiters += 1
                            waiter[].retry.admitted = True
                    if not result:
                        if not waiter[].linked:
                            waiter[].next = cursor[].waiters
                            if cursor[].waiters:
                                cursor[].waiters.value()[].previous = waiter
                            cursor[].waiters = waiter
                            waiter[].linked = True
                        if not waiter[].retry.linked:
                            var record = Pointer[
                                _RetryRecord, MutUnsafeUntrackedOrigin
                            ](
                                unsafe_from_address=Int(
                                    Pointer(to=waiter[].retry)
                                )
                            )
                            record[].next = domain[].waiters
                            if domain[].waiters:
                                domain[].waiters.value()[].previous = record
                            domain[].waiters = record
                            record[].linked = True
                            record[].notified_epoch = domain[].epoch.load[
                                ordering=Ordering.relaxed
                            ]()
                        try:
                            context._arm_wake(waiter[].retry.wake)
                        except error:
                            result = Exit[Self.A, TxSubscriptionError].failure(
                                Self.E.refused(
                                    Refusal(
                                        error.requested,
                                        error.available,
                                        0,
                                        error.code,
                                    )
                                )
                            )
        if result:
            self._unlink()
            self._done = True
        return result^


@fieldwise_init
struct TxSubscriptionRef[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _unsafe_cell: TxRef[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    @staticmethod
    def prepare(
        domain: TransactionDomain, var initial: Self.T
    ) raises TransactionDomainError -> Self:
        var result = TxRef[Self.T].prepare(domain, initial^)
        try:
            return Self(result^.take())
        except refused:
            var reason, original = refused^.take_parts()
            _ = original^
            raise reason^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_cell.try_clone())

    @staticmethod
    def new(
        domain: TransactionDomain, var initial: Self.T
    ) raises TransactionDomainError -> Self:
        return Self.prepare(domain, initial^)

    def stream[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[TxSubscriptionError, R],
        cleanup: PreparedCleanupConfig[TxSubscriptionError],
    ) -> Stream[PreparedTxValue[Self.T], TxSubscriptionError, R]:
        # The reactive source already owns the stock initial-snapshot reader,
        # version waiter and scoped disposal; this is the canonical facade.
        from ..reactivity.tx_source import TxSubscriptionSource

        try:
            var source = TxSubscriptionSource[Self.T, R].new(
                self.try_clone(), construction.try_clone()
            )
            return source.changes(construction, cleanup)
        except error:
            return .refused(error^, construction._on_memory)

    def get[
        E: Movable & Deinitable
    ](self, construction: PreparedMemory) raises MemoryError -> Transaction[
        PreparedTxValue[Self.T], E
    ]:
        return read[Self.T, E](self._unsafe_cell, construction)

    def set[
        E: Movable & Deinitable
    ](
        self, value: PreparedTxValue[Self.T], construction: PreparedMemory
    ) raises MemoryError -> Transaction[NoneType, E]:
        return write[Self.T, E](self._unsafe_cell, value, construction)

    def subscribe_now(
        self, memory: PreparedMemory
    ) raises MemoryError -> Tuple[
        PreparedTxValue[Self.T], TxSubscription[Self.T]
    ]:
        var reserved = memory.reserve[_Cursor[Self.T]]()
        var cell = self._unsafe_cell.try_clone()
        var version, value = self._unsafe_cell.inspect_committed()
        return value^, TxSubscription[Self.T](
            reserved^.initialize(_Cursor[Self.T](cell^, version)).share()
        )

    def read_committed[
        R: HasMemory, on_memory: def(MemoryError) thin -> TxSubscriptionError
    ](
        self,
        mut construction: PreparedMemory,
    ) raises MemoryError -> Effect[
        PreparedTxValue[Self.T], TxSubscriptionError, R
    ]:
        return Effect[PreparedTxValue[Self.T], TxSubscriptionError, R].leaf[
            Self, Self._read_committed[R], on_memory
        ](self.try_clone(), construction)

    def read_committed[
        R: HasMemory
    ](self, construction: EffectConstruction[TxSubscriptionError, R]) -> Effect[
        PreparedTxValue[Self.T], TxSubscriptionError, R
    ]:
        try:
            return Effect[
                PreparedTxValue[Self.T], TxSubscriptionError, R
            ]._leaf_with_storage[Self, Self._read_committed[R]](
                construction, self.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def _read_committed[
        R: HasMemory
    ](source: Self, mut env: R) -> Outcome[
        PreparedTxValue[Self.T], TxSubscriptionError
    ]:
        try:
            var version, value = source._unsafe_cell.inspect_committed()
            _ = version
            return Outcome[
                PreparedTxValue[Self.T], TxSubscriptionError
            ].success(value^)
        except error:
            _ = error^
            return Outcome[
                PreparedTxValue[Self.T], TxSubscriptionError
            ].failure(TxSubscriptionError(TxSubscriptionError.MissingCell))

    def subscribe[
        R: HasMemory, on_memory: def(MemoryError) thin -> TxSubscriptionError
    ](
        self,
        mut construction: PreparedMemory,
    ) raises MemoryError -> Effect[
        Tuple[PreparedTxValue[Self.T], TxSubscription[Self.T]],
        TxSubscriptionError,
        R,
    ]:
        return Effect[
            Tuple[PreparedTxValue[Self.T], TxSubscription[Self.T]],
            TxSubscriptionError,
            R,
        ].leaf_reason[Self, Self._subscribe[R], on_memory](
            self.try_clone(), construction
        )

    def subscribe[
        R: HasMemory
    ](self, construction: EffectConstruction[TxSubscriptionError, R]) -> Effect[
        Tuple[PreparedTxValue[Self.T], TxSubscription[Self.T]],
        TxSubscriptionError,
        R,
    ]:
        try:
            return Effect[
                Tuple[PreparedTxValue[Self.T], TxSubscription[Self.T]],
                TxSubscriptionError,
                R,
            ].leaf_reason_with_storage[Self, Self._subscribe[R]](
                construction, self.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def _subscribe[
        R: HasMemory
    ](source: Self, mut env: R) -> Exit[
        Tuple[PreparedTxValue[Self.T], TxSubscription[Self.T]],
        TxSubscriptionError,
    ]:
        try:
            return Exit[
                Tuple[PreparedTxValue[Self.T], TxSubscription[Self.T]],
                TxSubscriptionError,
            ].success(source.subscribe_now(env.memory()))
        except error:
            return Exit[
                Tuple[PreparedTxValue[Self.T], TxSubscription[Self.T]],
                TxSubscriptionError,
            ].failure(
                FailureReason[TxSubscriptionError].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
