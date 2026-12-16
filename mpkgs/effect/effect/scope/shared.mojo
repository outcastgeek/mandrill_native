"""Counted scope authority and one canonical close drain/report.

Handle clones retain identity, not independent cleanup authority. Metadata gates
never span a release callback or a child poll.
"""
from ..core.defect import LibraryDefect
from .owner import (
    ScopeOwner,
    ScopeFinalization,
    _Registration,
    _StandaloneSync,
    _prepare_standalone,
    _poll_standalone_sync,
    retain_cleanup_failure,
    _StandaloneRelease,
    _poll_standalone_release,
    _lose_standalone_release,
    _ScopeMetadata,
    _ScopeMetadataGate,
    _RegistrationPromise,
    _poll_metadata_close,
    _ScopeWaitRecord,
    _reserve_metadata_registration,
)
from ..core.outcome import (
    PrimaryOutcome,
    FailureReason,
    Defect,
    Refusal,
    Outcome,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    ErasedLease,
    Reservation,
)
from ..runtime.poll import RunContext, PendingOperation, ComposedOperation
from ..core.computation import Effect, HasMemory
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from ..runtime.wake import _schedule_resume
from .close_driver import _ScopeCloseDriver


@fieldwise_init
struct ScopeCloseStatus(Equatable, ImplicitlyCopyable, Movable):
    comptime Clean = 1
    comptime Failed = 2
    var kind: Int

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind


comptime _SharedScopeState[E: Movable & Deinitable] = _ScopeMetadata[E]
comptime _SharedScopeGate[
    E: Movable & Deinitable, origin: ImmOrigin
] = _ScopeMetadataGate[E, origin]
comptime ScopeEntryPromise[E: Movable & Deinitable] = _RegistrationPromise[E]


