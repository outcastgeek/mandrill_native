"""Typed ordinary hydration wire codec with explicit regional byte ownership."""
from .types import HydrationError
from .description import HydrationDescription
from .wire import (
    strict_wire_policy,
    field,
    validate_record,
    begin_record,
    end_record,
)
from ..registry.identity import AtomId
from ...persistence.version import RecordVersion
from ...persistence.types import StoreRevision
from ...schema.codec import RawPureCodec
from ...schema.ast import HasSchemaAst
from ...schema.codec_parts.boxed import BoxedPureCodec
from ...schema.context import ParseLimits, ParseContext
from ...schema.json import JsonValue, JsonParser
from ...schema.issue import SchemaIssue, SchemaResource
from ...schema.owned_writer import JsonWriter
from ...schema.writer import JsonWriterPolicy
from ...encoding.owned import EncodingBytes
from ...memory.storage import PreparedMemory, MemoryError
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


@fieldwise_init
struct HydrationSchema[T: Movable & Deinitable](
    HydrationDescription, UnsafeAuditedCapture
):
    comptime A = Self.T
    comptime Error = HydrationError
    comptime Encoded = EncodingBytes
    var _atom: AtomId
    var _version: RecordVersion
    var _codec: BoxedPureCodec[Self.A, JsonValue]
    var _limits: ParseLimits
    var _parser: JsonParser
    var _controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    @staticmethod
    def new(
        var atom: AtomId,
        var version: RecordVersion,
        var codec: BoxedPureCodec[Self.A, JsonValue],
        limits: ParseLimits,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            atom^,
            version^,
            codec^,
            limits,
            JsonParser(controls),
            controls.try_clone(),
        )

    @staticmethod
    def from_codec[
        C: RawPureCodec & HasSchemaAst
    ](
        var atom: AtomId,
        var version: RecordVersion,
        var codec: C,
        limits: ParseLimits,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        comptime assert (
            C.A == Self.A and C.Encoded == JsonValue
        ), "hydration codec must retain the exact application and JSON roles"
        var boxed = BoxedPureCodec[Self.A, JsonValue].from_codec(
            codec^, controls
        )
        return Self.new(atom^, version^, boxed^, limits, controls)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._atom.try_clone(),
            self._version.try_clone(),
            self._codec.try_clone(),
            self._limits,
            self._parser.try_clone(),
            self._controls.try_clone(),
        )

    def atom(ref self) -> ref[self] AtomId:
        return self._atom

    def version(ref self) -> ref[self] RecordVersion:
        return self._version

    def limits(self) -> ParseLimits:
        return self._limits

    def encode(
        self, value: Self.A, revision: StoreRevision
    ) raises HydrationError -> EncodingBytes:
        try:
            var context: Optional[ParseContext] = None
            var encoded = self._codec.encode_in_ref(value, context)
            var writer = JsonWriter.new(
                JsonWriterPolicy(self._limits.bytes, self._limits.depth),
                self._controls,
            )
            begin_record(writer, self._atom, revision)
            writer.tree(encoded)
            end_record(writer, self._version)
            var output = writer^.finish()
            _ = self._parser.parse(
                output.as_slice(), strict_wire_policy(self._limits)
            )
            return output^
        except issue:
            raise HydrationError.schema(issue^)

    def decode(
        self, bytes: Span[mut=False, UInt8, _]
    ) raises HydrationError -> Tuple[Self.A, StoreRevision]:
        if len(bytes) > self._limits.bytes:
            raise HydrationError.schema(SchemaIssue.limit(SchemaResource.Bytes))
        var root: JsonValue
        try:
            root = self._parser.parse(bytes, strict_wire_policy(self._limits))
        except issue:
            raise HydrationError.schema(issue^)
        var revision = validate_record(root.view(), self._atom, self._version)
        var encoded = field(root, "value")
        try:
            var context: Optional[ParseContext] = None
            return self._codec.decode_in_ref(encoded, context), revision
        except issue:
            raise HydrationError.schema(issue^)
