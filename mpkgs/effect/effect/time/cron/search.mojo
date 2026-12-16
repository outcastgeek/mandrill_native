"""Bounded calendar occurrence search with storage admitted before zone calls."""
from .calendar import (
    CivilDateTime,
    CalendarZone,
    LocalResolution,
    CalendarTimeError,
)
from .expression import Cron
from ..duration import UtcMillis
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct GapPolicy:
    comptime Skip = False
    comptime Reject = True


struct OverlapPolicy:
    comptime Earlier = 0
    comptime Later = 1
    comptime Both = 2
    comptime Reject = 3


struct MissedOccurrencePolicy:
    comptime Skip = 0
    comptime Latest = 1
    comptime All = 2


struct OccurrencePhase:
    comptime Unique = 0
    comptime Earlier = 1
    comptime Later = 2


trait _Transitions:
    def rejects_gap(self) -> Bool:
        ...

    def overlap_selection(self) -> Int:
        ...


struct CalendarTransitionPolicy[gap_reject: Bool = False, overlap: Int = 0](
    ImplicitlyCopyable, _Transitions
):
    def __init__(out self):
        comptime assert (
            Self.overlap >= 0 and Self.overlap <= 3
        ), "invalid overlap policy"

    def rejects_gap(self) -> Bool:
        return Self.gap_reject

    def overlap_selection(self) -> Int:
        return Self.overlap


struct RuntimeTransitionPolicy(ImplicitlyCopyable, _Transitions):
    var _gap_reject: Bool
    var _overlap: Int

    def __init__(
        out self, gap_reject: Bool, overlap: Int
    ) raises CalendarTimeError:
        if overlap < 0 or overlap > 3:
            raise CalendarTimeError(CalendarTimeError.OutOfRange)
        self._gap_reject = gap_reject
        self._overlap = overlap

    def rejects_gap(self) -> Bool:
        return self._gap_reject

    def overlap_selection(self) -> Int:
        return self._overlap


struct RuntimeMissedPolicy(ImplicitlyCopyable):
    var _selection: Int

    def __init__(out self, selection: Int) raises CalendarTimeError:
        if selection < 0 or selection > 2:
            raise CalendarTimeError(CalendarTimeError.OutOfRange)
        self._selection = selection


struct CronSearchBudget(Equatable, ImplicitlyCopyable):
    var _days: Int
    var _candidates: Int

    def __init__(out self, days: Int, candidates: Int) raises CalendarTimeError:
        if days <= 0 or candidates <= 0:
            raise CalendarTimeError(CalendarTimeError.OutOfRange)
        self._days = days
        self._candidates = candidates

    def days(self) -> Int:
        return self._days

    def candidates(self) -> Int:
        return self._candidates

    def __eq__(self, other: Self) -> Bool:
        return (
            self._days == other._days and self._candidates == other._candidates
        )


struct CronEvalErrorKind:
    comptime ReversedWindow = 1
    comptime TimeOutOfRange = 2
    comptime DaysBudget = 3
    comptime CandidatesBudget = 4
    comptime Gap = 5
    comptime Overlap = 6
    comptime InvalidZoneResolution = 7
    comptime Zone = 8
    comptime Memory = 9
    comptime BudgetExceeded = 3


struct CronBudgetKind:
    comptime Days = 0
    comptime Candidates = 1


struct PreparedCronError[ZoneError: Movable & Deinitable](Movable, Writable):
    var kind: Int
    var local: Optional[CivilDateTime]
    var zone_error: Optional[Self.ZoneError]
    var memory_error: Optional[MemoryError]

    def __init__(
        out self,
        kind: Int,
        local: Optional[CivilDateTime] = None,
        var zone_error: Optional[Self.ZoneError] = None,
        var memory_error: Optional[MemoryError] = None,
    ):
        self.kind = kind
        self.local = local.copy()
        self.zone_error = zone_error^
        self.memory_error = memory_error^

    def write_to(self, mut writer: Some[Writer]):
        writer.write("prepared cron error ", self.kind)

    def category(self) -> Int:
        return (
            CronEvalErrorKind.BudgetExceeded if self.kind
            == CronEvalErrorKind.CandidatesBudget else self.kind
        )

    def budget_kind(self) -> Optional[Int]:
        if self.kind == CronEvalErrorKind.DaysBudget:
            return CronBudgetKind.Days
        if self.kind == CronEvalErrorKind.CandidatesBudget:
            return CronBudgetKind.Candidates
        return None

    def take_zone_error(deinit self) -> Optional[Self.ZoneError]:
        return self.zone_error^


