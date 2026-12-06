"""Ordinary retained PubSub recipes over the canonical broadcast engine."""
from std.atomic import Atomic
from ..core.computation import Effect, EffectConstruction, Exit, HasMemory
from ..core.capture import require_owned_capture
from ..core.outcome import FailureReason
from ..memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SharedSlot,
    Reservation,
)
from ..runtime.poll import RunContext
from .pub_sub import (
    PreparedPubSub,
    PreparedPublish,
    PreparedSubscription,
    PubSubOptions,
    PubSubError,
    PubSubShutdown,
    PublishReport,
)
from .pub_sub_capacity import PubSubPublicationCapacity, PubSubShutdownCapacity
from .pub_sub_bound.construction import PubSubConstruction
from .pub_sub_bound.publications import (
    PubSubPublicationMemory,
    PubSubPublicationStorage,
)
from .pub_sub_bound.shutdown import PubSubShutdownMemory, PubSubShutdownStorage
from .pub_sub_reason import _reason, _PubSubReasonOperation
from .pub_sub_subscription import Subscription
from .pub_sub_bound.subscriptions import (
    PubSubSubscriptionMemory,
    PubSubSubscriptionStorage,
)
from .queue import BoundedQueueCapacity


struct _Candidate[T: Movable & Deinitable](Movable):
    var claim: Atomic[Int64]
    var value: Optional[Self.T]

    def __init__(out self, var value: Self.T):
        self.claim = Atomic[Int64](0)
        self.value = value^


def _claim_candidate[
    T: Movable & Deinitable
](candidate: SharedSlot[_Candidate[T]]) raises PubSubError -> T:
    var cell = candidate._unsafe_mut_pointer()
    var expected = Int64(0)
    if not cell[].claim.compare_exchange(expected, Int64(1)):
        raise PubSubError(PubSubError.value_consumed)
    return cell[].value.take()


@fieldwise_init
struct _Owned[T: Movable & Deinitable](Movable):
    var hub: PreparedPubSub[Self.T]
    var candidate: SharedSlot[_Candidate[Self.T]]


def _owned[
    T: Movable & Deinitable, R: HasMemory
](
    capture: _Owned[T], mut environment: R, context: RunContext
) raises MemoryError -> _PubSubReasonOperation[PreparedPublish[T]]:
    var memory = context.work_memory(environment.memory())
    try:
        var admission = capture.hub.admit_publication(memory)
        var value = _claim_candidate(capture.candidate)
        return _PubSubReasonOperation[PreparedPublish[T]](
            admission^.start(value^)
        )
    except error:
        return _PubSubReasonOperation[PreparedPublish[T]](error^)


@fieldwise_init
struct _Factory[T: Movable & Deinitable, F: def() -> T](Movable):
    var hub: PreparedPubSub[Self.T]
    var factory: SharedSlot[Self.F]


def _produce[
    T: Movable & Deinitable, F: def() -> T, R: HasMemory
](
    capture: _Factory[T, F], mut environment: R, context: RunContext
) raises MemoryError -> _PubSubReasonOperation[PreparedPublish[T]]:
    var memory = context.work_memory(environment.memory())
    try:
        var admission = capture.hub.admit_publication(memory)
        var value = capture.factory.value()()
        return _PubSubReasonOperation[PreparedPublish[T]](
            admission^.start(value^)
        )
    except error:
        return _PubSubReasonOperation[PreparedPublish[T]](error^)


@fieldwise_init
struct _Make[R: HasMemory](Movable):
    var options: PubSubOptions
    var construction: EffectConstruction[PubSubError, Self.R]


def _make[
    T: Movable & Deinitable, R: HasMemory
](capture: _Make[R], mut environment: R, mut context: RunContext) -> Exit[
    PubSub[T], PubSubError
]:
    var memory: PreparedMemory
    try:
        memory = context.work_memory(environment.memory())
    except error:
        return .failure(
            FailureReason[PubSubError].expected(
                capture.construction._on_memory(error)
            )
        )
    try:
        return .success(PubSub[T].new(capture.options, memory))
    except error:
        if error.memory:
            return .failure(
                FailureReason[PubSubError].expected(
                    capture.construction._on_memory(error.memory.take())
                )
            )
        return .failure(_reason(error^))


