"""One authoritative event definition, aggregate selector and contextual handler."""
from .event_builder import EventDefinition
from .event_log import (
    EventLog,
    EventInvocation,
    EventRunOutcome,
    EventRunError,
    EventCommitPolicy,
)
from .types import (
    EventJournalId,
    AggregateId,
    EventId,
    JournalCursor,
    EventGroupId,
    EventTag,
    EventVersion,
)
from .definition_view import EventDefinitionView
from .provider import HasEventJournal
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import Outcome, FailureReason, Refusal
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    SharedSlot,
    SharedErasedLease,
    PreparedMemory,
    MemoryError,
)
from ..time.duration import UtcMillis


@fieldwise_init
struct EventHandlerContext(Movable, UnsafeAuditedCapture):
    var journal: EventJournalId
    var aggregate: AggregateId
    var event: EventId
    var expected: JournalCursor
    var occurred_at: UtcMillis

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EventJournalId]()
        require_owned_capture[AggregateId]()
        require_owned_capture[EventId]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.journal.try_clone(),
            self.aggregate.try_clone(),
            self.event.try_clone(),
            self.expected,
            self.occurred_at,
        )


@fieldwise_init
struct _Aggregate[
    P: Movable & Deinitable, A: Movable & Deinitable, D: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var definition: EventDefinition[Self.P, Self.A, Self.D]
    var selector: SharedErasedLease
    var select: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.P
    ) thin raises MemoryError -> AggregateId

    @staticmethod
    @inline(.always)
    def audit_capture():
        # new audits the exact selector before pairing its owning lease and thunk.
        require_owned_capture[EventDefinition[Self.P, Self.A, Self.D]]()
        require_owned_capture[SharedErasedLease]()


@fieldwise_init
struct AggregateEvent[
    P: Movable & Deinitable, A: Movable & Deinitable, D: Movable & Deinitable
](EventDefinitionView, UnsafeAuditedCapture):
    comptime Payload = Self.P
    comptime Success = Self.A
    comptime Error = Self.D
    var _data: SharedSlot[_Aggregate[Self.P, Self.A, Self.D]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.D]()

    @staticmethod
    def new[
        F: def(Self.P) raises MemoryError -> AggregateId
    ](
        var definition: EventDefinition[Self.P, Self.A, Self.D],
        var selector: F,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        var function = memory.reserve[F]().initialize(selector^).erase().share()
        return Self(
            memory.reserve[_Aggregate[Self.P, Self.A, Self.D]]()
            .initialize(
                _Aggregate[Self.P, Self.A, Self.D](
                    definition^, function^, Self._select[F]
                )
            )
            .share()
        )

    @staticmethod
    def _select[
        F: def(Self.P) raises MemoryError -> AggregateId
    ](
        function: Pointer[UInt8, MutUnsafeUntrackedOrigin], payload: Self.P
    ) raises MemoryError -> AggregateId:
        return function.unsafe_bitcast[F]()[](payload)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._data.try_clone())

    def definition(
        ref self,
    ) -> ref[self] EventDefinition[Self.P, Self.A, Self.D]:
        # The immutable descriptor lives in the exact shared cell retained by
        # self; this projection cannot outlive its counted owner.
        ref value = self._data.value().definition
        return Pointer[
            EventDefinition[Self.P, Self.A, Self.D], origin_of(self)
        ](unsafe_from_address=Int(Pointer(to=value)))[]

    def group(ref self) -> ref[self] EventGroupId:
        return self.definition().group()

    def tag(ref self) -> ref[self] EventTag:
        return self.definition().tag()

    def version(self) -> EventVersion:
        return self._data.value().definition.version()

    def aggregate(self, payload: Self.P) raises MemoryError -> AggregateId:
        return self._data.value().select(
            self._data.value().selector._unsafe_data(), payload
        )


