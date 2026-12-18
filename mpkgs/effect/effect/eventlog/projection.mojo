"""Pure folds over validated journal pages publish state and checkpoint atomically."""
from std.utils import Variant
from std.builtin.rebind import rebind_var
from .types import (
    EventGroupId,
    EventTag,
    EventVersion,
    JournalCursor,
    JournalEntry,
    JournalReadLimit,
)
from .journal import (
    JournalRead,
    JournalReadOutcome,
    JournalReadViolation,
    validate_journal_read,
)
from .provider import (
    HasEventJournal,
    JournalRequest,
    JournalResponse,
    journal_request_with_storage,
)
from .projection_store import (
    ProjectionKey,
    ProjectionVersion,
    ProjectionSnapshot,
    ProjectionWrite,
    ProjectionRequest,
    ProjectionResponse,
    HasProjectionStore,
    projection_request_with_storage,
    ProjectionAccessError,
)
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import Outcome, FailureReason, Defect
from ..core.defect import LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ..memory.buffer import PreparedValues
from ..cache.index import CacheList


@fieldwise_init
struct _Cause[T: Movable & Deinitable, tag: Int](Movable):
    var value: Self.T


@fieldwise_init
struct _Boundary[tag: Int](ImplicitlyCopyable):
    var cursor: JournalCursor


@fieldwise_init
struct _KeyMismatch(Movable):
    var expected: ProjectionKey
    var actual: ProjectionKey


@fieldwise_init
struct _Unexpected(Movable):
    var group: EventGroupId
    var tag: EventTag


@fieldwise_init
struct _EventVersion(Movable):
    var group: EventGroupId
    var tag: EventTag
    var expected: EventVersion
    var actual: EventVersion


@fieldwise_init
struct _ProjectionVersion(ImplicitlyCopyable):
    var expected: ProjectionVersion
    var actual: ProjectionVersion


struct ProjectionAdvanceError[
    J: Movable & Deinitable, P: Movable & Deinitable, F: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Arm = Variant[
        _Cause[Self.J, 1],
        _Cause[Self.P, 2],
        _Cause[Self.F, 3],
        _Boundary[4],
        _Boundary[5],
        JournalReadViolation,
        _KeyMismatch,
        _Unexpected,
        _EventVersion,
        _ProjectionVersion,
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.J]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.F]()

    @staticmethod
    def journal(var error: Self.J) -> Self:
        return Self(_Cause[Self.J, 1](error^))

    @staticmethod
    def store(var error: Self.P) -> Self:
        return Self(_Cause[Self.P, 2](error^))

    @staticmethod
    def fold(var error: Self.F) -> Self:
        return Self(_Cause[Self.F, 3](error^))

    @staticmethod
    def history_truncated(cursor: JournalCursor) -> Self:
        return Self(_Boundary[4](cursor))

    @staticmethod
    def cursor_ahead(cursor: JournalCursor) -> Self:
        return Self(_Boundary[5](cursor))

    @staticmethod
    def invalid_read(issue: JournalReadViolation) -> Self:
        return Self(issue)

    @staticmethod
    def key_mismatch(
        var expected: ProjectionKey, var actual: ProjectionKey
    ) -> Self:
        return Self(_KeyMismatch(expected^, actual^))

    @staticmethod
    def unexpected_event(var group: EventGroupId, var tag: EventTag) -> Self:
        return Self(_Unexpected(group^, tag^))

    @staticmethod
    def event_version(
        var group: EventGroupId,
        var tag: EventTag,
        expected: EventVersion,
        actual: EventVersion,
    ) -> Self:
        return Self(_EventVersion(group^, tag^, expected, actual))

    @staticmethod
    def projection_version(
        expected: ProjectionVersion, actual: ProjectionVersion
    ) -> Self:
        return Self(_ProjectionVersion(expected, actual))

    def into_parts(deinit self) -> Self.Arm:
        return self._arm^


