"""Prepared replay uses two separate state loans and retains physical outputs."""
from std.atomic import Atomic
from std.testing import assert_true, assert_equal
from effect.eventlog.prepared_projection import (
    PreparedProjection,
    PreparedProjectionFold,
    PreparedProjectionAdvance,
)
from effect.eventlog.projection import ProjectionAccepted
from effect.eventlog.memory_projection_store.prepared import (
    PreparedMemoryProjectionStore,
    PreparedProjectionCapacity,
    PreparedProjectionReservation,
)
from effect.eventlog.projection_store import ProjectionKey, ProjectionVersion
from effect.eventlog.memory_journal_parts.prepared import (
    PreparedMemoryEventJournal,
    PreparedMemoryJournalCapacity,
    PreparedEventHeader,
    PreparedAppendDecision,
    PreparedJournalEntry,
    PreparedJournalReadOutcome,
    PreparedJournalRead,
)
from effect.eventlog.memory_journal_parts.types import MemoryJournalCapacity
from effect.eventlog.types import (
    EventJournalId,
    AggregateId,
    EventId,
    EventGroupId,
    EventTag,
    EventVersion,
    EventOutcomeKind,
    ProjectionId,
    JournalCursor,
    JournalStream,
    JournalReadLimit,
)
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    Partition,
    RegionKey,
    SharedSlot,
)
from effect.memory.buffer import PreparedValues
from effect.core.outcome import Outcome
from effect.rpc.wire import _freeze
from effect.time.duration import UtcMillis


struct Domain(KeyDomain):
    comptime TAG = "prepared-projection-advance"


struct Controls:
    pass


@fieldwise_init
struct FoldError(Movable):
    var code: Int
    var memory: Optional[MemoryError]

    @staticmethod
    def invalid(code: Int) -> Self:
        return Self(code, None)

    @staticmethod
    def backing(error: MemoryError) -> Self:
        return Self(0, Optional[MemoryError](value=error.copy()))


@fieldwise_init
struct Counts(Movable):
    var initial: Atomic[Int]
    var fold: Atomic[Int]


@fieldwise_init
struct Initial(
    Movable,
    def(mut PreparedProjectionReservation) -> Outcome[NoneType, FoldError],
):
    var counts: SharedSlot[Counts]

    def __call__(
        self, mut output: PreparedProjectionReservation
    ) -> Outcome[NoneType, FoldError]:
        _ = self.counts._unsafe_mut_pointer()[].initial.fetch_add(1)
        var byte = UInt8(0)
        try:
            output.extend_from_slice(
                Span(unsafe_ptr=Pointer(to=byte), length=1)
            )
        except error:
            return .failure(FoldError.backing(error))
        return .success(None)


@fieldwise_init
struct Fold(PreparedProjectionFold):
    comptime Error = FoldError
    var counts: SharedSlot[Counts]

    def fold[
        origin: ImmOrigin
    ](
        self,
        state: Span[mut=False, UInt8, origin],
        entry: PreparedJournalEntry,
        mut output: PreparedProjectionReservation,
    ) -> Outcome[NoneType, FoldError]:
        if (
            len(state) != 1
            or len(entry.payload.as_span()) != 1
            or not entry.outcome
        ):
            return .failure(FoldError.invalid(1))
        ref outcome = entry.outcome.value()
        if (
            not outcome.kind.is_succeeded()
            or len(outcome.payload.as_span()) != 1
        ):
            return .failure(FoldError.invalid(2))
        # Both buffers are genuinely occupied while this borrowed page is live.
        if Int(state.unsafe_ptr()) == Int(output.as_slice().unsafe_ptr()):
            return .failure(FoldError.invalid(3))
        var sum = UInt8(
            Int(state[0])
            + Int(entry.payload.as_span()[0])
            + Int(outcome.payload.as_span()[0])
        )
        try:
            output.extend_from_slice(Span(unsafe_ptr=Pointer(to=sum), length=1))
        except error:
            return .failure(FoldError.backing(error))
        _ = self.counts._unsafe_mut_pointer()[].fold.fetch_add(1)
        return .success(None)


