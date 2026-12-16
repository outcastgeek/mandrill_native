"""Cold ordinary invalidation operations using explicitly selected R storage."""
from std.utils import Variant
from .invalidation_error import InvalidationError
from .invalidation_ordered import invalidate as ordered_invalidate
from .invalidation_input import SnapshotInput, OwnedInput
from .invalidation_memory import (
    InvalidationMemory,
    InvalidationMemoryCapacity,
    InvalidationOperations,
)
from .invalidation_subscription import (
    CloseInvalidationSubscription,
    close_subscription,
)
from ..scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ..scope.shared import SharedScope
from ..scope.owner import ResourceValue
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import SharedSlot
from .prepared_invalidation import (
    InvalidationKey,
    InvalidationKeys,
    PreparedInvalidationBatch,
    PreparedInvalidationRegistry,
    PreparedInvalidationCapacity,
    PreparedInvalidationError,
)
from ..memory.storage import PreparedMemory, HasMemory, MemoryError
from ..core.computation import Effect, EffectConstruction
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..concurrent.pub_sub import (
    PreparedSubscription,
    PublishReport,
    PubSubOverflow,
    PubSubShutdown,
    PubSubError,
)
from ..concurrent.queue import BoundedQueueCapacity
from ..concurrent.semaphore import Semaphore, PositiveWeight
from ..concurrent.pub_sub import PubSubOptions, ReplayPolicy
from ..concurrent.pub_sub_capacity import (
    PubSubMemoryCapacity,
    PubSubPublicationCapacity,
    PubSubShutdownCapacity,
)

comptime InvalidationBatch = PreparedInvalidationBatch


def _memory(error: MemoryError) -> InvalidationError:
    return InvalidationError.from_memory(error.copy())


def _identity(var error: InvalidationError) -> InvalidationError:
    return error^


@fieldwise_init
struct _Keys(Movable):
    var registry: PreparedInvalidationRegistry
    var keys: InvalidationKeys


