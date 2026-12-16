"""Ordinary queue Effects using the shared prepared transfer kernel."""
from std.atomic import Atomic
from ...core.computation import Effect, EffectConstruction, Exit, HasMemory
from ...core.capture import require_owned_capture, UnsafeAuditedCapture
from ...core.outcome import Outcome, FailureReason
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...runtime.poll import RunContext, ComposedOperation, _poll_operation
from ._core import (
    PreparedQueue,
    PreparedQueueItem,
    PreparedQueueOffer,
    PreparedQueueTake,
    PreparedQueueCapturedOffer,
    QueueReasonOperation,
    QueueCapacity,
    QueueShutdown,
    QueueError,
    _error,
)


@fieldwise_init
struct _Make(Movable, UnsafeAuditedCapture):
    var capacity: QueueCapacity
    var mapper: def(MemoryError) thin -> QueueError

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The exact thin mapper stores code only, without an environment or
        # captured payload. Capacity is the sole retained application value.
        require_owned_capture[QueueCapacity]()


def _make[
    T: Movable & Deinitable, R: HasMemory
](capture: _Make, mut environment: R, mut context: RunContext) -> Exit[
    AsyncQueue[T], QueueError
]:
    try:
        var memory = context.work_memory(environment.memory())
        return .success(AsyncQueue[T].new(memory, capture.capacity))
    except error:
        return .failure(
            FailureReason[QueueError].expected(capture.mapper(error))
        )


@fieldwise_init
struct _SharedFactory[T: Movable & Deinitable, F: def() -> T](
    Movable, def() -> T
):
    var owner: SharedSlot[Self.F]

    def __call__(self) -> Self.T:
        return self.owner.value()()


@fieldwise_init
struct _Repeat[T: Movable & Deinitable, F: def() -> T](Movable):
    var queue: PreparedQueue[Self.T]
    var factory: SharedSlot[Self.F]


def _repeat[
    T: Movable & Deinitable, F: def() -> T, R: HasMemory
](
    capture: _Repeat[T, F], mut environment: R, context: RunContext
) raises MemoryError -> QueueReasonOperation[
    PreparedQueueCapturedOffer[T, _SharedFactory[T, F]]
]:
    comptime Operation = PreparedQueueCapturedOffer[T, _SharedFactory[T, F]]
    var memory = context.work_memory(environment.memory())
    var factory = _SharedFactory[T, F](capture.factory.try_clone())
    try:
        var admission = capture.queue.reserve_offer(memory)
        return QueueReasonOperation[Operation](admission^.start(factory^))
    except error:
        return QueueReasonOperation[Operation](error^)


struct _Candidate[T: Movable & Deinitable](Movable):
    var claimed: Atomic[Int64]
    var value: Optional[Self.T]

    def __init__(out self, var value: Self.T):
        self.claimed = Atomic[Int64](0)
        self.value = value^


@fieldwise_init
struct _OwnedOffer[T: Movable & Deinitable](ComposedOperation):
    comptime A = NoneType
    comptime E = QueueError
    var base: PreparedQueueOffer[Self.T]
    var candidate: SharedSlot[_Candidate[Self.T]]
    var started: Bool
    var done: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, QueueError]]:
        if self.done:
            return None
        if not self.started:
            if (
                not context.interrupted()
                and not self.base._unsafe_interrupted
                and not self.base._closed()
            ):
                try:
                    self.base._bind_context(context)
                except error:
                    self.done = True
                    self.base._unsafe_done = True
                    self.base._unsafe_payload = None
                    self.base._unsafe_record = None
                    return Outcome[NoneType, QueueError].failure(
                        QueueError(QueueError.memory_refused, error^)
                    )
                if self.base._unsafe_record.value().value().is_interrupted():
                    return _poll_operation(self.base, context)
                var owner = self.candidate._unsafe_mut_pointer()
                var expected = Int64(0)
                if not owner[].claimed.compare_exchange(expected, Int64(1)):
                    self.done = True
                    return Outcome[NoneType, QueueError].failure(
                        _error(QueueError.consumed)
                    )
                self.base._unsafe_value = owner[].value.take()
            self.started = True
        var result = _poll_operation(self.base, context)
        if result:
            self.done = True
        return result^

    def request_interrupt(mut self):
        self.base.request_interrupt()

    def cancelled(self) -> QueueError:
        return self.base.cancelled()

    def driver_lost(self) -> QueueError:
        return self.base.driver_lost()

    def settle_driver_loss_outcome(mut self) -> Outcome[NoneType, QueueError]:
        return self.base.settle_driver_loss_outcome()


