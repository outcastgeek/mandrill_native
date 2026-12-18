"""Physically bounded broadcast with immutable shared payloads.

This implementation supplies bounded subscriber buffers, an optional atomic current value,
checked payload fanout, cooperative takes/publication, and first-policy shutdown.
All hub, subscriber, payload, delivery and operation records use selected
PreparedMemory. Backpressure, DropNewest and DropOldest preserve admission and
report missed publications before the next retained value. Native wakes, publication
factories and cleanup-defect aggregation remain separate contracts.
"""
from std.memory import ImmPointer
from std.sys import size_of, align_of
from std.atomic import Atomic
from std.utils import Variant
from std.utils.lock import BlockingSpinLock
from ..memory.buffer import PreparedValues
from ..memory.layout import MemoryLayout
from ..memory.payload import (
    PreparedPayloadPool,
    PreparedPayloadReservation,
    PreparedPayloadLink,
    PreparedPayloadView,
)
from .pub_sub_capacity import (
    PubSubMemoryCapacity,
    PubSubPublicationCapacity,
    PubSubShutdownCapacity,
    PreparedPubSubCapacity,
    PreparedPubSubDemand,
    native_count,
)
from .notification import Notification, NotificationRegistration
from .pub_sub_value import PubSubValue
from .pub_sub_buffer import _SubscriberBuffer
from .pub_sub_bound.shutdown_rows import _ShutdownRow
from ..runtime.wake import _RunWake
from ..runtime.native_wait import _NativeAwait
from ..runtime.cancellation import (
    _State as _QueueContextState,
    _State as _CancellationState,
    _Forward,
    _Observer,
)
from .queue._core import _Notice as _QueueNotice
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    Region,
    MemoryError,
    SharedSlot,
    SlotLease,
    Reservation,
    ErasedLease,
    _checked_add,
    _checked_mul,
    _aligned,
    MemoryPlan,
    Partition,
    ReturnWaker,
    SlotPool,
    PoolLease,
)
from .queue import (
    PreparedQueue,
    PreparedQueueOffer,
    PreparedQueueItem,
    BoundedQueueCapacity,
    QueueShutdown,
    _State as _QueueState,
    _Waiting as _QueueWaiting,
    _Cell as _QueueCell,
)
from ..core.outcome import Outcome
from ..runtime.poll import PendingOperation, RunContext, _InheritedCancellation
from ..core.capture import require_owned_capture, UnsafeAuditedCapture


struct PubSubError(Copyable, Movable, UnsafeAuditedCapture, Writable):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: hub/subscriber and delivery owners retain each private
        # link until unlink/retirement; application T still requires evidence.
        require_owned_capture[MemoryError]()

    var code: Int
    var memory: Optional[MemoryError]
    var missed: Int
    comptime shutdown = 1
    comptime memory_refused = 2
    comptime subscription_id_exhausted = 3
    comptime interrupted = 4
    comptime driver_lost = 5
    comptime inconsistent_delivery = 6
    comptime invalid_policy = 7
    comptime value_consumed = 8
    comptime lagged = 9
    comptime invalid_replay = 10
    comptime lag_count_overflow = 11
    comptime contended = 12

    def __init__(
        out self,
        code: Int,
        var memory: Optional[MemoryError] = None,
        missed: Int = 0,
    ):
        self.code = code
        self.memory = memory^
        self.missed = missed

    @staticmethod
    def lagged_error(missed: Int) -> Self:
        return Self(Self.lagged, None, missed)

    def write_to[W: Writer](self, mut writer: W):
        writer.write("PubSubError(", self.code, ")")


def _error(code: Int) -> PubSubError:
    return PubSubError(code, None)


@fieldwise_init
struct PublishReport(ImplicitlyCopyable):
    var delivered: Int
    var dropped: Int


@fieldwise_init
struct PubSubOverflow(ImplicitlyCopyable):
    var code: Int
    comptime backpressure = Self(0)
    comptime drop_newest = Self(1)
    comptime drop_oldest = Self(2)


@fieldwise_init
struct _NoReplay(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _LastReplay(ImplicitlyCopyable):
    var count: Int


struct ReplayPolicy(ImplicitlyCopyable):
    var _arm: Variant[_NoReplay, _LastReplay]

    def __init__(out self, *, var unsafe_arm: Variant[_NoReplay, _LastReplay]):
        self._arm = unsafe_arm^

    @staticmethod
    def none() -> Self:
        return Self(unsafe_arm=Variant[_NoReplay, _LastReplay](_NoReplay()))

    @staticmethod
    def last(count: Int) raises PubSubError -> Self:
        if count <= 0:
            raise _error(PubSubError.invalid_replay)
        return Self(
            unsafe_arm=Variant[_NoReplay, _LastReplay](_LastReplay(count))
        )

    def count(self) -> Int:
        if self._arm.isa[_LastReplay]():
            return self._arm[_LastReplay].count
        return 0


@fieldwise_init
struct PubSubOptions(ImplicitlyCopyable):
    var capacity: BoundedQueueCapacity
    var overflow: PubSubOverflow
    var replay: ReplayPolicy

    def validate(self) raises PubSubError -> Self:
        if self.overflow.code < 0 or self.overflow.code > 2:
            raise _error(PubSubError.invalid_policy)
        if self.replay.count() > self.capacity.value():
            raise _error(PubSubError.invalid_replay)
        return self


@fieldwise_init
struct _PreparedPolicy(Movable):
    var error: PubSubError


struct PreparedPubSubError(Movable):
    comptime Memory = 1
    comptime Policy = 2
    var _arm: Variant[MemoryError, _PreparedPolicy]

    def __init__(out self, var arm: Variant[MemoryError, _PreparedPolicy]):
        self._arm = arm^

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(error^)

    @staticmethod
    def policy(error: PubSubError) -> Self:
        return Self(_PreparedPolicy(error.copy()))

    def kind(self) -> Int:
        return Self.Memory if self._arm.isa[MemoryError]() else Self.Policy

    def memory_error(ref self) -> ref[self] MemoryError:
        ref error = self._arm[MemoryError]
        return Pointer[MemoryError, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=error))
        )[]

    def policy_error(self) -> PubSubError:
        return self._arm[_PreparedPolicy].error.copy()


@fieldwise_init
struct PubSubShutdown(ImplicitlyCopyable):
    var discard_buffer: Bool
    comptime drain = Self(False)
    comptime discard = Self(True)


struct PayloadView[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Immutable view retaining its actual unique payload cell across owners."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: hub/subscriber and delivery owners retain each private
        # link until unlink/retirement; application T still requires evidence.
        require_owned_capture[Self.T]()

    var _unsafe_owner: PubSubValue[Self.T]

    def __init__(out self, *, var unsafe_owner: PubSubValue[Self.T]):
        self._unsafe_owner = unsafe_owner^

    def __init__(out self, *, var unsafe_owner: SharedSlot[Self.T]):
        self._unsafe_owner = PubSubValue[Self.T](unsafe_owner^)

    def __init__(out self, *, var unsafe_owner: PreparedPayloadView[Self.T]):
        self._unsafe_owner = PubSubValue[Self.T](unsafe_owner^)

    def value(self) -> ref[self] Self.T:
        return self._unsafe_owner.value()

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._unsafe_owner.try_clone())