@fieldwise_init
struct _Handler[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var event: AggregateEvent[Self.P, Self.A, Self.D]
    var commit: EventCommitPolicy
    var handler: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var EventHandlerContext,
        var SharedSlot[Self.P],
    ) thin -> Effect[Outcome[Self.A, Self.D], Self.H, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # with_context audits F, then retains that same initialized F generation.
        require_owned_capture[AggregateEvent[Self.P, Self.A, Self.D]]()
        require_owned_capture[SharedErasedLease]()
        require_owned_capture[Self.H]()


@fieldwise_init
struct _Contextual[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory,
](
    Movable,
    def(var SharedSlot[P]) raises MemoryError -> Effect[Outcome[A, D], H, R],
):
    var data: SharedSlot[_Handler[Self.P, Self.A, Self.D, Self.H, Self.R]]
    var context: EventHandlerContext

    def __call__(
        self, var payload: SharedSlot[Self.P]
    ) raises MemoryError -> Effect[Outcome[Self.A, Self.D], Self.H, Self.R]:
        # All checked aliases are prepared before entering the user handler.
        # The context is immutable; the EventLog invokes this application once.
        return self.data.value().invoke(
            self.data.value().handler._unsafe_data(),
            self.context.try_clone(),
            payload^,
        )


@fieldwise_init
struct _Call[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
](Movable):
    var data: SharedSlot[_Handler[Self.P, Self.A, Self.D, Self.H, Self.R]]
    var construction: EffectConstruction[
        EventRunError[Self.R.Journal.Error, Self.H], Self.R
    ]
    var journal: EventJournalId
    var event: EventId
    var expected: JournalCursor
    var occurred_at: UtcMillis
    var payload: SharedSlot[Self.P]

    def into_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_Handler[Self.P, Self.A, Self.D, Self.H, Self.R]],
        EffectConstruction[EventRunError[Self.R.Journal.Error, Self.H], Self.R],
        EventJournalId,
        EventId,
        JournalCursor,
        UtcMillis,
        SharedSlot[Self.P],
    ]:
        return (
            self.data^,
            self.construction^,
            self.journal^,
            self.event^,
            self.expected,
            self.occurred_at,
            self.payload^,
        )


