"""Preadmitted JSON writers, parsers and payload checks over the canonical frame."""
from std.utils import Variant
from ..definition import OperationId, RpcCallId, RpcVersion
from ..wire import (
    RpcEnvelopePolicy,
    RpcEnvelopeKind,
    RpcWireError,
    _policy,
    _sequence,
)
from ...encoding.bytes import ByteBuffer
from ...encoding.frame import (
    complete_frames,
    encode_frame_into,
    PreparedFrameError,
)
from ...schema.writer import PreparedJsonWriterPool, JsonWriterPolicy
from ...schema.owned_writer import JsonWriter, PreparedJsonOutput
from ...schema.json import (
    PreparedJsonParserPool,
    JsonValue,
    PreparedJsonValue,
    ValueKind,
)
from ...schema.document import PreparedJsonParseReservation
from ...schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonLimitsReservation,
)
from ...schema.context import ParseLimits
from ...schema.issue import SchemaIssue, SchemaIssueKind
from ...memory.storage import MemoryError
from ...core.encoded import EncodedBytes


@fieldwise_init
struct _Wire(Movable):
    var error: RpcWireError

    def take(deinit self) -> RpcWireError:
        return self.error^


@fieldwise_init
struct _Payload(Movable):
    var issue: SchemaIssue

    def take(deinit self) -> SchemaIssue:
        return self.issue^


@fieldwise_init
struct _Missing(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Extra(ImplicitlyCopyable):
    pass


struct PreparedRpcWireError(Movable):
    comptime Arm = Variant[MemoryError, _Wire, _Payload, _Missing, _Extra]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    def into_parts(deinit self) -> Self.Arm:
        return self._arm^

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    @staticmethod
    def wire(var error: RpcWireError) -> Self:
        return Self(_Wire(error^))

    @staticmethod
    def payload(var issue: SchemaIssue) -> Self:
        if issue.memory:
            return Self.memory(issue.memory.value())
        return Self(_Payload(issue^))

    @staticmethod
    def envelope(var issue: SchemaIssue) -> Self:
        if issue.memory:
            return Self.memory(issue.memory.value())
        return Self.wire(RpcWireError.json(issue^))

    @staticmethod
    def framing(error: PreparedFrameError) -> Self:
        if error.memory:
            return Self.memory(error.memory.value())
        return Self.wire(RpcWireError.frame(error.framing.value().copy()))

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()

    def is_wire(self) -> Bool:
        return self._arm.isa[_Wire]()

    def is_payload(self) -> Bool:
        return self._arm.isa[_Payload]()

    def is_missing_frame(self) -> Bool:
        return self._arm.isa[_Missing]()

    def is_extra_frames(self) -> Bool:
        return self._arm.isa[_Extra]()

    def take_memory(deinit self) raises Self -> MemoryError:
        if not self.is_memory():
            raise self^
        return self._arm^.unwrap[MemoryError]()

    def take_wire(deinit self) raises Self -> RpcWireError:
        if not self.is_wire():
            raise self^
        var arm = self._arm^.unwrap[_Wire]()
        return arm^.take()

    def take_payload(deinit self) raises Self -> SchemaIssue:
        if not self.is_payload():
            raise self^
        var arm = self._arm^.unwrap[_Payload]()
        return arm^.take()


@fieldwise_init
struct PreparedRpcHeader[origin: ImmOrigin](Copyable, Movable):
    var operation: StringSpan[Self.origin]
    var version: RpcVersion
    var call: StringSpan[Self.origin]
    var kind: RpcEnvelopeKind
    var sequence: Optional[UInt64]


@fieldwise_init
struct PreparedRpcMetadataEntry(Movable):
    var key: EncodedBytes
    var value: EncodedBytes

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.key.try_clone(), self.value.try_clone())


def _metadata_text(
    bytes: EncodedBytes,
) raises SchemaIssue -> StringSpan[origin_of(bytes)]:
    try:
        return StringSpan(from_utf8=bytes.as_span())
    except _:
        raise SchemaIssue(SchemaIssueKind.invalid_utf8)


trait _Metadata(Movable):
    def write(self, mut writer: JsonWriter) raises SchemaIssue:
        ...


@fieldwise_init
struct _Entries[origin: ImmOrigin](_Metadata):
    var entries: Span[mut=False, PreparedRpcMetadataEntry, Self.origin]

    def write(self, mut writer: JsonWriter) raises SchemaIssue:
        for index in range(len(self.entries)):
            writer.property(_metadata_text(self.entries[index].key))
            writer.string(_metadata_text(self.entries[index].value))


