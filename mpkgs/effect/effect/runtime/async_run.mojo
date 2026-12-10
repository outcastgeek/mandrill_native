"""Admitted polling, single-consumer completion, and native await integration.

The poll adapter stores its operation and completion in PreparedMemory slots.
Native Mojo coroutine lowering still allocates its own frame outside that slab;
``__await`` integration therefore does not establish whole-program allocation
coverage. The private coroutine dependency is pinned to Mojo 1.3 nightly.
"""
from std.atomic import Atomic, Ordering
from std.utils.lock import BlockingSpinLock
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from std.runtime._asyncrt import RaisingTask, create_raising_task
from std.sys import align_of, size_of
from ..memory.storage import (
    BufferLease,
    PreparedMemory,
    SlotLease,
    SharedSlot,
    Reservation,
    ReturnWaker,
    MemoryError,
)
from ..memory.frames import RunFrames
from ..core.outcome import (
    Outcome,
    FailurePolicy,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
    classify,
)
from ..core.capture import require_owned_capture, UnsafeAuditedCapture


from .poll import (
    RunContext,
    PendingOperation,
    ComposedOperation,
    _poll_operation,
)
from .wake import _RunWake, _schedule_resume
from .cancellation import Cancellation, CancellationForwardRegistration


struct _Completion[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var lock: BlockingSpinLock
    var lock_owner: Int
    var outcome: Optional[Outcome[Self.A, Self.E]]
    var waiter: Optional[AnyCoroutine]
    var published: Atomic[Int64]
    var publications: Atomic[Int64]

    def __init__(out self):
        self.lock = BlockingSpinLock()
        self.lock_owner = 0
        self.outcome = None
        self.waiter = None
        self.published = Atomic[Int64](0)
        self.publications = Atomic[Int64](0)

    def acquire(mut self):
        var marker = 0
        var key = Int(Pointer(to=marker)) | 1
        self.lock.lock(key)
        self.lock_owner = key

    def release(mut self):
        var key = self.lock_owner
        self.lock_owner = 0
        _ = self.lock.unlock(key)

    def publish(mut self, var outcome: Outcome[Self.A, Self.E]):
        if self.published.load[ordering=Ordering.acquire]() != 0:
            return
        self.acquire()
        if self.published.load[ordering=Ordering.relaxed]() != 0:
            self.release()
            return
        self.outcome = outcome^
        self.publications.store[ordering=Ordering.release](
            self.publications.load[ordering=Ordering.relaxed]() + 1
        )
        self.published.store[ordering=Ordering.release](1)
        var waiter = self.waiter
        self.waiter = None
        self.release()
        # Schedule outside the lock; a chain of completions does not recurse
        # through the publishing caller's native stack.
        if case .some(handle) = waiter:
            _schedule_resume(handle)

    def take(mut self) -> Optional[Outcome[Self.A, Self.E]]:
        if self.published.load[ordering=Ordering.acquire]() == 0:
            return None
        self.acquire()
        var result = self.outcome^
        self.outcome = None
        self.release()
        return result^

    def register(mut self, handle: AnyCoroutine):
        self.acquire()
        var ready = self.published.load[ordering=Ordering.relaxed]() != 0
        if not ready:
            self.waiter = handle
        self.release()
        # Registration and publication share the same lock: a completion in
        # between the caller's ready check and this callback cannot be lost.
        if ready:
            _schedule_resume(handle)


@fieldwise_init
struct RunObserver[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    """Independent observation ownership; dropping it does not cancel work."""

    # SAFETY: this alias retains the initialized completion slot. Interior
    # mutation uses its atomic lock; only publish/take/register access payloads.
    var _completion: SharedSlot[_Completion[Self.A, Self.E]]

    def poll(mut self) -> Optional[Outcome[Self.A, Self.E]]:
        var result = self._completion._unsafe_mut_pointer()[].take()
        _ = self._completion
        return result^

    @inline(.always)
    def is_ready(self) -> Bool:
        var cell = self._completion._unsafe_mut_pointer()
        var ready = cell[].published.load[ordering=Ordering.acquire]() != 0
        _ = self._completion
        return ready

    def is_waiting(self) -> Bool:
        """Report whether a native observer has registered for publication."""
        var cell = self._completion._unsafe_mut_pointer()
        cell[].acquire()
        var waiting = Bool(cell[].waiter)
        cell[].release()
        _ = self._completion
        return waiting

    @inline(.always)
    def publication_count(self) -> Int:
        var cell = self._completion._unsafe_mut_pointer()
        var count = Int(cell[].publications.load[ordering=Ordering.acquire]())
        _ = self._completion
        return count

    @inline(.always)
    def __await__(mut self) -> Optional[Outcome[Self.A, Self.E]]:
        """Suspend until published, then transfer the one terminal result.

        Re-awaiting a consumed observation returns None. The runtime must keep
        the coroutine and this observation alive through completion.
        """
        # SAFETY: the coroutine captures this observation by origin. Its
        # completion slot stays owned until native await returns. Native frame
        # destruction during suspension violates the coroutine unsafe contract.
        if not self.is_ready():
            var cell = self._completion._unsafe_mut_pointer()

            @inline(.always)
            def register(handle: AnyCoroutine) {cell}:
                cell[].register(handle)

            _suspend_async(register)
        return self.poll()


comptime RunCancellation = Cancellation


trait HasCancellation(Movable):
    """Select an external request source without requiring an executor or clock.
    """

    def cancellation(ref self) -> ref[self] RunCancellation:
        ...


struct RunDriver[Op: PendingOperation](Movable):
    """Execution authority. Keep polling until settlement after cancellation.

    Driver destruction retires the operation before publishing driver loss.
    As in Rust owned_run, destruction cannot promise asynchronous cleanup.
    """

    var _pending: Optional[SlotLease[Self.Op]]
    var _completion: Optional[SharedSlot[_Completion[Self.Op.A, Self.Op.E]]]
    var _context: Optional[SlotLease[RunContext]]
    var _started: Bool
    var _settled: Bool
    var _interrupt_delivered: Bool

    def __init__(
        out self,
        *,
        var unsafe_pending: SlotLease[Self.Op],
        var unsafe_completion: SharedSlot[_Completion[Self.Op.A, Self.Op.E]],
        var unsafe_context: SlotLease[RunContext],
    ):
        """Transfer matching fresh records with their required origins intact.
        """
        self._pending = unsafe_pending^
        self._completion = unsafe_completion^
        self._context = unsafe_context^
        self._started = False
        self._settled = False
        self._interrupt_delivered = False

    def __deinit__(deinit self):
        # Retire pending payload before releasing completion/backing owners.
        var lost: Optional[Outcome[Self.Op.A, Self.Op.E]] = None
        if not self._settled:
            if case .some(ref pending) = self._pending:
                lost = Outcome[Self.Op.A, Self.Op.E].failure(
                    pending.value().settle_driver_loss()
                )
        _ = self._pending^
        if case .some(ref context) = self._context:
            if case .some(ref cancellation) = context.value()._cancellation:
                cancellation.close()
            if case .some(ref wake) = context.value()._wake:
                wake.close()
        _ = self._context^
        if case .some(var completion) = self._completion^:
            if case .some(var outcome) = lost^:
                completion._unsafe_mut_pointer()[].publish(outcome^)
            _ = completion^

    def _publish(mut self, var outcome: Outcome[Self.Op.A, Self.Op.E]):
        self._pending = None
        ref ctx = self._context.value().value()
        if case .some(ref cancellation) = ctx._cancellation:
            cancellation.close()
        if case .some(ref wake) = ctx._wake:
            wake.close()
        self._context = None
        self._settled = True
        # Retain the completion through any reentrant observer wake. Once
        # publication returns, only the observer needs to retain it.
        var completion = self._completion.take()
        completion._unsafe_mut_pointer()[].publish(outcome^)
        _ = completion^

    def request_cancel(mut self):
        if self._settled:
            return
        ref context = self._context.value().value()
        context.request_cancel()
        self._deliver_interrupt()

    def _deliver_interrupt(mut self):
        if self._started and not self._interrupt_delivered:
            if self._context.value().value().interrupted():
                # Mark before forwarding: reentrant requests cannot duplicate it.
                self._interrupt_delivered = True
                if case .some(ref pending) = self._pending:
                    pending.value().request_interrupt()

    def enable_wakes(mut self, memory: PreparedMemory) raises MemoryError:
        """Admit readiness, an independent token and its forwarding custody."""
        if not self._context:
            raise MemoryError(MemoryError.Closed)
        ref record = self._context.value()
        if not memory._shares_header_allocation(record._unsafe_header):
            raise MemoryError(MemoryError.InvalidLayout)
        ref context = record.value()
        var added_wake = False
        if not context._wake:
            var wake = _RunWake.prepare(memory)
            if context.cancellation_requested:
                _ = wake.request_cancel()
            context._wake = wake^
            added_wake = True
        try:
            context._enable_cancellation(memory)
        except error:
            if added_wake:
                context._wake = None
            raise error^

    def cancellation_handle(self) raises MemoryError -> RunCancellation:
        """Retain a cancellation handle before handing the driver to a task."""
        if self._settled:
            raise MemoryError(MemoryError.Closed)
        ref context = self._context.value().value()
        if not context._cancellation:
            raise MemoryError(MemoryError.InvalidLayout)
        return context._cancellation.value().try_clone()

    def register_waker(mut self, var waker: ReturnWaker) -> Bool:
        """Register an external ReturnWaker on this driver's readiness channel.
        """
        if self._settled or not self._context:
            _ = waker^
            return False
        ref context = self._context.value().value()
        if case .some(ref wake) = context._wake:
            wake.register_waker(waker^)
            return True
        _ = waker^
        return False

    @inline(.always)
    def wake_armed(self) -> Bool:
        """Report whether the last pending poll armed this driver's wake channel.
        """
        if self._settled or not self._context:
            return False
        return self._context.value().value()._wake_armed

    @inline(.always)
    def native_suspended(self) -> Bool:
        """Report whether the last pending poll suspended on a leaf PendingOperation.
        """
        if self._settled or not self._context:
            return False
        return self._context.value().value()._native_suspension

    @inline(.always)
    def __await__(mut self) -> Bool:
        """Await readiness after a pending poll. False means continue polling.
        """
        if not self._context:
            return False
        ref context = self._context.value().value()
        if not context._wake_armed:
            return False
        context._wake_armed = False
        return context._wake.value().__await__()

    def poll(mut self) -> Bool:
        """Return True only after terminal publication; repeated polls are safe.
        """
        if self._settled:
            return True
        if case .some(ref wake) = self._context.value().value()._wake:
            if wake.cancellation_requested():
                self.request_cancel()
        if not self._started and self._context.value().value().interrupted():
            if case .some(pending) = self._pending:
                var outcome = Outcome[Self.Op.A, Self.Op.E].failure(
                    pending.value().cancelled()
                )
                self._publish(outcome^)
                return True
            return False
        self._deliver_interrupt()
        self._started = True
        ref context = self._context.value().value()
        context._wake_armed = False
        context._native_suspension = False
        if context.polls < Int.max:
            context.polls += 1
        if case .some(ref pending) = self._pending:
            var result = _poll_operation(pending.value(), context)
            if case .some(var value) = result^:
                self._publish(value^)
                return True
        return False


def owned_run[
    Op: PendingOperation
](memory: PreparedMemory, var operation: Op) raises MemoryError -> Tuple[
    RunDriver[Op], RunObserver[Op.A, Op.E]
]:
    """Reserve pending, completion and context records before any operation poll/factory.

    Refusal rolls back earlier reservations and leaves business work cold.
    The supplied operation's constructor must itself be cold.
    """
    require_owned_capture[Op]()
    require_owned_capture[Op.A]()
    require_owned_capture[Op.E]()
    return unsafe_owned_run(memory, operation^)


def unsafe_owned_run[
    Op: PendingOperation
](memory: PreparedMemory, var operation: Op) raises MemoryError -> Tuple[
    RunDriver[Op], RunObserver[Op.A, Op.E]
]:
    """Admit a caller-audited operation, including its possible outcomes.

    The caller must preserve every borrowed origin through driver settlement
    and through the last use of any value retained by the observer.
    """
    return _RunAdmission[Op].prepare(memory).start(operation^, RunContext())


@fieldwise_init
struct _RunAdmission[Op: PendingOperation](Movable):
    var pending: Reservation[Self.Op]
    var completion: SharedSlot[_Completion[Self.Op.A, Self.Op.E]]
    var observer: SharedSlot[_Completion[Self.Op.A, Self.Op.E]]
    var context: Reservation[RunContext]

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        var pending, initialized, observer, context = (
            memory._reserve_run_admission[
                Self.Op, _Completion[Self.Op.A, Self.Op.E], RunContext
            ](_Completion[Self.Op.A, Self.Op.E]())
        )
        return Self(pending^, initialized^, observer^, context^)

    @staticmethod
    def prepare_with_memory(
        memory: PreparedMemory,
    ) raises MemoryError -> Tuple[Self, PreparedMemory, PreparedMemory]:
        var pending, initialized, observer, context, admitted_mem, env_mem = (
            memory._reserve_run_admission_with_memory[
                Self.Op, _Completion[Self.Op.A, Self.Op.E], RunContext
            ](_Completion[Self.Op.A, Self.Op.E]())
        )
        return (
            Self(pending^, initialized^, observer^, context^),
            admitted_mem^,
            env_mem^,
        )

    def start(
        deinit self, var operation: Self.Op, var runtime: RunContext
    ) -> Tuple[RunDriver[Self.Op], RunObserver[Self.Op.A, Self.Op.E]]:
        return (
            RunDriver[Self.Op](
                unsafe_pending=self.pending^.initialize(operation^),
                unsafe_completion=self.completion^,
                unsafe_context=self.context^.initialize(runtime^),
            ),
            RunObserver[Self.Op.A, Self.Op.E](self.observer^),
        )


@fieldwise_init
struct ScopedRun[Op: PendingOperation](Movable):
    """Lexical access to a driver and its one terminal outcome."""

    var _driver: RunDriver[Self.Op]
    var _observer: RunObserver[Self.Op.A, Self.Op.E]

    def __deinit__(deinit self):
        _ = self._driver^
        _ = self._observer^

    def poll(mut self) -> Bool:
        return self._driver.poll()

    def request_cancel(mut self):
        self._driver.request_cancel()

    def take_result(mut self) -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        return self._observer.poll()


def with_scoped_run[
    Op: PendingOperation,
    Result: Movable & Deinitable,
    use: def(mut ScopedRun[Op]) thin -> Result,
](memory: PreparedMemory, var operation: Op) raises MemoryError -> Result:
    """Drive a borrowed operation and observe its result in one lexical call.

    Only owned data can return from the consumer. If it stops before terminal
    publication, driver loss settles admitted work before the call returns.
    """
    require_owned_capture[Result]()
    var driver, observer = unsafe_owned_run(memory, operation^)
    var scope = ScopedRun(driver^, observer^)
    var result = use(scope)
    _ = scope^
    return result^


from ..core.computation import (
    Effect,
    Exit,
    HasMemory,
    _GraphState,
    _classify_capacity,
)


struct EffectOperation[
    Value: Movable & Deinitable,
    Env: HasMemory & Deinitable,
    Policy: FailurePolicy & Deinitable,
](ComposedOperation):
    """Cold owned recipe/R/cursor with exhaustive boundary classification.

    The cursor retains pending nodes between polls. Business work stays cold
    until the first poll. Runtime FailureReason stays unclassified inside the
    graph; this adapter classifies the terminal reason exactly once.
    """

    comptime A = Self.Value
    comptime E = Self.Policy.E
    var recipe: Effect[Self.A, Self.E, Self.Env]
    var environment: Self.Env
    var policy: Self.Policy
    var _state: Optional[_GraphState[Self.A, Self.E, Self.Env]]

    def __init__(
        out self,
        var recipe: Effect[Self.A, Self.E, Self.Env],
        var environment: Self.Env,
        var policy: Self.Policy,
        *,
        var admitted_memory: Optional[PreparedMemory] = None,
        var admitted_environment: Optional[PreparedMemory] = None,
    ) raises MemoryError:
        if not admitted_environment:
            admitted_environment = environment.memory().try_clone()
        self.recipe = recipe^
        self.environment = environment^
        self.policy = policy^
        self._state = _GraphState[Self.A, Self.E, Self.Env](
            admitted_memory^, environment_memory=admitted_environment^
        )

    def __init__(
        out self,
        var recipe: Effect[Self.A, Self.E, Self.Env],
        var environment: Self.Env,
        var policy: Self.Policy,
        *,
        var prepared_memory: PreparedMemory,
        var prepared_environment: PreparedMemory,
    ):
        self.recipe = recipe^
        self.environment = environment^
        self.policy = policy^
        self._state = _GraphState[Self.A, Self.E, Self.Env](
            prepared_memory^, environment_memory=prepared_environment^
        )

    def __deinit__(deinit self):
        # Cursor retains internal references into recipe/R; retire it first.
        _ = self._state^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if case .some(ref state) = self._state:
            var result = state._unsafe_poll(
                self.recipe, self.environment, context
            )
            if case .some(var outcome) = result^:
                try:
                    return Outcome[Self.A, Self.E].success(outcome^.take())
                except reason:
                    return Outcome[Self.A, Self.E].failure(
                        classify(reason^, self.policy)
                    )
            return None
        return Outcome[Self.A, Self.E].failure(self.driver_lost())

    def cancelled(self) -> Self.E:
        return self.policy.interruption()

    def request_interrupt(mut self):
        if case .some(ref state) = self._state:
            state._request_interrupt()

    def driver_lost(self) -> Self.E:
        return self.policy.defect(
            Defect.library(LibraryDefect.RunDriverDropped, code=1)
        )

    def settle_driver_loss(mut self) -> Self.E:
        if case .some(ref state) = self._state:
            var reason = state._unsafe_settle_driver_loss(
                self.recipe, self.environment
            )
            if case .some(var failure) = reason^:
                return classify(failure^, self.policy)
        return self.driver_lost()

    @staticmethod
    def start(
        var recipe: Effect[Self.A, Self.E, Self.Env],
        var environment: Self.Env,
        var policy: Self.Policy,
        *,
        wake: Bool = False,
    ) -> Outcome[Tuple[RunDriver[Self], RunObserver[Self.A, Self.E]], Self.E]:
        """Admit through R before invoking business work; classify refusal in E.

        The recipe, environment, and complete policy transfer into the stable
        pending slot. Every policy role is nonraising; the application must
        verify its allocation-free behavior on exhaustion.
        """
        comptime Start = Outcome[
            Tuple[RunDriver[Self], RunObserver[Self.A, Self.E]], Self.E
        ]
        var on_memory = recipe._on_memory
        if recipe._refusal:
            return Start.failure(
                _classify_capacity[Self.E, Self.Policy](
                    on_memory, recipe._refusal.value(), policy
                )
            )
        var admission: _RunAdmission[Self]
        var runtime = RunContext()
        var admitted_memory: PreparedMemory
        var admitted_environment: PreparedMemory
        try:
            ref memory = environment.memory()
            admission, admitted_memory, admitted_environment = _RunAdmission[
                Self
            ].prepare_with_memory(memory)
            if wake:
                runtime._wake = _RunWake.prepare(memory)
                runtime._enable_cancellation(memory)
        except refusal:
            return Start.failure(
                _classify_capacity[Self.E, Self.Policy](
                    on_memory, refusal, policy
                )
            )
        var operation = Self(
            recipe^,
            environment^,
            policy^,
            prepared_memory=admitted_memory^,
            prepared_environment=admitted_environment^,
        )
        return Start.success(admission^.start(operation^, runtime^))


def start_effect[
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Policy: FailurePolicy & Deinitable,
    //,
](
    var policy: Policy,
    var recipe: Effect[A, Policy.E, R],
    var environment: R,
    *,
    wake: Bool = False,
) -> Outcome[
    Tuple[RunDriver[EffectOperation[A, R, Policy]], RunObserver[A, Policy.E]],
    Policy.E,
]:
    """Infer A/E/R and admit any requested driver readiness through R."""
    return EffectOperation[A, R, Policy].start(
        recipe^, environment^, policy^, wake=wake
    )


struct RawEffectOperation[
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    Env: HasMemory & Deinitable,
](ComposedOperation):
    """Cold owned recipe/R/cursor preserving unclassified raw Exit[A, E].

    Mirrors Rust `crates/effect::owned_run`: expected E, Defect, Interrupted,
    Refused, and FinalizationFailed remain distinct on FailureReason[E] without
    requiring a flattening FailurePolicy.
    """

    comptime A = Self.Value
    comptime E = FailureReason[Self.Domain]
    var recipe: Effect[Self.A, Self.Domain, Self.Env]
    var environment: Self.Env
    var _state: Optional[_GraphState[Self.A, Self.Domain, Self.Env]]

    def __init__(
        out self,
        var recipe: Effect[Self.A, Self.Domain, Self.Env],
        var environment: Self.Env,
        *,
        var prepared_memory: PreparedMemory,
        var prepared_environment: PreparedMemory,
    ):
        self.recipe = recipe^
        self.environment = environment^
        self._state = _GraphState[Self.A, Self.Domain, Self.Env](
            prepared_memory^, environment_memory=prepared_environment^
        )

    def __deinit__(deinit self):
        # Cursor retains internal references into recipe/R; retire it first.
        _ = self._state^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Domain]]:
        if case .some(ref state) = self._state:
            return state._unsafe_poll(self.recipe, self.environment, context)
        return Exit[Self.A, Self.Domain].failure(self.driver_lost())

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def request_interrupt(mut self):
        if case .some(ref state) = self._state:
            state._request_interrupt()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.RunDriverDropped, code=1)
        )

    def settle_driver_loss(mut self) -> Self.E:
        if case .some(ref state) = self._state:
            var reason = state._unsafe_settle_driver_loss(
                self.recipe, self.environment
            )
            if case .some(var failure) = reason^:
                return failure^
        return self.driver_lost()

    @staticmethod
    def start(
        var recipe: Effect[Self.A, Self.Domain, Self.Env],
        var environment: Self.Env,
        *,
        wake: Bool = False,
        var frames: Optional[RunFrames] = None,
    ) -> Outcome[
        Tuple[RunDriver[Self], RunObserver[Self.A, FailureReason[Self.Domain]]],
        FailureReason[Self.Domain],
    ]:
        """Admit through R before invoking business work; retain raw refusal."""
        comptime Start = Outcome[
            Tuple[
                RunDriver[Self],
                RunObserver[Self.A, FailureReason[Self.Domain]],
            ],
            FailureReason[Self.Domain],
        ]
        if recipe._refusal:
            return Start.failure(
                FailureReason[Self.Domain].refused(
                    Refusal.from_memory(recipe._refusal.value())
                )
            )
        var admission: _RunAdmission[Self]
        var runtime = RunContext()
        var admitted_memory: PreparedMemory
        var admitted_environment: PreparedMemory
        try:
            ref memory = environment.memory()
            admission, admitted_memory, admitted_environment = _RunAdmission[
                Self
            ].prepare_with_memory(memory)
            if frames:
                var selected_frames = frames.take()
                selected_frames^._into_context(runtime)
            if wake:
                runtime._wake = _RunWake.prepare(memory)
                runtime._enable_cancellation(memory)
        except refusal:
            return Start.failure(
                FailureReason[Self.Domain].refused(Refusal.from_memory(refusal))
            )
        var operation = Self(
            recipe^,
            environment^,
            prepared_memory=admitted_memory^,
            prepared_environment=admitted_environment^,
        )
        return Start.success(admission^.start(operation^, runtime^))


