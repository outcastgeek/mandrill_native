"""Versioned ordinary/prepared hydration wire and source consumers; compile only."""
from std.testing import assert_true, assert_equal
from effect.reactivity.hydration import (
    HydrationSchema,
    PreparedHydrationSchema,
    PreparedHydrationCodec,
    HydrationError,
    PreparedHydrationError,
)
from effect.reactivity.registry.identity import AtomId
from effect.persistence.version import RecordVersion, RecordVersionError
from effect.persistence.types import StoreRevision
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.schema.scalar import json_string
from effect.schema.strings import SchemaString
from effect.schema.json import PreparedJsonValue
from effect.schema.context import ParseLimits
from effect.schema.issue import SchemaIssue
from effect.schema.memory import (
    PreparedSchemaMemory,
    PreparedSchemaMemoryCapacity,
)
from effect.schema.writer import PreparedJsonWriterCapacity
from effect.schema.owned_writer import JsonWriter, PreparedJsonOutput
from effect.schema.json import PreparedJsonParserCapacity
from effect.schema.validation_pool import PreparedJsonValidationCapacity
from effect.schema.context_pool import PreparedParseContextCapacity
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.encoding.owned import EncodingBytes


struct Domain(KeyDomain):
    comptime TAG = "hydration-test"


def atom_id(memory: PreparedMemory) raises -> AtomId:
    var namespace = KeyNamespace[Domain]("state", memory)
    return AtomId.from_stable(
        StableKey[Domain].new(namespace, StringSpan("value"), memory)
    )


def version(memory: PreparedMemory) raises -> RecordVersion:
    try:
        return RecordVersion.new("v1", memory)
    except error:
        raise Error("version construction failed")


@fieldwise_init
struct Packet(Movable):
    var flag: Bool


@fieldwise_init
struct PacketCodec(PreparedHydrationCodec):
    comptime A = Packet

    def try_clone(self) raises MemoryError -> Self:
        return Self()

    def write(self, value: Packet, mut writer: JsonWriter) raises SchemaIssue:
        writer.boolean(value.flag)

    def read[
        origin: ImmOrigin
    ](self, value: PreparedJsonValue[origin]) raises SchemaIssue -> Packet:
        return Packet(value.as_bool())


def main() raises:
    var memory = PreparedMemory(512, 32768)
    var id = atom_id(memory)
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var ordinary = HydrationSchema[SchemaString].from_codec(
        id.try_clone(), version(memory), json_string(memory), limits, memory
    )
    var value = SchemaString.from_text("reactive", memory)
    var revision7 = StoreRevision(7)
    var bytes: EncodingBytes
    try:
        bytes = ordinary.encode(value, revision7)
    except error:
        raise Error("ordinary hydration encode failed")
    var decoded: Tuple[SchemaString, StoreRevision]
    try:
        decoded = ordinary.decode(bytes.as_slice())
    except error:
        raise Error("ordinary hydration decode failed")
    var restored, revision = decoded^
    assert_true(restored.as_str() == "reactive")
    assert_equal(revision.value(), UInt64(7))
    var wrong = False
    try:
        _ = ordinary.decode("{}".as_bytes())
    except error:
        wrong = error.kind() == HydrationError.InvalidRecord
    assert_true(wrong)
    var empty = False
    try:
        _ = RecordVersion.new("\u00A0\t", memory)
    except error:
        empty = error.kind() == RecordVersionError.Empty
    assert_true(empty)
    var preserved: RecordVersion
    try:
        preserved = RecordVersion.new(" v1 ", memory)
    except error:
        raise Error("nonblank version construction failed")
    assert_true(preserved.as_str() == " v1 ")
    var plan = MemoryPlan(16 * 1024 * 1024)
    var capacity = PreparedSchemaMemoryCapacity(
        PreparedJsonWriterCapacity(8, 4096, 1024, 64, 16, 64, 16),
        PreparedJsonValidationCapacity(8, 32),
        PreparedJsonParserCapacity(256, 4096, 16, 8),
        PreparedParseContextCapacity(8, 32, 16),
    )
    var schemas = PreparedSchemaMemory.prepare(plan, capacity, memory)
    var prepared = PreparedHydrationSchema[PacketCodec].new(
        id.try_clone(), version(memory), limits, PacketCodec()
    )
    var revision9 = StoreRevision(9)
    var output: PreparedJsonOutput
    try:
        output = prepared.encode(schemas, Packet(True), revision9)
    except error:
        raise Error("prepared hydration encode failed")
    var packet: Tuple[Packet, StoreRevision]
    try:
        packet = prepared.decode(schemas, output.as_bytes())
    except error:
        raise Error("prepared hydration decode failed")
    var restored_packet, prepared_revision = packet^
    assert_true(restored_packet.flag)
    assert_equal(prepared_revision.value(), UInt64(9))
    source_roundtrip(memory, ordinary, id, prepared, schemas)


