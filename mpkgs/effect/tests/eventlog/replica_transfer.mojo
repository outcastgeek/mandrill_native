"""Real journal export through a supplied batch codec and provider boundary."""
from std.testing import assert_true
from effect.eventlog.replica_transfer import (
    ProtectedReplicaTransfer,
    ProtectedReplicaExport,
    ProtectedReplicaExportError,
    ProtectedReplicaImportError,
)
from effect.eventlog.replica_protection import (
    ReplicaSessionId,
    ProtectionMetadata,
    HasReplicaProtection,
    replica_bytes,
)
from effect.eventlog.event_log_remote import ReplicaBatch, ReplicaLimit
from effect.eventlog.replica_cursor import (
    HasReplicaCursorStore,
    MemoryReplicaCursorStore,
    MemoryReplicaCursorError,
)
from effect.eventlog.provider import HasEventJournal
from effect.eventlog.types import (
    ReplicaId,
    JournalStream,
    JournalCursor,
    JournalEntry,
    EventJournalId,
    AggregateId,
    JournalError,
)
from effect.core.computation import EffectConstruction, HasMemory
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryError
from effect.memory.buffer import PreparedValues
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.json import JsonValue, JsonParser
from effect.schema.context import (
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.issue import SchemaIssue
from effect.schema.strings import SchemaString
from effect.data.primary_key import KeyNamespace
from journal import Domain, key, Authority, Journal
from replica_protection import Protection, ProviderError


@fieldwise_init
struct Encode(Movable, def(ReplicaBatch) -> Outcome[JsonValue, SchemaIssue]):
    var controls: PreparedMemory

    def __call__(self, batch: ReplicaBatch) -> Outcome[JsonValue, SchemaIssue]:
        var parser: JsonParser
        try:
            parser = JsonParser(self.controls)
        except error:
            return .failure(SchemaIssue.backing(error))
        try:
            return .success(parser.parse_unconfigured("null".as_bytes()))
        except issue:
            return .failure(issue^)


@fieldwise_init
struct Decode(Movable, def(JsonValue) -> Outcome[ReplicaBatch, SchemaIssue]):
    var batch: ReplicaBatch

    def __call__(self, value: JsonValue) -> Outcome[ReplicaBatch, SchemaIssue]:
        try:
            return .success(self.batch.try_clone())
        except error:
            return .failure(SchemaIssue.backing(error))


@fieldwise_init
struct Environment(
    HasEventJournal, HasMemory, HasReplicaCursorStore, HasReplicaProtection
):
    comptime Store = MemoryReplicaCursorStore
    comptime Journal = Journal
    comptime Protection = Protection
    var cursor: MemoryReplicaCursorStore
    var controls: PreparedMemory
    var journal: Self.Journal
    var protection: Self.Protection

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def replica_cursor_store(ref self) -> ref[self] Self.Store:
        return self.cursor

    def event_journal(ref self) -> ref[self] Self.Journal:
        return self.journal

    def replica_protection(ref self) -> ref[self] Self.Protection:
        return self.protection


comptime ErrorType = ProtectedReplicaExportError[JournalError, ProviderError]


def capacity(error: MemoryError) -> ErrorType:
    return ErrorType.memory(error)


from effect.eventlog.event_log_remote import ReplicaSync

comptime ImportError = ProtectedReplicaImportError[
    ProviderError, JournalError, MemoryReplicaCursorError
]


def import_capacity(error: MemoryError) -> ImportError:
    return ImportError.memory(error)


def main() raises:
    var controls = PreparedMemory(1024, 65536)
    var ids = PreparedMemory(64, 256)
    var namespace = KeyNamespace[Domain]("replica", ids)
    var source = ReplicaId.from_stable(key(namespace, 1, ids))
    var stream = JournalStream(
        EventJournalId.from_stable(key(namespace, 2, ids)),
        AggregateId.from_stable(key(namespace, 3, ids)),
    )
    var session = ReplicaSessionId.from_stable(key(namespace, 4, ids))
    var entries = (
        controls.reserve[PreparedValues[JournalEntry]]()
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
        raise Error("validated empty batch")
    var codec = BoxedPureCodec[ReplicaBatch, JsonValue].new(
        Decode(batch^), Encode(controls.try_clone()), controls
    )
    var policy = ParsePolicy(
        ParseLimits(4096, 16, 128, 16, 16),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var transfer = ProtectedReplicaTransfer.new(codec^, policy)
    var metadata = ProtectionMetadata(
        SchemaString.from_text("fixture", controls),
        replica_bytes("key".as_bytes(), controls),
        replica_bytes("nonce".as_bytes(), controls),
    )
    var retention = Authority.prepare(controls)
    var journal = Journal.prepare(controls, retention^)
    var env = Environment(
        MemoryReplicaCursorStore.new(ReplicaLimit(8), controls),
        controls.try_clone(),
        journal^,
        Protection(metadata^),
    )
    var construction = EffectConstruction[ErrorType, Environment](
        controls.try_clone(), capacity
    )
    var recipe = transfer.export[Environment](
        construction,
        session.try_clone(),
        source^,
        stream^,
        JournalCursor(0),
        ReplicaLimit(2),
    )
    var result = recipe._unsafe_run_exit(env)
    var exported: ProtectedReplicaExport
    try:
        exported = result^.take()
    except:
        raise Error("protected export")
    assert_true(exported.is_payload())
    var output = exported^.take_payload()
    var payload, more = output.take()
    assert_true(payload.session == session)
    assert_true(not more)
    var encoded = replica_bytes("null".as_bytes(), controls)
    assert_true(payload.ciphertext.equals(encoded))

    var imported_construction = EffectConstruction[ImportError, Environment](
        controls.try_clone(), import_capacity
    )
    var importing = transfer.import_and_ack[Environment](
        imported_construction, session, payload^
    )
    var imported = importing._unsafe_run_exit(env)
    var synchronized: ReplicaSync
    try:
        synchronized = imported^.take()
    except:
        raise Error("protected authenticated import")
    assert_true(synchronized.is_applied())
