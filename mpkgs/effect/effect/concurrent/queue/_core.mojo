"""Prepared FIFO ownership transfer with cooperative pending operations.

Payload and operation cells come from application-selected PreparedMemory.
Factories run once on first poll, after physical admission and the initial
cancellation check. Stored captures reject identifiable borrowed references;
origins hidden in opaque pointers or containers still need separate evidence.
Readiness and cancellation observations live in admitted notice records;
notification custody leaves the queue gate before native wake delivery.
Logical unbounded capacity obeys the selected physical regions.
"""

from std.memory import ImmPointer
from std.sys import size_of
from std.utils.lock import BlockingSpinLock
from ...memory.storage import (
    MemoryPlan,
    Partition,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
    Reservation,
    ErasedLease,
    _checked_add,
    _checked_mul,
)
from ...core.outcome import Outcome, Defect
from ...runtime.poll import (
    PendingOperation,
    ComposedOperation,
    RunContext,
    _InheritedCancellation,
    _poll_operation,
)
from ...runtime.wake import _RunWake, _WakeCell
from ...runtime.cancellation import _State as _CancellationState, _Forward
from ...core.capture import require_owned_capture, UnsafeAuditedCapture
from .native import _QueueAwait


@fieldwise_init
struct QueueError(Copyable, Movable, UnsafeAuditedCapture, Writable):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[MemoryError]()

    var code: Int
    var memory: Optional[MemoryError]

    comptime shutdown = 1
    comptime interrupted = 2
    comptime driver_lost = 3
    comptime memory_refused = 4
    comptime invalid_capacity = 5
    comptime consumed = 6

    def write_to[W: Writer](self, mut writer: W):
        writer.write("QueueError(", self.code, ")")


def _error(code: Int) -> QueueError:
    return QueueError(code, None)


def _queue_native_error(error: MemoryError) -> QueueError:
    return QueueError(QueueError.memory_refused, error.copy())


def _queue_native_reason(error: MemoryError) -> FailureReason[QueueError]:
    return _queue_reason(_queue_native_error(error))


struct BoundedQueueCapacity(ImplicitlyCopyable):
    var _unsafe_value: Int

    def __init__(out self, value: Int) raises QueueError:
        if value <= 0:
            raise _error(QueueError.invalid_capacity)
        self._unsafe_value = value

    def value(self) -> Int:
        return self._unsafe_value


struct QueueCapacity(ImplicitlyCopyable):
    """Rust queue policies: bounded, logical unbounded, or rendezvous."""

    var _unsafe_limit: Int

    def __init__(out self, *, unsafe_limit: Int):
        self._unsafe_limit = unsafe_limit

    comptime unbounded = Self(unsafe_limit=-1)
    comptime rendezvous = Self(unsafe_limit=0)

    def limit(self) -> Optional[Int]:
        """None has no logical bound; zero requires a direct rendezvous."""
        if self._unsafe_limit < 0:
            return None
        return self._unsafe_limit

    @staticmethod
    def bounded(limit: BoundedQueueCapacity) -> Self:
        return Self(unsafe_limit=limit.value())

    @staticmethod
    def from_limit(limit: Optional[Int]) raises QueueError -> Self:
        """None is unbounded; zero is rendezvous; reject negative inputs."""
        if case .some(value) = limit:
            if value < 0:
                raise _error(QueueError.invalid_capacity)
            return Self(unsafe_limit=value)
        return .unbounded


@fieldwise_init
struct QueueShutdown(ImplicitlyCopyable):
    var discard_buffer: Bool
    comptime drain = Self(False)
    comptime discard = Self(True)


@fieldwise_init
struct _Cell[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.T]()

    var value: Self.T
    var next: Optional[ErasedLease]

    def take(deinit self) -> Self.T:
        _ = self.next^
        return self.value^


def _retire[T: Movable & Deinitable](var chain: Optional[ErasedLease]):
    # SAFETY: every link is initialized as _Cell[T]. Detach before dropping,
    # avoiding recursive destruction and running user destruction outside gates.
    while chain:
        var cell = PreparedQueueItem[T](unsafe_cell=chain.take())
        var pointer = Pointer(to=cell._unsafe_node())
        if pointer[].next:
            chain = pointer[].next.take()
        _ = cell^


struct PreparedQueueItem[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Unique initialized payload retaining its physical cell until retirement.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.T]()

    var _unsafe_cell: ErasedLease

    def __init__(out self, *, var unsafe_cell: ErasedLease):
        self._unsafe_cell = unsafe_cell^

    def value(self) -> ref[self] Self.T:
        # SAFETY: only initialized _Cell[T] ownership enters this constructor.
        return Pointer[_Cell[Self.T], origin_of(self)](
            unsafe_from_address=Int(self._unsafe_cell._unsafe_data())
        )[].value

    def _unsafe_node(ref self) -> ref[self] _Cell[Self.T]:
        """Internal initialized node borrow, retaining this actual cell owner.
        """
        return Pointer[_Cell[Self.T], origin_of(self)](
            unsafe_from_address=Int(self._unsafe_cell._unsafe_data())
        )[]

    def into_inner(deinit self) -> Self.T:
        """Move T out and return its empty physical cell to its actual region.
        """
        var cell = self._unsafe_cell^.unsafe_take[_Cell[Self.T]]()
        return cell^.take()

    def with_value[B: Movable, F: def(Self.T) -> B](self, inspect: F) -> B:
        """Borrow synchronously; the callback is invoked here and never stored.
        """
        return inspect(self.value())