comptime CronEvalError[ZoneError: Movable & Deinitable] = PreparedCronError[
    ZoneError
]


@fieldwise_init
struct CalendarOccurrence(Equatable, ImplicitlyCopyable):
    var instant: UtcMillis
    var local: CivilDateTime
    var phase: Int

    def __eq__(self, other: Self) -> Bool:
        return (
            self.instant == other.instant
            and self.local == other.local
            and self.phase == other.phase
        )


struct PreparedOccurrences[static_capacity: Int = -1](
    Movable, Sized, UnsafeAuditedCapture
):
    """An owned result retaining actual runtime-capacity R storage."""

    var _values: PreparedValues[CalendarOccurrence]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedValues[CalendarOccurrence]]()

    def __init__(
        out self, *, var unsafe_values: PreparedValues[CalendarOccurrence]
    ):
        self._values = unsafe_values^

    def _into_values(deinit self) -> PreparedValues[CalendarOccurrence]:
        return self._values^

    def __len__(self) -> Int:
        return len(self._values)

    def capacity(self) -> Int:
        return self._values.capacity()

    def at(self, index: Int) raises CalendarTimeError -> CalendarOccurrence:
        if index < 0 or index >= len(self):
            raise CalendarTimeError(CalendarTimeError.OutOfRange)
        return self._values._unsafe_at(index)


def _validate[
    ZError: Movable & Deinitable
](local: CivilDateTime, instant: UtcMillis,) raises PreparedCronError[ZError]:
    var offset = Int128(local.epoch_seconds()) * 1000 - Int128(instant.value())
    if offset <= -86400000 or offset >= 86400000 or offset % 1000 != 0:
        raise PreparedCronError[ZError](
            CronEvalErrorKind.InvalidZoneResolution, local
        )


comptime _MemoryAuthority[
    growing: Bool
] = PreparedMemory if growing else NoneType


def _emit[
    ZError: Movable & Deinitable, growing: Bool
](
    mut page: PreparedValues[CalendarOccurrence],
    local: CivilDateTime,
    instant: UtcMillis,
    phase: Int,
    after: UtcMillis,
    through: UtcMillis,
    memory: _MemoryAuthority[growing],
) raises PreparedCronError[ZError]:
    if instant.value() <= after.value() or instant.value() > through.value():
        return
    if len(page) == page.capacity():
        comptime if growing:
            var current = page.capacity()
            if current == Int.max:
                raise PreparedCronError[ZError](
                    CronEvalErrorKind.Memory,
                    memory_error=MemoryError(MemoryError.ArithmeticOverflow),
                )
            var required = current + 1
            var target = (
                max(required, current * 2) if current
                <= Int.max // 2 else required
            )
            try:
                page.reserve_capacity(memory, target)
            except error:
                if target > required:
                    try:
                        page.reserve_capacity(memory, required)
                    except retry_error:
                        raise PreparedCronError[ZError](
                            CronEvalErrorKind.Memory,
                            memory_error=retry_error^,
                        )
                else:
                    raise PreparedCronError[ZError](
                        CronEvalErrorKind.Memory, memory_error=error^
                    )
        else:
            raise PreparedCronError[ZError](
                CronEvalErrorKind.Memory,
                memory_error=MemoryError(
                    MemoryError.NoSlot, len(page) + 1, page.capacity()
                ),
            )
    try:
        page.append(CalendarOccurrence(instant, local, phase))
    except error:
        raise PreparedCronError[ZError](
            CronEvalErrorKind.Memory, memory_error=error^
        )