from effect.reactivity.atom_ref.runtime import AtomRef
from effect.reactivity.atom_ref.errors import AtomRefError
from effect.reactivity.registry.runtime import AtomRegistry
from effect.reactivity.hydration.types import (
    HydrationConflictPolicy,
    HydrationImportOutcome,
)
from effect.reactivity.hydration.operations import (
    export_atom,
    import_owned_atom,
    export_prepared_atom,
    import_prepared_atom,
)
from effect.reactivity.hydration.bytes import PreparedHydrationBytes
from effect.concurrent.pub_sub import PubSubOverflow, PubSubShutdown
from effect.concurrent.queue import BoundedQueueCapacity
from effect.core.computation import EffectConstruction, HasMemory
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


struct Errors(FailurePolicy):
    comptime E = HydrationError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> HydrationError:
        return HydrationError.invalid_record()

    def interruption(self) -> HydrationError:
        return HydrationError.input_consumed()

    def defect(self, var reason: Defect) -> HydrationError:
        return HydrationError.invalid_record()

    def provider_failure(self, reason: ProviderFailure) -> HydrationError:
        return HydrationError.invalid_record()

    def finalization(
        self, var reason: Finalization[HydrationError]
    ) -> HydrationError:
        return HydrationError.invalid_record()


struct PreparedErrors(FailurePolicy):
    comptime E = PreparedHydrationError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return Self.E.hydration(HydrationError.invalid_record())

    def interruption(self) -> Self.E:
        return Self.E.hydration(HydrationError.input_consumed())

    def defect(self, var reason: Defect) -> Self.E:
        return Self.E.hydration(HydrationError.invalid_record())

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return Self.E.hydration(HydrationError.invalid_record())

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return Self.E.hydration(HydrationError.invalid_record())