@fieldwise_init
struct _Borrowed[origin: ImmOrigin](_Metadata):
    var value: PreparedJsonValue[Self.origin]

    def write(self, mut writer: JsonWriter) raises SchemaIssue:
        var next = self.value.first_child()
        while next:
            var current = next.take()
            writer.property(current.property_name().value())
            writer.string(current.as_str().value())
            next = current.next_sibling()


@fieldwise_init
struct PreparedRpcWire(Movable):
    var writers: PreparedJsonWriterPool
    var parser: PreparedJsonParserPool
    var validation: PreparedJsonValidationPool

    @staticmethod
    def new(
        var writers: PreparedJsonWriterPool,
        var parser: PreparedJsonParserPool,
        var validation: PreparedJsonValidationPool,
    ) -> Self:
        return Self(writers^, parser^, validation^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.writers.try_clone(),
            self.parser.try_clone(),
            self.validation.try_clone(),
        )

    def reserve_encode(
        self, policy: RpcEnvelopePolicy, limits: ParseLimits
    ) raises MemoryError -> PreparedRpcEncoder:
        var payload = self.writers.admit_serde_buffered(
            JsonWriterPolicy(limits.bytes, limits.depth)
        )
        var payload_parse = self.parser.reserve_parse(_policy(limits))
        var envelope = self.writers.admit_serde_buffered(
            JsonWriterPolicy(policy.json.bytes, policy.json.depth)
        )
        var envelope_parse = self.parser.reserve_parse(_policy(policy.json))
        return PreparedRpcEncoder(
            policy.copy(), payload^, payload_parse^, envelope^, envelope_parse^
        )

    def reserve_decode(
        self, policy: RpcEnvelopePolicy, limits: ParseLimits
    ) raises MemoryError -> PreparedRpcDecoder:
        var envelope = self.parser.reserve_parse(_policy(policy.json))
        var payload = self.validation.reserve_parse_limits(limits)
        return PreparedRpcDecoder(policy.copy(), envelope^, payload^)


@fieldwise_init
struct PreparedRpcEncoder(Movable):
    var policy: RpcEnvelopePolicy
    var payload: JsonWriter
    var payload_parse: PreparedJsonParseReservation
    var envelope: JsonWriter
    var envelope_parse: PreparedJsonParseReservation

    def into_parts(
        deinit self,
    ) -> Tuple[
        RpcEnvelopePolicy,
        JsonWriter,
        PreparedJsonParseReservation,
        JsonWriter,
        PreparedJsonParseReservation,
    ]:
        return (
            self.policy^,
            self.payload^,
            self.payload_parse^,
            self.envelope^,
            self.envelope_parse^,
        )

    def encode[
        origin: ImmOrigin,
        MetadataOrigin: ImmOrigin,
        F: def(mut JsonWriter) raises SchemaIssue -> NoneType,
    ](
        deinit self,
        header: PreparedRpcHeader[origin],
        metadata: Span[mut=False, PreparedRpcMetadataEntry, MetadataOrigin],
        mut output: ByteBuffer,
        var payload: F,
    ) raises PreparedRpcWireError:
        self^._encode(
            header, _Entries[MetadataOrigin](metadata), output, payload^
        )

    def encode_borrowed[
        origin: ImmOrigin,
        MetadataOrigin: ImmOrigin,
        F: def(mut JsonWriter) raises SchemaIssue -> NoneType,
    ](
        deinit self,
        header: PreparedRpcHeader[origin],
        metadata: PreparedJsonValue[MetadataOrigin],
        mut output: ByteBuffer,
        var payload: F,
    ) raises PreparedRpcWireError:
        self^._encode(
            header, _Borrowed[MetadataOrigin](metadata), output, payload^
        )

    def _encode[
        origin: ImmOrigin,
        M: _Metadata,
        F: def(mut JsonWriter) raises SchemaIssue -> NoneType,
    ](
        deinit self,
        header: PreparedRpcHeader[origin],
        metadata: M,
        mut output: ByteBuffer,
        var payload: F,
    ) raises PreparedRpcWireError:
        var policy, writer, payload_parse, envelope, envelope_parse = (
            self^.into_parts()
        )
        try:
            _sequence(header.kind, header.sequence)
        except error:
            raise PreparedRpcWireError.wire(error^)
        try:
            OperationId.validate(header.operation)
        except error:
            raise PreparedRpcWireError.wire(
                RpcWireError.invalid_operation(error)
            )
        try:
            RpcCallId.validate(header.call)
        except error:
            raise PreparedRpcWireError.wire(RpcWireError.invalid_call(error))
        var payload_bytes: PreparedJsonOutput
        try:
            payload(writer)
            payload_bytes = writer^.finish_prepared()
        except issue:
            raise PreparedRpcWireError.payload(issue^)
        var document: JsonValue
        try:
            document = payload_parse^.parse(payload_bytes.as_span())
        except issue:
            raise PreparedRpcWireError.payload(issue^)
        _ = payload_bytes^
        try:
            envelope.begin_object()
            envelope.property("call")
            envelope.string(header.call)
            envelope.property("kind")
            envelope.string(header.kind.as_wire())
            envelope.property("metadata")
            envelope.begin_object()
            metadata.write(envelope)
            envelope.end_object()
            envelope.property("operation")
            envelope.string(header.operation)
            envelope.property("payload")
            envelope.tree(document)
            envelope.property("revision")
            envelope.u64(UInt64(header.version.value()))
            if header.sequence:
                envelope.property("sequence")
                envelope.u64(header.sequence.value())
            envelope.end_object()
        except issue:
            raise PreparedRpcWireError.envelope(issue^)
        _ = document^
        var bytes: PreparedJsonOutput
        try:
            bytes = envelope^.finish_prepared()
        except issue:
            raise PreparedRpcWireError.envelope(issue^)
        try:
            _ = envelope_parse^.parse(bytes.as_span())
        except issue:
            raise PreparedRpcWireError.envelope(issue^)
        try:
            encode_frame_into(bytes.as_span(), output, policy.frame)
        except error:
            raise PreparedRpcWireError.framing(error)


