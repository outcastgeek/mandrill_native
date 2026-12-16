"""Cold R-selected asynchronous journal operations with owning encoded inputs."""
from .types import (
    EventEnvelope,
    JournalStream,
    EventId,
    JournalCursor,
    AppendDecision,
    EventInspection,
)
from .journal import JournalReadOutcome
from ..memory.storage import PreparedMemory, MemoryError
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.defect import LibraryDefect
from ..memory.storage import SharedSlot
from std.atomic import Atomic
from ..core.outcome import Outcome, FailureReason, Refusal, Defect
from ..runtime.poll import PendingOperation, RunContext
from std.builtin.rebind import rebind_var
from std.utils import Variant


@fieldwise_init
struct _AcceptedReceipt(Movable):
    var value: EventId

    def take(deinit self) -> EventId:
        return self.value^


@fieldwise_init
struct _DecidedReceipt(Movable):
    var value: AppendDecision

    def take(deinit self) -> AppendDecision:
        return self.value^


struct AppendReceipt(Movable, UnsafeAuditedCapture):
    comptime Accepted = 1
    comptime Decided = 2
    var kind: Int
    var event: Optional[EventId]
    var decision: Optional[AppendDecision]
    comptime Case = Variant[_AcceptedReceipt, _DecidedReceipt]

    def __init__(out self, var value: Self.Case):
        self.event = None
        self.decision = None
        if value.isa[_AcceptedReceipt]():
            self.kind = Self.Accepted
            self.event = value^.unwrap[_AcceptedReceipt]().take()
        else:
            self.kind = Self.Decided
            self.decision = value^.unwrap[_DecidedReceipt]().take()

    @staticmethod
    def accepted(var event: EventId) -> Self:
        return Self(_AcceptedReceipt(event^))

    @staticmethod
    def decided(var decision: AppendDecision) -> Self:
        return Self(_DecidedReceipt(decision^))

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EventId]()
        require_owned_capture[AppendDecision]()


struct JournalRequest(Movable, UnsafeAuditedCapture):
    comptime Append = 1
    comptime Inspect = 2
    comptime Read = 3
    comptime Cursor = 4
    var kind: Int
    var event: Optional[EventEnvelope]
    var stream: Optional[JournalStream]
    var id: Optional[EventId]
    var expected: JournalCursor
    var after: JournalCursor
    var limit: Int
    var output: Optional[PreparedMemory]

    def __init__(out self, kind: Int):
        self.kind = kind
        self.event = None
        self.stream = None
        self.id = None
        self.expected = JournalCursor(0)
        self.after = JournalCursor(0)
        self.limit = 0
        self.output = None

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EventEnvelope]()
        require_owned_capture[JournalStream]()
        require_owned_capture[EventId]()
        require_owned_capture[PreparedMemory]()

    @staticmethod
    def append(var event: EventEnvelope, expected: JournalCursor) -> Self:
        var result = Self(Self.Append)
        result.event = event^
        result.expected = expected
        return result^

    @staticmethod
    def inspect(var stream: JournalStream, var id: EventId) -> Self:
        var result = Self(Self.Inspect)
        result.stream = stream^
        result.id = id^
        return result^

    @staticmethod
    def read(
        var stream: JournalStream,
        after: JournalCursor,
        limit: Int,
        var output: PreparedMemory,
    ) -> Self:
        var result = Self(Self.Read)
        result.stream = stream^
        result.after = after
        result.limit = limit
        result.output = output^
        return result^

    @staticmethod
    def cursor(var stream: JournalStream) -> Self:
        var result = Self(Self.Cursor)
        result.stream = stream^
        return result^


struct JournalResponse(Movable, UnsafeAuditedCapture):
    var kind: Int
    var receipt: Optional[AppendReceipt]
    var inspection: Optional[EventInspection]
    var page: Optional[JournalReadOutcome]
    var cursor_value: Optional[JournalCursor]

    def __init__(out self, kind: Int):
        self.kind = kind
        self.receipt = None
        self.inspection = None
        self.page = None
        self.cursor_value = None

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[AppendReceipt]()
        require_owned_capture[EventInspection]()
        require_owned_capture[JournalReadOutcome]()


trait EventJournal(Movable):
    comptime Error: Movable & Deinitable
    comptime Operation: PendingOperation

    def start(
        self, var request: JournalRequest
    ) raises MemoryError -> Self.Operation:
        ...


trait JournalCompaction(EventJournal):
    comptime Permit: Movable & Deinitable
    comptime CompactionOperation: PendingOperation

    def start_compact(
        self, var permit: Self.Permit
    ) raises MemoryError -> Self.CompactionOperation:
        ...


trait HasEventJournal(Movable):
    comptime Journal: EventJournal

    def event_journal(ref self) -> ref[self] Self.Journal:
        ...


