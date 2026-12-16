"""Scoped stream composition over the committed transactional subscription."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .pub_sub import TxPubSub, TxPubSubSubscription, TxPubSubError, _PubSubNext
from .core import PreparedTxValue, require_tx_value
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
    Refusal,
)
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..memory.cleanup import PreparedCleanupConfig
from ..scope.owner import ResourceValue
from ..scope.shared import SharedScope
from ..scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ..runtime.poll import PendingOperation, RunContext
from ..stream.cold import Stream, Chunk, EffectStreamReader


@fieldwise_init
struct _Release[T: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[TxPubSubError]
    var subscription: Optional[TxPubSubSubscription[Self.T]]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    def finish(mut self) -> Exit[NoneType, TxPubSubError]:
        if self.subscription:
            _ = self.subscription.value().dispose()
            self.subscription = None
        self.done = True
        return .success(None)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, TxPubSubError]]:
        if self.done:
            return None
        return self.finish()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Exit[NoneType, TxPubSubError]:
        return self.finish()

    def settle_driver_loss(mut self) -> Self.E:
        _ = self.finish()
        return self.driver_lost()


def _release[
    T: Movable & Deinitable
](
    unused: NoneType,
    var subscription: TxPubSubSubscription[T],
    primary: PrimaryOutcome[TxPubSubError],
) raises FailureReason[TxPubSubError] -> _Release[T]:
    return _Release[T](subscription^, False)


@fieldwise_init
struct _Pull[T: Movable & Deinitable](PendingOperation, UnsafeAuditedCapture):
    comptime Item = Tuple[UInt64, PreparedTxValue[Self.T]]
    comptime A = Chunk[Self.Item]
    comptime E = FailureReason[TxPubSubError]
    var pending: Optional[_PubSubNext[Self.T]]
    var initial: Optional[Exit[Self.A, TxPubSubError]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, TxPubSubError]]:
        if self.initial:
            return self.initial.take()
        if not self.pending:
            return None
        var ready = self.pending.value().poll(context)
        if not ready:
            return None
        self.pending = None
        try:
            return Exit[Self.A, TxPubSubError].success(
                Self.A.one(ready.take().take())
            )
        except reason:
            return Exit[Self.A, TxPubSubError].failure(reason^)

    def request_interrupt(mut self):
        if self.pending:
            self.pending.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return .expected(TxPubSubError.cancelled())

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self.pending = None
        return self.driver_lost()


@fieldwise_init
struct _Reader[T: Movable & Deinitable, R: HasMemory & Deinitable](
    EffectStreamReader, UnsafeAuditedCapture
):
    comptime Item = Tuple[UInt64, PreparedTxValue[Self.T]]
    comptime Error = TxPubSubError
    comptime Environment = Self.R
    var subscription: ResourceValue[TxPubSubSubscription[Self.T]]
    var memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()
        require_owned_capture[ResourceValue[TxPubSubSubscription[Self.T]]]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.subscription.try_clone(), self.memory.try_clone())

    def read(
        self, construction: EffectConstruction[TxPubSubError, Self.R]
    ) -> Effect[Chunk[Self.Item], TxPubSubError, Self.R]:
        try:
            return Effect[
                Chunk[Self.Item], TxPubSubError, Self.R
            ].pending_reason_with_storage[
                Self, _Pull[Self.T], _pull[Self.T, Self.R]
            ](
                construction, self.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[TxPubSubError, Self.R]
    ) -> Effect[NoneType, TxPubSubError, Self.R]:
        try:
            return Effect[NoneType, TxPubSubError, Self.R]._leaf_with_storage[
                Self, _close[Self.T, Self.R]
            ](construction, self.try_clone())
        except error:
            return .construction_refused(construction, error^)


def _close[
    T: Movable & Deinitable, R: HasMemory & Deinitable
](reader: _Reader[T, R], mut env: R) -> Outcome[NoneType, TxPubSubError]:
    def close(subscription: TxPubSubSubscription[T]) -> Bool:
        return subscription.dispose()

    _ = reader.subscription.with_value(close)
    return .success(None)


def _pull[
    T: Movable & Deinitable, R: HasMemory & Deinitable
](
    reader: _Reader[T, R], mut env: R, context: RunContext
) raises MemoryError -> _Pull[T]:
    def start(subscription: TxPubSubSubscription[T]) {reader} -> _Pull[T]:
        try:
            return _Pull[T](subscription.next_operation(reader.memory), None)
        except error:
            return _Pull[T](
                None,
                Exit[
                    Chunk[Tuple[UInt64, PreparedTxValue[T]]], TxPubSubError
                ].failure(
                    .refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                ),
            )

    var result = reader.subscription.with_value(start)
    if result:
        return result.take()
    return _Pull[T](
        None,
        Exit[Chunk[Tuple[UInt64, PreparedTxValue[T]]], TxPubSubError].failure(
            .defected(Defect.library(LibraryDefect.ResourceScopeEnded))
        ),
    )


@fieldwise_init
struct _Factory[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var source: TxPubSub[Self.T]
    var cleanup: PreparedCleanupConfig[TxPubSubError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_tx_value[Self.T]()


struct _ReaderCapture(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var memory: Optional[PreparedMemory]

    def __init__(out self, var memory: PreparedMemory):
        self.gate = BlockingSpinLock()
        self.memory = memory^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()


def _reader[
    T: Movable & Deinitable, R: HasMemory & Deinitable
](
    capture: SharedSlot[_ReaderCapture],
    var resource: ResourceValue[TxPubSubSubscription[T]],
) -> _Reader[T, R]:
    var pointer = capture._unsafe_mut_pointer()
    with BlockingScopedLock(pointer[].gate):
        return _Reader[T, R](resource^, pointer[].memory.take())


def _make[
    T: Movable & Deinitable, R: HasMemory & Deinitable
](
    factory: _Factory[T],
    var scope: SharedScope[TxPubSubError],
    construction: EffectConstruction[TxPubSubError, R],
) -> Effect[_Reader[T, R], TxPubSubError, R]:
    try:
        var reader_capture = (
            construction.memory()
            .reserve[_ReaderCapture]()
            .initialize(_ReaderCapture(construction.memory().try_clone()))
            .share()
        )
        var release_capture = (
            construction.memory().reserve[NoneType]().initialize(None).share()
        )
        var subscribe = factory.source.subscribe_with_storage[R](construction)
        var resource = _acquire_effect_in_scope_shared_with_storage[
            NoneType,
            TxPubSubSubscription[T],
            TxPubSubError,
            R,
            _Release[T],
            _release[T],
        ](
            construction,
            subscribe^,
            release_capture,
            scope,
            factory.cleanup.try_clone(),
        )
        return resource^.map_with_storage[
            SharedSlot[_ReaderCapture], _Reader[T, R], _reader[T, R]
        ](construction, reader_capture^)
    except error:
        return .construction_refused(construction, error^)


def stream[
    T: Movable & Deinitable, R: HasMemory & Deinitable
](
    source: TxPubSub[T],
    construction: EffectConstruction[TxPubSubError, R],
    cleanup: PreparedCleanupConfig[TxPubSubError],
) -> Stream[Tuple[UInt64, PreparedTxValue[T]], TxPubSubError, R]:
    try:
        return Stream[
            Tuple[UInt64, PreparedTxValue[T]], TxPubSubError, R
        ].from_effect_factory[_Reader[T, R], _Factory[T], _make[T, R]](
            _Factory[T](source.try_clone(), cleanup.try_clone()), construction
        )
    except error:
        return .refused(error^, construction._on_memory)