@fieldwise_init
struct HandledEvent[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
](EventDefinitionView, UnsafeAuditedCapture):
    comptime Payload = Self.P
    comptime Success = Self.A
    comptime Error = Self.D
    var _data: SharedSlot[_Handler[Self.P, Self.A, Self.D, Self.H, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.H]()

    @staticmethod
    def with_context[
        F: def(var EventHandlerContext, var SharedSlot[Self.P]) -> Effect[
            Outcome[Self.A, Self.D], Self.H, Self.R
        ]
    ](
        var event: AggregateEvent[Self.P, Self.A, Self.D],
        commit: EventCommitPolicy,
        var handler: F,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        var function = memory.reserve[F]().initialize(handler^).erase().share()
        return Self(
            memory.reserve[_Handler[Self.P, Self.A, Self.D, Self.H, Self.R]]()
            .initialize(
                _Handler[Self.P, Self.A, Self.D, Self.H, Self.R](
                    event^, commit, function^, Self._invoke[F]
                )
            )
            .share()
        )

    @staticmethod
    def _invoke[
        F: def(var EventHandlerContext, var SharedSlot[Self.P]) -> Effect[
            Outcome[Self.A, Self.D], Self.H, Self.R
        ]
    ](
        function: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var context: EventHandlerContext,
        var payload: SharedSlot[Self.P],
    ) -> Effect[Outcome[Self.A, Self.D], Self.H, Self.R]:
        return function.unsafe_bitcast[F]()[](context^, payload^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._data.try_clone())

    def definition(
        ref self,
    ) -> ref[self] EventDefinition[Self.P, Self.A, Self.D]:
        # Both immutable owner links remain retained for self's lifetime.
        ref value = self._data.value().event.definition()
        return Pointer[
            EventDefinition[Self.P, Self.A, Self.D], origin_of(self)
        ](unsafe_from_address=Int(Pointer(to=value)))[]

    def group(ref self) -> ref[self] EventGroupId:
        return self.definition().group()

    def tag(ref self) -> ref[self] EventTag:
        return self.definition().tag()

    def version(self) -> EventVersion:
        return self._data.value().event.version()

    def execute(
        self,
        construction: EffectConstruction[
            EventRunError[Self.R.Journal.Error, Self.H], Self.R
        ],
        var journal: EventJournalId,
        var event: EventId,
        expected: JournalCursor,
        occurred_at: UtcMillis,
        var payload: SharedSlot[Self.P],
    ) -> Effect[
        EventRunOutcome[Self.A, Self.D],
        EventRunError[Self.R.Journal.Error, Self.H],
        Self.R,
    ]:
        comptime Call = _Call[Self.P, Self.A, Self.D, Self.H, Self.R]
        try:
            var call = Call(
                self._data.try_clone(),
                construction.try_clone(),
                journal^,
                event^,
                expected,
                occurred_at,
                payload^,
            )
            var held = (
                construction.memory().reserve[Call]().initialize(call^).share()
            )
            var deferred = Effect[
                Call, EventRunError[Self.R.Journal.Error, Self.H], Self.R
            ].leaf_reason_with_storage[SharedSlot[Call], Self._copy_call](
                construction, held^
            )
            return deferred^.flat_map_with_storage[
                NoneType, EventRunOutcome[Self.A, Self.D], Self._begin
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def _copy_call(
        held: SharedSlot[_Call[Self.P, Self.A, Self.D, Self.H, Self.R]],
        mut env: Self.R,
    ) -> Exit[
        _Call[Self.P, Self.A, Self.D, Self.H, Self.R],
        EventRunError[Self.R.Journal.Error, Self.H],
    ]:
        ref call = held.value()
        try:
            return .success(
                _Call[Self.P, Self.A, Self.D, Self.H, Self.R](
                    call.data.try_clone(),
                    call.construction.try_clone(),
                    call.journal.try_clone(),
                    call.event.try_clone(),
                    call.expected,
                    call.occurred_at,
                    call.payload.try_clone(),
                )
            )
        except error:
            return .failure(
                FailureReason[
                    EventRunError[Self.R.Journal.Error, Self.H]
                ].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )

    @staticmethod
    def _begin(
        unit: NoneType,
        var call: _Call[Self.P, Self.A, Self.D, Self.H, Self.R],
        mut env: Self.R,
    ) -> Effect[
        EventRunOutcome[Self.A, Self.D],
        EventRunError[Self.R.Journal.Error, Self.H],
        Self.R,
    ]:
        var aggregate: AggregateId
        var context: EventHandlerContext
        try:
            aggregate = call.data.value().event.aggregate(call.payload.value())
            context = EventHandlerContext(
                call.journal.try_clone(),
                aggregate.try_clone(),
                call.event.try_clone(),
                call.expected,
                call.occurred_at,
            )
        except error:
            return .construction_refused(call.construction, error^)
        var definition: EventDefinition[Self.P, Self.A, Self.D]
        try:
            definition = call.data.value().event.definition().try_clone()
        except error:
            return .from_result_once_with_storage(
                call.construction,
                .failure(
                    EventRunError[Self.R.Journal.Error, Self.H].codec(error^)
                ),
            )
        var commit = call.data.value().commit
        var data, construction, journal, event, expected, occurred_at, payload = (
            call^.into_parts()
        )
        var invocation = EventInvocation[Self.P](
            journal^, aggregate^, event^, expected, occurred_at, payload^
        )
        var handler = _Contextual[Self.P, Self.A, Self.D, Self.H, Self.R](
            data^, context^
        )
        return (
            EventLog[Self.P, Self.A, Self.D]
            .new(definition^, commit)
            .execute[Self.H, Self.R, type_of(handler)](
                construction, invocation^, handler^
            )
        )


@fieldwise_init
struct _IgnoreContext[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory,
    F: def(var SharedSlot[P]) -> Effect[Outcome[A, D], H, R],
](
    Movable,
    def(
        var EventHandlerContext, var SharedSlot[P]
    ) -> Effect[Outcome[A, D], H, R],
):
    var function: Self.F

    def __call__(
        self, var context: EventHandlerContext, var payload: SharedSlot[Self.P]
    ) -> Effect[Outcome[Self.A, Self.D], Self.H, Self.R]:
        return self.function(payload^)


__extension HandledEvent:
    @staticmethod
    def from_bound[
        F: def(var SharedSlot[Self.P]) -> Effect[
            Outcome[Self.A, Self.D], Self.H, Self.R
        ]
    ](
        var event: AggregateEvent[Self.P, Self.A, Self.D],
        commit: EventCommitPolicy,
        var handler: F,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self.with_context(
            event^,
            commit,
            _IgnoreContext[Self.P, Self.A, Self.D, Self.H, Self.R, F](handler^),
            memory,
        )

    @staticmethod
    def new[
        Select: def(Self.P) raises MemoryError -> AggregateId,
        F: def(var SharedSlot[Self.P]) -> Effect[
            Outcome[Self.A, Self.D], Self.H, Self.R
        ],
    ](
        var definition: EventDefinition[Self.P, Self.A, Self.D],
        var aggregate: Select,
        commit: EventCommitPolicy,
        var handler: F,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self.from_bound(
            AggregateEvent[Self.P, Self.A, Self.D].new(
                definition^, aggregate^, memory
            ),
            commit,
            handler^,
            memory,
        )
