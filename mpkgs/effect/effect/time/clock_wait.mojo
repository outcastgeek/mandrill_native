"""R-funded deterministic timers with owned tick acknowledgements.

The standard library supplies locking and arithmetic; these are Effect timer
records, not a thread/runtime implementation. Native AsyncRT's blocking timeout
has no fallible R-funded registration API and is deliberately not substituted.
"""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.builtin._coroutine import AnyCoroutine, _coro_resume_fn, _suspend_async
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot, SlotLease
from .schedule import Clock, Duration
from ..runtime.poll import (
    PendingOperation,
    RunContext,
    ContinuationAcknowledgment,
)
from ..runtime.wake import _RunWake, _schedule_resume
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
)
from ..core.computation import Effect, HasMemory
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


struct ClockWaitError(ImplicitlyCopyable, Movable, Writable):
    var code: Int
    var memory_code: Int
    var requested: Int
    var available: Int
    var resource: Int
    var control: Bool
    var key: UInt64
    var region: UInt64
    comptime Memory = 1
    comptime Overflow = 2
    comptime Interrupted = 3
    comptime Consumed = 4
    comptime DriverLost = 5

    def __init__(
        out self,
        code: Int,
        memory_code: Int = 0,
        requested: Int = 0,
        available: Int = 0,
        resource: Int = 0,
        control: Bool = False,
        key: UInt64 = 0,
        region: UInt64 = 0,
    ):
        self.code = code
        self.memory_code = memory_code
        self.requested = requested
        self.available = available
        self.resource = resource
        self.control = control
        self.key = key
        self.region = region


def _memory(error: MemoryError) -> ClockWaitError:
    return ClockWaitError(
        ClockWaitError.Memory,
        error.code,
        error.requested,
        error.available,
        error.resource,
        error.control,
        error.key,
        error.region,
    )


struct _Timer(Movable):
    var deadline: Duration
    var previous: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var next: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var linked: Bool
    var elapsed: Bool
    var settlement: Optional[SharedSlot[_Advance]]
    var waiter: Optional[AnyCoroutine]
    var driver_wake: Optional[_RunWake]

    def __init__(out self, deadline: Duration):
        self.deadline = deadline
        self.previous = None
        self.next = None
        self.linked = False
        self.elapsed = False
        self.settlement = None
        self.waiter = None
        self.driver_wake = None


struct _Advance(Movable):
    var previous: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var next: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var linked: Bool
    var acknowledged: Bool

    def __init__(out self):
        self.previous = None
        self.next = None
        self.linked = False
        self.acknowledged = True


struct _State(Movable):
    var gate: BlockingSpinLock
    var now: Duration
    var timers: Optional[Pointer[_Timer, MutUnsafeUntrackedOrigin]]
    var advances: Optional[Pointer[_Advance, MutUnsafeUntrackedOrigin]]
    var last_advance: Optional[Pointer[_Advance, MutUnsafeUntrackedOrigin]]
    var pending: Int

    def __init__(out self, initial: Duration):
        self.gate = BlockingSpinLock()
        self.now = initial
        self.timers = None
        self.advances = None
        self.last_advance = None
        self.pending = 0


comptime _StatePointer = Pointer[_State, MutUnsafeUntrackedOrigin]


def _unlink_timer(
    state: _StatePointer, timer: Pointer[_Timer, MutUnsafeUntrackedOrigin]
):
    # SAFETY: caller owns the clock gate. ClockWait retains the timer's stable
    # admitted lease until unlink completes; the list holds no dangling owner.
    if not timer[].linked:
        return
    if case .some(previous) = timer[].previous:
        previous[].next = timer[].next
    else:
        state[].timers = timer[].next
    if case .some(next_timer) = timer[].next:
        next_timer[].previous = timer[].previous
    timer[].previous = None
    timer[].next = None
    timer[].linked = False
    state[].pending -= 1