def _collect[
    ZError: Movable & Deinitable, growing: Bool, Policy: _Transitions
](
    mut page: PreparedValues[CalendarOccurrence],
    local: CivilDateTime,
    resolution: LocalResolution,
    after: UtcMillis,
    through: UtcMillis,
    transitions: Policy,
    memory: _MemoryAuthority[growing],
) raises PreparedCronError[ZError]:
    if resolution.kind == LocalResolution.Gap:
        if transitions.rejects_gap():
            raise PreparedCronError[ZError](CronEvalErrorKind.Gap, local)
        else:
            return
    if resolution.kind == LocalResolution.Unique:
        _validate[ZError](local, resolution.earlier)
        _emit[ZError, growing](
            page,
            local,
            resolution.earlier,
            OccurrencePhase.Unique,
            after,
            through,
            memory,
        )
        return
    if (
        resolution.kind != LocalResolution.Overlap
        or resolution.earlier.value() >= resolution.later.value()
    ):
        raise PreparedCronError[ZError](
            CronEvalErrorKind.InvalidZoneResolution, local
        )
    _validate[ZError](local, resolution.earlier)
    _validate[ZError](local, resolution.later)
    var overlap = transitions.overlap_selection()
    if overlap < 0 or overlap > 3:
        raise PreparedCronError[ZError](
            CronEvalErrorKind.InvalidZoneResolution, local
        )
    if overlap == OverlapPolicy.Reject:
        if (
            resolution.earlier.value() > after.value()
            and resolution.earlier.value() <= through.value()
        ) or (
            resolution.later.value() > after.value()
            and resolution.later.value() <= through.value()
        ):
            raise PreparedCronError[ZError](CronEvalErrorKind.Overlap, local)
    else:
        if overlap == OverlapPolicy.Earlier or overlap == OverlapPolicy.Both:
            _emit[ZError, growing](
                page,
                local,
                resolution.earlier,
                OccurrencePhase.Earlier,
                after,
                through,
                memory,
            )
        if overlap == OverlapPolicy.Later or overlap == OverlapPolicy.Both:
            _emit[ZError, growing](
                page,
                local,
                resolution.later,
                OccurrencePhase.Later,
                after,
                through,
                memory,
            )


def _earlier(left: CalendarOccurrence, right: CalendarOccurrence) -> Bool:
    return left.instant < right.instant