@fieldwise_init
struct _Current[S: Movable & Deinitable](Movable):
    var snapshot: ProjectionSnapshot[Self.S]


@fieldwise_init
struct _Advanced[S: Movable & Deinitable](Movable):
    var snapshot: ProjectionSnapshot[Self.S]
    var has_more: Bool


@fieldwise_init
struct _Conflict[S: Movable & Deinitable](Movable):
    var snapshot: Optional[ProjectionSnapshot[Self.S]]


struct ProjectionAdvance[S: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[_Current[Self.S], _Advanced[Self.S], _Conflict[Self.S]]

    def __init__(
        out self,
        var arm: Variant[
            _Current[Self.S], _Advanced[Self.S], _Conflict[Self.S]
        ],
    ):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()

    @staticmethod
    def current(var snapshot: ProjectionSnapshot[Self.S]) -> Self:
        return Self(_Current[Self.S](snapshot^))

    @staticmethod
    def advanced(
        var snapshot: ProjectionSnapshot[Self.S], has_more: Bool
    ) -> Self:
        return Self(_Advanced[Self.S](snapshot^, has_more))

    @staticmethod
    def conflict(var snapshot: Optional[ProjectionSnapshot[Self.S]]) -> Self:
        return Self(_Conflict[Self.S](snapshot^))

    def is_current(self) -> Bool:
        return self._arm.isa[_Current[Self.S]]()

    def is_advanced(self) -> Bool:
        return self._arm.isa[_Advanced[Self.S]]()

    def is_conflict(self) -> Bool:
        return self._arm.isa[_Conflict[Self.S]]()

    def advanced_snapshot(
        self,
    ) raises ProjectionAccessError -> ref[
        self._arm[_Advanced[Self.S]].snapshot
    ] ProjectionSnapshot[Self.S]:
        if not self.is_advanced():
            raise ProjectionAccessError()
        return self._arm[_Advanced[Self.S]].snapshot

    def current_snapshot(
        self,
    ) raises ProjectionAccessError -> ref[
        self._arm[_Current[Self.S]].snapshot
    ] ProjectionSnapshot[Self.S]:
        if not self.is_current():
            raise ProjectionAccessError()
        return self._arm[_Current[Self.S]].snapshot

    def has_more(self) -> Bool:
        if self.is_advanced():
            return self._arm[_Advanced[Self.S]].has_more
        return False


@fieldwise_init
struct ProjectionAccepted(Movable):
    var group: EventGroupId
    var tag: EventTag
    var version: EventVersion


@fieldwise_init
struct Projection[S: Movable & Deinitable, F: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var key: ProjectionKey
    var version: ProjectionVersion
    var accepted: SharedSlot[PreparedValues[ProjectionAccepted]]
    var initial: SharedErasedLease
    var fold: SharedErasedLease
    var _initial: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> Self.S
    var _fold: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.S, JournalEntry
    ) thin -> Outcome[Self.S, Self.F]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.F]()

    @staticmethod
    def new[
        I: def() -> Self.S,
        G: def(Self.S, JournalEntry) -> Outcome[Self.S, Self.F],
    ](
        var key: ProjectionKey,
        version: ProjectionVersion,
        var accepted: PreparedValues[ProjectionAccepted],
        var initial: I,
        var fold: G,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[I]()
        require_owned_capture[G]()
        # A map input has one effective value per group/tag: later values replace
        # earlier versions, matching insertion into the source's BTreeMap.
        var index = 0
        while index < len(accepted):
            var later = index + 1
            while later < len(accepted):
                if (
                    accepted._unsafe_at(index).group
                    == accepted._unsafe_at(later).group
                    and accepted._unsafe_at(index).tag
                    == accepted._unsafe_at(later).tag
                ):
                    accepted._unsafe_at(index).version = accepted._unsafe_at(
                        later
                    ).version
                    var removed = CacheList[ProjectionAccepted]._remove(
                        accepted, later
                    )
                    _ = removed^
                else:
                    later += 1
            index += 1
        var table = (
            memory.reserve[PreparedValues[ProjectionAccepted]]()
            .initialize(accepted^)
            .share()
        )
        var begin = memory.reserve[I]().initialize(initial^).erase().share()
        var step = memory.reserve[G]().initialize(fold^).erase().share()
        return Self(
            key^,
            version,
            table^,
            begin^,
            step^,
            Self._call_initial[I],
            Self._call_fold[G],
        )

    @staticmethod
    def _call_initial[
        I: def() -> Self.S
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin]) -> Self.S:
        return pointer.unsafe_bitcast[I]()[]()

    @staticmethod
    def _call_fold[
        G: def(Self.S, JournalEntry) -> Outcome[Self.S, Self.F]
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        state: Self.S,
        entry: JournalEntry,
    ) -> Outcome[Self.S, Self.F]:
        return pointer.unsafe_bitcast[G]()[](state, entry)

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

    def initial_snapshot(
        self, checkpoint: JournalCursor, memory: PreparedMemory
    ) raises MemoryError -> ProjectionSnapshot[Self.S]:
        var key = self.key.try_clone()
        var state = memory.reserve[Self.S]()
        return ProjectionSnapshot(
            key^,
            self.version,
            checkpoint,
            state
            ^.initialize(self._initial(self.initial._unsafe_data())).share(),
        )