def _unlink_advance(
    state: _StatePointer, advance: Pointer[_Advance, MutUnsafeUntrackedOrigin]
):
    # SAFETY: caller owns gate; advancement owner retains the stable record.
    if not advance[].linked:
        return
    if case .some(previous) = advance[].previous:
        previous[].next = advance[].next
    else:
        state[].advances = advance[].next
    if case .some(next_advance) = advance[].next:
        next_advance[].previous = advance[].previous
    else:
        state[].last_advance = advance[].previous
    advance[].previous = None
    advance[].next = None
    advance[].linked = False


struct ClockTick(ContinuationAcknowledgment, UnsafeAuditedCapture):
    """Move-only continuation acknowledgement; final release permits advance."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed counted native state/slot ownership, with no app pointees.

        Safe constructors reserve these fixed metadata records through R and
        preserve the same-clock pairing; destruction unlinks before release.
        Unsafe constructors explicitly require that custody invariant.
        """
        pass

    var _state: Optional[SharedSlot[_State]]
    var _advance: Optional[SharedSlot[_Advance]]

    def __init__(out self):
        self._state = None
        self._advance = None

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State],
        var unsafe_advance: SharedSlot[_Advance],
    ):
        """Unsafe: transfer one issued tick for these same-clock records.

        The advance must be awaiting exactly this acknowledgement. Only the
        registered timer's successful poll may transfer this pair.
        """
        self._state = unsafe_state^
        self._advance = unsafe_advance^

    def __deinit__(deinit self):
        if case .some(state) = self._state:
            with BlockingScopedLock(state._unsafe_mut_pointer()[].gate):
                if case .some(advance) = self._advance:
                    advance._unsafe_mut_pointer()[].acknowledged = True
        _ = self._state
        _ = self._advance