def occurrences_between_runtime[
    Zone: CalendarZone,
    day_mode: Int,
    Policy: _Transitions,
](
    cron: Cron[day_mode],
    after: UtcMillis,
    through: UtcMillis,
    zone: Zone,
    transitions: Policy,
    budget: CronSearchBudget,
    capacity: Int,
    memory: PreparedMemory,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrences[-1]:
    """Enumerate (after, through] in UTC order with explicit search budgets.

    The complete output page is reserved before the first zone invocation.
    Failure retires the complete page before returning its typed error.
    """
    comptime CronError = PreparedCronError[Zone.Error]
    if after.value() > through.value():
        raise CronError(CronEvalErrorKind.ReversedWindow)
    if capacity <= 0:
        raise CronError(
            CronEvalErrorKind.Memory,
            memory_error=MemoryError(MemoryError.InvalidLayout),
        )
    var page: PreparedValues[CalendarOccurrence]
    try:
        page = PreparedValues[CalendarOccurrence](memory, capacity)
    except error:
        raise CronError(CronEvalErrorKind.Memory, memory_error=error^)
    _scan_into[False](
        page, cron, after, through, zone, transitions, budget, None
    )
    return PreparedOccurrences[-1](unsafe_values=page^)


def _scan_into[
    growing: Bool,
    Zone: CalendarZone,
    day_mode: Int,
    Policy: _Transitions,
](
    mut page: PreparedValues[CalendarOccurrence],
    cron: Cron[day_mode],
    after: UtcMillis,
    through: UtcMillis,
    zone: Zone,
    transitions: Policy,
    budget: CronSearchBudget,
    memory: _MemoryAuthority[growing],
) raises PreparedCronError[Zone.Error]:
    comptime CronError = PreparedCronError[Zone.Error]
    if after.value() > through.value():
        raise CronError(CronEvalErrorKind.ReversedWindow)
    if after.value() == through.value():
        return
    var lower = Int128(after.value()) - 86400000
    var upper = Int128(through.value()) + 86400000
    try:
        _ = CivilDateTime.from_epoch_seconds(Int(lower // 1000))
        _ = CivilDateTime.from_epoch_seconds(Int(upper // 1000))
    except:
        raise CronError(CronEvalErrorKind.TimeOutOfRange)
    var first_day = lower // 86400000
    var last_day = upper // 86400000
    var used_days = 0
    var candidates = 0
    var day = first_day
    while day <= last_day:
        if used_days == budget.days():
            raise CronError(CronEvalErrorKind.DaysBudget)
        used_days += 1
        var date: CivilDateTime
        try:
            if day * 86400 < Int128(Int.min) or day * 86400 > Int128(Int.max):
                raise CalendarTimeError(CalendarTimeError.OutOfRange)
            date = CivilDateTime.from_epoch_seconds(Int(day * 86400))
        except:
            raise CronError(CronEvalErrorKind.TimeOutOfRange)
        if not cron.matches_date(date):
            day += 1
            continue
        var year, month, date_day, unused_hour, unused_minute, unused_second = (
            date.components()
        )
        _ = unused_hour
        _ = unused_minute
        _ = unused_second
        for hour in range(24):
            if not cron._fields[2].contains(hour):
                continue
            for minute in range(60):
                if not cron._fields[1].contains(minute):
                    continue
                for second in range(60):
                    if not cron._fields[0].contains(second):
                        continue
                    var local: CivilDateTime
                    try:
                        local = CivilDateTime(
                            year, month, date_day, hour, minute, second
                        )
                    except:
                        raise CronError(CronEvalErrorKind.TimeOutOfRange)
                    var local_millis = Int128(local.epoch_seconds()) * 1000
                    if (
                        local_millis < lower
                        or local_millis > upper
                        or not cron.matches(local)
                    ):
                        continue
                    if candidates == budget.candidates():
                        raise CronError(CronEvalErrorKind.CandidatesBudget)
                    candidates += 1
                    var resolution: LocalResolution
                    try:
                        resolution = zone.resolve(local)
                    except error:
                        raise CronError(
                            CronEvalErrorKind.Zone, local, zone_error=error^
                        )
                    _collect[Zone.Error, growing](
                        page,
                        local,
                        resolution,
                        after,
                        through,
                        transitions,
                        memory,
                    )
        day += 1
    var values = page.mutable_span()
    sort(values, _earlier)
    for index in range(1, len(values)):
        if values[index - 1].instant == values[index].instant:
            raise CronError(CronEvalErrorKind.InvalidZoneResolution)
    return


def occurrences_between[
    capacity: Int,
    Zone: CalendarZone,
    day_mode: Int,
    Policy: _Transitions,
](
    cron: Cron[day_mode],
    after: UtcMillis,
    through: UtcMillis,
    zone: Zone,
    transitions: Policy,
    budget: CronSearchBudget,
    memory: PreparedMemory,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrences[capacity]:
    comptime assert capacity > 0, "occurrence capacity must be positive"
    var result = occurrences_between_runtime(
        cron, after, through, zone, transitions, budget, capacity, memory
    )
    return PreparedOccurrences[capacity](unsafe_values=result^._into_values())


def occurrences_between[
    Zone: CalendarZone,
    day_mode: Int,
    Policy: _Transitions,
](
    cron: Cron[day_mode],
    after: UtcMillis,
    through: UtcMillis,
    zone: Zone,
    transitions: Policy,
    budget: CronSearchBudget,
    memory: PreparedMemory,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrences[-1]:
    var page: PreparedValues[CalendarOccurrence]
    try:
        page = PreparedValues[CalendarOccurrence](memory, 0)
    except error:
        raise PreparedCronError[Zone.Error](
            CronEvalErrorKind.Memory, memory_error=error^
        )
    _scan_into[True](
        page, cron, after, through, zone, transitions, budget, memory
    )
    return PreparedOccurrences[-1](unsafe_values=page^)


def due[
    capacity: Int,
    missed: Int,
    Zone: CalendarZone,
    day_mode: Int,
    Policy: _Transitions,
](
    cron: Cron[day_mode],
    after: UtcMillis,
    now: UtcMillis,
    zone: Zone,
    transitions: Policy,
    budget: CronSearchBudget,
    memory: PreparedMemory,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrences[capacity]:
    comptime assert (
        missed >= 0 and missed <= 2
    ), "invalid missed-occurrence policy"
    var result = occurrences_between[capacity](
        cron, after, now, zone, transitions, budget, memory
    )
    _select_missed[Zone.Error](result._values, missed, now)
    return result^


def due_dynamic[
    capacity: Int,
    Zone: CalendarZone,
    day_mode: Int,
    Policy: _Transitions,
](
    cron: Cron[day_mode],
    after: UtcMillis,
    now: UtcMillis,
    zone: Zone,
    transitions: Policy,
    missed: RuntimeMissedPolicy,
    budget: CronSearchBudget,
    memory: PreparedMemory,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrences[capacity]:
    var result = occurrences_between[capacity](
        cron, after, now, zone, transitions, budget, memory
    )
    _select_missed[Zone.Error](result._values, missed._selection, now)
    return result^


def due_runtime[
    Zone: CalendarZone,
    day_mode: Int,
    Policy: _Transitions,
](
    cron: Cron[day_mode],
    after: UtcMillis,
    now: UtcMillis,
    zone: Zone,
    transitions: Policy,
    missed: RuntimeMissedPolicy,
    budget: CronSearchBudget,
    capacity: Int,
    memory: PreparedMemory,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrences[-1]:
    var result = occurrences_between_runtime(
        cron, after, now, zone, transitions, budget, capacity, memory
    )
    _select_missed[Zone.Error](result._values, missed._selection, now)
    return result^


def _select_missed[
    ZError: Movable & Deinitable
](
    mut page: PreparedValues[CalendarOccurrence],
    selection: Int,
    now: UtcMillis,
) raises PreparedCronError[ZError]:
    var retained = len(page)
    var values = page.mutable_span()
    if selection == MissedOccurrencePolicy.Skip:
        retained = 0
        for index in range(len(values)):
            if values[index].instant == now:
                values[retained] = values[index]
                retained += 1
    elif selection == MissedOccurrencePolicy.Latest and len(values):
        values[0] = values[len(values) - 1]
        retained = 1
    _ = values
    try:
        page.truncate(retained)
    except error:
        raise PreparedCronError[ZError](
            CronEvalErrorKind.Memory, memory_error=error^
        )


def due[
    missed: Int,
    Zone: CalendarZone,
    day_mode: Int,
    Policy: _Transitions,
](
    cron: Cron[day_mode],
    after: UtcMillis,
    now: UtcMillis,
    zone: Zone,
    transitions: Policy,
    budget: CronSearchBudget,
    memory: PreparedMemory,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrences[-1]:
    comptime assert (
        missed >= 0 and missed <= 2
    ), "invalid missed-occurrence policy"
    var result = occurrences_between(
        cron, after, now, zone, transitions, budget, memory
    )
    _select_missed[Zone.Error](result._values, missed, now)
    return result^


def due_runtime[
    Zone: CalendarZone,
    day_mode: Int,
    Policy: _Transitions,
](
    cron: Cron[day_mode],
    after: UtcMillis,
    now: UtcMillis,
    zone: Zone,
    transitions: Policy,
    missed: RuntimeMissedPolicy,
    budget: CronSearchBudget,
    memory: PreparedMemory,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrences[-1]:
    var result = occurrences_between(
        cron, after, now, zone, transitions, budget, memory
    )
    _select_missed[Zone.Error](result._values, missed._selection, now)
    return result^
