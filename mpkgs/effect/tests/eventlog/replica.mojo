"""Replica validation and exact cursor CAS with the real journal authority."""
from effect.eventlog.event_log_remote import (
    ReplicaLimit,
    ReplicaBatch,
    ReplicaBatchError,
    ReplicaImportPermit,
    ReplicaExport,
    ReplicaExportError,
    EventReplicator,
)
from effect.eventlog.replica_cursor import (
    MemoryReplicaCursorStore,
    ReplicaCursorKey,
    ReplicaCursorAdvance,
    MemoryReplicaCursorError,
    HasReplicaCursorStore,
)
from effect.eventlog.provider import HasEventJournal
from effect.eventlog.event_log_remote import (
    ReplicaSync,
    ReplicaSyncError,
    ReplicaImport,
    ReplicaImportError,
    ReplicaConflict,
    ReplicaConflictHandler,
    HasReplicaConflictHandler,
)
from std.utils import Variant
from effect.eventlog.types import (
    ReplicaId,
    EventJournalId,
    AggregateId,
    JournalStream,
    JournalCursor,
    JournalEntry,
    JournalError,
    EventId,
    EventGroupId,
    EventTag,
)
from effect.core.computation import EffectConstruction, HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.runtime.poll import PendingOperation, RunContext
from effect.core.computation import Exit
from effect.core.outcome import FailureReason
from effect.core.defect import LibraryDefect
from std.atomic import Atomic
from effect.memory.buffer import PreparedValues
from effect.data.primary_key import KeyNamespace
from journal import (
    Domain,
    key,
    Env as BaseEnv,
    Authority,
    Journal,
    Payloads,
    bytes,
    envelope,
)
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.core.encoded import EncodedBytes
from effect.memory.storage import Region, RegionKey
from std.sys import size_of
from std.testing import assert_true, assert_equal


struct ConflictStats(Movable, UnsafeAuditedCapture):
    var calls: Atomic[Int]
    var entries: Atomic[Int]

    def __init__(out self):
        self.calls = Atomic[Int](0)
        self.entries = Atomic[Int](0)

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct Handle(PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var result: Optional[Exit[NoneType, Int]]

    @staticmethod
    def audit_capture():
        pass

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Int]]:
        if self.result:
            return self.result.take()
        return None

    def settle_driver_loss_outcome(mut self) -> Exit[NoneType, Int]:
        if self.result:
            return self.result.take()
        return .failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        return self.driver_lost()


@fieldwise_init
struct Handler(ReplicaConflictHandler, UnsafeAuditedCapture):
    comptime Error = Int
    comptime Handle = Handle
    var stats: SharedSlot[ConflictStats]

    @staticmethod
    def audit_capture():
        require_owned_capture[ConflictStats]()

    def handle(
        self,
        var batch: ReplicaBatch,
        var conflict: ReplicaConflict,
        controls: PreparedMemory,
    ) raises MemoryError -> Self.Handle:
        var pointer = self.stats._unsafe_mut_pointer()
        _ = pointer[].calls.fetch_add(1)
        pointer[].entries.store(len(batch.entries()))
        return Self.Handle(Exit[NoneType, Int].success(None))


@fieldwise_init
struct HandlerPolicy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return 100

    def interruption(self) -> Int:
        return 101

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return 102

    def defect(self, var reason: Defect) -> Int:
        return 103

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return 104


@fieldwise_init
struct Env(
    HasEventJournal, HasMemory, HasReplicaConflictHandler, HasReplicaCursorStore
):
    comptime Handler = Handler
    comptime Journal = BaseEnv.Journal
    comptime Store = MemoryReplicaCursorStore
    var storage: PreparedMemory
    var journal: Self.Journal
    var cursors: Self.Store
    var handler: Self.Handler

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def event_journal(ref self) -> ref[self] Self.Journal:
        return self.journal

    def replica_cursor_store(ref self) -> ref[self] Self.Store:
        return self.cursors

    def replica_conflict_handler(ref self) -> ref[self] Self.Handler:
        return self.handler


comptime SyncError = ReplicaSyncError[JournalError, MemoryReplicaCursorError]


@fieldwise_init
struct SyncFailure(Movable):
    var arm: Variant[SyncError, MemoryError, Int]

    def take_sync(deinit self) -> Optional[SyncError]:
        if self.arm.isa[SyncError]():
            return self.arm^.unwrap[SyncError]()
        return None


def sync_error(var error: SyncError) -> SyncFailure:
    return SyncFailure(error^)


def import_error(var error: ReplicaImportError[JournalError]) -> SyncFailure:
    return sync_error(.import_error(error^))


def sync_memory(error: MemoryError) -> SyncFailure:
    return SyncFailure(error.copy())


@fieldwise_init
struct SyncPolicy(FailurePolicy):
    comptime E = SyncFailure

    def refusal(self, var reason: Refusal) -> Self.E:
        return SyncFailure(100)

    def interruption(self) -> Self.E:
        return SyncFailure(101)

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return SyncFailure(102)

    def defect(self, var reason: Defect) -> Self.E:
        return SyncFailure(103)

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return SyncFailure(104)