struct ClockWait(PendingOperation, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed counted native state/slot ownership, with no app pointees.

        Safe constructors reserve these fixed metadata records through R and
        preserve the same-clock pairing; destruction unlinks before release.
        Unsafe constructors explicitly require that custody invariant.
        """
        pass

    comptime A = ClockTick
    comptime E = ClockWaitError
    var _state: Optional[SharedSlot[_State]]
    var _timer: Optional[SlotLease[_Timer]]
    var _done: Bool

    def __init__(out self):
        self._state = None
        self._timer = None
        self._done = False

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State],
        var unsafe_timer: SlotLease[_Timer],
    ):
        """Unsafe: transfer the exclusive timer linked once in this state.

        Timer layout must be _Timer and its registration/pending count must
        already be committed under this same clock's gate.
        """
        self._state = unsafe_state^
        self._timer = unsafe_timer^
        self._done = False

    def _retire(mut self):
        var retired: Optional[SharedSlot[_Advance]] = None
        if case .some(state) = self._state:
            var pointer = state._unsafe_mut_pointer()
            with BlockingScopedLock(pointer[].gate):
                if case .some(ref timer) = self._timer:
                    var pointer_to_timer = Pointer[_Timer, MutUnsafeUntrackedOrigin](
                        unsafe_from_address=timer.address()
                    )
                    _unlink_timer(pointer, pointer_to_timer)
                    # Ownership mutation must go through the actual lease ref,
                    # never an rvalue field projected from an untracked pointer.
                    ref record = timer.value()
                    if record.settlement:
                        record.settlement.value()._unsafe_mut_pointer()[].acknowledged = (
                            True
                        )
                        retired = record.settlement.take()
        _ = retired^
        self._timer = None
        self._state = None

    def __deinit__(deinit self):
        self._retire()

    def cancelled(self) -> ClockWaitError:
        return ClockWaitError(ClockWaitError.Interrupted)

    def driver_lost(self) -> ClockWaitError:
        return ClockWaitError(ClockWaitError.DriverLost)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[ClockTick, ClockWaitError]]:
        if self._done:
            return Outcome[ClockTick, ClockWaitError].failure(
                ClockWaitError(ClockWaitError.Consumed)
            )
        if context.interrupted():
            self._retire()
            self._done = True
            return Outcome[ClockTick, ClockWaitError].failure(self.cancelled())
        if not self._timer:
            self._done = True
            return Outcome[ClockTick, ClockWaitError].success(ClockTick())
        var ready = False
        var wake_refusal: Optional[MemoryError] = None
        if case .some(state) = self._state:
            with BlockingScopedLock(state._unsafe_mut_pointer()[].gate):
                if case .some(ref timer) = self._timer:
                    ref record = timer.value()
                    ready = record.elapsed
                    if not ready:
                        try:
                            context._arm_wake(record.driver_wake)
                        except error:
                            wake_refusal = error^
        if case .some(var refused) = wake_refusal^:
            self._retire()
            self._done = True
            return Outcome[ClockTick, ClockWaitError].failure(_memory(refused))
        if not ready:
            return None
        var state = self._state.take()
        var timer = self._timer.take()
        var settlement = timer.value().settlement.take()
        self._done = True
        return Outcome[ClockTick, ClockWaitError].success(
            ClockTick(unsafe_state=state^, unsafe_advance=settlement^)
        )

    @inline(.always)
    def _register_native(mut self, handle: AnyCoroutine):
        var state = self._state.value()._unsafe_mut_pointer()
        var elapsed: Bool
        with BlockingScopedLock(state[].gate):
            ref timer = self._timer.value().value()
            elapsed = timer.elapsed
            if not elapsed:
                timer.waiter = handle
        if elapsed:
            _coro_resume_fn(handle)

    @inline(.always)
    def __await__(mut self) -> Outcome[ClockTick, ClockWaitError]:
        """Await elapsed time and transfer the existing tick acknowledgement."""
        var context = RunContext()
        var ready = self.poll(context)
        if not ready:

            @inline(.always)
            def register(handle: AnyCoroutine) {mut self}:
                self._register_native(handle)

            _suspend_async(register)
            ready = self.poll(context)
        if case .some(var outcome) = ready^:
            return outcome^
        return Outcome[ClockTick, ClockWaitError].failure(self.driver_lost())


struct ClockAdvance(Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        # Closed clock metadata: both intrusive pointers are kept live by the
        # owning state/entry slots. Drop unlinks the entry before its owners
        # retire. No borrowed application payload or callback is retained.
        pass

    var _state: SharedSlot[_State]
    var _entry: Optional[SharedSlot[_Advance]]
    var _duration: Duration
    var _target: Optional[Duration]
    var _done: Bool

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State],
        var unsafe_entry: SharedSlot[_Advance],
        duration: Duration,
    ):
        """Unsafe: transfer a same-clock advance linked exactly once in its queue.

        The entry must contain initialized _Advance and retain its own physical
        admission until withdrawal, completion, or final outstanding tick.
        """
        self._state = unsafe_state^
        self._entry = unsafe_entry^
        self._duration = duration
        self._target = None
        self._done = False

    def __deinit__(deinit self):
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            if case .some(entry) = self._entry:
                _unlink_advance(state, entry._unsafe_mut_pointer())

        _ = self._state

    def poll(mut self) raises ClockWaitError -> Bool:
        if self._done:
            return True
        var state = self._state._unsafe_mut_pointer()
        guard case .some(held) = self._entry else:
            return True
        var entry = held._unsafe_mut_pointer()
        var wake: Optional[AnyCoroutine] = None
        var driver_wake: Optional[_RunWake] = None
        var complete = False
        with BlockingScopedLock(state[].gate):
            if not entry[].acknowledged:
                return False
            guard case .some(first) = state[].advances else:
                return False
            if Int(first) != Int(entry):
                return False
            if not self._target:
                try:
                    self._target = state[].now.checked_add(self._duration)
                except error:
                    _unlink_advance(state, entry)
                    self._done = True
                    self._entry = None
                    raise ClockWaitError(ClockWaitError.Overflow)
            var target = self._target.take()
            self._target = target
            if (
                state[].timers
                and not target < state[].timers.value()[].deadline
            ):
                var timer = state[].timers.value()
                try:
                    var settlement = self._entry.value().try_clone()
                    _unlink_timer(state, timer)
                    state[].now = timer[].deadline
                    entry[].acknowledged = False
                    timer[].settlement = settlement^
                    timer[].elapsed = True
                    wake = timer[].waiter
                    timer[].waiter = None
                    driver_wake = (
                        timer[]
                        .driver_wake.take() if timer[]
                        .driver_wake else None
                    )
                except error:
                    _unlink_advance(state, entry)
                    self._done = True
                    self._entry = None
                    raise _memory(error)
            else:
                state[].now = target
                _unlink_advance(state, entry)
                self._done = True
                self._entry = None
                complete = True
        if case .some(handle) = wake:
            _coro_resume_fn(handle)
        if case .some(ref signal) = driver_wake:
            signal.notify()
        return complete

    @inline(.always)
    def __await__(mut self) raises ClockWaitError:
        """Cooperatively drive the existing advancement and tick handshake."""
        while not self.poll():
            _suspend_async(_schedule_resume)


struct PreparedClock(Clock, UnsafeAuditedCapture):
    """Shared deterministic clock; timer/advance records come from supplied R.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed counted native state/slot ownership, with no app pointees.

        Safe constructors reserve these fixed metadata records through R and
        preserve the same-clock pairing; destruction unlinks before release.
        Unsafe constructors explicitly require that custody invariant.
        """
        pass

    var _state: SharedSlot[_State]

    def __init__(
        out self, memory: PreparedMemory, initial: Duration = Duration()
    ) raises ClockWaitError:
        try:
            var slot = memory.reserve[_State]()
            self._state = slot^.initialize(_State(initial)).share()
        except error:
            raise _memory(error)

    def try_clone(self) raises ClockWaitError -> Self:
        try:
            return Self(unsafe_state=self._state.try_clone())
        except error:
            raise _memory(error)

    def __init__(out self, *, var unsafe_state: SharedSlot[_State]):
        """Unsafe: transfer one retained initialized _State owner."""
        self._state = unsafe_state^

    def now(self) -> Duration:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            return state[].now

    def pending(self) -> Int:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            return state[].pending

    def sleep(
        self, memory: PreparedMemory, duration: Duration
    ) raises ClockWaitError -> ClockWait:
        if duration == Duration():
            return ClockWait()
        var state: SharedSlot[_State]
        var timer: SlotLease[_Timer]
        try:
            state = self._state.try_clone()
            var reservation = memory.reserve[_Timer]()
            timer = reservation^.initialize(_Timer(Duration()))
        except error:
            raise _memory(error)
        var pointer = state._unsafe_mut_pointer()
        with BlockingScopedLock(pointer[].gate):
            var deadline: Duration
            try:
                deadline = pointer[].now.checked_add(duration)
            except error:
                raise ClockWaitError(ClockWaitError.Overflow)
            var record = Pointer[_Timer, MutUnsafeUntrackedOrigin](
                unsafe_from_address=timer.address()
            )
            record[].deadline = deadline
            var cursor = pointer[].timers
            var previous: Optional[Pointer[_Timer, MutUnsafeUntrackedOrigin]] = None
            while case .some(current) = cursor:
                if deadline < current[].deadline:
                    break
                previous = current
                cursor = current[].next
            record[].previous = previous
            record[].next = cursor
            if case .some(before) = previous:
                before[].next = record
            else:
                pointer[].timers = record
            if case .some(after) = cursor:
                after[].previous = record
            record[].linked = True
            pointer[].pending += 1
            return ClockWait(unsafe_state=state^, unsafe_timer=timer^)

    def advance(
        self, memory: PreparedMemory, duration: Duration
    ) raises ClockWaitError -> ClockAdvance:
        var state: SharedSlot[_State]
        var entry: SharedSlot[_Advance]
        try:
            state = self._state.try_clone()
            var slot = memory.reserve[_Advance]()
            entry = slot^.initialize(_Advance()).share()
        except error:
            raise _memory(error)
        var pointer = state._unsafe_mut_pointer()
        with BlockingScopedLock(pointer[].gate):
            var record = entry._unsafe_mut_pointer()
            record[].previous = pointer[].last_advance
            if case .some(last) = pointer[].last_advance:
                last[].next = record
            else:
                pointer[].advances = record
            pointer[].last_advance = record
            record[].linked = True
            return ClockAdvance(
                unsafe_state=state^, unsafe_entry=entry^, duration=duration
            )


def _reason[E: Movable & Deinitable](error: ClockWaitError) -> FailureReason[E]:
    if error.code == ClockWaitError.Memory:
        return FailureReason[E].refused(
            Refusal.from_memory(
                MemoryError(
                    error.memory_code,
                    error.requested,
                    error.available,
                    resource=error.resource,
                    control=error.control,
                    key=error.key,
                    region=error.region,
                )
            )
        )
    if error.code == ClockWaitError.Interrupted:
        return FailureReason[E].interrupted()
    if error.code == ClockWaitError.Overflow:
        return FailureReason[E].defected(
            Defect.library(LibraryDefect.ClockDeadlineOverflow)
        )
    return FailureReason[E].defected(
        Defect(error.code, "clock wait lifecycle violation")
    )


struct ClockSleep[Domain: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    """Unclassified, cancellable wait for use in an owned graph/schedule."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Owned wait metadata plus an optional bounded application reason."""
        require_owned_capture[Self.Domain]()

    comptime A = ClockTick
    comptime E = FailureReason[Self.Domain]
    var _wait: Optional[ClockWait]
    var _refusal: Optional[Self.E]

    def __init__(
        out self,
        *,
        var unsafe_wait: Optional[ClockWait],
        var unsafe_refusal: Optional[Self.E],
    ):
        """Unsafe: exactly one arm is initialized, as established by prepare."""
        self._wait = unsafe_wait^
        self._refusal = unsafe_refusal^

    @staticmethod
    def prepare(
        clock: PreparedClock, memory: PreparedMemory, duration: Duration
    ) -> Self:
        try:
            return Self(
                unsafe_wait=clock.sleep(memory, duration), unsafe_refusal=None
            )
        except error:
            return Self(
                unsafe_wait=None, unsafe_refusal=_reason[Self.Domain](error)
            )

    def cancelled(self) -> Self.E:
        return FailureReason[Self.Domain].interrupted()

    def request_interrupt(mut self):
        if self._wait:
            # Dropping the owning wait unlinks the timer before publication.
            self._wait = None
            self._refusal = self.cancelled()

    def driver_lost(self) -> Self.E:
        return FailureReason[Self.Domain].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[ClockTick, Self.E]]:
        if case .some(var refused) = self._refusal^:
            self._refusal = None
            return Outcome[ClockTick, Self.E].failure(refused^)
        self._refusal = None
        if case .some(ref wait) = self._wait:
            var ready = wait.poll(context)
            if case .some(var outcome) = ready^:
                self._wait = None
                try:
                    return Outcome[ClockTick, Self.E].success(outcome^.take())
                except error:
                    return Outcome[ClockTick, Self.E].failure(
                        _reason[Self.Domain](error)
                    )
            return None
        return Outcome[ClockTick, Self.E].failure(
            _reason[Self.Domain](ClockWaitError(ClockWaitError.Consumed))
        )


