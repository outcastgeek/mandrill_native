"""Caller-selected subscriber metadata and delivery cells for an existing hub."""
from std.sys import size_of, align_of
from ..pub_sub import (
    PreparedPubSub,
    PreparedSubscription,
    PubSubError,
    _Subscriber,
    _Registry,
)
from ..pub_sub_value import PubSubValue
from ..queue import BoundedQueueCapacity
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
    _checked_add,
    _checked_mul,
    _aligned,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct _SubscriberCells:
    pass


struct _DeliveryCells:
    pass


@fieldwise_init
struct PubSubSubscriptionMemory[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var subscribers: PreparedMemory
    var links: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    @staticmethod
    def storage_bytes(
        capacity: BoundedQueueCapacity, subscriptions: Int
    ) raises MemoryError -> Int:
        if subscriptions < 0:
            raise MemoryError(MemoryError.InvalidRange)
        comptime Value = Optional[PubSubValue[Self.T]]
        var count = _checked_mul(subscriptions, 2)
        var width = max(
            size_of[_Subscriber[Self.T]](), size_of[_Registry[Self.T]]()
        )
        var alignment = max(
            CACHE_LINE_ALIGNMENT,
            max(align_of[_Subscriber[Self.T]](), align_of[_Registry[Self.T]]()),
        )
        var bytes = PreparedMemory.storage_bytes(count, width, alignment)
        var link_alignment = max(CACHE_LINE_ALIGNMENT, align_of[Value]())
        var links = PreparedMemory.storage_bytes(
            subscriptions,
            _checked_mul(capacity.value(), size_of[Value]()),
            link_alignment,
        )
        return _checked_add(_aligned(bytes, link_alignment), links)

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: BoundedQueueCapacity, subscriptions: Int
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity, subscriptions)
        if subscriptions < 0:
            raise MemoryError(MemoryError.InvalidRange)
        comptime Value = Optional[PubSubValue[Self.T]]
        # Subscriber and registry each own one metadata cell. Its fixed ring
        # owns one C-value byte lease; private replay fills that same ring.
        var count = _checked_mul(subscriptions, 2)
        var width = max(
            size_of[_Subscriber[Self.T]](), size_of[_Registry[Self.T]]()
        )
        var alignment = max(
            CACHE_LINE_ALIGNMENT,
            max(align_of[_Subscriber[Self.T]](), align_of[_Registry[Self.T]]()),
        )
        var subscribers = plan.partition(
            Partition[_SubscriberCells](count, width, alignment)
        )._seal_backing()
        var links = plan.partition(
            Partition[_DeliveryCells](
                subscriptions,
                _checked_mul(capacity.value(), size_of[Value]()),
                max(CACHE_LINE_ALIGNMENT, align_of[Value]()),
            )
        )._seal_backing()
        return Self(subscribers^, links^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.subscribers.try_clone(), self.links.try_clone())

    def bind(
        self, hub: PreparedPubSub[Self.T]
    ) raises MemoryError -> PubSubSubscriptionStorage[Self.T]:
        # Retain the exact hub. Its event pool, logical subscriber limit,
        # overflow/replay policy and lifetime identity remain on that owner.
        var bound = PreparedPubSub[Self.T](
            unsafe_hub=hub._unsafe_hub.try_clone(),
            unsafe_payloads=hub._unsafe_payloads.try_clone(),
            unsafe_subscribers=self.subscribers.try_clone(),
            unsafe_links=self.links.try_clone(),
        )
        if hub._unsafe_payload_pool:
            bound._unsafe_payload_pool = (
                hub._unsafe_payload_pool.value().try_clone()
            )
        if hub._unsafe_rows:
            bound._unsafe_rows = hub._unsafe_rows.value().try_clone()
        return PubSubSubscriptionStorage[Self.T](bound^)


@fieldwise_init
struct PubSubSubscriptionStorage[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var hub: PreparedPubSub[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.hub.try_clone())

    def subscribe(self) raises PubSubError -> PreparedSubscription[Self.T]:
        return self.hub.subscribe()