@fieldwise_init
struct _JournalCall[J: EventJournal](PendingOperation, UnsafeAuditedCapture):
    comptime A = JournalResponse
    comptime E = FailureReason[Self.J.Error]
    var operation: Optional[Self.J.Operation]
    var initial: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.J.Operation.A == JournalResponse
        ), "journal response must match"
        comptime assert (
            Self.J.Operation.E == FailureReason[Self.J.Error]
        ), "journal error must match"
        require_owned_capture[Self.J.Operation]()
        require_owned_capture[Self.J.Error]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if case .some(ref operation) = self.operation:
            operation.request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        comptime assert (
            Self.J.Operation.E == FailureReason[Self.J.Error]
        ), "journal error must match"
        if case .some(ref operation) = self.operation:
            return rebind_var[Self.E](operation.settle_driver_loss())
        return self.driver_lost()

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self.initial:
            return .failure(self.initial.take())
        if case .some(ref operation) = self.operation:
            return rebind_var[Outcome[Self.A, Self.E]](
                operation.settle_driver_loss_outcome()
            )
        return .failure(self.driver_lost())

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[JournalResponse, Self.E]]:
        comptime assert (
            Self.J.Operation.A == JournalResponse
        ), "journal response must match"
        comptime assert (
            Self.J.Operation.E == FailureReason[Self.J.Error]
        ), "journal error must match"
        if self.initial:
            return Outcome[JournalResponse, Self.E].failure(self.initial.take())
        if case .some(ref operation) = self.operation:
            return rebind_var[Optional[Outcome[JournalResponse, Self.E]]](
                operation.poll(context)
            )
        return None


def _start_journal[
    C: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
    request: def(C, mut R) thin -> Outcome[JournalRequest, R.Journal.Error],
](capture: C, mut env: R) -> _JournalCall[R.Journal]:
    var made = request(capture, env)
    var input: JournalRequest
    try:
        input = made^.take()
    except error:
        return _JournalCall[R.Journal](
            None, FailureReason[R.Journal.Error].expected(error^)
        )
    try:
        return _JournalCall[R.Journal](env.event_journal().start(input^), None)
    except error:
        return _JournalCall[R.Journal](
            None,
            FailureReason[R.Journal.Error].refused(
                Refusal(error.requested, error.available, 0, error.code)
            ),
        )


def journal_call[
    C: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
    request: def(C, mut R) thin -> Outcome[JournalRequest, R.Journal.Error],
    on_memory: def(MemoryError) thin -> R.Journal.Error,
](var capture: C, mut construction: PreparedMemory) -> Effect[
    JournalResponse, R.Journal.Error, R
]:
    comptime assert (
        R.Journal.Operation.A == JournalResponse
    ), "journal response must match"
    comptime assert (
        R.Journal.Operation.E == FailureReason[R.Journal.Error]
    ), "journal error must match"
    require_owned_capture[R.Journal.Operation]()
    return Effect[JournalResponse, R.Journal.Error, R].pending_reason[
        C, _JournalCall[R.Journal], _start_journal[C, R, request], on_memory
    ](capture^, construction)


struct _OwnedJournalRequest(Movable, UnsafeAuditedCapture):
    var claimed: Atomic[Int]
    var request: Optional[JournalRequest]

    def __init__(out self, var request: JournalRequest):
        self.claimed = Atomic(0)
        self.request = request^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalRequest]()


def _start_owned_journal[
    R: HasMemory & HasEventJournal
](
    capture: SharedSlot[_OwnedJournalRequest],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _JournalCall[R.Journal]:
    comptime Reason = FailureReason[R.Journal.Error]
    if context.interrupted():
        return _JournalCall[R.Journal](None, Reason.interrupted())
    var state = capture._unsafe_mut_pointer()
    var expected = 0
    if not state[].claimed.compare_exchange(expected, 1) or not state[].request:
        return _JournalCall[R.Journal](
            None,
            Reason.defected(Defect.library(LibraryDefect.SyncCallbackConsumed)),
        )
    var request = state[].request.take()
    try:
        return _JournalCall[R.Journal](
            env.event_journal().start(request^), None
        )
    except error:
        return _JournalCall[R.Journal](
            None, Reason.refused(Refusal.from_memory(error))
        )


def _map_journal_error[
    J: Movable & Deinitable, E: Movable & Deinitable, map: def(var J) thin -> E
](unused: NoneType, var error: J) -> E:
    return map(error^)


def journal_request_with_storage[
    E: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
    map: def(var R.Journal.Error) thin -> E,
](
    construction: EffectConstruction[E, R],
    var request: JournalRequest,
) -> Effect[JournalResponse, E, R]:
    """Own a cold request without inventing a journal allocation-error value.

    The existing graph admits the native operation before provider entry.
    Its error mapper retains original causes and physical refusals separately.
    """
    return journal_request_with_capture[
        NoneType, E, R, _map_journal_error[R.Journal.Error, E, map]
    ](construction, request^, None)


def journal_request_with_capture[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
    map: def(C, var R.Journal.Error) thin -> E,
](
    construction: EffectConstruction[E, R],
    var request: JournalRequest,
    var capture: C,
) -> Effect[JournalResponse, E, R]:
    """Retain diagnostic identity alongside the original provider error."""
    require_owned_capture[C]()
    try:
        var owner = (
            construction.memory()
            .reserve[_OwnedJournalRequest]()
            .initialize(_OwnedJournalRequest(request^))
            .share()
        )
        var raw = Effect[
            JournalResponse, R.Journal.Error, R
        ].pending_reason_unclassified[
            SharedSlot[_OwnedJournalRequest],
            _JournalCall[R.Journal],
            _start_owned_journal[R],
        ](
            owner^, construction.memory()
        )
        return raw^.map_error_with_storage[C, E, map](construction, capture^)
    except error:
        return .construction_refused(construction, error^)
