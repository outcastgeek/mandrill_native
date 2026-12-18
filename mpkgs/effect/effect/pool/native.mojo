"""Service-owned MAX children for background pool work; observers own no scope."""
from ..core.defect import LibraryDefect
from std.memory import ImmPointer
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.runtime._asyncrt import (
    create_task,
    RaisingTask,
    _AsyncContext,
    _init_asyncrt_chain,
    _async_execute,
)
from std.atomic import Atomic
from std.builtin._coroutine import _suspend_async
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import (
    FailureReason,
    Refusal,
    ProviderFailure,
    Outcome,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
    Finalization,
)
from effect.memory.storage import (
    PreparedMemory,
    SharedSlot,
    Reservation,
    MemoryError,
    SharedErasedLease,
)
from effect.memory.admission import TaskAdmissionError
from effect.runtime.poll import (
    RunContext,
    PendingOperation,
    _BlockingJoinableOperation,
)
from effect.runtime.max_cpu import (
    HasMAXTaskProvider,
    RawEffectFiberOperation,
    _MAXStartStorage,
    _complete_effect_start,
    _EffectStartStorage,
    _prepare_effect_start,
    _prepare_effect_start_checked,
    _complete_queued_effect_start,
)
from effect.runtime.parallel import TaskStatus
from effect.runtime.wake import _schedule_resume
from effect.scope.owner import (
    ScopeOwner,
    OwnedFiber,
    ScopeFinalization,
    _PreparedOwnedChild,
)
from effect.scope.shared import SharedScope
from effect.concurrent.deferred import DeferredError, SharedExit
from effect.time.schedule import HasClock, Duration


@fieldwise_init
struct NativeTaskObserver[
    Op: PendingOperation,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Independent observation. Cancellation never cancels the root's child."""

    comptime A = Self.Op.A
    var _fiber: OwnedFiber[Self.Op, Self.E]
    var _cancelled: Bool
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.Op.E == FailureReason[Self.E]
        ), "native task error must be the raw domain reason"
        require_owned_capture[Self.Op]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._fiber.try_clone(), False, False)

    def request_interrupt(mut self):
        self._cancelled = True

    def poll(
        mut self, mut context: RunContext
    ) raises DeferredError -> Optional[Outcome[Self.A, FailureReason[Self.E]]]:
        if self._done:
            return None
        if self._cancelled or context.interrupted():
            self._done = True
            return Outcome[Self.A, FailureReason[Self.E]].failure(
                FailureReason[Self.E].interrupted()
            )
        var ready = self._fiber.poll(context)
        self._done = Bool(ready)
        comptime assert (
            Self.Op.E == FailureReason[Self.E]
        ), "native task error must match E"
        return rebind_var[Optional[Outcome[Self.A, FailureReason[Self.E]]]](
            ready^
        )

    def await_exit_shared(
        mut self, mut context: RunContext
    ) raises DeferredError -> Optional[SharedExit[Self.A, Self.E]]:
        if self._cancelled or context.interrupted():
            return None
        return self._fiber.await_exit_shared(context)

    def join(
        mut self,
    ) raises DeferredError -> Optional[Outcome[Self.A, FailureReason[Self.E]]]:
        if self._done:
            return None
        if self._cancelled:
            self._done = True
            return Outcome[Self.A, FailureReason[Self.E]].failure(
                FailureReason[Self.E].interrupted()
            )
        var ready = self._fiber.join()
        self._done = Bool(ready)
        comptime assert (
            Self.Op.E == FailureReason[Self.E]
        ), "native task error must match E"
        return rebind_var[Optional[Outcome[Self.A, FailureReason[Self.E]]]](
            ready^
        )


comptime NativePoolTask[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    ChildR: HasMemory & Deinitable,
    width: Int,
] = NativeTaskObserver[RawEffectFiberOperation[A, E, ChildR, width], E]


@fieldwise_init
struct _NativePoolRoot[
    ServiceR: HasMemory & HasMAXTaskProvider & Deinitable,
    E: Movable & Deinitable,
](Movable):
    var services: SharedSlot[Self.ServiceR]
    var scope: Optional[ScopeOwner[Self.E]]
    var authority: SharedScope[Self.E]
    var gate: BlockingSpinLock
    var closing: Bool
    var closed: Bool

    def __deinit__(deinit self):
        # A checked-out scope has a lexical owner anchored to this same cell.
        # Its last owner therefore cannot disappear while callbacks run.
        if self.scope:
            var scope = self.scope.take()
            _ = scope.close_collect(PrimaryOutcome[Self.E].succeeded())
            _ = scope^


