"""Prepared MAX callbacks with an explicitly projected, owned environment."""

from ..prepared_protocol import Description
from ..poll import RunContext
from ..max_cpu import HasMAXBlockingProvider
from ...core.capture import require_owned_capture
from ...core.computation import Exit
from ...core.outcome import Outcome, FailureReason, Refusal, CleanupRecord
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    HasMemory,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
)
from ...memory.layout import MemoryLayout
from ...concurrent.oneshot import (
    PreparedOneshotPool,
    PreparedSender,
    PreparedReceiver,
)
from .owned_operation import _OwnedCallbackJob, OwnedBlockingOperation


@fieldwise_init
struct OwnedBlocking[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    apply: def(var C, mut R) thin -> Outcome[A, E],
    retiring: Bool = False,
](Description):
    comptime Value = Self.A
    comptime Error = Self.E
    comptime Environment = Self.R
    comptime Job = _OwnedCallbackJob[Self.C, Self.A, Self.E, Self.R, Self.apply]
    comptime Base = Self.Job.Base
    comptime Channel = PreparedOneshotPool[Exit[Self.A, Self.E]]
    comptime Operation = OwnedBlockingOperation[
        Self.C,
        Self.A,
        Self.E,
        Self.R,
        Self.apply,
        Self.retiring,
    ]
    comptime Admission = Tuple[
        Self.Base.Admission,
        SharedSlot[Self.R],
        SharedSlot[Self.R],
        PreparedSender[Exit[Self.A, Self.E]],
        PreparedReceiver[Exit[Self.A, Self.E]],
        Optional[Reservation[CleanupRecord[Self.E]]],
    ]
    var capture: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Admission]()
        Self.Operation.audit_capture()

    @staticmethod
    def execution_layout() raises MemoryError -> MemoryLayout:
        var alignment = max(
            CACHE_LINE_ALIGNMENT, Self.Channel.required_alignment()
        )
        var channel_bytes = Self.Channel.storage_bytes(1, alignment)
        return (
            Self.Base.execution_layout()
            .maximum(MemoryLayout.of[Self.R]())
            .maximum(MemoryLayout.of[Self.Admission]())
            .maximum(MemoryLayout.of[Self.Operation]())
            .maximum(MemoryLayout(channel_bytes, alignment))
        )

    @staticmethod
    def admit(
        memory: PreparedMemory,
        environment: Self.R,
        context: RunContext,
    ) raises FailureReason[Self.E] -> Self.Admission:
        var base = Self.Base.admit(memory, environment, context)
        try:
            var reserved = memory.reserve[Self.R]()
            var alignment = max(
                CACHE_LINE_ALIGNMENT, Self.Channel.required_alignment()
            )
            var channel = Self.Channel.prepare(memory, 1, alignment)
            var sender, receiver = channel.try_channel()
            var retirement: Optional[Reservation[CleanupRecord[Self.E]]] = None
            comptime if Self.retiring:
                retirement = memory.reserve[CleanupRecord[Self.E]]()
            # Physical execution, channel and environment storage precede
            # projection; checked owner retention finishes before start.
            var projected = Self.project(environment)
            if not projected.memory()._shares_allocation(environment.memory()):
                raise MemoryError(MemoryError.InvalidLayout)
            var parent = reserved^.initialize(projected^).share()
            var worker = parent.try_clone()
            return base^, parent^, worker^, sender^, receiver^, retirement^
        except error:
            raise FailureReason[Self.E].refused(Refusal.from_memory(error))

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.R,
        context: RunContext,
    ) -> Self.Operation:
        var base, parent, worker, sender, receiver, retirement = admission^
        var job = Self.Job(self.capture^, worker^, sender^)
        var description = Self.Base(job^)
        var inner = description^.start(base^, environment, context)
        comptime if Self.retiring:
            return Self.Operation(inner^, receiver^, parent^, retirement.take())
        else:
            var no_retirement = None
            return Self.Operation(inner^, receiver^, parent^, no_retirement)