def source_roundtrip(
    memory: PreparedMemory,
    schema: HydrationSchema[SchemaString],
    id: AtomId,
    prepared: PreparedHydrationSchema[PacketCodec],
    schemas: PreparedSchemaMemory,
) raises:
    var capacity = BoundedQueueCapacity(4)
    var registry: AtomRegistry
    try:
        registry = AtomRegistry.new(
            capacity, PubSubOverflow.drop_newest, memory
        )
    except error:
        raise Error("registry preparation failed")
    var source_id = id.try_clone()
    var owner = registry.try_clone()
    var initial = SchemaString.from_text("local", memory)
    var source: AtomRef[SchemaString]
    try:
        source = AtomRef[SchemaString].new(
            owner^, source_id^, initial^, 4, PubSubOverflow.drop_newest, memory
        )
    except error:
        raise Error("source preparation failed")
    var env = Environment(memory.try_clone())
    var construction = EffectConstruction[HydrationError, Environment](
        memory.try_clone(), HydrationError.memory
    )
    var exported: EncodingBytes
    try:
        exported = (
            export_atom(source, schema, construction).run(env, Errors()).take()
        )
    except error:
        raise Error("source export failed")
    var snapshot: Tuple[SchemaString, StoreRevision]
    try:
        snapshot = schema.decode(exported.as_slice())
    except error:
        raise Error("source snapshot decode failed")
    var value, revision = snapshot^
    assert_true(value.as_str() == "local")
    assert_equal(revision.value(), UInt64(1))
    var incoming = StoreRevision(7)
    var record: EncodingBytes
    try:
        record = schema.encode(value, incoming)
    except error:
        raise Error("incoming record encode failed")
    var imported: HydrationImportOutcome
    try:
        imported = (
            import_owned_atom(
                source,
                schema,
                record^,
                HydrationConflictPolicy.only_if_newer(),
                construction,
            )
            .run(env, Errors())
            .take()
        )
    except error:
        raise Error("source import failed")
    assert_equal(imported.revision.value(), UInt64(7))
    assert_true(not imported.forced)
    var repeated: EncodingBytes
    try:
        repeated = schema.encode(value, incoming)
    except error:
        raise Error("repeated record encode failed")
    try:
        imported = (
            import_owned_atom(
                source,
                schema,
                repeated^,
                HydrationConflictPolicy.force_monotonic(),
                construction,
            )
            .run(env, Errors())
            .take()
        )
    except error:
        raise Error("forced import failed")
    assert_equal(imported.revision.value(), UInt64(8))
    assert_true(imported.forced)
    var stale: EncodingBytes
    try:
        stale = schema.encode(value, incoming)
    except error:
        raise Error("stale record encode failed")
    var rejected = False
    try:
        _ = (
            import_owned_atom(
                source,
                schema,
                stale^,
                HydrationConflictPolicy.only_if_newer(),
                construction,
            )
            .run(env, Errors())
            .take()
        )
    except error:
        rejected = error.kind() == HydrationError.Stale
        if rejected:
            var current, supplied = error.stale_revisions()
            assert_equal(current.value(), UInt64(8))
            assert_equal(supplied.value(), UInt64(7))
    assert_true(rejected)
    # Rust hydration commits the source publication/revision before asking the
    # registry to invalidate its current ID. Closing only the registry is a
    # normal postcommit failure, not a rejection of this source's publication.
    var close_registry = registry.dispose[Environment](PubSubShutdown.discard)
    try:
        _ = close_registry._unsafe_run_exit(env).take()
    except reason:
        raise Error("registry close failed")
    var committed_value = SchemaString.from_text(
        "committed-after-registry-close", memory
    )
    var incoming9 = StoreRevision(9)
    var after_close: EncodingBytes
    try:
        after_close = schema.encode(committed_value, incoming9)
    except error:
        raise Error("post-close record encode failed")
    var committed_failure = False
    try:
        _ = (
            import_owned_atom(
                source,
                schema,
                after_close^,
                HydrationConflictPolicy.only_if_newer(),
                construction,
            )
            .run(env, Errors())
            .take()
        )
    except error:
        if error.kind() == HydrationError.Source:
            committed_failure = (
                error.source_error().kind()
                == AtomRefError.CommittedWithoutInvalidation
            )
    assert_true(committed_failure)
    # Export reacquires the same mutation permit: its success also observes
    # that failed postcommit notification released the permit under cleanup.
    var committed_snapshot: EncodingBytes
    try:
        committed_snapshot = (
            export_atom(source, schema, construction).run(env, Errors()).take()
        )
    except error:
        raise Error("postcommit cleanup did not release export permit")
    var committed_record: Tuple[SchemaString, StoreRevision]
    try:
        committed_record = schema.decode(committed_snapshot.as_slice())
    except error:
        raise Error("postcommit snapshot decode failed")
    var actual_value, actual_revision = committed_record^
    assert_true(actual_value.as_str() == "committed-after-registry-close")
    assert_equal(actual_revision.value(), UInt64(9))
    var other_registry: AtomRegistry
    try:
        other_registry = AtomRegistry.new(
            capacity, PubSubOverflow.drop_newest, memory
        )
    except error:
        raise Error("prepared source registry failed")
    var prepared_id = id.try_clone()
    var packet_source: AtomRef[Packet]
    try:
        packet_source = AtomRef[Packet].new(
            other_registry^,
            prepared_id^,
            Packet(False),
            4,
            PubSubOverflow.drop_newest,
            memory,
        )
    except error:
        raise Error("prepared source failed")
    var selected = EffectConstruction[PreparedHydrationError, Environment](
        memory.try_clone(), PreparedHydrationError.from_memory
    )
    var prepared_bytes: PreparedJsonOutput
    try:
        prepared_bytes = (
            export_prepared_atom[PacketCodec, Environment](
                packet_source, prepared, schemas, selected
            )
            .run(env, PreparedErrors())
            .take()
        )
    except error:
        raise Error("prepared source export failed")
    var result: HydrationImportOutcome
    try:
        result = (
            import_prepared_atom[PacketCodec, Environment](
                packet_source,
                prepared,
                schemas,
                PreparedHydrationBytes.json(prepared_bytes^),
                HydrationConflictPolicy.force_monotonic(),
                selected,
            )
            .run(env, PreparedErrors())
            .take()
        )
    except error:
        raise Error("prepared source import failed")
    assert_equal(result.revision.value(), UInt64(2))
    assert_true(result.forced)