struct _ScopeCheckout[
    ServiceR: HasMemory & HasMAXTaskProvider & Deinitable,
    E: Movable & Deinitable,
    origin: ImmOrigin,
](Movable):
    var anchor: ImmPointer[
        SharedSlot[_NativePoolRoot[Self.ServiceR, Self.E]], Self.origin
    ]
    var scope: Optional[ScopeOwner[Self.E]]

    def __init__(
        out self,
        anchor: ImmPointer[
            SharedSlot[_NativePoolRoot[Self.ServiceR, Self.E]], Self.origin
        ],
        var scope: ScopeOwner[Self.E],
    ):
        self.anchor = anchor
        self.scope = scope^

    def __deinit__(deinit self):
        if self.scope:
            var cell = self.anchor[]._unsafe_mut_pointer()
            with BlockingScopedLock(cell[].gate):
                cell[].scope = self.scope.take()


@fieldwise_init
struct NativePoolTasks[
    ServiceR: HasMemory & HasMAXTaskProvider & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Checked shared root authority with its own draining child scope."""

    var _root: SharedSlot[_NativePoolRoot[Self.ServiceR, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.ServiceR]()
        require_owned_capture[Self.E]()

    @staticmethod
    def prepare(var services: Self.ServiceR) raises MemoryError -> Self:
        Self.audit_capture()
        var services_slot = services.memory().reserve[Self.ServiceR]()
        var slot = services.memory().reserve[
            _NativePoolRoot[Self.ServiceR, Self.E]
        ]()
        var scope = ScopeOwner[Self.E](suspending_releases=True)
        scope._promote_metadata(services.memory())
        var authority = SharedScope[Self.E].from_owner(scope, services.memory())
        var retained_services = services_slot^.initialize(services^).share()
        return Self(
            slot
            ^.initialize(
                _NativePoolRoot[Self.ServiceR, Self.E](
                    retained_services^,
                    scope^,
                    authority^,
                    BlockingSpinLock(),
                    False,
                    False,
                )
            ).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._root.try_clone())

    def now(self) -> Duration where conforms_to(Self.ServiceR, HasClock):
        # ServiceR stays at its final prepared address. Scope checkout moves
        # only scope authority; provider launch never moves/replaces the clock.
        return self._root.value().services.value().clock().now()

    def _checkout(
        self,
    ) -> Optional[_ScopeCheckout[Self.ServiceR, Self.E, origin_of(self)]]:
        var cell = self._root._unsafe_mut_pointer()
        with BlockingScopedLock(cell[].gate):
            if not cell[].scope:
                return None
            return _ScopeCheckout[Self.ServiceR, Self.E, origin_of(self)](
                ImmPointer(to=self._root), cell[].scope.take()
            )

    def launch[
        A: Movable & Deinitable,
        ChildR: HasMemory & Deinitable,
        make_child: def(Self.ServiceR) thin raises MemoryError -> ChildR,
    ](
        self,
        var recipe: Effect[A, Self.E, ChildR],
        mut context: RunContext,
    ) raises FailureReason[Self.E] -> NativePoolTask[
        A, Self.E, ChildR, Self.ServiceR.task_width
    ]:
        require_owned_capture[ChildR]()
        comptime Op = RawEffectFiberOperation[
            A, Self.E, ChildR, Self.ServiceR.task_width
        ]
        var cell = self._root._unsafe_mut_pointer()
        var closing: Bool
        with BlockingScopedLock(cell[].gate):
            closing = cell[].closing
        if closing:
            raise FailureReason[Self.E].provider_failed(
                ProviderFailure(1, TaskStatus.closed.code)
            )
        var memory: PreparedMemory
        var scope: ScopeOwner[Self.E]
        try:
            memory = cell[].services.value().memory().try_clone()
            scope = cell[].authority._unsafe_owner_facade()
        except error:
            raise FailureReason[Self.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var owned_recipe = Optional(recipe^)

        def start(
            mut child: RunContext,
        ) raises FailureReason[Self.E] {mut owned_recipe, cell, memory} -> Op:
            var worker = Op.Worker(
                policy_storage=None, race=False, selected_width=None
            )
            var storage: Optional[
                _MAXStartStorage[Op.Job, Self.E, Self.ServiceR.task_width]
            ]
            try:
                storage = worker._prepare_start(
                    cell[].services._unsafe_mut_pointer()[].task_provider(),
                    memory,
                )
            except error:
                raise FailureReason[Self.E].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            if worker._initial:
                var refusal = RunContext()
                var ready = worker.poll(refusal)
                _ = ready.take().take()
            var child_environment: ChildR
            try:
                child_environment = make_child(cell[].services.value())
            except error:
                raise FailureReason[Self.E].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            return _complete_effect_start[
                A, ChildR, Op.P, Self.ServiceR.task_width
            ](
                owned_recipe.take(),
                child_environment^,
                worker^,
                storage^,
                cell[].services._unsafe_mut_pointer()[].task_provider(),
                memory,
                child,
            )

        var fiber = scope._fork_owned_with_context(memory, context, start)
        return NativePoolTask[A, Self.E, ChildR, Self.ServiceR.task_width](
            fiber^, False, False
        )

    def prepare_launch[
        A: Movable & Deinitable,
        ChildR: HasMemory & Deinitable,
        make_child: def(Self.ServiceR) thin raises MemoryError -> ChildR,
    ](
        self,
        var recipe: Effect[A, Self.E, ChildR],
        mut context: RunContext,
        *,
        var selected_memory: Optional[PreparedMemory] = None,
    ) raises FailureReason[Self.E] -> PreparedNativePoolTask[
        A, Self.E, Self.ServiceR, ChildR, make_child
    ]:
        try:
            return self.prepare_launch_checked[A, ChildR, make_child](
                recipe^, context, selected_memory=selected_memory^
            )
        except admission:
            raise admission^.into_reason()

    def prepare_launch_checked[
        A: Movable & Deinitable,
        ChildR: HasMemory & Deinitable,
        make_child: def(Self.ServiceR) thin raises MemoryError -> ChildR,
    ](
        self,
        var recipe: Effect[A, Self.E, ChildR],
        mut context: RunContext,
        *,
        var selected_memory: Optional[PreparedMemory] = None,
    ) raises TaskAdmissionError[Self.E] -> PreparedNativePoolTask[
        A, Self.E, Self.ServiceR, ChildR, make_child
    ]:
        comptime Op = _QueuedChild[A, Self.E, Self.ServiceR, ChildR, make_child]
        Op.audit_capture()
        var cell = self._root._unsafe_mut_pointer()
        var closing: Bool
        with BlockingScopedLock(cell[].gate):
            closing = cell[].closing
        if closing:
            raise TaskAdmissionError[Self.E].native(
                FailureReason[Self.E].provider_failed(
                    ProviderFailure(1, TaskStatus.closed.code)
                )
            )
        var memory: PreparedMemory
        var services: SharedSlot[Self.ServiceR]
        var scope: ScopeOwner[Self.E]
        try:
            if selected_memory:
                memory = selected_memory.take()
            else:
                memory = cell[].services.value().memory().try_clone()
            services = cell[].services.try_clone()
            scope = cell[].authority._unsafe_owner_facade()
        except error:
            raise TaskAdmissionError[Self.E].memory(error^)
        var child = scope._prepare_owned_child_checked[Op](memory, context)
        var worker = Op.State.Raw.Worker(
            policy_storage=None, race=False, selected_width=None
        )
        var callbacks: Optional[
            _MAXStartStorage[Op.State.Raw.Job, Self.E, Self.ServiceR.task_width]
        ]
        var driver_context: RunContext
        var state_slot: Reservation[Op.State]
        try:
            callbacks = worker._prepare_queued_start(
                services._unsafe_mut_pointer()[].task_provider(), memory
            )
            driver_context = child.context._fork(memory)
            state_slot = memory.reserve[Op.State]()
        except error:
            raise TaskAdmissionError[Self.E].memory(error^)
        if worker._initial:
            var rejected_context = RunContext()
            var rejected = worker.poll(rejected_context)
            try:
                _ = rejected.take().take()
            except reason:
                raise TaskAdmissionError[Self.E].native(reason^)
        var prepared: _EffectStartStorage[A, ChildR, Op.State.Raw.P]
        try:
            prepared = _prepare_effect_start_checked[A, ChildR, Op.State.Raw.P](
                memory, child.context
            )
        except error:
            raise TaskAdmissionError[Self.E].memory(error^)
        var state = (
            state_slot
            ^.initialize(
                Op.State(
                    services^,
                    recipe^,
                    worker^,
                    callbacks^,
                    prepared^,
                    driver_context^,
                )
            ).share()
        )
        state._unsafe_mut_pointer()[].prepare_driver()
        return PreparedNativePoolTask[
            A, Self.E, Self.ServiceR, ChildR, make_child
        ](child^, state^)

    def retire[
        Op: PendingOperation
    ](self, observer: NativeTaskObserver[Op, Self.E]) -> Bool:
        """Release a completed observed child's registration outside its worker.
        """
        var checked = self._checkout()
        if not checked:
            return False
        return (
            checked.value().scope.value()._retire_owned_child(observer._fiber)
        )

    def is_closed(self) -> Bool:
        var cell = self._root._unsafe_mut_pointer()
        var closed: Bool
        with BlockingScopedLock(cell[].gate):
            closed = cell[].closed
        _ = self._root
        return closed

    def poll_shutdown(
        self, mut report: ScopeFinalization[Self.E], mut context: RunContext
    ) -> Bool:
        var cell = self._root._unsafe_mut_pointer()
        with BlockingScopedLock(cell[].gate):
            cell[].closing = True
        var checked = self._checkout()
        if not checked:
            return False
        var done = checked.value().scope.value().poll_close(report, context)
        if done:
            with BlockingScopedLock(cell[].gate):
                cell[].closed = True
        return done

    def shutdown(self) -> ScopeFinalization[Self.E]:
        var report = ScopeFinalization[Self.E](
            PrimaryOutcome[Self.E].succeeded()
        )
        var context = RunContext()
        if self.poll_shutdown(report, context):
            return report^
        var task = create_task(_drain_native_pool(self, report, context))
        # This explicit synchronous API joins the existing cooperative drain.
        # Its poll body cannot raise, so native error transport is unnecessary.
        _ = task.wait()
        return report^


__async def _drain_native_pool[
    ServiceR: HasMemory & HasMAXTaskProvider & Deinitable,
    E: Movable & Deinitable,
](
    root: NativePoolTasks[ServiceR, E],
    mut report: ScopeFinalization[E],
    mut context: RunContext,
) -> NoneType:
    while not root.poll_shutdown(report, context):
        _suspend_async(_schedule_resume)
    return None


struct _QueuedState[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    S: HasMemory & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    make: def(S) thin raises MemoryError -> R,
](Movable, UnsafeAuditedCapture):
    comptime Raw = RawEffectFiberOperation[
        Self.A, Self.E, Self.R, Self.S.task_width
    ]
    comptime Task = RaisingTask[NoneType, MutUnsafeUntrackedOrigin._mlir_origin]
    var services: SharedSlot[Self.S]
    var recipe: Optional[Effect[Self.A, Self.E, Self.R]]
    var worker: Optional[Self.Raw.Worker]
    var callbacks: Optional[
        _MAXStartStorage[Self.Raw.Job, Self.E, Self.S.task_width]
    ]
    var prepared: Optional[_EffectStartStorage[Self.A, Self.R, Self.Raw.P]]
    var context: RunContext
    var operation: Optional[Self.Raw]
    var result: Optional[Outcome[Self.A, FailureReason[Self.E]]]
    var task: Optional[Self.Task]
    var committed: Atomic[Int64]
    var cancelled: Atomic[Int64]
    var done: Atomic[Int64]
    var active: Atomic[Int64]
    var completion_owner: Optional[SharedErasedLease]
    var completion: Optional[
        def(
            SharedErasedLease, var Outcome[Self.A, FailureReason[Self.E]]
        ) thin -> Outcome[Self.A, FailureReason[Self.E]]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.S]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var services: SharedSlot[Self.S],
        var recipe: Effect[Self.A, Self.E, Self.R],
        var worker: Self.Raw.Worker,
        var callbacks: Optional[
            _MAXStartStorage[Self.Raw.Job, Self.E, Self.S.task_width]
        ],
        var prepared: _EffectStartStorage[Self.A, Self.R, Self.Raw.P],
        var context: RunContext,
    ):
        self.services = services^
        self.recipe = recipe^
        self.worker = worker^
        self.callbacks = callbacks^
        self.prepared = prepared^
        self.context = context^
        self.operation = None
        self.result = None
        self.task = None
        self.committed = Atomic(Int64(0))
        self.cancelled = Atomic(Int64(0))
        self.done = Atomic(Int64(0))
        self.active = Atomic(Int64(0))
        self.completion_owner = None
        self.completion = None

    def prepare_driver(mut self):
        var pointer = Pointer[Self, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        self.task^.deinit_assert_empty()
        # Stock create_raising_task performs these same initialization steps
        # and then executes. Preparation holds the complete native task cold.
        var handle = _drive_queued_child(pointer)
        var context = handle._get_ctx[_AsyncContext]()
        _init_asyncrt_chain(_AsyncContext.get_chain(context))
        context[].callback = _AsyncContext.complete
        self.task = RaisingTask(handle^)

    def activate_driver(mut self):
        var expected = Int64(0)
        if self.active.compare_exchange(expected, 1):
            _async_execute[NoneType](
                self.task.value()._handle._handle, desired_worker_id=-1
            )

    def finish(mut self, var result: Outcome[Self.A, FailureReason[Self.E]]):
        if self.completion and self.committed.load() != 0:
            var complete = self.completion.take()
            var owner = self.completion_owner.take()
            result = complete(owner, result^)
        else:
            # Dropping an admitted but uncommitted task only releases its
            # cold capture; no accepted producer exists to complete.
            self.completion = None
            self.completion_owner = None
        self.result = result^
        self.done.store(1)

    def step(mut self) -> Bool:
        if self.done.load() != 0:
            return True
        if self.cancelled.load() != 0 or self.context.interrupted():
            self.context.request_cancel()
            if case .some(ref operation) = self.operation:
                operation.request_interrupt()
            else:
                self.finish(
                    Outcome[Self.A, FailureReason[Self.E]].failure(
                        FailureReason[Self.E].interrupted()
                    )
                )
                return True
        if self.committed.load() == 0:
            return False
        if not self.operation:
            ref worker = self.worker.value()
            if not worker._try_claim_queued_lanes():
                if worker._initial:
                    var reason_context = RunContext()
                    var rejected = worker.poll(reason_context)
                    try:
                        _ = rejected.take().take()
                    except reason:
                        self.finish(
                            Outcome[Self.A, FailureReason[Self.E]].failure(
                                reason^
                            )
                        )
                        return True
                return False
            var environment: Self.R
            try:
                environment = Self.make(self.services.value())
            except error:
                self.finish(
                    Outcome[Self.A, FailureReason[Self.E]].failure(
                        FailureReason[Self.E].refused(
                            Refusal(
                                error.requested, error.available, 0, error.code
                            )
                        )
                    )
                )
                return True
            try:
                self.operation = _complete_queued_effect_start[
                    Self.A, Self.R, Self.Raw.P, Self.S.task_width
                ](
                    self.recipe.take(),
                    environment^,
                    self.worker.take(),
                    self.callbacks^,
                    self.prepared.take(),
                )
                self.callbacks = None
            except reason:
                self.callbacks = None
                self.finish(
                    Outcome[Self.A, FailureReason[Self.E]].failure(reason^)
                )
                return True
        var ready = self.operation.value().poll(self.context)
        if ready:
            self.finish(ready.take())
            self.operation = None
            return True
        return False

    def join_driver(mut self):
        if self.task:
            self.activate_driver()
            var task = self.task.take()
            try:
                _ = task^.wait()
            except:
                self.cancelled.store(1)
                # The failed native task has joined. Try synchronous settlement
                # first; only fall back to a cooperative drain when pending.
                if not self.step():
                    var draining = create_task(_settle_queued_child(self))
                    _ = draining.wait()

    def take_result(
        mut self,
    ) -> Optional[Outcome[Self.A, FailureReason[Self.E]]]:
        if self.result:
            return self.result.take()
        return None

    def __deinit__(deinit self):
        self.cancelled.store(1)
        self.join_driver()
        self.task^.deinit_assert_empty()
        _ = self.operation^
        _ = self.worker^
        _ = self.callbacks^
        _ = self.prepared^
        _ = self.recipe^
        _ = self.context^
        _ = self.services^
        _ = self.result^


__async def _settle_queued_child[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    S: HasMemory & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    make: def(S) thin raises MemoryError -> R,
](mut state: _QueuedState[A, E, S, R, make]) -> NoneType:
    while not state.step():
        _suspend_async(_schedule_resume)
    return None


__async def _drive_queued_child[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    S: HasMemory & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    make: def(S) thin raises MemoryError -> R,
](
    pointer: Pointer[_QueuedState[A, E, S, R, make], MutUnsafeUntrackedOrigin]
) raises -> NoneType:
    while not pointer[].step():
        _suspend_async(_schedule_resume)
    return None


@fieldwise_init
struct _QueuedChild[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    S: HasMemory & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    make: def(S) thin raises MemoryError -> R,
](PendingOperation, UnsafeAuditedCapture, _BlockingJoinableOperation):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    comptime State = _QueuedState[
        Self.A, Self.ErrorType, Self.S, Self.R, Self.make
    ]
    var state: Optional[SharedSlot[Self.State]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.State.audit_capture()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.state:
            self.state.value()._unsafe_mut_pointer()[].cancelled.store(1)

    def _wait_for_completion(mut self):
        if self.state:
            self.state.value()._unsafe_mut_pointer()[].join_driver()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self.state:
            return None
        if context.interrupted():
            self.request_interrupt()
        if self.state.value()._unsafe_mut_pointer()[].done.load() == 0:
            return None
        var owner = self.state.take()
        owner._unsafe_mut_pointer()[].join_driver()
        var result = owner._unsafe_mut_pointer()[].take_result()
        _ = owner^
        return result^

    def settle_driver_loss(mut self) -> Self.E:
        self.request_interrupt()
        self._wait_for_completion()
        var context = RunContext()
        var ready = self.poll(context)
        if ready:
            try:
                _ = ready.take().take()
            except reason:
                try:
                    _ = reason^.into_primary()
                except compound:
                    var primary, cleanup = compound^._take_parts()
                    _ = primary^
                    return Self.E.finalization_failed(
                        Finalization(
                            primary=PrimaryOutcome[Self.ErrorType].defected(
                                Defect.library(LibraryDefect.RunDriverDropped)
                            ),
                            transferred_cleanups=cleanup^,
                        )
                    )
        return self.driver_lost()


struct PreparedNativePoolTask[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    S: HasMemory & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    make: def(S) thin raises MemoryError -> R,
](Movable):
    comptime Op = _QueuedChild[Self.A, Self.E, Self.S, Self.R, Self.make]
    var child: Optional[_PreparedOwnedChild[Self.Op, Self.E]]
    var state: Optional[SharedSlot[Self.Op.State]]

    def __init__(
        out self,
        var child: _PreparedOwnedChild[Self.Op, Self.E],
        var state: SharedSlot[Self.Op.State],
    ):
        self.child = child^
        self.state = state^

    def __deinit__(deinit self):
        if self.state:
            var owner = self.state.take()
            owner._unsafe_mut_pointer()[].cancelled.store(1)
            owner._unsafe_mut_pointer()[].join_driver()
            _ = owner^
        _ = self.child^

    @staticmethod
    def _complete_owned[
        C: Movable & Deinitable,
        complete: def(
            C, var Outcome[Self.A, FailureReason[Self.E]]
        ) thin -> Outcome[Self.A, FailureReason[Self.E]],
    ](
        owner: SharedErasedLease,
        var outcome: Outcome[Self.A, FailureReason[Self.E]],
    ) -> Outcome[Self.A, FailureReason[Self.E]]:
        var capture = owner._unsafe_data().unsafe_bitcast[C]()
        var result = complete(capture[], outcome^)
        _ = owner
        return result^

    def on_completion[
        C: Movable & Deinitable,
        complete: def(
            C, var Outcome[Self.A, FailureReason[Self.E]]
        ) thin -> Outcome[Self.A, FailureReason[Self.E]],
    ](mut self, var owner: SharedSlot[C]):
        """Install the terminal transform while this admitted task is cold."""
        require_owned_capture[C]()
        var state = self.state.value()._unsafe_mut_pointer()
        state[].completion_owner = owner^.erase()
        state[].completion = Self._complete_owned[C, complete]

    def commit(
        deinit self, root: NativePoolTasks[Self.S, Self.E]
    ) raises FailureReason[Self.E] -> NativeTaskObserver[Self.Op, Self.E]:
        var scope: ScopeOwner[Self.E]
        try:
            scope = root._root.value().authority._unsafe_owner_facade()
        except error:
            raise FailureReason[Self.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var expected = (
            self.state.value()
            ._unsafe_mut_pointer()[]
            .services._unsafe_mut_pointer()
        )
        if expected != root._root.value().services._unsafe_mut_pointer():
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.InvalidLayout)
            )
        var child = self.child.take()
        var state = self.state.take()
        var pointer = state._unsafe_mut_pointer()
        var pending = Optional(state^)

        def start(
            mut unused: RunContext,
        ) raises FailureReason[Self.E] {mut pending} -> Self.Op:
            return Self.Op(pending.take())

        var fiber = child^._unsafe_commit(scope, start)
        # Registration now owns the state; no provider/root pointer escapes.
        pointer[].committed.store(1)
        pointer[].activate_driver()
        return NativeTaskObserver[Self.Op, Self.E](fiber^, False, False)