def start_raw_effect[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    //,
](
    var recipe: Effect[A, E, R],
    var environment: R,
    *,
    wake: Bool = False,
    var frames: Optional[RunFrames] = None,
) -> Outcome[
    Tuple[
        RunDriver[RawEffectOperation[A, E, R]],
        RunObserver[A, FailureReason[E]],
    ],
    FailureReason[E],
]:
    """Infer A/E/R and start a driver preserving raw Exit[A, E] outcomes."""
    return RawEffectOperation[A, E, R].start(
        recipe^, environment^, wake=wake, frames=frames^
    )


struct CancellableEffectOperation[
    Value: Movable & Deinitable,
    Env: HasMemory & HasCancellation & Deinitable,
    Policy: FailurePolicy & Deinitable,
](ComposedOperation, UnsafeAuditedCapture):
    """Select external cancellation only after admitted execution begins."""

    comptime A = Self.Value
    comptime E = Self.Policy.E
    var inner: EffectOperation[Self.A, Self.Env, Self.Policy]
    var _forward: Optional[CancellationForwardRegistration]
    var _selected: Bool

    def __init__(
        out self, var inner: EffectOperation[Self.A, Self.Env, Self.Policy]
    ):
        self.inner = inner^
        self._forward = None
        self._selected = False

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Env]()
        require_owned_capture[Self.Policy]()

    def __deinit__(deinit self):
        _ = self._forward^
        _ = self.inner^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self._selected:
            self._selected = True
            try:
                var source = self.inner.environment.cancellation().try_clone()
                var memory = context.work_memory(
                    self.inner.environment.memory()
                )
                if not context._wake:
                    context._wake = _RunWake.prepare(memory)
                # Preserve the existing internal readiness and any cancellation
                # handle already handed to the host. All derived contexts see
                # the external flag before its forwarding notification runs.
                context._enable_cancellation(memory)
                context._external_cancellation = source.try_clone()
                self._forward = source.forward_to(context._wake.value(), memory)
            except error:
                return Outcome[Self.A, Self.E].failure(
                    _classify_capacity[Self.E, Self.Policy](
                        self.inner.recipe._on_memory, error, self.inner.policy
                    )
                )
        return _poll_operation(self.inner, context)

    def request_interrupt(mut self):
        self.inner.request_interrupt()

    def cancelled(self) -> Self.E:
        return self.inner.cancelled()

    def driver_lost(self) -> Self.E:
        return self.inner.driver_lost()

    def settle_driver_loss(mut self) -> Self.E:
        return self.inner.settle_driver_loss()