struct _Notice(Movable, UnsafeAuditedCapture):
    """Admitted notification custody, detached before native wake delivery."""

    var wake: Optional[_RunWake]
    var caller_wake: Optional[_RunWake]
    var probe: Optional[_InheritedCancellation]
    var masked: Bool
    var keep_wake: Bool
    var next: Optional[SharedSlot[Self]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Closed cancellation/readiness metadata. No application payload or
        # arbitrary callback is erased in this record.
        pass

    def __init__(out self):
        self.wake = None
        self.caller_wake = None
        self.probe = None
        self.masked = False
        self.keep_wake = False
        self.next = None

    def bind_readiness(mut self, context: RunContext) raises MemoryError:
        if case .some(ref incoming) = context._wake:
            if self.keep_wake:
                if self.caller_wake and self.caller_wake.value().same_channel(
                    incoming
                ):
                    return
                self.caller_wake = incoming.try_clone()
            else:
                if self.wake and self.wake.value().same_channel(incoming):
                    return
                self.wake = incoming.try_clone()


def _clone_memory(
    value: Optional[PreparedMemory],
) raises MemoryError -> Optional[PreparedMemory]:
    if value:
        return value.value().try_clone()
    return None


def _notify_notices(var chain: Optional[SharedSlot[_Notice]]):
    while chain:
        var owner = chain.take()
        var notice = owner._unsafe_mut_pointer()
        chain = notice[].next.take() if notice[].next else None
        var wake: Optional[_RunWake] = None
        if notice[].wake:
            wake = notice[].wake.take()
        # Readiness is independent of whether the caller observes wake-based
        # cancellation (protected cleanup contexts intentionally do not).
        var inherited_wake: Optional[_RunWake] = None
        if notice[].caller_wake:
            inherited_wake = notice[].caller_wake.take()
        notice[].probe = None
        # Reusable receivers may recycle this record once its detached alias
        # retires. Do not access the record after dropping that alias.
        _ = owner^
        if wake:
            wake.value().notify()
        if inherited_wake:
            inherited_wake.value().notify()


struct _Waiting[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.T]()

    var previous: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var next: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var item: Optional[ErasedLease]
    var queued: Bool
    var completed: Bool
    var failed: Bool
    var interrupted: Bool
    var interrupt_requested: Bool
    var notice: Optional[SharedSlot[_Notice]]
    var controls: Optional[PreparedMemory]

    def __init__(out self):
        self.previous = None
        self.next = None
        self.item = None
        self.queued = False
        self.completed = False
        self.failed = False
        self.interrupted = False
        self.interrupt_requested = False
        self.notice = None
        self.controls = None

    def is_interrupted(self) -> Bool:
        if self.interrupted or self.interrupt_requested:
            return True
        if self.notice:
            ref notice = self.notice.value().value()
            if not notice.masked and notice.probe:
                return notice.probe.value().requested()
        return False

    def bind_context(
        mut self, mut context: RunContext, controls: PreparedMemory
    ) raises MemoryError:
        guard case .some(ref owner) = self.notice else:
            raise MemoryError(MemoryError.InvalidLayout)
        var notice = owner._unsafe_mut_pointer()
        if notice[].probe:
            notice[].bind_readiness(context)
            return
        var captured = context.try_capture(controls)
        var probe = captured._retain_inherited_cancellation()
        var masked = captured.mask_depth != 0
        var wake: Optional[_RunWake] = None
        if captured._wake:
            wake = captured._wake.take()
        notice[].probe = probe^
        notice[].masked = masked
        if notice[].keep_wake:
            notice[].caller_wake = wake^
        else:
            notice[].wake = wake^


struct _State[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.T]()

    var gate: BlockingSpinLock
    var capacity: Int
    var count: Int
    var closed: Bool
    var head: Optional[ErasedLease]
    var tail: Optional[Pointer[_Cell[Self.T], MutUnsafeUntrackedOrigin]]
    var offers: Optional[Pointer[_Waiting[Self.T], MutUnsafeUntrackedOrigin]]
    var last_offer: Optional[Pointer[_Waiting[Self.T], MutUnsafeUntrackedOrigin]]
    var takers: Optional[Pointer[_Waiting[Self.T], MutUnsafeUntrackedOrigin]]
    var last_taker: Optional[Pointer[_Waiting[Self.T], MutUnsafeUntrackedOrigin]]
    var notices: Optional[SharedSlot[_Notice]]
    var discarded: Optional[ErasedLease]
    var shutdown_active: Bool

    def __init__(out self, capacity: Int):
        self.gate = BlockingSpinLock()
        self.capacity = capacity
        self.count = 0
        self.closed = False
        self.head = None
        self.tail = None
        self.offers = None
        self.last_offer = None
        self.takers = None
        self.last_taker = None
        self.notices = None
        self.discarded = None
        self.shutdown_active = False

    def __deinit__(deinit self):
        _retire[Self.T](self.head^)
        _retire[Self.T](self.discarded^)
        _notify_notices(self.notices^)


struct _Guard[T: Movable & Deinitable, origin: ImmOrigin]:
    var state: Pointer[_State[Self.T], MutUnsafeUntrackedOrigin]
    var owner: ImmPointer[SharedSlot[_State[Self.T]], Self.origin]
    var token: Int

    def __init__(
        out self,
        state: Pointer[_State[Self.T], MutUnsafeUntrackedOrigin],
        owner: ImmPointer[SharedSlot[_State[Self.T]], Self.origin],
    ):
        self.state = state
        self.owner = owner
        var marker = 0
        self.token = Int(Pointer(to=marker)) | 1
        state[].gate.lock(self.token)

    def __deinit__(deinit self):
        var notices: Optional[SharedSlot[_Notice]] = None
        var discarded: Optional[ErasedLease] = None
        if self.state[].notices:
            notices = self.state[].notices.take()
        if self.state[].discarded:
            discarded = self.state[].discarded.take()
        _ = self.state[].gate.unlock(self.token)
        _ = self.owner[]._unsafe_index
        _notify_notices(notices^)
        _retire[Self.T](discarded^)


def _waiting_requested[
    T: Movable & Deinitable, origin: MutOrigin
](waiter: Pointer[_Waiting[T], origin]) -> Bool:
    return waiter[].is_interrupted()


def _notify_waiter[
    T: Movable & Deinitable, origin: MutOrigin
](
    state: Pointer[_State[T], MutUnsafeUntrackedOrigin],
    waiter: Pointer[_Waiting[T], origin],
):
    if waiter[].notice:
        var notice = waiter[].notice.take()
        notice._unsafe_mut_pointer()[].next = (
            state[].notices.take() if state[].notices else None
        )
        state[].notices = notice^


def _unlink[
    T: Movable & Deinitable, origin: MutOrigin
](
    state: Pointer[_State[T], MutUnsafeUntrackedOrigin],
    waiter: Pointer[_Waiting[T], origin],
    offer: Bool,
):
    # SAFETY: caller holds the state gate and the operation retains waiter.
    if case .some(previous) = waiter[].previous:
        previous[].next = waiter[].next
    elif offer:
        state[].offers = waiter[].next
    else:
        state[].takers = waiter[].next
    if case .some(next_waiter) = waiter[].next:
        next_waiter[].previous = waiter[].previous
    elif offer:
        state[].last_offer = waiter[].previous
    else:
        state[].last_taker = waiter[].previous
    waiter[].previous = None
    waiter[].next = None
    waiter[].queued = False


def _enqueue[
    T: Movable & Deinitable, origin: MutOrigin
](
    state: Pointer[_State[T], MutUnsafeUntrackedOrigin],
    waiter: Pointer[_Waiting[T], origin],
    offer: Bool,
):
    var raw = Pointer[_Waiting[T], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(waiter)
    )
    var tail = state[].last_offer if offer else state[].last_taker
    waiter[].previous = tail
    waiter[].queued = True
    if case .some(previous) = tail:
        previous[].next = raw
    elif offer:
        state[].offers = raw
    else:
        state[].takers = raw
    if offer:
        state[].last_offer = raw
    else:
        state[].last_taker = raw


def _discard_waiting_item[
    T: Movable & Deinitable, origin: MutOrigin
](
    state: Pointer[_State[T], MutUnsafeUntrackedOrigin],
    waiter: Pointer[_Waiting[T], origin],
):
    if waiter[].item:
        var item = waiter[].item.take()
        item._unsafe_data().unsafe_bitcast[_Cell[T]]()[].next = (
            state[].discarded.take() if state[].discarded else None
        )
        state[].discarded = item^


def _prune_waiters[
    T: Movable & Deinitable
](state: Pointer[_State[T], MutUnsafeUntrackedOrigin], offer: Bool):
    while True:
        var first = state[].offers if offer else state[].takers
        if not first:
            return
        var waiter = first.value()
        if not _waiting_requested(waiter):
            return
        waiter[].interrupted = True
        waiter[].failed = True
        _unlink(state, waiter, offer)
        _discard_waiting_item(state, waiter)
        _notify_waiter(state, waiter)


def _buffer[
    T: Movable & Deinitable
](state: Pointer[_State[T], MutUnsafeUntrackedOrigin], var item: ErasedLease,):
    var pointer = item._unsafe_data().unsafe_bitcast[_Cell[T]]()
    if case .some(tail) = state[].tail:
        tail[].next = item^
    else:
        state[].head = item^
    state[].tail = pointer
    state[].count += 1


def _remove[
    T: Movable & Deinitable
](state: Pointer[_State[T], MutUnsafeUntrackedOrigin],) -> ErasedLease:
    var item = state[].head.take()
    var pointer = item._unsafe_data().unsafe_bitcast[_Cell[T]]()
    if pointer[].next:
        state[].head = pointer[].next.take()
    else:
        state[].tail = None
    state[].count -= 1
    return item^


def _promote[
    T: Movable & Deinitable
](state: Pointer[_State[T], MutUnsafeUntrackedOrigin]):
    if state[].closed or not _permits_buffer(state):
        return
    _prune_waiters(state, True)
    if case .some(offer) = state[].offers:
        var selected = offer
        _unlink(state, selected, True)
        _buffer(state, selected[].item.take())
        selected[].completed = True
        _notify_waiter(state, selected)


def _permits_buffer[
    T: Movable & Deinitable
](state: Pointer[_State[T], MutUnsafeUntrackedOrigin]) -> Bool:
    return state[].capacity < 0 or state[].count < state[].capacity


struct _QueueStateRegion:
    pass


struct _QueuePayloadRegion:
    pass


struct _QueueProducerRegion:
    pass


struct _QueueTakerRegion:
    pass


struct _QueueNotificationRegion:
    pass


struct _QueueControlRegion:
    pass


struct PreparedQueueCapacity(Copyable, Movable):
    """Payloads include escaped items; producer/taker limits are independent."""

    var payloads: Int
    var producers: Int
    var takers: Int

    def __init__(
        out self, payloads: Int, producers: Int, takers: Int
    ) raises MemoryError:
        if payloads < 0 or producers < 0 or takers < 0:
            raise MemoryError(MemoryError.InvalidRange)
        self.payloads = payloads
        self.producers = producers
        self.takers = takers


@fieldwise_init
struct PreparedQueueDemand(Copyable, Movable):
    """Physical selected-region bytes and Rust cleanup/diagnostic margins."""

    var region_bytes: Int
    var buffer_slots: Int
    var offer_panic_slots: Int
    var take_panic_slots: Int
    var shutdown_panic_slots: Int
    var shutdown_cleanup_buffers: Int


def _diagnostic_demand(
    logical: QueueCapacity, capacity: PreparedQueueCapacity, region_bytes: Int
) raises MemoryError -> PreparedQueueDemand:
    if capacity.payloads < 0 or capacity.producers < 0 or capacity.takers < 0:
        raise MemoryError(MemoryError.InvalidRange)
    var operations = _checked_add(capacity.producers, capacity.takers)
    # The Rust bound excludes an internal checked taker alias overflow.
    var aliases = _checked_add(
        _checked_add(
            _checked_mul(_checked_add(operations, 1), max(operations, 1)),
            _checked_mul(capacity.takers, 2),
        ),
        4,
    )
    if aliases >= Int.max:
        raise MemoryError(MemoryError.OwnerLimit)
    var buffer_slots = capacity.payloads
    if case .some(limit) = logical.limit():
        buffer_slots = min(buffer_slots, limit)
    var offer = _checked_add(_checked_mul(capacity.takers, 3), 4)
    var take = _checked_add(_checked_mul(capacity.producers, 4), 3)
    var shutdown = _checked_add(
        _checked_add(
            _checked_mul(capacity.producers, 4),
            _checked_mul(capacity.takers, 3),
        ),
        buffer_slots,
    )
    return PreparedQueueDemand(
        region_bytes, buffer_slots, offer, take, shutdown, 2
    )


struct PreparedQueue[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.T]()

    # Exact per-operation notification cells: 1 _Notice + 1 _WakeCell.
    comptime _NOTICES_PER_OPERATION: Int = 2
    # Exact per-operation cancellation-control cells in RunContext.try_capture:
    # 1 _CancellationState + 1 native _Forward + 1 external _Forward.
    comptime _CONTROLS_PER_OPERATION: Int = 3

    @staticmethod
    def demand(
        logical: QueueCapacity, capacity: PreparedQueueCapacity
    ) raises MemoryError -> PreparedQueueDemand:
        """Derive actual Mojo record backing and reference diagnostic margins.

        Payload links, waiter links and notification retirement are intrusive;
        no separate Rust-shaped index or panic scratch allocation is claimed.
        """
        var demand = _diagnostic_demand(logical, capacity, 0)
        var operations = _checked_add(capacity.producers, capacity.takers)
        var notices = _checked_mul(operations, Self._NOTICES_PER_OPERATION)
        var controls = _checked_mul(operations, Self._CONTROLS_PER_OPERATION)
        var notice_width = max(size_of[_Notice](), size_of[_WakeCell]())
        var control_width = max(
            size_of[_CancellationState](), size_of[_Forward]()
        )
        var total = Partition[_QueueStateRegion](
            1, size_of[_State[Self.T]]()
        ).storage_bytes()
        total = _checked_add(
            total,
            Partition[_QueuePayloadRegion](
                capacity.payloads, size_of[_Cell[Self.T]]()
            ).storage_bytes(),
        )
        total = _checked_add(
            total,
            Partition[_QueueProducerRegion](
                capacity.producers, size_of[_Waiting[Self.T]]()
            ).storage_bytes(),
        )
        total = _checked_add(
            total,
            Partition[_QueueTakerRegion](
                capacity.takers, size_of[_Waiting[Self.T]]()
            ).storage_bytes(),
        )
        total = _checked_add(
            total,
            Partition[_QueueNotificationRegion](
                notices, notice_width
            ).storage_bytes(),
        )
        total = _checked_add(
            total,
            Partition[_QueueControlRegion](
                controls, control_width
            ).storage_bytes(),
        )
        demand.region_bytes = total
        return demand^

    @staticmethod
    def prepare(
        memory: MemoryPlan,
        logical: QueueCapacity,
        capacity: PreparedQueueCapacity,
    ) raises MemoryError -> Self:
        """Retain exact independent queue regions carved from application memory.
        """
        _ = Self.demand(logical, capacity)
        var operations = _checked_add(capacity.producers, capacity.takers)
        var notice_width = max(size_of[_Notice](), size_of[_WakeCell]())
        var control_width = max(
            size_of[_CancellationState](), size_of[_Forward]()
        )
        var state = memory.partition(
            Partition[_QueueStateRegion](1, size_of[_State[Self.T]]())
        )
        var payloads = memory.partition(
            Partition[_QueuePayloadRegion](
                capacity.payloads, size_of[_Cell[Self.T]]()
            )
        )
        var producers = memory.partition(
            Partition[_QueueProducerRegion](
                capacity.producers, size_of[_Waiting[Self.T]]()
            )
        )
        var takers = memory.partition(
            Partition[_QueueTakerRegion](
                capacity.takers, size_of[_Waiting[Self.T]]()
            )
        )
        var notifications = memory.partition(
            Partition[_QueueNotificationRegion](
                _checked_mul(operations, Self._NOTICES_PER_OPERATION),
                notice_width,
            )
        )
        var controls = memory.partition(
            Partition[_QueueControlRegion](
                _checked_mul(operations, Self._CONTROLS_PER_OPERATION),
                control_width,
            )
        )
        var state_backing = state^._seal_backing()
        var payload_backing = payloads^._seal_backing()
        var result: Self
        try:
            result = Self(state_backing, payload_backing, logical)
        except refused:
            if case .some(error) = refused.memory:
                raise error.copy()
            raise MemoryError(MemoryError.InvalidLayout)
        result._unsafe_producers = producers^._seal_backing()
        result._unsafe_takers = takers^._seal_backing()
        result._unsafe_notifications = notifications^._seal_backing()
        result._unsafe_controls = controls^._seal_backing()
        return result^

    var _unsafe_state: SharedSlot[_State[Self.T]]
    var _unsafe_payloads: PreparedMemory
    var _unsafe_producers: Optional[PreparedMemory]
    var _unsafe_takers: Optional[PreparedMemory]
    var _unsafe_notifications: Optional[PreparedMemory]
    var _unsafe_controls: Optional[PreparedMemory]

    def __init__(
        out self,
        state_memory: PreparedMemory,
        payloads: PreparedMemory,
        capacity: BoundedQueueCapacity,
    ) raises QueueError:
        self._unsafe_producers = None
        self._unsafe_takers = None
        self._unsafe_notifications = None
        self._unsafe_controls = None
        try:
            self._unsafe_payloads = payloads.try_clone()
            self._unsafe_state = (
                state_memory.reserve[_State[Self.T]]()
                .initialize(_State[Self.T](capacity.value()))
                .share()
            )
        except error:
            raise QueueError(QueueError.memory_refused, error^)

    def __init__(
        out self,
        state_memory: PreparedMemory,
        payloads: PreparedMemory,
        capacity: QueueCapacity,
    ) raises QueueError:
        self._unsafe_producers = None
        self._unsafe_takers = None
        self._unsafe_notifications = None
        self._unsafe_controls = None
        try:
            self._unsafe_payloads = payloads.try_clone()
            self._unsafe_state = (
                state_memory.reserve[_State[Self.T]]()
                .initialize(_State[Self.T](capacity._unsafe_limit))
                .share()
            )
        except error:
            raise QueueError(QueueError.memory_refused, error^)

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State[Self.T]],
        var unsafe_payloads: PreparedMemory,
        var unsafe_producers: Optional[PreparedMemory] = None,
        var unsafe_takers: Optional[PreparedMemory] = None,
        var unsafe_notifications: Optional[PreparedMemory] = None,
        var unsafe_controls: Optional[PreparedMemory] = None,
    ):
        self._unsafe_state = unsafe_state^
        self._unsafe_payloads = unsafe_payloads^
        self._unsafe_producers = unsafe_producers^
        self._unsafe_takers = unsafe_takers^
        self._unsafe_notifications = unsafe_notifications^
        self._unsafe_controls = unsafe_controls^

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_state=self._unsafe_state.try_clone(),
            unsafe_payloads=self._unsafe_payloads.try_clone(),
            unsafe_producers=_clone_memory(self._unsafe_producers),
            unsafe_takers=_clone_memory(self._unsafe_takers),
            unsafe_notifications=_clone_memory(self._unsafe_notifications),
            unsafe_controls=_clone_memory(self._unsafe_controls),
        )

    def _choose_operations(
        self, fallback: PreparedMemory, offer: Bool
    ) raises MemoryError -> PreparedMemory:
        if offer and self._unsafe_producers:
            return self._unsafe_producers.value().try_clone()
        if not offer and self._unsafe_takers:
            return self._unsafe_takers.value().try_clone()
        return fallback.try_clone()

    def _reserve_waiter(
        self, operations: PreparedMemory, offer: Bool
    ) raises MemoryError -> SlotLease[_Waiting[Self.T]]:
        if offer and self._unsafe_producers:
            if not self._unsafe_producers.value().same_backing(operations):
                raise MemoryError(MemoryError.InvalidLayout)
        if not offer and self._unsafe_takers:
            if not self._unsafe_takers.value().same_backing(operations):
                raise MemoryError(MemoryError.InvalidLayout)
        var notices = (
            self._unsafe_notifications.value().try_clone() if self._unsafe_notifications else operations.try_clone()
        )
        var controls = (
            self._unsafe_controls.value().try_clone() if self._unsafe_controls else operations.try_clone()
        )
        var slot = operations.reserve[_Waiting[Self.T]]()
        var notice = notices.reserve[_Notice]().initialize(_Notice()).share()
        var record = _Waiting[Self.T]()
        record.notice = notice^
        record.controls = controls^
        return slot^.initialize(record^)

    def size_now(self) -> Int:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        var count = state[].count
        _ = lock
        return count

    def offer_factory(
        self, factory: def() thin -> Self.T, operations: PreparedMemory
    ) raises QueueError -> PreparedQueueOffer[Self.T]:
        """Physically reserve payload/control before accepting a cold factory.
        """
        try:
            var state = self._unsafe_state.try_clone()
            var payload = self._unsafe_payloads.reserve[_Cell[Self.T]]()
            var record = self._reserve_waiter(operations, True)
            return PreparedQueueOffer[Self.T](
                unsafe_state=state^,
                unsafe_payload=payload^,
                unsafe_record=record^,
                unsafe_factory=factory,
                unsafe_value=None,
            )
        except error:
            raise QueueError(QueueError.memory_refused, error^)

    def offer_value(
        self, var value: Self.T, operations: PreparedMemory
    ) raises QueueError -> PreparedQueueOffer[Self.T]:
        """Admit an already constructed move-only value without copying it."""
        try:
            var state = self._unsafe_state.try_clone()
            var payload = self._unsafe_payloads.reserve[_Cell[Self.T]]()
            var record = self._reserve_waiter(operations, True)
            return PreparedQueueOffer[Self.T](
                unsafe_state=state^,
                unsafe_payload=payload^,
                unsafe_record=record^,
                unsafe_factory=None,
                unsafe_value=value^,
            )
        except error:
            raise QueueError(QueueError.memory_refused, error^)

    def reserve_offer(
        self, operations: PreparedMemory
    ) raises QueueError -> PreparedQueueOfferReservation[Self.T]:
        """Reserve payload/control before taking ownership of an affine factory.
        """
        try:
            var state = self._unsafe_state.try_clone()
            var payload = self._unsafe_payloads.reserve[_Cell[Self.T]]()
            var record = self._reserve_waiter(operations, True)
            var base = PreparedQueueOffer[Self.T](
                unsafe_state=state^,
                unsafe_payload=payload^,
                unsafe_record=record^,
                unsafe_factory=None,
                unsafe_value=None,
            )
            return PreparedQueueOfferReservation[Self.T](unsafe_base=base^)
        except error:
            raise QueueError(QueueError.memory_refused, error^)

    def reserve_native_offer(
        self,
    ) raises MemoryError -> PreparedQueueOfferReservation[Self.T]:
        """Reserve the retained producer's complete backing before accepting F.
        """
        if not self._unsafe_producers:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        try:
            return self.reserve_offer(self._unsafe_producers.value())
        except error:
            if case .some(reason) = error.memory:
                raise reason.copy()
            raise MemoryError(MemoryError.UnsupportedRunContract)

    def offer_with[
        F: def() -> Self.T
    ](
        self,
        var factory: F,
        operations: PreparedMemory,
    ) raises QueueError -> PreparedQueueCapturedOffer[Self.T, F]:
        """Admit an owned FnOnce factory, including move-only captures.

        Direct borrowed closure fields are rejected before storage. Pointers
        hidden in opaque owned containers still need separate origin evidence.
        """
        require_owned_capture[F]()
        var admission = self.reserve_offer(operations)
        return admission^.start(factory^)

    def offer_native[
        F: def() -> Self.T
    ](
        self, var factory: F, operations: PreparedMemory
    ) raises QueueOfferRejection[F] -> PreparedQueueCapturedOffer[Self.T, F]:
        """Return the original uninvoked factory with physical admission refusal.
        """
        require_owned_capture[F]()
        var admission: PreparedQueueOfferReservation[Self.T]
        try:
            admission = self.reserve_offer(operations)
        except error:
            raise QueueOfferRejection[F](error^, factory^)
        return admission^.start(factory^)

    def offer_native[
        F: def() -> Self.T
    ](self, var factory: F) raises QueueOfferRejection[
        F
    ] -> PreparedQueueCapturedOffer[Self.T, F]:
        if not self._unsafe_producers:
            raise QueueOfferRejection[F](
                QueueError(
                    QueueError.memory_refused,
                    MemoryError(MemoryError.MissingRuntimeStorage),
                ),
                factory^,
            )
        return self.offer_native(factory^, self._unsafe_producers.value())

    def offer_with_context[
        F: def() -> Self.T
    ](
        self,
        mut context: RunContext,
        var factory: F,
        operations: PreparedMemory,
    ) raises QueueOfferRejection[F] -> PreparedQueueCapturedOffer[Self.T, F]:
        """Admit queue and cancellation owners before accepting a factory."""
        require_owned_capture[F]()
        var admission: PreparedQueueOfferReservation[Self.T]
        try:
            admission = self.reserve_offer(operations)
        except error:
            raise QueueOfferRejection[F](error^, factory^)
        try:
            admission._unsafe_base._bind_context(context)
        except error:
            raise QueueOfferRejection[F](
                QueueError(QueueError.memory_refused, error^), factory^
            )
        return admission^.start(factory^)

    def offer_try_with_context[
        F: def() raises Defect -> Self.T
    ](
        self,
        mut context: RunContext,
        var factory: F,
        operations: PreparedMemory,
    ) raises QueueOfferRejection[F] -> PreparedQueueTryCapturedOffer[Self.T, F]:
        """Admit before accepting a factory whose typed failure is a defect."""
        require_owned_capture[F]()
        var admission: PreparedQueueOfferReservation[Self.T]
        try:
            admission = self.reserve_offer(operations)
        except error:
            raise QueueOfferRejection[F](error^, factory^)
        try:
            admission._unsafe_base._bind_context(context)
        except error:
            raise QueueOfferRejection[F](
                QueueError(QueueError.memory_refused, error^), factory^
            )
        return PreparedQueueTryCapturedOffer[Self.T, F](
            unsafe_base=admission^._into_base(), factory=factory^
        )

    def take(
        self, operations: PreparedMemory
    ) raises QueueError -> PreparedQueueTake[Self.T]:
        try:
            var state = self._unsafe_state.try_clone()
            var record = self._reserve_waiter(operations, False)
            return PreparedQueueTake[Self.T](
                unsafe_state=state^, unsafe_record=record^
            )
        except error:
            raise QueueError(QueueError.memory_refused, error^)

    def take_with_context(
        self, mut context: RunContext, operations: PreparedMemory
    ) raises QueueError -> PreparedQueueTake[Self.T]:
        """Admit and retain the selected context before publishing a take."""
        var operation = self.take(operations)
        try:
            operation._bind_context(context)
        except error:
            raise QueueError(QueueError.memory_refused, error^)
        return operation^

    def take_with_context(
        self, mut context: RunContext
    ) raises QueueError -> PreparedQueueTake[Self.T]:
        """Use this queue's retained native taker and control capabilities."""
        if not self._unsafe_takers:
            raise QueueError(
                QueueError.memory_refused,
                MemoryError(MemoryError.MissingRuntimeStorage),
            )
        return self.take_with_context(context, self._unsafe_takers.value())

    def take_native(self) raises MemoryError -> PreparedQueueTake[Self.T]:
        """Admit from the queue's retained native taker capability."""
        if not self._unsafe_takers:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        try:
            return self.take(self._unsafe_takers.value())
        except error:
            if case .some(reason) = error.memory:
                raise reason.copy()
            raise MemoryError(MemoryError.UnsupportedRunContract)

    def try_take_now(self) -> Optional[PreparedQueueItem[Self.T]]:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        _prune_waiters(state, True)
        _prune_waiters(state, False)
        if state[].takers:
            return None
        if state[].head:
            var item = _remove(state)
            _promote(state)
            _ = lock
            return PreparedQueueItem[Self.T](unsafe_cell=item^)
        if case .some(offer) = state[].offers:
            var selected = offer
            _unlink(state, selected, True)
            var item = selected[].item.take()
            selected[].completed = True
            _ = lock
            return PreparedQueueItem[Self.T](unsafe_cell=item^)
        return None

    def try_replace_oldest_now(self, var value: Self.T) -> Optional[Self.T]:
        """Replace and rotate an existing cell without acquiring more backing.

        The returned payload retires in the caller, after its enclosing gate
        is released. If no cell is available the input retires without insertion.
        """
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        if state[].closed or state[].takers or not state[].head:
            _ = lock^
            _ = value^
            return None
        var cell = _remove(state)
        var pointer = cell._unsafe_data().unsafe_bitcast[_Cell[Self.T]]()
        # The gate exclusively owns this detached initialized cell. Replace
        # its payload without running application destruction under the gate.
        var prior = Pointer(to=pointer[].value).unsafe_take_pointee()
        Pointer(to=pointer[].value).unsafe_write(value^)
        _buffer(state, cell^)
        _ = lock^
        return Optional[Self.T](value=prior^)

    def shutdown_now(self, mode: QueueShutdown):
        """Nonraising close; a competing active shutdown leaves state unchanged.

        Use shutdown_checked to observe Busy. Drain retains committed values.
        """
        _ = self._shutdown_body(mode)

    def shutdown_ordinary_now(self, mode: QueueShutdown):
        """Close ordinary aliases independently; concurrent Discard still drains.
        """
        _ = self._shutdown_body(mode, ordinary=True)

    def shutdown_checked(
        self, mode: QueueShutdown
    ) raises MemoryError -> Exit[NoneType, QueueError]:
        """Settle notifications and destruction, or report Busy before mutation.
        """
        if not self._shutdown_body(mode):
            raise MemoryError(MemoryError.Busy)
        return Exit[NoneType, QueueError].success(None)

    def rearm_quiescent(mut self) raises MemoryError:
        """Reopen a sole closed, drained root; escaped item owners keep their cells.
        """
        if not self._unsafe_state.is_unique():
            raise MemoryError(MemoryError.Busy)
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        if (
            not state[].closed
            or state[].head
            or state[].count != 0
            or state[].offers
            or state[].takers
            or state[].notices
            or state[].discarded
            or state[].shutdown_active
        ):
            _ = lock^
            raise MemoryError(MemoryError.Busy)
        state[].closed = False
        _ = lock^

    def _shutdown_body(
        self, mode: QueueShutdown, *, ordinary: Bool = False
    ) -> Bool:
        """Retire each detached chain; prepared shutdowns additionally serialize.
        """
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        if state[].closed and (not mode.discard_buffer or not state[].head):
            return True
        if not ordinary:
            if state[].shutdown_active:
                return False
            state[].shutdown_active = True
        state[].closed = True
        var discarded: Optional[ErasedLease] = None
        if mode.discard_buffer:
            if state[].head:
                discarded = state[].head.take()
            state[].tail = None
            state[].count = 0
        while state[].offers:
            var offer = state[].offers.value()
            offer[].interrupted = _waiting_requested(offer)
            _unlink(state, offer, True)
            if offer[].item:
                var item = offer[].item.take()
                item._unsafe_data().unsafe_bitcast[_Cell[Self.T]]()[].next = (
                    discarded^
                )
                discarded = item^
            offer[].failed = True
            _notify_waiter(state, offer)
        while state[].takers:
            var taker = state[].takers.value()
            taker[].interrupted = _waiting_requested(taker)
            _unlink(state, taker, False)
            taker[].failed = True
            _notify_waiter(state, taker)
        _ = lock^
        _retire[Self.T](discarded^)
        if not ordinary:
            var settled = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
            state[].shutdown_active = False
            _ = settled^
        _ = self._unsafe_state
        return True