def _get[
    O: ImmOrigin
](
    root: PreparedJsonValue[O], name: StaticString
) raises RpcWireError -> PreparedJsonValue[O]:
    var field: Optional[PreparedJsonValue[O]]
    try:
        field = root.get(name)
    except issue:
        raise RpcWireError.json(issue^)
    if not field:
        raise RpcWireError.invalid_envelope()
    return field.take()


def _text[
    O: ImmOrigin
](value: PreparedJsonValue[O]) raises RpcWireError -> StringSpan[O]:
    var text: Optional[StringSpan[O]]
    try:
        text = value.as_str()
    except issue:
        raise RpcWireError.json(issue^)
    if not text:
        raise RpcWireError.invalid_envelope()
    return text.take()


def _unsigned[
    O: ImmOrigin
](value: PreparedJsonValue[O]) raises RpcWireError -> UInt64:
    var token: Optional[StringSpan[O]]
    try:
        token = value.number_token()
    except issue:
        raise RpcWireError.json(issue^)
    if not token:
        raise RpcWireError.invalid_envelope()
    var bytes = token.value().as_bytes()
    if len(bytes) == 0:
        raise RpcWireError.invalid_envelope()
    var result = UInt64(0)
    for byte in bytes:
        if (
            byte < 48
            or byte > 57
            or result > (UInt64.max - UInt64(byte - 48)) // 10
        ):
            raise RpcWireError.invalid_envelope()
        result = result * 10 + UInt64(byte - 48)
    return result


@fieldwise_init
struct PreparedRpcDecoder(Movable):
    var policy: RpcEnvelopePolicy
    var envelope: PreparedJsonParseReservation
    var payload: PreparedJsonLimitsReservation

    def into_parts(
        deinit self,
    ) -> Tuple[
        RpcEnvelopePolicy,
        PreparedJsonParseReservation,
        PreparedJsonLimitsReservation,
    ]:
        return self.policy^, self.envelope^, self.payload^

    def decode(
        deinit self, frame: Span[mut=False, UInt8, _]
    ) raises PreparedRpcWireError -> PreparedRpcEnvelope:
        var policy, envelope, payload = self^.into_parts()
        var bytes: type_of(complete_frames(frame, policy.frame))
        try:
            bytes = complete_frames(frame, policy.frame)
        except error:
            raise PreparedRpcWireError.wire(RpcWireError.frame(error^))
        if bytes.count == 0:
            raise PreparedRpcWireError(_Missing())
        if bytes.count > 1:
            raise PreparedRpcWireError(_Extra())
        var document: JsonValue
        try:
            document = envelope^.parse(bytes.payload)
        except issue:
            raise PreparedRpcWireError.envelope(issue^)
        try:
            return PreparedRpcEnvelope.checked(document^, payload^)
        except error:
            raise PreparedRpcWireError.wire(error^)