def start_effect_cancellable[
    A: Movable & Deinitable,
    R: HasMemory & HasCancellation & Deinitable,
    Policy: FailurePolicy & Deinitable,
    //,
](
    var policy: Policy, var recipe: Effect[A, Policy.E, R], var environment: R
) -> Outcome[
    Tuple[
        RunDriver[CancellableEffectOperation[A, R, Policy]],
        RunObserver[A, Policy.E],
    ],
    Policy.E,
]:
    """Admit a driver now; read R's cancellation capability on its first poll.
    """
    comptime Op = CancellableEffectOperation[A, R, Policy]
    comptime Result = Outcome[
        Tuple[RunDriver[Op], RunObserver[A, Policy.E]], Policy.E
    ]
    var on_memory = recipe._on_memory
    if recipe._refusal:
        return Result.failure(
            _classify_capacity[Policy.E, Policy](
                on_memory, recipe._refusal.value(), policy
            )
        )
    var admission: _RunAdmission[Op]
    var admitted_memory: PreparedMemory
    var admitted_environment: PreparedMemory
    var runtime = RunContext()
    try:
        ref memory = environment.memory()
        admission, admitted_memory, admitted_environment = _RunAdmission[
            Op
        ].prepare_with_memory(memory)
        runtime._wake = _RunWake.prepare(memory)
        runtime._enable_cancellation(memory)
    except error:
        return Result.failure(
            _classify_capacity[Policy.E, Policy](on_memory, error, policy)
        )
    var inner = EffectOperation[A, R, Policy](
        recipe^,
        environment^,
        policy^,
        prepared_memory=admitted_memory^,
        prepared_environment=admitted_environment^,
    )
    return Result.success(admission^.start(Op(inner^), runtime^))