trait HasPreparedClock(Movable):
    """R selects the owning deterministic wait capability independently of time reads.
    """

    def wait_clock(ref self) -> ref[self] PreparedClock:
        ...


def _sleep_factory[
    R: HasMemory & HasPreparedClock, E: Movable & Deinitable
](duration: Duration, mut environment: R) -> ClockSleep[E]:
    return ClockSleep[E].prepare(
        environment.wait_clock(), environment.memory(), duration
    )


def sleep_tick[
    R: HasMemory & HasPreparedClock,
    E: Movable & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](duration: Duration, mut construction: PreparedMemory) -> Effect[
    ClockTick, E, R
]:
    """Describe a cold timer selected through R; deliver an owned acknowledgement.

    All timer storage/retention is admitted before registration. Holding the
    successful ClockTick intentionally holds prepared advancement pending.
    Ordinary unit sleep requires the interpreter to retain that acknowledgement
    until its next native wait/outcome; this operation exposes custody explicitly.
    """
    return Effect[ClockTick, E, R].pending_reason[
        Duration, ClockSleep[E], _sleep_factory[R, E], on_memory
    ](duration, construction)


comptime ClockFuture = ClockWait
comptime TestClockAdvance = ClockAdvance
comptime PreparedClockAdvance = ClockAdvance
comptime PreparedClockError = ClockWaitError
comptime PreparedClockTick = ClockTick
comptime PreparedClockWait = ClockWait
