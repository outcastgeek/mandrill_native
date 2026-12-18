"""Prepared latest-version watch with immutable retained move-only payloads.

A receiver's actual listener slot stores its observed physical version identity
and intrusive native wake registration. There is no replay queue and no lag
error: changes coalesce to the latest version and wake pending receivers via
native `_RunWake` notifications on version publication or final sender drop.
"""
from std.sys import size_of, align_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
    Reservation,
    SharedSlot,
    SlotLease,
)
from ..core.outcome import Outcome
from ..runtime.poll import PendingOperation, RunContext
from ..runtime.wake import _RunWake
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


struct WatchView[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Immutable ownership of the exact physical version, without copying T."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Owned records retain physical backing; validate the application T."""
        require_owned_capture[Self.T]()

    var _value: SharedSlot[Self.T]
    var _address: Int
    var _generation: Int

    def __init__(
        out self,
        *,
        var unsafe_value: SharedSlot[Self.T],
        address: Int,
        generation: Int,
    ):
        """Unsafe: identity must describe this exact initialized shared T slot.
        """
        self._value = unsafe_value^
        self._address = address
        self._generation = generation

    def value(self) -> ref[self] Self.T:
        return self._value.value()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_value=self._value.try_clone(),
            address=self._address,
            generation=self._generation,
        )

    def identity(self) -> Tuple[Int, Int]:
        return self._address, self._generation

    def borrow[
        origin: ImmOrigin
    ](ref[origin] self) -> PreparedWatchBorrow[origin, Self.T]:
        """Borrow this retained version without cloning T."""
        return PreparedWatchBorrow[origin, Self.T](
            Pointer(to=self._value.value())
        )


struct PreparedWatchBorrow[origin: ImmOrigin, T: Movable & Deinitable](
    Copyable, Movable
):
    """Scoped immutable borrow of the value inside a retained watch version."""

    var _value: Pointer[Self.T, Self.origin]

    def __init__(out self, value: Pointer[Self.T, Self.origin]):
        self._value = value

    def get(self) -> ref[Self.origin] Self.T:
        return self._value[]


@fieldwise_init
struct PreparedWatchClosed(Copyable, Equatable, Movable, Writable):
    """No senders remain and this receiver has observed the latest version."""

    def __eq__(self, other: Self) -> Bool:
        return True

    def write_to[W: Writer](self, mut writer: W):
        writer.write("PreparedWatchClosed")


struct _Listener(Movable, UnsafeAuditedCapture):
    var address: Int
    var generation: Int
    var next: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var previous: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var driver_wake: Optional[_RunWake]
    var linked: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Intrusive waiter links are mutated and unlinked strictly under _State.gate
        # before the owning SharedSlot[_Listener] releases this storage.
        pass

    def __init__(out self, address: Int = 0, generation: Int = 0):
        self.address = address
        self.generation = generation
        self.next = None
        self.previous = None
        self.driver_wake = None
        self.linked = False