__async def drive_run[
    Op: PendingOperation, //
](mut driver: RunDriver[Op]) raises -> NoneType:
    """Borrow an admitted driver through settlement and publish to its observer.

    Operations that register readiness suspend natively. Cooperative operations
    return to the upstream execution queue between attempts. Keep the driver alive
    until the coroutine finishes. The `raises` marker selects the same linear native
    task ownership as `observe_run`. Effect errors go to the observer as E.
    """
    while not driver.poll():
        var notified = __await driver
        if not notified:
            _suspend_async(_schedule_resume)
    return None


__async def observe_run[
    A: Movable & Deinitable, E: Movable & Deinitable, //
](mut observer: RunObserver[A, E]) raises -> Optional[Outcome[A, E]]:
    """Native coroutine for the upstream linear `create_raising_task` owner.

    The `raises` marker selects RaisingTask, whose non-Deinitable ownership
    rejects abandonment. This function transports all library failures inside E;
    it does not raise an Error. Consume the upstream task with wait or await so
    its chain/frame are destroyed only after completion. Native frame, result,
    error slots and runtime bookkeeping still allocate outside R.
    """
    return __await observer


def _reserve_native_task_storage[
    Result: Movable & Deinitable
](
    memory: PreparedMemory,
    frame_size: Int,
    frame_alignment: Int,
    chain_memory: PreparedMemory,
    chain_size: Int,
    chain_alignment: Int,
) raises MemoryError -> Tuple[
    BufferLease, Optional[BufferLease], BufferLease, Optional[BufferLease]
]:
    if frame_size <= 0 or chain_size < 0:
        raise MemoryError(MemoryError.InvalidLayout)
    if chain_size != 0 and not memory._shares_allocation(chain_memory):
        raise MemoryError(MemoryError.InvalidLayout)
    var frame = memory.allocate_bytes(frame_size, frame_alignment)
    var result: Optional[BufferLease] = None
    comptime if Result != NoneType:
        result = memory.allocate_bytes(size_of[Result](), align_of[Result]())
    var error_slot = memory.allocate_bytes(size_of[Error](), align_of[Error]())
    var chain: Optional[BufferLease] = None
    if chain_size != 0:
        chain = chain_memory.allocate_bytes(chain_size, chain_alignment)
    return frame^, result^, error_slot^, chain^


