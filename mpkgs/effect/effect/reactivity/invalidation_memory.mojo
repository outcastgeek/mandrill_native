"""Caller-funded registry instances and independent publication inventories."""
from std.utils import Variant
from std.sys import size_of
from .invalidation_error import InvalidationError
from .prepared_invalidation import (
    InvalidationKey,
    PreparedInvalidationBatch,
    PreparedInvalidationRegistry,
    PreparedInvalidationCapacity,
    PreparedInvalidationStatePool,
    prepare_invalidation_batches,
)
from ..concurrent.pub_sub import PubSubOptions, PubSubOverflow, PubSubError
from ..concurrent.pub_sub_capacity import (
    PubSubMemoryCapacity,
    PubSubPublicationCapacity,
    PubSubShutdownCapacity,
    native_count,
)
from ..concurrent.pub_sub_memory import (
    PubSubConstruction,
    PubSubSubscriptionMemory,
    PubSubPublicationMemory,
    PubSubShutdownMemory,
    PubSubSubscriptionStorage,
    PubSubPublicationStorage,
    PubSubShutdownStorage,
)
from ..concurrent.queue import BoundedQueueCapacity
from ..concurrent.semaphore import Semaphore, SemaphoreMemory, PositiveWeight
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    SlotPool,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ..memory.buffer import PreparedValues
from ..memory.cleanup import PreparedCleanupConfig
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


@fieldwise_init
struct InvalidationMemoryCapacity(ImplicitlyCopyable):
    var instances: UInt
    var keys: UInt
    var keys_per_batch: UInt
    var batches: UInt
    var pending_writes: UInt
    var order_waiters: UInt
    var hub: PubSubMemoryCapacity
    var publications: PubSubPublicationCapacity
    var shutdown: PubSubShutdownCapacity


@fieldwise_init
struct InvalidationOperations(Movable, UnsafeAuditedCapture):
    var recipes: PreparedMemory
    var batches: Optional[SlotPool[PreparedValues[InvalidationKey]]]
    var pending: Optional[SlotPool[PreparedValues[InvalidationKey]]]
    var subscriptions: Optional[
        PubSubSubscriptionStorage[PreparedInvalidationBatch]
    ]
    var publications: Optional[
        PubSubPublicationStorage[PreparedInvalidationBatch]
    ]
    var shutdown: Optional[PubSubShutdownStorage[PreparedInvalidationBatch]]
    var cleanup: Optional[PreparedCleanupConfig[InvalidationError]]

    @staticmethod
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[InvalidationKey]()

    @staticmethod
    def ordinary(recipes: PreparedMemory) raises MemoryError -> Self:
        return Self(recipes.try_clone(), None, None, None, None, None, None)

    def try_clone(self) raises MemoryError -> Self:
        var batches: Optional[SlotPool[PreparedValues[InvalidationKey]]] = None
        var pending: Optional[SlotPool[PreparedValues[InvalidationKey]]] = None
        var subscriptions: Optional[
            PubSubSubscriptionStorage[PreparedInvalidationBatch]
        ] = None
        var publications: Optional[
            PubSubPublicationStorage[PreparedInvalidationBatch]
        ] = None
        var shutdown: Optional[
            PubSubShutdownStorage[PreparedInvalidationBatch]
        ] = None
        var cleanup: Optional[PreparedCleanupConfig[InvalidationError]] = None
        if self.batches:
            batches = self.batches.value().try_clone()
        if self.pending:
            pending = self.pending.value().try_clone()
        if self.subscriptions:
            subscriptions = self.subscriptions.value().try_clone()
        if self.publications:
            publications = self.publications.value().try_clone()
        if self.shutdown:
            shutdown = self.shutdown.value().try_clone()
        if self.cleanup:
            cleanup = self.cleanup.value().try_clone()
        return Self(
            self.recipes.try_clone(),
            batches^,
            pending^,
            subscriptions^,
            publications^,
            shutdown^,
            cleanup^,
        )


@fieldwise_init
struct RegistryParts(Movable):
    var engine: PreparedInvalidationRegistry
    var order: Semaphore
    var operations: InvalidationOperations

    def into_parts(
        deinit self,
    ) -> Tuple[PreparedInvalidationRegistry, Semaphore, InvalidationOperations]:
        return self.engine^, self.order^, self.operations^