struct SubscriptionEvent[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: hub/subscriber and delivery owners retain each private
        # link until unlink/retirement; application T still requires evidence.
        require_owned_capture[Self.T]()

    var _unsafe_item: Optional[PayloadView[Self.T]]
    var _unsafe_missed: Int

    def __init__(out self, var item: Optional[PayloadView[Self.T]]):
        self._unsafe_item = item^
        self._unsafe_missed = 0

    def is_end(self) -> Bool:
        return not self._unsafe_item and self._unsafe_missed == 0

    @staticmethod
    def lagged(missed: Int) -> Self:
        var result = Self(None)
        result._unsafe_missed = missed
        return result^

    def missed(self) -> Int:
        return self._unsafe_missed

    def is_lagged(self) -> Bool:
        return self._unsafe_missed != 0

    def take_item(deinit self) -> Optional[PayloadView[Self.T]]:
        return self._unsafe_item^


struct _Subscriber[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: hub/subscriber and delivery owners retain each private
        # link until unlink/retirement; application T still requires evidence.
        require_owned_capture[Self.T]()

    var id: Int
    var closed: Bool
    var missed: Int
    var queue: _SubscriberBuffer[Self.T]
    var receipt: Optional[ReturnWaker]
    var changed: Optional[Notification]
    var event_owner: Optional[SharedSlot[Notification]]

    def __init__(
        out self,
        id: Int,
        var queue: _SubscriberBuffer[Self.T],
        var receipt: Optional[ReturnWaker] = None,
        var changed: Optional[Notification] = None,
        var event_owner: Optional[SharedSlot[Notification]] = None,
    ):
        self.id = id
        self.closed = False
        self.missed = 0
        self.queue = queue^
        self.receipt = receipt^
        self.changed = changed^
        self.event_owner = event_owner^

    def __deinit__(deinit self):
        if self.receipt:
            self.receipt.value().notify()


@fieldwise_init
struct _Registry[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: hub/subscriber and delivery owners retain each private
        # link until unlink/retirement; application T still requires evidence.
        require_owned_capture[Self.T]()

    var subscriber: SharedSlot[_Subscriber[Self.T]]
    var next: Optional[ErasedLease]


struct _RegistryOwner[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: hub/subscriber and delivery owners retain each private
        # link until unlink/retirement; application T still requires evidence.
        require_owned_capture[Self.T]()

    var owner: ErasedLease

    def __init__(out self, var owner: ErasedLease):
        self.owner = owner^

    def node(ref self) -> ref[self] _Registry[Self.T]:
        return Pointer[_Registry[Self.T], origin_of(self)](
            unsafe_from_address=Int(self.owner._unsafe_data())
        )[]

    def take_owner(deinit self) -> ErasedLease:
        return self.owner^


def _retire_registry[
    T: Movable & Deinitable
](var entries: Optional[ErasedLease]):
    while entries:
        var owner = _RegistryOwner[T](entries.take())
        if owner.node().next:
            entries = owner.node().next.take()
        _ = owner^


comptime _PreparedShutdownRow[T: Movable & Deinitable] = _ShutdownRow[
    SharedSlot[_Subscriber[T]], PubSubValue[T]
]


struct _Hub[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: hub/subscriber and delivery owners retain each private
        # link until unlink/retirement; application T still requires evidence.
        require_owned_capture[Self.T]()

    var gate: BlockingSpinLock
    var capacity: Int
    var next_id: Int
    var closed: Bool
    var discard: Bool
    var count: Int
    var head: Optional[ErasedLease]
    var tail: Optional[Pointer[_Registry[Self.T], MutUnsafeUntrackedOrigin]]
    var overflow: PubSubOverflow
    var current: Optional[PubSubValue[Self.T]]
    var history: Optional[PreparedValues[Optional[PubSubValue[Self.T]]]]
    var history_start: Int
    var history_count: Int
    var retain_current: Bool
    var operations: Optional[PreparedMemory]
    var subscriber_limit: Optional[Int]
    var subscriber_quota: Optional[SharedSlot[Atomic[Int]]]
    var publisher_limit: Optional[Int]
    var active_publishers: Atomic[Int]
    var space: Optional[Notification]
    var events: Optional[SlotPool[Notification]]
    var shutdown: Optional[PoolLease[_PreparedShutdownRow[Self.T]]]
    var shutdown_active: Bool

    def __init__(
        out self,
        capacity: Int,
        overflow: PubSubOverflow,
        var history: Optional[PreparedValues[Optional[PubSubValue[Self.T]]]],
        retain_current: Bool,
    ):
        self.gate = BlockingSpinLock()
        self.capacity = capacity
        self.next_id = 0
        self.closed = False
        self.discard = False
        self.count = 0
        self.head = None
        self.tail = None
        self.overflow = overflow
        self.current = None
        self.history = history^
        self.history_start = 0
        self.history_count = 0
        self.retain_current = retain_current
        self.operations = None
        self.subscriber_limit = None
        self.subscriber_quota = None
        self.publisher_limit = None
        self.active_publishers = Atomic(0)
        self.space = None
        self.events = None
        self.shutdown = None
        self.shutdown_active = False

    def __deinit__(deinit self):
        _retire_registry[Self.T](self.head^)


struct _HubGuard[T: Movable & Deinitable, origin: ImmOrigin](Movable):
    var acquired: Bool
    var state: Pointer[_Hub[Self.T], MutUnsafeUntrackedOrigin]
    var owner: ImmPointer[SharedSlot[_Hub[Self.T]], Self.origin]
    var token: Int

    def __init__(
        out self,
        state: Pointer[_Hub[Self.T], MutUnsafeUntrackedOrigin],
        owner: ImmPointer[SharedSlot[_Hub[Self.T]], Self.origin],
        *,
        try_only: Bool = False,
    ):
        self.state = state
        self.owner = owner
        self.acquired = True
        var marker = 0
        var key = Int(Pointer(to=marker)) | 1
        self.token = key
        if try_only:
            # Same stock-lock atomic protocol as memory.storage::_Gate.
            var expected = Int64(BlockingSpinLock.unlocked)
            self.acquired = state[].gate.counter.compare_exchange[
                success_ordering=.acquire, failure_ordering=.relaxed
            ](expected, Int64(key))
        else:
            state[].gate.lock(key)

    def __deinit__(deinit self):
        if self.acquired:
            _ = self.state[].gate.unlock(self.token)
        # This tracked borrow retains the actual owner through the raw unlock.
        _ = self.owner[]._unsafe_index

    def release(deinit self):
        """End the gate explicitly before transferring owners to retirement."""
        if self.acquired:
            _ = self.state[].gate.unlock(self.token)
        _ = self.owner[]._unsafe_index


def _first[
    T: Movable & Deinitable
](hub: Pointer[_Hub[T], MutUnsafeUntrackedOrigin]) -> Optional[
    Pointer[_Registry[T], MutUnsafeUntrackedOrigin]
]:
    if hub[].head:
        return hub[].head.value()._unsafe_data().unsafe_bitcast[_Registry[T]]()
    return None


def _next[
    T: Movable & Deinitable
](entry: Pointer[_Registry[T], MutUnsafeUntrackedOrigin]) -> Optional[
    Pointer[_Registry[T], MutUnsafeUntrackedOrigin]
]:
    if entry[].next:
        return (
            entry[].next.value()._unsafe_data().unsafe_bitcast[_Registry[T]]()
        )
    return None


def _remove[
    T: Movable & Deinitable
](hub: Pointer[_Hub[T], MutUnsafeUntrackedOrigin], id: Int) -> Optional[ErasedLease]:
    # The hub gate serializes registry ownership. The removed entry stays owned
    # by the caller until after unlock; following entries remain with the hub.
    var previous: Optional[Pointer[_Registry[T], MutUnsafeUntrackedOrigin]] = None
    var current = _first(hub)
    while current:
        var pointer = current.value()
        if pointer[].subscriber.value().id == id:
            var removed: ErasedLease
            if case .some(prior) = previous:
                removed = prior[].next.take()
            else:
                removed = hub[].head.take()
            var owner = _RegistryOwner[T](removed^)
            var next: Optional[ErasedLease] = None
            if owner.node().next:
                next = owner.node().next.take()
            if case .some(prior) = previous:
                prior[].next = next^
            else:
                hub[].head = next^
            if hub[].tail and Int(hub[].tail.value()) == Int(pointer):
                hub[].tail = previous
            hub[].count -= 1
            return owner^.take_owner()
        previous = pointer
        current = _next(pointer)
    return None


struct _Control(Movable):
    var receipt: Optional[ReturnWaker]
    var keeper: Optional[ReturnWaker]

    def __init__(out self, var receipt: Optional[ReturnWaker] = None):
        self.receipt = receipt^
        self.keeper = None

    def __deinit__(deinit self):
        if self.receipt:
            self.receipt.value().notify()
        if self.keeper:
            self.keeper.value().notify()


def _claim_count[
    origin: MutOrigin
](pointer: Pointer[Atomic[Int], origin], limit: Int) -> Bool:
    ref counter = pointer[]
    var active = counter.load()
    while active < limit:
        if counter.compare_exchange(active, active + 1):
            return True
    return False


def _release_count(counter: Atomic[Int]):
    var pointer = Pointer[Atomic[Int], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=counter))
    )
    ref target = pointer[]
    _ = target.fetch_sub(1)


def _release_publisher[T: Movable & Deinitable](hub: _Hub[T]):
    var pointer = Pointer[Atomic[Int], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=hub.active_publishers))
    )
    ref target = pointer[]
    _ = target.fetch_sub(1)


struct PreparedPubSub[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Bounded Backpressure hub with caller-selected physical inventories."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: hub/subscriber and delivery owners retain each private
        # link until unlink/retirement; application T still requires evidence.
        require_owned_capture[Self.T]()

    var _unsafe_hub: SharedSlot[_Hub[Self.T]]
    var _unsafe_payloads: PreparedMemory
    var _unsafe_payload_pool: Optional[PreparedPayloadPool[Self.T]]
    var _unsafe_rows: Optional[SlotPool[_PublicationRow[Self.T]]]
    var _unsafe_subscribers: PreparedMemory
    var _unsafe_links: PreparedMemory

    @staticmethod
    def demand(
        options: PubSubOptions,
        capacity: PreparedPubSubCapacity,
        retain_current: Bool = False,
    ) raises PreparedPubSubError -> PreparedPubSubDemand:
        try:
            _ = options.validate()
        except error:
            raise PreparedPubSubError.policy(error)
        try:
            return _pub_sub_demand[Self.T](options, capacity, retain_current)
        except error:
            raise PreparedPubSubError.memory(error^)

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        options: PubSubOptions,
        capacity: PreparedPubSubCapacity,
        retain_current: Bool = False,
    ) raises PreparedPubSubError -> Self:
        try:
            _ = options.validate()
        except error:
            raise PreparedPubSubError.policy(error)
        var hub: PreparedMemory
        var payloads: PreparedMemory
        var subscribers: PreparedMemory
        var links: PreparedMemory
        var event_cells: Region[_EventRegion]
        var payload_pool: PreparedPayloadPool[Self.T]
        var publications: SlotPool[_PublicationRow[Self.T]]
        var shutdown_rows: Region[_PreparedShutdownRows]
        var shutdown_subscribers: PreparedMemory
        var shutdown_retired: PreparedMemory
        try:
            var geometry = _pub_sub_geometry[Self.T](
                options, capacity, retain_current
            )
            _ = geometry.storage_bytes()
            hub = plan.partition(
                Partition[_HubRegion](
                    geometry.hub.count,
                    geometry.hub.bytes,
                    geometry.hub.alignment,
                )
            )._seal_backing()
            var payload_region = plan.partition(
                Partition[_PayloadRegion](
                    geometry.payloads.count,
                    geometry.payloads.bytes,
                    geometry.payloads.alignment,
                )
            )
            payload_pool = PreparedPayloadPool[Self.T].prepare(payload_region^)
            payloads = payload_pool._slots._unsafe_memory.try_clone()
            subscribers = plan.partition(
                Partition[_SubscriberRegion](
                    geometry.subscribers.count,
                    geometry.subscribers.bytes,
                    geometry.subscribers.alignment,
                )
            )._seal_backing()
            links = plan.partition(
                Partition[_LinkRegion](
                    geometry.links.count,
                    geometry.links.bytes,
                    geometry.links.alignment,
                )
            )._seal_backing()
            var operation_cells = plan.partition(
                Partition[_OperationRegion](
                    geometry.operations.count,
                    geometry.operations.bytes,
                    geometry.operations.alignment,
                )
            )
            event_cells = plan.partition(
                Partition[_EventRegion](
                    geometry.events.count,
                    geometry.events.bytes,
                    geometry.events.alignment,
                )
            )
            var subscriber_count = native_count(capacity.subscribers)
            var recipients = _checked_add(
                subscriber_count,
                Int(options.replay.count() > 0) + Int(retain_current),
            )

            def create_row(
                index: Int,
            ) raises MemoryError {
                imm plan, subscriber_count, recipients
            } -> _PublicationRow[Self.T]:
                _ = index
                return _PublicationRow[Self.T].prepare(
                    plan, subscriber_count, recipients
                )

            publications = operation_cells^.prepare_pool[
                _PublicationRow[Self.T]
            ](create_row)
            shutdown_rows = plan.partition(
                Partition[_PreparedShutdownRows](
                    geometry.shutdown_rows.count,
                    geometry.shutdown_rows.bytes,
                    geometry.shutdown_rows.alignment,
                )
            )
            shutdown_subscribers = plan.partition(
                Partition[_PreparedShutdownSubscribers](
                    geometry.shutdown_subscribers.count,
                    geometry.shutdown_subscribers.bytes,
                    geometry.shutdown_subscribers.alignment,
                )
            )._seal_backing()
            shutdown_retired = plan.partition(
                Partition[_PreparedShutdownRetired](
                    geometry.shutdown_retired.count,
                    geometry.shutdown_retired.bytes,
                    geometry.shutdown_retired.alignment,
                )
            )._seal_backing()
        except error:
            raise PreparedPubSubError.memory(error^)
        var result: Self
        try:
            result = Self(
                hub,
                payloads,
                subscribers,
                links,
                options.capacity,
                options.overflow,
                options.replay,
                retain_current=retain_current,
            )
        except error:
            if error.memory:
                raise PreparedPubSubError.memory(error.memory.value().copy())
            raise PreparedPubSubError.policy(error)
        try:
            var quota = hub.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
            var space = Notification.prepare(
                hub, native_count(capacity.publishers)
            )
            var takers = native_count(capacity.takers_per_subscriber)

            def create_event(
                index: Int,
            ) raises MemoryError {imm subscribers, takers} -> Notification:
                _ = index
                return Notification.prepare(subscribers, takers)

            var events = event_cells^.prepare_pool[Notification](create_event)
            var subscriber_count = native_count(capacity.subscribers)
            var retired_count = _checked_add(
                _checked_mul(subscriber_count, options.capacity.value()),
                _checked_add(options.replay.count(), Int(retain_current)),
            )

            def create_shutdown(
                index: Int,
            ) raises MemoryError {
                imm shutdown_subscribers,
                imm shutdown_retired,
                subscriber_count,
                retired_count,
            } -> _PreparedShutdownRow[Self.T]:
                _ = index
                return _PreparedShutdownRow[Self.T].from_memory(
                    shutdown_subscribers,
                    shutdown_retired,
                    subscriber_count,
                    retired_count,
                )

            var shutdown_pool = shutdown_rows^.prepare_pool[
                _PreparedShutdownRow[Self.T]
            ](create_shutdown)
            var shutdown = shutdown_pool.try_checkout()
            var state = result._unsafe_hub._unsafe_mut_pointer()
            state[].subscriber_limit = subscriber_count
            state[].subscriber_quota = quota^
            state[].publisher_limit = native_count(capacity.publishers)
            state[].space = space^
            state[].events = events^
            state[].shutdown = shutdown^
            result._unsafe_payload_pool = payload_pool^
            result._unsafe_rows = publications^
        except error:
            raise PreparedPubSubError.memory(error^)
        return result^

    @staticmethod
    def _hub_layout() -> MemoryLayout:
        return MemoryLayout.of[_Hub[Self.T]]()

    @staticmethod
    def _payload_layout() -> MemoryLayout:
        return PreparedPayloadPool[Self.T].layout()

    @staticmethod
    def _subscriber_layout() -> MemoryLayout:
        return MemoryLayout.of[_Subscriber[Self.T]]().maximum(
            MemoryLayout.of[_Registry[Self.T]]()
        )

    @staticmethod
    def _link_layout(
        capacity: BoundedQueueCapacity,
    ) raises MemoryError -> MemoryLayout:
        return MemoryLayout(
            max(
                1,
                _checked_mul(
                    capacity.value(), size_of[Optional[PubSubValue[Self.T]]]()
                ),
            ),
            align_of[Optional[PubSubValue[Self.T]]](),
        )

    @staticmethod
    def _operation_layout(
        subscribers: Int, recipients: Int
    ) raises MemoryError -> MemoryLayout:
        if subscribers < 0 or recipients < subscribers:
            raise MemoryError(MemoryError.InvalidRange)
        var layout = (
            MemoryLayout.of[_PublicationRow[Self.T]]()
            .maximum(MemoryLayout.of[_Control]())
            .maximum(_PublicationRow[Self.T]._work_layout())
        )
        if recipients > 0:
            layout = layout.maximum(
                MemoryLayout(
                    _checked_mul(recipients, size_of[PubSubValue[Self.T]]()),
                    align_of[PubSubValue[Self.T]](),
                )
            ).maximum(
                MemoryLayout(
                    _checked_mul(
                        recipients, size_of[PreparedPayloadLink[Self.T]]()
                    ),
                    align_of[PreparedPayloadLink[Self.T]](),
                )
            )
        if subscribers > 0:
            layout = layout.maximum(
                MemoryLayout(
                    _checked_mul(subscribers, size_of[_Delivery[Self.T]]()),
                    align_of[_Delivery[Self.T]](),
                )
            )
        return layout

    @staticmethod
    def _listener_layout() -> MemoryLayout:
        return MemoryLayout.of[_Control]().maximum(
            _PublicationRow[Self.T]._work_layout()
        )

    def __init__(
        out self,
        hub_memory: PreparedMemory,
        payloads: PreparedMemory,
        subscribers: PreparedMemory,
        links: PreparedMemory,
        capacity: BoundedQueueCapacity,
        overflow: PubSubOverflow = PubSubOverflow.backpressure,
        replay: ReplayPolicy = ReplayPolicy.none(),
        *,
        retain_current: Bool = False,
    ) raises PubSubError:
        if overflow.code < 0 or overflow.code > 2:
            raise _error(PubSubError.invalid_policy)
        if replay.count() > capacity.value():
            raise _error(PubSubError.invalid_replay)
        self._unsafe_payload_pool = None
        self._unsafe_rows = None
        try:
            var history: Optional[
                PreparedValues[Optional[PubSubValue[Self.T]]]
            ] = None
            if replay.count() > 0:
                var values = PreparedValues[Optional[PubSubValue[Self.T]]](
                    hub_memory, replay.count()
                )
                for _ in range(replay.count()):
                    values.append(None)
                history = values^
            self._unsafe_payloads = payloads.try_clone()
            self._unsafe_subscribers = subscribers.try_clone()
            self._unsafe_links = links.try_clone()
            self._unsafe_hub = (
                hub_memory.reserve[_Hub[Self.T]]()
                .initialize(
                    _Hub[Self.T](
                        capacity.value(), overflow, history^, retain_current
                    )
                )
                .share()
            )
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)

    def __init__(
        out self,
        *,
        var unsafe_hub: SharedSlot[_Hub[Self.T]],
        var unsafe_payloads: PreparedMemory,
        var unsafe_subscribers: PreparedMemory,
        var unsafe_links: PreparedMemory,
        var unsafe_payload_pool: Optional[PreparedPayloadPool[Self.T]] = None,
        var unsafe_rows: Optional[SlotPool[_PublicationRow[Self.T]]] = None,
    ):
        self._unsafe_hub = unsafe_hub^
        self._unsafe_payloads = unsafe_payloads^
        self._unsafe_payload_pool = unsafe_payload_pool^
        self._unsafe_rows = unsafe_rows^
        self._unsafe_subscribers = unsafe_subscribers^
        self._unsafe_links = unsafe_links^

    def try_clone(self) raises MemoryError -> Self:
        """Retain the same hub and selected regions with checked ownership."""
        var pool: Optional[PreparedPayloadPool[Self.T]] = None
        var rows: Optional[SlotPool[_PublicationRow[Self.T]]] = None
        if case .some(ref selected) = self._unsafe_payload_pool:
            pool = selected.try_clone()
        if case .some(ref selected) = self._unsafe_rows:
            rows = selected.try_clone()
        return Self(
            unsafe_hub=self._unsafe_hub.try_clone(),
            unsafe_payloads=self._unsafe_payloads.try_clone(),
            unsafe_subscribers=self._unsafe_subscribers.try_clone(),
            unsafe_links=self._unsafe_links.try_clone(),
            unsafe_payload_pool=pool^,
            unsafe_rows=rows^,
        )

    def _reserve_payload(
        self,
    ) raises MemoryError -> PreparedPayloadReservation[Self.T]:
        if case .some(ref pool) = self._unsafe_payload_pool:
            return pool.reserve()
        return PreparedPayloadReservation[Self.T].from_memory(
            self._unsafe_payloads
        )

    def initialize_current(self, var initial: Self.T) raises PubSubError:
        var value: PubSubValue[Self.T]
        try:
            var writer = self._reserve_payload()
            var published = writer^.publish(initial^)
            try:
                value = PubSubValue[Self.T](published^.take())
            except rejected:
                raise MemoryError(MemoryError.UnsupportedRunContract)
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        if (
            hub[].closed
            or hub[].current
            or (self._unsafe_rows and not hub[].retain_current)
        ):
            lock^.release()
            _ = value^
            raise _error(PubSubError.invalid_policy)
        hub[].current = value^
        if not self._unsafe_rows:
            hub[].retain_current = True
        lock^.release()

    def current(self) raises PubSubError -> PayloadView[Self.T]:
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        if hub[].closed or not hub[].current:
            lock^.release()
            raise _error(PubSubError.shutdown)
        var value: PayloadView[Self.T]
        try:
            value = PayloadView[Self.T](
                unsafe_owner=hub[].current.value().try_clone()
            )
        except error:
            lock^.release()
            raise PubSubError(PubSubError.memory_refused, error^)
        lock^.release()
        return value^

    def subscribe_current(
        self,
    ) raises PubSubError -> Tuple[
        PayloadView[Self.T], PreparedSubscription[Self.T]
    ]:
        """Capture current and register future changes under one publication gate.
        """
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        if hub[].closed or not hub[].current:
            lock^.release()
            raise _error(PubSubError.shutdown)
        var value: PayloadView[Self.T]
        try:
            value = PayloadView[Self.T](
                unsafe_owner=hub[].current.value().try_clone()
            )
        except error:
            lock^.release()
            raise PubSubError(PubSubError.memory_refused, error^)
        var subscription: PreparedSubscription[Self.T]
        try:
            subscription = self._unsafe_subscribe_locked(hub, False)
        except error:
            lock^.release()
            _ = value^
            raise error^
        lock^.release()
        return (value^, subscription^)

    def subscribe(self) raises PubSubError -> PreparedSubscription[Self.T]:
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        var subscription: PreparedSubscription[Self.T]
        try:
            subscription = self._unsafe_subscribe_locked(hub)
        except error:
            lock^.release()
            raise error^
        lock^.release()
        return subscription^

    def _unsafe_subscribe_locked(
        self,
        hub: Pointer[_Hub[Self.T], MutUnsafeUntrackedOrigin],
        replay: Bool = True,
    ) raises PubSubError -> PreparedSubscription[Self.T]:
        if hub[].closed:
            raise _error(PubSubError.shutdown)
        if hub[].next_id == Int.max:
            raise _error(PubSubError.subscription_id_exhausted)
        var queue: _SubscriberBuffer[Self.T]
        try:
            queue = _SubscriberBuffer[Self.T](
                self._unsafe_links, hub[].capacity
            )
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)
        try:
            var record = self._unsafe_subscribers.reserve[_Subscriber[Self.T]]()
            var index = self._unsafe_subscribers.reserve[_Registry[Self.T]]()
            var event: Optional[SharedSlot[Notification]] = None
            var changed: Optional[Notification] = None
            if hub[].events:
                var selected_event = hub[].events.value().try_checkout().share()
                changed = selected_event.value().try_clone()
                event = selected_event^
            var receipt: Optional[ReturnWaker] = None
            if hub[].subscriber_quota:
                var quota = hub[].subscriber_quota.value().try_clone()
                if not _claim_count(
                    quota._unsafe_mut_pointer(), hub[].subscriber_limit.value()
                ):
                    raise MemoryError(MemoryError.NoSlot)
                receipt = ReturnWaker.from_shared[Atomic[Int], _release_count](
                    quota^
                )
            var state = (
                record
                ^.initialize(
                    _Subscriber[Self.T](
                        hub[].next_id, queue^, receipt^, changed^, event^
                    )
                ).share()
            )
            var registry_owner = state.try_clone()
            var hub_owner = self._unsafe_hub.try_clone()
            var node = (
                index
                ^.initialize(_Registry[Self.T](registry_owner^, None)).erase()
            )
            if replay and hub[].history_count > 0:
                for offset in range(hub[].history_count):
                    var index = (hub[].history_start + offset) % len(
                        hub[].history.value()
                    )
                    var retained = (
                        hub[]
                        .history.value()
                        ._unsafe_at(index)
                        .value()
                        .try_clone()
                    )
                    var rejected = state._unsafe_mut_pointer()[].queue.try_push(
                        retained^
                    )
                    if rejected:
                        raise MemoryError(MemoryError.UnsupportedRunContract)
            var tail = node._unsafe_data().unsafe_bitcast[_Registry[Self.T]]()
            if case .some(prior) = hub[].tail:
                prior[].next = node^
            else:
                hub[].head = node^
            hub[].tail = tail
            hub[].count += 1
            hub[].next_id += 1
            return PreparedSubscription[Self.T](
                unsafe_hub=hub_owner^, unsafe_state=state^
            )
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)

    def subscriber_count(self) -> Int:
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        var count = hub[].count
        lock^.release()
        return count

    def admit_publication(
        self,
    ) raises PubSubError -> PreparedPublication[Self.T]:
        if not self._unsafe_rows:
            raise PubSubError(
                PubSubError.memory_refused,
                MemoryError(MemoryError.MissingRuntimeStorage),
            )
        var row: SharedSlot[_PublicationRow[Self.T]]
        try:
            row = self._unsafe_rows.value().try_checkout().share()
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)
        return self._admit_row(row^)

    def admit_publication(
        self, operations: PreparedMemory
    ) raises PubSubError -> PreparedPublication[Self.T]:
        if self._unsafe_rows:
            return self.admit_publication()
        return self.admit_publication_in(operations, operations)

    def admit_callback_publication(
        self, operations: PreparedMemory
    ) raises PubSubError -> PreparedPublication[Self.T]:
        """Admit callback custody without waiting for the hub gate."""
        if self._unsafe_rows:
            var row: SharedSlot[_PublicationRow[Self.T]]
            try:
                row = self._unsafe_rows.value().try_checkout().share()
            except error:
                raise PubSubError(PubSubError.memory_refused, error^)
            return self._admit_row(row^, callback=True)
        return self.admit_publication_in(operations, operations, callback=True)

    def admit_publication_in(
        self,
        controls: PreparedMemory,
        scratch: PreparedMemory,
        *,
        callback: Bool = False,
    ) raises PubSubError -> PreparedPublication[Self.T]:
        var state = self._unsafe_hub._unsafe_mut_pointer()
        var gate = _HubGuard(
            state, Pointer(to=self._unsafe_hub).as_imm(), try_only=callback
        )
        if not gate.acquired:
            raise _error(PubSubError.contended)
        var subscribers = state[].subscriber_limit.or_else(state[].count)
        var recipients: Int
        try:
            recipients = _checked_add(
                subscribers,
                Int(Bool(state[].history)) + Int(state[].retain_current),
            )
        except error:
            gate^.release()
            raise PubSubError(PubSubError.memory_refused, error^)
        gate^.release()
        var row: SharedSlot[_PublicationRow[Self.T]]
        try:
            var slot = scratch.reserve[_PublicationRow[Self.T]]()
            var prepared = _PublicationRow[Self.T].from_memory(
                controls, scratch, subscribers, recipients
            )
            row = slot^.initialize(prepared^).share()
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)
        return self._admit_row(row^, callback=callback)

    def _admit_row(
        self,
        var row: SharedSlot[_PublicationRow[Self.T]],
        *,
        callback: Bool = False,
    ) raises PubSubError -> PreparedPublication[Self.T]:
        var state = self._unsafe_hub._unsafe_mut_pointer()
        var gate = _HubGuard(
            state, Pointer(to=self._unsafe_hub).as_imm(), try_only=callback
        )
        if not gate.acquired:
            if (
                not self._unsafe_rows
                or not state[].subscriber_limit
                or not state[].publisher_limit
                or not state[].space
            ):
                raise _error(PubSubError.contended)
        # Native callback rows are private. Their hub policy/backing handles
        # were frozen at preparation; quota/row/payload acquisition is atomic.
        # No closed flag, registry, history item or subscriber buffer is read.
        try:
            var owned_hub = self._unsafe_hub.try_clone()
            var storage = row._unsafe_mut_pointer()
            if (
                len(storage[].retains)
                or len(storage[].preclaims)
                or len(storage[].deliveries)
            ):
                raise MemoryError(MemoryError.Busy)
            var writer = self._reserve_payload()
            var recipients = _checked_add(
                storage[].deliveries.capacity(),
                Int(Bool(state[].history)) + Int(state[].retain_current),
            )
            for _ in range(recipients):
                storage[].preclaims.append(writer.try_link())
            var selected_work = storage[].scratch.try_clone()
            var control_slot = storage[].controls.reserve[_Control]()
            var registration: Optional[NotificationRegistration] = None
            if state[].space:
                registration = state[].space.value().subscribe()
            var receipt: Optional[ReturnWaker] = None
            if case .some(limit) = state[].publisher_limit:
                var quota_owner = self._unsafe_hub.try_clone()
                if not _claim_count(
                    Pointer(to=state[].active_publishers), limit
                ):
                    raise MemoryError(MemoryError.NoSlot)
                receipt = ReturnWaker.from_shared[
                    _Hub[Self.T], _release_publisher[Self.T]
                ](quota_owner^)
            var control = control_slot^.initialize(_Control(receipt^))
            control.value().keeper = ReturnWaker.from_shared[
                _PublicationRow[Self.T], _return_publication_row[Self.T]
            ](row^)
            gate^.release()
            return PreparedPublication[Self.T](
                unsafe_hub=owned_hub^,
                unsafe_payload=writer^,
                unsafe_control=control^,
                unsafe_operations=selected_work^,
                unsafe_row=storage,
                unsafe_registration=registration^,
            )
        except error:
            gate^.release()
            row._unsafe_mut_pointer()[].clear()
            _ = row^
            raise PubSubError(PubSubError.memory_refused, error^)

    def publish_value(
        self, var value: Self.T, operations: PreparedMemory
    ) raises PubSubError -> PreparedPublish[Self.T]:
        var admitted = self.admit_publication(operations)
        return admitted^.start(value^)

    def shutdown_now(self, mode: PubSubShutdown) -> Bool:
        """Compatibility close using retained construction memory for snapshot.
        """
        try:
            return self.shutdown_checked(mode, self._unsafe_subscribers)
        except:
            return False

    def shutdown_checked(
        self, mode: PubSubShutdown, memory: PreparedMemory
    ) raises PubSubError -> Bool:
        """Admit a caller-selected snapshot before closing or moving any value.
        """
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        if hub[].closed:
            return False
        var subscribers = hub[].count
        var retired: Int
        try:
            retired = _checked_add(
                hub[].history_count, Int(Bool(hub[].current))
            )
            if mode.discard_buffer:
                var entry = _first(hub)
                while entry:
                    retired = _checked_add(
                        retired,
                        entry.value()[].subscriber.value().queue.size_now(),
                    )
                    entry = _next(entry.value())
        except error:
            lock^.release()
            raise PubSubError(PubSubError.memory_refused, error^)
        lock^.release()
        var row: _PreparedShutdownRow[Self.T]
        try:
            row = _PreparedShutdownRow[Self.T].from_memory(
                memory, memory, subscribers, retired
            )
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)
        var changed: Bool
        try:
            changed = self.shutdown_in(mode, row.subscribers, row.retired)
        except error:
            row.clear()
            raise error^
        row.clear()
        return changed

    def is_shutdown(self) -> Bool:
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        var closed = hub[].closed
        lock^.release()
        return closed

    def shutdown_native_now(
        self, mode: PubSubShutdown
    ) raises MemoryError -> Bool:
        """Use the prepared root's independent row; closed hubs need no scratch.
        """
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        if hub[].closed:
            return False
        if not hub[].shutdown:
            if hub[].shutdown_active:
                raise MemoryError(MemoryError.Busy)
            raise MemoryError(MemoryError.ConstructionUnbound)
        var row = hub[].shutdown.take()
        hub[].shutdown_active = True
        var changed: Bool
        try:
            changed = self._shutdown_in_guarded(
                mode, row.value().subscribers, row.value().retired, lock^
            )
        except error:
            row.value().clear()
            var restored = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
            hub[].shutdown_active = False
            if not hub[].closed:
                hub[].shutdown = row^
            restored^.release()
            if error.memory:
                raise error.memory.value().copy()
            raise MemoryError(MemoryError.UnsupportedRunContract)
        row.value().clear()
        var settled = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        hub[].shutdown_active = False
        settled^.release()
        return changed

    def shutdown_in(
        self,
        mode: PubSubShutdown,
        mut subscribers: PreparedValues[SharedSlot[_Subscriber[Self.T]]],
        mut retired: PreparedValues[PubSubValue[Self.T]],
    ) raises PubSubError -> Bool:
        """Stage every bounded owner before atomically closing the hub.

        The caller clears the supplied scratch after this method releases the
        hub gate, including the partial prefix retained on a checked refusal.
        """
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        return self._shutdown_in_guarded(mode, subscribers, retired, lock^)

    def _shutdown_in_guarded[
        origin: ImmOrigin
    ](
        self,
        mode: PubSubShutdown,
        mut subscribers: PreparedValues[SharedSlot[_Subscriber[Self.T]]],
        mut retired: PreparedValues[PubSubValue[Self.T]],
        var lock: _HubGuard[Self.T, origin],
    ) raises PubSubError -> Bool:
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        if hub[].closed:
            return False
        try:
            if len(subscribers) or len(retired):
                raise MemoryError(MemoryError.InvalidLayout)
            if hub[].count > subscribers.capacity():
                raise MemoryError(MemoryError.NoSlot)
            var needed = _checked_add(
                hub[].history_count, Int(Bool(hub[].current))
            )
            var entry = _first(hub)
            if mode.discard_buffer:
                while entry:
                    needed = _checked_add(
                        needed,
                        entry.value()[].subscriber.value().queue.size_now(),
                    )
                    entry = _next(entry.value())
            if needed > retired.capacity():
                raise MemoryError(MemoryError.NoSlot)
            entry = _first(hub)
            while entry:
                subscribers.append(entry.value()[].subscriber.try_clone())
                entry = _next(entry.value())
        except error:
            lock^.release()
            raise PubSubError(PubSubError.memory_refused, error^)
        # All capacity and ownership checks precede the first state mutation.
        hub[].closed = True
        hub[].discard = mode.discard_buffer
        for index in range(len(subscribers)):
            var subscriber = subscribers._unsafe_at(index)._unsafe_mut_pointer()
            subscriber[].queue.shutdown_ordinary_now(QueueShutdown.drain)
            if mode.discard_buffer:
                while subscriber[].queue.size_now():
                    var next_item = subscriber[].queue.try_take_now()
                    var item = next_item.take()
                    retired._unsafe_append_reserved(item^.into_inner())
        if hub[].history:
            for offset in range(hub[].history_count):
                var index = (hub[].history_start + offset) % len(
                    hub[].history.value()
                )
                retired._unsafe_append_reserved(
                    hub[].history.value()._unsafe_at(index).take()
                )
        hub[].history_count = 0
        hub[].history_start = 0
        if hub[].current:
            retired._unsafe_append_reserved(hub[].current.take())
        lock^.release()
        if self._unsafe_hub.value().space:
            self._unsafe_hub.value().space.value().notify_all()
        for index in range(len(subscribers)):
            ref subscriber = subscribers._unsafe_at(index).value()
            if subscriber.changed:
                subscriber.changed.value().notify_all()
        return True