struct PreparedQueueOffer[T: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    def await_in(
        mut self, memory: PreparedMemory
    ) -> _QueueAwait[Self, origin_of(self)]:
        """Borrow this operation with explicitly admitted native readiness."""
        return _QueueAwait[Self, origin_of(self)].prepare[_queue_native_error](
            Pointer(to=self), memory
        )

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.T]()

    comptime A = NoneType
    comptime E = QueueError
    var _unsafe_state: SharedSlot[_State[Self.T]]
    var _unsafe_payload: Optional[Reservation[_Cell[Self.T]]]
    var _unsafe_record: Optional[SlotLease[_Waiting[Self.T]]]
    var _unsafe_factory: Optional[def() thin -> Self.T]
    var _unsafe_value: Optional[Self.T]
    var _unsafe_started: Bool
    var _unsafe_done: Bool

    var _unsafe_interrupted: Bool

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State[Self.T]],
        var unsafe_payload: Reservation[_Cell[Self.T]],
        var unsafe_record: SlotLease[_Waiting[Self.T]],
        unsafe_factory: Optional[def() thin -> Self.T],
        var unsafe_value: Optional[Self.T],
    ):
        self._unsafe_state = unsafe_state^
        self._unsafe_payload = unsafe_payload^
        self._unsafe_record = unsafe_record^
        self._unsafe_factory = unsafe_factory
        self._unsafe_value = unsafe_value^
        self._unsafe_started = False
        self._unsafe_done = False
        self._unsafe_interrupted = False

    def _closed(self) -> Bool:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        var closed = state[].closed
        _ = lock
        return closed

    def _bind_context(mut self, mut context: RunContext) raises MemoryError:
        if self._closed():
            return
        if self._unsafe_record:
            var state = self._unsafe_state._unsafe_mut_pointer()
            var record = Pointer(to=self._unsafe_record.value().value())
            var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
            if record[].completed or record[].failed:
                return
            if not record[].notice:
                raise MemoryError(MemoryError.InvalidLayout)
            var notice = record[].notice.value()._unsafe_mut_pointer()
            if notice[].probe:
                notice[].bind_readiness(context)
                return
            _ = lock^
            # Initial capture is unpublished; late readiness refresh is gated.
            guard case .some(ref selected) = record[].controls else:
                raise MemoryError(MemoryError.InvalidLayout)
            var controls = selected.try_clone()
            record[].bind_context(context, controls)

    def _retire_terminal(mut self):
        """Unlink before releasing control; retire payloads outside the gate."""
        if self._unsafe_record:
            var state = self._unsafe_state._unsafe_mut_pointer()
            var record = Pointer(to=self._unsafe_record.value().value())
            var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
            if record[].queued:
                _unlink(state, record, True)
            _ = lock^
        self._unsafe_done = True
        self._unsafe_record = None
        self._unsafe_payload = None
        self._unsafe_value = None
        self._unsafe_factory = None

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, QueueError]]:
        if self._unsafe_done:
            return None
        var state = self._unsafe_state._unsafe_mut_pointer()
        if not self._unsafe_started:
            if context.interrupted() or self._unsafe_interrupted:
                self._unsafe_done = True
                self._unsafe_payload = None
                self._unsafe_value = None
                self._unsafe_record = None
                return Outcome[NoneType, QueueError].failure(self.cancelled())
            try:
                self._bind_context(context)
            except error:
                self._unsafe_done = True
                self._unsafe_payload = None
                self._unsafe_value = None
                self._unsafe_record = None
                return Outcome[NoneType, QueueError].failure(
                    QueueError(QueueError.memory_refused, error^)
                )
            var record = Pointer(to=self._unsafe_record.value().value())
            if record[].is_interrupted():
                self._unsafe_done = True
                self._unsafe_payload = None
                self._unsafe_value = None
                self._unsafe_record = None
                return Outcome[NoneType, QueueError].failure(self.cancelled())
            if self._closed():
                self._unsafe_done = True
                self._unsafe_payload = None
                self._unsafe_value = None
                self._unsafe_factory = None
                self._unsafe_record = None
                return Outcome[NoneType, QueueError].failure(
                    _error(QueueError.shutdown)
                )
            var value: Self.T
            if self._unsafe_value:
                value = self._unsafe_value.take()
            else:
                value = self._unsafe_factory.value()()
            self._unsafe_factory = None
            var payload = self._unsafe_payload.take()
            record[].item = (
                payload^.initialize(_Cell[Self.T](value^, None)).erase()
            )
            self._unsafe_started = True
            var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
            if _waiting_requested(record):
                record[].interrupted = True
                record[].failed = True
            elif not state[].closed:
                _prune_waiters(state, False)
                if case .some(taker) = state[].takers:
                    var selected = taker
                    _unlink(state, selected, False)
                    selected[].item = record[].item.take()
                    selected[].completed = True
                    _notify_waiter(state, selected)
                    record[].completed = True
                elif not state[].offers and _permits_buffer(state):
                    _buffer(state, record[].item.take())
                    record[].completed = True
                else:
                    _enqueue(state, record, True)
            else:
                record[].failed = True
            if record[].completed:
                _ = lock^
                self._unsafe_done = True
                self._unsafe_record = None
                return Outcome[NoneType, QueueError].success(None)
            if record[].failed or (
                context.interrupted()
                or self._unsafe_interrupted
                or record[].is_interrupted()
            ):
                var failed = record[].failed
                var interrupted = record[].interrupted
                if record[].queued:
                    _unlink(state, record, True)
                _ = lock^
                self._unsafe_done = True
                self._unsafe_record = None
                return Outcome[NoneType, QueueError].failure(
                    self.cancelled() if interrupted
                    or not failed else _error(QueueError.shutdown)
                )
            _ = lock^
            return None
        var record = Pointer(to=self._unsafe_record.value().value())
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        if record[].completed:
            _ = lock^
            self._unsafe_done = True
            self._unsafe_record = None
            return Outcome[NoneType, QueueError].success(None)
        if record[].failed or (
            context.interrupted()
            or self._unsafe_interrupted
            or record[].is_interrupted()
        ):
            var failed = record[].failed
            var interrupted = record[].interrupted
            if record[].queued:
                _unlink(state, record, True)
            _ = lock^
            self._unsafe_done = True
            self._unsafe_record = None
            return Outcome[NoneType, QueueError].failure(
                self.cancelled() if interrupted
                or not failed else _error(QueueError.shutdown)
            )
        _ = lock^
        return None

    def request_interrupt(mut self):
        self._unsafe_interrupted = True
        if self._unsafe_record:
            var state = self._unsafe_state._unsafe_mut_pointer()
            var record = Pointer(to=self._unsafe_record.value().value())
            var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
            record[].interrupt_requested = True
            if record[].queued:
                _notify_waiter(state, record)
            _ = lock^

    def cancelled(self) -> QueueError:
        return _error(QueueError.interrupted)

    def driver_lost(self) -> QueueError:
        return _error(QueueError.driver_lost)

    def __deinit__(deinit self):
        if self._unsafe_record:
            var state = self._unsafe_state._unsafe_mut_pointer()
            var record = Pointer(to=self._unsafe_record.value().value())
            var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
            if record[].queued:
                _unlink(state, record, True)
            _ = lock


