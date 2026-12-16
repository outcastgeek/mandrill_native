"""Typed event execution over preadmitted payload and outcome byte owners."""
from ..encoding.bytes import PreparedBytes
from ..encoding.schema_binary import SchemaBinary, BinaryError
from ..schema.codec import PureCodec, ReusablePureCodec
from ..schema.ast import HasSchemaAst
from ..schema.context import ParseContext
from ..schema.prepared_array import PreparedJsonArrayPool
from ..core.outcome import Outcome
from ..memory.storage import MemoryError, PreparedMemory
from .event_builder import EventCodecError
from .types import EventOutcomeKind


@fieldwise_init
struct PreparedEventWriter[origin: MutOrigin](Movable):
    var _output: Pointer[PreparedBytes, Self.origin]

    def capacity(self) -> Int:
        return self._output[].capacity()

    def append(mut self, bytes: Span[mut=False, UInt8, _]) raises MemoryError:
        self._output[].extend(bytes)

    def write_binary[
        C: PureCodec & HasSchemaAst
    ](
        mut self,
        binary: SchemaBinary,
        codec: C,
        value: C.A,
        mut context: ParseContext,
        errors: PreparedJsonArrayPool[BinaryError],
        memory: PreparedMemory,
    ) raises EventCodecError:
        try:
            binary.encode_prepared_typed_into(
                codec, value, context, self._output[], errors, memory
            )
        except error:
            raise EventCodecError.binary(error^)

    def write_binary[
        C: ReusablePureCodec & HasSchemaAst
    ](
        mut self,
        binary: SchemaBinary,
        codec: C,
        value: C.A,
        mut context: Optional[ParseContext],
        errors: PreparedJsonArrayPool[BinaryError],
        memory: PreparedMemory,
    ) raises EventCodecError:
        try:
            binary.encode_prepared_typed_into(
                codec, value, context, self._output[], errors, memory
            )
        except error:
            raise EventCodecError.binary(error^)


trait PreparedEventCodec(Deinitable, Movable):
    comptime Payload: Movable & Deinitable
    comptime Success: Movable & Deinitable
    comptime DomainError: Movable & Deinitable

    def write_payload[
        origin: MutOrigin
    ](
        self, value: Self.Payload, mut output: PreparedEventWriter[origin]
    ) raises EventCodecError:
        ...

    def write_outcome[
        origin: MutOrigin
    ](
        self,
        value: Outcome[Self.Success, Self.DomainError],
        mut output: PreparedEventWriter[origin],
    ) raises EventCodecError:
        ...

    def read_outcome(
        self, kind: EventOutcomeKind, input: Span[mut=False, UInt8, _]
    ) raises EventCodecError -> Outcome[Self.Success, Self.DomainError]:
        ...


from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import FailureReason
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import SharedSlot
from .event_builder import EventShape
from .event_log import (
    EventInvocation,
    EventCommitPolicy,
    EventRunOutcome,
    EventRunError,
)
from .types import JournalCursor, JournalStream, EventId
from .memory_journal_parts.prepared import (
    PreparedMemoryEventJournal,
    PreparedEventAppend,
    PreparedEventHeader,
    PreparedJournalEntry,
    PreparedJournalError,
    PreparedAppendDecision,
    PreparedEventInspection,
)

comptime _Error[H: Movable & Deinitable] = EventRunError[
    PreparedJournalError, H
]
comptime _Result[C: PreparedEventCodec] = EventRunOutcome[
    C.Success, C.DomainError
]


def _consumed[H: Movable & Deinitable]() -> _Error[H]:
    return .input_consumed()


def _handler_error[
    H: Movable & Deinitable
](unused: NoneType, var error: H) -> _Error[H]:
    return .handler_before_append(error^)