comptime _Error[
    F: Movable & Deinitable, R: HasMemory & HasEventJournal & HasProjectionStore
] = ProjectionAdvanceError[R.Journal.Error, R.ProjectionStore.Error, F]


@fieldwise_init
struct _Work[
    S: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & HasEventJournal & HasProjectionStore,
](Movable):
    var projection: Projection[Self.S, Self.F]
    var construction: EffectConstruction[_Error[Self.F, Self.R], Self.R]
    var limit: Int


@fieldwise_init
struct _Loaded[
    S: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & HasEventJournal & HasProjectionStore,
](Movable):
    var work: _Work[Self.S, Self.F, Self.R]
    var current: Optional[ProjectionSnapshot[Self.S]]
    var after: JournalCursor


@fieldwise_init
struct _Written[
    F: Movable & Deinitable, R: HasMemory & HasEventJournal & HasProjectionStore
](Movable):
    var construction: EffectConstruction[_Error[Self.F, Self.R], Self.R]
    var version: ProjectionVersion
    var has_more: Bool


def _store_error[
    F: Movable & Deinitable, R: HasMemory & HasEventJournal & HasProjectionStore
](var error: R.ProjectionStore.Error) -> _Error[F, R]:
    return .store(error^)


def _journal_error[
    F: Movable & Deinitable, R: HasMemory & HasEventJournal & HasProjectionStore
](var error: R.Journal.Error) -> _Error[F, R]:
    return .journal(error^)


def _failed[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](construction: EffectConstruction[E, R], var error: E) -> Effect[A, E, R]:
    return .from_result_once_with_storage(
        construction, Outcome[A, E].failure(error^)
    )


def _load_done[
    S: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & HasEventJournal & HasProjectionStore,
](
    source: _Work[S, F, R],
    var response: ProjectionResponse[S],
    mut environment: R,
) -> Effect[ProjectionAdvance[S], _Error[F, R], R]:
    comptime E = _Error[F, R]
    var work: _Work[S, F, R]
    try:
        work = source.try_clone()
    except error:
        return .construction_refused(source.construction, error^)
    var current: Optional[ProjectionSnapshot[S]] = None
    if response.snapshot:
        current = response.snapshot.take()
    try:
        if current:
            if not current.value().key.equals(work.projection.key):
                return _failed[ProjectionAdvance[S]](
                    work.construction,
                    E.key_mismatch(
                        work.projection.key.try_clone(),
                        current.value().key.try_clone(),
                    ),
                )
            if current.value().version != work.projection.version:
                return _failed[ProjectionAdvance[S]](
                    work.construction,
                    E.projection_version(
                        work.projection.version, current.value().version
                    ),
                )
        var after = current.value().checkpoint if current else JournalCursor(0)
        var request = JournalRequest.read(
            work.projection.key.stream.try_clone(),
            after,
            work.limit,
            environment.memory().try_clone(),
        )
        var read = journal_request_with_storage[E, R, _journal_error[F, R]](
            work.construction, request^
        )
        var construction = work.construction.try_clone()
        return read^.flat_map_with_storage[
            _Loaded[S, F, R], ProjectionAdvance[S], _read_done[S, F, R]
        ](construction, _Loaded[S, F, R](work^, current^, after))
    except error:
        return .construction_refused(work.construction, error^)