struct PreparedQueueTake[T: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    def await_in(
        mut self, memory: PreparedMemory
    ) -> _QueueAwait[Self, origin_of(self)]:
        """Borrow this operation with explicitly admitted native readiness."""
        return _QueueAwait[Self, origin_of(self)].prepare[_queue_native_error](
            Pointer(to=self), memory
        )

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.T]()

    comptime A = PreparedQueueItem[Self.T]
    comptime E = QueueError
    var _unsafe_state: SharedSlot[_State[Self.T]]
    var _unsafe_record: Optional[SlotLease[_Waiting[Self.T]]]
    var _unsafe_done: Bool

    var _unsafe_interrupted: Bool
    var _unsafe_reusable: Bool

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State[Self.T]],
        var unsafe_record: SlotLease[_Waiting[Self.T]],
    ):
        self._unsafe_state = unsafe_state^
        self._unsafe_record = unsafe_record^
        self._unsafe_done = False
        self._unsafe_interrupted = False
        self._unsafe_reusable = False

    def _unsafe_finish(mut self):
        self._unsafe_done = True
        if not self._unsafe_reusable:
            self._unsafe_record = None

    def _unsafe_rearm(
        mut self, notice: SharedSlot[_Notice]
    ) raises MemoryError -> Bool:
        """Reuse admitted receiver control after old notification aliases retire.
        """
        if (
            not self._unsafe_reusable
            or not self._unsafe_done
            or not self._unsafe_record
        ):
            raise MemoryError(MemoryError.Busy)
        var state = self._unsafe_state._unsafe_mut_pointer()
        var record = Pointer(to=self._unsafe_record.value().value())
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        if record[].queued or record[].item:
            _ = lock^
            raise MemoryError(MemoryError.Busy)
        if not record[].notice:
            # The old dispatcher drops its chain alias before notifying the
            # receiver. It never touches this Notice after that final wake.
            if not notice.is_unique():
                _ = lock^
                return False
            record[].notice = notice.try_clone()
        record[].completed = False
        record[].failed = False
        record[].interrupted = False
        record[].interrupt_requested = False
        var retained_notice = record[].notice.value()._unsafe_mut_pointer()
        retained_notice[].probe = None
        retained_notice[].caller_wake = None
        retained_notice[].masked = False
        self._unsafe_done = False
        self._unsafe_interrupted = False
        _ = lock^
        return True

    def _bind_context(mut self, mut context: RunContext) raises MemoryError:
        if self._unsafe_record:
            var record = Pointer(to=self._unsafe_record.value().value())
            var state = self._unsafe_state._unsafe_mut_pointer()
            var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
            if record[].completed or record[].failed:
                return
            if record[].queued:
                if record[].notice:
                    var current = record[].notice.value()._unsafe_mut_pointer()
                    current[].bind_readiness(context)
                return
            _ = lock^
            if not record[].notice:
                if record[].completed or record[].failed:
                    return
                raise MemoryError(MemoryError.InvalidLayout)
            var notice = record[].notice.value()._unsafe_mut_pointer()
            if notice[].probe:
                notice[].bind_readiness(context)
                return
            guard case .some(ref selected) = record[].controls else:
                raise MemoryError(MemoryError.InvalidLayout)
            var controls = selected.try_clone()
            record[].bind_context(context, controls)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, QueueError]]:
        if self._unsafe_done:
            return None
        var state = self._unsafe_state._unsafe_mut_pointer()
        if not context.interrupted() and not self._unsafe_interrupted:
            try:
                self._bind_context(context)
            except error:
                var waiting = Pointer(to=self._unsafe_record.value().value())
                var retirement = _Guard(
                    state, Pointer(to=self._unsafe_state).as_imm()
                )
                if waiting[].queued:
                    _unlink(state, waiting, False)
                _ = retirement^
                self._unsafe_finish()
                return Outcome[Self.A, QueueError].failure(
                    QueueError(QueueError.memory_refused, error^)
                )
        var record = Pointer(to=self._unsafe_record.value().value())
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        if record[].completed:
            var item = record[].item.take()
            _ = lock^
            self._unsafe_finish()
            return Outcome[Self.A, QueueError].success(
                PreparedQueueItem[Self.T](unsafe_cell=item^)
            )
        if record[].failed or (
            context.interrupted()
            or self._unsafe_interrupted
            or record[].is_interrupted()
        ):
            var failed = record[].failed
            var interrupted = record[].interrupted
            if record[].queued:
                _unlink(state, record, False)
            _ = lock^
            self._unsafe_finish()
            return Outcome[Self.A, QueueError].failure(
                self.cancelled() if interrupted
                or not failed else _error(QueueError.shutdown)
            )
        if not record[].queued:
            _prune_waiters(state, True)
            _prune_waiters(state, False)
            if state[].head and not state[].takers:
                var item = _remove(state)
                _promote(state)
                _ = lock^
                self._unsafe_finish()
                return Outcome[Self.A, QueueError].success(
                    PreparedQueueItem[Self.T](unsafe_cell=item^)
                )
            if state[].offers and not state[].takers:
                var offer = state[].offers.value()
                _unlink(state, offer, True)
                var item = offer[].item.take()
                offer[].completed = True
                _notify_waiter(state, offer)
                _ = lock^
                self._unsafe_finish()
                return Outcome[Self.A, QueueError].success(
                    PreparedQueueItem[Self.T](unsafe_cell=item^)
                )
            if state[].closed:
                _ = lock^
                self._unsafe_finish()
                return Outcome[Self.A, QueueError].failure(
                    _error(QueueError.shutdown)
                )
            _enqueue(state, record, False)
        _ = lock^
        return None

    def request_interrupt(mut self):
        self._unsafe_interrupted = True
        if self._unsafe_record:
            var state = self._unsafe_state._unsafe_mut_pointer()
            var record = Pointer(to=self._unsafe_record.value().value())
            var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
            record[].interrupt_requested = True
            if record[].queued:
                _notify_waiter(state, record)
            _ = lock^

    def cancelled(self) -> QueueError:
        return _error(QueueError.interrupted)

    def driver_lost(self) -> QueueError:
        return _error(QueueError.driver_lost)

    def __deinit__(deinit self):
        if self._unsafe_record:
            var state = self._unsafe_state._unsafe_mut_pointer()
            var record = Pointer(to=self._unsafe_record.value().value())
            var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
            if record[].queued:
                _unlink(state, record, False)
            _ = lock