def unsafe_start_native_drive[
    Op: PendingOperation,
    Install: def(
        var BufferLease, var BufferLease, var Optional[BufferLease]
    ) -> None,
    Finish: def() -> None,
    //,
](
    mut driver: RunDriver[Op],
    memory: PreparedMemory,
    frame_size: Int,
    frame_alignment: Int,
    var install: Install,
    finish_install: Finish,
    *,
    chain_memory: PreparedMemory,
    chain_size: Int,
    chain_alignment: Int,
) raises MemoryError -> RaisingTask[NoneType, origin_of(driver)._mlir_origin]:
    """Admit a native driver task on an executable-installed allocator route.

    The caller verifies that the linked unit task requests frame and error
    storage and no result allocation, and supplies the frame and chain layouts.
    The route owns the frees and must return unclaimed leases. All backing must
    share the driver's allocation root. Refusal leaves the driver and installer untouched.
    """
    if not driver._context:
        raise MemoryError(MemoryError.Closed)
    if not memory._shares_header_allocation(
        driver._context.value()._unsafe_header
    ):
        raise MemoryError(MemoryError.InvalidLayout)
    var frame, _, error_slot, chain = _reserve_native_task_storage[NoneType](
        memory,
        frame_size,
        frame_alignment,
        chain_memory,
        chain_size,
        chain_alignment,
    )
    install(frame^, error_slot^, chain^)
    var task = create_raising_task(drive_run(driver))
    finish_install()
    return task^


