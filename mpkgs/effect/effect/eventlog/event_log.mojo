"""Typed event invocation, commit decisions and ordinary journal execution."""
from std.utils import Variant
from .types import (
    EventJournalId,
    AggregateId,
    EventId,
    JournalCursor,
    JournalStream,
    EventEnvelope,
    EventInspection,
    AppendDecision,
)
from .event_builder import EventCodecError
from ..time.duration import UtcMillis
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import SharedSlot, MemoryError


@fieldwise_init
struct EventInvocation[P: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var journal: EventJournalId
    var aggregate: AggregateId
    var event: EventId
    var expected: JournalCursor
    var occurred_at: UtcMillis
    var payload: SharedSlot[Self.P]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()

    def into_parts(
        deinit self,
    ) -> Tuple[
        EventJournalId,
        AggregateId,
        EventId,
        JournalCursor,
        UtcMillis,
        SharedSlot[Self.P],
    ]:
        return (
            self.journal^,
            self.aggregate^,
            self.event^,
            self.expected,
            self.occurred_at,
            self.payload^,
        )


@fieldwise_init
struct _Tag[tag: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Value[T: Movable & Deinitable, tag: Int](Movable):
    var value: Self.T

    def take(deinit self) -> Self.T:
        return self.value^


struct EventCommitPolicy(ImplicitlyCopyable):
    var _all: Bool

    def __init__(out self, commit_domain_failure: Bool = False):
        self._all = commit_domain_failure

    @staticmethod
    def success_only() -> Self:
        return Self(False)

    @staticmethod
    def success_and_domain_failure() -> Self:
        return Self(True)

    def commits_domain_failure(self) -> Bool:
        return self._all


@fieldwise_init
struct _Recorded[A: Movable & Deinitable, D: Movable & Deinitable, tag: Int](
    Movable
):
    var outcome: Outcome[Self.A, Self.D]
    var cursor: JournalCursor

    def into_parts(
        deinit self,
    ) -> Tuple[Outcome[Self.A, Self.D], JournalCursor]:
        return self.outcome^, self.cursor


struct EventRunOutcome[A: Movable & Deinitable, D: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        _Recorded[Self.A, Self.D, 0],
        _Recorded[Self.A, Self.D, 1],
        _Tag[2],
        _Value[Self.D, 3],
        _Tag[4],
        _Tag[5],
        _Value[JournalCursor, 6],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.D]()

    @staticmethod
    def committed(
        var value: Outcome[Self.A, Self.D], cursor: JournalCursor
    ) -> Self:
        return Self(_Recorded[Self.A, Self.D, 0](value^, cursor))

    @staticmethod
    def duplicate(
        var value: Outcome[Self.A, Self.D], cursor: JournalCursor
    ) -> Self:
        return Self(_Recorded[Self.A, Self.D, 1](value^, cursor))

    @staticmethod
    def accepted() -> Self:
        return Self(_Tag[2]())

    @staticmethod
    def rejected(var error: Self.D) -> Self:
        return Self(_Value[Self.D, 3](error^))

    @staticmethod
    def conflicting_event_id() -> Self:
        return Self(_Tag[4]())

    @staticmethod
    def compacted_event_id() -> Self:
        return Self(_Tag[5]())

    @staticmethod
    def stale_cursor(actual: JournalCursor) -> Self:
        return Self(_Value[JournalCursor, 6](actual))

    def is_committed(self) -> Bool:
        return self._arm.isa[_Recorded[Self.A, Self.D, 0]]()

    def is_duplicate(self) -> Bool:
        return self._arm.isa[_Recorded[Self.A, Self.D, 1]]()

    def is_accepted(self) -> Bool:
        return self._arm.isa[_Tag[2]]()

    def is_rejected(self) -> Bool:
        return self._arm.isa[_Value[Self.D, 3]]()

    def is_conflicting_event_id(self) -> Bool:
        return self._arm.isa[_Tag[4]]()

    def is_compacted_event_id(self) -> Bool:
        return self._arm.isa[_Tag[5]]()

    def is_stale_cursor(self) -> Bool:
        return self._arm.isa[_Value[JournalCursor, 6]]()

    def take_committed(
        deinit self,
    ) raises Self -> Tuple[Outcome[Self.A, Self.D], JournalCursor]:
        if not self.is_committed():
            raise self^
        return self._arm^.unwrap[_Recorded[Self.A, Self.D, 0]]().into_parts()

    def take_duplicate(
        deinit self,
    ) raises Self -> Tuple[Outcome[Self.A, Self.D], JournalCursor]:
        if not self.is_duplicate():
            raise self^
        return self._arm^.unwrap[_Recorded[Self.A, Self.D, 1]]().into_parts()

    def take_rejected(deinit self) raises Self -> Self.D:
        if not self.is_rejected():
            raise self^
        return self._arm^.unwrap[_Value[Self.D, 3]]().take()


@fieldwise_init
struct _ReceiptMismatch(Movable):
    var requested: EventId
    var recorded: EventId


@fieldwise_init
struct _Uncertain[J: Movable & Deinitable](Movable):
    # Rust's Arc identity clone is infallible. Here a checked retain failure is
    # diagnostic data alongside the original journal cause, never its replacement.
    var event: Outcome[EventId, MemoryError]
    var source: Self.J

    def into_parts(deinit self) -> Tuple[Outcome[EventId, MemoryError], Self.J]:
        return self.event^, self.source^


struct EventRunError[J: Movable & Deinitable, H: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        _Value[Self.J, 0],
        _Value[Self.H, 1],
        _Value[EventCodecError, 2],
        _Tag[3],
        _ReceiptMismatch,
        _Uncertain[Self.J],
        _Tag[6],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.J]()
        require_owned_capture[Self.H]()
        require_owned_capture[EventCodecError]()

    @staticmethod
    def journal(var error: Self.J) -> Self:
        return Self(_Value[Self.J, 0](error^))

    @staticmethod
    def handler_before_append(var error: Self.H) -> Self:
        return Self(_Value[Self.H, 1](error^))

    @staticmethod
    def codec(var error: EventCodecError) -> Self:
        return Self(_Value[EventCodecError, 2](error^))

    @staticmethod
    def recorded_without_outcome() -> Self:
        return Self(_Tag[3]())

    @staticmethod
    def invalid_commit_receipt(
        var requested: EventId, var recorded: EventId
    ) -> Self:
        return Self(_ReceiptMismatch(requested^, recorded^))

    @staticmethod
    def uncertain_append(var event: EventId, var source: Self.J) -> Self:
        return Self(
            _Uncertain[Self.J](
                Outcome[EventId, MemoryError].success(event^), source^
            )
        )

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Tag[6]())

    def is_journal(self) -> Bool:
        return self._arm.isa[_Value[Self.J, 0]]()

    def is_handler_before_append(self) -> Bool:
        return self._arm.isa[_Value[Self.H, 1]]()

    def is_codec(self) -> Bool:
        return self._arm.isa[_Value[EventCodecError, 2]]()

    def is_recorded_without_outcome(self) -> Bool:
        return self._arm.isa[_Tag[3]]()

    def is_invalid_commit_receipt(self) -> Bool:
        return self._arm.isa[_ReceiptMismatch]()

    def is_uncertain_append(self) -> Bool:
        return self._arm.isa[_Uncertain[Self.J]]()

    def is_input_consumed(self) -> Bool:
        return self._arm.isa[_Tag[6]]()

    def take_uncertain_append(
        deinit self,
    ) raises Self -> Tuple[Outcome[EventId, MemoryError], Self.J]:
        if not self.is_uncertain_append():
            raise self^
        return self._arm^.unwrap[_Uncertain[Self.J]]().into_parts()


from .event_builder import EventDefinition
from .provider import (
    HasEventJournal,
    JournalRequest,
    JournalResponse,
    AppendReceipt,
    journal_request_with_storage,
)
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import FailureReason
from std.builtin.rebind import rebind_var


@fieldwise_init
struct _Run[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
    F: def(var SharedSlot[P]) raises MemoryError -> Effect[Outcome[A, D], H, R],
](Movable):
    comptime Error = EventRunError[Self.R.Journal.Error, Self.H]
    comptime Output = EventRunOutcome[Self.A, Self.D]
    var definition: EventDefinition[Self.P, Self.A, Self.D]
    var policy: EventCommitPolicy
    var construction: EffectConstruction[Self.Error, Self.R]
    var invocation: EventInvocation[Self.P]
    var handler: Self.F


@fieldwise_init
struct _Append[A: Movable & Deinitable, D: Movable & Deinitable](Movable):
    var envelope: EventEnvelope
    var expected: JournalCursor
    var outcome: Optional[Outcome[Self.A, Self.D]]


def _same_intent(left: EventEnvelope, right: EventEnvelope) -> Bool:
    return (
        left.journal == right.journal
        and left.aggregate == right.aggregate
        and left.id == right.id
        and left.group == right.group
        and left.tag == right.tag
        and left.version == right.version
        and left.payload.equals(right.payload)
        and left.occurred_at == right.occurred_at
    )


@fieldwise_init
struct EventLog[
    P: Movable & Deinitable, A: Movable & Deinitable, D: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _definition: EventDefinition[Self.P, Self.A, Self.D]
    var _commit: EventCommitPolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EventDefinition[Self.P, Self.A, Self.D]]()

    @staticmethod
    def new(
        var definition: EventDefinition[Self.P, Self.A, Self.D],
        commit: EventCommitPolicy,
    ) -> Self:
        return Self(definition^, commit)

    def definition(
        ref self,
    ) -> ref[self] EventDefinition[Self.P, Self.A, Self.D]:
        return self._definition

    def try_clone(self) raises EventCodecError -> Self:
        return Self(self._definition.try_clone(), self._commit)

    def execute[
        H: Movable & Deinitable,
        R: HasMemory & HasEventJournal,
        F: def(var SharedSlot[Self.P]) raises MemoryError -> Effect[
            Outcome[Self.A, Self.D], H, R
        ],
    ](
        self,
        construction: EffectConstruction[EventRunError[R.Journal.Error, H], R],
        var invocation: EventInvocation[Self.P],
        var handler: F,
    ) -> Effect[
        EventRunOutcome[Self.A, Self.D], EventRunError[R.Journal.Error, H], R
    ]:
        comptime Run = _Run[Self.P, Self.A, Self.D, H, R, F]
        comptime Error = Run.Error
        require_owned_capture[F]()
        var definition: EventDefinition[Self.P, Self.A, Self.D]
        try:
            definition = self._definition.try_clone()
        except error:
            return .from_result_once_with_storage(
                construction, .failure(Error.codec(error^))
            )
        try:
            var run = Run(
                definition^,
                self._commit,
                construction.try_clone(),
                invocation^,
                handler^,
            )
            var state = (
                construction.memory().reserve[Run]().initialize(run^).share()
            )
            var start = Effect[NoneType, Error, R].leaf_reason_with_storage[
                NoneType, Self._unit[H, R]
            ](construction, None)
            return start^.flat_map_with_storage[
                SharedSlot[Run], Run.Output, Self._start[H, R, F]
            ](construction, state^)
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def _journal[
        H: Movable & Deinitable, R: HasMemory & HasEventJournal
    ](var error: R.Journal.Error) -> EventRunError[R.Journal.Error, H]:
        return .journal(error^)

    @staticmethod
    def _handler[
        H: Movable & Deinitable, R: HasMemory & HasEventJournal
    ](unit: NoneType, var error: H) -> EventRunError[R.Journal.Error, H]:
        return .handler_before_append(error^)

    @staticmethod
    def _start[
        H: Movable & Deinitable,
        R: HasMemory & HasEventJournal,
        F: def(var SharedSlot[Self.P]) raises MemoryError -> Effect[
            Outcome[Self.A, Self.D], H, R
        ],
    ](
        state: SharedSlot[_Run[Self.P, Self.A, Self.D, H, R, F]],
        var unit: NoneType,
        mut env: R,
    ) -> Effect[
        EventRunOutcome[Self.A, Self.D], EventRunError[R.Journal.Error, H], R
    ]:
        comptime Run = _Run[Self.P, Self.A, Self.D, H, R, F]
        ref run = state.value()
        try:
            var request = JournalRequest.inspect(
                JournalStream(
                    run.invocation.journal.try_clone(),
                    run.invocation.aggregate.try_clone(),
                ),
                run.invocation.event.try_clone(),
            )
            var response = journal_request_with_storage[
                Run.Error, R, Self._journal[H, R]
            ](state.value().construction, request^)
            return response^.flat_map_with_storage[
                SharedSlot[Run], Run.Output, Self._inspected[H, R, F]
            ](state.value().construction, state.try_clone())
        except error:
            return .construction_refused(run.construction, error^)

    @staticmethod
    def _decode[
        H: Movable & Deinitable, R: HasMemory & HasEventJournal
    ](
        definition: EventDefinition[Self.P, Self.A, Self.D],
        event: EventEnvelope,
    ) raises EventRunError[R.Journal.Error, H] -> Outcome[Self.A, Self.D]:
        try:
            return definition.decode_outcome(event)
        except error:
            if error.is_missing_outcome():
                raise EventRunError[
                    R.Journal.Error, H
                ].recorded_without_outcome()
            raise EventRunError[R.Journal.Error, H].codec(error^)

    @staticmethod
    def _inspected[
        H: Movable & Deinitable,
        R: HasMemory & HasEventJournal,
        F: def(var SharedSlot[Self.P]) raises MemoryError -> Effect[
            Outcome[Self.A, Self.D], H, R
        ],
    ](
        state: SharedSlot[_Run[Self.P, Self.A, Self.D, H, R, F]],
        var response: JournalResponse,
        mut env: R,
    ) -> Effect[
        EventRunOutcome[Self.A, Self.D], EventRunError[R.Journal.Error, H], R
    ]:
        comptime Run = _Run[Self.P, Self.A, Self.D, H, R, F]
        ref run = state.value()
        var inspection = response.inspection.take()
        if inspection.kind == EventInspection.Compacted:
            return .from_result_once_with_storage(
                run.construction, .success(Run.Output.compacted_event_id())
            )
        if inspection.kind == EventInspection.Present:
            var journal: EventJournalId
            var aggregate: AggregateId
            var event: EventId
            try:
                journal = run.invocation.journal.try_clone()
                aggregate = run.invocation.aggregate.try_clone()
                event = run.invocation.event.try_clone()
            except error:
                return .construction_refused(run.construction, error^)
            var intent: EventEnvelope
            try:
                intent = run.definition.envelope(
                    journal^,
                    aggregate^,
                    event^,
                    run.invocation.payload.value(),
                    None,
                    run.invocation.occurred_at,
                )
            except error:
                return .from_result_once_with_storage(
                    run.construction, .failure(Run.Error.codec(error^))
                )
            if not _same_intent(intent, inspection.entry.value().event):
                return .from_result_once_with_storage(
                    run.construction,
                    .success(Run.Output.conflicting_event_id()),
                )
            try:
                var outcome = Self._decode[H, R](
                    run.definition, inspection.entry.value().event
                )
                return .from_result_once_with_storage(
                    run.construction,
                    .success(
                        Run.Output.duplicate(
                            outcome^,
                            JournalCursor(inspection.entry.value().sequence),
                        )
                    ),
                )
            except error:
                return .from_result_once_with_storage(
                    run.construction, .failure(error^)
                )
        try:
            var program = run.handler(run.invocation.payload.try_clone())
            var mapped = program^.map_error_with_storage[
                NoneType, Run.Error, Self._handler[H, R]
            ](run.construction, None)
            return mapped^.flat_map_with_storage[
                SharedSlot[Run], Run.Output, Self._handled[H, R, F]
            ](run.construction, state.try_clone())
        except error:
            return .construction_refused(run.construction, error^)

    @staticmethod
    def _handled[
        H: Movable & Deinitable,
        R: HasMemory & HasEventJournal,
        F: def(var SharedSlot[Self.P]) raises MemoryError -> Effect[
            Outcome[Self.A, Self.D], H, R
        ],
    ](
        state: SharedSlot[_Run[Self.P, Self.A, Self.D, H, R, F]],
        var outcome: Outcome[Self.A, Self.D],
        mut env: R,
    ) -> Effect[
        EventRunOutcome[Self.A, Self.D], EventRunError[R.Journal.Error, H], R
    ]:
        comptime Run = _Run[Self.P, Self.A, Self.D, H, R, F]
        ref run = state.value()
        if outcome.is_failure() and not run.policy.commits_domain_failure():
            try:
                _ = outcome^.take()
                return .from_result_once_with_storage(
                    run.construction, .failure(Run.Error.input_consumed())
                )
            except error:
                return .from_result_once_with_storage(
                    run.construction, .success(Run.Output.rejected(error^))
                )
        var envelope: EventEnvelope
        var journal: EventJournalId
        var aggregate: AggregateId
        var event: EventId
        try:
            journal = run.invocation.journal.try_clone()
            aggregate = run.invocation.aggregate.try_clone()
            event = run.invocation.event.try_clone()
        except error:
            return .construction_refused(run.construction, error^)
        try:
            envelope = run.definition.envelope(
                journal^,
                aggregate^,
                event^,
                run.invocation.payload.value(),
                outcome,
                run.invocation.occurred_at,
            )
        except error:
            return .from_result_once_with_storage(
                run.construction, .failure(Run.Error.codec(error^))
            )
        try:
            var append = (
                run.construction.memory()
                .reserve[_Append[Self.A, Self.D]]()
                .initialize(
                    _Append[Self.A, Self.D](
                        envelope.try_clone(),
                        run.invocation.expected,
                        Optional(outcome^),
                    )
                )
                .share()
            )
            var request = JournalRequest.append(
                envelope^, run.invocation.expected
            )
            var response = journal_request_with_capture[
                SharedSlot[Run], Run.Error, R, Self._uncertain[H, R, F]
            ](run.construction, request^, state.try_clone())
            var continuation = Tuple[
                SharedSlot[Run], SharedSlot[_Append[Self.A, Self.D]]
            ](state.try_clone(), append^)
            return response^.flat_map_with_storage[
                Tuple[SharedSlot[Run], SharedSlot[_Append[Self.A, Self.D]]],
                Run.Output,
                Self._appended[H, R, F],
            ](run.construction, continuation^)
        except error:
            return .construction_refused(run.construction, error^)

    @staticmethod
    def _appended[
        H: Movable & Deinitable,
        R: HasMemory & HasEventJournal,
        F: def(var SharedSlot[Self.P]) raises MemoryError -> Effect[
            Outcome[Self.A, Self.D], H, R
        ],
    ](
        capture: Tuple[
            SharedSlot[_Run[Self.P, Self.A, Self.D, H, R, F]],
            SharedSlot[_Append[Self.A, Self.D]],
        ],
        var response: JournalResponse,
        mut env: R,
    ) -> Effect[
        EventRunOutcome[Self.A, Self.D], EventRunError[R.Journal.Error, H], R
    ]:
        comptime Run = _Run[Self.P, Self.A, Self.D, H, R, F]
        ref run = capture[0].value()
        ref append = capture[1].value()
        var receipt = response.receipt.take()
        if receipt.kind == AppendReceipt.Accepted:
            if receipt.event.value() == append.envelope.id:
                return .from_result_once_with_storage(
                    run.construction, .success(Run.Output.accepted())
                )
            try:
                return .from_result_once_with_storage(
                    run.construction,
                    .failure(
                        Run.Error.invalid_commit_receipt(
                            append.envelope.id.try_clone(), receipt.event.take()
                        )
                    ),
                )
            except error:
                return .construction_refused(run.construction, error^)
        var decision = receipt.decision.take()
        if decision.kind == AppendDecision.ConflictingEventId:
            return .from_result_once_with_storage(
                run.construction, .success(Run.Output.conflicting_event_id())
            )
        if decision.kind == AppendDecision.CompactedEventId:
            return .from_result_once_with_storage(
                run.construction, .success(Run.Output.compacted_event_id())
            )
        if decision.kind == AppendDecision.StaleCursor:
            return .from_result_once_with_storage(
                run.construction,
                .success(Run.Output.stale_cursor(decision.actual)),
            )
        ref entry = decision.entry.value()
        if decision.kind == AppendDecision.Duplicate:
            if not append.envelope.equals(entry.event):
                return .from_result_once_with_storage(
                    run.construction,
                    .success(Run.Output.conflicting_event_id()),
                )
            try:
                var decoded = Self._decode[H, R](run.definition, entry.event)
                return .from_result_once_with_storage(
                    run.construction,
                    .success(
                        Run.Output.duplicate(
                            decoded^, JournalCursor(entry.sequence)
                        )
                    ),
                )
            except error:
                return .from_result_once_with_storage(
                    run.construction, .failure(error^)
                )
        if (
            not append.envelope.equals(entry.event)
            or append.expected.value() == UInt64.max
            or entry.sequence != append.expected.value() + 1
        ):
            try:
                return .from_result_once_with_storage(
                    run.construction,
                    .failure(
                        Run.Error.invalid_commit_receipt(
                            append.envelope.id.try_clone(),
                            entry.event.id.try_clone(),
                        )
                    ),
                )
            except error:
                return .construction_refused(run.construction, error^)
        var pointer = capture[1]._unsafe_mut_pointer()
        if not pointer[].outcome:
            return .from_result_once_with_storage(
                run.construction, .failure(Run.Error.input_consumed())
            )
        var outcome = pointer[].outcome.take()
        return .from_result_once_with_storage(
            run.construction,
            .success(
                Run.Output.committed(outcome^, JournalCursor(entry.sequence))
            ),
        )


from .provider import journal_request_with_capture


__extension EventLog:
    @staticmethod
    def _uncertain[
        H: Movable & Deinitable,
        R: HasMemory & HasEventJournal,
        F: def(var SharedSlot[Self.P]) raises MemoryError -> Effect[
            Outcome[Self.A, Self.D], H, R
        ],
    ](
        state: SharedSlot[_Run[Self.P, Self.A, Self.D, H, R, F]],
        var error: R.Journal.Error,
    ) -> EventRunError[R.Journal.Error, H]:
        var event: Outcome[EventId, MemoryError]
        try:
            event = .success(state.value().invocation.event.try_clone())
        except refused:
            event = .failure(refused^)
        return EventRunError[R.Journal.Error, H](
            _Uncertain[R.Journal.Error](event^, error^)
        )


__extension EventLog:
    @staticmethod
    def _unit[
        H: Movable & Deinitable, R: HasMemory & HasEventJournal
    ](unit: NoneType, mut env: R) -> Exit[
        NoneType, EventRunError[R.Journal.Error, H]
    ]:
        return .success(None)