struct PreparedSubscription[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: hub/subscriber and delivery owners retain each private
        # link until unlink/retirement; application T still requires evidence.
        require_owned_capture[Self.T]()

    var _unsafe_hub: SharedSlot[_Hub[Self.T]]
    var _unsafe_state: SharedSlot[_Subscriber[Self.T]]

    def __init__(
        out self,
        *,
        var unsafe_hub: SharedSlot[_Hub[Self.T]],
        var unsafe_state: SharedSlot[_Subscriber[Self.T]],
    ):
        self._unsafe_hub = unsafe_hub^
        self._unsafe_state = unsafe_state^

    def close_now(mut self) -> Bool:
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        var state = self._unsafe_state._unsafe_mut_pointer()
        if state[].closed:
            return False
        state[].closed = True
        var removed = _remove(hub, state[].id)
        var retired_buffer = state[].queue.detach_discard()
        lock^.release()
        if self._unsafe_state.value().changed:
            self._unsafe_state.value().changed.value().notify_all()
        if self._unsafe_hub.value().space:
            self._unsafe_hub.value().space.value().notify_all()
        _ = retired_buffer^
        _ = removed^
        return True

    def __deinit__(deinit self):
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].closed = True
        var removed = _remove(hub, state[].id)
        var retired_buffer = state[].queue.detach_discard()
        lock^.release()
        if self._unsafe_state.value().changed:
            self._unsafe_state.value().changed.value().notify_all()
        if self._unsafe_hub.value().space:
            self._unsafe_hub.value().space.value().notify_all()
        _ = retired_buffer^
        _ = removed^

    def take(
        self, listeners: PreparedMemory
    ) raises PubSubError -> PreparedSubscriptionTake[Self.T]:
        return self._take_selected(listeners, True)

    def _take_selected(
        self,
        listeners: PreparedMemory,
        eager_listener: Bool,
    ) raises PubSubError -> PreparedSubscriptionTake[Self.T]:
        try:
            var hub = self._unsafe_hub.try_clone()
            var subscriber = self._unsafe_state.try_clone()
            var record = listeners.reserve[_Control]().initialize(_Control())
            var listener_memory = listeners.try_clone()
            var registration: Optional[NotificationRegistration] = None
            if eager_listener:
                # Prepared native takes admit a listener even for ready values.
                var gate = _HubGuard(
                    hub._unsafe_mut_pointer(), Pointer(to=hub).as_imm()
                )
                var state = subscriber._unsafe_mut_pointer()
                if state[].changed:
                    registration = state[].changed.value().subscribe()
                gate^.release()
            return PreparedSubscriptionTake[Self.T](
                unsafe_hub=hub^,
                unsafe_subscriber=subscriber^,
                unsafe_record=record^,
                unsafe_listener_memory=listener_memory^,
                unsafe_registration=registration^,
            )
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)

    def _take_with_context(
        self,
        listeners: PreparedMemory,
        context: RunContext,
        eager_listener: Bool,
    ) raises MemoryError -> PreparedSubscriptionTake[Self.T]:
        var operation: PreparedSubscriptionTake[Self.T]
        try:
            operation = self._take_selected(listeners, eager_listener)
        except error:
            if case .some(reason) = error.memory:
                raise reason.copy()
            raise MemoryError(MemoryError.UnsupportedRunContract)
        operation._admit_context(context)
        return operation^

    def take_with_context(
        self,
        listeners: PreparedMemory,
        context: RunContext,
    ) raises MemoryError -> PreparedSubscriptionTake[Self.T]:
        return self._take_with_context(listeners, context, True)

    def take_ordinary_with_context(
        self,
        listeners: PreparedMemory,
        context: RunContext,
    ) raises MemoryError -> PreparedSubscriptionTake[Self.T]:
        # Ordinary Rust receivers need no listener for an already ready event.
        return self._take_with_context(listeners, context, False)


