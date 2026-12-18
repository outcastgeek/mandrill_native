"""Typed event-definition decoding and pure fold cases share one authority."""
from std.utils import Variant
from .types import EventGroupId, EventTag, JournalEntry
from .event_builder import EventDefinition, EventCodecError
from .definition_view import EventDefinitionView
from .projection import Projection, ProjectionAccepted
from .projection_store import ProjectionKey, ProjectionVersion
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, SharedErasedLease
from ..memory.buffer import PreparedValues
from ..cache.index import CacheList


@fieldwise_init
struct _Duplicate(Movable):
    var group: EventGroupId
    var tag: EventTag


@fieldwise_init
struct _Empty(ImplicitlyCopyable):
    pass


struct ProjectionCasesError(Movable):
    var _arm: Variant[_Duplicate, _Empty, MemoryError]

    def __init__(out self, var arm: Variant[_Duplicate, _Empty, MemoryError]):
        self._arm = arm^

    @staticmethod
    def duplicate(var group: EventGroupId, var tag: EventTag) -> Self:
        return Self(_Duplicate(group^, tag^))

    @staticmethod
    def empty() -> Self:
        return Self(_Empty())

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    def is_duplicate(self) -> Bool:
        return self._arm.isa[_Duplicate]()

    def is_empty(self) -> Bool:
        return self._arm.isa[_Empty]()

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()


