"""Prepared hydration reserves actual writer and parser owners before callbacks."""
from .types import HydrationError, PreparedHydrationError
from .wire import strict_wire_policy, validate_record, begin_record, end_record
from ..registry.identity import AtomId
from ...persistence.version import RecordVersion
from ...persistence.types import StoreRevision
from ...schema.context import ParseLimits
from ...schema.json import JsonValue, PreparedJsonValue
from ...schema.memory import PreparedSchemaMemory
from ...schema.document import PreparedJsonParseReservation
from ...schema.issue import SchemaIssue
from ...schema.owned_writer import JsonWriter, PreparedJsonOutput
from ...schema.writer import JsonWriterPolicy
from ...memory.storage import MemoryError
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


trait PreparedHydrationCodec(Deinitable, Movable):
    comptime A: Movable & Deinitable

    def try_clone(self) raises MemoryError -> Self:
        ...

    def write(self, value: Self.A, mut writer: JsonWriter) raises SchemaIssue:
        ...

    def read[
        origin: ImmOrigin
    ](self, value: PreparedJsonValue[origin]) raises SchemaIssue -> Self.A:
        ...


@fieldwise_init
struct _Encode(Movable):
    var writer: JsonWriter
    var validate: PreparedJsonParseReservation

    def into_parts(
        deinit self,
    ) -> Tuple[JsonWriter, PreparedJsonParseReservation]:
        return self.writer^, self.validate^


@fieldwise_init
struct PreparedHydrationSchema[C: PreparedHydrationCodec](
    Movable, UnsafeAuditedCapture
):
    comptime A = Self.C.A
    var _atom: AtomId
    var _version: RecordVersion
    var _limits: ParseLimits
    var _codec: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.C.A]()

    @staticmethod
    def new(
        var atom: AtomId,
        var version: RecordVersion,
        limits: ParseLimits,
        var codec: Self.C,
    ) -> Self:
        require_owned_capture[Self.C.A]()
        return Self(atom^, version^, limits, codec^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._atom.try_clone(),
            self._version.try_clone(),
            self._limits,
            self._codec.try_clone(),
        )

    def atom(ref self) -> ref[self] AtomId:
        return self._atom

    def version(ref self) -> ref[self] RecordVersion:
        return self._version

    def limits(self) -> ParseLimits:
        return self._limits

    def _reserve_encode(
        self, memory: PreparedSchemaMemory
    ) raises MemoryError -> _Encode:
        var writer = memory.writers().admit_serde_buffered(
            JsonWriterPolicy(self._limits.bytes, self._limits.depth)
        )
        var validate = memory.parser().reserve_parse(
            strict_wire_policy(self._limits)
        )
        return _Encode(writer^, validate^)

    def _write_record(
        self, value: Self.A, revision: StoreRevision, mut writer: JsonWriter
    ) raises SchemaIssue:
        begin_record(writer, self._atom, revision)
        var boundary = writer.boundary()
        self._codec.write(value, writer)
        writer.complete_value(boundary)
        end_record(writer, self._version)

    def encode(
        self,
        memory: PreparedSchemaMemory,
        value: Self.A,
        revision: StoreRevision,
    ) raises PreparedHydrationError -> PreparedJsonOutput:
        var reserved: _Encode
        try:
            reserved = self._reserve_encode(memory)
        except error:
            raise PreparedHydrationError.memory(error^)
        var writer, validate = reserved^.into_parts()
        var output: PreparedJsonOutput
        try:
            self._write_record(value, revision, writer)
            output = writer^.finish_prepared()
        except issue:
            raise PreparedHydrationError.schema(issue^)
        try:
            _ = validate^.parse(output.as_bytes())
        except issue:
            raise PreparedHydrationError.schema(issue^)
        return output^

    def decode(
        self, memory: PreparedSchemaMemory, bytes: Span[mut=False, UInt8, _]
    ) raises PreparedHydrationError -> Tuple[Self.A, StoreRevision]:
        var reservation: PreparedJsonParseReservation
        try:
            reservation = memory.parser().reserve_parse(
                strict_wire_policy(self._limits)
            )
        except error:
            raise PreparedHydrationError.memory(error^)
        var document: JsonValue
        try:
            document = reservation^.parse(bytes)
        except issue:
            raise PreparedHydrationError.schema(issue^)
        var revision: StoreRevision
        try:
            revision = validate_record(
                document.view(), self._atom, self._version
            )
        except error:
            raise PreparedHydrationError.hydration(error^)
        try:
            var value = document.view().get("value")
            if value:
                return self._codec.read(value.take()), revision
        except issue:
            raise PreparedHydrationError.schema(issue^)
        raise PreparedHydrationError.hydration(HydrationError.invalid_record())


from .description import HydrationDescription


@fieldwise_init
struct PreparedHydrationDescription[C: PreparedHydrationCodec](
    HydrationDescription
):
    comptime A = Self.C.A
    comptime Encoded = PreparedJsonOutput
    comptime Error = PreparedHydrationError
    var schema: PreparedHydrationSchema[Self.C]
    var memory: PreparedSchemaMemory

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.schema.try_clone(), self.memory.try_clone())

    def atom(ref self) -> ref[self] AtomId:
        return self.schema.atom()

    def encode(
        self, value: Self.A, revision: StoreRevision
    ) raises PreparedHydrationError -> PreparedJsonOutput:
        return self.schema.encode(self.memory, value, revision)

    def decode(
        self, bytes: Span[mut=False, UInt8, _]
    ) raises PreparedHydrationError -> Tuple[Self.A, StoreRevision]:
        return self.schema.decode(self.memory, bytes)
