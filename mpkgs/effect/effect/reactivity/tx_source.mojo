"""Transactional state sources reuse committed snapshots and native version waiters."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .source import ReactiveStateSource
from ..transactional.subscription import (
    TxSubscriptionRef,
    TxSubscription,
    TxSubscriptionError,
    _Next,
)
from ..transactional.core import PreparedTxValue, require_tx_value
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import Outcome, FailureReason, PrimaryOutcome, Defect
from ..core.defect import LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
)
from ..memory.cleanup import PreparedCleanupConfig
from ..scope.shared import SharedScope
from ..scope.owner import ResourceValue
from ..scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ..stream.cold import Stream, Chunk, EffectStreamReader
from ..runtime.poll import PendingOperation, RunContext


struct _State[A: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var initial: Optional[PreparedTxValue[Self.A]]
    var subscription: TxSubscription[Self.A]

    def __init__(
        out self,
        var initial: PreparedTxValue[Self.A],
        var subscription: TxSubscription[Self.A],
    ):
        self.gate = BlockingSpinLock()
        self.initial = initial^
        self.subscription = subscription^


@fieldwise_init
struct _Cursor[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var state: SharedSlot[_State[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.A]()

    def dispose(self):
        _ = self.state.value().subscription.dispose()


@fieldwise_init
struct _Release[T: Movable & Deinitable](PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[TxSubscriptionError]
    var cursor: Optional[_Cursor[Self.T]]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.cursor:
            self.cursor.value().dispose()
            self.cursor = None
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _release[
    A: Movable & Deinitable
](
    unused: NoneType,
    var cursor: _Cursor[A],
    primary: PrimaryOutcome[TxSubscriptionError],
) raises FailureReason[TxSubscriptionError] -> _Release[A]:
    return _Release[A](cursor^)


@fieldwise_init
struct _Pull[T: Movable & Deinitable](PendingOperation):
    comptime A = Chunk[PreparedTxValue[Self.T]]
    comptime E = FailureReason[TxSubscriptionError]
    var initial: Optional[PreparedTxValue[Self.T]]
    var operation: Optional[_Next[Self.T]]
    var failure: Optional[Self.E]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.failure:
            return Outcome[Self.A, Self.E].failure(self.failure.take())
        if self.initial:
            context._preserve_terminal_success = True
            return Outcome[Self.A, Self.E].success(
                Self.A.one(self.initial.take())
            )
        if not self.operation:
            return None
        var result = self.operation.value().poll(context)
        if not result:
            return None
        self.operation = None
        try:
            var value = result.take().take()
            context._preserve_terminal_success = True
            return Outcome[Self.A, Self.E].success(Self.A.one(value^))
        except reason:
            return Outcome[Self.A, Self.E].failure(reason^)

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        if self.operation:
            return self.operation.value().settle_driver_loss()
        return self.driver_lost()


@fieldwise_init
struct _Reader[A: Movable & Deinitable, R: HasMemory](
    EffectStreamReader, UnsafeAuditedCapture
):
    comptime Item = PreparedTxValue[Self.A]
    comptime Error = TxSubscriptionError
    comptime Environment = Self.R
    var cursor: ResourceValue[_Cursor[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.A]()

    def read(
        self, construction: EffectConstruction[TxSubscriptionError, Self.R]
    ) -> Effect[Chunk[Self.Item], TxSubscriptionError, Self.R]:
        try:
            var capture = _Read[Self.A, Self.R](
                self.cursor.try_clone(), construction.try_clone()
            )
            return Effect[
                Chunk[Self.Item], TxSubscriptionError, Self.R
            ].pending_reason_with_storage[
                _Read[Self.A, Self.R], _Pull[Self.A], _pull[Self.A, Self.R]
            ](
                construction, capture^
            )
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[TxSubscriptionError, Self.R]
    ) -> Effect[NoneType, TxSubscriptionError, Self.R]:
        try:
            return Effect[
                NoneType, TxSubscriptionError, Self.R
            ]._leaf_with_storage[
                ResourceValue[_Cursor[Self.A]], _close[Self.A, Self.R]
            ](
                construction, self.cursor.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _Read[A: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var cursor: ResourceValue[_Cursor[Self.A]]
    var construction: EffectConstruction[TxSubscriptionError, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.A]()


def _close[
    A: Movable & Deinitable, R: HasMemory
](resource: ResourceValue[_Cursor[A]], mut environment: R) -> Outcome[
    NoneType, TxSubscriptionError
]:
    def dispose(cursor: _Cursor[A]) -> Bool:
        cursor.dispose()
        return True

    _ = resource.with_value(dispose)
    return .success(None)


def _pull[
    A: Movable & Deinitable, R: HasMemory
](
    capture: _Read[A, R], mut environment: R, context: RunContext
) raises MemoryError -> _Pull[A]:
    def next(cursor: _Cursor[A]) {capture} -> Outcome[_Pull[A], MemoryError]:
        var state = cursor.state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].initial:
                return .success(_Pull[A](state[].initial.take(), None, None))
        try:
            return .success(
                _Pull[A](
                    None,
                    state[].subscription.next_operation(
                        capture.construction.memory()
                    ),
                    None,
                )
            )
        except error:
            return .failure(error^)

    var result = capture.cursor.with_value(next)
    if result:
        return result.take().take()
    return _Pull[A](
        None,
        None,
        FailureReason[TxSubscriptionError].defected(
            Defect.library(LibraryDefect.ResourceScopeEnded)
        ),
    )


@fieldwise_init
struct _Admission[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var state: Optional[Reservation[_State[Self.A]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.A]()


def _subscribe[
    A: Movable & Deinitable, R: HasMemory
](var reference: TxSubscriptionRef[A], mut environment: R) -> Exit[
    Tuple[PreparedTxValue[A], TxSubscription[A]], TxSubscriptionError
]:
    return TxSubscriptionRef[A]._subscribe[R](reference, environment)


def _cursor[
    A: Movable & Deinitable
](
    admission: SharedSlot[_Admission[A]],
    var snapshot: Tuple[PreparedTxValue[A], TxSubscription[A]],
) -> _Cursor[A]:
    var initial, subscription = snapshot^
    return _Cursor[A](
        admission._unsafe_mut_pointer()[]
        .state.take()
        .initialize(_State[A](initial^, subscription^))
        .share()
    )


def _reader[
    A: Movable & Deinitable, R: HasMemory
](unused: NoneType, var cursor: ResourceValue[_Cursor[A]]) -> _Reader[A, R]:
    return _Reader[A, R](cursor^)


@fieldwise_init
struct _Factory[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var reference: TxSubscriptionRef[Self.A]
    var cleanup: PreparedCleanupConfig[TxSubscriptionError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.A]()


def _make[
    A: Movable & Deinitable, R: HasMemory
](
    factory: _Factory[A],
    var scope: SharedScope[TxSubscriptionError],
    construction: EffectConstruction[TxSubscriptionError, R],
) -> Effect[_Reader[A, R], TxSubscriptionError, R]:
    ref reference = factory.reference
    try:
        var admission = (
            construction.memory()
            .reserve[_Admission[A]]()
            .initialize(
                _Admission[A](construction.memory().reserve[_State[A]]())
            )
            .share()
        )
        var release = (
            construction.memory().reserve[NoneType]().initialize(None).share()
        )
        var subscribe = Effect[
            Tuple[PreparedTxValue[A], TxSubscription[A]], TxSubscriptionError, R
        ].leaf_once_reason_with_storage[TxSubscriptionRef[A], _subscribe[A, R]](
            construction, reference.try_clone()
        )
        var acquire = subscribe^.map_with_storage[
            SharedSlot[_Admission[A]], _Cursor[A], _cursor[A]
        ](construction, admission^)
        var resource = _acquire_effect_in_scope_shared_with_storage[
            NoneType,
            _Cursor[A],
            TxSubscriptionError,
            R,
            _Release[A],
            _release[A],
        ](construction, acquire^, release, scope, factory.cleanup.try_clone())
        return resource^.map_with_storage[
            NoneType, _Reader[A, R], _reader[A, R]
        ](construction, None)
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct TxSubscriptionSource[A: Movable & Deinitable, R: HasMemory](
    ReactiveStateSource, UnsafeAuditedCapture
):
    comptime Snapshot = PreparedTxValue[Self.A]
    comptime ReadError = TxSubscriptionError
    comptime StreamError = TxSubscriptionError
    comptime Environment = Self.R
    var reference: TxSubscriptionRef[Self.A]
    var construction: EffectConstruction[TxSubscriptionError, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.A]()

    @staticmethod
    def new(
        var reference: TxSubscriptionRef[Self.A],
        var construction: EffectConstruction[TxSubscriptionError, Self.R],
    ) -> Self:
        Self.audit_capture()
        return Self(reference^, construction^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.reference.try_clone(), self.construction.try_clone())

    def read(self) -> Effect[Self.Snapshot, TxSubscriptionError, Self.R]:
        try:
            return Effect[
                Self.Snapshot, TxSubscriptionError, Self.R
            ]._leaf_with_storage[
                TxSubscriptionRef[Self.A],
                TxSubscriptionRef[Self.A]._read_committed[Self.R],
            ](
                self.construction, self.reference.try_clone()
            )
        except error:
            return .construction_refused(self.construction, error^)

    def changes(
        self,
        construction: EffectConstruction[TxSubscriptionError, Self.R],
        cleanup: PreparedCleanupConfig[TxSubscriptionError],
    ) -> Stream[Self.Snapshot, TxSubscriptionError, Self.R]:
        try:
            return Stream[
                Self.Snapshot, TxSubscriptionError, Self.R
            ].from_effect_factory[
                _Reader[Self.A, Self.R], _Factory[Self.A], _make[Self.A, Self.R]
            ](
                _Factory[Self.A](
                    self.reference.try_clone(), cleanup.try_clone()
                ),
                construction,
            )
        except error:
            return .refused(error^, construction._on_memory)