struct SharedScope[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _state: SharedSlot[_SharedScopeState[Self.E]]

    def __init__(
        out self, *, var unsafe_state: SharedSlot[_SharedScopeState[Self.E]]
    ):
        self._state = unsafe_state^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def prepare(
        memory: PreparedMemory, capacity: Int
    ) raises MemoryError -> Self:
        require_owned_capture[Self.E]()
        if capacity < 0:
            raise MemoryError(MemoryError.InvalidRange)
        return Self._prepare_in(memory, memory, capacity)

    @staticmethod
    def _prepare_in(
        storage: PreparedMemory, application: PreparedMemory, capacity: Int
    ) raises MemoryError -> Self:
        require_owned_capture[Self.E]()
        if capacity < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var reservation = storage.reserve[_SharedScopeState[Self.E]]()
        var root = application.try_clone()
        return Self(
            unsafe_state=reservation
            ^.initialize(
                _SharedScopeState[Self.E](root^, capacity, storage.try_clone())
            ).share()
        )

    @staticmethod
    def from_owner(
        mut owner: ScopeOwner[Self.E], memory: PreparedMemory
    ) raises MemoryError -> Self:
        """Retain a handle; the original lexical owner still ends its lifetime.
        """
        require_owned_capture[Self.E]()
        owner._promote_metadata(memory)
        return Self(unsafe_state=owner._metadata.value().try_clone())

    def _capture_cleanup_context(self, context: RunContext) raises MemoryError:
        var captured = context._cleanup_context()
        var gate = _SharedScopeGate(Pointer(to=self._state))
        # Root setup invokes this before the body receives the scope handle.
        if not gate.state[].cleanup_context:
            gate.state[].cleanup_context = captured^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._state.try_clone())

    def closed(self) -> Optional[ScopeCloseStatus]:
        """Observe settlement without starting close or consuming its report."""
        var gate = _SharedScopeGate(Pointer(to=self._state))
        if gate.state[].phase == 2:
            return ScopeCloseStatus(gate.state[].status)
        return None

    def close[
        R: HasMemory & Deinitable, on_memory: def(MemoryError) thin -> Self.E
    ](self, mut construction: PreparedMemory) -> Effect[
        ScopeCloseStatus, Self.E, R
    ]:
        return close_scope[Self.E, R, on_memory](self, construction)

    def closed_effect[
        R: HasMemory & Deinitable, on_memory: def(MemoryError) thin -> Self.E
    ](self, mut construction: PreparedMemory) -> Effect[
        ScopeCloseStatus, Self.E, R
    ]:
        return await_closed[Self.E, R, on_memory](self, construction)

    def closed_wait(
        self, memory: PreparedMemory
    ) raises MemoryError -> ScopeClosedWait[Self.E]:
        """Admit an owning native waiter; dropping it never closes this scope.
        """
        return ScopeClosedWait[Self.E].prepare(self, memory)

    def close_operation(
        self, memory: PreparedMemory
    ) raises MemoryError -> ScopeCloseOperation[Self.E]:
        """Admit native drain custody and its acknowledgement before close starts.
        """
        var waiter = self.closed_wait(memory)
        var driver = _ScopeCloseDriver[Self.E].prepare(self._state, memory)
        return ScopeCloseOperation[Self.E](waiter^, driver^)

    def is_open(self) -> Bool:
        var gate = _SharedScopeGate(Pointer(to=self._state))
        return gate.state[].phase == 0

    def _unsafe_begin_close(
        self, var primary: PrimaryOutcome[Self.E]
    ) -> Optional[PrimaryOutcome[Self.E]]:
        var gate = _SharedScopeGate(Pointer(to=self._state))
        if gate.state[].phase == 0:
            gate.state[].phase = 1
            gate.state[].report = ScopeFinalization[Self.E](primary^)
            return None
        return primary^

    def begin_close(self, var primary: PrimaryOutcome[Self.E]):
        """The first closer installs the primary; later closers join its drain.
        """
        var rejected = self._unsafe_begin_close(primary^)
        _ = rejected^

    def poll_close(self, mut context: RunContext) -> Optional[ScopeCloseStatus]:
        """Drive one canonical drain step outside the metadata gate."""
        if _poll_metadata_close(self._state, context, True):
            return self.closed()
        return None

    def _unsafe_settle_driver_loss(self) -> Bool:
        var context = RunContext()
        return _poll_metadata_close(self._state, context, False)

    def _unsafe_owner_facade(self) raises MemoryError -> ScopeOwner[Self.E]:
        """A legacy builder view retaining the same head/capacity authority."""
        return ScopeOwner[Self.E]._unsafe_metadata_facade(self._state)

    def _unsafe_take_report(self) -> Optional[ScopeFinalization[Self.E]]:
        """Enclosing owner only: transfer canonical errors once after settlement.

        Ordinary shared closers observe status; they must not steal the
        enclosing scoped owner's affine errors.
        """
        var gate = _SharedScopeGate(Pointer(to=self._state))
        if gate.state[].phase != 2 or not gate.state[].report:
            return None
        return gate.state[].report.take()

    def _reserve_registration(
        self, memory: PreparedMemory
    ) raises MemoryError -> Reservation[_Registration[Self.E]]:
        return _reserve_metadata_registration(self._state, memory)

    def reserve_entry(
        self, *, allow_closed: Bool = True
    ) raises MemoryError -> ScopeEntryPromise[Self.E]:
        return _RegistrationPromise[Self.E].reserve(self._state, allow_closed)

    def _unsafe_accept(
        self, var entry: ErasedLease
    ) -> Tuple[Int, Optional[ErasedLease]]:
        var gate = _SharedScopeGate(Pointer(to=self._state))
        if gate.state[].phase != 0:
            return 1, entry^
        if (
            gate.state[].registered + gate.state[].reserved
            >= gate.state[].capacity
        ):
            return 2, entry^
        var pointer = entry._unsafe_data().unsafe_bitcast[
            _Registration[Self.E]
        ]()
        if gate.state[].head:
            pointer[].previous = gate.state[].head.take()
        gate.state[].head = entry^
        gate.state[].registered += 1
        return 0, None

    def register_release[
        C: Movable & Deinitable,
        Op: PendingOperation,
        make: def(C, PrimaryOutcome[Self.E]) thin -> Op,
    ](
        self,
        memory: PreparedMemory,
        var capture: C,
    ) raises MemoryError -> SharedRegistration[C, Op, Self.E, make]:
        """Admit a cold registration; poll settles rejected releases under protection.
        """
        return SharedRegistration[C, Op, Self.E, make].prepare(
            self, memory, capture^
        )

    def add_finalizer[
        F: def(PrimaryOutcome[Self.E]) raises FailureReason[Self.E] -> None
    ](
        self,
        memory: PreparedMemory,
        var release: F,
    ) raises FailureReason[
        Self.E
    ]:
        """Preadmit before registration; Full/Closed settle this release immediately.
        """
        var local = ScopeOwner[Self.E](suspending_releases=True)
        if not self._state.value().memory._shares_allocation(memory):
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.InvalidLayout)
            )
        var entry: ErasedLease
        try:
            if self._state.value().cleanup_context:
                local._cleanup_context = (
                    self._state.value()
                    .cleanup_context.value()
                    ._cleanup_context()
                )
            var admitted = _prepare_standalone[_StandaloneSync[F], Self.E](
                local,
                memory,
                unsafe_registration=self._reserve_registration(memory),
            )
            entry = admitted.install(
                _StandaloneSync(release^), _poll_standalone_sync[Self.E, F]
            )
        except error:
            raise FailureReason[Self.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var gate = _SharedScopeGate(Pointer(to=self._state))
        if (
            gate.state[].phase == 0
            and gate.state[].registered + gate.state[].reserved
            < gate.state[].capacity
        ):
            var pointer = entry._unsafe_data().unsafe_bitcast[
                _Registration[Self.E]
            ]()
            if gate.state[].head:
                pointer[].previous = gate.state[].head.take()
            gate.state[].head = entry^
            gate.state[].registered += 1
            return
        var primary = PrimaryOutcome[Self.E].defected(
            Defect.library(LibraryDefect.ScopeRegistrationClosed)
        )
        if gate.state[].phase == 0:
            primary = PrimaryOutcome[Self.E].refused(
                Refusal(1, 0, 0, MemoryError.NoSlot)
            )
        _ = gate^
        local._accept_standalone(entry^)
        var report = local.close_collect(primary^)
        var reason = report^.into_reason()
        if reason:
            raise reason.take()


struct SharedRegistration[
    C: Movable & Deinitable,
    Op: PendingOperation,
    EType: Movable & Deinitable,
    make: def(C, PrimaryOutcome[EType]) thin -> Op,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Self.EType]
    var _scope: SharedScope[Self.EType]
    var _entry: Optional[ErasedLease]
    var _report: Optional[ScopeFinalization[Self.EType]]
    var _done: Bool

    def __init__(
        out self,
        *,
        var unsafe_scope: SharedScope[Self.EType],
        var unsafe_entry: ErasedLease,
    ):
        self._scope = unsafe_scope^
        self._entry = unsafe_entry^
        self._report = None
        self._done = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert Self.Op.A == NoneType, "release must return None"
        comptime assert (
            Self.Op.E == FailureReason[Self.EType]
        ), "release error must match domain"
        require_owned_capture[Self.C]()
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.EType]()

    @staticmethod
    def prepare(
        scope: SharedScope[Self.EType],
        memory: PreparedMemory,
        var capture: Self.C,
        var cleanup_context: Optional[RunContext] = None,
        *,
        var unsafe_resource_memory: Optional[PreparedMemory] = None,
    ) raises MemoryError -> Self:
        Self.audit_capture()
        if not scope._state.value().memory._shares_allocation(memory):
            raise MemoryError(MemoryError.InvalidLayout)
        var local = ScopeOwner[Self.EType](suspending_releases=True)
        if cleanup_context:
            local._cleanup_context = cleanup_context.take()
        elif scope._state.value().cleanup_context:
            local._cleanup_context = (
                scope._state.value().cleanup_context.value()._cleanup_context()
            )
        var controls = memory.try_clone()
        if unsafe_resource_memory:
            controls = unsafe_resource_memory.take()
        var admitted = _prepare_standalone[
            _StandaloneRelease[Self.C, Self.Op], Self.EType
        ](
            local,
            controls,
            unsafe_registration=scope._reserve_registration(controls),
        )
        var retained = scope.try_clone()
        var entry = admitted.install(
            _StandaloneRelease[Self.C, Self.Op](capture^, None),
            _poll_standalone_release[Self.EType, Self.C, Self.Op, Self.make],
            _lose_standalone_release[Self.EType, Self.C, Self.Op],
        )
        return Self(unsafe_scope=retained^, unsafe_entry=entry^)

    def __deinit__(deinit self):
        if not self._done and self._report:
            var lost = self.settle_driver_loss()
            _ = lost^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        # Rejected registration is already protected cleanup. Before acceptance,
        # the driver owns cancellation and may retire this cold operation.
        pass

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self._done:
            return None
        if not self._report:
            var code, rejected = self._scope._unsafe_accept(self._entry.take())
            if code == 0:
                self._done = True
                return Outcome[NoneType, Self.E].success(None)
            self._entry = rejected^
            var primary = PrimaryOutcome[Self.EType].defected(
                Defect.library(LibraryDefect.ScopeRegistrationClosed)
            )
            if code == 2:
                primary = PrimaryOutcome[Self.EType].refused(
                    Refusal(1, 0, 0, MemoryError.NoSlot)
                )
            self._report = ScopeFinalization[Self.EType](primary^)
        var pointer = (
            self._entry.value()
            ._unsafe_data()
            .unsafe_bitcast[_Registration[Self.EType]]()
        )
        var depth = context.mask_depth
        context.mask_depth = max(depth, 1)
        var ready = pointer[].poll(
            pointer[].storage._unsafe_data(),
            self._report.value().primary,
            context,
        )
        context.mask_depth = depth
        if not ready:
            return None
        try:
            _ = ready.take().take()
        except reason:
            retain_cleanup_failure(
                self._report.value().cleanups, reason^, pointer[].cleanup.take()
            )
        var retired = self._entry.take()
        _ = retired^
        self._done = True
        var report = self._report.take()
        var reason = report^.into_reason()
        if reason:
            return Outcome[NoneType, Self.E].failure(reason.take())
        return Outcome[NoneType, Self.E].success(None)

    def settle_driver_loss(mut self) -> Self.E:
        if self._report and self._entry:
            var pointer = (
                self._entry.value()
                ._unsafe_data()
                .unsafe_bitcast[_Registration[Self.EType]]()
            )
            var lost = pointer[].lose.value()(pointer[].storage._unsafe_data())
            if lost:
                retain_cleanup_failure(
                    self._report.value().cleanups,
                    lost.take(),
                    pointer[].cleanup.take(),
                )
            var retired = self._entry.take()
            _ = retired^
            self._done = True
            var report = self._report.take()
            var reason = report^.into_reason()
            if reason:
                return reason.take()
        return self.driver_lost()


