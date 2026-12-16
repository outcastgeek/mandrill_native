"""An admitted task launches a native future without occupying its lane to wait."""
from std.collections import Array
from std.builtin.rebind import rebind
from ..prepared_protocol import Description
from ..prepared_task import PreparedTask
from ..max_cpu import HasMAXTaskProvider
from ..native_context import FutureFactory
from ..parallel import ParallelJob, ParallelReport, CancellationView, TaskStatus
from ..poll import PendingOperation, RunContext
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Exit
from ...core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    CleanupCustody,
    CleanupRecord,
    ReadyCleanup,
    PrimaryOutcome,
    Finalization,
    Defect,
    LibraryDefect,
)
from ...memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
    Reservation,
)
from ...memory.layout import MemoryLayout
from .scheduled_native import AdmittedScheduledNative


@fieldwise_init
struct _ScheduledInput[F: Movable & Deinitable, V: Movable & Deinitable](
    Movable
):
    var capture: Optional[Self.F]
    var value: Optional[Self.V]

    def take_parts(mut self) -> Tuple[Self.F, Self.V]:
        return self.capture.take(), self.value.take()


struct _ScheduledState[
    G: FutureFactory & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime Native = AdmittedScheduledNative[Self.G, Self.B, Self.E]
    var environment: Self.R
    var native: Optional[Self.Native]
    var launch_error: Optional[MemoryError]
    var launched: Bool
    var interrupted: Bool

    def __init__(out self, var environment: Self.R):
        self.environment = environment^
        self.native = None
        self.launch_error = None
        self.launched = False
        self.interrupted = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.G]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        # The containing SharedSlot pins R throughout native preparation,
        # launch and join. Its two aliases are used serially across task join.

    def __deinit__(deinit self):
        _ = self.native^
        _ = self.environment^


@fieldwise_init
struct _ScheduledLaunch[
    V: Movable & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    factory: def(var F, var V) thin -> G,
](ParallelJob, UnsafeAuditedCapture):
    comptime Pair = _ScheduledInput[Self.F, Self.V]
    comptime State = _ScheduledState[Self.G, Self.B, Self.E, Self.R]
    comptime Base = PreparedTask[
        Self,
        Self,
        NoneType,
        Self.E,
        Self.R,
        Self._prepare,
        Self._finish,
        Self._cleanup,
    ]
    var input: Optional[SlotLease[Self.Pair]]
    var state: SharedSlot[Self.State]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[Self.V]()
        Self.State.audit_capture()

    @staticmethod
    def _prepare(var job: Self, environment: Self.R) -> Self:
        return job^

    @staticmethod
    def _finish(
        var jobs: SlotLease[Array[Self, 1]], report: ParallelReport
    ) -> Outcome[NoneType, Self.E]:
        _ = jobs^
        return .success(None)

    @staticmethod
    def _cleanup(
        mut jobs: SlotLease[Array[Self, 1]], report: ParallelReport
    ) -> CleanupCustody[Self.E]:
        return CleanupCustody[Self.E]()

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        comptime assert (
            Self.G.Environment == Self.R
        ), "scheduled future environment must match"
        ref state = self.state._unsafe_mut_pointer()[]
        if cancellation.is_requested():
            self.input = None
            state.interrupted = True
            return .success
        if not self.input:
            state.interrupted = True
            return .success
        var pair = self.input.take()
        var capture, value = pair.value().take_parts()
        var recipe = Self.factory(capture^, value^)
        try:
            state.native.value().launch(
                recipe^, rebind[Self.G.Environment](state.environment)
            )
            state.launched = True
        except error:
            state.launch_error = error^
        # Native progress is polled by the parent only after this task joins.
        return .success


