"""Sticky cancellation generations, broadcast observers and admitted trees."""
from std.atomic import Atomic, Ordering
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.sys import size_of, align_of
from ..core.capture import UnsafeAuditedCapture
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    WeakSlot,
    SlotPool,
    SlotLease,
    PoolLease,
    MemoryPlan,
    Partition,
    MemoryUsage,
    _checked_add,
    _checked_mul,
    _validate_alignment,
)
from ..memory.buffer import PreparedValues
from .wake import _RunWake, _schedule_resume


@fieldwise_init
struct _ChildLink(Movable, UnsafeAuditedCapture):
    var address: Int
    var weak: WeakSlot[_State]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Generation-checked owning metadata; no application payload.

    def into_owner(deinit self) -> Optional[SharedSlot[_State]]:
        return self.weak^.into_shared()


@fieldwise_init
struct _ChildGroup(Movable, UnsafeAuditedCapture):
    var links: PreparedValues[_ChildLink]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct _Observer(Movable, UnsafeAuditedCapture):
    var previous: Optional[Pointer[Self, MutUntrackedOrigin]]
    var next: Optional[Pointer[Self, MutUntrackedOrigin]]
    var linked: Bool
    var handle: Optional[AnyCoroutine]
    var driver: Optional[_RunWake]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Native handles belong to their suspended upstream coroutine.

    def __init__(out self):
        self.previous = None
        self.next = None
        self.linked = False
        self.handle = None
        self.driver = None


struct _Forward(Movable):
    var previous: Optional[Pointer[Self, MutUntrackedOrigin]]
    var next: Optional[Pointer[Self, MutUntrackedOrigin]]
    var linked: Bool
    var target: Optional[_RunWake]

    def __init__(out self, var target: _RunWake):
        self.previous = None
        self.next = None
        self.linked = False
        self.target = target^


comptime _STATE_REQUESTED: Int64 = 1
comptime _STATE_CLOSED: Int64 = 2