@fieldwise_init
struct _Legacy(Movable):
    var control: PreparedMemory
    var records: PreparedMemory
    var batches: PreparedMemory
    var hub: PreparedMemory
    var payloads: PreparedMemory
    var subscribers: PreparedMemory
    var links: PreparedMemory
    var operations: PreparedMemory
    var recipes: PreparedMemory
    var capacity: PreparedInvalidationCapacity
    var buffer: BoundedQueueCapacity
    var overflow: PubSubOverflow

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.control.try_clone(),
            self.records.try_clone(),
            self.batches.try_clone(),
            self.hub.try_clone(),
            self.payloads.try_clone(),
            self.subscribers.try_clone(),
            self.links.try_clone(),
            self.operations.try_clone(),
            self.recipes.try_clone(),
            self.capacity,
            self.buffer,
            self.overflow,
        )

    def create(self) raises InvalidationError -> RegistryParts:
        var engine: PreparedInvalidationRegistry
        try:
            engine = PreparedInvalidationRegistry.prepare(
                self.control,
                self.records,
                self.batches,
                self.hub,
                self.payloads,
                self.subscribers,
                self.links,
                self.operations,
                self.capacity,
                self.buffer,
                self.overflow,
            )
        except error:
            raise InvalidationError(error^)
        var order: Semaphore
        try:
            order = Semaphore.full(self.recipes, PositiveWeight(1))
        except error:
            raise InvalidationError.from_admission(error^)
        try:
            return RegistryParts(
                engine^, order^, InvalidationOperations.ordinary(self.recipes)
            )
        except error:
            raise InvalidationError.from_memory(error^)


@fieldwise_init
struct _Prepared(Movable):
    var hubs: PubSubConstruction[PreparedInvalidationBatch]
    var states: PreparedInvalidationStatePool
    var subscriptions: PubSubSubscriptionMemory[PreparedInvalidationBatch]
    var publications: PubSubPublicationMemory[PreparedInvalidationBatch]
    var shutdown: PubSubShutdownMemory[PreparedInvalidationBatch]
    var batches: SlotPool[PreparedValues[InvalidationKey]]
    var pending: SlotPool[PreparedValues[InvalidationKey]]
    var order: SemaphoreMemory
    var updates: PreparedMemory
    var recipes: PreparedMemory
    var cleanup: PreparedCleanupConfig[InvalidationError]

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.hubs.try_clone(),
            self.states.try_clone(),
            self.subscriptions.try_clone(),
            self.publications.try_clone(),
            self.shutdown.try_clone(),
            self.batches.try_clone(),
            self.pending.try_clone(),
            self.order.try_clone(),
            self.updates.try_clone(),
            self.recipes.try_clone(),
            self.cleanup.try_clone(),
        )

    def create(self) raises InvalidationError -> RegistryParts:
        # Retain each original domain cause before assembling registry owners.
        var state: type_of(self.states.checkout())
        try:
            state = self.states.checkout()
        except error:
            raise InvalidationError.from_memory(error^)
        var hub: type_of(self.hubs.create())
        try:
            hub = self.hubs.create()
        except error:
            raise InvalidationError.from_delivery(error^)
        var order: Semaphore
        try:
            order = Semaphore.new_with_memory(1, self.order)
        except error:
            raise InvalidationError.from_admission(error^)
        try:
            var operations = InvalidationOperations(
                self.recipes.try_clone(),
                self.batches.try_clone(),
                self.pending.try_clone(),
                self.subscriptions.bind(hub),
                self.publications.bind(hub),
                self.shutdown.bind(hub),
                self.cleanup.try_clone(),
            )
            var engine = PreparedInvalidationRegistry.from_parts(
                hub^, state^, self.batches.try_clone(), self.updates
            )
            return RegistryParts(engine^, order^, operations^)
        except error:
            raise InvalidationError.from_memory(error^)


struct _OrderStates:
    pass


struct _OrderQueues:
    pass


struct _Updates:
    pass