from ...core.computation import Effect, EffectConstruction, Exit, HasMemory
from ...core.outcome import (
    FailureReason,
    Refusal,
    ProviderFailure,
    LibraryDefect,
)
from std.builtin.rebind import rebind_var


def _queue_reason(var error: QueueError) -> FailureReason[QueueError]:
    """Keep runtime refusal/interruption distinct from expected queue shutdown.
    """
    if error.code == QueueError.interrupted:
        return FailureReason[QueueError].interrupted()
    if error.code == QueueError.driver_lost:
        return FailureReason[QueueError].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )
    if error.code == QueueError.consumed:
        return FailureReason[QueueError].defected(
            Defect.library(LibraryDefect.QueueOfferConsumed)
        )
    if error.code == QueueError.memory_refused:
        if case .some(reason) = error.memory:
            return FailureReason[QueueError].refused(
                Refusal.from_memory(reason)
            )
        return FailureReason[QueueError].defected(
            Defect(QueueError.memory_refused, "missing queue admission reason")
        )
    return FailureReason[QueueError].expected(error^)


struct QueueReasonOperation[Op: PendingOperation](
    ComposedOperation, UnsafeAuditedCapture
):
    """Translate one queue operation to the unclassified runtime boundary."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.Op]()

    comptime A = Self.Op.A
    comptime E = FailureReason[QueueError]
    var _unsafe_operation: Optional[Self.Op]
    var _unsafe_admission: Optional[QueueError]
    var _unsafe_done: Bool

    def __init__(out self, var operation: Self.Op):
        comptime assert (
            Self.Op.E == QueueError
        ), "queue operation must preserve QueueError"
        self._unsafe_operation = operation^
        self._unsafe_admission = None
        self._unsafe_done = False

    def __init__(out self, var refusal: QueueError):
        comptime assert (
            Self.Op.E == QueueError
        ), "queue operation must preserve QueueError"
        self._unsafe_operation = None
        self._unsafe_admission = refusal^
        self._unsafe_done = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._unsafe_done:
            return None
        if self._unsafe_admission:
            self._unsafe_done = True
            return Outcome[Self.A, Self.E].failure(
                _queue_reason(self._unsafe_admission.take())
            )
        if case .some(ref operation) = self._unsafe_operation:
            var polled = _poll_operation(operation, context)
            if case .some(var ready) = polled^:
                self._unsafe_done = True
                try:
                    return Outcome[Self.A, Self.E].success(ready^.take())
                except error:
                    # Constructor checks Op.E; the associated alias remains
                    # unresolved in this generic method on the pinned compiler.
                    return Outcome[Self.A, Self.E].failure(
                        _queue_reason(rebind_var[QueueError](error^))
                    )
        return None

    def cancelled(self) -> Self.E:
        return FailureReason[QueueError].interrupted()

    def request_interrupt(mut self):
        if case .some(ref operation) = self._unsafe_operation:
            operation.request_interrupt()

    def driver_lost(self) -> Self.E:
        return FailureReason[QueueError].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


trait HasQueue(HasMemory):
    """R selects this run's queue and its physical operation admission region.
    """

    comptime Item: Movable & Deinitable

    def queue(ref self) -> ref[self] PreparedQueue[Self.Item]:
        ...

    def queue_operations(ref self) -> ref[self] PreparedMemory:
        ...


@fieldwise_init
struct _OfferFactory[R: HasQueue](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.R.Item]()

    var factory: def() thin -> Self.R.Item

    @staticmethod
    def make(
        capture: Self, mut env: Self.R, context: RunContext
    ) raises MemoryError -> QueueReasonOperation[
        PreparedQueueOffer[Self.R.Item]
    ]:
        var fallback = context.work_memory(env.queue_operations())
        var operations = env.queue()._choose_operations(fallback, True)
        try:
            var operation = env.queue().offer_factory(
                capture.factory, operations
            )
            return QueueReasonOperation[PreparedQueueOffer[Self.R.Item]](
                operation^
            )
        except error:
            return QueueReasonOperation[PreparedQueueOffer[Self.R.Item]](error^)


struct _TakeFactory[R: HasQueue](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.R.Item]()

    def __init__(out self):
        pass

    @staticmethod
    def make(
        capture: Self, mut env: Self.R, context: RunContext
    ) raises MemoryError -> QueueReasonOperation[
        PreparedQueueTake[Self.R.Item]
    ]:
        _ = capture
        var fallback = context.work_memory(env.queue_operations())
        var operations = env.queue()._choose_operations(fallback, False)
        try:
            var operation = env.queue().take(operations)
            return QueueReasonOperation[PreparedQueueTake[Self.R.Item]](
                operation^
            )
        except error:
            return QueueReasonOperation[PreparedQueueTake[Self.R.Item]](error^)


def offer_effect[
    R: HasQueue, on_memory: def(MemoryError) thin -> QueueError
](
    factory: def() thin -> R.Item,
    mut storage: PreparedMemory,
) -> Effect[
    NoneType, QueueError, R
]:
    """Cold per-run queue admission through R; retain raw reasons until policy.

    `storage` admits reusable recipe nodes. R supplies invocation, queue payload
    and queue operation storage. The factory is capture-free and runs on first
    poll only after those admissions and the initial cancellation check.
    """
    return Effect[NoneType, QueueError, R].pending_reason_fallible[
        _OfferFactory[R],
        QueueReasonOperation[PreparedQueueOffer[R.Item]],
        _OfferFactory[R].make,
        on_memory,
    ](_OfferFactory[R](factory), storage)


def take_effect[
    R: HasQueue, on_memory: def(MemoryError) thin -> QueueError
](
    mut storage: PreparedMemory,
) -> Effect[
    PreparedQueueItem[R.Item], QueueError, R
]:
    """A cold reusable FIFO take resolving this invocation's queue from R."""
    return Effect[
        PreparedQueueItem[R.Item], QueueError, R
    ].pending_reason_fallible[
        _TakeFactory[R],
        QueueReasonOperation[PreparedQueueTake[R.Item]],
        _TakeFactory[R].make,
        on_memory,
    ](
        _TakeFactory[R](), storage
    )