struct PreparedSubscriptionTake[T: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    @staticmethod
    def _native_memory(error: MemoryError) -> PubSubError:
        return PubSubError(PubSubError.memory_refused, error.copy())

    def await_in(
        mut self, memory: PreparedMemory
    ) -> _NativeAwait[Self, origin_of(self)]:
        """Borrow this admitted take through native completion using R readiness.
        """
        return _NativeAwait[Self, origin_of(self)].prepare[Self._native_memory](
            Pointer(to=self), memory
        )

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: hub/subscriber and delivery owners retain each private
        # link until unlink/retirement; application T still requires evidence.
        require_owned_capture[Self.T]()

    comptime A = SubscriptionEvent[Self.T]
    comptime E = PubSubError
    var _unsafe_hub: SharedSlot[_Hub[Self.T]]
    var _unsafe_subscriber: SharedSlot[_Subscriber[Self.T]]
    var _unsafe_record: Optional[SlotLease[_Control]]
    var _unsafe_listener_memory: PreparedMemory
    var _registration: Optional[NotificationRegistration]
    var _wake: Optional[_RunWake]
    var _cancellation: Optional[_InheritedCancellation]
    var _cancellation_masked: Bool

    var _unsafe_interrupted: Bool

    def __init__(
        out self,
        *,
        var unsafe_hub: SharedSlot[_Hub[Self.T]],
        var unsafe_subscriber: SharedSlot[_Subscriber[Self.T]],
        var unsafe_record: SlotLease[_Control],
        var unsafe_listener_memory: PreparedMemory,
        var unsafe_registration: Optional[NotificationRegistration],
    ):
        self._unsafe_hub = unsafe_hub^
        self._unsafe_subscriber = unsafe_subscriber^
        self._unsafe_record = unsafe_record^
        self._unsafe_listener_memory = unsafe_listener_memory^
        self._registration = unsafe_registration^
        self._wake = None
        self._cancellation = None
        self._cancellation_masked = False
        self._unsafe_interrupted = False

    def _admit_context(mut self, context: RunContext) raises MemoryError:
        if not self._cancellation:
            self._cancellation = context._retain_inherited_cancellation()
            self._cancellation_masked = context.mask_depth != 0

    def _finish_waiting(mut self):
        self._cancellation = None
        self._registration = None
        self._wake = None
        self._unsafe_record = None

    def __deinit__(deinit self):
        _ = self._registration^
        _ = self._wake^
        _ = self._cancellation^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, PubSubError]]:
        if not self._unsafe_record:
            return None
        try:
            self._admit_context(context)
        except error:
            self._finish_waiting()
            return Outcome[Self.A, PubSubError].failure(
                PubSubError(PubSubError.memory_refused, error^)
            )
        if (
            context.interrupted()
            or self._unsafe_interrupted
            or (
                self._cancellation
                and not self._cancellation_masked
                and self._cancellation.value().requested()
            )
        ):
            self._finish_waiting()
            return Outcome[Self.A, PubSubError].failure(self.cancelled())
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var lock = _HubGuard(hub, Pointer(to=self._unsafe_hub).as_imm())
        var subscriber = self._unsafe_subscriber._unsafe_mut_pointer()
        if subscriber[].closed or (hub[].closed and hub[].discard):
            lock^.release()
            self._finish_waiting()
            return Outcome[Self.A, PubSubError].success(
                SubscriptionEvent[Self.T](None)
            )
        if subscriber[].missed:
            var missed = subscriber[].missed
            subscriber[].missed = 0
            lock^.release()
            self._finish_waiting()
            return Outcome[Self.A, PubSubError].success(
                SubscriptionEvent[Self.T].lagged(missed)
            )
        var ready = subscriber[].queue.try_take_now()
        if ready:
            var item = ready.take()
            var payload = item^.into_inner()
            lock^.release()
            self._finish_waiting()
            if self._unsafe_hub.value().space:
                self._unsafe_hub.value().space.value().notify_all()
            return Outcome[Self.A, PubSubError].success(
                SubscriptionEvent[Self.T](
                    PayloadView[Self.T](unsafe_owner=payload^)
                )
            )
        if hub[].closed:
            lock^.release()
            self._finish_waiting()
            return Outcome[Self.A, PubSubError].success(
                SubscriptionEvent[Self.T](None)
            )
        if not context._wake:
            return None
        var epoch: UInt64
        try:
            if not subscriber[].changed:
                subscriber[].changed = Notification.ordinary(
                    self._unsafe_listener_memory
                )
            if not self._registration:
                self._registration = subscriber[].changed.value().subscribe()
            epoch = self._registration.value().reset()
            context._arm_wake(self._wake)
        except error:
            lock^.release()
            self._finish_waiting()
            return Outcome[Self.A, PubSubError].failure(
                PubSubError(PubSubError.memory_refused, error^)
            )
        lock^.release()
        try:
            _ = self._registration.value().arm(self._wake.value(), epoch)
        except error:
            self._finish_waiting()
            return Outcome[Self.A, PubSubError].failure(
                PubSubError(PubSubError.memory_refused, error^)
            )
        return None

    def request_interrupt(mut self):
        self._unsafe_interrupted = True
        if self._wake:
            self._wake.value().notify()

    def cancelled(self) -> PubSubError:
        return _error(PubSubError.interrupted)

    def driver_lost(self) -> PubSubError:
        return _error(PubSubError.driver_lost)