@fieldwise_init
struct _Owned[T: Movable & Deinitable](Movable):
    var queue: PreparedQueue[Self.T]
    var candidate: SharedSlot[_Candidate[Self.T]]


def _owned[
    T: Movable & Deinitable, R: HasMemory
](
    capture: _Owned[T], mut environment: R, context: RunContext
) raises MemoryError -> QueueReasonOperation[_OwnedOffer[T]]:
    var memory = context.work_memory(environment.memory())
    var candidate = capture.candidate.try_clone()
    try:
        var admission = capture.queue.reserve_offer(memory)
        return QueueReasonOperation[_OwnedOffer[T]](
            _OwnedOffer[T](admission^._into_base(), candidate^, False, False)
        )
    except error:
        return QueueReasonOperation[_OwnedOffer[T]](error^)


@fieldwise_init
struct _Take[T: Movable & Deinitable](ComposedOperation):
    comptime A = Self.T
    comptime E = FailureReason[QueueError]
    var base: QueueReasonOperation[PreparedQueueTake[Self.T]]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.T, QueueError]]:
        var result = _poll_operation(self.base, context)
        if not result:
            return None
        var ready = result.take()
        try:
            var item = ready^.take()
            return Outcome[Self.A, Self.E].success(item^.into_inner())
        except error:
            return Outcome[Self.A, Self.E].failure(error^)

    def request_interrupt(mut self):
        self.base.request_interrupt()

    def cancelled(self) -> Self.E:
        return self.base.cancelled()

    def driver_lost(self) -> Self.E:
        return self.base.driver_lost()

    def settle_driver_loss_outcome(mut self) -> Exit[Self.T, QueueError]:
        var ready = self.base.settle_driver_loss_outcome()
        try:
            var item = ready^.take()
            return Outcome[Self.A, Self.E].success(item^.into_inner())
        except error:
            return Outcome[Self.A, Self.E].failure(error^)


def _take[
    T: Movable & Deinitable, R: HasMemory
](
    queue: PreparedQueue[T], mut environment: R, context: RunContext
) raises MemoryError -> _Take[T]:
    var memory = context.work_memory(environment.memory())
    try:
        return _Take[T](
            QueueReasonOperation[PreparedQueueTake[T]](queue.take(memory))
        )
    except error:
        return _Take[T](QueueReasonOperation[PreparedQueueTake[T]](error^))


def _size[
    T: Movable & Deinitable, R: HasMemory
](queue: PreparedQueue[T], mut environment: R) -> Outcome[Int, QueueError]:
    return .success(queue.size_now())


@fieldwise_init
struct _Shutdown[T: Movable & Deinitable](Movable):
    var queue: PreparedQueue[Self.T]
    var mode: QueueShutdown


def _shutdown[
    T: Movable & Deinitable, R: HasMemory
](capture: _Shutdown[T], mut environment: R) -> Outcome[NoneType, QueueError]:
    capture.queue.shutdown_ordinary_now(capture.mode)
    return .success(None)


@fieldwise_init
struct _Copy[T: Copyable & Deinitable](Movable, def() -> T):
    var value: Self.T

    def __call__(self) -> Self.T:
        return self.value.copy()


