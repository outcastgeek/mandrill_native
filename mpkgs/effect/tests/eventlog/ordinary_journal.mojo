"""Ordinary journal cold provider requests and retained R-owned read pages."""
from std.testing import assert_equal, assert_true
from std.utils import Variant
from effect.eventlog.memory_journal_parts.ordinary import MemoryEventJournal
from effect.eventlog.memory_journal_parts.retention import (
    MemoryRetentionAuthority,
    ReplayRetention,
    RetentionError,
)
from effect.eventlog.compaction_provider import journal_compact_with_storage
from effect.eventlog.memory_journal_parts.types import (
    MemoryJournalCapacity,
    MemoryJournalError,
)
from effect.eventlog.provider import (
    HasEventJournal,
    JournalRequest,
    JournalResponse,
    journal_request_with_storage,
)
from effect.eventlog.types import (
    EventJournalId,
    AggregateId,
    EventId,
    EventGroupId,
    EventTag,
    EventVersion,
    EventEnvelope,
    RetentionConsumerId,
    EventInspection,
    JournalStream,
    JournalCursor,
    AppendDecision,
)
from effect.eventlog.journal import JournalReadOutcome, CompactionOutcome
from effect.core.computation import EffectConstruction, HasMemory
from effect.core.encoded import EncodedBytes
from effect.memory.storage import PreparedMemory, MemoryError
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.rpc.wire import _freeze
from effect.time.duration import UtcMillis


struct Domain(KeyDomain):
    comptime TAG = "ordinary-events"


@fieldwise_init
struct Env(HasEventJournal, HasMemory):
    comptime Journal = MemoryEventJournal
    var storage: PreparedMemory
    var journal: MemoryEventJournal

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def event_journal(ref self) -> ref[self] MemoryEventJournal:
        return self.journal


@fieldwise_init
struct ErrorValue(Movable):
    var source: Variant[MemoryJournalError, MemoryError]


def from_journal(var error: MemoryJournalError) -> ErrorValue:
    return ErrorValue(error)


def from_memory(error: MemoryError) -> ErrorValue:
    return ErrorValue(error.copy())


def call(
    construction: EffectConstruction[ErrorValue, Env],
    var request: JournalRequest,
    mut env: Env,
) raises -> JournalResponse:
    var program = journal_request_with_storage[ErrorValue, Env, from_journal](
        construction, request^
    )
    var result = program._unsafe_run_exit(env)
    try:
        return result^.take()
    except:
        raise Error("journal request failed")


def event(
    journal: EventJournalId,
    aggregate: AggregateId,
    id: EventId,
    group: EventGroupId,
    tag: EventTag,
    payload: EncodedBytes,
) raises -> EventEnvelope:
    return EventEnvelope(
        journal.try_clone(),
        aggregate.try_clone(),
        id.try_clone(),
        group.try_clone(),
        tag.try_clone(),
        EventVersion(1),
        payload.try_clone(),
        None,
        UtcMillis(0),
    )


