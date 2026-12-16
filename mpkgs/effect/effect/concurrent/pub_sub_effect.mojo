"""Scoped PubSub streams and cold environment-selected Effect operations."""
from .pub_sub import PubSubError, PubSubShutdown, PublishReport, PayloadView
from .pub_sub_ordinary import PubSub
from .pub_sub_subscription import Subscription
from .pub_sub_bound.subscriptions import PubSubSubscriptionStorage
from ..core.computation import Effect, EffectConstruction, Exit, HasMemory
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from ..memory.storage import MemoryError
from ..memory.cleanup import PreparedCleanupConfig
from ..runtime.poll import PendingOperation, RunContext
from ..scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ..scope.shared import SharedScope
from ..scope.owner import ResourceValue
from ..stream.cold import Stream, Chunk, EffectStreamReader


@fieldwise_init
struct _ReleaseSubscription[T: Movable & Deinitable](PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[PubSubError]
    var subscription: Optional[Subscription[Self.T]]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.subscription:
            _ = self.subscription.value().close_now()
            self.subscription = None
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


def _release_subscription[
    T: Movable & Deinitable
](
    unused: NoneType,
    var subscription: Subscription[T],
    primary: PrimaryOutcome[PubSubError],
) raises FailureReason[PubSubError] -> _ReleaseSubscription[T]:
    return _ReleaseSubscription[T](subscription^)


def _subscribe_scoped_impl[
    T: Movable & Deinitable, R: HasMemory
](
    hub: PubSub[T],
    scope: SharedScope[PubSubError],
    construction: EffectConstruction[PubSubError, R],
    cleanup: Optional[PreparedCleanupConfig[PubSubError]] = None,
    subscriptions: Optional[PubSubSubscriptionStorage[T]] = None,
) -> Effect[ResourceValue[Subscription[T]], PubSubError, R]:
    """Admit scope release before registering a fresh subscription per run."""
    try:
        var acquire: Effect[Subscription[T], PubSubError, R]
        if subscriptions:
            acquire = hub.subscribe_with_storage[R](
                construction, subscriptions.value()
            )
        else:
            acquire = hub.subscribe[R](construction)
        var selected: Optional[PreparedCleanupConfig[PubSubError]] = None
        if cleanup:
            selected = cleanup.value().try_clone()
        var release = (
            construction.memory().reserve[NoneType]().initialize(None).share()
        )
        return _acquire_effect_in_scope_shared_with_storage[
            NoneType,
            Subscription[T],
            PubSubError,
            R,
            _ReleaseSubscription[T],
            _release_subscription[T],
        ](construction, acquire^, release, scope, selected^)
    except error:
        return .construction_refused(construction, error^)


def subscribe_scoped[
    T: Movable & Deinitable, R: HasMemory
](
    hub: PubSub[T],
    scope: SharedScope[PubSubError],
    construction: EffectConstruction[PubSubError, R],
    cleanup: Optional[PreparedCleanupConfig[PubSubError]] = None,
    subscriptions: Optional[PubSubSubscriptionStorage[T]] = None,
) -> Effect[ResourceValue[Subscription[T]], PubSubError, R]:
    """Admit scope release before registering a fresh subscription per run."""
    return _subscribe_scoped_impl[T, R](
        hub, scope, construction, cleanup, subscriptions
    )


def _unit[
    R: HasMemory
](unused: NoneType, mut environment: R) -> Outcome[NoneType, PubSubError]:
    return .success(None)


@fieldwise_init
struct _Read[T: Movable & Deinitable, R: HasMemory](Movable):
    var subscription: ResourceValue[Subscription[Self.T]]
    var construction: EffectConstruction[PubSubError, Self.R]


def _read[
    T: Movable & Deinitable, R: HasMemory
](
    request: _Read[T, R],
    var unused: NoneType,
    mut environment: R,
) -> Effect[
    Chunk[PayloadView[T]], PubSubError, R
]:
    def pull(
        subscription: Subscription[T],
    ) {request} -> Effect[Chunk[PayloadView[T]], PubSubError, R]:
        return subscription.pull_chunk[R](request.construction)

    var selected = request.subscription.with_value(pull)
    if selected:
        return selected.take()
    return Effect[
        Chunk[PayloadView[T]], PubSubError, R
    ].from_exit_once_with_storage(
        request.construction,
        Exit[Chunk[PayloadView[T]], PubSubError].failure(
            FailureReason[PubSubError].defected(
                Defect.library(LibraryDefect.ResourceScopeEnded)
            )
        ),
    )


def _close[
    T: Movable & Deinitable, R: HasMemory
](
    handle: ResourceValue[Subscription[T]],
    mut environment: R,
) -> Outcome[
    NoneType, PubSubError
]:
    _ = handle.with_value(
        lambda (subscription: Subscription[T]) -> Bool: subscription.close_now()
    )
    return .success(None)


@fieldwise_init
struct _Reader[T: Movable & Deinitable, R: HasMemory](EffectStreamReader):
    comptime Item = PayloadView[Self.T]
    comptime Error = PubSubError
    comptime Environment = Self.R
    var subscription: ResourceValue[Subscription[Self.T]]

    def read(
        self, construction: EffectConstruction[PubSubError, Self.R]
    ) -> Effect[Chunk[Self.Item], PubSubError, Self.R]:
        try:
            var request = _Read[Self.T, Self.R](
                self.subscription.try_clone(), construction.try_clone()
            )
            var seed = Effect[NoneType, PubSubError, Self.R]._leaf_with_storage[
                NoneType,
                _unit[Self.R],
            ](construction, None)
            return seed^.flat_map_with_storage[
                _Read[Self.T, Self.R], Chunk[Self.Item], _read[Self.T, Self.R]
            ](construction, request^)
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[PubSubError, Self.R]
    ) -> Effect[NoneType, PubSubError, Self.R]:
        try:
            return Effect[NoneType, PubSubError, Self.R]._leaf_with_storage[
                ResourceValue[Subscription[Self.T]],
                _close[Self.T, Self.R],
            ](construction, self.subscription.try_clone())
        except error:
            return .construction_refused(construction, error^)