comptime ExportError = ReplicaExportError[JournalError]


def capacity(error: MemoryError) -> ExportError:
    return .journal(JournalError.memory(error.copy()))


@fieldwise_init
struct ExportPolicy(FailurePolicy):
    comptime E = ExportError

    def refusal(self, var reason: Refusal) -> Self.E:
        return .journal(JournalError(100))

    def interruption(self) -> Self.E:
        return .journal(JournalError(101))

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return .journal(JournalError(102))

    def defect(self, var reason: Defect) -> Self.E:
        return .journal(JournalError(103))

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return .journal(JournalError(104))


def authorize(
    source: ReplicaId, stream: JournalStream
) -> Outcome[NoneType, Int]:
    return .success(None)


def decision(
    var value: Outcome[ReplicaCursorAdvance, MemoryReplicaCursorError]
) raises -> ReplicaCursorAdvance:
    try:
        return value^.take()
    except:
        raise Error("cursor unexpectedly refused")


def main() raises:
    var memory = PreparedMemory(256, 65536)
    var ids = PreparedMemory(64, 256)
    var text: Array[UInt8, 1] = [110]
    var namespace = KeyNamespace[Domain](Span(text).as_imm(), ids)
    var source = ReplicaId.from_stable(key(namespace, 9, ids))
    var stream = JournalStream(
        EventJournalId.from_stable(key(namespace, 1, ids)),
        AggregateId.from_stable(key(namespace, 2, ids)),
    )
    var checkpoint = ReplicaCursorKey(source.try_clone(), stream.try_clone())
    var store = MemoryReplicaCursorStore.new(ReplicaLimit(1), memory)
    assert_equal(store.load_now(checkpoint).value(), 0)
    var first = store.advance_now(
        checkpoint, JournalCursor(0), JournalCursor(1)
    )
    assert_true(decision(first^).is_advanced())
    var alias = store.try_clone()
    var repeated = alias.advance_now(
        checkpoint, JournalCursor(0), JournalCursor(1)
    )
    assert_true(decision(repeated^).is_already_advanced())
    var conflict = store.advance_now(
        checkpoint, JournalCursor(0), JournalCursor(2)
    )
    assert_true(decision(conflict^).is_conflict())
    var regression = store.advance_now(
        checkpoint, JournalCursor(2), JournalCursor(1)
    )
    assert_true(regression.is_failure())
    var entries = (
        memory.reserve[PreparedValues[JournalEntry]]()
        .initialize(PreparedValues[JournalEntry]())
        .share()
    )
    var batch_source = source.try_clone()
    var batch_stream = stream.try_clone()
    var batch_limit = ReplicaLimit(2)
    var batch: ReplicaBatch
    try:
        batch = ReplicaBatch.new(
            batch_source^,
            batch_stream^,
            JournalCursor(0),
            entries^,
            batch_limit,
        )
    except:
        raise Error("valid empty batch refused")
    var permitted = ReplicaImportPermit.authorize[Int](
        source.try_clone(), stream.try_clone(), authorize
    )
    var permit: ReplicaImportPermit
    try:
        permit = permitted^.take()
    except:
        raise Error("authorization refused")
    assert_true(permit.accepts(batch))
    var clone = batch.try_clone()
    assert_equal(len(clone.entries()), 0)
    var retention = Authority.prepare(memory)
    var journal = Journal.prepare(memory, retention^)
    var payload_memory = PreparedMemory(8, 256)
    var region = Region[Payloads](
        RegionKey[Payloads](), 8, size_of[ByteBuffer]()
    )
    var pool = PreparedBytePool(region^, payload_memory, memory, 128)
    var group: EventGroupId
    var tag: EventTag
    var group_bytes = EncodedBytes(bytes(pool, memory, 103))
    var tag_bytes = EncodedBytes(bytes(pool, memory, 116))
    try:
        group = EventGroupId.from_bytes(group_bytes^)
        tag = EventTag.from_bytes(tag_bytes^)
    except:
        raise Error("event metadata refused")
    var event = envelope(
        stream.journal,
        stream.aggregate,
        EventId.from_stable(key(namespace, 3, ids)),
        group,
        tag,
        bytes(pool, memory, 11),
    )
    try:
        _ = journal.append(event^, JournalCursor(0))
    except:
        raise Error("source append refused")
    var stats = (
        memory.reserve[ConflictStats]().initialize(ConflictStats()).share()
    )
    var env = Env(
        memory.try_clone(),
        journal^,
        store.try_clone(),
        Handler(stats.try_clone()),
    )
    var construction = EffectConstruction[ExportError, Env](
        memory.try_clone(), capacity
    )
    var exported = EventReplicator.export[Env](
        construction, source^, stream^, JournalCursor(0), ReplicaLimit(2)
    )
    var result = exported.run(env, ExportPolicy())
    var value: ReplicaExport
    try:
        value = result^.take()
    except:
        raise Error("export failed")
    assert_true(value.is_batch())
    assert_true(not value.has_more())
    var exported_optional = value^.take_batch()
    var exported_batch = exported_optional.take()
    assert_equal(len(exported_batch.entries()), 1)
    assert_equal(exported_batch.entries()._unsafe_at(0).sequence, 1)
    assert_true(
        exported_batch.entries()._unsafe_at(0).event.id
        == EventId.from_stable(key(namespace, 3, ids))
    )
    var destination_retention = Authority.prepare(memory)
    var destination = Journal.prepare(memory, destination_retention^)
    var destination_cursors = MemoryReplicaCursorStore.new(
        ReplicaLimit(2), memory
    )
    var receiving = Env(
        memory.try_clone(),
        destination^,
        destination_cursors^,
        Handler(stats.try_clone()),
    )
    var sync_construction = EffectConstruction[SyncFailure, Env](
        memory.try_clone(), sync_memory
    )
    var import_permit: ReplicaImportPermit
    var permit_result = ReplicaImportPermit.authorize[Int](
        exported_batch.source().try_clone(),
        exported_batch.stream().try_clone(),
        authorize,
    )
    try:
        import_permit = permit_result^.take()
    except:
        raise Error("import authorization refused")
    var foreign_source = ReplicaId.from_stable(key(namespace, 19, ids))
    var wrong_permit_result = ReplicaImportPermit.authorize[Int](
        foreign_source^, exported_batch.stream().try_clone(), authorize
    )
    var wrong_permit: ReplicaImportPermit
    try:
        wrong_permit = wrong_permit_result^.take()
    except:
        raise Error("foreign permit construction failed")
    var unauthorized = EventReplicator.import_and_ack_mapped[
        Env, SyncFailure, sync_error
    ](sync_construction, exported_batch.try_clone(), wrong_permit^)
    var rejected = unauthorized.run(receiving, SyncPolicy())
    assert_true(rejected.is_failure())
    var rejected_error: Optional[SyncFailure] = None
    try:
        _ = rejected^.take()
    except error:
        rejected_error = error^
    var rejected_owned = rejected_error.take()
    var rejected_source = rejected_owned^.take_sync()
    assert_true(Bool(rejected_source))
    var source_owned = rejected_source.take()
    var rejection = source_owned^.take_import()
    assert_true(rejection.value().is_unauthorized())
    assert_equal(receiving.cursors.load_now(checkpoint).value(), 0)
    var offered = exported_batch.try_clone()
    var dedup_batch = exported_batch.try_clone()
    var dedup_permit = import_permit.try_clone()
    var replay_batch = exported_batch.try_clone()
    var replay_permit = import_permit.try_clone()
    var import_program = EventReplicator.import_and_ack_mapped[
        Env, SyncFailure, sync_error
    ](sync_construction, exported_batch^, import_permit^)
    var imported_result = import_program.run(receiving, SyncPolicy())
    var imported: ReplicaSync
    try:
        imported = imported_result^.take()
    except:
        raise Error("import failed")
    assert_true(imported.is_applied())
    var import_position = imported.applied_result()
    assert_equal(import_position.value()[0].value(), 1)
    assert_equal(import_position.value()[1], 1)
    assert_equal(receiving.cursors.load_now(checkpoint).value(), 1)
    var repeat = EventReplicator.import_and_ack_mapped[
        Env, SyncFailure, sync_error
    ](sync_construction, replay_batch^, replay_permit^)
    var repeated_result = repeat.run(receiving, SyncPolicy())
    var repeated_import: ReplicaSync
    try:
        repeated_import = repeated_result^.take()
    except:
        raise Error("acknowledged retry failed")
    assert_true(repeated_import.is_applied())
    var repeated_position = repeated_import.applied_result()
    assert_equal(repeated_position.value()[1], 0)
    var deduplicated = EventReplicator.import_mapped[
        Env, SyncFailure, import_error
    ](sync_construction, dedup_batch^, dedup_permit)
    var dedup_result = deduplicated.run(receiving, SyncPolicy())
    var dedup_import: ReplicaImport
    try:
        dedup_import = dedup_result^.take()
    except:
        raise Error("journal duplicate retry failed")
    assert_true(dedup_import.is_applied())
    var dedup_position = dedup_import.applied_result()
    assert_equal(dedup_position.value()[1], 1)
    assert_equal(receiving.cursors.load_now(checkpoint).value(), 1)
    var observed = ReplicaImport.gap(JournalCursor(2), JournalCursor(1))
    var reported_conflict = observed.conflict()
    assert_true(Bool(reported_conflict))
    assert_true(reported_conflict.value().is_gap())
    var handled = EventReplicator.handle_conflict[Env](
        offered^, reported_conflict.take(), memory
    )
    var handled_result = handled.run(receiving, HandlerPolicy())
    assert_true(handled_result.is_success())
    assert_equal(stats.value().calls.load(), 1)
    assert_equal(stats.value().entries.load(), 1)
    assert_equal(receiving.cursors.load_now(checkpoint).value(), 1)