struct _State[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        """Owned records retain physical backing; validate the application T."""
        require_owned_capture[Self.T]()

    var gate: BlockingSpinLock
    var current: Optional[WatchView[Self.T]]
    var senders: Int
    var versions: PreparedMemory
    var listeners: PreparedMemory
    var waiters: Optional[Pointer[_Listener, MutUnsafeUntrackedOrigin]]

    def __init__(
        out self, var versions: PreparedMemory, var listeners: PreparedMemory
    ):
        self.gate = BlockingSpinLock()
        self.current = None
        self.senders = 0
        self.versions = versions^
        self.listeners = listeners^
        self.waiters = None

    def unlink_locked(
        mut self, listener: Pointer[_Listener, MutUnsafeUntrackedOrigin]
    ) -> Optional[_RunWake]:
        """Caller holds gate; unlink this listener and return any armed wake."""
        if listener[].linked:
            if case .some(prev) = listener[].previous:
                prev[].next = listener[].next
            else:
                self.waiters = listener[].next
            if case .some(nxt) = listener[].next:
                nxt[].previous = listener[].previous
            listener[].next = None
            listener[].previous = None
            listener[].linked = False
        var wake: Optional[_RunWake] = None
        if listener[].driver_wake:
            wake = listener[].driver_wake.take()
        return wake^

    def link_locked(mut self, listener: Pointer[_Listener, MutUnsafeUntrackedOrigin]):
        """Caller holds gate; link this listener into the waiter list once."""
        if listener[].linked:
            return
        listener[].next = self.waiters
        listener[].previous = None
        if case .some(head) = self.waiters:
            head[].previous = listener
        listener[].linked = True
        self.waiters = listener

    def notify_waiters(mut self):
        """Wake all parked receivers outside the state gate."""
        comptime _NOTIFY_BATCH = 16
        var wakes = Array[Optional[_RunWake], _NOTIFY_BATCH]()
        while True:
            var count = 0
            var more = False
            with BlockingScopedLock(self.gate):
                while self.waiters:
                    var wake = self.unlink_locked(self.waiters.value())
                    if wake:
                        wakes[count] = wake.take()
                        count += 1
                        if count == _NOTIFY_BATCH:
                            more = Bool(self.waiters)
                            break
            for index in range(count):
                var ready = wakes[index].take()
                ready.notify()
                _ = ready^
            if not more:
                return

    def replace_locked(
        mut self, var next: WatchView[Self.T]
    ) -> Optional[WatchView[Self.T]]:
        """Caller owns gate; all ownership moves use this concrete self origin.
        """
        var old = self.current^
        self.current = next^
        return old^

    def clone_current_locked(
        self,
    ) raises MemoryError -> Optional[WatchView[Self.T]]:
        if case .some(current) = self.current:
            return current.try_clone()
        return None

    def reserve_version(self) raises MemoryError -> Reservation[Self.T]:
        return self.versions.reserve[Self.T]()

    def reserve_listener(self) raises MemoryError -> Reservation[_Listener]:
        return self.listeners.reserve[_Listener]()

    def current_identity_locked(self) -> Tuple[Int, Int]:
        if case .some(current) = self.current:
            return current.identity()
        return 0, 0


@fieldwise_init
struct WatchRefusal[T: Movable & Deinitable](Movable):
    """A physical refusal plus its original, uninstalled move-only input."""

    var reason: MemoryError
    var initial: Self.T

    def take_initial(deinit self) -> Self.T:
        return self.initial^


struct WatchError(Copyable, Movable, Writable):
    var code: Int
    comptime Closed = 1
    comptime Interrupted = 2
    comptime Consumed = 3
    comptime DriverLost = 4

    def __init__(out self, code: Int):
        self.code = code


struct WatchSender[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Fallibly shareable authority; last sender closes after the final update.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Owned records retain physical backing; validate the application T."""
        require_owned_capture[Self.T]()

    var _state: SharedSlot[_State[Self.T]]

    def __init__(out self, *, var unsafe_state: SharedSlot[_State[Self.T]]):
        """Unsafe: transfer one retained state owner and one counted sender."""
        self._state = unsafe_state^

    def __deinit__(deinit self):
        var state = self._state._unsafe_mut_pointer()
        var closed: Bool
        with BlockingScopedLock(state[].gate):
            state[].senders -= 1
            closed = state[].senders == 0
        if closed:
            state[].notify_waiters()
        _ = self._state

    def try_clone(self) raises MemoryError -> Self:
        var retained = self._state.try_clone()
        var state = retained._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            if state[].senders == Int.max:
                raise MemoryError(MemoryError.OwnerLimit)
            state[].senders += 1
        return Self(unsafe_state=retained^)

    def reserve_publication(
        self,
    ) raises MemoryError -> WatchPublication[Self.T]:
        """Admit a physical version and sender before calling publication work.
        """
        var sender = self.try_clone()
        var state = sender._state._unsafe_mut_pointer()
        var reservation = state[].reserve_version()
        return WatchPublication[Self.T](
            unsafe_version=reservation^, unsafe_sender=sender^
        )

    def _commit(self, var version: WatchView[Self.T]):
        var state = self._state._unsafe_mut_pointer()
        var stale: Optional[WatchView[Self.T]]
        with BlockingScopedLock(state[].gate):
            stale = state[].replace_locked(version^)
        # Old payload destruction and waiter wakeups happen outside the state
        # gate, including reentrant application destructors.
        _ = stale^
        state[].notify_waiters()
        _ = self._state

    def publish_retained(
        self, var next: Self.T
    ) -> Outcome[NoneType, WatchRefusal[Self.T]]:
        """Commit even without receivers; refusal retains the unchanged input.
        """
        var reservation: Reservation[Self.T]
        try:
            reservation = self._state._unsafe_mut_pointer()[].reserve_version()
        except error:
            return Outcome[NoneType, WatchRefusal[Self.T]].failure(
                WatchRefusal[Self.T](error^, next^)
            )
        var lease = reservation^.initialize(next^)
        var address = lease.address()
        var generation = lease.generation()
        self._commit(
            WatchView[Self.T](
                unsafe_value=lease^.share(),
                address=address,
                generation=generation,
            )
        )
        return Outcome[NoneType, WatchRefusal[Self.T]].success(None)

    def publish_with[
        F: def() -> Self.T
    ](self, factory: F) -> Outcome[NoneType, MemoryError]:
        """Reserve before user work; a refusal does not invoke the factory."""
        var publication: WatchPublication[Self.T]
        try:
            publication = self.reserve_publication()
        except error:
            return Outcome[NoneType, MemoryError].failure(error^)
        publication^.publish(factory())
        return Outcome[NoneType, MemoryError].success(None)


struct WatchPublication[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        """Owned records retain physical backing; validate the application T."""
        require_owned_capture[Self.T]()

    var _version: Reservation[Self.T]
    var _sender: WatchSender[Self.T]

    def __init__(
        out self,
        *,
        var unsafe_version: Reservation[Self.T],
        var unsafe_sender: WatchSender[Self.T],
    ):
        """Unsafe: transfer this sender's already admitted version reservation.
        """
        self._version = unsafe_version^
        self._sender = unsafe_sender^

    def publish(deinit self, var next: Self.T):
        """Move T into its admitted version, commit once, retire old after unlock.
        """
        var lease = self._version^.initialize(next^)
        var address = lease.address()
        var generation = lease.generation()
        self._sender._commit(
            WatchView[Self.T](
                unsafe_value=lease^.share(),
                address=address,
                generation=generation,
            )
        )


struct WatchReceiver[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """One physically admitted listener and mutable version observation cursor.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Owned records retain physical backing; validate the application T."""
        require_owned_capture[Self.T]()

    var _state: SharedSlot[_State[Self.T]]
    var _listener: SharedSlot[_Listener]

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State[Self.T]],
        var unsafe_listener: SharedSlot[_Listener],
    ):
        """Unsafe: listener belongs to this same watch state; its cursor is
        accessed only under that state's gate.
        """
        self._state = unsafe_state^
        self._listener = unsafe_listener^

    def __deinit__(deinit self):
        if self._listener.is_unique():
            self._detach_waiter()
        _ = self._listener^
        _ = self._state^

    def _detach_waiter(self):
        var state = self._state._unsafe_mut_pointer()
        var listener = self._listener._unsafe_mut_pointer()
        var wake: Optional[_RunWake]
        with BlockingScopedLock(state[].gate):
            wake = state[].unlink_locked(listener)
        _ = wake^
        _ = self._listener
        _ = self._state

    def try_clone(self) raises MemoryError -> Self:
        """Admit a distinct listener before retaining this receiver's seen cursor.
        """
        var state = self._state.try_clone()
        var pointer = state._unsafe_mut_pointer()
        var listener = pointer[].reserve_listener()
        var address: Int
        var generation: Int
        with BlockingScopedLock(pointer[].gate):
            address = self._listener.value().address
            generation = self._listener.value().generation
        return Self(
            unsafe_state=state^,
            unsafe_listener=listener
            ^.initialize(_Listener(address, generation)).share(),
        )

    def _try_retain_cursor(self) raises MemoryError -> Self:
        """Internal owned alias for an Effect waiting on this receiver cursor.

        Unlike try_clone, this retains the SAME listener. Its counted custody
        pins the cursor across suspension, and the state gate serializes it.
        """
        return Self(
            unsafe_state=self._state.try_clone(),
            unsafe_listener=self._listener.try_clone(),
        )

    def borrow_and_update(
        mut self,
    ) raises MemoryError -> Optional[WatchView[Self.T]]:
        """Retain latest before updating seen; refusal leaves observation intact.
        """
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            var current = state[].clone_current_locked()
            if case .some(view) = current:
                var identity = view.identity()
                var listener = self._listener._unsafe_mut_pointer()
                listener[].address = identity[0]
                listener[].generation = identity[1]
            return current^

    def poll_changed(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, WatchError]]:
        """Coalesce unseen updates; a final unseen version wins over closure."""
        if context.interrupted():
            self._detach_waiter()
            return Outcome[NoneType, WatchError].failure(
                WatchError(WatchError.Interrupted)
            )
        var state = self._state._unsafe_mut_pointer()
        var listener = self._listener._unsafe_mut_pointer()
        var stale_wake: Optional[_RunWake] = None
        var result: Optional[Outcome[NoneType, WatchError]] = None
        with BlockingScopedLock(state[].gate):
            var (address, generation) = state[].current_identity_locked()
            if (
                address != listener[].address
                or generation != listener[].generation
            ):
                listener[].address = address
                listener[].generation = generation
                stale_wake = state[].unlink_locked(listener)
                result = Outcome[NoneType, WatchError].success(None)
            elif state[].senders == 0:
                stale_wake = state[].unlink_locked(listener)
                result = Outcome[NoneType, WatchError].failure(
                    WatchError(WatchError.Closed)
                )
            elif context._wake:
                try:
                    context._arm_wake(listener[].driver_wake)
                    state[].link_locked(listener)
                except:
                    stale_wake = state[].unlink_locked(listener)
        _ = stale_wake^
        return result^

    def changed[
        origin: MutOrigin
    ](ref[origin] self) -> WatchChanged[Self.T, origin]:
        """Borrow this admitted receiver across polling with its checked origin.
        """
        return WatchChanged[Self.T, origin](Pointer(to=self))


struct WatchChanged[T: Movable & Deinitable, origin: MutOrigin](
    PendingOperation
):
    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert False, (
            "borrowed WatchChanged cannot enter a retained Effect; keep its"
            " receiver on a lexical path or capture an owned WatchReceiver"
        )

    comptime A = NoneType
    comptime E = WatchError
    var _receiver: Pointer[WatchReceiver[Self.T], Self.origin]
    var _done: Bool
    var _interrupted: Bool

    def __init__(
        out self, receiver: Pointer[WatchReceiver[Self.T], Self.origin]
    ):
        self._receiver = receiver
        self._done = False
        self._interrupted = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, WatchError]]:
        if self._done:
            return Outcome[NoneType, WatchError].failure(
                WatchError(WatchError.Consumed)
            )
        if self._interrupted:
            self._done = True
            return Outcome[NoneType, WatchError].failure(self.cancelled())
        var ready = self._receiver[].poll_changed(context)
        if ready:
            self._done = True
        return ready^

    def cancelled(self) -> WatchError:
        return WatchError(WatchError.Interrupted)

    def request_interrupt(mut self):
        self._interrupted = True
        self._receiver[]._detach_waiter()

    def __deinit__(deinit self):
        if not self._done:
            self._receiver[]._detach_waiter()

    def driver_lost(self) -> WatchError:
        return WatchError(WatchError.DriverLost)


def prepared_watch[
    T: Movable & Deinitable, //
](
    control: PreparedMemory,
    listeners: PreparedMemory,
    versions: PreparedMemory,
    var initial: T,
) -> Outcome[Tuple[WatchSender[T], WatchReceiver[T]], WatchRefusal[T]]:
    """Admit state, initial version and listener before moving the original T.

    The three memories are caller-selected physical regions. Retained views
    independently keep version cells live after both endpoints retire.
    """
    var state_slot: Reservation[_State[T]]
    var version_slot: Reservation[T]
    var listener_slot: Reservation[_Listener]
    var state: SharedSlot[_State[T]]
    var receiver: SharedSlot[_State[T]]
    try:
        state_slot = control.reserve[_State[T]]()
        version_slot = versions.reserve[T]()
        listener_slot = listeners.reserve[_Listener]()
        var version_memory = versions.try_clone()
        var listener_memory = listeners.try_clone()
        state = (
            state_slot
            ^.initialize(_State[T](version_memory^, listener_memory^)).share()
        )
        receiver = state.try_clone()
    except error:
        return Outcome[
            Tuple[WatchSender[T], WatchReceiver[T]], WatchRefusal[T]
        ].failure(WatchRefusal[T](error^, initial^))
    var version = version_slot^.initialize(initial^)
    var address = version.address()
    var generation = version.generation()
    var current = WatchView[T](
        unsafe_value=version^.share(), address=address, generation=generation
    )
    var listener = listener_slot^.initialize(_Listener(address, generation))
    var pointer = state._unsafe_mut_pointer()
    var previous = pointer[].replace_locked(current^)
    _ = previous^
    pointer[].senders = 1
    return Outcome[
        Tuple[WatchSender[T], WatchReceiver[T]], WatchRefusal[T]
    ].success(
        (
            WatchSender[T](unsafe_state=state^),
            WatchReceiver[T](
                unsafe_state=receiver^, unsafe_listener=listener^.share()
            ),
        )
    )


from ..core.computation import Effect, HasMemory, Exit
from ..core.outcome import FailureReason, Refusal, Defect, LibraryDefect


trait HasWatch(HasMemory):
    """R selects the receiver whose seen cursor this computation advances."""

    comptime Item: Movable & Deinitable

    def watch_receiver[
        origin: MutOrigin
    ](ref[origin] self,) -> ref[origin] WatchReceiver[Self.Item]:
        ...


def _watch_refusal(error: MemoryError) -> FailureReason[WatchError]:
    return FailureReason[WatchError].refused(
        Refusal(error.requested, error.available, 0, error.code)
    )


struct _Changed[T: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[WatchError]
    var receiver: Optional[WatchReceiver[Self.T]]
    var failure: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(out self, var receiver: WatchReceiver[Self.T]):
        self.receiver = receiver^
        self.failure = None

    def __init__(out self, var failure: Self.E):
        self.receiver = None
        self.failure = failure^

    def request_interrupt(mut self):
        if self.receiver:
            self.receiver.value()._detach_waiter()
            self.receiver = None
            self.failure = self.cancelled()

    def __deinit__(deinit self):
        if self.receiver:
            self.receiver.value()._detach_waiter()
        _ = self.receiver^
        _ = self.failure^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self.receiver = None
        self.failure = None
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, WatchError]]:
        if self.failure:
            return Exit[NoneType, WatchError].failure(self.failure.take())
        if not self.receiver:
            return None
        var ready = self.receiver.value().poll_changed(context)
        if not ready:
            return None
        self.receiver = None
        var outcome = ready.take()
        try:
            _ = outcome^.take()
            return Exit[NoneType, WatchError].success(None)
        except error:
            if error.code == WatchError.Interrupted:
                return Exit[NoneType, WatchError].failure(self.cancelled())
            return Exit[NoneType, WatchError].failure(Self.E.expected(error^))


def _changed[R: HasWatch](unused: NoneType, mut env: R) -> _Changed[R.Item]:
    try:
        return _Changed[R.Item](env.watch_receiver()._try_retain_cursor())
    except error:
        return _Changed[R.Item](_watch_refusal(error))


def changed_effect[
    R: HasWatch, on_memory: def(MemoryError) thin -> WatchError
](mut construction: PreparedMemory,) -> Effect[NoneType, WatchError, R]:
    """Wait on R's existing receiver cursor, retaining its physical listener.

    Cancellation retires only the operation's aliases, preserving the selected
    receiver and its cursor for the next run. Native wake support is separate.
    """
    return Effect[NoneType, WatchError, R].pending_reason[
        NoneType, _Changed[R.Item], _changed[R], on_memory
    ](None, construction)


def _borrow_and_update[
    R: HasWatch
](
    unused: NoneType,
    mut env: R,
) -> Exit[
    Optional[WatchView[R.Item]], WatchError
]:
    try:
        return Exit[Optional[WatchView[R.Item]], WatchError].success(
            env.watch_receiver().borrow_and_update()
        )
    except error:
        return Exit[Optional[WatchView[R.Item]], WatchError].failure(
            _watch_refusal(error)
        )


def borrow_and_update_effect[
    R: HasWatch, on_memory: def(MemoryError) thin -> WatchError
](
    mut construction: PreparedMemory,
) -> Effect[
    Optional[WatchView[R.Item]], WatchError, R
]:
    """Retain the latest version through R, then atomically advance its cursor.
    """
    return Effect[Optional[WatchView[R.Item]], WatchError, R].leaf_reason[
        NoneType, _borrow_and_update[R], on_memory
    ](None, construction)


comptime PreparedWatchSender[T: Movable & Deinitable] = WatchSender[T]
comptime PreparedWatchReceiver[T: Movable & Deinitable] = WatchReceiver[T]
comptime PreparedWatchPublication[T: Movable & Deinitable] = WatchPublication[T]
comptime PreparedWatchView[T: Movable & Deinitable] = WatchView[T]


struct _WatchControlRegion:
    pass


struct _WatchListenerRegion:
    pass


struct _WatchVersionRegion:
    pass


def prepared_watch_storage_bytes[
    T: Movable & Deinitable
](receivers: Int, versions: Int) raises MemoryError -> Int:
    """Layout bytes for control, listener, and version regions of one watch."""
    var control = PreparedMemory.storage_bytes(
        1, size_of[_State[T]](), align_of[_State[T]]()
    )
    var listener_bytes = PreparedMemory.storage_bytes(
        receivers, size_of[_Listener](), align_of[_Listener]()
    )
    var version_bytes = PreparedMemory.storage_bytes(
        versions, size_of[T](), align_of[T]()
    )
    if control > Int.max - listener_bytes:
        raise MemoryError(MemoryError.InvalidLayout)
    var total = control + listener_bytes
    if total > Int.max - version_bytes:
        raise MemoryError(MemoryError.InvalidLayout)
    return total + version_bytes


@fieldwise_init
struct PreparedWatchPool[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Startup-provisioned reusable watch states and their physical backing."""

    var _control: PreparedMemory
    var _listeners: PreparedMemory
    var _versions: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    @staticmethod
    def storage_bytes(
        watches: Int, receivers: Int, versions: Int
    ) raises MemoryError -> Int:
        if watches <= 0 or receivers <= 0 or versions <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        if receivers > Int.max // watches or versions > Int.max // watches:
            raise MemoryError(MemoryError.InvalidLayout)
        var c = PreparedMemory.storage_bytes(
            watches, size_of[_State[Self.T]](), align_of[_State[Self.T]]()
        )
        var l = PreparedMemory.storage_bytes(
            watches * receivers, size_of[_Listener](), align_of[_Listener]()
        )
        var v = PreparedMemory.storage_bytes(
            watches * versions, size_of[Self.T](), align_of[Self.T]()
        )
        if c > Int.max - l or (c + l) > Int.max - v:
            raise MemoryError(MemoryError.InvalidLayout)
        return c + l + v

    @staticmethod
    def prepare(
        plan: MemoryPlan, watches: Int, receivers: Int, versions: Int
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(watches, receivers, versions)
        var control = plan.partition(
            Partition[_WatchControlRegion](
                watches, size_of[_State[Self.T]](), align_of[_State[Self.T]]()
            )
        )
        var listeners = plan.partition(
            Partition[_WatchListenerRegion](
                watches * receivers, size_of[_Listener](), align_of[_Listener]()
            )
        )
        var version_region = plan.partition(
            Partition[_WatchVersionRegion](
                watches * versions, size_of[Self.T](), align_of[Self.T]()
            )
        )
        return Self(
            control._memory.try_clone(),
            listeners._memory.try_clone(),
            version_region._memory.try_clone(),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._control.try_clone(),
            self._listeners.try_clone(),
            self._versions.try_clone(),
        )

    def try_watch(
        self, var initial: Self.T
    ) -> Outcome[
        Tuple[PreparedWatchSender[Self.T], PreparedWatchReceiver[Self.T]],
        WatchRefusal[Self.T],
    ]:
        """Admit one watch, returning the original initial value on refusal."""
        return prepared_watch(
            self._control, self._listeners, self._versions, initial^
        )