struct PreparedPublication[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _unsafe_hub: SharedSlot[_Hub[Self.T]]
    var _unsafe_payload: PreparedPayloadReservation[Self.T]
    var _unsafe_control: SlotLease[_Control]
    var _unsafe_operations: PreparedMemory
    var _unsafe_row: Pointer[_PublicationRow[Self.T], MutUnsafeUntrackedOrigin]
    var _unsafe_registration: Optional[NotificationRegistration]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(
        out self,
        *,
        var unsafe_hub: SharedSlot[_Hub[Self.T]],
        var unsafe_payload: PreparedPayloadReservation[Self.T],
        var unsafe_control: SlotLease[_Control],
        var unsafe_operations: PreparedMemory,
        unsafe_row: Pointer[_PublicationRow[Self.T], MutUnsafeUntrackedOrigin],
        var unsafe_registration: Optional[NotificationRegistration],
    ):
        self._unsafe_hub = unsafe_hub^
        self._unsafe_payload = unsafe_payload^
        self._unsafe_control = unsafe_control^
        self._unsafe_operations = unsafe_operations^
        self._unsafe_row = unsafe_row
        self._unsafe_registration = unsafe_registration^

    def __deinit__(deinit self):
        _ = self._unsafe_registration^
        _ = self._unsafe_payload^
        _ = self._unsafe_operations^
        _ = self._unsafe_control^
        _ = self._unsafe_hub^

    def start(deinit self, var value: Self.T) -> PreparedPublish[Self.T]:
        var candidate: Optional[PubSubValue[Self.T]] = None
        var rejected_value: Optional[Self.T] = None
        var failure: Optional[PubSubError] = None
        var published = self._unsafe_payload^.publish(value^)
        try:
            candidate = PubSubValue[Self.T](published^.take())
        except rejected:
            var _, returned = rejected^
            rejected_value = returned^
            failure = PubSubError(
                PubSubError.memory_refused,
                MemoryError(MemoryError.UnsupportedRunContract),
            )
        if candidate:
            while case .some(var link) = self._unsafe_row[].preclaims.pop():
                var converted = link^.into_view()
                try:
                    self._unsafe_row[].retains._unsafe_append_reserved(
                        PubSubValue[Self.T](converted^.take())
                    )
                except unpublished:
                    failure = PubSubError(
                        PubSubError.memory_refused,
                        MemoryError(MemoryError.UnsupportedRunContract),
                    )
                    break
        return PreparedPublish[Self.T](
            unsafe_hub=self._unsafe_hub^,
            unsafe_candidate=candidate^,
            unsafe_control=self._unsafe_control^,
            unsafe_operations=self._unsafe_operations^,
            unsafe_row=self._unsafe_row,
            unsafe_registration=self._unsafe_registration^,
            unsafe_start_error=failure^,
            unsafe_rejected=rejected_value^,
        )


@fieldwise_init
struct _Delivery[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var subscriber: SharedSlot[_Subscriber[Self.T]]
    var value: Optional[PubSubValue[Self.T]]
    var evict: Bool
    var retired_value: Optional[PubSubValue[Self.T]]
    var notification: Optional[Notification]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()


struct _ControlCells:
    pass


struct _ScratchCells:
    pass


struct _RetainBytes:
    pass


struct _PreclaimBytes:
    pass


struct _DeliveryBytes:
    pass


@fieldwise_init
struct _PublicationRow[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var controls: PreparedMemory
    var scratch: PreparedMemory
    var retains: PreparedValues[PubSubValue[Self.T]]
    var preclaims: PreparedValues[PreparedPayloadLink[Self.T]]
    var deliveries: PreparedValues[_Delivery[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    # Exact scratch cells consumed by _capture_publication_context:
    # 1 _CancellationState + 1 native _Forward + 1 external _Forward + 1 _Observer.
    comptime _SCRATCH_CANCELLATION_STATE_CELLS: Int = 1
    comptime _SCRATCH_NATIVE_FORWARD_CELLS: Int = 1
    comptime _SCRATCH_EXTERNAL_FORWARD_CELLS: Int = 1
    comptime _SCRATCH_OBSERVER_CELLS: Int = 1
    comptime _SCRATCH_CELLS_PER_PUBLICATION: Int = (
        Self._SCRATCH_CANCELLATION_STATE_CELLS
        + Self._SCRATCH_NATIVE_FORWARD_CELLS
        + Self._SCRATCH_EXTERNAL_FORWARD_CELLS
        + Self._SCRATCH_OBSERVER_CELLS
    )

    @staticmethod
    def _work_layout() -> MemoryLayout:
        return (
            MemoryLayout.of[_CancellationState]()
            .maximum(MemoryLayout.of[_Forward]())
            .maximum(MemoryLayout.of[_Observer]())
        )

    @staticmethod
    def storage_alignment() -> Int:
        return max(
            CACHE_LINE_ALIGNMENT,
            max(
                Self._work_layout().alignment(),
                max(
                    align_of[_Control](),
                    max(
                        align_of[PubSubValue[Self.T]](),
                        max(
                            align_of[PreparedPayloadLink[Self.T]](),
                            align_of[_Delivery[Self.T]](),
                        ),
                    ),
                ),
            ),
        )

    @staticmethod
    def storage_bytes(subscribers: Int) raises MemoryError -> Int:
        if subscribers < 0:
            raise MemoryError(MemoryError.InvalidRange)
        return Self.storage_bytes(subscribers, _checked_add(subscribers, 2))

    @staticmethod
    def storage_bytes(
        subscribers: Int, recipients: Int
    ) raises MemoryError -> Int:
        """Five selected partition charges, excluding the containing row slot.
        """
        if subscribers < 0 or recipients < subscribers:
            raise MemoryError(MemoryError.InvalidRange)
        var work = Self._work_layout()
        var control = Partition[_ControlCells](
            1, size_of[_Control](), Self.storage_alignment()
        )
        var scratch = Partition[_ScratchCells](
            Self._SCRATCH_CELLS_PER_PUBLICATION,
            work.size(),
            max(CACHE_LINE_ALIGNMENT, work.alignment()),
        )
        var retained = Partition[_RetainBytes](
            Int(recipients > 0),
            max(1, _checked_mul(recipients, size_of[PubSubValue[Self.T]]())),
            max(CACHE_LINE_ALIGNMENT, align_of[PubSubValue[Self.T]]()),
        )
        var preclaimed = Partition[_PreclaimBytes](
            Int(recipients > 0),
            max(
                1,
                _checked_mul(
                    recipients, size_of[PreparedPayloadLink[Self.T]]()
                ),
            ),
            max(CACHE_LINE_ALIGNMENT, align_of[PreparedPayloadLink[Self.T]]()),
        )
        var delivered = Partition[_DeliveryBytes](
            Int(subscribers > 0),
            max(1, _checked_mul(subscribers, size_of[_Delivery[Self.T]]())),
            max(CACHE_LINE_ALIGNMENT, align_of[_Delivery[Self.T]]()),
        )
        var cursor = control.storage_bytes()
        cursor = _checked_add(
            _aligned(cursor, scratch.alignment), scratch.storage_bytes()
        )
        cursor = _checked_add(
            _aligned(cursor, retained.alignment), retained.storage_bytes()
        )
        cursor = _checked_add(
            _aligned(cursor, preclaimed.alignment), preclaimed.storage_bytes()
        )
        return _checked_add(
            _aligned(cursor, delivered.alignment), delivered.storage_bytes()
        )

    @staticmethod
    def prepare(plan: MemoryPlan, subscribers: Int) raises MemoryError -> Self:
        # Caller-bound rows can serve either optional replay/current role.
        if subscribers < 0:
            raise MemoryError(MemoryError.InvalidRange)
        return Self.prepare(plan, subscribers, _checked_add(subscribers, 2))

    @staticmethod
    def prepare(
        plan: MemoryPlan, subscribers: Int, recipients: Int
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(subscribers, recipients)
        var work = Self._work_layout()
        var controls = plan.partition(
            Partition[_ControlCells](
                1, size_of[_Control](), Self.storage_alignment()
            )
        )._seal_backing()
        var scratch = plan.partition(
            Partition[_ScratchCells](
                Self._SCRATCH_CELLS_PER_PUBLICATION,
                work.size(),
                max(CACHE_LINE_ALIGNMENT, work.alignment()),
            )
        )._seal_backing()
        var retain_bytes = plan.partition(
            Partition[_RetainBytes](
                Int(recipients > 0),
                max(
                    1,
                    _checked_mul(recipients, size_of[PubSubValue[Self.T]]()),
                ),
                max(CACHE_LINE_ALIGNMENT, align_of[PubSubValue[Self.T]]()),
            )
        )._seal_backing()
        var preclaim_bytes = plan.partition(
            Partition[_PreclaimBytes](
                Int(recipients > 0),
                max(
                    1,
                    _checked_mul(
                        recipients, size_of[PreparedPayloadLink[Self.T]]()
                    ),
                ),
                max(
                    CACHE_LINE_ALIGNMENT,
                    align_of[PreparedPayloadLink[Self.T]](),
                ),
            )
        )._seal_backing()
        var delivery_bytes = plan.partition(
            Partition[_DeliveryBytes](
                Int(subscribers > 0),
                max(
                    1,
                    _checked_mul(subscribers, size_of[_Delivery[Self.T]]()),
                ),
                max(CACHE_LINE_ALIGNMENT, align_of[_Delivery[Self.T]]()),
            )
        )._seal_backing()
        var retains = PreparedValues[PubSubValue[Self.T]](
            retain_bytes, recipients
        )
        var preclaims = PreparedValues[PreparedPayloadLink[Self.T]](
            preclaim_bytes, recipients
        )
        var deliveries = PreparedValues[_Delivery[Self.T]](
            delivery_bytes, subscribers
        )
        return Self(controls^, scratch^, retains^, preclaims^, deliveries^)

    @staticmethod
    def from_memory(
        controls: PreparedMemory,
        scratch: PreparedMemory,
        subscribers: Int,
        recipients: Int,
    ) raises MemoryError -> Self:
        if subscribers < 0 or recipients < subscribers:
            raise MemoryError(MemoryError.InvalidRange)
        var selected_controls = controls.try_clone()
        var selected_scratch = scratch.try_clone()
        var retains = PreparedValues[PubSubValue[Self.T]](scratch, recipients)
        var preclaims = PreparedValues[PreparedPayloadLink[Self.T]](
            scratch, recipients
        )
        var deliveries = PreparedValues[_Delivery[Self.T]](scratch, subscribers)
        return Self(
            selected_controls^,
            selected_scratch^,
            retains^,
            preclaims^,
            deliveries^,
        )

    def clear(mut self):
        while len(self.deliveries):
            var delivery = self.deliveries.pop()
            _ = delivery^
        while len(self.retains):
            var retained = self.retains.pop()
            _ = retained^
        while len(self.preclaims):
            var preclaimed = self.preclaims.pop()
            _ = preclaimed^


def _return_publication_row[T: Movable & Deinitable](row: _PublicationRow[T]):
    var pointer = Pointer[_PublicationRow[T], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=row))
    )
    pointer[].clear()


struct _HubRegion:
    pass


struct _PayloadRegion:
    pass


struct _SubscriberRegion:
    pass


struct _LinkRegion:
    pass


struct _OperationRegion:
    pass


struct _EventRegion:
    pass


struct _PreparedShutdownRows:
    pass


struct _PreparedShutdownSubscribers:
    pass


struct _PreparedShutdownRetired:
    pass


@fieldwise_init
struct _RegionDemand(ImplicitlyCopyable):
    var count: Int
    var bytes: Int
    var alignment: Int

    def storage_bytes(self) raises MemoryError -> Int:
        return PreparedMemory.storage_bytes(
            self.count, self.bytes, self.alignment
        )


@fieldwise_init
struct _PubSubGeometry(ImplicitlyCopyable):
    var hub: _RegionDemand
    var payloads: _RegionDemand
    var subscribers: _RegionDemand
    var links: _RegionDemand
    var operations: _RegionDemand
    var events: _RegionDemand
    var publication_row_bytes: Int
    var publication_row_alignment: Int
    var shutdown_rows: _RegionDemand
    var shutdown_subscribers: _RegionDemand
    var shutdown_retired: _RegionDemand

    def storage_bytes(self) raises MemoryError -> Int:
        var cursor = self.hub.storage_bytes()
        cursor = _checked_add(
            _aligned(cursor, self.payloads.alignment),
            self.payloads.storage_bytes(),
        )
        cursor = _checked_add(
            _aligned(cursor, self.subscribers.alignment),
            self.subscribers.storage_bytes(),
        )
        cursor = _checked_add(
            _aligned(cursor, self.links.alignment), self.links.storage_bytes()
        )
        cursor = _checked_add(
            _aligned(cursor, self.operations.alignment),
            self.operations.storage_bytes(),
        )
        cursor = _checked_add(
            _aligned(cursor, self.events.alignment), self.events.storage_bytes()
        )
        if self.operations.count > 0:
            # Each row starts with its control region aligned for all row roles.
            cursor = _aligned(cursor, self.publication_row_alignment)
            var stride = _aligned(
                self.publication_row_bytes, self.publication_row_alignment
            )
            cursor = _checked_add(
                cursor, _checked_mul(self.operations.count - 1, stride)
            )
            cursor = _checked_add(cursor, self.publication_row_bytes)
        cursor = _checked_add(
            _aligned(cursor, self.shutdown_rows.alignment),
            self.shutdown_rows.storage_bytes(),
        )
        cursor = _checked_add(
            _aligned(cursor, self.shutdown_subscribers.alignment),
            self.shutdown_subscribers.storage_bytes(),
        )
        return _checked_add(
            _aligned(cursor, self.shutdown_retired.alignment),
            self.shutdown_retired.storage_bytes(),
        )


def _pub_sub_geometry[
    T: Movable & Deinitable
](
    options: PubSubOptions,
    capacity: PreparedPubSubCapacity,
    retain_current: Bool = False,
) raises MemoryError -> _PubSubGeometry:
    """Actual fixed-ring, publication-row and preheld shutdown preparation."""
    var subscribers = native_count(capacity.subscribers)
    var publishers = native_count(capacity.publishers)
    var payloads = native_count(capacity.payloads)
    var takers = native_count(capacity.takers_per_subscriber)
    var replay = options.replay.count()
    var replay_bytes = _checked_mul(replay, size_of[Optional[PubSubValue[T]]]())
    var hub_bytes = max(
        max(size_of[_Hub[T]](), replay_bytes),
        max(
            Notification.state_layout().size(),
            Notification.listener_storage_bytes(publishers),
        ),
    )
    var hub_alignment = max(
        CACHE_LINE_ALIGNMENT,
        max(align_of[_Hub[T]](), align_of[Optional[PubSubValue[T]]]()),
    )
    var hub_count = 4 + Int(replay > 0)
    var subscriber_bytes = max(
        max(
            Notification.state_layout().size(),
            Notification.listener_storage_bytes(takers),
        ),
        max(size_of[_Subscriber[T]](), size_of[_Registry[T]]()),
    )
    var subscriber_alignment = max(
        CACHE_LINE_ALIGNMENT,
        max(
            Notification.state_layout().alignment(),
            max(align_of[_Subscriber[T]](), align_of[_Registry[T]]()),
        ),
    )
    var recipients = _checked_add(
        _checked_add(subscribers, Int(replay > 0)), Int(retain_current)
    )
    var retired = _checked_add(
        _checked_add(
            _checked_mul(subscribers, options.capacity.value()), replay
        ),
        Int(retain_current),
    )
    var payload_layout = PreparedPayloadPool[T].layout()
    return _PubSubGeometry(
        _RegionDemand(hub_count, hub_bytes, hub_alignment),
        _RegionDemand(
            payloads,
            payload_layout.size(),
            max(CACHE_LINE_ALIGNMENT, payload_layout.alignment()),
        ),
        _RegionDemand(
            _checked_mul(subscribers, 4), subscriber_bytes, subscriber_alignment
        ),
        _RegionDemand(
            subscribers,
            _checked_mul(
                options.capacity.value(), size_of[Optional[PubSubValue[T]]]()
            ),
            max(CACHE_LINE_ALIGNMENT, align_of[Optional[PubSubValue[T]]]()),
        ),
        _RegionDemand(
            publishers,
            size_of[_PublicationRow[T]](),
            max(CACHE_LINE_ALIGNMENT, align_of[_PublicationRow[T]]()),
        ),
        _RegionDemand(
            subscribers,
            size_of[Notification](),
            max(CACHE_LINE_ALIGNMENT, align_of[Notification]()),
        ),
        _PublicationRow[T].storage_bytes(subscribers, recipients),
        _PublicationRow[T].storage_alignment(),
        _RegionDemand(
            1,
            size_of[_PreparedShutdownRow[T]](),
            max(CACHE_LINE_ALIGNMENT, align_of[_PreparedShutdownRow[T]]()),
        ),
        _RegionDemand(
            Int(subscribers > 0),
            max(
                1,
                _checked_mul(
                    subscribers, size_of[SharedSlot[_Subscriber[T]]]()
                ),
            ),
            max(CACHE_LINE_ALIGNMENT, align_of[SharedSlot[_Subscriber[T]]]()),
        ),
        _RegionDemand(
            Int(retired > 0),
            max(1, _checked_mul(retired, size_of[PubSubValue[T]]())),
            max(CACHE_LINE_ALIGNMENT, align_of[PubSubValue[T]]()),
        ),
    )


def _pub_sub_demand[
    T: Movable & Deinitable
](
    options: PubSubOptions,
    capacity: PreparedPubSubCapacity,
    retain_current: Bool,
) raises MemoryError -> PreparedPubSubDemand:
    var geometry = _pub_sub_geometry[T](options, capacity, retain_current)
    var subscribers = native_count(capacity.subscribers)
    var replay = options.replay.count()
    var links = _checked_add(
        _checked_add(subscribers, Int(replay > 0)), Int(retain_current)
    )
    var retired = _checked_add(
        _checked_add(
            _checked_mul(subscribers, options.capacity.value()), replay
        ),
        Int(retain_current),
    )
    # This representation retains regional SharedSlot owners, not System Arcs.
    return PreparedPubSubDemand(
        geometry.storage_bytes(), links, subscribers, retired, 0, 0
    )


struct PreparedPublish[T: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = PublishReport
    comptime E = PubSubError
    var _unsafe_hub: SharedSlot[_Hub[Self.T]]
    var _unsafe_candidate: Optional[PubSubValue[Self.T]]
    var _unsafe_control: Optional[SlotLease[_Control]]
    var _unsafe_operations: PreparedMemory
    var _unsafe_row: Pointer[_PublicationRow[Self.T], MutUnsafeUntrackedOrigin]
    var _unsafe_interrupted: Bool
    var _registration: Optional[NotificationRegistration]
    var _wake: Optional[_RunWake]
    var _start_error: Optional[PubSubError]
    var _rejected: Optional[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(
        out self,
        *,
        var unsafe_hub: SharedSlot[_Hub[Self.T]],
        var unsafe_candidate: Optional[PubSubValue[Self.T]],
        var unsafe_control: SlotLease[_Control],
        var unsafe_operations: PreparedMemory,
        unsafe_row: Pointer[_PublicationRow[Self.T], MutUnsafeUntrackedOrigin],
        var unsafe_registration: Optional[NotificationRegistration],
        var unsafe_start_error: Optional[PubSubError] = None,
        var unsafe_rejected: Optional[Self.T] = None,
    ):
        self._unsafe_hub = unsafe_hub^
        self._unsafe_candidate = unsafe_candidate^
        self._unsafe_control = unsafe_control^
        self._unsafe_operations = unsafe_operations^
        self._unsafe_row = unsafe_row
        self._registration = unsafe_registration^
        self._wake = None
        self._unsafe_interrupted = False
        self._start_error = unsafe_start_error^
        self._rejected = unsafe_rejected^

    def _finish_publication(mut self):
        # Invoke only without HubGate: payload retirement can reenter this hub.
        self._registration = None
        self._wake = None
        self._unsafe_candidate = None
        self._rejected = None
        self._unsafe_control = None

    def __deinit__(deinit self):
        self._finish_publication()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[PublishReport, PubSubError]]:
        return self._unsafe_poll_with_commit[NoneType, _commit_nothing](
            None, context
        )

    def _unsafe_try_callback(mut self) -> Outcome[PublishReport, PubSubError]:
        var context = RunContext()
        var ready = self._unsafe_poll_guarded[
            NoneType,
            _accept_publication[NoneType],
            _ignore_publication[NoneType],
            True,
        ](None, context)
        if ready:
            return ready.take()
        self._finish_publication()
        return Outcome[PublishReport, PubSubError].failure(
            _error(PubSubError.contended)
        )

    def _unsafe_poll_with_commit[
        C: Movable & Deinitable, commit: def(C) thin -> NoneType
    ](mut self, capture: C, mut context: RunContext) -> Optional[
        Outcome[PublishReport, PubSubError]
    ]:
        return self._unsafe_poll_guarded[C, _accept_publication[C], commit](
            capture, context
        )

    def _unsafe_poll_with_guard[
        C: Movable & Deinitable, predicate: def(C) thin -> Bool
    ](mut self, capture: C, mut context: RunContext) -> Optional[
        Outcome[PublishReport, PubSubError]
    ]:
        return self._unsafe_poll_guarded[C, predicate, _ignore_publication[C]](
            capture, context
        )

    def _unsafe_poll_guarded[
        C: Movable & Deinitable,
        predicate: def(C) thin -> Bool,
        commit: def(C) thin -> NoneType,
        nonblocking: Bool = False,
    ](mut self, capture: C, mut context: RunContext) -> Optional[
        Outcome[PublishReport, PubSubError]
    ]:
        if not self._unsafe_control:
            return None
        if self._start_error:
            var error = self._start_error.take()
            self._finish_publication()
            return Outcome[PublishReport, PubSubError].failure(error^)
        if context.interrupted() or self._unsafe_interrupted:
            self._finish_publication()
            return Outcome[PublishReport, PubSubError].failure(self.cancelled())
        var hub = self._unsafe_hub._unsafe_mut_pointer()
        var gate = _HubGuard(
            hub, Pointer(to=self._unsafe_hub).as_imm(), try_only=nonblocking
        )
        if not gate.acquired or hub[].closed:
            var error = _error(
                PubSubError.shutdown if gate.acquired else PubSubError.contended
            )
            gate^.release()
            self._finish_publication()
            return Outcome[PublishReport, PubSubError].failure(error^)
        var current = _first(hub)
        while current:
            ref subscriber = current.value()[].subscriber.value()
            var full = subscriber.queue.size_now() == hub[].capacity
            if full and hub[].overflow.code == PubSubOverflow.backpressure.code:
                if not context._wake:
                    return None
                var epoch: UInt64
                try:
                    if not hub[].space:
                        hub[].space = Notification.ordinary(
                            self._unsafe_operations
                        )
                    if not self._registration:
                        self._registration = hub[].space.value().subscribe()
                    epoch = self._registration.value().reset()
                    context._arm_wake(self._wake)
                except error:
                    gate^.release()
                    self._finish_publication()
                    return Outcome[PublishReport, PubSubError].failure(
                        PubSubError(PubSubError.memory_refused, error^)
                    )
                gate^.release()
                try:
                    _ = self._registration.value().arm(
                        self._wake.value(), epoch
                    )
                except error:
                    self._finish_publication()
                    return Outcome[PublishReport, PubSubError].failure(
                        PubSubError(PubSubError.memory_refused, error^)
                    )
                return None
            if full and subscriber.missed == Int.max:
                gate^.release()
                self._finish_publication()
                return Outcome[PublishReport, PubSubError].failure(
                    _error(PubSubError.lag_count_overflow)
                )
            current = _next(current.value())
        var next_current: Optional[PubSubValue[Self.T]] = None
        var next_history: Optional[PubSubValue[Self.T]] = None
        try:
            var required = Int(hub[].retain_current) + Int(Bool(hub[].history))
            current = _first(hub)
            while current:
                ref subscriber = current.value()[].subscriber.value()
                if not (
                    hub[].overflow.code == PubSubOverflow.drop_newest.code
                    and subscriber.queue.size_now() == hub[].capacity
                ):
                    required = _checked_add(required, 1)
                current = _next(current.value())
            if required > len(self._unsafe_row[].retains):
                raise MemoryError(
                    MemoryError.NoSlot,
                    required,
                    len(self._unsafe_row[].retains),
                )
            if hub[].retain_current:
                next_current = self._unsafe_row[].retains.pop()
            if hub[].history:
                next_history = self._unsafe_row[].retains.pop()
            current = _first(hub)
            while current:
                ref subscriber = current.value()[].subscriber.value()
                var full = subscriber.queue.size_now() == hub[].capacity
                var skipped = (
                    full
                    and hub[].overflow.code == PubSubOverflow.drop_newest.code
                )
                var value: Optional[PubSubValue[Self.T]] = None
                if not skipped:
                    value = self._unsafe_row[].retains.pop()
                var notification: Optional[Notification] = None
                if subscriber.changed:
                    notification = subscriber.changed.value().try_clone()
                var retained = current.value()[].subscriber.try_clone()
                self._unsafe_row[].deliveries.append(
                    _Delivery[Self.T](
                        retained^,
                        value^,
                        full and not skipped,
                        None,
                        notification^,
                    )
                )
                current = _next(current.value())
        except error:
            gate^.release()
            self._finish_publication()
            return Outcome[PublishReport, PubSubError].failure(
                PubSubError(PubSubError.memory_refused, error^)
            )
        if context.interrupted() or self._unsafe_interrupted:
            gate^.release()
            self._finish_publication()
            return Outcome[PublishReport, PubSubError].failure(self.cancelled())
        # Only trusted nonraising metadata hooks run under this gate.
        if not predicate(capture):
            gate^.release()
            self._finish_publication()
            return Outcome[PublishReport, PubSubError].success(
                PublishReport(0, 0)
            )
        commit(capture)
        var old_history: Optional[PubSubValue[Self.T]] = None
        if next_history:
            var index = (hub[].history_start + hub[].history_count) % len(
                hub[].history.value()
            )
            if hub[].history_count == len(hub[].history.value()):
                old_history = hub[].history.value()._unsafe_at(index).take()
                hub[].history_start = (hub[].history_start + 1) % len(
                    hub[].history.value()
                )
            else:
                hub[].history_count += 1
            hub[].history.value()._unsafe_at(index) = next_history.take()
        var old_current: Optional[PubSubValue[Self.T]] = None
        if next_current:
            if hub[].current:
                old_current = hub[].current.take()
            hub[].current = next_current.take()
        var delivered = 0
        var dropped = 0
        for index in range(len(self._unsafe_row[].deliveries)):
            ref delivery = self._unsafe_row[].deliveries._unsafe_at(index)
            var subscriber = delivery.subscriber._unsafe_mut_pointer()
            if not delivery.value:
                subscriber[].missed += 1
                dropped += 1
                continue
            var value = delivery.value.take()
            if delivery.evict:
                delivery.retired_value = (
                    subscriber[].queue.try_replace_oldest_now(value^)
                )
                subscriber[].missed += 1
                dropped += 1
            else:
                # The hub gate and preceding full-state check reserve this slot.
                delivery.retired_value = subscriber[].queue.try_push(value^)
            delivered += 1
        gate^.release()
        for index in range(len(self._unsafe_row[].deliveries)):
            ref delivery = self._unsafe_row[].deliveries._unsafe_at(index)
            if delivery.notification:
                delivery.notification.value().notify_all()
        _ = old_history^
        _ = old_current^
        self._finish_publication()
        return Outcome[PublishReport, PubSubError].success(
            PublishReport(delivered, dropped)
        )

    def request_interrupt(mut self):
        self._unsafe_interrupted = True
        if self._wake:
            self._wake.value().notify()

    def cancelled(self) -> PubSubError:
        return _error(PubSubError.interrupted)

    def driver_lost(self) -> PubSubError:
        return _error(PubSubError.driver_lost)


def _commit_nothing(unused: NoneType):
    pass


def _accept_publication[C: Movable & Deinitable](capture: C) -> Bool:
    return True


def _ignore_publication[C: Movable & Deinitable](capture: C):
    pass