def _reader[
    T: Movable & Deinitable, R: HasMemory
](
    unused: NoneType,
    var subscription: ResourceValue[Subscription[T]],
) -> _Reader[T, R]:
    return _Reader[T, R](subscription^)


@fieldwise_init
struct _StreamFactory[T: Movable & Deinitable](Movable):
    var hub: PubSub[Self.T]
    var cleanup: Optional[PreparedCleanupConfig[PubSubError]]
    var subscriptions: Optional[PubSubSubscriptionStorage[Self.T]]


def _open[
    T: Movable & Deinitable, R: HasMemory
](
    factory: _StreamFactory[T],
    var scope: SharedScope[PubSubError],
    construction: EffectConstruction[PubSubError, R],
) -> Effect[_Reader[T, R], PubSubError, R]:
    var acquire = subscribe_scoped[T, R](
        factory.hub,
        scope,
        construction,
        factory.cleanup,
        factory.subscriptions,
    )
    return acquire^.map_with_storage[NoneType, _Reader[T, R], _reader[T, R]](
        construction, None
    )


def _stream_impl[
    T: Movable & Deinitable, R: HasMemory
](
    hub: PubSub[T],
    construction: EffectConstruction[PubSubError, R],
    cleanup: Optional[PreparedCleanupConfig[PubSubError]] = None,
    subscriptions: Optional[PubSubSubscriptionStorage[T]] = None,
) -> Stream[PayloadView[T], PubSubError, R]:
    """Open one scope-owned subscription; lag is a typed stream failure."""
    require_owned_capture[T]()
    try:
        var selected_cleanup: Optional[
            PreparedCleanupConfig[PubSubError]
        ] = None
        if cleanup:
            selected_cleanup = cleanup.value().try_clone()
        var selected_subscriptions: Optional[
            PubSubSubscriptionStorage[T]
        ] = None
        if subscriptions:
            selected_subscriptions = subscriptions.value().try_clone()
        return Stream[PayloadView[T], PubSubError, R].from_effect_factory[
            _Reader[T, R],
            _StreamFactory[T],
            _open[T, R],
        ](
            _StreamFactory[T](
                hub.try_clone(), selected_cleanup^, selected_subscriptions^
            ),
            construction,
        )
    except error:
        return .refused(error^, construction._on_memory)


