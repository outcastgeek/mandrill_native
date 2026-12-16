"""Cold compaction through the selected native JournalCompaction capability."""
from std.atomic import Atomic
from std.builtin.rebind import rebind, rebind_var
from .provider import JournalCompaction, HasEventJournal
from .journal import CompactionOutcome
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
)
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..runtime.poll import PendingOperation, RunContext


struct _Permit[J: JournalCompaction](Movable, UnsafeAuditedCapture):
    var claimed: Atomic[Int]
    var permit: Optional[Self.J.Permit]

    def __init__(out self, var permit: Self.J.Permit):
        self.claimed = Atomic(0)
        self.permit = permit^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.J.Permit]()


@fieldwise_init
struct _Call[J: JournalCompaction](PendingOperation, UnsafeAuditedCapture):
    comptime A = CompactionOutcome
    comptime E = FailureReason[Self.J.Error]
    var operation: Optional[Self.J.CompactionOperation]
    var initial: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.J.CompactionOperation.A == CompactionOutcome
        ), "compaction output must match"
        comptime assert (
            Self.J.CompactionOperation.E == FailureReason[Self.J.Error]
        ), "compaction error must match"
        require_owned_capture[Self.J.CompactionOperation]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self.initial:
            return .failure(self.initial.take())
        if self.operation:
            return rebind_var[Outcome[Self.A, Self.E]](
                self.operation.value().settle_driver_loss_outcome()
            )
        return .failure(self.driver_lost())

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.initial:
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        if self.operation:
            return rebind_var[Optional[Outcome[Self.A, Self.E]]](
                self.operation.value().poll(context)
            )
        return None


def _start[
    J: JournalCompaction, R: HasMemory & HasEventJournal
](
    capture: SharedSlot[_Permit[J]], mut env: R, context: RunContext
) raises MemoryError -> _Call[J] where (R.Journal == J):
    comptime Reason = FailureReason[J.Error]
    if context.interrupted():
        return _Call[J](None, Reason.interrupted())
    var state = capture._unsafe_mut_pointer()
    var expected = 0
    if not state[].claimed.compare_exchange(expected, 1) or not state[].permit:
        return _Call[J](
            None,
            Reason.defected(Defect.library(LibraryDefect.SyncCallbackConsumed)),
        )
    try:
        return _Call[J](
            rebind[J](env.event_journal()).start_compact(state[].permit.take()),
            None,
        )
    except error:
        return _Call[J](None, Reason.refused(Refusal.from_memory(error)))


def _map[
    J: Movable & Deinitable, E: Movable & Deinitable, map: def(var J) thin -> E
](unused: NoneType, var error: J) -> E:
    return map(error^)


def journal_compact_with_storage[
    J: JournalCompaction,
    E: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
    map: def(var J.Error) thin -> E,
](construction: EffectConstruction[E, R], var permit: J.Permit) -> Effect[
    CompactionOutcome, E, R
] where (R.Journal == J):
    try:
        var owner = (
            construction.memory()
            .reserve[_Permit[J]]()
            .initialize(_Permit[J](permit^))
            .share()
        )
        var raw = Effect[
            CompactionOutcome, J.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_Permit[J]], _Call[J], _start[J, R]
        ](
            owner^, construction.memory()
        )
        return raw^.map_error_with_storage[NoneType, E, _map[J.Error, E, map]](
            construction, None
        )
    except error:
        return .construction_refused(construction, error^)