@fieldwise_init
struct PreparedEventLog[C: PreparedEventCodec](Movable, UnsafeAuditedCapture):
    var shape: EventShape
    var commit: EventCommitPolicy
    var codec: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[EventShape]()

    @staticmethod
    def new(
        var shape: EventShape,
        commit: EventCommitPolicy,
        var codec: Self.C,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[Self.C]()
        return Self(
            shape^, commit, memory.reserve[Self.C]().initialize(codec^).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            EventShape(
                self.shape.group.try_clone(),
                self.shape.tag.try_clone(),
                self.shape.version,
            ),
            self.commit,
            self.codec.try_clone(),
        )

    def execute[
        H: Movable & Deinitable,
        R: HasMemory,
        F: def(var SharedSlot[Self.C.Payload]) -> Effect[
            Outcome[Self.C.Success, Self.C.DomainError], H, R
        ],
    ](
        self,
        construction: EffectConstruction[_Error[H], R],
        journal: PreparedMemoryEventJournal,
        var invocation: EventInvocation[Self.C.Payload],
        var handler: F,
    ) -> Effect[_Result[Self.C], _Error[H], R]:
        comptime Input = _Input[Self.C, H, R, F]
        try:
            var input = Input(
                self.try_clone(),
                journal.try_clone(),
                invocation^,
                handler^,
                construction.try_clone(),
            )
            var begin = Effect[
                _Work[Self.C, H, R, F], _Error[H], R
            ].once_reason_with_storage[
                Input, _begin[Self.C, H, R, F], _consumed[H]
            ](
                construction, input^
            )
            return begin^.flat_map_with_storage[
                NoneType, _Result[Self.C], _continue[Self.C, H, R, F]
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _Input[
    C: PreparedEventCodec,
    H: Movable & Deinitable,
    R: HasMemory,
    F: def(var SharedSlot[C.Payload]) -> Effect[
        Outcome[C.Success, C.DomainError], H, R
    ],
](Movable):
    var log: PreparedEventLog[Self.C]
    var journal: PreparedMemoryEventJournal
    var invocation: EventInvocation[Self.C.Payload]
    var handler: Self.F
    var construction: EffectConstruction[_Error[Self.H], Self.R]

    def into_parts(
        deinit self,
    ) -> Tuple[
        PreparedEventLog[Self.C],
        PreparedMemoryEventJournal,
        EventInvocation[Self.C.Payload],
        Self.F,
        EffectConstruction[_Error[Self.H], Self.R],
    ]:
        return (
            self.log^,
            self.journal^,
            self.invocation^,
            self.handler^,
            self.construction^,
        )


@fieldwise_init
struct _Record[C: PreparedEventCodec](Movable):
    var log: PreparedEventLog[Self.C]
    var journal: PreparedMemoryEventJournal
    var header: PreparedEventHeader
    var expected: JournalCursor
    var bytes: PreparedEventAppend
    var event: EventId

    def into_parts(
        deinit self,
    ) -> Tuple[
        PreparedEventLog[Self.C],
        PreparedMemoryEventJournal,
        PreparedEventHeader,
        JournalCursor,
        PreparedEventAppend,
        EventId,
    ]:
        return (
            self.log^,
            self.journal^,
            self.header^,
            self.expected,
            self.bytes^,
            self.event^,
        )


@fieldwise_init
struct _Ready[C: PreparedEventCodec, F: Movable & Deinitable](Movable):
    var record: _Record[Self.C]
    var handler: Self.F
    var payload: SharedSlot[Self.C.Payload]

    def into_parts(
        deinit self,
    ) -> Tuple[_Record[Self.C], Self.F, SharedSlot[Self.C.Payload]]:
        return self.record^, self.handler^, self.payload^


@fieldwise_init
struct _Work[
    C: PreparedEventCodec,
    H: Movable & Deinitable,
    R: HasMemory,
    F: Movable & Deinitable,
](Movable):
    var construction: EffectConstruction[_Error[Self.H], Self.R]
    var early: Optional[_Result[Self.C]]
    var ready: Optional[_Ready[Self.C, Self.F]]

    def into_parts(
        deinit self,
    ) -> Tuple[
        EffectConstruction[_Error[Self.H], Self.R],
        Optional[_Result[Self.C]],
        Optional[_Ready[Self.C, Self.F]],
    ]:
        return self.construction^, self.early^, self.ready^


def _duplicate[
    C: PreparedEventCodec, H: Movable & Deinitable
](codec: C, entry: PreparedJournalEntry) raises _Error[H] -> _Result[C]:
    if not entry.outcome:
        raise _Error[H].recorded_without_outcome()
    var result: Outcome[C.Success, C.DomainError]
    try:
        result = codec.read_outcome(
            entry.outcome.value().kind, entry.outcome.value().payload.as_span()
        )
    except error:
        if error.is_missing_outcome():
            raise _Error[H].recorded_without_outcome()
        raise _Error[H].codec(error^)
    return _Result[C].duplicate(result^, JournalCursor(entry.sequence))


def _prepare[
    C: PreparedEventCodec,
    H: Movable & Deinitable,
    R: HasMemory,
    F: def(var SharedSlot[C.Payload]) -> Effect[
        Outcome[C.Success, C.DomainError], H, R
    ],
](var input: _Input[C, H, R, F]) raises _Error[H] -> _Work[C, H, R, F]:
    var log, journal, invocation, handler, construction = input^.into_parts()
    var journal_id, aggregate, event, expected, occurred, payload = (
        invocation^.into_parts()
    )
    var header: PreparedEventHeader
    var stream: JournalStream
    var retained: EventId
    try:
        header = PreparedEventHeader(
            journal_id^,
            aggregate^,
            event^,
            log.shape.group.try_clone(),
            log.shape.tag.try_clone(),
            log.shape.version,
            occurred,
        )
        stream = JournalStream(
            header.journal.try_clone(), header.aggregate.try_clone()
        )
        retained = header.id.try_clone()
    except error:
        raise construction._on_memory(error)
    var inspection: PreparedEventInspection
    try:
        inspection = journal.inspect_prepared(stream, header.id)
    except error:
        raise _Error[H].journal(error^)
    if inspection.is_compacted():
        return _Work[C, H, R, F](
            construction^,
            Optional[_Result[C]](value=.compacted_event_id()),
            None,
        )
    var bytes: PreparedEventAppend
    try:
        bytes = journal.reserve_append(not inspection.is_present())
    except error:
        raise _Error[H].journal(error^)
    var writer = PreparedEventWriter(Pointer(to=bytes.payload_mut()))
    try:
        log.codec.value().write_payload(payload.value(), writer)
    except error:
        raise _Error[H].codec(error^)
    if inspection.is_present():
        ref entry = inspection.entry()
        var result: _Result[C]
        if not entry.header.equals(header) or not _equal_bytes(
            entry.payload.as_span(), bytes.payload_mut().as_span()
        ):
            result = .conflicting_event_id()
        else:
            result = _duplicate[C, H](log.codec.value(), entry)
        return _Work[C, H, R, F](
            construction^, Optional[_Result[C]](value=result^), None
        )
    if not bytes.has_outcome():
        raise _Error[H].recorded_without_outcome()
    var ready = _Ready[C, F](
        _Record[C](log^, journal^, header^, expected, bytes^, retained^),
        handler^,
        payload^,
    )
    return _Work[C, H, R, F](
        construction^, None, Optional[_Ready[C, F]](value=ready^)
    )


def _equal_bytes(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    if len(left) != len(right):
        return False
    for index in range(len(left)):
        if left[index] != right[index]:
            return False
    return True


def _begin[
    C: PreparedEventCodec,
    H: Movable & Deinitable,
    R: HasMemory,
    F: def(var SharedSlot[C.Payload]) -> Effect[
        Outcome[C.Success, C.DomainError], H, R
    ],
](var input: _Input[C, H, R, F], mut env: R) -> Exit[
    _Work[C, H, R, F], _Error[H]
]:
    try:
        return .success(_prepare[C, H, R, F](input^))
    except error:
        return .failure(.expected(error^))


struct _Held[C: PreparedEventCodec](Movable):
    var gate: BlockingSpinLock
    var record: Optional[_Record[Self.C]]

    def __init__(out self, var record: _Record[Self.C]):
        self.gate = BlockingSpinLock()
        self.record = record^


@fieldwise_init
struct _FinishInput[C: PreparedEventCodec](Movable):
    var record: SharedSlot[_Held[Self.C]]
    var result: Outcome[Self.C.Success, Self.C.DomainError]

    def into_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_Held[Self.C]], Outcome[Self.C.Success, Self.C.DomainError]
    ]:
        return self.record^, self.result^


def _finish[
    C: PreparedEventCodec, H: Movable & Deinitable, R: HasMemory
](var input: _FinishInput[C], mut env: R) -> Exit[_Result[C], _Error[H]]:
    var held, result = input^.into_parts()
    var record: Optional[_Record[C]] = None
    with BlockingScopedLock(Pointer(to=held._unsafe_mut_pointer()[].gate)):
        if held._unsafe_mut_pointer()[].record:
            record = held._unsafe_mut_pointer()[].record.take()
    if not record:
        return .failure(.expected(_Error[H].input_consumed()))
    var log, journal, header, expected, bytes, event = (
        record.take().into_parts()
    )
    if not log.commit.commits_domain_failure() and not result.is_success():
        var success: C.Success
        try:
            success = result^.take()
        except error:
            return .success(_Result[C].rejected(error^))
        result = Outcome[C.Success, C.DomainError].success(success^)
    var writer = PreparedEventWriter(Pointer(to=bytes.outcome_mut()))
    try:
        log.codec.value().write_outcome(result, writer)
    except error:
        return .failure(.expected(_Error[H].codec(error^)))
    var kind = (
        EventOutcomeKind.Succeeded if result.is_success() else EventOutcomeKind.Failed
    )
    var decision: PreparedAppendDecision
    try:
        decision = journal.append_prepared(header^, expected, bytes^, kind)
    except error:
        return .failure(.expected(_Error[H].uncertain_append(event^, error^)))
    if decision.is_committed():
        return .success(
            _Result[C].committed(
                result^, JournalCursor(decision.entry().sequence)
            )
        )
    if decision.is_duplicate():
        try:
            return .success(
                _duplicate[C, H](log.codec.value(), decision.entry())
            )
        except error:
            return .failure(.expected(error^))
    if decision.is_conflicting():
        return .success(_Result[C].conflicting_event_id())
    if decision.is_compacted():
        return .success(_Result[C].compacted_event_id())
    return .success(_Result[C].stale_cursor(decision.actual().value()))


@fieldwise_init
struct _After[C: PreparedEventCodec, H: Movable & Deinitable, R: HasMemory](
    Movable
):
    var held: SharedSlot[_Held[Self.C]]
    var construction: EffectConstruction[_Error[Self.H], Self.R]


def _after[
    C: PreparedEventCodec, H: Movable & Deinitable, R: HasMemory
](
    capture: _After[C, H, R],
    var result: Outcome[C.Success, C.DomainError],
    mut env: R,
) -> Effect[_Result[C], _Error[H], R]:
    try:
        return Effect[_Result[C], _Error[H], R].once_reason_with_storage[
            _FinishInput[C], _finish[C, H, R], _consumed[H]
        ](
            capture.construction,
            _FinishInput[C](capture.held.try_clone(), result^),
        )
    except error:
        return .construction_refused(capture.construction, error^)


def _continue[
    C: PreparedEventCodec,
    H: Movable & Deinitable,
    R: HasMemory,
    F: def(var SharedSlot[C.Payload]) -> Effect[
        Outcome[C.Success, C.DomainError], H, R
    ],
](unused: NoneType, var work: _Work[C, H, R, F], mut env: R) -> Effect[
    _Result[C], _Error[H], R
]:
    var construction, early, ready = work^.into_parts()
    if early:
        return Effect[_Result[C], _Error[H], R].from_result_once_with_storage(
            construction, Outcome[_Result[C], _Error[H]].success(early.take())
        )
    var record, handler, payload = ready.take().into_parts()
    try:
        var held = (
            construction.memory()
            .reserve[_Held[C]]()
            .initialize(_Held[C](record^))
            .share()
        )
        var after = _After[C, H, R](held^, construction.try_clone())
        var body = handler(payload^)
        var mapped = body^.map_error_with_storage[
            NoneType, _Error[H], _handler_error[H]
        ](construction, None)
        return mapped^.flat_map_with_storage[
            _After[C, H, R], _Result[C], _after[C, H, R]
        ](construction, after^)
    except error:
        return .construction_refused(construction, error^)
