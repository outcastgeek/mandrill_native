"""Shared current values, atomic snapshots and admitted guarded publication."""
from std.builtin.rebind import rebind
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...memory.layout import MemoryLayout
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
    SharedSlot,
    HasMemory,
    _checked_add,
    _validate_alignment,
)
from ...memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, EffectConstruction
from ...core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from ...runtime.poll import PendingOperation, RunContext
from ...scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ...scope.shared import SharedScope
from ...scope.owner import ResourceValue
from ..queue import BoundedQueueCapacity
from ..pub_sub import (
    PreparedPubSub,
    PreparedPubSubError,
    PreparedPublication,
    PreparedSubscription,
    PreparedPublish,
    PayloadView,
    PublishReport,
    PubSubError,
    PubSubOptions,
    PubSubOverflow,
    PubSubShutdown,
    ReplayPolicy,
    SubscriptionEvent,
)
from ..pub_sub_capacity import PreparedPubSubCapacity, PreparedPubSubDemand


def _memory(error: MemoryError) -> PubSubError:
    return PubSubError(PubSubError.memory_refused, error.copy())


def _identity(var error: PubSubError) -> PubSubError:
    return error^


@fieldwise_init
struct SubscriptionSnapshot[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var value: PayloadView[Self.T]
    var subscription: PreparedSubscription[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def current(ref self) -> ref[self] PayloadView[Self.T]:
        return self.value

    def changes(ref self) -> ref[self] PreparedSubscription[Self.T]:
        return self.subscription

    def into_prepared(deinit self) -> PreparedSubscriptionSnapshot[Self.T]:
        return PreparedSubscriptionSnapshot[Self.T](
            self.value^, self.subscription^
        )


@fieldwise_init
struct PreparedSubscriptionSnapshot[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Atomic current snapshot and unique subscription close authority."""

    var current: PayloadView[Self.T]
    var changes: PreparedSubscription[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()


comptime PreparedSubscriptionEvent[T: Movable & Deinitable] = SubscriptionEvent[
    T
]


struct SubscriptionRefMemoryCapacity(Copyable, Movable):
    """Explicit physical capacities for preparing SubscriptionRefMemory from a MemoryPlan.
    """

    var capacity: BoundedQueueCapacity
    var overflow: PubSubOverflow
    var hubs: Int
    var payloads: Int
    var subscribers: Int
    var links: Int
    var operations: Int
    var listeners: Int
    var recipes: Int
    var cleanup_slots: Int
    var cleanup_failures: Int
    var recipe_layout: MemoryLayout

    def __init__(
        out self,
        capacity: BoundedQueueCapacity,
        overflow: PubSubOverflow,
        hubs: Int,
        payloads: Int,
        subscribers: Int,
        links: Int,
        operations: Int,
        listeners: Int,
        recipes: Int,
        cleanup_slots: Int,
        cleanup_failures: Int,
        recipe_layout: MemoryLayout,
    ):
        self.capacity = capacity
        self.overflow = overflow
        self.hubs = hubs
        self.payloads = payloads
        self.subscribers = subscribers
        self.links = links
        self.operations = operations
        self.listeners = listeners
        self.recipes = recipes
        self.cleanup_slots = cleanup_slots
        self.cleanup_failures = cleanup_failures
        self.recipe_layout = recipe_layout


struct _SubRefHubsRegion:
    pass


struct _SubRefPayloadsRegion:
    pass


struct _SubRefSubscribersRegion:
    pass


struct _SubRefLinksRegion:
    pass


struct _SubRefOpsRegion:
    pass


struct _SubRefListenersRegion:
    pass


struct _SubRefRecipesRegion:
    pass


struct _SubRefCleanupRegion:
    pass


@fieldwise_init
struct SubscriptionRefMemory[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Explicit authorities; each new reference admits a fresh hub and payload.
    """

    var capacity: BoundedQueueCapacity
    var overflow: PubSubOverflow
    var hubs: PreparedMemory
    var payloads: PreparedMemory
    var subscribers: PreparedMemory
    var links: PreparedMemory
    var operations: PreparedMemory
    var listeners: PreparedMemory
    var recipes: PreparedMemory
    var cleanup: PreparedCleanupConfig[PubSubError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()

    @staticmethod
    def _validate_config(
        config: SubscriptionRefMemoryCapacity,
    ) raises MemoryError:
        if (
            config.hubs <= 0
            or config.payloads <= 0
            or config.subscribers < 0
            or config.links < 0
            or config.operations < 0
            or config.listeners < 0
            or config.recipes < 0
            or config.cleanup_slots <= 0
            or config.cleanup_failures < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        if config.recipe_layout.size() < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        _validate_alignment(config.recipe_layout.alignment(), 1)

    @staticmethod
    def prepare(
        plan: MemoryPlan, config: SubscriptionRefMemoryCapacity
    ) raises MemoryError -> Self:
        Self._validate_config(config)
        var hub_layout = PreparedPubSub[Self.T]._hub_layout()
        var payload_layout = PreparedPubSub[Self.T]._payload_layout()
        var subscriber_layout = PreparedPubSub[Self.T]._subscriber_layout()
        var link_layout = PreparedPubSub[Self.T]._link_layout(config.capacity)
        var recipients = _checked_add(config.subscribers, 1)
        var operation_layout = PreparedPubSub[Self.T]._operation_layout(
            config.subscribers, recipients
        )
        var listener_layout = PreparedPubSub[Self.T]._listener_layout()
        var cleanup_frame_layout = PreparedCleanupPool[
            PubSubError
        ].frame_layout()
        var hubs = plan.partition(
            Partition[_SubRefHubsRegion](
                config.hubs,
                hub_layout.size(),
                max(CACHE_LINE_ALIGNMENT, hub_layout.alignment()),
            )
        )._memory.try_clone()
        var payloads = plan.partition(
            Partition[_SubRefPayloadsRegion](
                config.payloads,
                payload_layout.size(),
                max(CACHE_LINE_ALIGNMENT, payload_layout.alignment()),
            )
        )._memory.try_clone()
        var subscribers = plan.partition(
            Partition[_SubRefSubscribersRegion](
                config.subscribers,
                subscriber_layout.size(),
                max(CACHE_LINE_ALIGNMENT, subscriber_layout.alignment()),
            )
        )._memory.try_clone()
        var links = plan.partition(
            Partition[_SubRefLinksRegion](
                config.links,
                link_layout.size(),
                max(CACHE_LINE_ALIGNMENT, link_layout.alignment()),
            )
        )._memory.try_clone()
        var operations = plan.partition(
            Partition[_SubRefOpsRegion](
                config.operations,
                operation_layout.size(),
                max(CACHE_LINE_ALIGNMENT, operation_layout.alignment()),
            )
        )._memory.try_clone()
        var listeners = plan.partition(
            Partition[_SubRefListenersRegion](
                config.listeners,
                listener_layout.size(),
                max(CACHE_LINE_ALIGNMENT, listener_layout.alignment()),
            )
        )._memory.try_clone()
        var recipes = plan.partition(
            Partition[_SubRefRecipesRegion](
                config.recipes,
                config.recipe_layout.size(),
                max(CACHE_LINE_ALIGNMENT, config.recipe_layout.alignment()),
            )
        )._memory.try_clone()
        var cleanup_mem = plan.partition(
            Partition[_SubRefCleanupRegion](
                config.cleanup_slots,
                cleanup_frame_layout.size(),
                max(CACHE_LINE_ALIGNMENT, cleanup_frame_layout.alignment()),
            )
        )._memory.try_clone()
        var cleanup_pool = PreparedCleanupPool[PubSubError].prepare(
            plan, config.cleanup_slots, config.cleanup_failures
        )
        var cleanup = PreparedCleanupConfig[PubSubError].new(
            cleanup_pool^, cleanup_mem^
        )
        return Self(
            config.capacity,
            config.overflow,
            hubs^,
            payloads^,
            subscribers^,
            links^,
            operations^,
            listeners^,
            recipes^,
            cleanup^,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.capacity,
            self.overflow,
            self.hubs.try_clone(),
            self.payloads.try_clone(),
            self.subscribers.try_clone(),
            self.links.try_clone(),
            self.operations.try_clone(),
            self.listeners.try_clone(),
            self.recipes.try_clone(),
            self.cleanup.try_clone(),
        )


@fieldwise_init
struct PreparedSubscriptionSet[
    T: Movable & Deinitable,
    C: Movable & Deinitable,
    factory: def(C) thin raises PubSubError -> T,
](Movable, UnsafeAuditedCapture):
    """A preadmitted publication and its not-yet-invoked replacement factory."""

    var _publication: PreparedPublication[Self.T]
    var _capture: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.C]()

    def run(deinit self) raises PubSubError -> PreparedPublish[Self.T]:
        """Invoke the factory once and start the preadmitted publication."""
        var value = Self.factory(self._capture)
        return self._publication^.start(value^)


@fieldwise_init
struct _ReleaseSubSnapshot[T: Movable & Deinitable](PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[PubSubError]
    var snapshot: Optional[SubscriptionSnapshot[Self.T]]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.snapshot:
            _ = self.snapshot.value().subscription.close_now()
            self.snapshot = None
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


def _release_sub_snapshot[
    T: Movable & Deinitable
](
    unused: NoneType,
    var snapshot: SubscriptionSnapshot[T],
    primary: PrimaryOutcome[PubSubError],
) raises FailureReason[PubSubError] -> _ReleaseSubSnapshot[T]:
    return _ReleaseSubSnapshot[T](snapshot^)


@fieldwise_init
struct _SetWithFactoryCapture[
    T: Movable & Deinitable,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var ref_owner: SubscriptionRef[Self.T]
    var capture: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.C]()


def _start_set_with_factory[
    T: Movable & Deinitable,
    C: Movable & Deinitable,
    factory: def(C) thin raises PubSubError -> T,
    R: HasMemory,
](cap: _SetWithFactoryCapture[T, C], mut env: R) -> _Set[
    T, NoneType, _accept_value[T]
]:
    _ = env
    try:
        var publication = cap.ref_owner._hub.admit_publication(
            cap.ref_owner._operations
        )
        var value = factory(cap.capture)
        var running = publication^.start(value^)
        return _Set[T, NoneType, _accept_value[T]](
            running^, Optional[NoneType](value=None), None
        )
    except error:
        return _Set[T, NoneType, _accept_value[T]](None, None, error^)


@fieldwise_init
struct _Request[T: Movable & Deinitable, C: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var gate: BlockingSpinLock
    var value: Optional[Self.T]
    var capture: Optional[Self.C]
    var hub: PreparedPubSub[Self.T]
    var operations: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.C]()


struct _Set[
    T: Movable & Deinitable,
    C: Movable & Deinitable,
    predicate: def(C, T) thin -> Bool,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = PublishReport
    comptime E = PubSubError
    var publication: Optional[PreparedPublish[Self.T]]
    var capture: Optional[Self.C]
    var refusal: Optional[PubSubError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.C]()

    def __init__(
        out self,
        var publication: Optional[PreparedPublish[Self.T]],
        var capture: Optional[Self.C],
        var refusal: Optional[PubSubError],
    ):
        self.publication = publication^
        self.capture = capture^
        self.refusal = refusal^

    @staticmethod
    def _accept(pointer: Pointer[Self, MutUnsafeUntrackedOrigin]) -> Bool:
        # This pointer is borrowed only for the synchronous trusted gate hook.
        comptime if Self.C == NoneType:
            return Self.predicate(
                rebind[Self.C](None),
                pointer[].publication.value()._unsafe_candidate.value().value(),
            )
        return Self.predicate(
            pointer[].capture.value(),
            pointer[].publication.value()._unsafe_candidate.value().value(),
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[PublishReport, PubSubError]]:
        if self.refusal:
            return Outcome[PublishReport, PubSubError].failure(
                self.refusal.take()
            )
        if not self.publication:
            return None
        var pointer = Pointer[Self, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        var ready = self.publication.value()._unsafe_poll_with_guard[
            Pointer[Self, MutUnsafeUntrackedOrigin], Self._accept
        ](pointer, context)
        if ready:
            # The admitted publication has already settled under its gate.
            context._preserve_terminal_success = True
            self.publication = None
            self.capture = None
        return ready^

    def request_interrupt(mut self):
        if self.publication:
            self.publication.value().request_interrupt()

    def cancelled(self) -> PubSubError:
        return PubSubError(PubSubError.interrupted, None)

    def driver_lost(self) -> PubSubError:
        return PubSubError(PubSubError.driver_lost, None)


def _accept_value[T: Movable & Deinitable](unused: NoneType, value: T) -> Bool:
    return True


@fieldwise_init
struct SubscriptionRef[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _hub: PreparedPubSub[Self.T]
    var _operations: PreparedMemory
    var _listeners: PreparedMemory
    var _recipes: PreparedMemory
    var _stored: Bool
    var _cleanup: Optional[PreparedCleanupConfig[PubSubError]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    @staticmethod
    def new(
        var initial: Self.T,
        capacity: Int,
        overflow: PubSubOverflow,
        controls: PreparedMemory,
    ) raises PubSubError -> Self:
        var bounded: BoundedQueueCapacity
        try:
            bounded = BoundedQueueCapacity(capacity)
        except:
            raise PubSubError(PubSubError.invalid_policy, None)
        var operations: PreparedMemory
        var listeners: PreparedMemory
        var recipes: PreparedMemory
        try:
            operations = controls.try_clone()
            listeners = controls.try_clone()
            recipes = controls.try_clone()
        except error:
            raise _memory(error)
        var hub = PreparedPubSub[Self.T](
            controls, controls, controls, controls, bounded, overflow
        )
        hub.initialize_current(initial^)
        return Self(hub^, operations^, listeners^, recipes^, False, None)

    @staticmethod
    def new_with_memory(
        var initial: Self.T, memory: SubscriptionRefMemory[Self.T]
    ) raises PubSubError -> Self:
        var hub = PreparedPubSub[Self.T](
            memory.hubs,
            memory.payloads,
            memory.subscribers,
            memory.links,
            memory.capacity,
            memory.overflow,
        )
        var operations: PreparedMemory
        var listeners: PreparedMemory
        var recipes: PreparedMemory
        var cleanup: PreparedCleanupConfig[PubSubError]
        try:
            operations = memory.operations.try_clone()
            listeners = memory.listeners.try_clone()
            recipes = memory.recipes.try_clone()
            cleanup = memory.cleanup.try_clone()
        except error:
            raise _memory(error)
        hub.initialize_current(initial^)
        return Self(hub^, operations^, listeners^, recipes^, True, cleanup^)

    def try_clone(self) raises MemoryError -> Self:
        var cleanup: Optional[PreparedCleanupConfig[PubSubError]] = None
        if self._cleanup:
            cleanup = self._cleanup.value().try_clone()
        return Self(
            self._hub.try_clone(),
            self._operations.try_clone(),
            self._listeners.try_clone(),
            self._recipes.try_clone(),
            self._stored,
            cleanup^,
        )

    def _selected_construction[
        R: HasMemory
    ](
        self, fallback: EffectConstruction[PubSubError, R]
    ) raises MemoryError -> EffectConstruction[PubSubError, R]:
        if self._stored:
            return EffectConstruction[PubSubError, R].from_pool(
                self._recipes, fallback._on_memory
            )
        return fallback.try_clone()

    def _selected_cleanup(
        self, fallback: PreparedCleanupConfig[PubSubError]
    ) raises MemoryError -> PreparedCleanupConfig[PubSubError]:
        if self._cleanup:
            return self._cleanup.value().try_clone()
        return fallback.try_clone()

    def read_now(self) raises PubSubError -> PayloadView[Self.T]:
        return self._hub.current()

    def subscribe_now(self) raises PubSubError -> SubscriptionSnapshot[Self.T]:
        var (value, subscription) = self._hub.subscribe_current()
        return SubscriptionSnapshot[Self.T](value^, subscription^)

    @staticmethod
    def _read(value: Self) raises PubSubError -> PayloadView[Self.T]:
        return value.read_now()

    @staticmethod
    def _subscribe(
        value: Self,
    ) raises PubSubError -> SubscriptionSnapshot[Self.T]:
        return value.subscribe_now()

    def read[
        R: HasMemory
    ](self, construction: EffectConstruction[PubSubError, R]) -> Effect[
        PayloadView[Self.T], PubSubError, R
    ]:
        try:
            var selected = self._selected_construction(construction)
            return Effect[
                PayloadView[Self.T], PubSubError, R
            ].try_sync_with_storage[Self, PubSubError, Self._read, _identity](
                selected, self.try_clone()
            )
        except error:
            return Effect[PayloadView[Self.T], PubSubError, R].refused(
                error^, _memory
            )

    def subscribe[
        R: HasMemory
    ](self, construction: EffectConstruction[PubSubError, R]) -> Effect[
        SubscriptionSnapshot[Self.T], PubSubError, R
    ]:
        try:
            var selected = self._selected_construction(construction)
            return Effect[
                SubscriptionSnapshot[Self.T], PubSubError, R
            ].try_sync_with_storage[
                Self, PubSubError, Self._subscribe, _identity
            ](
                selected, self.try_clone()
            )
        except error:
            return Effect[SubscriptionSnapshot[Self.T], PubSubError, R].refused(
                error^, _memory
            )

    @staticmethod
    def _start_set[
        C: Movable & Deinitable,
        predicate: def(C, Self.T) thin -> Bool,
        R: HasMemory,
    ](request: SharedSlot[_Request[Self.T, C]], mut env: R) -> _Set[
        Self.T, C, predicate
    ]:
        var cell = request._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=cell[].gate))
        with lock:
            if not cell[].value:
                return _Set[Self.T, C, predicate](
                    None, None, PubSubError(PubSubError.value_consumed, None)
                )
            try:
                var publication = cell[].hub.admit_publication(
                    cell[].operations
                )
                var running = publication^.start(cell[].value.take())
                comptime if C == NoneType:
                    return _Set[Self.T, C, predicate](running^, None, None)
                return _Set[Self.T, C, predicate](
                    running^, Optional[C](value=cell[].capture.take()), None
                )
            except error:
                return _Set[Self.T, C, predicate](None, None, error^)

    def set_with_guard[
        C: Movable & Deinitable,
        predicate: def(C, Self.T) thin -> Bool,
        R: HasMemory,
    ](
        self,
        var next: Self.T,
        var capture: C,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[PublishReport, PubSubError, R]:
        """Trusted metadata only: no application callbacks, awaiting or reentry.
        """
        require_owned_capture[C]()
        try:
            var selected = self._selected_construction(construction)
            var request = (
                selected.memory()
                .reserve[_Request[Self.T, C]]()
                .initialize(
                    _Request[Self.T, C](
                        BlockingSpinLock(),
                        Optional[Self.T](value=next^),
                        Optional[C](value=capture^),
                        self._hub.try_clone(),
                        self._operations.try_clone(),
                    )
                )
                .share()
            )
            var recipes = selected.memory().try_clone()
            return Effect[PublishReport, PubSubError, R].pending[
                SharedSlot[_Request[Self.T, C]],
                _Set[Self.T, C, predicate],
                Self._start_set[C, predicate, R],
                _memory,
            ](request^, recipes)
        except error:
            return Effect[PublishReport, PubSubError, R].refused(
                error^, _memory
            )

    def set[
        R: HasMemory
    ](
        self,
        var value: Self.T,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[PublishReport, PubSubError, R]:
        return self.set_with_guard[NoneType, _accept_value[Self.T], R](
            value^, None, construction
        )

    def stream[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
        cleanup: PreparedCleanupConfig[PubSubError],
    ) -> Stream[PayloadView[Self.T], PubSubError, R]:
        from .stream import stream

        return stream[Self.T, R](self, construction, cleanup)

    def shutdown_now(self, mode: PubSubShutdown) -> Bool:
        return self._hub.shutdown_now(mode)

    @staticmethod
    def _shutdown(capture: Tuple[Self, PubSubShutdown]):
        _ = capture[0].shutdown_now(capture[1])

    def shutdown[
        R: HasMemory
    ](
        self,
        mode: PubSubShutdown,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[NoneType, PubSubError, R]:
        try:
            var selected = self._selected_construction(construction)
            return Effect[NoneType, PubSubError, R].sync_with_storage[
                Tuple[Self, PubSubShutdown], Self._shutdown
            ](selected, (self.try_clone(), mode))
        except error:
            return Effect[NoneType, PubSubError, R].refused(error^, _memory)

    @staticmethod
    def demand(
        capacity: BoundedQueueCapacity,
        overflow: PubSubOverflow,
        physical: PreparedPubSubCapacity,
    ) raises PreparedPubSubError -> PreparedPubSubDemand:
        """Report the physical hub demand for a prepared subscription reference.
        """
        return PreparedPubSub[Self.T].demand(
            PubSubOptions(capacity, overflow, ReplayPolicy.none()),
            physical,
            True,
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: BoundedQueueCapacity,
        overflow: PubSubOverflow,
        physical: PreparedPubSubCapacity,
        var initial: Self.T,
        operations: PreparedMemory,
        listeners: PreparedMemory,
        recipes: PreparedMemory,
    ) raises PreparedPubSubError -> Self:
        """Prepare the entire current-value hub from a MemoryPlan before installing initial.
        """
        var hub = PreparedPubSub[Self.T].prepare(
            plan,
            PubSubOptions(capacity, overflow, ReplayPolicy.none()),
            physical,
            True,
        )
        var ops: PreparedMemory
        var lst: PreparedMemory
        var rec: PreparedMemory
        try:
            ops = operations.try_clone()
            lst = listeners.try_clone()
            rec = recipes.try_clone()
        except error:
            raise PreparedPubSubError.memory(error^)
        try:
            hub.initialize_current(initial^)
        except error:
            if error.memory:
                raise PreparedPubSubError.memory(error.memory.value().copy())
            raise PreparedPubSubError.policy(error.copy())
        return Self(hub^, ops^, lst^, rec^, False, None)

    def admit_set(self) raises PubSubError -> PreparedPublication[Self.T]:
        """Reserve physical publication and fanout before running a delayed set factory.
        """
        return self._hub.admit_publication(self._operations)

    def prepare_set_with[
        C: Movable & Deinitable,
        factory: def(C) thin raises PubSubError -> Self.T,
    ](self, var capture: C) raises PubSubError -> PreparedSubscriptionSet[
        Self.T, C, factory
    ]:
        """Reserve publication before invoking the factory; refusal preserves caller state.
        """
        require_owned_capture[C]()
        var publication = self.admit_set()
        return PreparedSubscriptionSet[Self.T, C, factory](
            publication^, capture^
        )

    def set_with[
        C: Movable & Deinitable,
        factory: def(C) thin raises PubSubError -> Self.T,
        R: HasMemory,
    ](
        self, var capture: C, construction: EffectConstruction[PubSubError, R]
    ) -> Effect[PublishReport, PubSubError, R]:
        """Cold reusable set producing a fresh replacement value per run after admission.
        """
        require_owned_capture[C]()
        try:
            var selected = self._selected_construction(construction)
            var cap = _SetWithFactoryCapture[Self.T, C](
                self.try_clone(), capture^
            )
            var recipes = selected.memory().try_clone()
            return Effect[PublishReport, PubSubError, R].pending[
                _SetWithFactoryCapture[Self.T, C],
                _Set[Self.T, NoneType, _accept_value[Self.T]],
                _start_set_with_factory[Self.T, C, factory, R],
                _memory,
            ](cap^, recipes)
        except error:
            return Effect[PublishReport, PubSubError, R].refused(
                error^, _memory
            )

    def subscribe_scoped[
        R: HasMemory
    ](
        self,
        scope: SharedScope[PubSubError],
        construction: EffectConstruction[PubSubError, R],
        cleanup: Optional[PreparedCleanupConfig[PubSubError]] = None,
    ) -> Effect[ResourceValue[SubscriptionSnapshot[Self.T]], PubSubError, R]:
        """Atomically snapshot current value and register change unsubscribe on scope close.
        """
        try:
            var selected = self._selected_construction(construction)
            var acquire = self.subscribe[R](selected)
            var chosen_cleanup: Optional[
                PreparedCleanupConfig[PubSubError]
            ] = None
            if cleanup:
                chosen_cleanup = cleanup.value().try_clone()
            elif self._cleanup:
                chosen_cleanup = self._cleanup.value().try_clone()
            var release = (
                selected.memory().reserve[NoneType]().initialize(None).share()
            )
            return _acquire_effect_in_scope_shared_with_storage[
                NoneType,
                SubscriptionSnapshot[Self.T],
                PubSubError,
                R,
                _ReleaseSubSnapshot[Self.T],
                _release_sub_snapshot[Self.T],
            ](selected, acquire^, release, scope, chosen_cleanup^)
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _MakeSubRefCapture[T: Movable & Deinitable, C: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var memory: SubscriptionRefMemory[Self.T]
    var capture: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.C]()


def _make_ordinary_sub_ref[
    T: Movable & Deinitable,
    C: Movable & Deinitable,
    factory: def(C) thin raises PubSubError -> T,
](cap: _MakeSubRefCapture[T, C]) raises PubSubError -> OrdinarySubscriptionRef[
    T
]:
    var initial = factory(cap.capture)
    return OrdinarySubscriptionRef[T](
        SubscriptionRef[T].new_with_memory(initial^, cap.memory)
    )


@fieldwise_init
struct OrdinarySubscriptionRef[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Ordinary Effect authoring handle over SubscriptionRef."""

    var _inner: SubscriptionRef[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    @staticmethod
    def new(
        var initial: Self.T,
        capacity: Int,
        overflow: PubSubOverflow,
        controls: PreparedMemory,
    ) raises PubSubError -> Self:
        return Self(
            SubscriptionRef[Self.T].new(initial^, capacity, overflow, controls)
        )

    @staticmethod
    def new_with_memory(
        var initial: Self.T, memory: SubscriptionRefMemory[Self.T]
    ) raises PubSubError -> Self:
        return Self(SubscriptionRef[Self.T].new_with_memory(initial^, memory))

    @staticmethod
    def make_with[
        C: Movable & Deinitable,
        factory: def(C) thin raises PubSubError -> Self.T,
        R: HasMemory,
    ](
        memory: SubscriptionRefMemory[Self.T],
        var capture: C,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[Self, PubSubError, R]:
        """Lazily construct a fresh OrdinarySubscriptionRef per run from explicit memory.
        """
        require_owned_capture[C]()
        try:
            var cap = _MakeSubRefCapture[Self.T, C](
                memory.try_clone(), capture^
            )
            return Effect[Self, PubSubError, R].try_sync_with_storage[
                _MakeSubRefCapture[Self.T, C],
                PubSubError,
                _make_ordinary_sub_ref[Self.T, C, factory],
                _identity,
            ](construction, cap^)
        except error:
            return .construction_refused(construction, error^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._inner.try_clone())

    def read_now(self) raises PubSubError -> PayloadView[Self.T]:
        return self._inner.read_now()

    def subscribe_now(self) raises PubSubError -> SubscriptionSnapshot[Self.T]:
        return self._inner.subscribe_now()

    def read[
        R: HasMemory
    ](self, construction: EffectConstruction[PubSubError, R]) -> Effect[
        PayloadView[Self.T], PubSubError, R
    ]:
        return self._inner.read[R](construction)

    def set[
        R: HasMemory
    ](
        self,
        var value: Self.T,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[PublishReport, PubSubError, R]:
        return self._inner.set[R](value^, construction)

    def set_with[
        C: Movable & Deinitable,
        factory: def(C) thin raises PubSubError -> Self.T,
        R: HasMemory,
    ](
        self, var capture: C, construction: EffectConstruction[PubSubError, R]
    ) -> Effect[PublishReport, PubSubError, R]:
        return self._inner.set_with[C, factory, R](capture^, construction)

    def subscribe[
        R: HasMemory
    ](self, construction: EffectConstruction[PubSubError, R]) -> Effect[
        SubscriptionSnapshot[Self.T], PubSubError, R
    ]:
        return self._inner.subscribe[R](construction)

    def subscribe_scoped[
        R: HasMemory
    ](
        self,
        scope: SharedScope[PubSubError],
        construction: EffectConstruction[PubSubError, R],
        cleanup: Optional[PreparedCleanupConfig[PubSubError]] = None,
    ) -> Effect[ResourceValue[SubscriptionSnapshot[Self.T]], PubSubError, R]:
        return self._inner.subscribe_scoped[R](scope, construction, cleanup)

    def stream[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
        cleanup: PreparedCleanupConfig[PubSubError],
    ) -> Stream[PayloadView[Self.T], PubSubError, R]:
        return self._inner.stream[R](construction, cleanup)

    def shutdown_now(self, mode: PubSubShutdown) -> Bool:
        return self._inner.shutdown_now(mode)

    def shutdown[
        R: HasMemory
    ](
        self,
        mode: PubSubShutdown,
        construction: EffectConstruction[PubSubError, R],
    ) -> Effect[NoneType, PubSubError, R]:
        return self._inner.shutdown[R](mode, construction)


comptime PreparedSubscriptionRef[T: Movable & Deinitable] = SubscriptionRef[T]

from ...stream.cold import Stream