@fieldwise_init
struct _Subscribe[T: Movable & Deinitable, R: HasMemory](Movable):
    var hub: PreparedPubSub[Self.T]
    var construction: EffectConstruction[PubSubError, Self.R]


def _subscribe[
    T: Movable & Deinitable, R: HasMemory
](
    capture: _Subscribe[T, R], mut environment: R, mut context: RunContext
) -> Exit[Subscription[T], PubSubError]:
    var metadata: Reservation[PreparedSubscription[T]]
    try:
        var memory = context.work_memory(environment.memory())
        metadata = memory.reserve[PreparedSubscription[T]]()
    except error:
        return .failure(
            FailureReason[PubSubError].expected(
                capture.construction._on_memory(error)
            )
        )
    try:
        var subscription = capture.hub.subscribe()
        return .success(
            Subscription[T](
                unsafe_owner=metadata^.initialize(subscription^).share()
            )
        )
    except error:
        if error.memory:
            return .failure(
                FailureReason[PubSubError].expected(
                    capture.construction._on_memory(error.memory.take())
                )
            )
        return .failure(_reason(error^))


def _same_hub[
    T: Movable & Deinitable
](left: PreparedPubSub[T], right: PreparedPubSub[T]) -> Bool:
    return (
        left._unsafe_hub._unsafe_mut_pointer()
        == right._unsafe_hub._unsafe_mut_pointer()
    )


def _wrong_hub() -> PubSubError:
    return PubSubError(
        PubSubError.memory_refused,
        MemoryError(MemoryError.UnsupportedRunContract),
    )


@fieldwise_init
struct _BoundOwned[T: Movable & Deinitable](Movable):
    var hub: PreparedPubSub[Self.T]
    var storage: PubSubPublicationStorage[Self.T]
    var candidate: SharedSlot[_Candidate[Self.T]]


def _bound_owned[
    T: Movable & Deinitable, R: HasMemory
](
    capture: _BoundOwned[T],
    mut environment: R,
    context: RunContext,
) raises MemoryError -> _PubSubReasonOperation[PreparedPublish[T]]:
    if not _same_hub(capture.hub, capture.storage.hub):
        return _PubSubReasonOperation[PreparedPublish[T]](_wrong_hub())
    try:
        var admission = capture.storage.admit_publication()
        var value = _claim_candidate(capture.candidate)
        return _PubSubReasonOperation[PreparedPublish[T]](
            admission^.start(value^)
        )
    except error:
        return _PubSubReasonOperation[PreparedPublish[T]](error^)


@fieldwise_init
struct _BoundFactory[T: Movable & Deinitable, F: def() -> T](Movable):
    var hub: PreparedPubSub[Self.T]
    var storage: PubSubPublicationStorage[Self.T]
    var factory: SharedSlot[Self.F]


def _bound_produce[
    T: Movable & Deinitable, F: def() -> T, R: HasMemory
](
    capture: _BoundFactory[T, F],
    mut environment: R,
    context: RunContext,
) raises MemoryError -> _PubSubReasonOperation[PreparedPublish[T]]:
    if not _same_hub(capture.hub, capture.storage.hub):
        return _PubSubReasonOperation[PreparedPublish[T]](_wrong_hub())
    try:
        var admission = capture.storage.admit_publication()
        var value = capture.factory.value()()
        return _PubSubReasonOperation[PreparedPublish[T]](
            admission^.start(value^)
        )
    except error:
        return _PubSubReasonOperation[PreparedPublish[T]](error^)


@fieldwise_init
struct _Shutdown[T: Movable & Deinitable](Movable):
    var hub: PreparedPubSub[Self.T]
    var mode: PubSubShutdown


def _shutdown[
    T: Movable & Deinitable, R: HasMemory
](capture: _Shutdown[T], mut environment: R,) -> Exit[Bool, PubSubError]:
    try:
        return .success(
            capture.hub.shutdown_checked(capture.mode, environment.memory())
        )
    except error:
        return .failure(_reason(error^))


@fieldwise_init
struct _BoundShutdown[T: Movable & Deinitable](Movable):
    var hub: PreparedPubSub[Self.T]
    var storage: PubSubShutdownStorage[Self.T]
    var mode: PubSubShutdown