struct ScopeClosedWait[Error: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = ScopeCloseStatus
    comptime E = FailureReason[Self.Error]
    var _scope: SharedScope[Self.Error]
    var _record: SharedSlot[_ScopeWaitRecord]

    def __init__(
        out self,
        *,
        var unsafe_scope: SharedScope[Self.Error],
        var unsafe_record: SharedSlot[_ScopeWaitRecord],
    ):
        self._scope = unsafe_scope^
        self._record = unsafe_record^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Error]()

    @staticmethod
    def prepare(
        scope: SharedScope[Self.Error], memory: PreparedMemory
    ) raises MemoryError -> Self:
        var held = scope.try_clone()
        var record = (
            memory.reserve[_ScopeWaitRecord]()
            .initialize(_ScopeWaitRecord())
            .share()
        )
        # Intrusive links never own a callback or the scope. This owner unlinks
        # while retaining both exact headers, before releasing either one.
        var pointer = record._unsafe_mut_pointer()
        var gate = _SharedScopeGate(Pointer(to=held._state))
        if gate.state[].phase != 2:
            pointer[].next = gate.state[].waiters
            if case .some(head) = gate.state[].waiters:
                head[].previous = pointer
            pointer[].linked = True
            gate.state[].waiters = pointer
        _ = gate^
        return Self(unsafe_scope=held^, unsafe_record=record^)

    def __deinit__(deinit self):
        var gate = _SharedScopeGate(Pointer(to=self._scope._state))
        var pointer = self._record._unsafe_mut_pointer()
        if pointer[].linked:
            if case .some(previous) = pointer[].previous:
                previous[].next = pointer[].next
            else:
                gate.state[].waiters = pointer[].next
            if case .some(next) = pointer[].next:
                next[].previous = pointer[].previous
            pointer[].linked = False
            pointer[].next = None
            pointer[].previous = None
        _ = gate^
        # Wake and coroutine owners are retired only after metadata unlock.

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def _poll_status(
        mut self, mut context: RunContext
    ) raises MemoryError -> Optional[ScopeCloseStatus]:
        var gate = _SharedScopeGate(Pointer(to=self._scope._state))
        if gate.state[].phase == 2:
            return ScopeCloseStatus(gate.state[].status)
        context._arm_wake(self._record._unsafe_mut_pointer()[].wake)
        return None

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if context.interrupted():
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        try:
            var status = self._poll_status(context)
            if status:
                return Outcome[Self.A, Self.E].success(status.take())
        except error:
            return Outcome[Self.A, Self.E].failure(
                Self.E.refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        return None

    def _register(mut self, handle: AnyCoroutine):
        var gate = _SharedScopeGate(Pointer(to=self._scope._state))
        var ready = gate.state[].phase == 2
        if not ready:
            self._record._unsafe_mut_pointer()[].handle = handle
        _ = gate^
        _ = self._scope
        _ = self._record
        if ready:
            _schedule_resume(handle)

    @inline(.always)
    def __await__(mut self) -> ScopeCloseStatus:
        var status = self._scope.closed()
        if not status:

            @inline(.always)
            def register(handle: AnyCoroutine) {mut self}:
                self._register(handle)

            _suspend_async(register)
            status = self._scope.closed()
        # A waiter is resumed only after phase Closed has been published.
        return status.take()


struct ScopeCloseOperation[Error: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = ScopeCloseStatus
    comptime E = FailureReason[Self.Error]
    var _wait: ScopeClosedWait[Self.Error]
    var _driver: _ScopeCloseDriver[Self.Error]
    var _started: Bool
    var _owns_drain: Bool
    var _done: Bool

    def __init__(
        out self,
        var waiter: ScopeClosedWait[Self.Error],
        var driver: _ScopeCloseDriver[Self.Error],
    ):
        self._wait = waiter^
        self._driver = driver^
        self._started = False
        self._owns_drain = False
        self._done = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Error]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.ScopeCloseDriverDropped)
        )

    def settle_driver_loss(mut self) -> Self.E:
        if self._owns_drain and not self._done:
            self._driver.request_loss()
            self._driver.finish()
            self._done = True
        return self.driver_lost()

    def __deinit__(deinit self):
        if self._owns_drain and not self._done:
            self._driver.request_loss()
            self._driver.finish()
        _ = self._driver^
        _ = self._wait^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._done:
            return None
        if not self._started:
            if context.interrupted():
                self._done = True
                return Outcome[Self.A, Self.E].failure(self.cancelled())
            # Capture can refuse, so it precedes the irreversible close claim.
            try:
                self._driver.capture_context(context)
            except error:
                self._done = True
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
            var prior = self._wait._scope._unsafe_begin_close(
                PrimaryOutcome[Self.Error].succeeded()
            )
            self._owns_drain = not prior
            self._started = True
            _ = prior^
            if self._owns_drain:
                self._driver.activate()
        var depth = context.mask_depth
        context.mask_depth = max(depth, 1)
        var status: Optional[ScopeCloseStatus]
        try:
            status = self._wait._poll_status(context)
        except error:
            context.mask_depth = depth
            if self._owns_drain:
                self._driver.request_loss()
            self._driver.finish()
            self._done = True
            return Outcome[Self.A, Self.E].failure(
                Self.E.refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        context.mask_depth = depth
        if status:
            self._driver.finish()
            self._done = True
            return Outcome[Self.A, Self.E].success(status.take())
        return None


def _closed_factory[
    E: Movable & Deinitable, R: HasMemory
](
    scope: SharedScope[E], mut env: R, context: RunContext
) raises MemoryError -> ScopeClosedWait[E]:
    var work = context.work_memory(env.memory())
    return scope.closed_wait(work)


def _close_factory[
    E: Movable & Deinitable, R: HasMemory
](
    scope: SharedScope[E], mut env: R, context: RunContext
) raises MemoryError -> ScopeCloseOperation[E]:
    var work = context.work_memory(env.memory())
    return scope.close_operation(work)


def await_closed[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](scope: SharedScope[E], mut construction: PreparedMemory) -> Effect[
    ScopeCloseStatus, E, R
]:
    try:
        return Effect[ScopeCloseStatus, E, R].pending_reason_fallible[
            SharedScope[E], ScopeClosedWait[E], _closed_factory[E, R], on_memory
        ](scope.try_clone(), construction)
    except error:
        var refused = Effect[ScopeCloseStatus, E, R](on_memory)
        refused._refusal = error^
        return refused^


def close_scope[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](scope: SharedScope[E], mut construction: PreparedMemory) -> Effect[
    ScopeCloseStatus, E, R
]:
    try:
        var close = Effect[ScopeCloseStatus, E, R].pending_reason_fallible[
            SharedScope[E],
            ScopeCloseOperation[E],
            _close_factory[E, R],
            on_memory,
        ](scope.try_clone(), construction)
        return close^.uninterruptible(construction)
    except error:
        var refused = Effect[ScopeCloseStatus, E, R](on_memory)
        refused._refusal = error^
        return refused^


from ..memory.layout import MemoryLayout


def closed_wait_execution_layout[
    E: Movable & Deinitable, R: HasMemory & Deinitable
]() -> MemoryLayout:
    return (
        Effect[ScopeCloseStatus, E, R]
        .pending_execution_layout[ScopeClosedWait[E]]()
        .maximum(MemoryLayout.of[_ScopeWaitRecord]())
    )


def close_scope_execution_layout[
    E: Movable & Deinitable, R: HasMemory & Deinitable
]() -> MemoryLayout:
    return (
        Effect[ScopeCloseStatus, E, R]
        .pending_execution_layout[ScopeCloseOperation[E]]()
        .maximum(MemoryLayout.of[_ScopeWaitRecord]())
        .maximum(_ScopeCloseDriver[E].layout())
    )