struct PreparedQueueOfferReservation[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """One physically admitted, unstarted offer. Dropping returns both cells."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.T]()

    var _unsafe_base: PreparedQueueOffer[Self.T]

    def __init__(out self, *, var unsafe_base: PreparedQueueOffer[Self.T]):
        self._unsafe_base = unsafe_base^

    def _into_base(deinit self) -> PreparedQueueOffer[Self.T]:
        return self._unsafe_base^

    def start[
        F: def() -> Self.T
    ](deinit self, var factory: F) -> PreparedQueueCapturedOffer[Self.T, F]:
        require_owned_capture[F]()
        return PreparedQueueCapturedOffer[Self.T, F](
            unsafe_base=self._unsafe_base^, factory=factory^
        )


struct PreparedQueueCapturedOffer[T: Movable & Deinitable, F: def() -> T](
    ComposedOperation, UnsafeAuditedCapture
):
    """An affine factory retained until its first admitted, uncancelled poll."""

    def await_in(
        mut self, memory: PreparedMemory
    ) -> _QueueAwait[Self, origin_of(self)]:
        """Borrow this operation with explicitly admitted native readiness."""
        return _QueueAwait[Self, origin_of(self)].prepare[_queue_native_error](
            Pointer(to=self), memory
        )

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.T]()
        require_owned_capture[Self.F]()

    comptime A = NoneType
    comptime E = QueueError
    var _unsafe_base: PreparedQueueOffer[Self.T]
    var _unsafe_factory: Optional[Self.F]

    def __init__(
        out self,
        *,
        var unsafe_base: PreparedQueueOffer[Self.T],
        var factory: Self.F,
    ):
        """Unsafe base must be fresh, with neither value nor thin factory set.
        """
        require_owned_capture[Self.F]()
        self._unsafe_base = unsafe_base^
        self._unsafe_factory = factory^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, QueueError]]:
        if (
            not self._unsafe_base._unsafe_done
            and not self._unsafe_base._unsafe_interrupted
            and not context.interrupted()
        ):
            try:
                self._unsafe_base._bind_context(context)
            except error:
                self._unsafe_base._retire_terminal()
                self._unsafe_factory = None
                return Outcome[NoneType, QueueError].failure(
                    QueueError(QueueError.memory_refused, error^)
                )
        if self._unsafe_factory:
            if (
                context.interrupted()
                or self._unsafe_base._unsafe_record.value()
                .value()
                .is_interrupted()
                or self._unsafe_base._unsafe_interrupted
                or self._unsafe_base._closed()
            ):
                self._unsafe_factory = None
            else:
                var factory = self._unsafe_factory.take()
                self._unsafe_base._unsafe_value = factory()
        return _poll_operation(self._unsafe_base, context)

    def cancelled(self) -> QueueError:
        return self._unsafe_base.cancelled()

    def request_interrupt(mut self):
        self._unsafe_base.request_interrupt()

    def driver_lost(self) -> QueueError:
        return self._unsafe_base.driver_lost()


struct QueueOfferRejection[F: Movable & Deinitable](Movable):
    """Admission failure retaining the caller's original affine factory."""

    var _error: QueueError
    var _factory: Self.F

    def __init__(out self, var error: QueueError, var factory: Self.F):
        self._error = error^
        self._factory = factory^

    def into_parts(deinit self) -> Tuple[QueueError, Self.F]:
        return (self._error^, self._factory^)


struct PreparedQueueTryCapturedOffer[
    T: Movable & Deinitable, F: def() raises Defect -> T
](PendingOperation, UnsafeAuditedCapture):
    """One admitted fallible factory; preserve its defect in the full Exit."""

    comptime A = NoneType
    comptime E = FailureReason[QueueError]
    var _unsafe_base: PreparedQueueOffer[Self.T]
    var _unsafe_factory: Optional[Self.F]
    var _unsafe_done: Bool

    def await_in(
        mut self, memory: PreparedMemory
    ) -> _QueueAwait[Self, origin_of(self)]:
        """Borrow this operation with explicitly admitted native readiness."""
        return _QueueAwait[Self, origin_of(self)].prepare[_queue_native_reason](
            Pointer(to=self), memory
        )

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.F]()

    def __init__(
        out self,
        *,
        var unsafe_base: PreparedQueueOffer[Self.T],
        var factory: Self.F,
    ):
        # Caller admits base cancellation custody before transferring factory.
        require_owned_capture[Self.F]()
        self._unsafe_base = unsafe_base^
        self._unsafe_factory = factory^
        self._unsafe_done = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self._unsafe_done:
            return None
        if (
            not self._unsafe_base._unsafe_interrupted
            and not context.interrupted()
        ):
            try:
                self._unsafe_base._bind_context(context)
            except error:
                self._unsafe_done = True
                self._unsafe_base._retire_terminal()
                self._unsafe_factory = None
                return Outcome[NoneType, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(error))
                )
        if self._unsafe_factory:
            if (
                context.interrupted()
                or self._unsafe_base._unsafe_interrupted
                or self._unsafe_base._unsafe_record.value()
                .value()
                .is_interrupted()
                or self._unsafe_base._closed()
            ):
                self._unsafe_factory = None
            else:
                var factory = self._unsafe_factory.take()
                try:
                    self._unsafe_base._unsafe_value = factory()
                except defect:
                    self._unsafe_done = True
                    self._unsafe_base._retire_terminal()
                    return Outcome[NoneType, Self.E].failure(
                        Self.E.defected(defect^)
                    )
        var ready = self._unsafe_base.poll(context)
        if not ready:
            return None
        self._unsafe_done = True
        var result = ready.take()
        try:
            _ = result^.take()
            return Outcome[NoneType, Self.E].success(None)
        except error:
            return Outcome[NoneType, Self.E].failure(_queue_reason(error^))

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def request_interrupt(mut self):
        self._unsafe_base.request_interrupt()

    def driver_lost(self) -> Self.E:
        return _queue_reason(self._unsafe_base.driver_lost())


