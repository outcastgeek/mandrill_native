"""Prepared replay keeps the journal page and both scratch byte loans alive."""
from std.utils import Variant
from std.builtin.rebind import rebind_var
from .projection import ProjectionAdvanceError, ProjectionAccepted
from .projection_store import (
    ProjectionKey,
    ProjectionVersion,
    ProjectionAccessError,
)
from .memory_projection_store.prepared import (
    PreparedMemoryProjectionStore,
    PreparedProjectionError,
    PreparedProjectionReservation,
    PreparedProjectionSnapshot,
    PreparedProjectionWrite,
)
from .memory_journal_parts.prepared import PreparedMemoryEventJournal
from .memory_journal_parts.prepared_types import (
    PreparedJournalEntry,
    PreparedJournalRead,
    PreparedJournalReadOutcome,
    PreparedJournalError,
)
from .types import JournalCursor, JournalStream, JournalReadLimit, EventVersion
from .journal import validate_journal_positions, JournalReadViolation
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ..memory.buffer import PreparedValues
from ..cache.index import CacheList

comptime PreparedProjectionAdvanceError[
    F: Movable & Deinitable
] = ProjectionAdvanceError[PreparedJournalError, PreparedProjectionError, F]


@fieldwise_init
struct _Current(Movable):
    var snapshot: PreparedProjectionSnapshot


@fieldwise_init
struct _Advanced(Movable):
    var snapshot: PreparedProjectionSnapshot
    var has_more: Bool


@fieldwise_init
struct _Conflict(Movable):
    var snapshot: Optional[PreparedProjectionSnapshot]


struct PreparedProjectionAdvance(Movable):
    var _arm: Variant[_Current, _Advanced, _Conflict]

    def __init__(out self, var arm: Variant[_Current, _Advanced, _Conflict]):
        self._arm = arm^

    def is_current(self) -> Bool:
        return self._arm.isa[_Current]()

    def is_advanced(self) -> Bool:
        return self._arm.isa[_Advanced]()

    def is_conflict(self) -> Bool:
        return self._arm.isa[_Conflict]()

    def current_snapshot(
        self,
    ) raises ProjectionAccessError -> ref[
        self._arm[_Current].snapshot
    ] PreparedProjectionSnapshot:
        if not self.is_current():
            raise ProjectionAccessError()
        return self._arm[_Current].snapshot

    def advanced_snapshot(
        self,
    ) raises ProjectionAccessError -> ref[
        self._arm[_Advanced].snapshot
    ] PreparedProjectionSnapshot:
        if not self.is_advanced():
            raise ProjectionAccessError()
        return self._arm[_Advanced].snapshot

    def has_more(self) -> Bool:
        if self.is_advanced():
            return self._arm[_Advanced].has_more
        return False


trait PreparedProjectionFold(Deinitable, Movable):
    comptime Error: Movable & Deinitable

    def fold[
        origin: ImmOrigin
    ](
        self,
        state: Span[mut=False, UInt8, origin],
        entry: PreparedJournalEntry,
        mut output: PreparedProjectionReservation,
    ) -> Outcome[NoneType, Self.Error]:
        ...


@fieldwise_init
struct _Positions[origin: ImmOrigin, so: ImmOrigin](Movable):
    var entries: Span[mut=False, PreparedJournalEntry, Self.origin]
    var stream: Pointer[JournalStream, Self.so]

    @staticmethod
    def at(context: Self, index: Int) -> Tuple[UInt64, Bool]:
        ref entry = context.entries[index]
        return (
            entry.sequence,
            entry.header.journal == context.stream[].journal
            and entry.header.aggregate == context.stream[].aggregate,
        )


def _memory[
    F: Movable & Deinitable
](error: MemoryError) -> PreparedProjectionAdvanceError[F]:
    return .store(PreparedProjectionError.memory(error))