def main() raises:
    var memory = PreparedMemory(1024, 65536)
    var journal = MemoryEventJournal.new(MemoryJournalCapacity(2, 3, 3), memory)
    var namespace = KeyNamespace[Domain]("ordinary-events", memory)
    var key = StableKey[Domain].new(namespace, UInt64(1), memory)
    var journal_id = EventJournalId.from_stable(key.try_clone())
    var aggregate = AggregateId.from_stable(key.try_clone())
    var id = EventId.from_stable(key^)
    var second_key = StableKey[Domain].new(namespace, UInt64(2), memory)
    var second_id = EventId.from_stable(second_key^)
    var group: EventGroupId
    var tag: EventTag
    var group_bytes = _freeze("group".as_bytes(), memory)
    var tag_bytes = _freeze("tag".as_bytes(), memory)
    try:
        group = EventGroupId.from_bytes(group_bytes^)
        tag = EventTag.from_bytes(tag_bytes^)
    except:
        raise Error("event identity")
    var payload = _freeze("payload".as_bytes(), memory)
    var different = _freeze("different".as_bytes(), memory)
    var stream = JournalStream(journal_id.try_clone(), aggregate.try_clone())
    var construction = EffectConstruction[ErrorValue, Env](
        memory.try_clone(), from_memory
    )
    var env = Env(memory.try_clone(), journal.try_clone())
    var cold = journal_request_with_storage[ErrorValue, Env, from_journal](
        construction,
        JournalRequest.append(
            event(journal_id, aggregate, id, group, tag, payload),
            JournalCursor(0),
        ),
    )
    assert_equal(journal.cursor(stream).value(), UInt64(0))
    var result = cold._unsafe_run_exit(env)
    var committed: JournalResponse
    try:
        committed = result^.take()
    except:
        raise Error("append")
    assert_equal(
        committed.receipt.value().decision.value().kind,
        AppendDecision.Committed,
    )
    var duplicate = call(
        construction,
        JournalRequest.append(
            event(journal_id, aggregate, id, group, tag, payload),
            JournalCursor(0),
        ),
        env,
    )
    assert_equal(
        duplicate.receipt.value().decision.value().kind,
        AppendDecision.Duplicate,
    )
    var conflict = call(
        construction,
        JournalRequest.append(
            event(journal_id, aggregate, id, group, tag, different),
            JournalCursor(1),
        ),
        env,
    )
    assert_equal(
        conflict.receipt.value().decision.value().kind,
        AppendDecision.ConflictingEventId,
    )
    var stale = call(
        construction,
        JournalRequest.append(
            event(journal_id, aggregate, second_id, group, tag, payload),
            JournalCursor(0),
        ),
        env,
    )
    assert_equal(
        stale.receipt.value().decision.value().kind, AppendDecision.StaleCursor
    )
    var old_page = call(
        construction,
        JournalRequest.read(
            stream.try_clone(), JournalCursor(0), 1, memory.try_clone()
        ),
        env,
    )
    assert_equal(old_page.page.value().kind, JournalReadOutcome.Complete)
    var second = call(
        construction,
        JournalRequest.append(
            event(journal_id, aggregate, second_id, group, tag, payload),
            JournalCursor(1),
        ),
        env,
    )
    assert_equal(
        second.receipt.value().decision.value().kind, AppendDecision.Committed
    )
    assert_equal(len(old_page.page.value().read.value().entries), 1)
    assert_equal(old_page.page.value().read.value().next.value(), UInt64(1))
    var page = call(
        construction,
        JournalRequest.read(
            stream.try_clone(), JournalCursor(0), 1, memory.try_clone()
        ),
        env,
    )
    assert_true(page.page.value().read.value().has_more)
    var ahead = call(
        construction,
        JournalRequest.read(
            stream.try_clone(), JournalCursor(3), 1, memory.try_clone()
        ),
        env,
    )
    assert_equal(ahead.page.value().kind, JournalReadOutcome.CursorAhead)
    assert_equal(ahead.page.value().boundary.value(), UInt64(2))
    var cursor_result = call(
        construction, JournalRequest.cursor(stream.try_clone()), env
    )
    assert_equal(cursor_result.cursor_value.value().value(), UInt64(2))
    var inspection = call(
        construction,
        JournalRequest.inspect(stream.try_clone(), id.try_clone()),
        env,
    )
    assert_equal(inspection.inspection.value().kind, EventInspection.Present)
    var authority = journal.retention_authority()
    var early = authority.permit(stream.try_clone(), JournalCursor(1))
    var denied = 0
    try:
        _ = journal.compact(early)
    except error:
        if error.isa[MemoryJournalError]():
            denied = error[MemoryJournalError].retention_error().value().kind()
    assert_equal(denied, RetentionError.MissingReplayPolicy)
    try:
        authority.replay_policy(
            stream.try_clone(), ReplayRetention.snapshot(JournalCursor(2))
        )
    except:
        raise Error("retention update")
    var consumer_key = StableKey[Domain].new(namespace, UInt64(3), memory)
    var consumer = RetentionConsumerId.from_stable(consumer_key^)
    try:
        authority.register(
            stream.try_clone(), consumer.try_clone(), JournalCursor(0)
        )
    except:
        raise Error("retention update")
    # Issued permits recheck newly registered consumers at compaction, not issuance.
    try:
        _ = journal.compact(early)
    except error:
        if error.isa[MemoryJournalError]():
            denied = error[MemoryJournalError].retention_error().value().kind()
    assert_equal(denied, RetentionError.ConsumerBehind)
    try:
        authority.register(
            stream.try_clone(), consumer.try_clone(), JournalCursor(1)
        )
    except:
        raise Error("retention update")
    var compact = journal_compact_with_storage[
        MemoryEventJournal, ErrorValue, Env, from_journal
    ](construction, authority.permit(stream.try_clone(), JournalCursor(1)))
    assert_equal(journal.cursor(stream).value(), UInt64(2))
    var compact_result = compact._unsafe_run_exit(env)
    var changed: CompactionOutcome
    try:
        changed = compact_result^.take()
    except:
        raise Error("compact")
    assert_true(changed.changed)
    assert_equal(changed.removed, 1)
    assert_equal(changed.first_available.value(), UInt64(2))
    assert_equal(len(old_page.page.value().read.value().entries), 1)
    assert_equal(
        old_page.page.value().read.value().entries.as_span()[0].sequence,
        UInt64(1),
    )
    var truncated = call(
        construction,
        JournalRequest.read(
            stream.try_clone(), JournalCursor(0), 1, memory.try_clone()
        ),
        env,
    )
    assert_equal(
        truncated.page.value().kind, JournalReadOutcome.HistoryTruncated
    )
    assert_equal(truncated.page.value().boundary.value(), UInt64(2))
    var compacted_id = call(
        construction,
        JournalRequest.append(
            event(journal_id, aggregate, id, group, tag, payload),
            JournalCursor(2),
        ),
        env,
    )
    assert_equal(
        compacted_id.receipt.value().decision.value().kind,
        AppendDecision.CompactedEventId,
    )
    var compacted_inspection = call(
        construction,
        JournalRequest.inspect(stream.try_clone(), id.try_clone()),
        env,
    )
    assert_equal(
        compacted_inspection.inspection.value().kind, EventInspection.Compacted
    )
    var unchanged: CompactionOutcome
    try:
        unchanged = journal.compact(early)
    except:
        raise Error("unchanged compact")
    assert_equal(unchanged.changed, False)
    var other = MemoryRetentionAuthority.new(memory)
    var foreign = other.permit(stream.try_clone(), JournalCursor(1))
    try:
        _ = journal.compact(foreign)
    except error:
        if error.isa[MemoryJournalError]():
            denied = error[MemoryJournalError].kind()
    assert_equal(denied, MemoryJournalError.WrongRetentionAuthority)
    try:
        authority.replay_policy(
            stream.try_clone(), ReplayRetention.discard_history()
        )
    except:
        raise Error("retention update")
    var beyond = authority.permit(stream.try_clone(), JournalCursor(3))
    try:
        _ = journal.compact(beyond)
    except error:
        if error.isa[MemoryJournalError]():
            denied = error[MemoryJournalError].kind()
    # Live consumers still take precedence over head checks.
    assert_equal(denied, MemoryJournalError.Retention)
    try:
        authority.register(
            stream.try_clone(), consumer.try_clone(), JournalCursor(3)
        )
    except:
        raise Error("retention update")
    try:
        _ = journal.compact(beyond)
    except error:
        if error.isa[MemoryJournalError]():
            denied = error[MemoryJournalError].kind()
    assert_equal(denied, MemoryJournalError.CompactionBeyondHead)