from std.atomic import Atomic


struct _FactoryClaim[F: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.F]()

    var claimed: Atomic[Int64]
    var factory: Optional[Self.F]

    def __init__(out self, var factory: Self.F):
        self.claimed = Atomic[Int64](0)
        self.factory = factory^


struct _DeferredClaimOffer[T: Movable & Deinitable, F: def() -> T](
    ComposedOperation, UnsafeAuditedCapture
):
    """Admit invocation controls before taking the shared affine factory."""

    comptime A = NoneType
    comptime E = QueueError
    var _owner: SharedSlot[_FactoryClaim[Self.F]]
    var _base: Optional[PreparedQueueOffer[Self.T]]
    var _operation: Optional[PreparedQueueCapturedOffer[Self.T, Self.F]]
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.F]()

    def __init__(
        out self,
        var owner: SharedSlot[_FactoryClaim[Self.F]],
        var admission: PreparedQueueOfferReservation[Self.T],
    ):
        self._owner = owner^
        self._base = admission^._into_base()
        self._operation = None
        self._done = False

    def _fail(mut self, var error: QueueError) -> Outcome[NoneType, QueueError]:
        self._done = True
        self._base = None
        self._operation = None
        return Outcome[NoneType, QueueError].failure(error^)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, QueueError]]:
        if self._done:
            return None
        if not self._operation:
            if context.interrupted() or self._base.value()._unsafe_interrupted:
                return self._fail(_error(QueueError.interrupted))
            try:
                self._base.value()._bind_context(context)
            except error:
                return self._fail(QueueError(QueueError.memory_refused, error^))
            if (
                context.interrupted()
                or self._base.value()._unsafe_interrupted
                or self._base.value()
                ._unsafe_record.value()
                .value()
                .is_interrupted()
            ):
                return self._fail(_error(QueueError.interrupted))
            var pointer = self._owner._unsafe_mut_pointer()
            var expected = Int64(0)
            if not pointer[].claimed.compare_exchange(expected, Int64(1)):
                return self._fail(_error(QueueError.consumed))
            if not pointer[].factory:
                return self._fail(
                    QueueError(
                        QueueError.memory_refused,
                        MemoryError(MemoryError.InvalidLayout),
                    )
                )
            var factory = pointer[].factory.take()
            _ = self._owner.value().claimed.load()
            var base = self._base.take()
            self._operation = PreparedQueueCapturedOffer[Self.T, Self.F](
                unsafe_base=base^, factory=factory^
            )
        var ready = _poll_operation(self._operation.value(), context)
        if ready:
            self._done = True
            self._operation = None
        return ready^

    def cancelled(self) -> QueueError:
        return _error(QueueError.interrupted)

    def request_interrupt(mut self):
        if self._base:
            self._base.value().request_interrupt()
        if self._operation:
            self._operation.value().request_interrupt()

    def driver_lost(self) -> QueueError:
        return _error(QueueError.driver_lost)