@fieldwise_init
struct PreparedProjection[F: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var key: ProjectionKey
    var version: ProjectionVersion
    var accepted: SharedSlot[PreparedValues[ProjectionAccepted]]
    var initial: SharedErasedLease
    var fold: SharedErasedLease
    var _initial: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], mut PreparedProjectionReservation
    ) thin -> Outcome[NoneType, Self.F]
    var _fold: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        PreparedProjectionReservation,
        PreparedJournalEntry,
        mut PreparedProjectionReservation,
    ) thin -> Outcome[NoneType, Self.F]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()

    @staticmethod
    def new[
        I: def(mut PreparedProjectionReservation) -> Outcome[NoneType, Self.F],
        G: PreparedProjectionFold,
    ](
        var key: ProjectionKey,
        version: ProjectionVersion,
        var accepted: PreparedValues[ProjectionAccepted],
        var initial: I,
        var fold: G,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        comptime assert (
            G.Error == Self.F
        ), "prepared fold preserves its original application error"
        require_owned_capture[I]()
        require_owned_capture[G]()
        var index = 0
        while index < len(accepted):
            var next = index + 1
            while next < len(accepted):
                if (
                    accepted._unsafe_at(index).group
                    == accepted._unsafe_at(next).group
                    and accepted._unsafe_at(index).tag
                    == accepted._unsafe_at(next).tag
                ):
                    accepted._unsafe_at(index).version = accepted._unsafe_at(
                        next
                    ).version
                    var retired = CacheList[ProjectionAccepted]._remove(
                        accepted, next
                    )
                    _ = retired^
                else:
                    next += 1
            index += 1
        var table = (
            memory.reserve[PreparedValues[ProjectionAccepted]]()
            .initialize(accepted^)
            .share()
        )
        var begin = memory.reserve[I]().initialize(initial^).erase().share()
        var step = memory.reserve[G]().initialize(fold^).erase().share()
        return Self(
            key^, version, table^, begin^, step^, Self._begin[I], Self._step[G]
        )

    @staticmethod
    def _begin[
        I: def(mut PreparedProjectionReservation) -> Outcome[NoneType, Self.F]
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        mut output: PreparedProjectionReservation,
    ) -> Outcome[NoneType, Self.F]:
        return pointer.unsafe_bitcast[I]()[](output)

    @staticmethod
    def _step[
        G: PreparedProjectionFold
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        state: PreparedProjectionReservation,
        entry: PreparedJournalEntry,
        mut output: PreparedProjectionReservation,
    ) -> Outcome[NoneType, Self.F]:
        comptime assert G.Error == Self.F
        var result = pointer.unsafe_bitcast[G]()[].fold(
            state.as_slice(), entry, output
        )
        return rebind_var[Outcome[NoneType, Self.F]](result^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.key.try_clone(),
            self.version,
            self.accepted.try_clone(),
            self.initial.try_clone(),
            self.fold.try_clone(),
            self._initial,
            self._fold,
        )

    def _validate[
        origin: ImmOrigin
    ](
        self, entries: Span[mut=False, PreparedJournalEntry, origin]
    ) raises PreparedProjectionAdvanceError[Self.F]:
        for index in range(len(entries)):
            ref entry = entries[index]
            var expected: Optional[EventVersion] = None
            for accepted_index in range(len(self.accepted.value())):
                ref accepted = self.accepted.value()._unsafe_at(accepted_index)
                if (
                    accepted.group == entry.header.group
                    and accepted.tag == entry.header.tag
                ):
                    expected = accepted.version
                    break
            if not expected:
                var group: type_of(entry.header.group.try_clone())
                var tag: type_of(entry.header.tag.try_clone())
                try:
                    group = entry.header.group.try_clone()
                    tag = entry.header.tag.try_clone()
                except error:
                    raise _memory[Self.F](error)
                raise PreparedProjectionAdvanceError[Self.F].unexpected_event(
                    group^, tag^
                )
            if expected.value() != entry.header.version:
                var group: type_of(entry.header.group.try_clone())
                var tag: type_of(entry.header.tag.try_clone())
                try:
                    group = entry.header.group.try_clone()
                    tag = entry.header.tag.try_clone()
                except error:
                    raise _memory[Self.F](error)
                raise PreparedProjectionAdvanceError[Self.F].event_version(
                    group^, tag^, expected.value(), entry.header.version
                )

    def advance[
        projections: Int
    ](
        self,
        journal: PreparedMemoryEventJournal,
        store: PreparedMemoryProjectionStore[projections],
        limit: JournalReadLimit,
    ) raises PreparedProjectionAdvanceError[
        Self.F
    ] -> PreparedProjectionAdvance:
        comptime E = PreparedProjectionAdvanceError[Self.F]
        var current: Optional[PreparedProjectionSnapshot]
        try:
            current = store.load(self.key)
        except error:
            raise E.store(error^)
        if current and current.value().version != self.version:
            raise E.projection_version(self.version, current.value().version)
        var expected: Optional[JournalCursor] = None
        if current:
            expected = current.value().checkpoint
        var after = expected.value() if expected else JournalCursor(0)
        var read: PreparedJournalReadOutcome
        try:
            read = journal.read_prepared(self.key.stream, after, limit.value())
        except error:
            raise E.journal(error^)
        if read.is_truncated():
            raise E.history_truncated(read.first_available().value())
        if read.is_ahead():
            raise E.cursor_ahead(read.head().value())
        var page: PreparedJournalRead
        try:
            page = read^.take_page()
        except error:
            # The closed outcome's remaining arm is Complete after both checks.
            if error.is_truncated():
                raise E.history_truncated(error.first_available().value())
            raise E.cursor_ahead(error.head().value())
        var entries = page.entries()
        var positions = _Positions(entries, Pointer(to=self.key.stream))
        try:
            validate_journal_positions[
                type_of(positions), type_of(positions).at
            ](
                positions,
                len(entries),
                page.next,
                page.has_more,
                after,
                limit.value(),
            )
        except issue:
            raise E.invalid_read(issue)
        if not len(entries):
            if current:
                var snapshot = current.take()
                _ = page^
                return PreparedProjectionAdvance(_Current(snapshot^))
            var state: PreparedProjectionReservation
            try:
                state = store.reserve_snapshot()
            except error:
                raise _memory[Self.F](error)
            var initialized = self._initial(self.initial._unsafe_data(), state)
            try:
                _ = initialized^.take()
            except error:
                raise E.fold(error^)
            var key: ProjectionKey
            try:
                key = self.key.try_clone()
            except error:
                raise _memory[Self.F](error)
            var snapshot: PreparedProjectionSnapshot
            try:
                snapshot = store.finish_snapshot(
                    key^, self.version, after, state^
                )
            except error:
                raise E.store(error^)
            _ = page^
            return PreparedProjectionAdvance(_Current(snapshot^))
        self._validate(entries)
        var state: PreparedProjectionReservation
        var next: PreparedProjectionReservation
        try:
            state = store.reserve_snapshot()
            next = store.reserve_snapshot()
        except error:
            raise _memory[Self.F](error)
        if current:
            var snapshot = current.take()
            try:
                state.extend_from_slice(snapshot.state.as_span())
            except error:
                raise _memory[Self.F](error)
            _ = snapshot^
        else:
            var initialized = self._initial(self.initial._unsafe_data(), state)
            try:
                _ = initialized^.take()
            except error:
                raise E.fold(error^)
        for index in range(len(entries)):
            next.clear()
            var folded = self._fold(
                self.fold._unsafe_data(), state, entries[index], next
            )
            try:
                _ = folded^.take()
            except error:
                raise E.fold(error^)
            var prior = state^
            state = next^
            next = prior^
        var key: ProjectionKey
        try:
            key = self.key.try_clone()
        except error:
            raise _memory[Self.F](error)
        var decision: PreparedProjectionWrite
        try:
            decision = store.compare_exchange(
                key^, expected, self.version, page.next, state^
            )
        except error:
            _ = page^
            raise E.store(error^)
        var has_more = page.has_more
        _ = page^
        if decision.is_version_conflict():
            raise E.projection_version(self.version, decision.version().value())
        var committed = decision.is_committed()
        var result_snapshot = decision^.take_snapshot()
        if committed:
            return PreparedProjectionAdvance(
                _Advanced(result_snapshot.take(), has_more)
            )
        return PreparedProjectionAdvance(_Conflict(result_snapshot^))