def _read_done[
    S: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & HasEventJournal & HasProjectionStore,
](
    source: _Loaded[S, F, R], var response: JournalResponse, mut environment: R
) -> Effect[ProjectionAdvance[S], _Error[F, R], R]:
    comptime E = _Error[F, R]
    var loaded: _Loaded[S, F, R]
    try:
        loaded = source.try_clone()
    except error:
        return .construction_refused(source.work.construction, error^)
    ref construction = loaded.work.construction
    if not response.page:
        return .from_exit_once_with_storage(
            construction,
            .failure(
                .defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
        )
    var outcome = response.page.take()
    if outcome.kind == JournalReadOutcome.HistoryTruncated:
        return _failed[ProjectionAdvance[S]](
            construction, E.history_truncated(outcome.boundary)
        )
    if outcome.kind == JournalReadOutcome.CursorAhead:
        return _failed[ProjectionAdvance[S]](
            construction, E.cursor_ahead(outcome.boundary)
        )
    if not outcome.read:
        return .from_exit_once_with_storage(
            construction,
            .failure(
                .defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
        )
    var read = outcome.read.take()
    try:
        validate_journal_read(
            read,
            loaded.work.projection.key.stream,
            loaded.after,
            loaded.work.limit,
        )
    except issue:
        return _failed[ProjectionAdvance[S]](
            construction, E.invalid_read(issue)
        )
    try:
        if not len(read.entries):
            var snapshot = loaded.current.take() if loaded.current else loaded.work.projection.initial_snapshot(
                loaded.after, construction.memory()
            )
            return .from_result_once_with_storage(
                construction,
                Outcome[ProjectionAdvance[S], E].success(.current(snapshot^)),
            )
        var state: SharedSlot[S]
        if loaded.current:
            state = loaded.current.value().state.try_clone()
        else:
            state = (
                construction.memory()
                .reserve[S]()
                .initialize(
                    loaded.work.projection._initial(
                        loaded.work.projection.initial._unsafe_data()
                    )
                )
                .share()
            )
        for index in range(len(read.entries)):
            ref entry = read.entries._unsafe_at(index)
            var expected: Optional[EventVersion] = None
            ref accepted_values = loaded.work.projection.accepted.value()
            for accepted_index in range(len(accepted_values)):
                ref accepted = accepted_values._unsafe_at(accepted_index)
                if (
                    accepted.group == entry.event.group
                    and accepted.tag == entry.event.tag
                ):
                    expected = accepted.version
                    break
            if not expected:
                return _failed[ProjectionAdvance[S]](
                    construction,
                    E.unexpected_event(
                        entry.event.group.try_clone(),
                        entry.event.tag.try_clone(),
                    ),
                )
            if expected.value() != entry.event.version:
                return _failed[ProjectionAdvance[S]](
                    construction,
                    E.event_version(
                        entry.event.group.try_clone(),
                        entry.event.tag.try_clone(),
                        expected.value(),
                        entry.event.version,
                    ),
                )
            var slot = construction.memory().reserve[S]()
            var folded = loaded.work.projection._fold(
                loaded.work.projection.fold._unsafe_data(), state.value(), entry
            )
            var next: S
            try:
                next = folded^.take()
            except error:
                return _failed[ProjectionAdvance[S]](
                    construction, E.fold(error^)
                )
            state = slot^.initialize(next^).share()
        var next = ProjectionSnapshot(
            loaded.work.projection.key.try_clone(),
            loaded.work.projection.version,
            read.next,
            state^,
        )
        var key = loaded.work.projection.key.try_clone()
        var expected: Optional[JournalCursor] = None
        if loaded.current:
            expected = loaded.current.value().checkpoint
        var request = ProjectionRequest[S](
            ProjectionRequest[S].CompareExchange, key^, expected, next^
        )
        comptime assert (
            R.ProjectionStore.State == S
        ), "projection state must match the atomic store"
        var submitted = projection_request_with_storage[
            E, R, _store_error[F, R]
        ](
            construction,
            rebind_var[ProjectionRequest[R.ProjectionStore.State]](request^),
        )
        var canonical = rebind_var[Effect[ProjectionResponse[S], E, R]](
            submitted^
        )
        return canonical^.flat_map_with_storage[
            _Written[F, R], ProjectionAdvance[S], _write_done[S, F, R]
        ](
            construction,
            _Written[F, R](
                construction.try_clone(),
                loaded.work.projection.version,
                read.has_more,
            ),
        )
    except error:
        return .construction_refused(construction, error^)


def _write_done[
    S: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & HasEventJournal & HasProjectionStore,
](
    written: _Written[F, R],
    var response: ProjectionResponse[S],
    mut environment: R,
) -> Effect[ProjectionAdvance[S], _Error[F, R], R]:
    comptime E = _Error[F, R]
    if not response.written:
        return .from_exit_once_with_storage(
            written.construction,
            .failure(
                .defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
        )
    var decision = response.written.take()
    if decision.kind() == ProjectionWrite[S].VersionConflict:
        return _failed[ProjectionAdvance[S]](
            written.construction,
            E.projection_version(written.version, decision.version().value()),
        )
    var kind = decision.kind()
    var snapshot = decision^.take_snapshot()
    var result: ProjectionAdvance[S]
    if kind == ProjectionWrite[S].Committed:
        result = .advanced(snapshot.take(), written.has_more)
    else:
        result = .conflict(snapshot^)
    return .from_result_once_with_storage(
        written.construction, Outcome[ProjectionAdvance[S], E].success(result^)
    )


__extension Projection:
    def advance[
        R: HasMemory & HasEventJournal & HasProjectionStore
    ](
        self,
        construction: EffectConstruction[_Error[Self.F, R], R],
        limit: JournalReadLimit,
    ) -> Effect[ProjectionAdvance[Self.S], _Error[Self.F, R], R]:
        comptime assert (
            R.ProjectionStore.State == Self.S
        ), "projection state must match the atomic store"
        try:
            var work = _Work[Self.S, Self.F, R](
                self.try_clone(), construction.try_clone(), limit.value()
            )
            var request = ProjectionRequest[Self.S](
                ProjectionRequest[Self.S].Load, self.key.try_clone()
            )
            var loaded = projection_request_with_storage[
                _Error[Self.F, R], R, _store_error[Self.F, R]
            ](
                construction,
                rebind_var[ProjectionRequest[R.ProjectionStore.State]](
                    request^
                ),
            )
            var canonical = rebind_var[
                Effect[ProjectionResponse[Self.S], _Error[Self.F, R], R]
            ](loaded^)
            return canonical^.flat_map_with_storage[
                _Work[Self.S, Self.F, R],
                ProjectionAdvance[Self.S],
                _load_done[Self.S, Self.F, R],
            ](construction, work^)
        except error:
            return .construction_refused(construction, error^)


__extension _Work:
    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.projection.try_clone(),
            self.construction.try_clone(),
            self.limit,
        )


__extension _Loaded:
    def try_clone(self) raises MemoryError -> Self:
        var current: Optional[ProjectionSnapshot[Self.S]] = None
        if self.current:
            current = self.current.value().try_clone()
        return Self(self.work.try_clone(), current^, self.after)