@fieldwise_init
struct PreparedRpcEnvelope(Movable):
    var _document: JsonValue
    var _operation: Int
    var _operation_length: Int
    var _call: Int
    var _call_length: Int
    var _version: RpcVersion
    var _kind: RpcEnvelopeKind
    var _sequence: Optional[UInt64]
    var _payload_index: Int
    var _metadata_index: Int
    var _check: Optional[PreparedJsonLimitsReservation]

    @staticmethod
    def checked(
        var document: JsonValue, var check: PreparedJsonLimitsReservation
    ) raises RpcWireError -> Self:
        var root = document.view()
        var kind: Int
        try:
            kind = root.kind()
        except issue:
            raise RpcWireError.json(issue^)
        if kind != ValueKind.object:
            raise RpcWireError.invalid_envelope()
        var sequence: Optional[PreparedJsonValue[origin_of(document)]]
        try:
            sequence = root.get("sequence")
        except issue:
            raise RpcWireError.json(issue^)
        if len(root) != 6 + Int(Bool(sequence)):
            raise RpcWireError.invalid_envelope()
        var fields: Optional[PreparedJsonValue[origin_of(document)]]
        try:
            fields = root.first_child()
        except issue:
            raise RpcWireError.json(issue^)
        while fields:
            var field = fields.take()
            var name: Optional[StringSpan[origin_of(document)]]
            try:
                name = field.property_name()
            except issue:
                raise RpcWireError.json(issue^)
            if not name:
                raise RpcWireError.invalid_envelope()
            var text = name.value()
            if (
                text != "operation"
                and text != "revision"
                and text != "call"
                and text != "kind"
                and text != "metadata"
                and text != "payload"
                and text != "sequence"
            ):
                raise RpcWireError.invalid_envelope()
            try:
                fields = field.next_sibling()
            except issue:
                raise RpcWireError.json(issue^)
        var operation = _text(_get(root, "operation"))
        try:
            OperationId.validate(operation)
        except error:
            raise RpcWireError.invalid_operation(error)
        var revision: UInt64
        try:
            revision = _unsigned(_get(root, "revision"))
        except _:
            raise RpcWireError.invalid_revision()
        if revision == 0 or revision > UInt64(UInt32.max):
            raise RpcWireError.invalid_revision()
        var version: RpcVersion
        try:
            version = RpcVersion(UInt32(revision))
        except _:
            raise RpcWireError.invalid_revision()
        var call = _text(_get(root, "call"))
        try:
            RpcCallId.validate(call)
        except error:
            raise RpcWireError.invalid_call(error)
        var role_field = _get(root, "kind")
        var role_text: StringSpan[origin_of(document)]
        try:
            role_text = _text(role_field)
        except _:
            raise RpcWireError.unknown_kind()
        var role = RpcEnvelopeKind.from_wire(role_text)
        if not role:
            raise RpcWireError.unknown_kind()
        var sequence_number: Optional[UInt64] = None
        if sequence:
            try:
                sequence_number = _unsigned(sequence.value())
            except _:
                raise RpcWireError.invalid_sequence()
        _sequence(role.value(), sequence_number)
        var metadata = _get(root, "metadata")
        try:
            if metadata.kind() != ValueKind.object:
                raise SchemaIssue(SchemaIssueKind.type_mismatch)
            var next = metadata.first_child()
            while next:
                var current = next.take()
                if not current.as_str():
                    raise SchemaIssue(SchemaIssueKind.type_mismatch)
                next = current.next_sibling()
        except _:
            raise RpcWireError.invalid_envelope()
        var data = _get(root, "payload")
        var op_address = Int(operation.as_bytes().unsafe_ptr())
        var call_address = Int(call.as_bytes().unsafe_ptr())
        var op_length = operation.byte_length()
        var call_length = call.byte_length()
        var payload_index = data._index
        var metadata_index = metadata._index
        return Self(
            document^,
            op_address,
            op_length,
            call_address,
            call_length,
            version,
            role.take(),
            sequence_number,
            payload_index,
            metadata_index,
            Optional(value=check^),
        )

    def header(ref self) -> PreparedRpcHeader[origin_of(self)]:
        return PreparedRpcHeader[origin_of(self)](
            StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=self._operation
                    ),
                    length=self._operation_length,
                )
            ),
            self._version,
            StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=self._call
                    ),
                    length=self._call_length,
                )
            ),
            self._kind.copy(),
            self._sequence,
        )

    def payload(ref self) -> PreparedJsonValue[origin_of(self)]:
        return PreparedJsonValue(
            unsafe_document=self._document.view()._document,
            unsafe_index=self._payload_index,
        )

    def metadata(ref self) -> PreparedJsonValue[origin_of(self)]:
        return PreparedJsonValue(
            unsafe_document=self._document.view()._document,
            unsafe_index=self._metadata_index,
        )

    def check_payload(mut self) raises SchemaIssue:
        if not self._check:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var check = self._check.take()
        var owner: JsonValue
        try:
            owner = JsonValue(
                unsafe_owner=self._document._unsafe_owner.try_clone(),
                index=self._payload_index,
            )
        except error:
            raise SchemaIssue.backing(error)
        check^.check(owner)
