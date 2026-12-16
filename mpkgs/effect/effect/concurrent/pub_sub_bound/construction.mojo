"""Selected-R reusable hub construction over the canonical broadcast state."""
from std.atomic import Atomic
from std.sys import size_of, align_of
from ..pub_sub import (
    PreparedPubSub,
    PubSubOptions,
    PubSubError,
    PayloadView,
    PubSubValue,
    _Hub,
    _retire_registry,
)
from ..pub_sub_capacity import PubSubMemoryCapacity, native_count
from ..notification import Notification
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    SlotPool,
    SharedSlot,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct _Hubs:
    pass


struct _Metadata:
    pass


struct _Events:
    pass


@fieldwise_init
struct PubSubConstruction[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _hubs: SlotPool[_Hub[Self.T]]
    var _metadata: PreparedMemory
    var _payloads: PreparedMemory
    var _options: PubSubOptions
    var _limits: PubSubMemoryCapacity

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        options: PubSubOptions,
        limits: PubSubMemoryCapacity,
        instances: Int,
        payloads: PreparedMemory,
    ) raises PubSubError -> Self:
        _ = options.validate()
        try:
            if instances < 0:
                raise MemoryError(MemoryError.InvalidRange)
            var subscribers = native_count(limits.subscriptions)
            var publishers = native_count(limits.publication_waiters)
            var takers = native_count(limits.take_waiters_per_subscription)
            var event_count = _checked_mul(instances, subscribers)
            var replay_bytes = _checked_mul(
                options.replay.count(), size_of[Optional[PubSubValue[Self.T]]]()
            )
            var width = max(
                max(
                    Notification.state_layout().size(),
                    Notification.listener_storage_bytes(publishers),
                ),
                max(
                    Notification.listener_storage_bytes(takers),
                    max(replay_bytes, size_of[Atomic[Int]]()),
                ),
            )
            # Per instance: space state/slab, subscriber quota, optional history.
            # Each subscriber event also owns one state and one listener slab.
            var records = _checked_add(
                _checked_mul(instances, 3 + Int(options.replay.count() > 0)),
                _checked_mul(event_count, 2),
            )
            var hub_region = plan.partition(
                Partition[_Hubs](
                    instances,
                    size_of[_Hub[Self.T]](),
                    max(CACHE_LINE_ALIGNMENT, align_of[_Hub[Self.T]]()),
                )
            )
            var metadata_region = plan.partition(
                Partition[_Metadata](records, width, CACHE_LINE_ALIGNMENT)
            )
            var event_region = plan.partition(
                Partition[_Events](
                    event_count,
                    size_of[Notification](),
                    max(CACHE_LINE_ALIGNMENT, align_of[Notification]()),
                )
            )
            var metadata = metadata_region^._seal_backing()
            var retained = metadata.try_clone()
            var caller_payloads = payloads.try_clone()

            def create_event(
                index: Int,
            ) raises MemoryError {imm metadata, takers} -> Notification:
                _ = index
                return Notification.prepare(metadata, takers)

            var events = event_region^.prepare_pool[Notification](create_event)

            def create_hub(
                index: Int,
            ) raises MemoryError {
                imm metadata, imm events, options, subscribers, publishers
            } -> _Hub[Self.T]:
                _ = index
                var history: Optional[
                    PreparedValues[Optional[PubSubValue[Self.T]]]
                ] = None
                if options.replay.count() > 0:
                    var rows = PreparedValues[Optional[PubSubValue[Self.T]]](
                        metadata, options.replay.count()
                    )
                    for _ in range(options.replay.count()):
                        rows.append(None)
                    history = rows^
                var space = Notification.prepare(metadata, publishers)
                var quota = (
                    metadata.reserve[Atomic[Int]]()
                    .initialize(Atomic(0))
                    .share()
                )
                var selected_events = events.try_clone()
                var hub = _Hub[Self.T](
                    options.capacity.value(), options.overflow, history^, False
                )
                hub.space = space^
                hub.events = selected_events^
                hub.subscriber_limit = subscribers
                hub.subscriber_quota = quota^
                return hub^

            var hubs = hub_region^.prepare_pool[_Hub[Self.T]](create_hub)
            return Self(hubs^, retained^, caller_payloads^, options, limits)
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._hubs.try_clone(),
            self._metadata.try_clone(),
            self._payloads.try_clone(),
            self._options,
            self._limits,
        )

    def create(
        self,
        var current: Optional[PayloadView[Self.T]] = None,
        retain_current: Bool = False,
    ) raises PubSubError -> PreparedPubSub[Self.T]:
        try:
            var payloads = self._payloads.try_clone()
            var subscribers = self._payloads.try_clone()
            var links = self._payloads.try_clone()
            var initial: Optional[PubSubValue[Self.T]] = None
            if current:
                initial = current.value()._unsafe_owner.try_clone()
            var cell = self._hubs.try_checkout()
            ref hub = cell.value()
            if not hub.history and self._options.replay.count() > 0:
                var rows = PreparedValues[Optional[PubSubValue[Self.T]]](
                    self._metadata, self._options.replay.count()
                )
                for _ in range(self._options.replay.count()):
                    rows.append(None)
                hub.history = rows^
            # Checkout is exclusive: no earlier subscription or publisher can
            # still address this slot. Retire old values without holding a gate.
            if hub.head:
                _retire_registry[Self.T](hub.head.take())
            hub.tail = None
            hub.current = None
            if hub.history:
                for index in range(len(hub.history.value())):
                    if hub.history.value()._unsafe_at(index):
                        var old = hub.history.value()._unsafe_at(index).take()
                        _ = old^
            hub.capacity = self._options.capacity.value()
            hub.overflow = self._options.overflow
            hub.next_id = 0
            hub.closed = False
            hub.discard = False
            hub.count = 0
            hub.history_start = 0
            hub.history_count = 0
            hub.retain_current = retain_current
            hub.current = initial^
            hub.operations = None
            hub.publisher_limit = None
            hub.active_publishers.store(0)
            if hub.subscriber_quota:
                var quota = hub.subscriber_quota.value()._unsafe_mut_pointer()
                ref counter = quota[]
                counter.store(0)
            return PreparedPubSub[Self.T](
                unsafe_hub=cell^.share(),
                unsafe_payloads=payloads^,
                unsafe_subscribers=subscribers^,
                unsafe_links=links^,
            )
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)
