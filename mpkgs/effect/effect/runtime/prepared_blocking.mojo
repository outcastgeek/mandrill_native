"""A prepared blocking description admitted by the existing MAX worker engine."""
from std.collections import Array
from .prepared_protocol import Description
from .prepared_blocking_operation import PreparedBlockingOperation
from .max_cpu import HasMAXBlockingProvider, _MAXStartStorage
from .parallel import ParallelJob, ParallelReport, _Batch
from .poll import RunContext, _InheritedCancellation
from ..memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    Reservation,
    SlotLease,
)
from ..memory.layout import MemoryLayout
from ..core.capture import require_owned_capture
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    CleanupCustody,
    CleanupRecord,
    Defect,
    LibraryDefect,
)


@fieldwise_init
struct PreparedBlocking[
    C: Movable & Deinitable,
    J: ParallelJob,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider,
    prepare: def(var C, R) thin -> J,
    finish: def(var SlotLease[Array[J, 1]], ParallelReport) thin -> Outcome[
        B, E
    ],
    cleanup: def(
        mut SlotLease[Array[J, 1]], ParallelReport
    ) thin -> CleanupCustody[E],
](Description):
    comptime Value = Self.B
    comptime Error = Self.E
    comptime Environment = Self.R
    comptime Operation = PreparedBlockingOperation[
        Self.J,
        Self.B,
        Self.E,
        Self.R.blocking_width,
        Self.finish,
        Self.cleanup,
    ]
    comptime Worker = Self.Operation.Worker
    comptime Batch = _Batch[Self.J]
    comptime Cleanup = CleanupRecord[Self.E]
    comptime Jobs = Array[Self.J, 1]
    comptime StartStorage = _MAXStartStorage[
        Self.J, Self.E, Self.R.blocking_width
    ]
    comptime Admission = Tuple[
        Self.Worker,
        Optional[_MAXStartStorage[Self.J, Self.E, Self.R.blocking_width]],
        Reservation[Array[Self.J, 1]],
        _InheritedCancellation,
    ]
    var capture: Self.C

    @staticmethod
    def execution_layout() -> MemoryLayout:
        """Maximum actual typed cell geometry; provider callback backing is separate.
        """
        return (
            MemoryLayout.of[Self.Admission]()
            .maximum(MemoryLayout.of[Self.Operation]())
            .maximum(MemoryLayout.of[Self.Batch]())
            .maximum(MemoryLayout.of[Self.Cleanup]())
            .maximum(MemoryLayout.of[Self.Jobs]())
            .maximum(MemoryLayout.of[Self.StartStorage]())
        )

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.J]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        Self.Operation.audit_capture()

    @staticmethod
    def admit(
        memory: PreparedMemory,
        environment: Self.R,
        context: RunContext,
    ) raises FailureReason[Self.E] -> Self.Admission:
        var worker = Self.Worker(
            policy_storage=None, race=False, selected_width=None
        )
        var storage: Optional[
            _MAXStartStorage[Self.J, Self.E, Self.R.blocking_width]
        ]
        try:
            if not memory._shares_allocation(environment.memory()):
                raise MemoryError(MemoryError.InvalidLayout)
            # Queued preparation admits callback/batch/cleanup storage without
            # claiming any lane or constructing the application job.
            storage = worker._prepare_queued_start(
                environment.blocking_provider(), memory
            )
        except error:
            raise FailureReason[Self.E].refused(Refusal.from_memory(error))
        if worker._initial:
            var initial = worker._initial.take()
            try:
                _ = initial^.take()
            except reason:
                raise reason^
            raise FailureReason[Self.E].defected(
                Defect.library(LibraryDefect.MissingInterpreterOutcome)
            )
        try:
            var jobs = memory.reserve[Array[Self.J, 1]]()
            var inherited = _InheritedCancellation(None, None)
            if context.mask_depth == 0:
                inherited = context._retain_inherited_cancellation()
            return worker^, storage^, jobs^, inherited^
        except error:
            raise FailureReason[Self.E].refused(Refusal.from_memory(error))

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.R,
        context: RunContext,
    ) -> Self.Operation:
        var worker, storage, reserved, inherited = admission^
        if context.interrupted():
            var cancelled = Self.Operation(worker^, storage^, None, inherited^)
            cancelled.request_interrupt()
            return cancelled^
        # prepare only assembles an owned job from selected services. MAX alone
        # enters ParallelJob.execute; no callback or worker borrows this R.
        var job = Self.prepare(self.capture^, environment)
        var jobs: Array[Self.J, 1] = [job^]
        return Self.Operation(
            worker^, storage^, reserved^.initialize(jobs^), inherited^
        )
