"""Versioned RPC envelopes over the existing Schema JSON and frame engines."""
from std.utils import Variant
from .definition import (
    OperationId,
    OperationIdError,
    RpcCallId,
    RpcCallIdError,
    RpcVersion,
    RpcOperationSpec,
)
from ..encoding.frame import FramePolicy, FrameError, complete_frames
from ..encoding.frame_parts import FrameParts
from ..encoding.owned import EncodingBytes
from ..core.encoded import EncodedBytes
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    _checked_add,
)
from ..memory.buffer import PreparedValues
from ..encoding.bytes import ByteBuffer, PreparedBytePool
from std.sys import size_of
from ..schema.json import JsonValue, JsonParser, ValueKind
from ..schema.document import growing_document, PreparedJsonDocument
from ..schema.context import (
    ParseLimits,
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from ..schema.issue import SchemaIssue, SchemaResource
from ..schema.validation import check_json_limits
from ..schema.owned_writer import JsonWriter
from ..schema.writer import JsonWriterPolicy
from ..schema.ast import _compare


@fieldwise_init
struct RpcEnvelopePolicy(Copyable, Movable):
    var frame: FramePolicy
    var json: ParseLimits


@fieldwise_init
struct _Kind[code: Int](ImplicitlyCopyable):
    pass


struct RpcEnvelopeKind(Copyable, Equatable, Movable):
    comptime Request = 1
    comptime Success = 2
    comptime DomainError = 3
    comptime StreamChunk = 4
    comptime StreamEnd = 5
    comptime Acknowledge = 6
    comptime Cancel = 7
    comptime Arm = Variant[
        _Kind[1], _Kind[2], _Kind[3], _Kind[4], _Kind[5], _Kind[6], _Kind[7]
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def request() -> Self:
        return Self(Self.Arm(_Kind[1]()))

    @staticmethod
    def success() -> Self:
        return Self(Self.Arm(_Kind[2]()))

    @staticmethod
    def domain_error() -> Self:
        return Self(Self.Arm(_Kind[3]()))

    @staticmethod
    def stream_chunk() -> Self:
        return Self(Self.Arm(_Kind[4]()))

    @staticmethod
    def stream_end() -> Self:
        return Self(Self.Arm(_Kind[5]()))

    @staticmethod
    def acknowledge() -> Self:
        return Self(Self.Arm(_Kind[6]()))

    @staticmethod
    def cancel() -> Self:
        return Self(Self.Arm(_Kind[7]()))

    def tag(self) -> Int:
        comptime for code in range(1, 8):
            if self._arm.isa[_Kind[code]]():
                return code
        return 0

    def is_request(self) -> Bool:
        return self._arm.isa[_Kind[1]]()

    def is_success(self) -> Bool:
        return self._arm.isa[_Kind[2]]()

    def is_domain_error(self) -> Bool:
        return self._arm.isa[_Kind[3]]()

    def __eq__(self, other: Self) -> Bool:
        return self.tag() == other.tag()

    def as_wire(self) -> StaticString:
        var code = self.tag()
        if code == 1:
            return "request"
        if code == 2:
            return "success"
        if code == 3:
            return "domain_error"
        if code == 4:
            return "stream_chunk"
        if code == 5:
            return "stream_end"
        if code == 6:
            return "acknowledge"
        return "cancel"

    @staticmethod
    def from_wire(value: StringSpan) -> Optional[Self]:
        if value == "request":
            return Self.request()
        if value == "success":
            return Self.success()
        if value == "domain_error":
            return Self.domain_error()
        if value == "stream_chunk":
            return Self.stream_chunk()
        if value == "stream_end":
            return Self.stream_end()
        if value == "acknowledge":
            return Self.acknowledge()
        if value == "cancel":
            return Self.cancel()
        return None


@fieldwise_init
struct _Frame(Movable):
    var error: FrameError

    def take(deinit self) -> FrameError:
        return self.error^


@fieldwise_init
struct _Json(Movable):
    var error: SchemaIssue

    def take(deinit self) -> SchemaIssue:
        return self.error^


@fieldwise_init
struct _InvalidEnvelope(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _InvalidRevision(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _UnknownKind(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _InvalidSequence(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Poisoned(ImplicitlyCopyable):
    pass


struct RpcWireError(Movable, UnsafeAuditedCapture):
    comptime Arm = Variant[
        _Frame,
        _Json,
        _InvalidEnvelope,
        OperationIdError,
        RpcCallIdError,
        _InvalidRevision,
        _UnknownKind,
        _InvalidSequence,
        _Poisoned,
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SchemaIssue]()

    @staticmethod
    def frame(var error: FrameError) -> Self:
        return Self(_Frame(error^))

    @staticmethod
    def json(var error: SchemaIssue) -> Self:
        return Self(_Json(error^))

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.json(SchemaIssue.backing(error))

    @staticmethod
    def invalid_envelope() -> Self:
        return Self(_InvalidEnvelope())

    @staticmethod
    def invalid_operation(error: OperationIdError) -> Self:
        return Self(error)

    @staticmethod
    def invalid_call(error: RpcCallIdError) -> Self:
        return Self(error)

    @staticmethod
    def invalid_revision() -> Self:
        return Self(_InvalidRevision())

    @staticmethod
    def unknown_kind() -> Self:
        return Self(_UnknownKind())

    @staticmethod
    def invalid_sequence() -> Self:
        return Self(_InvalidSequence())

    @staticmethod
    def poisoned() -> Self:
        return Self(_Poisoned())

    def is_frame(self) -> Bool:
        return self._arm.isa[_Frame]()

    def is_json(self) -> Bool:
        return self._arm.isa[_Json]()

    def is_poisoned(self) -> Bool:
        return self._arm.isa[_Poisoned]()

    def take_frame(deinit self) raises Self -> FrameError:
        if not self.is_frame():
            raise self^
        return self._arm^.unwrap[_Frame]().take()

    def take_json(deinit self) raises Self -> SchemaIssue:
        if not self.is_json():
            raise self^
        return self._arm^.unwrap[_Json]().take()


struct _Bytes:
    pass


def _freeze(
    bytes: Span[mut=False, UInt8, _], memory: PreparedMemory
) raises MemoryError -> EncodedBytes:
    var shape = Partition[_Bytes](1, size_of[ByteBuffer]())
    var plan = MemoryPlan(
        _checked_add(PreparedMemory.storage_bytes(0, 0), shape.storage_bytes()),
        backing=memory,
    )
    var pool = PreparedBytePool(
        plan.partition(shape), memory, memory, len(bytes)
    )
    var output = pool.checkout()
    output.extend(bytes)
    return EncodedBytes(output^.share(memory))


@fieldwise_init
struct RpcMetadataEntry(Movable):
    var key: EncodedBytes
    var value: EncodedBytes

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.key.try_clone(), self.value.try_clone())


@fieldwise_init
struct RpcMetadata(Movable, Sized):
    var _entries: PreparedValues[RpcMetadataEntry]
    var _memory: PreparedMemory

    @staticmethod
    def empty(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(
            PreparedValues[RpcMetadataEntry].empty(), memory.try_clone()
        )

    def __len__(self) -> Int:
        return len(self._entries)

    def entries(ref self) -> Span[mut=False, RpcMetadataEntry, origin_of(self)]:
        var rows = self._entries.as_span()
        # The immutable outer owner keeps every initialized metadata row alive.
        return Span(
            unsafe_ptr=Pointer[RpcMetadataEntry, origin_of(self)](
                unsafe_from_address=Int(rows.unsafe_ptr())
            ),
            length=len(rows),
        )

    def try_clone(self) raises MemoryError -> Self:
        var rows = PreparedValues[RpcMetadataEntry](
            self._memory, len(self._entries)
        )
        for index in range(len(self._entries)):
            rows.append(self._entries.as_span()[index].try_clone())
        return Self(rows^, self._memory.try_clone())

    def insert(mut self, key: StringSpan, value: StringSpan) raises MemoryError:
        var entry = RpcMetadataEntry(
            _freeze(key.as_bytes(), self._memory),
            _freeze(value.as_bytes(), self._memory),
        )
        var position = len(self._entries)
        var replacing = False
        for index in range(len(self._entries)):
            var order = _compare(
                self._entries.as_span()[index].key.as_span(), key.as_bytes()
            )
            if order >= 0:
                position = index
                replacing = order == 0
                break
        var next = PreparedValues[RpcMetadataEntry](
            self._memory, _checked_add(len(self._entries), Int(not replacing))
        )
        for index in range(position):
            next.append(self._entries.as_span()[index].try_clone())
        next.append(entry^)
        for index in range(position + Int(replacing), len(self._entries)):
            next.append(self._entries.as_span()[index].try_clone())
        self._entries = next^


def _policy(limits: ParseLimits) -> ParsePolicy:
    return ParsePolicy(
        limits,
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )


def _sequence(
    kind: RpcEnvelopeKind, value: Optional[UInt64]
) raises RpcWireError:
    var required = (
        kind.tag() == RpcEnvelopeKind.StreamChunk
        or kind.tag() == RpcEnvelopeKind.Acknowledge
    )
    if required != Bool(value) or (value and value.value() == 0):
        raise RpcWireError.invalid_sequence()


def _string(
    mut document: PreparedJsonDocument,
    parent: Int,
    name: StaticString,
    value: Span[mut=False, UInt8, _],
    depth: Int = 2,
) raises SchemaIssue:
    var node = document.make(ValueKind.string, depth, value)
    document.append(parent, node, name.as_bytes())


def _unsigned(
    mut document: PreparedJsonDocument,
    parent: Int,
    name: StaticString,
    value: UInt64,
) raises SchemaIssue:
    # UInt64 has at most twenty decimal digits; this stack token is copied into R.
    var token = Array[UInt8, 20](fill=0)
    var start = 20
    var remaining = value
    while True:
        start -= 1
        token[start] = UInt8(48 + remaining % 10)
        remaining //= 10
        if remaining == 0:
            break
    var node = document.make(
        ValueKind.number, 2, Span(token).as_imm()[start:20]
    )
    document.append(parent, node, name.as_bytes())


@fieldwise_init
struct RpcEnvelope(Movable, UnsafeAuditedCapture):
    var operation: OperationId
    var version: RpcVersion
    var call: RpcCallId
    var kind: RpcEnvelopeKind
    var sequence: Optional[UInt64]
    var payload: JsonValue
    var metadata: RpcMetadata

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JsonValue]()
        require_owned_capture[RpcMetadata]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.operation.try_clone(),
            self.version,
            self.call.try_clone(),
            self.kind.copy(),
            self.sequence,
            self.payload.try_clone(),
            self.metadata.try_clone(),
        )

    def into_parts(
        deinit self,
    ) -> Tuple[
        OperationId,
        RpcVersion,
        RpcCallId,
        RpcEnvelopeKind,
        Optional[UInt64],
        JsonValue,
        RpcMetadata,
    ]:
        return (
            self.operation^,
            self.version,
            self.call^,
            self.kind^,
            self.sequence,
            self.payload^,
            self.metadata^,
        )

    def encode(
        self, policy: RpcEnvelopePolicy, memory: PreparedMemory
    ) raises RpcWireError -> FrameParts:
        _sequence(self.kind, self.sequence)
        var bytes: EncodingBytes
        try:
            var document = growing_document(memory)
            var root = document.make(ValueKind.object, 1, "".as_bytes())
            _string(document, root, "call", self.call.as_str().as_bytes())
            _string(document, root, "kind", self.kind.as_wire().as_bytes())
            var metadata = document.make(ValueKind.object, 2, "".as_bytes())
            for index in range(len(self.metadata)):
                ref entry = self.metadata._entries.as_span()[index]
                var value = document.make(
                    ValueKind.string, 3, entry.value.as_span()
                )
                document.append(metadata, value, entry.key.as_span())
            document.append(root, metadata, "metadata".as_bytes())
            _string(
                document, root, "operation", self.operation.as_str().as_bytes()
            )
            var payload = document.copy_value(self.payload, 2)
            document.append(root, payload, "payload".as_bytes())
            _unsigned(document, root, "revision", UInt64(self.version.value()))
            if self.sequence:
                _unsigned(document, root, "sequence", self.sequence.value())
            var json = document^.finish(root)
            check_json_limits(json, _policy(policy.json))
            var writer = JsonWriter.new(
                JsonWriterPolicy(policy.json.bytes, policy.json.depth), memory
            )
            writer.tree(json)
            bytes = writer^.finish()
        except issue:
            raise RpcWireError.json(issue^)
        try:
            return FrameParts(bytes^, policy.frame)
        except error:
            raise RpcWireError.frame(error^)

    @staticmethod
    def decode(
        bytes: Span[mut=False, UInt8, _],
        policy: RpcEnvelopePolicy,
        memory: PreparedMemory,
    ) raises RpcWireError -> Self:
        return decode_envelope(bytes, policy, memory)


def _field(
    value: JsonValue, name: StaticString
) raises RpcWireError -> JsonValue:
    var field: Optional[JsonValue]
    try:
        field = value.field(name.as_bytes())
    except issue:
        raise RpcWireError.json(issue^)
    if not field:
        raise RpcWireError.invalid_envelope()
    return field.take()


def _text(value: JsonValue) raises RpcWireError -> StringSpan[origin_of(value)]:
    try:
        var view = value.view()
        var text = view.as_str()
        if text:
            return text.take()
    except issue:
        raise RpcWireError.json(issue^)
    raise RpcWireError.invalid_envelope()


def decode_envelope(
    bytes: Span[mut=False, UInt8, _],
    policy: RpcEnvelopePolicy,
    memory: PreparedMemory,
) raises RpcWireError -> RpcEnvelope:
    if len(bytes) > policy.json.bytes:
        raise RpcWireError.json(SchemaIssue.limit(SchemaResource.Bytes))
    var parser: JsonParser
    try:
        parser = JsonParser(memory)
    except error:
        raise RpcWireError.memory(error)
    var value: JsonValue
    try:
        value = parser.parse(bytes, _policy(policy.json))
    except issue:
        raise RpcWireError.json(issue^)
    var root_kind: Int
    try:
        root_kind = value.kind()
    except issue:
        raise RpcWireError.json(issue^)
    if root_kind != ValueKind.object:
        raise RpcWireError.invalid_envelope()
    var sequence_field: Optional[JsonValue]
    try:
        sequence_field = value.field("sequence".as_bytes())
    except issue:
        raise RpcWireError.json(issue^)
    if len(value) != 6 + Int(Bool(sequence_field)):
        raise RpcWireError.invalid_envelope()
    # Required names plus exact cardinality reject every unrecognized property.
    var op = _field(value, "operation")
    var revision = _field(value, "revision")
    var correlation = _field(value, "call")
    var role = _field(value, "kind")
    var payload = _field(value, "payload")
    var metadata_json = _field(value, "metadata")
    var operation: OperationId
    var operation_bytes: EncodedBytes
    var operation_text = _text(op)
    try:
        operation_bytes = _freeze(operation_text.as_bytes(), memory)
    except error:
        raise RpcWireError.memory(error)
    try:
        operation = OperationId.from_bytes(operation_bytes^)
    except error:
        raise RpcWireError.invalid_operation(error)
    var number: UInt64
    try:
        number = revision.as_u64()
    except _:
        raise RpcWireError.invalid_revision()
    if number == 0 or number > UInt64(UInt32.max):
        raise RpcWireError.invalid_revision()
    var version: RpcVersion
    try:
        version = RpcVersion(UInt32(number))
    except _:
        raise RpcWireError.invalid_revision()
    var call: RpcCallId
    var call_bytes: EncodedBytes
    var correlation_text = _text(correlation)
    try:
        call_bytes = _freeze(correlation_text.as_bytes(), memory)
    except error:
        raise RpcWireError.memory(error)
    try:
        call = RpcCallId.from_bytes(call_bytes^)
    except error:
        raise RpcWireError.invalid_call(error)
    var role_text: type_of(role.view().as_str())
    try:
        role_text = role.view().as_str()
    except issue:
        raise RpcWireError.json(issue^)
    if not role_text:
        raise RpcWireError.unknown_kind()
    var kind = RpcEnvelopeKind.from_wire(role_text.value())
    if not kind:
        raise RpcWireError.unknown_kind()
    var sequence: Optional[UInt64] = None
    if sequence_field:
        try:
            sequence = sequence_field.value().as_u64()
        except _:
            raise RpcWireError.invalid_sequence()
    _sequence(kind.value(), sequence)
    var metadata: RpcMetadata
    try:
        metadata = RpcMetadata.empty(memory)
    except error:
        raise RpcWireError.memory(error)
    var metadata_kind: Int
    try:
        metadata_kind = metadata_json.kind()
    except issue:
        raise RpcWireError.json(issue^)
    if metadata_kind != ValueKind.object:
        raise RpcWireError.invalid_envelope()
    for index in range(len(metadata_json)):
        var item: JsonValue
        try:
            item = metadata_json.child(index)
        except issue:
            raise RpcWireError.json(issue^)
        var text = _text(item)
        var key: type_of(item.member_name())
        try:
            key = item.member_name()
        except issue:
            raise RpcWireError.json(issue^)
        try:
            metadata.insert(StringSpan(unsafe_from_utf8=key), text)
        except error:
            raise RpcWireError.memory(error)
    return RpcEnvelope(
        operation^, version, call^, kind.take(), sequence, payload^, metadata^
    )


def encode_request(
    spec: RpcOperationSpec,
    call: RpcCallId,
    payload: JsonValue,
    policy: RpcEnvelopePolicy,
    memory: PreparedMemory,
) raises RpcWireError -> EncodedBytes:
    var envelope: RpcEnvelope
    try:
        envelope = RpcEnvelope(
            spec.id.try_clone(),
            spec.version,
            call.try_clone(),
            RpcEnvelopeKind.request(),
            None,
            payload.try_clone(),
            RpcMetadata.empty(memory),
        )
    except error:
        raise RpcWireError.memory(error)
    var frame = envelope.encode(policy, memory)
    var bytes: EncodingBytes
    try:
        bytes = frame^.into_bytes()
    except error:
        raise RpcWireError.frame(error^)
    try:
        return _freeze(bytes.as_slice(), memory)
    except error:
        raise RpcWireError.frame(FrameError.backing(error))