struct _State(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var _flags: Atomic[Int64]
    var parent: Optional[Cancellation]
    var work: Optional[Cancellation]
    var ordinary: Optional[PreparedValues[_ChildLink]]
    var selected: Optional[PoolLease[_ChildGroup]]
    var return_when_empty: Bool
    var observers: Optional[SlotPool[_Observer]]
    var prepared_observers: Bool
    var ordinary_memory: Optional[PreparedMemory]
    var linkable: Bool
    var head: Optional[Pointer[_Observer, MutUntrackedOrigin]]
    var forward: Optional[Pointer[_Forward, MutUntrackedOrigin]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # All recursive links retain fixed cancellation metadata only.

    def __init__(
        out self,
        var memory: Optional[PreparedMemory] = None,
        *,
        linkable: Bool = False,
        prepared: Bool = False,
        var observers: Optional[SlotPool[_Observer]] = None,
    ):
        self.gate = BlockingSpinLock()
        self._flags = Atomic[Int64](0)
        self.parent = None
        self.work = None
        self.ordinary = None
        self.selected = None
        self.return_when_empty = False
        self.observers = observers^
        self.prepared_observers = prepared
        self.ordinary_memory = memory^
        self.linkable = linkable
        self.head = None
        self.forward = None

    @inline(.always)
    def is_requested_acquire(self) -> Bool:
        return (
            self._flags.load[ordering=Ordering.acquire]() & _STATE_REQUESTED
        ) != 0

    @inline(.always)
    def is_requested_locked(self) -> Bool:
        return (
            self._flags.load[ordering=Ordering.relaxed]() & _STATE_REQUESTED
        ) != 0

    @inline(.always)
    def is_closed_locked(self) -> Bool:
        return (
            self._flags.load[ordering=Ordering.relaxed]() & _STATE_CLOSED
        ) != 0

    @inline(.always)
    def mark_requested_locked(mut self):
        var flags = self._flags.load[ordering=Ordering.relaxed]()
        self._flags.store[ordering=Ordering.release](flags | _STATE_REQUESTED)

    @inline(.always)
    def mark_closed_locked(mut self):
        var flags = self._flags.load[ordering=Ordering.relaxed]()
        self._flags.store[ordering=Ordering.release](flags | _STATE_CLOSED)

    @inline(.always)
    def clear_requested_exclusive(mut self):
        var flags = self._flags.load[ordering=Ordering.relaxed]()
        self._flags.store[ordering=Ordering.relaxed](flags & _STATE_CLOSED)

    def unlink_observer(
        mut self, observer: Pointer[_Observer, MutUntrackedOrigin]
    ):
        if not observer[].linked:
            return
        if case .some(previous) = observer[].previous:
            previous[].next = observer[].next
        else:
            self.head = observer[].next
        if case .some(next_observer) = observer[].next:
            next_observer[].previous = observer[].previous
        observer[].linked = False
        observer[].previous = None
        observer[].next = None

    def unlink_forward(mut self, record: Pointer[_Forward, MutUntrackedOrigin]):
        if not record[].linked:
            return
        if case .some(previous) = record[].previous:
            previous[].next = record[].next
        else:
            self.forward = record[].next
        if case .some(next_record) = record[].next:
            next_record[].previous = record[].previous
        record[].linked = False
        record[].previous = None
        record[].next = None


def _remove_link(
    mut links: PreparedValues[_ChildLink], address: Int
) -> Optional[_ChildLink]:
    for index in range(len(links)):
        if links._unsafe_at(index).address == address:
            var values = links.mutable_span()
            for following in range(index, len(values) - 1):
                values.unsafe_swap_elements(following, following + 1)
            _ = values
            return links.pop()
    return None


def _detach_parent_at(
    state: Pointer[_State, MutUntrackedOrigin]
) -> Optional[Cancellation]:
    var parent: Optional[Cancellation] = None
    with BlockingScopedLock(state[].gate):
        if state[].parent:
            parent = state[].parent.take()
    if not parent:
        return None
    var root = parent.value()._unsafe_state._unsafe_mut_pointer()
    var removed: Optional[_ChildLink] = None
    var selected_removed: Optional[_ChildLink] = None
    var returned: Optional[PoolLease[_ChildGroup]] = None
    with BlockingScopedLock(root[].gate):
        if root[].ordinary:
            removed = _remove_link(root[].ordinary.value(), Int(state))
        if root[].selected:
            selected_removed = _remove_link(
                root[].selected.value().value().links, Int(state)
            )
            if (
                root[].return_when_empty
                and len(root[].selected.value().value().links) == 0
            ):
                root[].return_when_empty = False
                returned = root[].selected.take()
    _ = parent.value()._unsafe_state
    _ = removed^
    _ = selected_removed^
    _ = returned^
    return parent^


struct Cancellation(Movable, UnsafeAuditedCapture):
    comptime _ObserverOrigin[origin: Origin] = origin._get_owned_interior[
        "cancellation_observer"
    ]
    """Independent sticky request state; readiness closure never clears it."""
    var _unsafe_state: SharedSlot[_State]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Checked metadata owners, including weak generation links.

    def __init__(out self, *, var unsafe_state: SharedSlot[_State]):
        self._unsafe_state = unsafe_state^

    @staticmethod
    def _make_ordinary_state(var memory: PreparedMemory) -> _State:
        return _State(memory^)

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(
            unsafe_state=memory._reserve_shared_with_memory[
                _State, Self._make_ordinary_state
            ]()
        )

    @staticmethod
    def try_new(memory: PreparedMemory) raises MemoryError -> Self:
        return Self.prepare(memory)

    def _take_owner(deinit self) -> SharedSlot[_State]:
        return self._unsafe_state^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._unsafe_state.try_clone())

    @inline(.always)
    def is_requested(self) -> Bool:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var requested = state[].is_requested_acquire()
        _ = self._unsafe_state
        return requested

    def reserve_prepared_wait_owned(
        self,
    ) raises MemoryError -> OwnedCancellationWait:
        # prepared_observers is immutable after _State initialization.
        var state = self._unsafe_state._unsafe_mut_pointer()
        var prepared = state[].prepared_observers
        _ = self._unsafe_state
        if not prepared:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        return self.reserve_wait_owned()

    def reserve_wait_owned(self) raises MemoryError -> OwnedCancellationWait:
        var token = self.try_clone()
        var record = self._reserve_observer()
        return OwnedCancellationWait(unsafe_token=token^, unsafe_record=record^)

    def _borrow_state[
        origin: Origin, //
    ](ref[origin] self) -> Pointer[_State, Self._ObserverOrigin[origin]]:
        var raw = self._unsafe_state._unsafe_mut_pointer()
        return Pointer(
            to=raw._get_ref_with_unsafe_interior_origin[
                "cancellation_observer", origin
            ]()
        )

    def try_cancelled(
        ref self,
    ) raises MemoryError -> CancellationWait[
        Self._ObserverOrigin[origin_of(self)]
    ]:
        """Borrow the token while retaining only the admitted observer."""
        return CancellationWait(
            unsafe_state=self._borrow_state(),
            unsafe_record=self._reserve_observer(),
        )

    def cancelled(
        ref self,
    ) raises MemoryError -> CancellationWait[
        Self._ObserverOrigin[origin_of(self)]
    ]:
        return self.try_cancelled()

    def cancelled(
        ref self, fallback: PreparedMemory
    ) raises MemoryError -> CancellationWait[
        Self._ObserverOrigin[origin_of(self)]
    ]:
        """Use explicit ordinary storage if the selected observer cannot admit.
        """
        var record: Optional[SharedSlot[_Observer]] = None
        try:
            record = self._reserve_observer()
        except:
            if not self.is_requested():
                var ordinary = (
                    fallback.reserve[_Observer]()
                    .initialize(_Observer())
                    .share()
                )
                var state = self._unsafe_state._unsafe_mut_pointer()
                with BlockingScopedLock(state[].gate):
                    if not state[].is_requested_locked():
                        var pointer = ordinary._unsafe_mut_pointer()
                        pointer[].next = state[].head
                        pointer[].linked = True
                        if state[].head:
                            state[].head.value()[].previous = pointer
                        state[].head = pointer
                _ = self._unsafe_state
                record = ordinary^
        return CancellationWait(
            unsafe_state=self._borrow_state(), unsafe_record=record^
        )

    def _reserve_observer(
        self,
    ) raises MemoryError -> Optional[SharedSlot[_Observer]]:
        var state = self._unsafe_state._unsafe_mut_pointer()
        if state[].is_requested_acquire():
            _ = self._unsafe_state
            return None
        var record: Optional[SharedSlot[_Observer]] = None
        var refusal: Optional[MemoryError] = None
        with BlockingScopedLock(state[].gate):
            if not state[].is_requested_locked():
                try:
                    if state[].prepared_observers:
                        if not state[].observers:
                            raise MemoryError(MemoryError.NoSlot)
                        record = (
                            state[].observers.value().try_checkout().share()
                        )
                    else:
                        if not state[].ordinary_memory:
                            raise MemoryError(MemoryError.MissingRuntimeStorage)
                        record = (
                            state[]
                            .ordinary_memory.value()
                            ._reserve_shared[_Observer](_Observer())
                        )
                    var pointer = record.value()._unsafe_mut_pointer()
                    pointer[].previous = None
                    pointer[].next = state[].head
                    pointer[].handle = None
                    pointer[].driver = None
                    pointer[].linked = True
                    if state[].head:
                        state[].head.value()[].previous = pointer
                    state[].head = pointer
                except error:
                    refusal = error^
        _ = self._unsafe_state
        if refusal:
            raise refusal.take()
        return record^

    def forward_to(
        self, target: _RunWake, memory: PreparedMemory
    ) raises MemoryError -> CancellationForwardRegistration:
        var source = self.try_clone()
        var retained_target = target.try_clone()
        var record = memory._reserve_shared[_Forward](
            _Forward(retained_target^)
        )
        var state = self._unsafe_state._unsafe_mut_pointer()
        var pointer = record._unsafe_mut_pointer()
        var requested: Bool
        with BlockingScopedLock(state[].gate):
            requested = state[].is_requested_locked()
            if not requested:
                pointer[].next = state[].forward
                if state[].forward:
                    state[].forward.value()[].previous = pointer
                pointer[].linked = True
                state[].forward = pointer
        _ = self._unsafe_state
        if requested:
            var pending: Optional[_RunWake] = pointer[].target.take()
            if case .some(wake) = pending:
                wake.notify()
        return CancellationForwardRegistration(
            unsafe_source=source^, unsafe_shared_record=record^
        )

    def _detach_parent(self) -> Optional[Self]:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var parent = _detach_parent_at(state)
        _ = self._unsafe_state
        return parent^

    def unlink(self):
        _ = self._detach_parent()

    def __deinit__(deinit self):
        var current = self._unsafe_state^
        while True:
            var lease = current^.into_last()
            if not lease:
                return
            var cell = lease.take()
            # Keep the last generation exclusive throughout reset. A weak
            # observer cannot revive it while its parent link is detached.
            var pointer = Pointer[_State, MutUntrackedOrigin](
                unsafe_from_address=cell.address()
            )
            var parent = _detach_parent_at(pointer)
            cell.value().clear_requested_exclusive()
            cell.value().work = None
            cell.value().ordinary = None
            cell.value().selected = None
            cell.value().return_when_empty = False
            _ = cell^
            if not parent:
                return
            current = parent.take()._take_owner()

    def try_child(self, memory: PreparedMemory) raises MemoryError -> Self:
        var retained_parent = self.try_clone()
        var retained_memory = memory.try_clone()
        var reserved = memory.reserve[_State]()
        var child = Self(
            unsafe_state=reserved
            ^.initialize(_State(retained_memory^, linkable=True)).share()
        )
        child._unsafe_state._unsafe_mut_pointer()[].parent = retained_parent^
        var state = self._unsafe_state._unsafe_mut_pointer()
        var requested: Bool
        var refusal: Optional[MemoryError] = None
        with BlockingScopedLock(state[].gate):
            requested = state[].is_requested_locked()
            if not requested:
                try:
                    if not state[].ordinary:
                        state[].ordinary = PreparedValues[_ChildLink](memory, 1)
                    ref links = state[].ordinary.value()
                    if len(links) == links.capacity():
                        links.reserve_capacity(
                            memory, _checked_mul(max(links.capacity(), 1), 2)
                        )
                    var weak = child._unsafe_state.downgrade()
                    links._unsafe_append_reserved(
                        _ChildLink(
                            Int(child._unsafe_state._unsafe_mut_pointer()),
                            weak^,
                        )
                    )
                except error:
                    refusal = error^
        _ = self._unsafe_state
        if refusal:
            raise refusal.take()
        if requested:
            _ = child.request()
        return child^

    def try_child(self) raises MemoryError -> Self:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var memory: Optional[PreparedMemory] = None
        var refusal: Optional[MemoryError] = None
        with BlockingScopedLock(state[].gate):
            if state[].ordinary_memory:
                try:
                    memory = state[].ordinary_memory.value().try_clone()
                except error:
                    refusal = error^
        _ = self._unsafe_state
        if refusal:
            raise refusal.take()
        if not memory:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        return self.try_child(memory.value())

    def close(self):
        var state = self._unsafe_state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            state[].mark_closed_locked()
        _ = self._unsafe_state

    def request(self) -> Bool:
        var state = self._unsafe_state._unsafe_mut_pointer()
        if (
            state[]._flags.load[ordering=Ordering.acquire]()
            & (_STATE_REQUESTED | _STATE_CLOSED)
        ) != 0:
            _ = self._unsafe_state
            return False
        var first: Bool
        with BlockingScopedLock(state[].gate):
            first = (
                not state[].is_closed_locked()
                and not state[].is_requested_locked()
            )
            if first:
                state[].mark_requested_locked()
        _ = self._unsafe_state
        if not first:
            return False
        var propagation = _Propagation()
        propagation.visit(self)
        while case .some(var node) = propagation.pop_pending():
            propagation.visit(node)
            propagation.push_changed(node^)
        propagation.reverse_changed()
        self._notify()
        while case .some(var node) = propagation.pop_changed():
            node._notify()
        return True

    def _notify(self):
        var state = self._unsafe_state._unsafe_mut_pointer()
        while True:
            var handle: Optional[AnyCoroutine] = None
            var driver: Optional[_RunWake] = None
            var selected = False
            with BlockingScopedLock(state[].gate):
                if state[].head:
                    selected = True
                    var observer = state[].head.value()
                    state[].unlink_observer(observer)
                    handle = observer[].handle
                    observer[].handle = None
                    if observer[].driver:
                        driver = observer[].driver.take()
            _ = self._unsafe_state
            if not selected:
                break
            if case .some(coroutine) = handle:
                _schedule_resume(coroutine)
            if case .some(wake) = driver:
                wake.notify()
        while True:
            var target: Optional[_RunWake] = None
            var selected = False
            with BlockingScopedLock(state[].gate):
                if state[].forward:
                    selected = True
                    var record = state[].forward.value()
                    state[].unlink_forward(record)
                    if record[].target:
                        target = record[].target.take()
            _ = self._unsafe_state
            if not selected:
                break
            if case .some(wake) = target:
                wake.notify()


struct _Propagation(Movable):
    var pending: Optional[Cancellation]
    var changed: Optional[Cancellation]

    def __init__(out self):
        self.pending = None
        self.changed = None

    def pop_pending(mut self) -> Optional[Cancellation]:
        if not self.pending:
            return None
        var node = self.pending.take()
        var state = node._unsafe_state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            if state[].work:
                self.pending = state[].work.take()
        _ = node._unsafe_state
        return node^

    def pop_changed(mut self) -> Optional[Cancellation]:
        if not self.changed:
            return None
        var node = self.changed.take()
        var state = node._unsafe_state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            if state[].work:
                self.changed = state[].work.take()
        _ = node._unsafe_state
        return node^

    def push_changed(mut self, var node: Cancellation):
        var state = node._unsafe_state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            if self.changed:
                state[].work = self.changed.take()
        _ = node._unsafe_state
        self.changed = node^

    def reverse_changed(mut self):
        var reversed: Optional[Cancellation] = None
        while case .some(var node) = self.pop_changed():
            var state = node._unsafe_state._unsafe_mut_pointer()
            with BlockingScopedLock(state[].gate):
                if reversed:
                    state[].work = reversed.take()
            _ = node._unsafe_state
            reversed = node^
        self.changed = reversed^

    def _admit(mut self, var link: _ChildLink):
        var owner = link^.into_owner()
        if not owner:
            return
        var child = Cancellation(unsafe_state=owner.take())
        var state = child._unsafe_state._unsafe_mut_pointer()
        var first: Bool
        with BlockingScopedLock(state[].gate):
            first = not state[].is_requested_locked()
            if first:
                state[].mark_requested_locked()
            if first and self.pending:
                state[].work = self.pending.take()
        _ = child._unsafe_state
        if first:
            self.pending = child^

    def visit(mut self, node: Cancellation):
        var state = node._unsafe_state._unsafe_mut_pointer()
        var ordinary: Optional[PreparedValues[_ChildLink]] = None
        var selected: Optional[PoolLease[_ChildGroup]] = None
        with BlockingScopedLock(state[].gate):
            if state[].ordinary:
                ordinary = state[].ordinary.take()
            if state[].selected:
                selected = state[].selected.take()
            state[].return_when_empty = False
        _ = node._unsafe_state
        if ordinary:
            while case .some(var link) = ordinary.value().pop_front():
                self._admit(link^)
        if selected:
            ref links = selected.value().value().links
            while case .some(var link) = links.pop_front():
                self._admit(link^)

    def __deinit__(deinit self):
        while case .some(var node) = self.pop_pending():
            _ = node^
        while case .some(var node) = self.pop_changed():
            _ = node^


struct CancellationForwardRegistration(Movable, UnsafeAuditedCapture):
    var _source: Cancellation
    var _record: SharedSlot[_Forward]

    def __init__(
        out self,
        *,
        var unsafe_source: Cancellation,
        var unsafe_record: SlotLease[_Forward],
    ):
        """Unsafe: record was linked only to this source under its gate."""
        self._source = unsafe_source^
        self._record = unsafe_record^.share()

    def __init__(
        out self,
        *,
        var unsafe_source: Cancellation,
        var unsafe_shared_record: SharedSlot[_Forward],
    ):
        """Unsafe: retain an alias of this exact source's linked record."""
        self._source = unsafe_source^
        self._record = unsafe_shared_record^

    def try_clone(self) raises MemoryError -> Self:
        var source = self._source.try_clone()
        var record = self._record.try_clone()
        return Self(unsafe_source=source^, unsafe_shared_record=record^)

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __deinit__(deinit self):
        var last = self._record^.into_last()
        if not last:
            _ = self._source^
            return
        var owner = last.take()
        var state = self._source._unsafe_state._unsafe_mut_pointer()
        var record = Pointer[_Forward, MutUntrackedOrigin](
            unsafe_from_address=owner.address()
        )
        var target: Optional[_RunWake] = None
        with BlockingScopedLock(state[].gate):
            state[].unlink_forward(record)
            if record[].target:
                target = record[].target.take()
        _ = self._source._unsafe_state
        _ = target^
        _ = owner^
        _ = self._source^


struct OwnedCancellationWait(Movable, UnsafeAuditedCapture):
    var _token: Cancellation
    var _record: Optional[SharedSlot[_Observer]]

    def __init__(
        out self,
        *,
        var unsafe_token: Cancellation,
        var unsafe_record: Optional[SharedSlot[_Observer]],
    ):
        """Unsafe: observer belongs to this token and is uniquely registered."""
        self._token = unsafe_token^
        self._record = unsafe_record^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # The token and pinned observer own every native registration.

    @inline(.always)
    def is_ready(self) -> Bool:
        return self._token.is_requested()

    @inline(.always)
    def poll(self) -> Bool:
        return self.is_ready()

    def _detach(mut self):
        if not self._record:
            return
        var state = self._token._unsafe_state._unsafe_mut_pointer()
        var observer = self._record.value()._unsafe_mut_pointer()
        var driver: Optional[_RunWake] = None
        with BlockingScopedLock(state[].gate):
            state[].unlink_observer(observer)
            observer[].handle = None
            if observer[].driver:
                driver = observer[].driver.take()
        _ = self._token._unsafe_state
        _ = self._record
        _ = driver^

    def __deinit__(deinit self):
        self._detach()
        _ = self._record^
        _ = self._token^

    def arm_driver(self, driver: _RunWake) raises MemoryError -> Bool:
        var retained: Optional[_RunWake] = driver.try_clone()
        var previous: Optional[_RunWake] = None
        var state = self._token._unsafe_state._unsafe_mut_pointer()
        var ready: Bool
        with BlockingScopedLock(state[].gate):
            ready = state[].is_requested_locked()
            if not ready and self._record:
                if self._record.value()._unsafe_mut_pointer()[].driver:
                    previous = (
                        self._record.value()
                        ._unsafe_mut_pointer()[]
                        .driver.take()
                    )
                self._record.value()._unsafe_mut_pointer()[].driver = (
                    retained.take()
                )
        _ = self._token._unsafe_state
        _ = self._record
        _ = previous^
        return ready

    def _register(mut self, handle: AnyCoroutine):
        var state = self._token._unsafe_state._unsafe_mut_pointer()
        var ready: Bool
        with BlockingScopedLock(state[].gate):
            ready = state[].is_requested_locked()
            if not ready and self._record:
                self._record.value()._unsafe_mut_pointer()[].handle = handle
        _ = self._token._unsafe_state
        _ = self._record
        if ready:
            _schedule_resume(handle)

    @inline(.always)
    def __await__(mut self):
        if self.is_ready():
            return

        @inline(.always)
        def register(handle: AnyCoroutine) {mut self}:
            self._register(handle)

        _suspend_async(register)

    @inline(.always)
    def wait_ref(mut self):
        self.__await__()

    @inline(.always)
    def wait(deinit self):
        self.__await__()
        self._detach()
        _ = self._record^
        _ = self._token^


@fieldwise_init
struct PreparedCancellationBank(Movable, UnsafeAuditedCapture):
    """Reusable independently owned generations and bounded parent links."""

    var _children: SlotPool[_State]
    var _links: Optional[SlotPool[_ChildGroup]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Only fixed cancellation metadata and owning generation links.

    @staticmethod
    def detached_partition_alignment() -> Int:
        return max(
            CACHE_LINE_ALIGNMENT,
            max(align_of[_State](), align_of[_Observer]()),
        )

    @staticmethod
    def detached_storage_bytes(
        nodes: Int,
        listeners: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        _validate_alignment(
            alignment, max(align_of[_State](), align_of[_Observer]())
        )
        var states = Partition[_State](
            nodes, size_of[_State](), alignment
        ).storage_bytes()
        var observers = Partition[_Observer](
            listeners, size_of[_Observer](), alignment
        ).storage_bytes()
        return _checked_add(states, _checked_mul(nodes, observers))

    @staticmethod
    def group_storage_bytes(
        nodes: Int, listeners: Int, groups: Int, links_per_group: Int
    ) raises MemoryError -> Int:
        var result = Self.detached_storage_bytes(nodes, listeners)
        result = _checked_add(
            result,
            Partition[_ChildGroup](
                groups, size_of[_ChildGroup]()
            ).storage_bytes(),
        )
        var bytes_per_group = _checked_mul(
            links_per_group, size_of[_ChildLink]()
        )
        if links_per_group:
            result = _checked_add(
                result,
                _checked_mul(
                    groups,
                    Partition[_ChildLink](1, bytes_per_group).storage_bytes(),
                ),
            )
        return result

    @staticmethod
    def storage_bytes(nodes: Int, listeners: Int) raises MemoryError -> Int:
        return Self.group_storage_bytes(nodes, listeners, 1, nodes)

    @staticmethod
    def _prepare_nodes(
        plan: MemoryPlan,
        nodes: Int,
        listeners: Int,
        linked: Bool,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        _ = Self.detached_storage_bytes(nodes, listeners, alignment)
        var region = plan.partition(
            Partition[_State](nodes, size_of[_State](), alignment)
        )

        def factory(
            index: Int,
        ) raises MemoryError {plan, listeners, linked, alignment} -> _State:
            _ = index
            var observer_region = plan.partition(
                Partition[_Observer](listeners, size_of[_Observer](), alignment)
            )

            def observer_factory(slot: Int) raises MemoryError -> _Observer:
                _ = slot
                return _Observer()

            var observers = observer_region^.prepare_pool[_Observer](
                observer_factory
            )
            return _State(linkable=linked, prepared=True, observers=observers^)

        var children = region^.prepare_pool[_State](factory)
        return Self(children^, None)

    @staticmethod
    def prepare_detached(
        plan: MemoryPlan,
        nodes: Int,
        listeners: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        return Self._prepare_nodes(plan, nodes, listeners, False, alignment)

    @staticmethod
    def prepare(
        plan: MemoryPlan, nodes: Int, listeners: Int
    ) raises MemoryError -> Self:
        return Self.prepare_groups(plan, nodes, listeners, 1, nodes)

    @staticmethod
    def prepare_groups(
        plan: MemoryPlan,
        nodes: Int,
        listeners: Int,
        groups: Int,
        links_per_group: Int,
    ) raises MemoryError -> Self:
        _ = Self.group_storage_bytes(nodes, listeners, groups, links_per_group)
        var bank = Self._prepare_nodes(plan, nodes, listeners, True)
        var region = plan.partition(
            Partition[_ChildGroup](groups, size_of[_ChildGroup]())
        )

        def factory(
            index: Int,
        ) raises MemoryError {plan, links_per_group} -> _ChildGroup:
            _ = index
            if links_per_group == 0:
                return _ChildGroup(PreparedValues[_ChildLink].empty())
            var backing = plan.partition(
                Partition[_ChildLink](
                    1, _checked_mul(links_per_group, size_of[_ChildLink]())
                )
            )
            var memory = backing^._seal_backing()
            return _ChildGroup(
                PreparedValues[_ChildLink](memory, links_per_group)
            )

        bank._links = region^.prepare_pool[_ChildGroup](factory)
        return bank^

    def usage(self) -> MemoryUsage:
        return self._children.usage()

    def try_clone(self) raises MemoryError -> Self:
        var children = self._children.try_clone()
        var links: Optional[SlotPool[_ChildGroup]] = None
        if self._links:
            links = self._links.value().try_clone()
        return Self(children^, links^)

    def reserve_detached(self) raises MemoryError -> Cancellation:
        return Cancellation(unsafe_state=self._children.try_checkout().share())

    def reserve_linked(
        self, parent: Cancellation
    ) raises MemoryError -> Cancellation:
        return self._reserve_linked(parent, True)

    def reserve_linked_ordinary(
        self, parent: Cancellation
    ) raises MemoryError -> Cancellation:
        return self._reserve_linked(parent, False)

    def _reserve_linked(
        self, parent: Cancellation, nonblocking: Bool
    ) raises MemoryError -> Cancellation:
        var lease: PoolLease[_State]
        if nonblocking:
            lease = self._children.try_checkout_nonblocking()
        else:
            lease = self._children.try_checkout()
        if not lease.value().linkable:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        var retained = parent.try_clone()
        lease.value().parent = retained^
        var child = Cancellation(unsafe_state=lease^.share())
        var weak: Optional[WeakSlot[_State]] = child._unsafe_state.downgrade()
        var state = parent._unsafe_state._unsafe_mut_pointer()
        var requested: Bool
        var refusal: Optional[MemoryError] = None
        with BlockingScopedLock(state[].gate):
            requested = state[].is_requested_locked()
            if not requested:
                try:
                    if not state[].selected:
                        if not self._links:
                            raise MemoryError(MemoryError.MissingRuntimeStorage)
                        if nonblocking:
                            state[].selected = (
                                self._links.value().try_checkout_nonblocking()
                            )
                        else:
                            state[].selected = (
                                self._links.value().try_checkout()
                            )
                        state[].return_when_empty = True
                    ref links = state[].selected.value().value().links
                    if len(links) == links.capacity():
                        raise MemoryError(MemoryError.NoSlot)
                    links._unsafe_append_reserved(
                        _ChildLink(
                            Int(child._unsafe_state._unsafe_mut_pointer()),
                            weak.take(),
                        )
                    )
                except error:
                    refusal = error^
        _ = parent._unsafe_state
        if refusal:
            raise refusal.take()
        if requested:
            _ = child.request()
        return child^

    def bind(
        self, parent: Cancellation, roots: PreparedMemory
    ) raises MemoryError -> PreparedCancellationTree:
        var retained = self.try_clone()
        if not self._links:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        var links: Optional[
            PoolLease[_ChildGroup]
        ] = self._links.value().try_checkout_nonblocking()
        var root = parent.try_child(roots)
        var state = root._unsafe_state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            if not state[].is_requested_locked():
                state[].selected = links.take()
        _ = root._unsafe_state
        _ = links^
        return PreparedCancellationTree(root^, retained^)


@fieldwise_init
struct PreparedCancellationPool(Movable, UnsafeAuditedCapture):
    var _bank: PreparedCancellationBank

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def prepare(
        plan: MemoryPlan, states: Int, listeners_per_state: Int
    ) raises MemoryError -> Self:
        return Self(
            PreparedCancellationBank.prepare_detached(
                plan, states, listeners_per_state
            )
        )

    @staticmethod
    def storage_bytes(
        states: Int, listeners_per_state: Int
    ) raises MemoryError -> Int:
        return PreparedCancellationBank.detached_storage_bytes(
            states, listeners_per_state
        )

    def usage(self) -> MemoryUsage:
        return self._bank.usage()

    def reserve(self) raises MemoryError -> Cancellation:
        return self._bank.reserve_detached()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._bank.try_clone())


@fieldwise_init
struct PreparedCancellationTree(Movable, UnsafeAuditedCapture):
    var _root: Cancellation
    var _bank: PreparedCancellationBank

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def child(self) raises MemoryError -> Cancellation:
        return self._bank.reserve_linked(self._root)

    def request(self) -> Bool:
        return self._root.request()

    def unlink(self):
        self._root.unlink()

    def take_parts(
        deinit self,
    ) -> Tuple[Cancellation, PreparedCancellationBank]:
        return self._root^, self._bank^


struct CancellationWait[token_origin: Origin](Movable):
    """A native borrowed wait whose token cannot retire while it is retained."""

    var _state: Pointer[_State, Self.token_origin]
    var _record: Optional[SharedSlot[_Observer]]

    def __init__(
        out self,
        *,
        unsafe_state: Pointer[_State, Self.token_origin],
        var unsafe_record: Optional[SharedSlot[_Observer]],
    ):
        """Unsafe: source owner outlives this registration and owns this observer.
        """
        self._state = unsafe_state
        self._record = unsafe_record^

    @inline(.always)
    def is_ready(self) -> Bool:
        var state = Pointer[_State, MutUntrackedOrigin](
            unsafe_from_address=Int(self._state)
        )
        var ready = state[].is_requested_acquire()
        _ = self._state
        return ready

    def _detach(mut self):
        if not self._record:
            return
        var state = Pointer[_State, MutUntrackedOrigin](
            unsafe_from_address=Int(self._state)
        )
        var observer = self._record.value()._unsafe_mut_pointer()
        var driver: Optional[_RunWake] = None
        with BlockingScopedLock(state[].gate):
            state[].unlink_observer(observer)
            observer[].handle = None
            if observer[].driver:
                driver = observer[].driver.take()
        _ = self._state
        _ = self._record
        _ = driver^

    def __deinit__(deinit self):
        self._detach()
        _ = self._record^

    def _register(mut self, handle: AnyCoroutine):
        var state = Pointer[_State, MutUntrackedOrigin](
            unsafe_from_address=Int(self._state)
        )
        var ready: Bool
        with BlockingScopedLock(state[].gate):
            ready = state[].is_requested_locked()
            if not ready and self._record:
                self._record.value()._unsafe_mut_pointer()[].handle = handle
        _ = self._state
        _ = self._record
        if ready:
            _schedule_resume(handle)

    @inline(.always)
    def __await__(mut self):
        if self.is_ready():
            return

        @inline(.always)
        def register(handle: AnyCoroutine) {mut self}:
            self._register(handle)

        _suspend_async(register)


@fieldwise_init
struct LoaderCancellation(Movable, UnsafeAuditedCapture):
    """An owner-local root and the selected authority for its descendants."""

    var _root: Cancellation
    var _bank: Optional[PreparedCancellationBank]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def ordinary(
        parent: Cancellation, roots: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(parent.try_child(roots), None)

    @staticmethod
    def linked(
        parent: Cancellation, bank: PreparedCancellationBank
    ) raises MemoryError -> Self:
        var retained = bank.try_clone()
        return Self(bank.reserve_linked(parent), retained^)

    @staticmethod
    def bind(
        parent: Cancellation,
        bank: PreparedCancellationBank,
        roots: PreparedMemory,
    ) raises MemoryError -> Self:
        var root, retained = bank.bind(parent, roots).take_parts()
        return Self(root^, Optional(retained^))

    def child(self) raises MemoryError -> Cancellation:
        if self._bank:
            return self._bank.value().reserve_linked(self._root)
        return self._root.try_child()

    def request(self) -> Bool:
        return self._root.request()

    def unlink(self):
        self._root.unlink()


@fieldwise_init
struct PreparedCancellationObservation(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Termination of observation is not acknowledgment of any native operation.
    """

    comptime Requested = Self(1)
    comptime Closed = Self(2)
    var code: Int

    def is_requested(self) -> Bool:
        return self.code == 1

    def is_closed(self) -> Bool:
        return self.code == 2

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def write_to[W: Writer](self, mut writer: W):
        if self.is_requested():
            writer.write("PreparedCancellationObservation.Requested")
        else:
            writer.write("PreparedCancellationObservation.Closed")


struct PreparedCancellationSignalWait(Movable, UnsafeAuditedCapture):
    """Physically admitted cancellation listener retaining its actual node."""

    var _wait: Optional[OwnedCancellationWait]
    var _ready: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var wait: OwnedCancellationWait):
        self._wait = wait^
        self._ready = False

    def is_ready(self) -> Bool:
        if self._ready:
            return True
        if self._wait:
            return self._wait.value().is_ready()
        return True

    def poll(mut self) -> Bool:
        if self._ready:
            return True
        if not self._wait:
            self._ready = True
            return True
        if self._wait.value().poll():
            self._wait = None
            self._ready = True
            return True
        return False

    def arm_driver(self, driver: _RunWake) raises MemoryError -> Bool:
        if self._ready:
            return True
        if self._wait:
            return self._wait.value().arm_driver(driver)
        return True

    @inline(.always)
    def __await__(mut self):
        if self._ready:
            return
        if self._wait:
            self._wait.value().wait_ref()
            self._wait = None
        self._ready = True


struct PreparedCancellationWait(Movable, UnsafeAuditedCapture):
    """Physically reserved cancellation observation wait."""

    var _wait: Optional[OwnedCancellationWait]
    var _result: Optional[PreparedCancellationObservation]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var wait: OwnedCancellationWait):
        self._wait = wait^
        self._result = None

    def poll(mut self) -> Optional[PreparedCancellationObservation]:
        if self._result:
            return self._result.value()
        if not self._wait:
            return None
        if self._wait.value().poll():
            self._wait = None
            self._result = PreparedCancellationObservation.Requested
            return self._result.value()
        return None

    def arm_driver(self, driver: _RunWake) raises MemoryError -> Bool:
        if self._result:
            return True
        if self._wait:
            return self._wait.value().arm_driver(driver)
        return False


@fieldwise_init
struct PreparedCancellation(Movable, UnsafeAuditedCapture):
    """Fallibly shared cancellation node backed by a finite prepared context domain.
    """

    var _token: Cancellation
    var _bank: PreparedCancellationBank

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def storage_bytes(nodes: Int, listeners: Int) raises MemoryError -> Int:
        if nodes <= 0:
            raise MemoryError(MemoryError.NoSlot)
        return PreparedCancellationBank.group_storage_bytes(
            nodes, listeners, nodes, nodes
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan, nodes: Int, listeners: Int
    ) raises MemoryError -> Self:
        if nodes <= 0:
            raise MemoryError(MemoryError.NoSlot)
        var bank = PreparedCancellationBank.prepare_groups(
            plan, nodes, listeners, nodes, nodes
        )
        var root = bank.reserve_detached()
        if bank._links:
            var links = bank._links.value().try_checkout_nonblocking()
            var state = root._unsafe_state._unsafe_mut_pointer()
            with BlockingScopedLock(state[].gate):
                state[].selected = links^
        return Self(root^, bank^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._token.try_clone(), self._bank.try_clone())

    def child(self) raises MemoryError -> Self:
        """Reserve a child whose cancellation inherits this node's actual parent link.
        """
        var child_token = self._bank.reserve_linked(self._token)
        if self._bank._links:
            try:
                var links = self._bank._links.value().try_checkout_nonblocking()
                var state = child_token._unsafe_state._unsafe_mut_pointer()
                with BlockingScopedLock(state[].gate):
                    if not state[].is_requested_locked():
                        state[].selected = links^
            except:
                pass
        return Self(child_token^, self._bank.try_clone())

    def request(self) -> Bool:
        return self._token.request()

    def is_requested(self) -> Bool:
        return self._token.is_requested()

    def observe(self) -> Optional[PreparedCancellationObservation]:
        if self.is_requested():
            return PreparedCancellationObservation.Requested
        return None

    def cancelled(self) raises MemoryError -> PreparedCancellationSignalWait:
        return PreparedCancellationSignalWait(
            self._token.reserve_prepared_wait_owned()
        )

    def wait_observation(self) raises MemoryError -> PreparedCancellationWait:
        return PreparedCancellationWait(
            self._token.reserve_prepared_wait_owned()
        )

    def token(self) raises MemoryError -> Cancellation:
        return self._token.try_clone()