def _bound_shutdown[
    T: Movable & Deinitable, R: HasMemory
](capture: _BoundShutdown[T], mut environment: R,) -> Exit[Bool, PubSubError]:
    if not _same_hub(capture.hub, capture.storage.hub):
        return .failure(_reason(_wrong_hub()))
    try:
        return .success(capture.storage.shutdown_now(capture.mode))
    except error:
        return .failure(_reason(error^))


@fieldwise_init
struct PubSub[T: Movable & Deinitable](Movable):
    """Own one canonical hub; all recipe aliases retain that same provider."""

    var _hub: PreparedPubSub[Self.T]

    @staticmethod
    def new(
        options: PubSubOptions, memory: PreparedMemory
    ) raises PubSubError -> Self:
        require_owned_capture[Self.T]()
        var checked = options.validate()
        return Self(
            PreparedPubSub[Self.T](
                memory,
                memory,
                memory,
                memory,
                checked.capacity,
                checked.overflow,
                checked.replay,
            )
        )

    @staticmethod
    def new_with_memory(
        construction: PubSubConstruction[Self.T],
    ) raises PubSubError -> Self:
        """Create within the caller's already admitted bounded construction bank.
        """
        return Self(construction.create())

    @staticmethod
    def from_prepared_owner(var hub: PreparedPubSub[Self.T]) -> Self:
        """Adopt an already prepared canonical hub without duplicating state."""
        return Self(hub^)

    def prepared(ref self) -> ref[self] PreparedPubSub[Self.T]:
        return self._hub

    def subscriber_count(self) -> Int:
        return self._hub.subscriber_count()

    def is_shutdown(self) -> Bool:
        return self._hub.is_shutdown()

    def shutdown_now(self, mode: PubSubShutdown) -> Bool:
        return self._hub.shutdown_now(mode)

    def prepare_subscriptions(
        self,
        plan: MemoryPlan,
        capacity: BoundedQueueCapacity,
        subscriptions: Int,
    ) raises MemoryError -> PubSubSubscriptionStorage[Self.T]:
        var memory = PubSubSubscriptionMemory[Self.T].prepare(
            plan, capacity, subscriptions
        )
        return memory.bind(self._hub)

    def prepare_publications(
        self, plan: MemoryPlan, capacity: PubSubPublicationCapacity
    ) raises MemoryError -> PubSubPublicationStorage[Self.T]:
        var memory = PubSubPublicationMemory[Self.T].prepare(plan, capacity)
        return memory.bind(self._hub)

    def prepare_shutdown(
        self, plan: MemoryPlan, capacity: PubSubShutdownCapacity
    ) raises MemoryError -> PubSubShutdownStorage[Self.T]:
        var memory = PubSubShutdownMemory[Self.T].prepare(plan, capacity)
        return memory.bind(self._hub)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._hub.try_clone())

    @staticmethod
    def make[
        R: HasMemory
    ](
        construction: EffectConstruction[PubSubError, R], options: PubSubOptions
    ) -> Effect[Self, PubSubError, R]:
        comptime Result = Effect[Self, PubSubError, R]
        try:
            return Result.leaf_context_with_storage[_Make[R], _make[Self.T, R]](
                construction, _Make[R](options, construction.try_clone())
            )
        except error:
            return Result.construction_refused(construction, error^)

    def publish[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
        var value: Self.T,
    ) -> Effect[PublishReport, PubSubError, R]:
        require_owned_capture[Self.T]()
        comptime Result = Effect[PublishReport, PubSubError, R]
        try:
            var candidate = (
                construction.memory()
                .reserve[_Candidate[Self.T]]()
                .initialize(_Candidate[Self.T](value^))
                .share()
            )
            return Result.pending_reason_with_storage[
                _Owned[Self.T],
                _PubSubReasonOperation[PreparedPublish[Self.T]],
                _owned[Self.T, R],
            ](construction, _Owned[Self.T](self._hub.try_clone(), candidate^))
        except error:
            return Result.construction_refused(construction, error^)

    def publish_with[
        R: HasMemory, F: def() -> Self.T
    ](
        self, construction: EffectConstruction[PubSubError, R], var factory: F
    ) -> Effect[PublishReport, PubSubError, R]:
        require_owned_capture[F]()
        comptime Result = Effect[PublishReport, PubSubError, R]
        try:
            var owner = (
                construction.memory().reserve[F]().initialize(factory^).share()
            )
            return Result.pending_reason_with_storage[
                _Factory[Self.T, F],
                _PubSubReasonOperation[PreparedPublish[Self.T]],
                _produce[Self.T, F, R],
            ](construction, _Factory[Self.T, F](self._hub.try_clone(), owner^))
        except error:
            return Result.construction_refused(construction, error^)

    def subscribe[
        R: HasMemory
    ](self, construction: EffectConstruction[PubSubError, R]) -> Effect[
        Subscription[Self.T], PubSubError, R
    ]:
        comptime Result = Effect[Subscription[Self.T], PubSubError, R]
        try:
            return Result.leaf_context_with_storage[
                _Subscribe[Self.T, R], _subscribe[Self.T, R]
            ](
                construction,
                _Subscribe[Self.T, R](
                    self._hub.try_clone(), construction.try_clone()
                ),
            )
        except error:
            return Result.construction_refused(construction, error^)

    def subscribe_with_storage[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
        subscriptions: PubSubSubscriptionStorage[Self.T],
    ) -> Effect[Subscription[Self.T], PubSubError, R]:
        comptime Result = Effect[Subscription[Self.T], PubSubError, R]
        if not _same_hub(self._hub, subscriptions.hub):
            return Result.construction_refused(
                construction, MemoryError(MemoryError.UnsupportedRunContract)
            )
        try:
            return Result.leaf_context_with_storage[
                _Subscribe[Self.T, R], _subscribe[Self.T, R]
            ](
                construction,
                _Subscribe[Self.T, R](
                    subscriptions.hub.try_clone(), construction.try_clone()
                ),
            )
        except error:
            return Result.construction_refused(construction, error^)

    def publish_with_storage[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
        publication: PubSubPublicationStorage[Self.T],
        var value: Self.T,
    ) -> Effect[PublishReport, PubSubError, R]:
        require_owned_capture[Self.T]()
        comptime Result = Effect[PublishReport, PubSubError, R]
        try:
            var candidate = (
                construction.memory()
                .reserve[_Candidate[Self.T]]()
                .initialize(_Candidate[Self.T](value^))
                .share()
            )
            return Result.pending_reason_with_storage[
                _BoundOwned[Self.T],
                _PubSubReasonOperation[PreparedPublish[Self.T]],
                _bound_owned[Self.T, R],
            ](
                construction,
                _BoundOwned[Self.T](
                    self._hub.try_clone(), publication.try_clone(), candidate^
                ),
            )
        except error:
            return Result.construction_refused(construction, error^)

    def publish_factory_with_storage[
        R: HasMemory, F: def() -> Self.T
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
        publication: PubSubPublicationStorage[Self.T],
        var factory: F,
    ) -> Effect[PublishReport, PubSubError, R]:
        require_owned_capture[F]()
        comptime Result = Effect[PublishReport, PubSubError, R]
        try:
            var owner = (
                construction.memory().reserve[F]().initialize(factory^).share()
            )
            return Result.pending_reason_with_storage[
                _BoundFactory[Self.T, F],
                _PubSubReasonOperation[PreparedPublish[Self.T]],
                _bound_produce[Self.T, F, R],
            ](
                construction,
                _BoundFactory[Self.T, F](
                    self._hub.try_clone(), publication.try_clone(), owner^
                ),
            )
        except error:
            return Result.construction_refused(construction, error^)

    def shutdown[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
        mode: PubSubShutdown,
    ) -> Effect[Bool, PubSubError, R]:
        comptime Result = Effect[Bool, PubSubError, R]
        try:
            return Result.leaf_reason_with_storage[
                _Shutdown[Self.T], _shutdown[Self.T, R]
            ](construction, _Shutdown[Self.T](self._hub.try_clone(), mode))
        except error:
            return Result.construction_refused(construction, error^)

    def shutdown_with_storage[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
        cleanup: PubSubShutdownStorage[Self.T],
        mode: PubSubShutdown,
    ) -> Effect[Bool, PubSubError, R]:
        comptime Result = Effect[Bool, PubSubError, R]
        try:
            return Result.leaf_reason_with_storage[
                _BoundShutdown[Self.T], _bound_shutdown[Self.T, R]
            ](
                construction,
                _BoundShutdown[Self.T](
                    self._hub.try_clone(), cleanup.try_clone(), mode
                ),
            )
        except error:
            return Result.construction_refused(construction, error^)