@fieldwise_init
struct _Unregistered(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _VersionMismatch(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Decode(Movable):
    var error: EventCodecError


@fieldwise_init
struct _Fold[F: Movable & Deinitable](Movable):
    var error: Self.F


struct ProjectionCaseError[F: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[_Unregistered, _VersionMismatch, _Decode, _Fold[Self.F]]

    def __init__(
        out self,
        var arm: Variant[
            _Unregistered, _VersionMismatch, _Decode, _Fold[Self.F]
        ],
    ):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()

    @staticmethod
    def unregistered() -> Self:
        return Self(_Unregistered())

    @staticmethod
    def version_mismatch() -> Self:
        return Self(_VersionMismatch())

    @staticmethod
    def decode(var error: EventCodecError) -> Self:
        return Self(_Decode(error^))

    @staticmethod
    def fold(var error: Self.F) -> Self:
        return Self(_Fold[Self.F](error^))

    def into_parts(
        deinit self,
    ) -> Variant[_Unregistered, _VersionMismatch, _Decode, _Fold[Self.F]]:
        return self._arm^


@fieldwise_init
struct _Registered[S: Movable & Deinitable, F: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var accepted: ProjectionAccepted
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.S, JournalEntry
    ) thin -> Outcome[Self.S, ProjectionCaseError[Self.F]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProjectionAccepted]()
        require_owned_capture[Self.S]()
        require_owned_capture[Self.F]()
        # register pairs this thunk with its checked owned _Case frame.


@fieldwise_init
struct _Case[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    S: Movable & Deinitable,
    F: Movable & Deinitable,
    G: def(S, var P, var Outcome[A, D]) -> Outcome[S, F],
](Movable):
    var definition: EventDefinition[Self.P, Self.A, Self.D]
    var fold: Self.G


@fieldwise_init
struct _Dispatch[S: Movable & Deinitable, F: Movable & Deinitable](
    Movable, def(S, JournalEntry) -> Outcome[S, ProjectionCaseError[F]]
):
    var entries: CacheList[_Registered[Self.S, Self.F]]

    def __call__(
        self, state: Self.S, entry: JournalEntry
    ) -> Outcome[Self.S, ProjectionCaseError[Self.F]]:
        for index in range(len(self.entries)):
            ref registered = self.entries.get(index)
            if (
                registered.accepted.group == entry.event.group
                and registered.accepted.tag == entry.event.tag
            ):
                return registered.invoke(
                    registered.owner._unsafe_data(), state, entry
                )
        return .failure(.unregistered())


@fieldwise_init
struct ProjectionCases[S: Movable & Deinitable, F: Movable & Deinitable](
    Movable
):
    var entries: CacheList[_Registered[Self.S, Self.F]]
    var memory: PreparedMemory

    @staticmethod
    def new(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(
            CacheList[_Registered[Self.S, Self.F]](memory), memory.try_clone()
        )

    def register[
        D: EventDefinitionView,
        G: def(
            Self.S, var D.Payload, var Outcome[D.Success, D.Error]
        ) -> Outcome[Self.S, Self.F],
    ](mut self, view: D, var fold: G) raises ProjectionCasesError:
        require_owned_capture[G]()
        ref definition = view.definition()
        for index in range(len(self.entries)):
            ref registered = self.entries.get(index)
            if (
                registered.accepted.group == definition.group()
                and registered.accepted.tag == definition.tag()
            ):
                var group: EventGroupId
                var tag: EventTag
                try:
                    group = definition.group().try_clone()
                    tag = definition.tag().try_clone()
                except error:
                    raise ProjectionCasesError.memory(error)
                raise ProjectionCasesError.duplicate(group^, tag^)
        try:
            self.entries.try_reserve_additional(1)
            var accepted = ProjectionAccepted(
                definition.group().try_clone(),
                definition.tag().try_clone(),
                definition.version(),
            )
            var source = definition.try_clone_memory()
            comptime Case = _Case[
                D.Payload, D.Success, D.Error, Self.S, Self.F, G
            ]
            var owner = (
                self.memory.reserve[Case]()
                .initialize(Case(source^, fold^))
                .erase()
                .share()
            )
            self.entries.push_reserved(
                _Registered[Self.S, Self.F](
                    accepted^,
                    owner^,
                    Self._invoke[D.Payload, D.Success, D.Error, G],
                )
            )
        except error:
            raise ProjectionCasesError.memory(error)

    @staticmethod
    def _invoke[
        P: Movable & Deinitable,
        A: Movable & Deinitable,
        D: Movable & Deinitable,
        G: def(Self.S, var P, var Outcome[A, D]) -> Outcome[Self.S, Self.F],
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        state: Self.S,
        entry: JournalEntry,
    ) -> Outcome[Self.S, ProjectionCaseError[Self.F]]:
        ref typed = pointer.unsafe_bitcast[
            _Case[P, A, D, Self.S, Self.F, G]
        ]()[]
        if typed.definition.version() != entry.event.version:
            return .failure(.version_mismatch())
        var payload: P
        var outcome: Outcome[A, D]
        try:
            payload = typed.definition.decode_payload(entry.event)
            outcome = typed.definition.decode_outcome(entry.event)
        except error:
            return .failure(.decode(error^))
        var folded = typed.fold(state, payload^, outcome^)
        var next: Self.S
        try:
            next = folded^.take()
        except error:
            return .failure(.fold(error^))
        return .success(next^)

    def finish[
        I: def() -> Self.S
    ](
        deinit self,
        var key: ProjectionKey,
        version: ProjectionVersion,
        var initial: I,
    ) raises ProjectionCasesError -> Projection[
        Self.S, ProjectionCaseError[Self.F]
    ]:
        if not len(self.entries):
            raise ProjectionCasesError.empty()
        try:
            var memory = self.memory.try_clone()
            var accepted = PreparedValues[ProjectionAccepted](
                memory, len(self.entries)
            )
            for index in range(len(self.entries)):
                ref entry = self.entries.get(index)
                accepted.append(
                    ProjectionAccepted(
                        entry.accepted.group.try_clone(),
                        entry.accepted.tag.try_clone(),
                        entry.accepted.version,
                    )
                )
            var fold = _Dispatch[Self.S, Self.F](self.entries^)
            return Projection[Self.S, ProjectionCaseError[Self.F]].new(
                key^, version, accepted^, initial^, fold^, memory
            )
        except error:
            raise ProjectionCasesError.memory(error)