@fieldwise_init
struct AsyncQueue[T: Movable & Deinitable](Movable):
    """Retain one shared FIFO; operations use the executing R's work region."""

    var _queue: PreparedQueue[Self.T]

    @staticmethod
    def new(
        memory: PreparedMemory, capacity: QueueCapacity
    ) raises MemoryError -> Self:
        require_owned_capture[Self.T]()
        try:
            return Self(PreparedQueue[Self.T](memory, memory, capacity))
        except error:
            if error.memory:
                raise error.memory.take()
            raise MemoryError(MemoryError.InvalidLayout)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._queue.try_clone())

    @staticmethod
    def make[
        R: HasMemory
    ](
        construction: EffectConstruction[QueueError, R], capacity: QueueCapacity
    ) -> Effect[Self, QueueError, R]:
        return Effect[Self, QueueError, R].leaf_context_with_storage[
            _Make, _make[Self.T, R]
        ](construction, _Make(capacity, construction._on_memory))

    def offer[
        R: HasMemory
    ](
        self, construction: EffectConstruction[QueueError, R], var value: Self.T
    ) -> Effect[NoneType, QueueError, R]:
        comptime Result = Effect[NoneType, QueueError, R]
        try:
            var candidate = (
                construction.memory()
                .reserve[_Candidate[Self.T]]()
                .initialize(_Candidate[Self.T](value^))
                .share()
            )
            return Result.pending_reason_with_storage[
                _Owned[Self.T],
                QueueReasonOperation[_OwnedOffer[Self.T]],
                _owned[Self.T, R],
            ](construction, _Owned[Self.T](self._queue.try_clone(), candidate^))
        except error:
            return Result.construction_refused(construction, error^)

    def offer_with[
        R: HasMemory, F: def() -> Self.T
    ](
        self, construction: EffectConstruction[QueueError, R], var factory: F
    ) -> Effect[NoneType, QueueError, R]:
        require_owned_capture[F]()
        comptime Result = Effect[NoneType, QueueError, R]
        try:
            var owner = (
                construction.memory().reserve[F]().initialize(factory^).share()
            )
            return Result.pending_reason_with_storage[
                _Repeat[Self.T, F],
                QueueReasonOperation[
                    PreparedQueueCapturedOffer[
                        Self.T, _SharedFactory[Self.T, F]
                    ]
                ],
                _repeat[Self.T, F, R],
            ](construction, _Repeat[Self.T, F](self._queue.try_clone(), owner^))
        except error:
            return Result.construction_refused(construction, error^)

    def offer_cloned[
        R: HasMemory
    ](
        self, construction: EffectConstruction[QueueError, R], var value: Self.T
    ) -> Effect[NoneType, QueueError, R] where conforms_to(Self.T, Copyable):
        return self.offer_with[R, _Copy[Self.T]](
            construction, _Copy[Self.T](value^)
        )

    def take[
        R: HasMemory
    ](self, construction: EffectConstruction[QueueError, R]) -> Effect[
        Self.T, QueueError, R
    ]:
        comptime Result = Effect[Self.T, QueueError, R]
        try:
            return Result.pending_reason_with_storage[
                PreparedQueue[Self.T], _Take[Self.T], _take[Self.T, R]
            ](construction, self._queue.try_clone())
        except error:
            return Result.construction_refused(construction, error^)

    def size[
        R: HasMemory
    ](self, construction: EffectConstruction[QueueError, R]) -> Effect[
        Int, QueueError, R
    ]:
        comptime Result = Effect[Int, QueueError, R]
        try:
            return Result._leaf_with_storage[
                PreparedQueue[Self.T], _size[Self.T, R]
            ](construction, self._queue.try_clone())
        except error:
            return Result.construction_refused(construction, error^)

    def shutdown[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[QueueError, R],
        mode: QueueShutdown,
    ) -> Effect[NoneType, QueueError, R]:
        comptime Result = Effect[NoneType, QueueError, R]
        try:
            return Result._leaf_with_storage[
                _Shutdown[Self.T], _shutdown[Self.T, R]
            ](construction, _Shutdown[Self.T](self._queue.try_clone(), mode))
        except error:
            return Result.construction_refused(construction, error^)
