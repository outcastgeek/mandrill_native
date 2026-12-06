"""Authoritative journal decisions, replay pages and live retention validation."""
from effect.eventlog.types import (
    EventJournalId,
    AggregateId,
    EventId,
    EventGroupId,
    EventTag,
    EventVersion,
    JournalCursor,
    JournalStream,
    EventEnvelope,
    AppendDecision,
    EventInspection,
    RetentionConsumerId,
    JournalError,
)
from effect.eventlog.group import (
    EventGroup,
    EventGroupError,
    EventDefinitionView,
)
from effect.eventlog.retention import (
    MemoryRetentionAuthority,
    ReplayRetention,
    RetentionError,
)
from effect.eventlog.memory_journal import PreparedMemoryEventJournal
from effect.eventlog.journal import JournalReadOutcome, validate_journal_read
from effect.eventlog.provider import (
    HasEventJournal,
    JournalRequest,
    JournalResponse,
    journal_call,
)
from effect.core.computation import HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import MemoryError
from effect.core.encoded import EncodedBytes
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    StableKey,
    KeySegments,
    KeySegmentRef,
)
from effect.encoding.bytes import (
    PreparedBytePool,
    ByteBuffer,
    SharedPreparedBytes,
)
from effect.memory.storage import PreparedMemory, Region, RegionKey
from effect.time.duration import UtcMillis
from std.sys import size_of
from std.testing import assert_equal, assert_true


struct Payloads:
    pass


struct Domain(KeyDomain):
    comptime TAG = "events"


comptime Authority = MemoryRetentionAuthority[2, 2]
comptime Journal = PreparedMemoryEventJournal[2, 2, 2, 2, 2]


@fieldwise_init
struct Env(HasEventJournal, HasMemory):
    comptime Journal = PreparedMemoryEventJournal[2, 2, 2, 2, 2]
    var storage: PreparedMemory
    var journal: Self.Journal

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def event_journal(ref self) -> ref[self] Self.Journal:
        return self.journal


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = JournalError

    def refusal(self, var reason: Refusal) -> JournalError:
        return JournalError(JournalError.MemoryRefused, reason.code)

    def interruption(self) -> JournalError:
        return JournalError(100)

    def provider_failure(self, reason: ProviderFailure) -> JournalError:
        return JournalError(101)

    def defect(self, var reason: Defect) -> JournalError:
        return JournalError(102)

    def finalization(
        self, var reason: Finalization[JournalError]
    ) -> JournalError:
        return JournalError(103)


def cursor_request(
    stream: JournalStream, mut env: Env
) -> Outcome[JournalRequest, JournalError]:
    try:
        return Outcome[JournalRequest, JournalError].success(
            JournalRequest.cursor(stream.try_clone())
        )
    except error:
        return Outcome[JournalRequest, JournalError].failure(
            JournalError.memory(error)
        )


@fieldwise_init
struct Definition(EventDefinitionView):
    var group_id: EventGroupId
    var event_tag: EventTag
    var event_version: EventVersion

    def group(ref self) -> ref[self] EventGroupId:
        return self.group_id

    def tag(ref self) -> ref[self] EventTag:
        return self.event_tag

    def version(self) -> EventVersion:
        return self.event_version


def bytes(
    pool: PreparedBytePool, controls: PreparedMemory, value: UInt8
) raises -> SharedPreparedBytes:
    var cell = pool.checkout()
    cell.append(value)
    return cell^.share(controls)


def key(
    namespace: KeyNamespace[Domain], value: UInt64, memory: PreparedMemory
) raises -> StableKey[Domain]:
    var parts = KeySegments[ImmStaticOrigin, 1](
        [KeySegmentRef[ImmStaticOrigin].number(value)]
    )
    return StableKey[Domain].new(namespace, parts, memory)


def envelope(
    journal: EventJournalId,
    aggregate: AggregateId,
    id: EventId,
    group: EventGroupId,
    tag: EventTag,
    payload: SharedPreparedBytes,
) raises -> EventEnvelope:
    return EventEnvelope(
        journal.try_clone(),
        aggregate.try_clone(),
        id.try_clone(),
        group.try_clone(),
        tag.try_clone(),
        EventVersion(1),
        EncodedBytes(payload.try_clone()),
        None,
        UtcMillis(0),
    )