def unsafe_start_native_observation[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Install: def(
        var BufferLease,
        var BufferLease,
        var BufferLease,
        var Optional[BufferLease],
    ) -> None,
    Finish: def() -> None,
    //,
](
    mut observer: RunObserver[A, E],
    memory: PreparedMemory,
    frame_size: Int,
    frame_alignment: Int,
    var install: Install,
    finish_install: Finish,
    *,
    chain_memory: PreparedMemory,
    chain_size: Int,
    chain_alignment: Int,
) raises MemoryError -> RaisingTask[
    Optional[Outcome[A, E]], origin_of(observer)._mlir_origin
]:
    """Admit native observation storage before invoking an installed route.

    Unsafe: the caller must verify the concrete coroutine frame layout for
    the linked compiler and install a matching executable allocator route.
    The installer takes frame, result, error and optional chain storage in that
    order. Every region used must share the observer's allocation root.
    A zero chain size leaves the chain region unused. The caller must verify
    any supplied chain layout. The route hands the leases to the runtime and
    reclaims each matching free. The finish callback ends construction routing
    while keeping allocation provenance alive.
    Capacity refusal leaves the installer and coroutine uncalled.
    """
    if not observer._completion._shares_allocation(memory):
        raise MemoryError(MemoryError.InvalidLayout)
    comptime Result = Optional[Outcome[A, E]]
    var frame, result, error_slot, chain = _reserve_native_task_storage[Result](
        memory,
        frame_size,
        frame_alignment,
        chain_memory,
        chain_size,
        chain_alignment,
    )
    install(frame^, result.take(), error_slot^, chain^)
    var task = create_raising_task(observe_run(observer))
    finish_install()
    return task^