def main() raises:
    var plan = MemoryPlan(8 * 1024 * 1024)
    var region = plan.partition(Partition[Controls](128, 32768))
    var controls = region.select(RegionKey[Controls]()).try_clone()
    var namespace = KeyNamespace[Domain]("projection", controls)
    var key = StableKey[Domain].new(namespace, UInt64(1), controls)
    var journal_id = EventJournalId.from_stable(key.try_clone())
    var aggregate = AggregateId.from_stable(key.try_clone())
    var event = EventId.from_stable(key.try_clone())
    var projection_id = ProjectionId.from_stable(key^)
    var group_bytes = _freeze("count".as_bytes(), controls)
    var tag_bytes = _freeze("added".as_bytes(), controls)
    var group: EventGroupId
    var tag: EventTag
    try:
        group = EventGroupId.from_bytes(group_bytes^)
    except:
        raise Error("group")
    try:
        tag = EventTag.from_bytes(tag_bytes^)
    except:
        raise Error("tag")
    var event_version: EventVersion
    try:
        event_version = EventVersion(1)
    except:
        raise Error("event version")
    var projection_version: ProjectionVersion
    try:
        projection_version = ProjectionVersion(1)
    except:
        raise Error("projection version")
    var stream = JournalStream(journal_id.try_clone(), aggregate.try_clone())
    var header = PreparedEventHeader(
        journal_id^,
        aggregate^,
        event^,
        group.try_clone(),
        tag.try_clone(),
        event_version,
        UtcMillis(1),
    )
    var journal_capacity = PreparedMemoryJournalCapacity(
        MemoryJournalCapacity(1, 2, 2), 4, 16, 256, 1, 2
    )
    var journal = PreparedMemoryEventJournal.prepare(
        plan, controls, journal_capacity
    )
    var writer: type_of(journal.reserve_append(True))
    try:
        writer = journal.reserve_append(True)
    except:
        raise Error("reserve event and outcome")
    var payload = UInt8(3)
    var terminal = UInt8(7)
    writer.extend_payload(Span(unsafe_ptr=Pointer(to=payload), length=1))
    writer.extend_outcome(Span(unsafe_ptr=Pointer(to=terminal), length=1))
    var appended: PreparedAppendDecision
    try:
        appended = journal.append_prepared(
            header^, JournalCursor(0), writer^, EventOutcomeKind.Succeeded
        )
    except:
        raise Error("append")
    assert_true(appended.is_committed())
    _ = appended^
    var store_capacity = PreparedProjectionCapacity(1, 2, 16, 1024)
    var store = PreparedMemoryProjectionStore[1].prepare(
        plan, store_capacity, controls
    )
    # Exercise the exact two scratch cells rather than a logical buffer count.
    var first = store.reserve_snapshot()
    var second = store.reserve_snapshot()
    assert_equal(first.capacity(), 16)
    assert_equal(second.capacity(), 16)
    assert_true(
        Int(first.as_slice().unsafe_ptr())
        != Int(second.as_slice().unsafe_ptr())
    )
    _ = first^
    _ = second^
    var accepted = PreparedValues[ProjectionAccepted](controls, 1)
    accepted.append(ProjectionAccepted(group^, tag^, event_version))
    var counts = (
        controls.reserve[Counts]()
        .initialize(Counts(Atomic(0), Atomic(0)))
        .share()
    )
    var projection = PreparedProjection[FoldError].new(
        ProjectionKey(projection_id^, stream.try_clone()),
        projection_version,
        accepted^,
        Initial(counts.try_clone()),
        Fold(counts.try_clone()),
        controls,
    )
    var retained_journal = journal.try_clone()
    _ = journal^
    _ = controls^
    _ = region^
    _ = plan^
    var limit: JournalReadLimit
    try:
        limit = JournalReadLimit(2)
    except:
        raise Error("limit")
    var advanced: PreparedProjectionAdvance
    try:
        advanced = projection.advance(retained_journal, store, limit)
    except:
        raise Error("advance")
    assert_true(advanced.is_advanced())
    assert_true(not advanced.has_more())
    var checkpoint: UInt64
    var state: UInt8
    try:
        checkpoint = advanced.advanced_snapshot().checkpoint.value()
        state = advanced.advanced_snapshot().state.as_span()[0]
    except:
        raise Error("advanced snapshot")
    assert_equal(checkpoint, UInt64(1))
    assert_equal(state, UInt8(10))
    assert_equal(counts.value().initial.load(), 1)
    assert_equal(counts.value().fold.load(), 1)
    # The single page loan returned before advance exposed its result.
    var read: PreparedJournalReadOutcome
    try:
        read = retained_journal.read_prepared(stream, JournalCursor(0), 2)
    except:
        raise Error("returned journal page")
    var page: PreparedJournalRead
    try:
        page = read^.take_page()
    except:
        raise Error("page")
    assert_equal(len(page), 1)
    var current: PreparedProjectionAdvance
    _ = page^
    try:
        current = projection.advance(retained_journal, store, limit)
    except:
        raise Error("current")
    assert_true(current.is_current())
    assert_equal(counts.value().initial.load(), 1)
    assert_equal(counts.value().fold.load(), 1)
    # Page and state publications keep the same physical owners after handles drop.
    try:
        read = retained_journal.read_prepared(stream, JournalCursor(0), 2)
    except:
        raise Error("retained read")
    try:
        page = read^.take_page()
    except:
        raise Error("retained page")
    _ = projection^
    _ = store^
    _ = retained_journal^
    assert_equal(page.entries()[0].payload.as_span()[0], UInt8(3))
    assert_equal(
        page.entries()[0].outcome.value().payload.as_span()[0], UInt8(7)
    )
    try:
        checkpoint = current.current_snapshot().checkpoint.value()
        state = current.current_snapshot().state.as_span()[0]
    except:
        raise Error("retained current snapshot")
    assert_equal(checkpoint, UInt64(1))
    assert_equal(state, UInt8(10))
    try:
        state = advanced.advanced_snapshot().state.as_span()[0]
    except:
        raise Error("retained advanced snapshot")
    assert_equal(state, UInt8(10))