struct _ScheduledOperation[
    V: Movable & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    B: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    factory: def(var F, var V) thin -> G,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.B
    comptime E = FailureReason[Self.ErrorType]
    comptime Job = _ScheduledLaunch[
        Self.V, Self.F, Self.G, Self.B, Self.ErrorType, Self.R, Self.factory
    ]
    comptime State = Self.Job.State
    var launch: Optional[Self.Job.Base.Operation]
    var state: SharedSlot[Self.State]
    var cleanup: Optional[Reservation[CleanupRecord[Self.ErrorType]]]
    var interrupted: Bool
    var done: Bool

    def __init__(
        out self,
        var launch: Self.Job.Base.Operation,
        var state: SharedSlot[Self.State],
        var cleanup: Reservation[CleanupRecord[Self.ErrorType]],
    ):
        self.launch = launch^
        self.state = state^
        self.cleanup = cleanup^
        self.interrupted = False
        self.done = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Job.audit_capture()
        Self.Job.Base.Operation.audit_capture()

    def __deinit__(deinit self):
        if not self.done:
            _ = self.settle_driver_loss_outcome()
        _ = self.launch^
        _ = self.state^
        _ = self.cleanup^

    def _launch_failed(
        mut self, var reason: Self.E
    ) -> Exit[Self.A, Self.ErrorType]:
        # Launch has joined. If it entered native work before a task failure,
        # join that work before publishing the failure or releasing its R.
        ref state = self.state._unsafe_mut_pointer()[]
        if not state.launched:
            self.done = True
            self.cleanup = None
            return .failure(reason^)
        state.native.value().request_interrupt()
        var settled = state.native.value().settle_driver_loss_outcome()
        self.done = True
        var native_failure: Optional[Self.E] = None
        try:
            _ = settled^.take()
        except failure:
            native_failure = failure^
        if not native_failure:
            self.cleanup = None
            return .failure(reason^)
        var native_primary: PrimaryOutcome[Self.ErrorType]
        var native_cleanups = CleanupCustody[Self.ErrorType]()
        try:
            native_primary = native_failure.take().into_primary()
        except compound:
            var original, earlier = compound^._take_parts()
            native_primary = original^
            native_cleanups = earlier^
        var additional = native_primary^.into_cleanup()
        if not additional and native_cleanups.count() == 0:
            self.cleanup = None
            return .failure(reason^)
        var primary: PrimaryOutcome[Self.ErrorType]
        var custody = CleanupCustody[Self.ErrorType]()
        try:
            primary = reason^.into_primary()
        except compound:
            var original, earlier = compound^._take_parts()
            primary = original^
            custody = earlier^
        if additional:
            custody.append(ReadyCleanup(self.cleanup.take(), additional.take()))
        custody.append_custody(native_cleanups^)
        self.cleanup = None
        return .failure(
            Self.E.finalization_failed(
                Finalization(primary=primary^, transferred_cleanups=custody^)
            )
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self.done:
            return None
        if self.launch:
            var joined = self.launch.value().poll(context)
            if not joined:
                return None
            self.launch = None
            try:
                _ = joined.take().take()
            except reason:
                return self._launch_failed(reason^)
        ref state = self.state._unsafe_mut_pointer()[]
        if state.launch_error:
            self.done = True
            self.cleanup = None
            return Exit[Self.A, Self.ErrorType].failure(
                Self.E.refused(Refusal.from_memory(state.launch_error.take()))
            )
        if state.interrupted:
            self.done = True
            self.cleanup = None
            return Exit[Self.A, Self.ErrorType].failure(Self.E.interrupted())
        if self.interrupted:
            state.native.value().request_interrupt()
        var result = state.native.value().poll(context)
        if result:
            self.done = True
            self.cleanup = None
        return result^

    def request_interrupt(mut self):
        self.interrupted = True
        if self.launch:
            self.launch.value().request_interrupt()
        else:
            self.state._unsafe_mut_pointer()[].native.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.ErrorType]:
        if self.done:
            return .failure(self.driver_lost())
        if self.launch:
            var settled = self.launch.value().settle_driver_loss_outcome()
            self.launch = None
            try:
                _ = settled^.take()
            except reason:
                return self._launch_failed(reason^)
        ref state = self.state._unsafe_mut_pointer()[]
        self.done = True
        self.cleanup = None
        if state.launch_error:
            return .failure(
                Self.E.refused(Refusal.from_memory(state.launch_error.take()))
            )
        if not state.launched:
            return .failure(self.driver_lost())
        return state.native.value().settle_driver_loss_outcome()

    def settle_driver_loss(mut self) -> Self.E:
        var settled = self.settle_driver_loss_outcome()
        try:
            _ = settled^.take()
        except reason:
            return reason^
        return self.driver_lost()


@fieldwise_init
struct ScheduledSuccessor[
    V: Movable & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var V) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
](Description):
    comptime Value = Self.B
    comptime Error = Self.E
    comptime Environment = Self.R
    comptime Pair = _ScheduledInput[Self.F, Self.V]
    comptime Job = _ScheduledLaunch[
        Self.V, Self.F, Self.G, Self.B, Self.E, Self.R, Self.factory
    ]
    comptime State = Self.Job.State
    comptime Native = Self.State.Native
    comptime Base = Self.Job.Base
    comptime Operation = _ScheduledOperation[
        Self.V, Self.F, Self.G, Self.B, Self.E, Self.R, Self.factory
    ]
    comptime Admission = Tuple[
        Self.Base.Admission,
        Reservation[Self.Pair],
        SharedSlot[Self.State],
        SharedSlot[Self.State],
        Reservation[CleanupRecord[Self.E]],
    ]
    var factory_capture: Self.F
    var value: Self.V

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.G.Value == Outcome[Self.B, Self.E]
        ), "scheduled future value must match callback outcome"
        comptime assert (
            Self.G.Environment == Self.R
        ), "scheduled future environment must match"
        require_owned_capture[Self.F]()
        require_owned_capture[Self.V]()
        require_owned_capture[Self.G]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Admission]()
        Self.Operation.audit_capture()

    @staticmethod
    def execution_layout() raises MemoryError -> MemoryLayout:
        return (
            Self.Base.execution_layout()
            .maximum(Self.Native.execution_layout())
            .maximum(MemoryLayout.of[Self.State]())
            .maximum(MemoryLayout.of[Self.Pair]())
            .maximum(MemoryLayout.of[Self.Admission]())
            .maximum(MemoryLayout.of[Self.Operation]())
            .maximum(MemoryLayout.of[CleanupRecord[Self.E]]())
        )

    @staticmethod
    def admit(
        memory: PreparedMemory, environment: Self.R, context: RunContext
    ) raises FailureReason[Self.E] -> Self.Admission:
        comptime assert (
            Self.G.Environment == Self.R
        ), "scheduled future environment must match"
        var base = Self.Base.admit(memory, environment, context)
        var pair: Reservation[Self.Pair]
        try:
            var selected = Self.pool(environment)
            pair = selected.reserve[Self.Pair]()
        except error:
            raise FailureReason[Self.E].expected(Self.on_capacity(error))
        try:
            var state_cell = memory.reserve[Self.State]()
            var cleanup = memory.reserve[CleanupRecord[Self.E]]()
            var projected = Self.project(environment)
            if not projected.memory()._shares_allocation(environment.memory()):
                raise MemoryError(MemoryError.InvalidLayout)
            var state = state_cell^.initialize(Self.State(projected^)).share()
            var worker = state.try_clone()
            ref pinned = state._unsafe_mut_pointer()[]
            pinned.native = Self.Native.prepare(
                memory,
                rebind[Self.G.Environment](pinned.environment),
                context,
                Self.on_capacity,
            )
            return base^, pair^, state^, worker^, cleanup^
        except error:
            raise FailureReason[Self.E].refused(Refusal.from_memory(error))

    def take_parts(deinit self) -> Tuple[Self.F, Self.V]:
        return self.factory_capture^, self.value^

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.R,
        context: RunContext,
    ) -> Self.Operation:
        var base, reserved, parent, worker, cleanup = admission^
        var capture, value = self^.take_parts()
        var pair = reserved^.initialize(Self.Pair(capture^, value^))
        var job = Self.Job(pair^, worker^)
        var description = Self.Base(job^)
        var launch = description^.start(base^, environment, context)
        return Self.Operation(launch^, parent^, cleanup^)