@fieldwise_init
struct InvalidationRegistry(Movable, UnsafeAuditedCapture):
    var _prepared: PreparedInvalidationRegistry
    var _recipes: PreparedMemory
    var _order: Semaphore
    var _operations: InvalidationOperations

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedInvalidationRegistry]()
        require_owned_capture[PreparedMemory]()
        require_owned_capture[Semaphore]()
        require_owned_capture[InvalidationOperations]()

    @staticmethod
    def new(
        buffer: BoundedQueueCapacity,
        overflow: PubSubOverflow,
        controls: PreparedMemory,
    ) raises InvalidationError -> Self:
        return Self.new(
            PubSubOptions(buffer, overflow, ReplayPolicy.none()), controls
        )

    @staticmethod
    def new(
        options: PubSubOptions, controls: PreparedMemory
    ) raises InvalidationError -> Self:
        var registry: PreparedInvalidationRegistry
        try:
            registry = PreparedInvalidationRegistry.prepare_ordinary(
                controls,
                controls,
                controls,
                controls,
                controls,
                controls,
                controls,
                controls,
                PreparedInvalidationCapacity(
                    Int.max, Int.max, Int.max, options.replay
                ),
                options.capacity,
                options.overflow,
            )
        except error:
            raise InvalidationError(error^)
        var order: Semaphore
        try:
            order = Semaphore.full(controls, PositiveWeight(1))
        except error:
            raise InvalidationError.from_admission(error^)
        try:
            return Self(
                registry^,
                controls.try_clone(),
                order^,
                InvalidationOperations.ordinary(controls),
            )
        except error:
            raise InvalidationError.from_memory(error^)

    @staticmethod
    def new_with_memory(
        memory: InvalidationMemory,
    ) raises InvalidationError -> Self:
        var engine, order, operations = memory.create().into_parts()
        try:
            return Self(
                engine^, operations.recipes.try_clone(), order^, operations^
            )
        except error:
            raise InvalidationError.from_memory(error^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._prepared.try_clone(),
            self._recipes.try_clone(),
            self._order.try_clone(),
            self._operations.try_clone(),
        )

    def has_stored_invalidation(self) -> Bool:
        return True

    def invalidate_now(
        self, keys: InvalidationKeys
    ) raises InvalidationError -> Optional[PublishReport]:
        try:
            var report = self._prepared.invalidate(keys.as_span())
            return report^
        except error:
            raise InvalidationError(error^)

    def subscribe_now(
        self,
    ) raises InvalidationError -> PreparedSubscription[InvalidationBatch]:
        if self._operations.subscriptions:
            try:
                return self._operations.subscriptions.value().subscribe()
            except error:
                raise InvalidationError.from_delivery(error^)
        try:
            return self._prepared.subscribe()
        except error:
            raise InvalidationError(error^)

    def revision_now(self, keys: InvalidationKeys) -> Optional[UInt64]:
        return self._prepared.revision_of(keys)

    def shutdown_now(
        self, mode: PubSubShutdown
    ) raises InvalidationError -> Bool:
        if self._operations.shutdown:
            try:
                return self._operations.shutdown.value().shutdown_now(mode)
            except error:
                raise InvalidationError.from_delivery(error^)
        return self._prepared.shutdown_now(mode)

    @staticmethod
    def _shutdown(
        capture: Tuple[Self, PubSubShutdown]
    ) raises InvalidationError -> Bool:
        return capture[0].shutdown_now(capture[1])

    def shutdown[
        R: HasMemory
    ](self, mode: PubSubShutdown) -> Effect[Bool, InvalidationError, R]:
        try:
            var construction = EffectConstruction[
                InvalidationError, R
            ].from_pool(self._recipes, _memory)
            return Effect[Bool, InvalidationError, R].try_sync_with_storage[
                Tuple[Self, PubSubShutdown],
                InvalidationError,
                Self._shutdown,
                _identity,
            ](construction, (self.try_clone(), mode))
        except error:
            return Effect[Bool, InvalidationError, R].refused(error^, _memory)

    @staticmethod
    def _subscribe(
        capture: Self,
    ) raises InvalidationError -> PreparedSubscription[InvalidationBatch]:
        return capture.subscribe_now()

    @staticmethod
    def _revision(capture: _Keys) -> Optional[UInt64]:
        return capture.registry.revision_of(capture.keys)

    def invalidate[
        R: HasMemory
    ](self, var keys: InvalidationKeys) -> Effect[
        Optional[PublishReport], InvalidationError, R
    ]:
        return ordered_invalidate[SnapshotInput, R](
            self._prepared, self._order, self._operations, SnapshotInput(keys^)
        )

    def invalidate_keys[
        R: HasMemory
    ](self, var keys: InvalidationKeys) -> Effect[
        Optional[PublishReport], InvalidationError, R
    ]:
        return self.invalidate[R](keys^)

    def invalidate_keys[
        R: HasMemory, I: IterableOwned & Movable & Deinitable
    ](self, var keys: I) -> Effect[
        Optional[PublishReport], InvalidationError, R
    ]:
        OwnedInput[I].audit_capture()
        return ordered_invalidate[OwnedInput[I], R](
            self._prepared, self._order, self._operations, OwnedInput[I](keys^)
        )

    def subscribe[
        R: HasMemory
    ](self) -> Effect[
        PreparedSubscription[InvalidationBatch], InvalidationError, R
    ]:
        try:
            var construction = EffectConstruction[
                InvalidationError, R
            ].from_pool(self._recipes, _memory)
            return Effect[
                PreparedSubscription[InvalidationBatch], InvalidationError, R
            ].try_sync_with_storage[
                Self, InvalidationError, Self._subscribe, _identity
            ](
                construction, self.try_clone()
            )
        except error:
            return Effect[
                PreparedSubscription[InvalidationBatch], InvalidationError, R
            ].refused(error^, _memory)

    def revision_of[
        R: HasMemory
    ](self, var keys: InvalidationKeys) -> Effect[
        Optional[UInt64], InvalidationError, R
    ]:
        try:
            var construction = EffectConstruction[
                InvalidationError, R
            ].from_pool(self._recipes, _memory)
            return Effect[
                Optional[UInt64], InvalidationError, R
            ].sync_with_storage[_Keys, Self._revision](
                construction, _Keys(self._prepared.try_clone(), keys^)
            )
        except error:
            return Effect[Optional[UInt64], InvalidationError, R].refused(
                error^, _memory
            )

    def subscribe_scoped[
        R: HasMemory
    ](self, scope: SharedScope[InvalidationError]) -> Effect[
        ResourceValue[PreparedSubscription[InvalidationBatch]],
        InvalidationError,
        R,
    ]:
        try:
            var construction = EffectConstruction[
                InvalidationError, R
            ].from_pool(self._recipes, _memory)
            var subscription = self.subscribe[R]()
            var capture = (
                self._recipes.reserve[NoneType]().initialize(None).share()
            )
            var cleanup: Optional[
                type_of(self._operations.cleanup.value())
            ] = None
            if self._operations.cleanup:
                cleanup = self._operations.cleanup.value().try_clone()
            return _acquire_effect_in_scope_shared_with_storage[
                NoneType,
                PreparedSubscription[InvalidationBatch],
                InvalidationError,
                R,
                CloseInvalidationSubscription,
                close_subscription,
            ](construction, subscription^, capture, scope, cleanup^)
        except error:
            return .refused(error^, _memory)
