"""Reusable occurrence pages prepared before calendar evaluation."""
from std.sys import size_of
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    Region,
    RegionKey,
    SlotPool,
    PoolLease,
    MemoryError,
)
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..duration import UtcMillis
from .calendar import CalendarZone, CalendarTimeError
from .expression import Cron
from .search import (
    CalendarOccurrence,
    CronSearchBudget,
    PreparedCronError,
    CronEvalErrorKind,
    _Transitions,
    _scan_into,
    _select_missed,
    RuntimeMissedPolicy,
)


struct PreparedOccurrenceBatch(Movable, Sized, UnsafeAuditedCapture):
    var _lease: PoolLease[PreparedValues[CalendarOccurrence]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PoolLease[PreparedValues[CalendarOccurrence]]]()

    def __init__(
        out self,
        *,
        var unsafe_lease: PoolLease[PreparedValues[CalendarOccurrence]],
    ):
        self._lease = unsafe_lease^

    def __deinit__(deinit self):
        ref values = self._lease.value()
        while len(values):
            var removed = values.pop()
            _ = removed^

    def __len__(self) -> Int:
        return len(self._lease.value())

    def capacity(self) -> Int:
        return self._lease.value().capacity()

    def at(self, index: Int) raises CalendarTimeError -> CalendarOccurrence:
        if index < 0 or index >= len(self):
            raise CalendarTimeError(CalendarTimeError.OutOfRange)
        return self._lease.value()._unsafe_at(index)


struct PreparedOccurrencePool(Movable, UnsafeAuditedCapture):
    var _slots: SlotPool[PreparedValues[CalendarOccurrence]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SlotPool[PreparedValues[CalendarOccurrence]]]()

    def __init__(
        out self,
        *,
        var unsafe_slots: SlotPool[PreparedValues[CalendarOccurrence]],
    ):
        self._slots = unsafe_slots^

    @staticmethod
    def storage_bytes(
        batches: Int, items: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        """Two native regions with matching control and payload slot geometry.
        """
        if batches <= 0 or items <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        if items > Int.max // size_of[CalendarOccurrence]():
            raise MemoryError(MemoryError.ArithmeticOverflow)
        var each = items * size_of[CalendarOccurrence]()
        var payload = PreparedMemory.storage_bytes(batches, each, alignment)
        var controls = PreparedMemory.storage_bytes(
            batches, size_of[PreparedValues[CalendarOccurrence]](), alignment
        )
        if payload > Int.max - controls:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        return payload + controls

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var controls: Region[Tag], payloads: PreparedMemory, items: Int
    ) raises MemoryError -> Self:
        if (
            controls.select(RegionKey[Tag]()).usage().capacity <= 0
            or items <= 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)

        def initialize(
            index: Int,
        ) raises MemoryError {imm payloads, items} -> PreparedValues[
            CalendarOccurrence
        ]:
            return PreparedValues[CalendarOccurrence](payloads, items)

        var slots = controls^.prepare_pool[PreparedValues[CalendarOccurrence]](
            initialize
        )
        slots.seal()
        return Self(unsafe_slots=slots^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_slots=self._slots.try_clone())

    def try_checkout(self) raises MemoryError -> PreparedOccurrenceBatch:
        return PreparedOccurrenceBatch(unsafe_lease=self._slots.try_checkout())

    def close(mut self):
        self._slots.close()


def occurrences_between_prepared[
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
    output: PreparedOccurrencePool,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrenceBatch:
    if after.value() > through.value():
        raise PreparedCronError[Zone.Error](CronEvalErrorKind.ReversedWindow)
    var result: PreparedOccurrenceBatch
    try:
        result = output.try_checkout()
    except error:
        raise PreparedCronError[Zone.Error](
            CronEvalErrorKind.Memory, memory_error=error^
        )
    _scan_into[False](
        result._lease.value(),
        cron,
        after,
        through,
        zone,
        transitions,
        budget,
        None,
    )
    return result^


def due_prepared[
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
    output: PreparedOccurrencePool,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrenceBatch:
    comptime assert (
        missed >= 0 and missed <= 2
    ), "invalid missed-occurrence policy"
    var result = occurrences_between_prepared(
        cron, after, now, zone, transitions, budget, output
    )
    _select_missed[Zone.Error](result._lease.value(), missed, now)
    return result^


def due_prepared[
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
    output: PreparedOccurrencePool,
) raises PreparedCronError[Zone.Error] -> PreparedOccurrenceBatch:
    var result = occurrences_between_prepared(
        cron, after, now, zone, transitions, budget, output
    )
    _select_missed[Zone.Error](result._lease.value(), missed._selection, now)
    return result^