@fieldwise_init
struct _CapturedOfferFactory[R: HasQueue, F: def() -> R.Item](
    Movable, UnsafeAuditedCapture
):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Unsafe audit: selected owners retain internal links/control; check
        # application payloads before those owned records cross erasure.
        require_owned_capture[Self.R.Item]()
        require_owned_capture[Self.F]()

    var owner: SharedSlot[_FactoryClaim[Self.F]]

    @staticmethod
    def make(
        capture: Self, mut env: Self.R, context: RunContext
    ) raises MemoryError -> QueueReasonOperation[
        _DeferredClaimOffer[Self.R.Item, Self.F]
    ]:
        # Queue records and all per-poll controls precede the affine claim.
        var fallback = context.work_memory(env.queue_operations())
        var operations = env.queue()._choose_operations(fallback, True)
        var admission: PreparedQueueOfferReservation[Self.R.Item]
        try:
            admission = env.queue().reserve_offer(operations)
        except error:
            return QueueReasonOperation[
                _DeferredClaimOffer[Self.R.Item, Self.F]
            ](error^)
        var owner = capture.owner.try_clone()
        return QueueReasonOperation[_DeferredClaimOffer[Self.R.Item, Self.F]](
            _DeferredClaimOffer[Self.R.Item, Self.F](owner^, admission^)
        )


def offer_captured_effect[
    R: HasQueue,
    on_memory: def(MemoryError) thin -> QueueError,
    F: def() -> R.Item,
](var factory: F, mut storage: PreparedMemory) -> Effect[
    NoneType, QueueError, R
]:
    """Own one factory, claiming it after each run's physical queue admission.

    A pre-claim refusal retains the factory for retry. Once claimed, another
    invocation reports the QueueOfferConsumed defect (1001). Direct
    borrowed captures are rejected; opaque nested pointee origins remain an
    explicit limitation of the shared capture check.
    """
    require_owned_capture[F]()
    try:
        var owner = (
            storage.reserve[_FactoryClaim[F]]()
            .initialize(_FactoryClaim[F](factory^))
            .share()
        )
        return Effect[NoneType, QueueError, R].pending_reason_fallible[
            _CapturedOfferFactory[R, F],
            QueueReasonOperation[_DeferredClaimOffer[R.Item, F]],
            _CapturedOfferFactory[R, F].make,
            on_memory,
        ](_CapturedOfferFactory[R, F](owner^), storage)
    except error:
        return Effect[NoneType, QueueError, R].refused(error^, on_memory)


# Runtime-selected construction variants share the same operation factories.
def offer_effect[
    R: HasQueue
](
    factory: def() thin -> R.Item,
    construction: EffectConstruction[QueueError, R],
) -> Effect[NoneType, QueueError, R]:
    return Effect[NoneType, QueueError, R].pending_reason_with_storage[
        _OfferFactory[R],
        QueueReasonOperation[PreparedQueueOffer[R.Item]],
        _OfferFactory[R].make,
    ](construction, _OfferFactory[R](factory))


def take_effect[
    R: HasQueue
](
    construction: EffectConstruction[QueueError, R],
) -> Effect[
    PreparedQueueItem[R.Item], QueueError, R
]:
    return Effect[
        PreparedQueueItem[R.Item], QueueError, R
    ].pending_reason_with_storage[
        _TakeFactory[R],
        QueueReasonOperation[PreparedQueueTake[R.Item]],
        _TakeFactory[R].make,
    ](
        construction, _TakeFactory[R]()
    )


def offer_captured_effect[
    R: HasQueue, F: def() -> R.Item
](
    var factory: F,
    construction: EffectConstruction[QueueError, R],
) -> Effect[
    NoneType, QueueError, R
]:
    require_owned_capture[F]()
    try:
        var owner = (
            construction.memory()
            .reserve[_FactoryClaim[F]]()
            .initialize(_FactoryClaim[F](factory^))
            .share()
        )
        return Effect[NoneType, QueueError, R].pending_reason_with_storage[
            _CapturedOfferFactory[R, F],
            QueueReasonOperation[_DeferredClaimOffer[R.Item, F]],
            _CapturedOfferFactory[R, F].make,
        ](construction, _CapturedOfferFactory[R, F](owner^))
    except error:
        return Effect[NoneType, QueueError, R].construction_refused(
            construction, error^
        )


def _size_selected[
    R: HasQueue
](
    unused: NoneType,
    mut env: R,
    mut context: RunContext,
) -> Exit[
    Int, QueueError
]:
    return Exit[Int, QueueError].success(env.queue().size_now())


def size_effect[
    R: HasQueue
](
    construction: EffectConstruction[QueueError, R],
) -> Effect[
    Int, QueueError, R
]:
    """Observe this execution's selected queue after output admission."""
    return Effect[Int, QueueError, R].leaf_context_with_storage[
        NoneType, _size_selected[R]
    ](construction, None)


def _shutdown_selected[
    R: HasQueue
](
    mode: QueueShutdown,
    mut env: R,
    mut context: RunContext,
) -> Exit[
    NoneType, QueueError
]:
    try:
        return env.queue().shutdown_checked(mode)
    except error:
        return Exit[NoneType, QueueError].failure(
            FailureReason[QueueError].refused(Refusal.from_memory(error))
        )


def shutdown_effect[
    R: HasQueue
](
    mode: QueueShutdown,
    construction: EffectConstruction[QueueError, R],
) -> Effect[NoneType, QueueError, R]:
    """Close this execution's queue; drain preserves buffered item ownership."""
    return Effect[NoneType, QueueError, R].leaf_context_with_storage[
        QueueShutdown, _shutdown_selected[R]
    ](construction, mode)
