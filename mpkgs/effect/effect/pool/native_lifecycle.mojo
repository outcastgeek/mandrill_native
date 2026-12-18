"""Constructor-paired native pool commands with worker-owned typed completion."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.runtime._asyncrt import create_task
from std.builtin._coroutine import _suspend_async
from std.atomic import Atomic
from effect.runtime.wake import _schedule_resume
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, HasMemory, Exit, _GraphState
from effect.core.outcome import (
    FailureReason,
    LibraryDefect,
    Refusal,
    Defect,
    Outcome,
    CleanupCustody,
    CleanupRecord,
    PrimaryOutcome,
    Finalization,
)
from effect.memory.storage import (
    PreparedMemory,
    SharedSlot,
    Reservation,
    MemoryError,
    ErasedLease,
    _checked_add,
)
from effect.memory.buffer import PreparedValues
from effect.memory._step_frames import _PreparedStepFrames
from effect.runtime.poll import (
    PendingOperation,
    ComposedOperation,
    RunContext,
    _poll_operation,
    _ContinuationBorrow,
)
from effect.runtime.max_cpu import HasMAXTaskProvider
from effect.scope.owner import (
    ScopeFinalization,
    retain_cleanup_failure,
    finish_cleanup,
)
from effect.concurrent.deferred import DeferredError
from effect.concurrent.semaphore import SemaphoreError
from effect.time.schedule import HasClock, Duration
from .native import NativePoolTasks, PreparedNativePoolTask, NativeTaskObserver
from .lifecycle import (
    _Lifecycle,
    _Address,
    _PopulationTarget,
    _AdmittedDisposal,
)


def _capacity[
    E: Movable & Deinitable
](var error: MemoryError) -> FailureReason[E]:
    return FailureReason[E].refused(
        Refusal(error.requested, error.available, 0, error.code)
    )


def _physical_failure[
    E: Movable & Deinitable
](
    var error: MemoryError,
    mapper: Optional[def(SemaphoreError) thin -> E] = None,
) -> FailureReason[E]:
    if case .some(on_error) = mapper:
        return FailureReason[E].expected(
            on_error(SemaphoreError(SemaphoreError.memory_refused, error^))
        )
    return _capacity[E](error^)


def _observation_failure[
    E: Movable & Deinitable
](
    error: DeferredError, mapper: Optional[def(SemaphoreError) thin -> E] = None
) -> FailureReason[E]:
    var defect: Defect
    if error.code == DeferredError.Memory:
        return _physical_failure[E](MemoryError(error.memory_code), mapper)
    elif error.code == DeferredError.Consumed:
        defect = Defect.library(LibraryDefect.FiberOutcomeConsumed)
    elif error.code == DeferredError.Shared:
        defect = Defect.library(LibraryDefect.FiberOutcomeShared)
    else:
        defect = Defect.library(LibraryDefect.FiberObservationOwnership)
    return FailureReason[E].defected(defect^)


@fieldwise_init
struct _Envelope[R: HasMemory & Deinitable](HasMemory, UnsafeAuditedCapture):
    var storage: PreparedMemory
    var environment: Optional[Self.R]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()


def _make_envelope[
    S: HasMemory & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    make: def(S) thin raises MemoryError -> R,
](services: S) raises MemoryError -> _Envelope[R]:
    var memory = services.memory().try_clone()
    var environment = make(services)
    if not memory._shares_allocation(environment.memory()):
        raise MemoryError(MemoryError.InvalidLayout)
    return _Envelope[R](memory^, environment^)


@fieldwise_init
struct _CommandTask[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var owner: ErasedLease
    var commit_fn: Optional[
        def(_Address, _Address) thin raises FailureReason[Self.E] -> None
    ]
    var poll_fn: def(
        _Address, mut RunContext
    ) thin raises DeferredError -> Optional[Exit[NoneType, Self.E]]
    var inline_fn: Optional[
        def(_Address) thin raises FailureReason[Self.E] -> None
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Constructor-paired inline/native controllers own audited command data.
        require_owned_capture[Self.E]()

    def commit(mut self, launcher: _Address) raises FailureReason[Self.E]:
        if case .some(commit) = self.commit_fn:
            commit(self.owner._unsafe_data(), launcher)
        else:
            self.inline_fn.value()(self.owner._unsafe_data())
        _ = self.owner

    def start_inline(mut self) raises FailureReason[Self.E]:
        self.inline_fn.value()(self.owner._unsafe_data())
        _ = self.owner

    def poll(
        mut self, mut context: RunContext
    ) raises DeferredError -> Optional[Exit[NoneType, Self.E]]:
        var result = self.poll_fn(self.owner._unsafe_data(), context)
        _ = self.owner
        return result^


@fieldwise_init
struct _PreparedCommandTask[
    E: Movable & Deinitable,
    S: HasMemory & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    make: def(S) thin raises MemoryError -> R,
](Movable):
    comptime Token = PreparedNativePoolTask[
        NoneType, Self.E, Self.S, Self.R, Self.make
    ]
    var prepared: Optional[Self.Token]
    var running: Optional[NativeTaskObserver[Self.Token.Op, Self.E]]

    @staticmethod
    def _commit(
        address: _Address, launcher: _Address
    ) raises FailureReason[Self.E]:
        var state = address.unsafe_bitcast[Self]()
        var token = state[].prepared.take()
        state[].running = token^.commit(
            launcher.unsafe_bitcast[NativePoolTasks[Self.S, Self.E]]()[]
        )

    @staticmethod
    def _poll(
        address: _Address, mut context: RunContext
    ) raises DeferredError -> Optional[Exit[NoneType, Self.E]]:
        var state = address.unsafe_bitcast[Self]()
        return state[].running.value().poll(context)


@fieldwise_init
struct _InlineCommandTask[
    E: Movable & Deinitable,
    S: HasMemory & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    C: Movable & Deinitable,
    Op: PendingOperation,
    make: def(S) thin raises MemoryError -> R,
    start: def(C, mut _Envelope[R]) thin -> Op,
](Movable):
    var services: SharedSlot[Self.S]
    var capture: Optional[Self.C]
    var envelope: Optional[_Envelope[Self.R]]
    var operation: Optional[Self.Op]
    var on_error: Optional[def(SemaphoreError) thin -> Self.E]

    @staticmethod
    def _commit(address: _Address) raises FailureReason[Self.E]:
        var state = address.unsafe_bitcast[Self]()
        var envelope: _Envelope[Self.R]
        if state[].envelope:
            envelope = state[].envelope.take()
        else:
            try:
                envelope = _make_envelope[Self.S, Self.R, Self.make](
                    state[].services.value()
                )
            except error:
                raise _physical_failure[Self.E](error^, state[].on_error)
        var capture = state[].capture.take()
        state[].operation = Self.start(capture, envelope)

    @staticmethod
    def _poll(
        address: _Address, mut context: RunContext
    ) raises DeferredError -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        return _poll_operation(
            address.unsafe_bitcast[Self]()[].operation.value(), context
        )


struct _Command[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    width: Int,
](Movable, UnsafeAuditedCapture):
    var index: Int
    var identity: Int
    var kind: Int
    var busy: Bool
    var started: Bool
    var published: Atomic[Int64]
    var interruption: Atomic[Int64]
    var task: Optional[_CommandTask[Self.E]]
    var population: Bool
    var target: Optional[_PopulationTarget[Self.T, Self.E]]
    var population_result: Optional[Exit[NoneType, Self.E]]
    var population_control: Optional[FailureReason[Self.E]]
    var value: Optional[Self.T]
    var validation: Optional[Pointer[Self.T, ImmUnsafeUntrackedOrigin]]
    var created: Optional[Exit[Self.T, Self.E]]
    var validated: Optional[Exit[Bool, Self.E]]
    var disposed: Optional[Exit[NoneType, Self.E]]
    var disposal_context: Optional[RunContext]
    var disposal_frames: Optional[_PreparedStepFrames]
    var operation_owner: Optional[SharedSlot[Self]]
    var graph_memory: Optional[PreparedMemory]
    var cleanup: Optional[Reservation[CleanupRecord[Self.E]]]
    var gate: BlockingSpinLock

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The validation pointer comes only from the paired _Lifecycle vtable.
        # Its caller retains the physical entry through active_command and the
        # native join; no application pointer is accepted by this constructor.
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self, index: Int, var cleanup: Reservation[CleanupRecord[Self.E]]
    ):
        self.index = index
        self.identity = 0
        self.kind = 0
        self.busy = False
        self.started = False
        self.published = Atomic(Int64(0))
        self.interruption = Atomic(Int64(0))
        self.task = None
        self.population = False
        self.target = None
        self.population_result = None
        self.population_control = None
        self.value = None
        self.validation = None
        self.created = None
        self.validated = None
        self.disposed = None
        self.disposal_context = None
        self.disposal_frames = None
        self.operation_owner = None
        self.graph_memory = None
        self.cleanup = cleanup^
        self.gate = BlockingSpinLock()


@fieldwise_init
struct _DisposalFrame[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    width: Int,
](Movable):
    var record: SharedSlot[_Command[Self.T, Self.E, Self.R, Self.width]]
    var diagnostic: Optional[Reservation[CleanupRecord[Self.E]]]
    var retarget_failure: Optional[MemoryError]
    var retargeted: Bool
    var done: Bool
    var on_error: Optional[def(SemaphoreError) thin -> Self.E]

    @staticmethod
    def _poll(
        address: _Address, mut value: Optional[Self.T], mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.E]]:
        var frame = address.unsafe_bitcast[Self]()
        if frame[].done:
            return None
        var cell = frame[].record._unsafe_mut_pointer()
        if not frame[].retargeted:
            frame[].retargeted = True
            try:
                var trace = context.trace.try_clone()
                cell[].disposal_context.value().trace = trace^
            except error:
                frame[].retarget_failure = error^
        if not cell[].started:
            if not cell[].value:
                if not value:
                    frame[].done = True
                    return Exit[NoneType, Self.E].success(None)
                cell[].value = value.take()
            try:
                cell[].task.value().start_inline()
            except reason:
                value = cell[].value.take()
                frame[].done = True
                return Exit[NoneType, Self.E].failure(reason^)
            cell[].started = True
        var task = cell[].task.take()
        var observer = RunContext()
        observer.mask_depth = 1
        # Lend the current driver's channel without retaining after admission.
        observer._wake = context._wake.take() if context._wake else None
        var ready: Optional[Exit[NoneType, Self.E]]
        try:
            var frontier = _ContinuationBorrow(observer, context)
            ready = task.poll(observer)
            _ = frontier^
        except error:
            ready = Exit[NoneType, Self.E].failure(
                _observation_failure[Self.E](error, frame[].on_error)
            )
        context._wake = observer._wake.take() if observer._wake else None
        if observer._wake_armed:
            context._wake_armed = True
        if not ready:
            cell[].task = task^
            return None
        var control: Optional[FailureReason[Self.E]] = None
        try:
            _ = ready.take().take()
        except reason:
            control = reason^
        var result: Exit[NoneType, Self.E]
        if cell[].disposed:
            result = cell[].disposed.take()
            if control:
                result = finish_cleanup(
                    result^,
                    Exit[NoneType, Self.E].failure(control.take()),
                    cell[].cleanup.take(),
                )
        elif control:
            result = Exit[NoneType, Self.E].failure(control.take())
        else:
            result = Exit[NoneType, Self.E].failure(
                FailureReason[Self.E].defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            )
        if frame[].retarget_failure:
            result = finish_cleanup(
                result^,
                Exit[NoneType, Self.E].failure(
                    _physical_failure[Self.E](
                        frame[].retarget_failure.take(), frame[].on_error
                    )
                ),
                frame[].diagnostic.take(),
            )
        frame[].done = True
        return result^

    def __deinit__(deinit self):
        # A cold token retains its wrapper, whose capture owns this same cell.
        # Break that constructor-paired cycle before retiring the frame owner.
        var cell = self.record._unsafe_mut_pointer()
        if cell[].task:
            _ = cell[].task.take()
        cell[].operation_owner = None
        _ = self.record^


@fieldwise_init
struct _Factories[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Validate: def(T) -> Effect[Bool, E, R],
    Dispose: def(var T) -> Effect[NoneType, E, R],
](Movable, UnsafeAuditedCapture):
    var create: Effect[Self.T, Self.E, Self.R]
    var validate: Self.Validate
    var dispose: Self.Dispose
    var on_error: Optional[def(SemaphoreError) thin -> Self.E]

    def physical_failure(self, var error: MemoryError) -> FailureReason[Self.E]:
        return _physical_failure[Self.E](error^, self.on_error)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Validate]()
        require_owned_capture[Self.Dispose]()


@fieldwise_init
struct _Capture[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: Movable & Deinitable,
    width: Int,
](Movable):
    var record: SharedSlot[_Command[Self.T, Self.E, Self.R, Self.width]]
    var factories: SharedSlot[Self.F]


struct _RunCommand[
    T: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Validate: def(T) -> Effect[Bool, ErrorType, R],
    Dispose: def(var T) -> Effect[NoneType, ErrorType, R],
    width: Int,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Self.ErrorType]
    comptime F = _Factories[
        Self.T, Self.ErrorType, Self.R, Self.Validate, Self.Dispose
    ]
    comptime C = _Capture[Self.T, Self.ErrorType, Self.R, Self.F, Self.width]
    var record: Optional[
        SharedSlot[_Command[Self.T, Self.ErrorType, Self.R, Self.width]]
    ]
    var environment: Optional[Self.R]
    var creating: Optional[Effect[Self.T, Self.ErrorType, Self.R]]
    var validating: Optional[Effect[Bool, Self.ErrorType, Self.R]]
    var disposing: Optional[Effect[NoneType, Self.ErrorType, Self.R]]
    var create_cursor: Optional[_GraphState[Self.T, Self.ErrorType, Self.R]]
    var validate_cursor: Optional[_GraphState[Bool, Self.ErrorType, Self.R]]
    var dispose_cursor: Optional[_GraphState[NoneType, Self.ErrorType, Self.R]]
    var initial: Optional[Self.E]
    var disposal_context: Optional[RunContext]
    var kind: Int
    var done: Bool
    var creation_complete: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Private cursors establish borrows only after this owning operation
        # reaches its stable pending frame. Teardown retires cursors before R.
        require_owned_capture[Self.T]()
        require_owned_capture[Self.ErrorType]()
        require_owned_capture[Self.R]()
        Self.F.audit_capture()

    def __init__(out self):
        self.record = None
        self.environment = None
        self.creating = None
        self.validating = None
        self.disposing = None
        self.create_cursor = None
        self.validate_cursor = None
        self.dispose_cursor = None
        self.initial = None
        self.disposal_context = None
        self.kind = 0
        self.done = False
        self.creation_complete = False

    @staticmethod
    def make(capture: Self.C, mut envelope: _Envelope[Self.R]) -> Self:
        var operation = Self()
        var admitted = capture.record._unsafe_mut_pointer()
        if admitted[].operation_owner:
            operation.record = admitted[].operation_owner.take()
        else:
            try:
                operation.record = capture.record.try_clone()
            except error:
                operation.initial = capture.factories.value().physical_failure(
                    error^
                )
                return operation^
        operation.environment = envelope.environment.take()
        var record = operation.record.value()._unsafe_mut_pointer()
        operation.kind = record[].kind
        if operation.kind == 1:
            try:
                operation.creating = (
                    capture.factories.value().create.try_clone_shared()
                )
            except error:
                operation.initial = capture.factories.value().physical_failure(
                    error^
                )
            operation.create_cursor = _GraphState[
                Self.T, Self.ErrorType, Self.R
            ]()
        elif operation.kind == 2:
            operation.validating = capture.factories.value().validate(
                record[].validation.value()[]
            )
            operation.validate_cursor = _GraphState[
                Bool, Self.ErrorType, Self.R
            ]()
        else:
            if record[].disposal_context:
                operation.disposal_context = record[].disposal_context.take()
            var value = record[].value.take()
            operation.disposing = capture.factories.value().dispose(value^)
            if record[].disposal_frames:
                operation.dispose_cursor = _GraphState[
                    NoneType, Self.ErrorType, Self.R
                ](
                    record[].graph_memory.take(),
                    prepared_frames=record[].disposal_frames.take(),
                )
            else:
                operation.dispose_cursor = _GraphState[
                    NoneType, Self.ErrorType, Self.R
                ]()
        return operation^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.kind == 1:
            if case .some(ref cursor) = self.create_cursor:
                cursor._request_interrupt()
        elif self.kind == 2:
            if case .some(ref cursor) = self.validate_cursor:
                cursor._request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.disposal_context:
            var isolated = self.disposal_context.take()
            # Cleanup keeps its identity; readiness follows the current driver.
            var captured_wake = isolated._wake^
            isolated._wake = context._wake.take() if context._wake else None
            isolated._wake_armed = False
            var frontier = _ContinuationBorrow(isolated, context)
            var result = self._poll(isolated)
            _ = frontier^
            context._wake = isolated._wake.take() if isolated._wake else None
            if isolated._wake_armed:
                context._wake_armed = True
            isolated._wake = captured_wake^
            self.disposal_context = isolated^
            return result^
        return self._poll(context)

    def _poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if not self.record or self.kind != 1:
            return self._poll_body(context)
        var record = self.record.value()._unsafe_mut_pointer()
        if not record[].population:
            return self._poll_body(context)
        if self.done:
            return None
        if not self.creation_complete:
            var body = self._poll_body(context)
            if not body:
                return None
            try:
                _ = body.take().take()
            except reason:
                if not record[].created:
                    record[].created = Exit[Self.T, Self.ErrorType].failure(
                        reason^
                    )
            self.creation_complete = True
            self.done = False
        var target = record[].target.take()
        var saved = context.mask_depth
        context.mask_depth = max(1, saved)
        var result = target.poll(record[].created, context)
        context.mask_depth = saved
        _ = target.owner
        if not result:
            record[].target = target^
        else:
            self.done = True
            record[].published.store(1)
        _ = self.record
        return result^

    def _poll_body(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        if self.initial:
            self.done = True
            return Outcome[NoneType, Self.E].failure(self.initial.take())
        var record = self.record.value()._unsafe_mut_pointer()
        if self.kind != 3 and record[].interruption.load() != 0:
            context.request_cancel()
            self.request_interrupt()
        var saved = context.mask_depth
        var preserved = context._preserve_terminal_success
        if self.kind == 3:
            context.mask_depth = max(1, saved)
        elif self.kind == 1:
            context._preserve_terminal_success = True
        var complete = False
        if self.kind == 1:
            var ready = self.create_cursor.value()._unsafe_poll(
                self.creating.value(), self.environment.value(), context
            )
            if ready:
                record[].created = ready.take()
                self.create_cursor = None
                complete = True
        elif self.kind == 2:
            var ready = self.validate_cursor.value()._unsafe_poll(
                self.validating.value(), self.environment.value(), context
            )
            if ready:
                record[].validated = ready.take()
                self.validate_cursor = None
                complete = True
        else:
            var ready = self.dispose_cursor.value()._unsafe_poll(
                self.disposing.value(), self.environment.value(), context
            )
            if ready:
                record[].disposed = ready.take()
                self.dispose_cursor = None
                complete = True
        context.mask_depth = saved
        context._preserve_terminal_success = preserved
        if not complete:
            return None
        # Complete Exit is owned by the stable command cell before unmasking.
        if not record[].population:
            record[].published.store(1)
        self.done = True
        return Outcome[NoneType, Self.E].success(None)

    def __deinit__(deinit self):
        if not self.done:
            _ = self.settle_driver_loss()
        _ = self.create_cursor^
        _ = self.validate_cursor^
        _ = self.dispose_cursor^
        _ = self.creating^
        _ = self.validating^
        _ = self.disposing^
        _ = self.disposal_context^
        _ = self.environment^
        _ = self.record^

    def settle_driver_loss(mut self) -> Self.E:
        if self.done:
            return self.driver_lost()
        self.request_interrupt()
        var context = RunContext()
        context.request_cancel()
        # Try a zero-allocation synchronous poll first; only fall back to the
        # cooperative drain when accepted command work remains pending.
        if not _poll_operation(self, context):
            var task = create_task(_drain_command(self, context))
            _ = task.wait()
        return self.driver_lost()


__async def _drain_command[
    Op: PendingOperation
](mut operation: Op, mut context: RunContext) -> NoneType:
    while not _poll_operation(operation, context):
        _suspend_async(_schedule_resume)
    return None


@fieldwise_init
struct _NativeBound[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    Validate: def(T) -> Effect[Bool, E, R],
    Dispose: def(var T) -> Effect[NoneType, E, R],
    make: def(S) thin raises MemoryError -> R,
    on_memory: def(MemoryError) thin -> E,
](Movable, UnsafeAuditedCapture):
    comptime Record = _Command[Self.T, Self.E, Self.R, Self.S.task_width]
    comptime F = _Factories[Self.T, Self.E, Self.R, Self.Validate, Self.Dispose]
    comptime Run = _RunCommand[
        Self.T, Self.E, Self.R, Self.Validate, Self.Dispose, Self.S.task_width
    ]
    comptime WorkerRecipe = Effect[NoneType, Self.E, _Envelope[Self.R]]
    var controls: PreparedMemory
    var launcher: NativePoolTasks[Self.S, Self.E]
    var factories: SharedSlot[Self.F]
    var records: PreparedValues[SharedSlot[Self.Record]]
    var dynamic: Bool
    var gate: BlockingSpinLock
    var cleanups: CleanupCustody[Self.E]
    var report: Optional[ScopeFinalization[Self.E]]
    var finished: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.F.audit_capture()
        require_owned_capture[Self.S]()

    def __deinit__(deinit self):
        _ = self.launcher.shutdown()
        _ = self.records^
        _ = self.factories^

    def take_cleanups(mut self) -> CleanupCustody[Self.E]:
        var custody = self.cleanups^
        self.cleanups = CleanupCustody[Self.E]()
        return custody^

    def make_row(
        mut self, index: Int
    ) raises MemoryError -> SharedSlot[Self.Record]:
        var slot = self.controls.reserve[Self.Record]()
        var cleanup = self.controls.reserve[CleanupRecord[Self.E]]()
        return slot^.initialize(Self.Record(index, cleanup^)).share()

    def make_worker_recipe(
        self, owner: SharedSlot[Self.Record]
    ) raises MemoryError -> Self.WorkerRecipe:
        var capture = Self.Run.C(owner.try_clone(), self.factories.try_clone())
        var selected = self.controls.try_clone()
        var wrapper = Self.WorkerRecipe.pending_reason[
            Self.Run.C, Self.Run, Self.Run.make, Self.on_memory
        ](capture^, selected)
        if wrapper._refusal:
            raise wrapper._refusal.take()
        return wrapper^

    def grow(mut self) raises MemoryError -> Int:
        # Admit replacement metadata and the new row before moving owners.
        var index = len(self.records)
        var capacity = self.records.capacity()
        if index < capacity:
            self.records._unsafe_append_reserved(self.make_row(index))
            return index
        if capacity == Int.max:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        var required = _checked_add(index, 1)
        var target = (
            max(required, capacity * 2) if capacity
            <= Int.max // 2 else required
        )
        var records: PreparedValues[SharedSlot[Self.Record]]
        try:
            records = PreparedValues[SharedSlot[Self.Record]](
                self.controls, target
            )
        except error:
            if target > required:
                records = PreparedValues[SharedSlot[Self.Record]](
                    self.controls, required
                )
            else:
                raise error^
        var record = self.make_row(index)
        while len(self.records):
            var previous = self.records.pop_front()
            records._unsafe_append_reserved(previous.take())
        records._unsafe_append_reserved(record^)
        self.records = records^
        return index

    def enter(
        mut self, identity: Int, kind: Int
    ) raises MemoryError -> Optional[SharedSlot[Self.Record]]:
        with BlockingScopedLock(self.gate):
            var free = -1
            for index in range(len(self.records)):
                ref owner = self.records._unsafe_at(index)
                var cell = owner._unsafe_mut_pointer()
                if cell[].identity == identity and cell[].kind != 0:
                    if cell[].kind != kind or cell[].busy:
                        return None
                    var held = owner.try_clone()
                    cell[].busy = True
                    return held^
                if free < 0 and cell[].kind == 0:
                    free = index
            if free < 0:
                if not self.dynamic:
                    raise MemoryError(MemoryError.NoSlot)
                free = self.grow()
            ref owner = self.records._unsafe_at(free)
            var held = owner.try_clone()
            var cell = held._unsafe_mut_pointer()
            cell[].identity = identity
            cell[].kind = kind
            cell[].busy = True
            cell[].started = False
            cell[].published.store(0)
            cell[].interruption.store(0)
            cell[].population = False
            return held^

    def find(
        mut self, identity: Int, kind: Int
    ) raises MemoryError -> Optional[SharedSlot[Self.Record]]:
        with BlockingScopedLock(self.gate):
            for index in range(len(self.records)):
                ref owner = self.records._unsafe_at(index)
                var cell = owner._unsafe_mut_pointer()
                if cell[].identity == identity and cell[].kind == kind:
                    if cell[].busy:
                        return None
                    var held = owner.try_clone()
                    cell[].busy = True
                    return held^
        return None

    def leave(mut self, owner: SharedSlot[Self.Record], completed: Bool):
        var cell = owner._unsafe_mut_pointer()
        with BlockingScopedLock(self.gate):
            cell[].busy = False
            if completed:
                cell[].identity = 0
                cell[].kind = 0
                cell[].started = False
                cell[].validation = None
                cell[].value = None
                cell[].population = False
                cell[].target = None

    @staticmethod
    def fail(
        cell: Pointer[Self.Record, MutUnsafeUntrackedOrigin],
        var reason: FailureReason[Self.E],
    ):
        var payload = Optional(reason^)
        if cell[].kind == 1:
            cell[].created = Exit[Self.T, Self.E].failure(payload.take())
        elif cell[].kind == 2:
            cell[].validated = Exit[Bool, Self.E].failure(payload.take())
        else:
            cell[].disposed = Exit[NoneType, Self.E].failure(payload.take())

    def prepare_task(
        self, owner: SharedSlot[Self.Record], *, eager_environment: Bool = False
    ) raises FailureReason[Self.E] -> _CommandTask[Self.E]:
        comptime Task = _InlineCommandTask[
            Self.E,
            Self.S,
            Self.R,
            Self.Run.C,
            Self.Run,
            Self.make,
            Self.Run.make,
        ]
        try:
            var reserved = self.controls.reserve[Task]()
            var services = self.launcher._root.value().services.try_clone()
            var capture = Self.Run.C(
                owner.try_clone(), self.factories.try_clone()
            )
            var environment: Optional[_Envelope[Self.R]] = None
            if eager_environment:
                environment = _make_envelope[Self.S, Self.R, Self.make](
                    services.value()
                )
            var task = reserved^.initialize(
                Task(
                    services^,
                    capture^,
                    environment^,
                    None,
                    self.factories.value().on_error,
                )
            )
            return _CommandTask[Self.E](
                task^._unsafe_erase(), None, Task._poll, Task._commit
            )
        except error:
            raise self.factories.value().physical_failure(error^)

    def prepare_native_task(
        self, var recipe: Self.WorkerRecipe, mut context: RunContext
    ) raises FailureReason[Self.E] -> _CommandTask[Self.E]:
        comptime Task = _PreparedCommandTask[
            Self.E,
            Self.S,
            _Envelope[Self.R],
            _make_envelope[Self.S, Self.R, Self.make],
        ]
        var reserved: Reservation[Task]
        try:
            reserved = self.controls.reserve[Task]()
        except error:
            raise self.factories.value().physical_failure(error^)
        var token: Task.Token
        try:
            token = self.launcher.prepare_launch[
                NoneType,
                _Envelope[Self.R],
                _make_envelope[Self.S, Self.R, Self.make],
            ](recipe^, context)
        except reason:
            if self.factories.value().on_error and reason._arm.isa[Refusal]():
                var arm = reason^._take_arm()
                var refusal = arm^.unwrap[Refusal]()
                raise self.factories.value().physical_failure(
                    MemoryError(
                        refusal.code,
                        refusal.requested_bytes,
                        refusal.available_bytes,
                    )
                )
            raise reason^
        var task = reserved^.initialize(Task(token^, None))
        return _CommandTask[Self.E](
            task^._unsafe_erase(), Task._commit, Task._poll, None
        )

    def advance(
        mut self, owner: SharedSlot[Self.Record], mut context: RunContext
    ) -> Bool:
        var cell = owner._unsafe_mut_pointer()
        if not cell[].started:
            if not cell[].cleanup:
                try:
                    cell[].cleanup = self.controls.reserve[
                        CleanupRecord[Self.E]
                    ]()
                except error:
                    Self.fail(
                        cell, self.factories.value().physical_failure(error^)
                    )
                    cell[].started = True
                    return True
            if not cell[].task:
                try:
                    cell[].task = self.prepare_task(owner)
                except reason:
                    Self.fail(cell, reason^)
                    cell[].started = True
                    return True
            try:
                cell[].task.value().commit(
                    _Address(unsafe_from_address=Int(Pointer(to=self.launcher)))
                )
                cell[].started = True
            except reason:
                Self.fail(cell, reason^)
                cell[].started = True
                return True
        if not cell[].task:
            return True
        var task = cell[].task.take()
        var observer = RunContext()
        observer.mask_depth = 1
        var ready: Optional[Exit[NoneType, Self.E]]
        try:
            if task.inline_fn:
                var frontier = _ContinuationBorrow(observer, context)
                ready = task.poll(observer)
                _ = frontier^
            else:
                ready = task.poll(observer)
        except error:
            Self.fail(
                cell,
                _observation_failure[Self.E](
                    error, self.factories.value().on_error
                ),
            )
            return True
        context._inherit_readiness(observer)
        if not ready:
            cell[].task = task^
            return False
        var present = (
            Bool(cell[].created)
            or Bool(cell[].validated)
            or Bool(cell[].disposed)
        )
        try:
            _ = ready.take().take()
        except reason:
            if not present:
                Self.fail(cell, reason^)
            elif not reason.is_interrupted():
                with BlockingScopedLock(self.gate):
                    retain_cleanup_failure(
                        self.cleanups, reason^, cell[].cleanup.take()
                    )
        return True

    @staticmethod
    def _prepare_population(
        address: _Address,
        identity: Int,
        var target: _PopulationTarget[Self.T, Self.E],
        mut context: RunContext,
    ) -> Exit[NoneType, Self.E]:
        var bound = address.unsafe_bitcast[Self]()
        var selected: Optional[SharedSlot[Self.Record]]
        try:
            selected = bound[].enter(identity, 1)
        except error:
            return Exit[NoneType, Self.E].failure(
                bound[].factories.value().physical_failure(error^)
            )
        if not selected:
            return Exit[NoneType, Self.E].failure(
                _physical_failure[Self.E](MemoryError(MemoryError.Busy))
            )
        var owner = selected.take()
        var cell = owner._unsafe_mut_pointer()
        if cell[].population or cell[].started or cell[].task:
            bound[].leave(owner, False)
            return Exit[NoneType, Self.E].failure(
                _physical_failure[Self.E](MemoryError(MemoryError.Busy))
            )
        if not cell[].cleanup:
            try:
                cell[].cleanup = bound[].controls.reserve[
                    CleanupRecord[Self.E]
                ]()
            except error:
                bound[].leave(owner, True)
                return Exit[NoneType, Self.E].failure(
                    bound[].factories.value().physical_failure(error^)
                )
        cell[].population = True
        cell[].target = target^
        var recipe: Self.WorkerRecipe
        try:
            recipe = bound[].make_worker_recipe(owner)
        except error:
            cell[].target = None
            bound[].leave(owner, True)
            return Exit[NoneType, Self.E].failure(
                bound[].factories.value().physical_failure(error^)
            )
        try:
            cell[].task = bound[].prepare_native_task(recipe^, context)
        except reason:
            cell[].target = None
            bound[].leave(owner, True)
            return Exit[NoneType, Self.E].failure(reason^)
        bound[].leave(owner, False)
        return Exit[NoneType, Self.E].success(None)

    @staticmethod
    def _commit_population(
        address: _Address, identity: Int, mut unused_context: RunContext
    ) -> Exit[NoneType, Self.E]:
        var bound = address.unsafe_bitcast[Self]()
        var selected: Optional[SharedSlot[Self.Record]]
        try:
            selected = bound[].find(identity, 1)
        except error:
            return Exit[NoneType, Self.E].failure(
                bound[].factories.value().physical_failure(error^)
            )
        if not selected:
            return Exit[NoneType, Self.E].failure(
                _physical_failure[Self.E](MemoryError(MemoryError.Busy))
            )
        var owner = selected.take()
        var cell = owner._unsafe_mut_pointer()
        if not cell[].population or not cell[].task or cell[].started:
            bound[].leave(owner, False)
            return Exit[NoneType, Self.E].failure(
                _physical_failure[Self.E](
                    MemoryError(MemoryError.InvalidLayout)
                )
            )
        try:
            cell[].task.value().commit(
                _Address(unsafe_from_address=Int(Pointer(to=bound[].launcher)))
            )
            cell[].started = True
        except reason:
            # Dispatch rejection settles through the same owning target as an
            # accepted result; subsequent prepared jobs still dispatch.
            cell[].task = None
            cell[].created = Exit[Self.T, Self.E].failure(reason^)
            cell[].started = True
            bound[].leave(owner, False)
            return Exit[NoneType, Self.E].success(None)
        bound[].leave(owner, False)
        return Exit[NoneType, Self.E].success(None)

    @staticmethod
    def _poll_population(
        address: _Address, identity: Int, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.E]]:
        var bound = address.unsafe_bitcast[Self]()
        var selected: Optional[SharedSlot[Self.Record]]
        try:
            selected = bound[].find(identity, 1)
        except error:
            return Exit[NoneType, Self.E].failure(
                bound[].factories.value().physical_failure(error^)
            )
        if not selected:
            return None
        var owner = selected.take()
        var cell = owner._unsafe_mut_pointer()
        if not cell[].started:
            bound[].leave(owner, False)
            return None
        if cell[].task:
            var task = cell[].task.take()
            var observer = RunContext()
            observer.mask_depth = 1
            var native: Optional[Exit[NoneType, Self.E]]
            try:
                native = task.poll(observer)
            except error:
                native = Exit[NoneType, Self.E].failure(
                    _observation_failure[Self.E](
                        error, bound[].factories.value().on_error
                    )
                )
            context._inherit_readiness(observer)
            if not native:
                cell[].task = task^
                bound[].leave(owner, False)
                return None
            cell[].population_result = native.take()
            if cell[].target:
                # A refused native start has no worker to publish its target.
                # Preserve any actual T already produced by a failed worker.
                try:
                    _ = cell[].population_result.take().take()
                    if not cell[].created:
                        cell[].created = Exit[Self.T, Self.E].failure(
                            FailureReason[Self.E].defected(
                                Defect.library(
                                    LibraryDefect.MissingInterpreterOutcome
                                )
                            )
                        )
                except reason:
                    if cell[].created:
                        cell[].population_control = reason^
                    else:
                        cell[].created = Exit[Self.T, Self.E].failure(reason^)
        if cell[].target:
            var target = cell[].target.take()
            var saved = context.mask_depth
            context.mask_depth = max(1, saved)
            var published = target.poll(cell[].created, context)
            context.mask_depth = saved
            _ = target.owner
            if not published:
                cell[].target = target^
                bound[].leave(owner, False)
                return None
            var outcome = published.take()
            if cell[].population_control:
                outcome = finish_cleanup(
                    outcome^,
                    Exit[NoneType, Self.E].failure(
                        cell[].population_control.take()
                    ),
                    cell[].cleanup.take(),
                )
            cell[].population_result = outcome^
        var result = cell[].population_result.take()
        if cell[].population_control:
            result = finish_cleanup(
                result^,
                Exit[NoneType, Self.E].failure(
                    cell[].population_control.take()
                ),
                cell[].cleanup.take(),
            )
        bound[].leave(owner, True)
        return result^

    @staticmethod
    def _reject_population(
        address: _Address, identity: Int, var reason: FailureReason[Self.E]
    ):
        var bound = address.unsafe_bitcast[Self]()
        var selected: Optional[Pointer[Self.Record, MutUnsafeUntrackedOrigin]] = None
        with BlockingScopedLock(bound[].gate):
            for index in range(len(bound[].records)):
                var cell = (
                    bound[].records._unsafe_at(index)._unsafe_mut_pointer()
                )
                if cell[].identity == identity and cell[].population:
                    selected = cell
                    cell[].busy = True
                    break
        if not selected:
            return
        var cell = selected.take()
        if cell[].started:
            # An accepted callback remains owned; rejection cannot revoke it.
            cell[].population_control = reason^
        else:
            if cell[].task:
                _ = cell[].task.take()
            cell[].created = Exit[Self.T, Self.E].failure(reason^)
            cell[].started = True
        with BlockingScopedLock(bound[].gate):
            cell[].busy = False

    @staticmethod
    def _abort_population(address: _Address, identity: Int):
        var bound = address.unsafe_bitcast[Self]()
        var found: Optional[Pointer[Self.Record, MutUnsafeUntrackedOrigin]] = None
        with BlockingScopedLock(bound[].gate):
            for index in range(len(bound[].records)):
                var cell = (
                    bound[].records._unsafe_at(index)._unsafe_mut_pointer()
                )
                if (
                    cell[].identity == identity
                    and cell[].population
                    and not cell[].started
                ):
                    found = cell
                    cell[].busy = True
                    break
        if not found:
            return
        var selected = found.take()
        # The constructor-paired lifecycle owner retains every row across this
        # callback, including table growth. No table reference escapes its gate.
        if selected[].task:
            _ = selected[].task.take()
        selected[].target = None
        selected[].population_result = None
        selected[].population_control = None
        with BlockingScopedLock(bound[].gate):
            selected[].identity = 0
            selected[].kind = 0
            selected[].population = False
            selected[].busy = False

    @staticmethod
    def _create(
        address: _Address, identity: Int, mut context: RunContext
    ) -> Optional[Exit[Self.T, Self.E]]:
        var bound = address.unsafe_bitcast[Self]()
        var selected: Optional[SharedSlot[Self.Record]]
        try:
            selected = bound[].enter(identity, 1)
        except error:
            return Exit[Self.T, Self.E].failure(
                bound[].factories.value().physical_failure(error^)
            )
        if not selected:
            return None
        var owner = selected.take()
        var cell = owner._unsafe_mut_pointer()
        var complete = bound[].advance(owner, context)
        var result: Optional[Exit[Self.T, Self.E]] = None
        if complete:
            result = cell[].created.take()
        bound[].leave(owner, complete)
        return result^

    @staticmethod
    def _validate(
        address: _Address,
        identity: Int,
        value: Pointer[Self.T, ImmUnsafeUntrackedOrigin],
        mut context: RunContext,
    ) -> Optional[Exit[Bool, Self.E]]:
        var bound = address.unsafe_bitcast[Self]()
        var selected: Optional[SharedSlot[Self.Record]]
        try:
            selected = bound[].enter(identity, 2)
        except error:
            return Exit[Bool, Self.E].failure(
                bound[].factories.value().physical_failure(error^)
            )
        if not selected:
            return None
        var owner = selected.take()
        var cell = owner._unsafe_mut_pointer()
        if not cell[].started:
            cell[].validation = value
        var complete = bound[].advance(owner, context)
        var result: Optional[Exit[Bool, Self.E]] = None
        if complete:
            result = cell[].validated.take()
        bound[].leave(owner, complete)
        return result^

    @staticmethod
    def _admit_disposal(
        address: _Address, mut context: RunContext
    ) -> Exit[ErasedLease, Self.E]:
        var bound = address.unsafe_bitcast[Self]()
        comptime Frame = _DisposalFrame[
            Self.T, Self.E, Self.R, Self.S.task_width
        ]
        var frame: Reservation[Frame]
        var record: SharedSlot[Self.Record]
        var operation_owner: SharedSlot[Self.Record]
        var isolated: RunContext
        var diagnostic: Reservation[CleanupRecord[Self.E]]
        try:
            isolated = context._cleanup_context()
            frame = bound[].controls.reserve[Frame]()
            diagnostic = bound[].controls.reserve[CleanupRecord[Self.E]]()
            var slot = bound[].controls.reserve[Self.Record]()
            var cleanup = bound[].controls.reserve[CleanupRecord[Self.E]]()
            record = slot^.initialize(Self.Record(-1, cleanup^)).share()
            record._unsafe_mut_pointer()[].kind = 3
            operation_owner = record.try_clone()
            record._unsafe_mut_pointer()[].graph_memory = (
                bound[].controls.try_clone()
            )
            var result_slot = bound[].controls.reserve[Exit[NoneType, Self.E]]()
            # Admit the actual selected slab geometry before the callback can
            # reveal its concrete pending-operation type. Later use checks fit.
            var evaluator = bound[].controls.allocate_bytes(
                bound[].controls._unsafe_header[].slot_bytes,
                bound[].controls._unsafe_header[].alignment,
            )
            record._unsafe_mut_pointer()[].disposal_frames = (
                _PreparedStepFrames(
                    result_slot^.erase_uninitialized(),
                    evaluator^.into_uninitialized(),
                )
            )
        except error:
            return Exit[ErasedLease, Self.E].failure(
                bound[].factories.value().physical_failure(error^)
            )
        try:
            record._unsafe_mut_pointer()[].task = bound[].prepare_task(
                record, eager_environment=True
            )
        except reason:
            return Exit[ErasedLease, Self.E].failure(reason^)
        record._unsafe_mut_pointer()[].operation_owner = operation_owner^
        record._unsafe_mut_pointer()[].disposal_context = isolated^
        var admitted = frame^.initialize(
            Frame(
                record^,
                diagnostic^,
                None,
                False,
                False,
                bound[].factories.value().on_error,
            )
        )
        return Exit[ErasedLease, Self.E].success(admitted^._unsafe_erase())

    @staticmethod
    def _poll_admitted_disposal(
        unused_address: _Address,
        mut frame: ErasedLease,
        mut value: Optional[Self.T],
        mut context: RunContext,
    ) -> Optional[Exit[NoneType, Self.E]]:
        comptime Frame = _DisposalFrame[
            Self.T, Self.E, Self.R, Self.S.task_width
        ]
        var result = Frame._poll(frame._unsafe_data(), value, context)
        _ = frame
        return result^

    @staticmethod
    def _independent_disposal_now(address: _Address) -> Duration:
        comptime Frame = _DisposalFrame[
            Self.T, Self.E, Self.R, Self.S.task_width
        ]
        comptime Task = _InlineCommandTask[
            Self.E,
            Self.S,
            Self.R,
            Self.Run.C,
            Self.Run,
            Self.make,
            Self.Run.make,
        ]
        var frame = address.unsafe_bitcast[Frame]()
        var task = (
            frame[]
            .record.value()
            .task.value()
            .owner._unsafe_data()
            .unsafe_bitcast[Task]()
        )
        return task[].services.value().clock().now()

    @staticmethod
    def _admit_independent_disposal(
        address: _Address, mut context: RunContext
    ) -> Exit[_AdmittedDisposal[Self.T, Self.E], Self.E]:
        comptime Frame = _DisposalFrame[
            Self.T, Self.E, Self.R, Self.S.task_width
        ]
        var admitted = Self._admit_disposal(address, context)
        var owner: ErasedLease
        try:
            owner = admitted^.take()
        except reason:
            return Exit[_AdmittedDisposal[Self.T, Self.E], Self.E].failure(
                reason^
            )
        return Exit[_AdmittedDisposal[Self.T, Self.E], Self.E].success(
            _AdmittedDisposal[Self.T, Self.E](
                owner^, Frame._poll, Self._independent_disposal_now
            )
        )

    @staticmethod
    def _dispose(
        address: _Address,
        identity: Int,
        mut value: Optional[Self.T],
        mut context: RunContext,
    ) -> Optional[Exit[NoneType, Self.E]]:
        var bound = address.unsafe_bitcast[Self]()
        var selected: Optional[SharedSlot[Self.Record]]
        try:
            selected = bound[].enter(identity, 3)
        except error:
            return Exit[NoneType, Self.E].failure(
                bound[].factories.value().physical_failure(error^)
            )
        if not selected:
            return None
        var owner = selected.take()
        var cell = owner._unsafe_mut_pointer()
        if not cell[].started and not cell[].value:
            cell[].value = value.take()
        var complete = bound[].advance(owner, context)
        var result: Optional[Exit[NoneType, Self.E]] = None
        if complete:
            result = cell[].disposed.take()
        bound[].leave(owner, complete)
        return result^

    @staticmethod
    def _command(address: _Address, identity: Int) -> Int:
        var bound = address.unsafe_bitcast[Self]()
        with BlockingScopedLock(bound[].gate):
            for index in range(len(bound[].records)):
                var cell = (
                    bound[].records._unsafe_at(index)._unsafe_mut_pointer()
                )
                if cell[].identity == identity:
                    return cell[].kind
        return 0

    @staticmethod
    def _interrupt(address: _Address, identity: Int):
        # Creation and validation remain cancellable; accepted disposal is masked.
        # The paired driver retains its command and physical entry until join.
        var bound = address.unsafe_bitcast[Self]()
        with BlockingScopedLock(bound[].gate):
            for index in range(len(bound[].records)):
                var record = (
                    bound[].records._unsafe_at(index)._unsafe_mut_pointer()
                )
                if record[].identity == identity and record[].kind != 3:
                    record[].interruption.store(1)

    @staticmethod
    def _interrupt_all(address: _Address):
        var bound = address.unsafe_bitcast[Self]()
        with BlockingScopedLock(bound[].gate):
            for index in range(len(bound[].records)):
                var record = (
                    bound[].records._unsafe_at(index)._unsafe_mut_pointer()
                )
                if record[].kind != 0 and record[].kind != 3:
                    record[].interruption.store(1)

    @staticmethod
    def _lose(
        address: _Address, identity: Int
    ) -> Optional[FailureReason[Self.E]]:
        Self._interrupt(address, identity)
        return None

    @staticmethod
    def _now(address: _Address) -> Duration:
        return address.unsafe_bitcast[Self]()[].launcher.now()

    @staticmethod
    def _finish(
        address: _Address, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.E]]:
        var bound = address.unsafe_bitcast[Self]()
        if bound[].finished:
            return Exit[NoneType, Self.E].success(None)
        if not bound[].report:
            bound[].report = ScopeFinalization[Self.E](
                PrimaryOutcome[Self.E].succeeded()
            )
        if not bound[].launcher.poll_shutdown(bound[].report.value(), context):
            return None
        var report = bound[].report.take()
        var primary, cleanup = report^._take_parts()
        cleanup.append_custody(bound[].take_cleanups())
        bound[].finished = True
        if cleanup.count() == 0:
            return Exit[NoneType, Self.E].success(None)
        return Exit[NoneType, Self.E].failure(
            FailureReason[Self.E].finalization_failed(
                Finalization(primary=primary^, transferred_cleanups=cleanup^)
            )
        )


def _prepare_native_lifecycle[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    Validate: def(T) -> Effect[Bool, E, R],
    Dispose: def(var T) -> Effect[NoneType, E, R],
    make: def(S) thin raises MemoryError -> R,
    on_memory: def(MemoryError) thin -> E,
](
    controls: PreparedMemory,
    var launcher: NativePoolTasks[S, E],
    var create: SharedSlot[Effect[T, E, R]],
    var validate: Validate,
    var dispose: Dispose,
    resources: Int,
    *,
    var on_error: Optional[def(SemaphoreError) thin -> E] = None,
) raises MemoryError -> _Lifecycle[T, E]:
    comptime Bound = _NativeBound[
        T, E, S, R, Validate, Dispose, make, on_memory
    ]
    Bound.audit_capture()
    if resources < -1 or resources == Int.max:
        raise MemoryError(MemoryError.InvalidRange)
    var count = 1 if resources == -1 else resources + 1
    var owner = controls.reserve[Bound]()
    var factories_slot = controls.reserve[Bound.F]()
    var selected = controls.try_clone()
    var create_recipe: Effect[T, E, R]
    if create.value()._unsafe_retained or create.value()._refusal:
        create_recipe = create.value().try_clone_shared()
        _ = create^
    else:
        # Reusable templates are already immutable. A one-shot unpromoted
        # source needs exclusive ownership, including exclusion of weak upgrade.
        var unique, refused = create^.try_into_unique()
        if not unique:
            _ = refused^
            raise MemoryError(MemoryError.Busy)
        var original = unique.take()
        create_recipe = original.value()._try_clone_preserving_refusal(selected)
        _ = original^
    var factories = (
        factories_slot
        ^.initialize(
            Bound.F(create_recipe^, validate^, dispose^, on_error^)
        ).share()
    )
    var records = PreparedValues[SharedSlot[Bound.Record]](controls, count)
    for index in range(count):
        var slot = controls.reserve[Bound.Record]()
        var cleanup = controls.reserve[CleanupRecord[E]]()
        var record = slot^.initialize(Bound.Record(index, cleanup^)).share()
        records.append(record^)
    var policy = owner^.initialize(
        Bound(
            selected^,
            launcher^,
            factories^,
            records^,
            resources == -1,
            BlockingSpinLock(),
            CleanupCustody[E](),
            None,
            False,
        )
    )
    return _Lifecycle[T, E](
        policy^._unsafe_erase(),
        Bound._create,
        Bound._validate,
        Bound._dispose,
        Bound._interrupt,
        Bound._lose,
        Bound._command,
        clock=Bound._now,
        finish=Bound._finish,
        interrupt_all=Bound._interrupt_all,
        admit_disposal=Bound._admit_disposal,
        poll_admitted_disposal=Bound._poll_admitted_disposal,
        prepare_population=Bound._prepare_population,
        commit_population=Bound._commit_population,
        poll_population=Bound._poll_population,
        abort_population=Bound._abort_population,
        reject_population=Bound._reject_population,
        admit_independent_disposal=Bound._admit_independent_disposal,
    )