def main() raises:
    var backing = PreparedMemory(8, 256)
    var controls = PreparedMemory(32, 16384)
    var slots = Region[Payloads](
        RegionKey[Payloads](), 8, size_of[ByteBuffer]()
    )
    var pool = PreparedBytePool(slots^, backing, controls, 128)
    var keys = PreparedMemory(32, 256)
    var namespace_text: Array[UInt8, 1] = [110]
    var namespace = KeyNamespace[Domain](Span(namespace_text).as_imm(), keys)
    var journal_id = EventJournalId.from_stable(key(namespace, 1, keys))
    var aggregate = AggregateId.from_stable(key(namespace, 2, keys))
    var id1 = EventId.from_stable(key(namespace, 3, keys))
    var id2 = EventId.from_stable(key(namespace, 4, keys))
    var id3 = EventId.from_stable(key(namespace, 5, keys))
    var id4 = EventId.from_stable(key(namespace, 8, keys))
    var consumer_a = RetentionConsumerId.from_stable(key(namespace, 6, keys))
    var consumer_b = RetentionConsumerId.from_stable(key(namespace, 7, keys))
    var group: EventGroupId
    var tag: EventTag
    var group_bytes = EncodedBytes(bytes(pool, controls, 103))
    var tag_bytes = EncodedBytes(bytes(pool, controls, 116))
    try:
        group = EventGroupId.from_bytes(group_bytes^)
        tag = EventTag.from_bytes(tag_bytes^)
    except:
        raise Error("valid event names refused")
    var p1 = bytes(pool, controls, 11)
    var p2 = bytes(pool, controls, 12)
    var p3 = bytes(pool, controls, 13)
    var definition = Definition(
        group.try_clone(), tag.try_clone(), EventVersion(1)
    )
    var registered: EventGroup[2]
    var registry_id = group.try_clone()
    try:
        registered = EventGroup[2].from_event(registry_id^, definition)
    except:
        raise Error("group registration failed")
    assert_equal(registered.contains(group, tag, EventVersion(1)), True)
    var duplicate_tag = False
    try:
        registered.register(definition)
    except error:
        duplicate_tag = error.code == EventGroupError.DuplicateTag
    assert_equal(duplicate_tag, True)
    var authority = Authority.prepare(controls)
    var journal = Journal.prepare(controls, authority.try_clone())
    var stream = JournalStream(journal_id.try_clone(), aggregate.try_clone())
    var first = journal.append(
        envelope(journal_id, aggregate, id1, group, tag, p1), JournalCursor(0)
    )
    assert_equal(first.kind, AppendDecision.Committed)
    assert_equal(first.entry.value().sequence, UInt64(1))
    _ = first^
    var duplicate = journal.append(
        envelope(journal_id, aggregate, id1, group, tag, p1), JournalCursor(0)
    )
    assert_equal(duplicate.kind, AppendDecision.Duplicate)
    _ = duplicate^
    var conflict = journal.append(
        envelope(journal_id, aggregate, id1, group, tag, p2), JournalCursor(1)
    )
    assert_equal(conflict.kind, AppendDecision.ConflictingEventId)
    var stale = journal.append(
        envelope(journal_id, aggregate, id2, group, tag, p2), JournalCursor(0)
    )
    assert_equal(stale.kind, AppendDecision.StaleCursor)
    assert_equal(stale.actual.value(), UInt64(1))
    var second = journal.append(
        envelope(journal_id, aggregate, id2, group, tag, p2), JournalCursor(1)
    )
    assert_equal(second.entry.value().sequence, UInt64(2))
    _ = second^
    var third_event = envelope(journal_id, aggregate, id3, group, tag, p3)
    var full = 0
    try:
        _ = journal.append(third_event^, JournalCursor(2))
    except error:
        full = error.code
    assert_equal(full, JournalError.EntryCapacity)
    var pages = PreparedMemory(4, 8192)
    var old_page = journal.read(stream, JournalCursor(0), 1, pages)
    assert_equal(old_page.kind, JournalReadOutcome.Complete)
    validate_journal_read(old_page.read.value(), stream, JournalCursor(0), 1)
    assert_equal(old_page.read.value().has_more, True)
    var ahead = journal.read(stream, JournalCursor(3), 1, pages)
    assert_equal(ahead.kind, JournalReadOutcome.CursorAhead)
    assert_equal(ahead.boundary.value(), UInt64(2))
    var initial_permit = authority.permit(stream.try_clone(), JournalCursor(1))
    var denied = 0
    try:
        _ = journal.compact(initial_permit)
    except error:
        denied = error.detail
    assert_equal(denied, RetentionError.MissingReplayPolicy)
    authority.replay_policy(
        stream.try_clone(),
        ReplayRetention(ReplayRetention.Snapshot, JournalCursor(2)),
    )
    authority.register(
        stream.try_clone(), consumer_a.try_clone(), JournalCursor(1)
    )
    # A permit is not a snapshot of permission: newly registered lagging
    # consumers still block it at the actual compaction linearization point.
    authority.register(
        stream.try_clone(), consumer_b.try_clone(), JournalCursor(0)
    )
    try:
        _ = journal.compact(initial_permit)
    except error:
        denied = error.detail
    assert_equal(denied, RetentionError.ConsumerBehind)
    authority.register(
        stream.try_clone(), consumer_b.try_clone(), JournalCursor(1)
    )
    var compacted = journal.compact(initial_permit)
    assert_equal(compacted.removed, 1)
    assert_equal(compacted.first_available.value(), UInt64(2))
    _ = initial_permit^
    assert_equal(
        old_page.read.value().entries.get(0).event.payload.as_span()[0],
        UInt8(11),
    )
    var inspected = journal.inspect(stream, id1)
    assert_equal(inspected.kind, EventInspection.Compacted)
    var truncated = journal.read(stream, JournalCursor(0), 1, pages)
    assert_equal(truncated.kind, JournalReadOutcome.HistoryTruncated)
    assert_equal(truncated.boundary.value(), UInt64(2))
    var compacted_duplicate = journal.append(
        envelope(journal_id, aggregate, id1, group, tag, p1), JournalCursor(2)
    )
    assert_equal(compacted_duplicate.kind, AppendDecision.CompactedEventId)
    var third = journal.append(
        envelope(journal_id, aggregate, id3, group, tag, p3), JournalCursor(2)
    )
    assert_equal(third.entry.value().sequence, UInt64(3))
    _ = third^
    var replay = journal.read(stream, JournalCursor(1), 2, pages)
    validate_journal_read(replay.read.value(), stream, JournalCursor(1), 2)
    assert_equal(replay.read.value().entries.get(0).sequence, UInt64(2))
    assert_equal(replay.read.value().entries.get(1).sequence, UInt64(3))
    var foreign = Authority.prepare(controls)
    var wrong = foreign.permit(stream.try_clone(), JournalCursor(2))
    var wrong_code = 0
    try:
        _ = journal.compact(wrong)
    except error:
        wrong_code = error.code
    assert_equal(wrong_code, JournalError.WrongRetentionAuthority)
    _ = wrong^
    _ = foreign^
    authority.register(
        stream.try_clone(), consumer_a.try_clone(), JournalCursor(2)
    )
    authority.register(
        stream.try_clone(), consumer_b.try_clone(), JournalCursor(2)
    )
    var second_permit = authority.permit(stream.try_clone(), JournalCursor(2))
    assert_equal(journal.compact(second_permit).removed, 1)
    _ = second_permit^
    var fourth = journal.append(
        envelope(journal_id, aggregate, id4, group, tag, p3), JournalCursor(3)
    )
    assert_equal(fourth.entry.value().sequence, UInt64(4))
    _ = fourth^
    authority.replay_policy(
        stream.try_clone(),
        ReplayRetention(ReplayRetention.Snapshot, JournalCursor(3)),
    )
    authority.register(
        stream.try_clone(), consumer_a.try_clone(), JournalCursor(3)
    )
    authority.register(
        stream.try_clone(), consumer_b.try_clone(), JournalCursor(3)
    )
    var third_permit = authority.permit(stream.try_clone(), JournalCursor(3))
    var tombstone_full = 0
    try:
        _ = journal.compact(third_permit)
    except error:
        tombstone_full = error.code
    assert_equal(tombstone_full, JournalError.TombstoneCapacity)
    _ = third_permit^
    assert_equal(journal.cursor(stream).value(), UInt64(4))
    var runtime = PreparedMemory(12, 8192)
    var construction = PreparedMemory(4, 4096)
    var env = Env(runtime.try_clone(), journal.try_clone())
    var query = journal_call[
        JournalStream, Env, cursor_request, JournalError.memory
    ](stream.try_clone(), construction)
    var result = query.run(env, Policy())
    var response = result^.take()
    assert_equal(response.cursor_value.value().value(), UInt64(4))
    _ = response^
    _ = query^
    _ = env^
    assert_equal(runtime.usage().active, 0)
    assert_equal(construction.usage().active, 0)
    _ = journal^
    _ = authority^
    _ = stream^
    _ = definition^
    _ = registered^
    _ = group^
    _ = tag^
    _ = p1^
    _ = p2^
    _ = p3^
    _ = journal_id^
    _ = aggregate^
    _ = id1^
    _ = id2^
    _ = id3^
    _ = id4^
    _ = consumer_a^
    _ = consumer_b^
    _ = namespace^
    pool.close()
    _ = pool^
    # Leased pages retain exact original bytes after compaction/provider close.
    assert_equal(
        old_page.read.value().entries.get(0).event.payload.as_span()[0],
        UInt8(11),
    )
    _ = old_page^
    _ = replay^
    assert_equal(pages.usage().active, 0)
    assert_equal(backing.usage().active, 0)
    assert_equal(controls.usage().active, 0)
    assert_equal(keys.usage().active, 0)
