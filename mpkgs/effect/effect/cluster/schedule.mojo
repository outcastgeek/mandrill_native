"""Logical entity occurrences selected by the existing bounded Cron engine."""
from std.utils import Variant
from ..core.identity import StableIdentity
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError
from ..cache.index import CacheList
from ..time.cron.expression import Cron
from ..time.cron.calendar import CalendarZone
from ..time.cron.search import (
    CalendarOccurrence,
    CalendarTransitionPolicy,
    RuntimeMissedPolicy,
    CronSearchBudget,
    CronEvalError,
    CronEvalErrorKind,
    _Transitions,
    due_runtime,
)
from ..time.duration import UtcMillis, Duration, TimeError


struct _Schedule:
    pass


comptime ClusterScheduleId = StableIdentity[_Schedule]


@fieldwise_init
struct ClusterOccurrenceId(Equatable, Movable):
    var schedule: ClusterScheduleId
    var instant: UtcMillis

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.schedule.try_clone(), self.instant)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.schedule.equals(other.schedule)
            and self.instant == other.instant
        )


@fieldwise_init
struct _Mark[tag: Int](ImplicitlyCopyable):
    pass


struct ConcurrentOccurrencePolicy(Equatable, ImplicitlyCopyable):
    comptime Arms = Variant[_Mark[0], _Mark[1], _Mark[2]]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    def allow() -> Self:
        return Self(_Mark[0]())

    @staticmethod
    def skip() -> Self:
        return Self(_Mark[1]())

    @staticmethod
    def defer() -> Self:
        return Self(_Mark[2]())

    def is_allow(self) -> Bool:
        return self._arm.isa[_Mark[0]]()

    def is_skip(self) -> Bool:
        return self._arm.isa[_Mark[1]]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.is_allow() == other.is_allow()
            and self.is_skip() == other.is_skip()
        )


struct ScheduleDisposition(Equatable, ImplicitlyCopyable):
    comptime Arms = Variant[_Mark[0], _Mark[1], _Mark[2], _Mark[3]]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    def dispatch() -> Self:
        return Self(_Mark[0]())

    @staticmethod
    def missed_deadline() -> Self:
        return Self(_Mark[1]())

    @staticmethod
    def skipped_while_active() -> Self:
        return Self(_Mark[2]())

    @staticmethod
    def deferred_while_active() -> Self:
        return Self(_Mark[3]())

    def kind(self) -> Int:
        if self._arm.isa[_Mark[0]]():
            return 0
        if self._arm.isa[_Mark[1]]():
            return 1
        if self._arm.isa[_Mark[2]]():
            return 2
        return 3

    def __eq__(self, other: Self) -> Bool:
        return self.kind() == other.kind()


@fieldwise_init
struct PlannedOccurrence(Equatable, Movable):
    var id: ClusterOccurrenceId
    var calendar: CalendarOccurrence
    var deadline: UtcMillis
    var disposition: ScheduleDisposition

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.id.try_clone(), self.calendar, self.deadline, self.disposition
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.calendar == other.calendar
            and self.deadline == other.deadline
            and self.disposition == other.disposition
        )


struct ClusterScheduleError[ZoneError: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arms = Variant[CronEvalError[Self.ZoneError], TimeError]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.ZoneError]()

    @staticmethod
    def calendar(var error: CronEvalError[Self.ZoneError]) -> Self:
        return Self(error^)

    @staticmethod
    def deadline(error: TimeError) -> Self:
        return Self(error)

    def is_calendar(self) -> Bool:
        return self._arm.isa[CronEvalError[Self.ZoneError]]()

    def is_deadline(self) -> Bool:
        return self._arm.isa[TimeError]()

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


struct ClusterSchedule[
    day_mode: Int = 0,
    Transitions: _Transitions
    & Copyable
    & Deinitable = CalendarTransitionPolicy[],
](Movable):
    var _id: ClusterScheduleId
    var _cron: Cron[Self.day_mode]
    var _transitions: Self.Transitions
    var _catch_up: RuntimeMissedPolicy
    var _concurrent: ConcurrentOccurrencePolicy
    var _deadline_after: Duration

    def __init__(
        out self,
        var id: ClusterScheduleId,
        cron: Cron[Self.day_mode],
        transitions: Self.Transitions,
        catch_up: RuntimeMissedPolicy,
        concurrent: ConcurrentOccurrencePolicy,
        deadline_after: Duration,
    ):
        self._id = id^
        self._cron = cron.copy()
        self._transitions = transitions.copy()
        self._catch_up = catch_up
        self._concurrent = concurrent
        self._deadline_after = deadline_after

    @staticmethod
    def new(
        var id: ClusterScheduleId,
        cron: Cron[Self.day_mode],
        transitions: Self.Transitions,
        catch_up: RuntimeMissedPolicy,
        concurrent: ConcurrentOccurrencePolicy,
        deadline_after: Duration,
    ) -> Self:
        return Self(
            id^, cron, transitions, catch_up, concurrent, deadline_after
        )

    def id(ref self) -> ref[self] ClusterScheduleId:
        return self._id

    def plan_due[
        Zone: CalendarZone
    ](
        self,
        after: UtcMillis,
        now: UtcMillis,
        zone: Zone,
        budget: CronSearchBudget,
        active: Bool,
        memory: PreparedMemory,
    ) raises ClusterScheduleError[Zone.Error] -> CacheList[PlannedOccurrence]:
        comptime Error = ClusterScheduleError[Zone.Error]
        var selected: type_of(
            due_runtime(
                self._cron,
                after,
                now,
                zone,
                self._transitions,
                self._catch_up,
                budget,
                memory,
            )
        )
        try:
            selected = due_runtime(
                self._cron,
                after,
                now,
                zone,
                self._transitions,
                self._catch_up,
                budget,
                memory,
            )
        except error:
            raise Error.calendar(error^)
        var values = selected^._into_values()
        var output: CacheList[PlannedOccurrence]
        try:
            output = CacheList[PlannedOccurrence](memory)
            output.try_reserve_additional(len(values))
        except error:
            raise Error.calendar(
                CronEvalError[Zone.Error](
                    CronEvalErrorKind.Memory, memory_error=error^
                )
            )
        for calendar in values.as_span():
            var deadline: UtcMillis
            try:
                deadline = calendar.instant.checked_add(self._deadline_after)
            except error:
                raise Error.deadline(error)
            var disposition = ScheduleDisposition.dispatch()
            if deadline < now:
                disposition = ScheduleDisposition.missed_deadline()
            elif active:
                if self._concurrent.is_skip():
                    disposition = ScheduleDisposition.skipped_while_active()
                elif not self._concurrent.is_allow():
                    disposition = ScheduleDisposition.deferred_while_active()
            var identity: ClusterOccurrenceId
            try:
                identity = ClusterOccurrenceId(
                    self._id.try_clone(), calendar.instant
                )
            except error:
                raise Error.calendar(
                    CronEvalError[Zone.Error](
                        CronEvalErrorKind.Memory, memory_error=error^
                    )
                )
            output.push_reserved(
                PlannedOccurrence(identity^, calendar, deadline, disposition)
            )
        return output^