def stream[
    T: Movable & Deinitable, R: HasMemory
](
    hub: PubSub[T],
    construction: EffectConstruction[PubSubError, R],
    cleanup: Optional[PreparedCleanupConfig[PubSubError]] = None,
    subscriptions: Optional[PubSubSubscriptionStorage[T]] = None,
) -> Stream[PayloadView[T], PubSubError, R]:
    """Open one scope-owned subscription; lag is a typed stream failure."""
    return _stream_impl[T, R](hub, construction, cleanup, subscriptions)


trait HasPubSub(HasMemory):
    comptime Item: Movable & Deinitable

    def pub_sub(ref self) -> ref[self] PubSub[Self.Item]:
        ...


def _selected_subscribe[
    R: HasPubSub
](
    construction: EffectConstruction[PubSubError, R],
    var unused: NoneType,
    mut environment: R,
) -> Effect[Subscription[R.Item], PubSubError, R]:
    return environment.pub_sub().subscribe[R](construction)


def subscribe_effect[
    R: HasPubSub
](
    construction: EffectConstruction[PubSubError, R],
) -> Effect[
    Subscription[R.Item], PubSubError, R
]:
    """Resolve the running R's hub and create a fresh owned subscription."""
    try:
        var selected = construction.try_clone()
        var seed = Effect[NoneType, PubSubError, R]._leaf_with_storage[
            NoneType, _unit[R]
        ](construction, None)
        return seed^.flat_map_with_storage[
            EffectConstruction[PubSubError, R],
            Subscription[R.Item],
            _selected_subscribe[R],
        ](construction, selected^)
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _ThinItemFactory[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, def() -> T
):
    var produce: def() thin -> Self.T

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __call__(self) -> Self.T:
        return self.produce()


@fieldwise_init
struct _SelectedPublish[R: HasPubSub](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[PubSubError, Self.R]
    var factory: def() thin -> Self.R.Item

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R.Item]()


def _selected_publish[
    R: HasPubSub
](
    request: _SelectedPublish[R],
    var unused: NoneType,
    mut environment: R,
) -> Effect[PublishReport, PubSubError, R]:
    return environment.pub_sub().publish_with[R, _ThinItemFactory[R.Item]](
        request.construction, _ThinItemFactory[R.Item](request.factory)
    )


def publish_effect[
    R: HasPubSub
](
    factory: def() thin -> R.Item,
    construction: EffectConstruction[PubSubError, R],
) -> Effect[PublishReport, PubSubError, R]:
    """Select R's hub at execution; ordinary publication admits before factory.
    """
    try:
        var request = _SelectedPublish[R](construction.try_clone(), factory)
        var seed = Effect[NoneType, PubSubError, R]._leaf_with_storage[
            NoneType, _unit[R]
        ](construction, None)
        return seed^.flat_map_with_storage[
            _SelectedPublish[R], PublishReport, _selected_publish[R]
        ](construction, request^)
    except error:
        return .construction_refused(construction, error^)


def _selected_shutdown[
    R: HasPubSub
](
    mode: PubSubShutdown,
    mut environment: R,
    mut context: RunContext,
) -> Exit[
    Bool, PubSubError
]:
    return .success(environment.pub_sub()._hub.shutdown_now(mode))


def shutdown_effect[
    R: HasPubSub
](
    mode: PubSubShutdown,
    construction: EffectConstruction[PubSubError, R],
) -> Effect[Bool, PubSubError, R]:
    return Effect[Bool, PubSubError, R].leaf_context_with_storage[
        PubSubShutdown,
        _selected_shutdown[R],
    ](construction, mode)


__extension PubSub:
    def subscribe_scoped[
        R: HasMemory
    ](
        self,
        scope: SharedScope[PubSubError],
        construction: EffectConstruction[PubSubError, R],
        cleanup: Optional[PreparedCleanupConfig[PubSubError]] = None,
        subscriptions: Optional[PubSubSubscriptionStorage[Self.T]] = None,
    ) -> Effect[ResourceValue[Subscription[Self.T]], PubSubError, R]:
        return _subscribe_scoped_impl[Self.T, R](
            self, scope, construction, cleanup, subscriptions
        )

    def stream[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
        cleanup: Optional[PreparedCleanupConfig[PubSubError]] = None,
        subscriptions: Optional[PubSubSubscriptionStorage[Self.T]] = None,
    ) -> Stream[PayloadView[Self.T], PubSubError, R]:
        return _stream_impl[Self.T, R](
            self, construction, cleanup, subscriptions
        )