struct InvalidationMemory(Movable, UnsafeAuditedCapture):
    var _owner: Variant[_Legacy, _Prepared]

    @staticmethod
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[InvalidationKey]()

    def __init__(
        out self,
        var control: PreparedMemory,
        var records: PreparedMemory,
        var batches: PreparedMemory,
        var hub: PreparedMemory,
        var payloads: PreparedMemory,
        var subscribers: PreparedMemory,
        var links: PreparedMemory,
        var operations: PreparedMemory,
        var recipes: PreparedMemory,
        capacity: PreparedInvalidationCapacity,
        buffer: BoundedQueueCapacity,
        overflow: PubSubOverflow,
    ):
        self._owner = Variant[_Legacy, _Prepared](
            _Legacy(
                control^,
                records^,
                batches^,
                hub^,
                payloads^,
                subscribers^,
                links^,
                operations^,
                recipes^,
                capacity,
                buffer,
                overflow,
            )
        )

    def __init__(out self, *, var prepared: _Prepared):
        self._owner = Variant[_Legacy, _Prepared](prepared^)

    def __init__(out self, *, var unsafe_owner: Variant[_Legacy, _Prepared]):
        self._owner = unsafe_owner^

    def try_clone(self) raises MemoryError -> Self:
        if self._owner.isa[_Legacy]():
            return Self(
                unsafe_owner=Variant[_Legacy, _Prepared](
                    self._owner[_Legacy].try_clone()
                )
            )
        return Self(prepared=self._owner[_Prepared].try_clone())

    def create(self) raises InvalidationError -> RegistryParts:
        if self._owner.isa[_Legacy]():
            return self._owner[_Legacy].create()
        return self._owner[_Prepared].create()

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        options: PubSubOptions,
        limits: InvalidationMemoryCapacity,
        recipes: PreparedMemory,
        cleanup: PreparedCleanupConfig[InvalidationError],
    ) raises InvalidationError -> Self:
        var instances: Int
        var keys: Int
        var width: Int
        var batches: Int
        var pending: Int
        var waiters: Int
        var subscribers: Int
        try:
            instances = native_count(limits.instances)
            keys = native_count(limits.keys)
            width = native_count(limits.keys_per_batch)
            batches = native_count(limits.batches)
            pending = native_count(limits.pending_writes)
            waiters = native_count(limits.order_waiters)
            subscribers = _checked_mul(
                instances, native_count(limits.hub.subscriptions)
            )
        except error:
            raise InvalidationError.from_memory(error^)
        var hubs: PubSubConstruction[PreparedInvalidationBatch]
        try:
            hubs = PubSubConstruction[PreparedInvalidationBatch].prepare(
                plan, options, limits.hub, instances, recipes
            )
        except error:
            raise InvalidationError.from_delivery(error^)
        var states: PreparedInvalidationStatePool
        var subscriptions: PubSubSubscriptionMemory[PreparedInvalidationBatch]
        var publications: PubSubPublicationMemory[PreparedInvalidationBatch]
        var shutdown: PubSubShutdownMemory[PreparedInvalidationBatch]
        var batch_pool: SlotPool[PreparedValues[InvalidationKey]]
        var pending_pool: SlotPool[PreparedValues[InvalidationKey]]
        var updates: PreparedMemory
        var order_rows: type_of(plan.partition(Partition[_OrderStates](0, 0)))
        var order_queues: PreparedMemory
        try:
            states = PreparedInvalidationStatePool.prepare(
                plan,
                instances,
                PreparedInvalidationCapacity(keys, width, Int.max),
            )
            subscriptions = PubSubSubscriptionMemory[
                PreparedInvalidationBatch
            ].prepare(plan, options.capacity, subscribers)
            publications = PubSubPublicationMemory[
                PreparedInvalidationBatch
            ].prepare(plan, limits.publications)
            shutdown = PubSubShutdownMemory[PreparedInvalidationBatch].prepare(
                plan, limits.shutdown
            )
            batch_pool = prepare_invalidation_batches(plan, batches, width)
            pending_pool = prepare_invalidation_batches(plan, pending, width)
            var update_layout = PreparedInvalidationRegistry.update_layout()
            updates = (
                plan.partition(
                    Partition[_Updates](
                        _checked_mul(pending, width),
                        update_layout.size(),
                        max(CACHE_LINE_ALIGNMENT, update_layout.alignment()),
                    )
                )
                ^._seal_backing()
            )
            var queue_bytes = SemaphoreMemory.queue_storage_bytes(waiters)
            var state_layout = SemaphoreMemory.instance_layout()
            order_rows = plan.partition(
                Partition[_OrderStates](
                    instances,
                    state_layout.size(),
                    max(CACHE_LINE_ALIGNMENT, state_layout.alignment()),
                )
            )
            order_queues = (
                plan.partition(Partition[_OrderQueues](instances, queue_bytes))
                ^._seal_backing()
            )
        except error:
            raise InvalidationError.from_memory(error^)
        var order: SemaphoreMemory
        try:
            order = SemaphoreMemory.prepare(
                order_rows^, order_queues, PositiveWeight(1), waiters, recipes
            )
        except error:
            raise InvalidationError.from_admission(error^)
        try:
            return Self(
                prepared=_Prepared(
                    hubs^,
                    states^,
                    subscriptions^,
                    publications^,
                    shutdown^,
                    batch_pool^,
                    pending_pool^,
                    order^,
                    updates^,
                    recipes.try_clone(),
                    cleanup.try_clone(),
                )
            )
        except error:
            raise InvalidationError.from_memory(error^)
