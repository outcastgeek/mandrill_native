"""Typed event schemas over the existing schema-bound binary representation."""
from std.utils import Variant
from std.sys import size_of
from .types import (
    EventGroupId,
    EventTag,
    EventVersion,
    EventJournalId,
    AggregateId,
    EventId,
    EventEnvelope,
    EncodedEventOutcome,
)
from .group import EventMetadataView
from .definition_view import EventDefinitionView
from ..schema.codec_parts.boxed import BoxedPureCodec
from ..schema.json import JsonValue
from ..encoding.schema_binary import (
    SchemaBinary,
    BinaryIdentity,
    BinaryLimits,
    BinaryError,
)
from ..encoding.bytes import PreparedBytePool, ByteBuffer
from ..encoding.owned import EncodingBytes
from ..core.encoded import EncodedBytes
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    _checked_add,
)
from ..time.duration import UtcMillis


@fieldwise_init
struct _Tag[tag: Int](ImplicitlyCopyable):
    pass


struct EventCodecError(Movable, UnsafeAuditedCapture):
    comptime Arms = Variant[BinaryError, _Tag[1], _Tag[2], _Tag[3], _Tag[4]]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[BinaryError]()

    @staticmethod
    def binary(var error: BinaryError) -> Self:
        return Self(error^)

    @staticmethod
    def group_mismatch() -> Self:
        return Self(_Tag[1]())

    @staticmethod
    def tag_mismatch() -> Self:
        return Self(_Tag[2]())

    @staticmethod
    def version_mismatch() -> Self:
        return Self(_Tag[3]())

    @staticmethod
    def missing_outcome() -> Self:
        return Self(_Tag[4]())

    def is_binary(self) -> Bool:
        return self._arm.isa[BinaryError]()

    def is_group_mismatch(self) -> Bool:
        return self._arm.isa[_Tag[1]]()

    def is_tag_mismatch(self) -> Bool:
        return self._arm.isa[_Tag[2]]()

    def is_version_mismatch(self) -> Bool:
        return self._arm.isa[_Tag[3]]()

    def is_missing_outcome(self) -> Bool:
        return self._arm.isa[_Tag[4]]()

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


@fieldwise_init
struct EventShape(Movable):
    var group: EventGroupId
    var tag: EventTag
    var version: EventVersion

    def into_parts(deinit self) -> Tuple[EventGroupId, EventTag, EventVersion]:
        return self.group^, self.tag^, self.version


@fieldwise_init
struct EventCodecs[
    P: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable):
    var payload: BoxedPureCodec[Self.P, JsonValue]
    var success: BoxedPureCodec[Self.A, JsonValue]
    var error: BoxedPureCodec[Self.E, JsonValue]

    def into_parts(
        deinit self,
    ) -> Tuple[
        BoxedPureCodec[Self.P, JsonValue],
        BoxedPureCodec[Self.A, JsonValue],
        BoxedPureCodec[Self.E, JsonValue],
    ]:
        return self.payload^, self.success^, self.error^


@fieldwise_init
struct EventBinaryFormats(Movable):
    var payload: BinaryIdentity
    var success: BinaryIdentity
    var error: BinaryIdentity
    var limits: BinaryLimits

    def into_parts(
        deinit self,
    ) -> Tuple[BinaryIdentity, BinaryIdentity, BinaryIdentity, BinaryLimits]:
        return self.payload^, self.success^, self.error^, self.limits


struct _ImmutableBytes:
    pass


def _freeze(
    bytes: EncodingBytes, memory: PreparedMemory
) raises EventCodecError -> EncodedBytes:
    # SchemaBinary already produced the wire bytes. This only publishes an
    # immutable owner through the existing R-backed byte inventory.
    try:
        var shape = Partition[_ImmutableBytes](1, size_of[ByteBuffer]())
        var plan = MemoryPlan(
            _checked_add(
                PreparedMemory.storage_bytes(0, 0), shape.storage_bytes()
            ),
            backing=memory,
        )
        var pool = PreparedBytePool(
            plan.partition(shape), memory, memory, len(bytes)
        )
        var output = pool.checkout()
        output.extend(bytes.as_slice())
        return EncodedBytes(output^.share(memory))
    except error:
        raise EventCodecError.binary(BinaryError.backing(error))


def _binary[
    T: Movable & Deinitable
](
    codec: BoxedPureCodec[T, JsonValue],
    var identity: BinaryIdentity,
    limits: BinaryLimits,
) raises EventCodecError -> SchemaBinary:
    try:
        return SchemaBinary.new(codec.ast().try_clone(), identity^, limits)
    except error:
        raise EventCodecError.binary(BinaryError.backing(error))


def _encode[
    T: Movable & Deinitable
](
    binary: SchemaBinary,
    codec: BoxedPureCodec[T, JsonValue],
    value: T,
    memory: PreparedMemory,
) raises EventCodecError -> EncodedBytes:
    var bytes: EncodingBytes
    try:
        bytes = binary.encode_typed(codec, value, memory)
    except error:
        raise EventCodecError.binary(error^)
    return _freeze(bytes, memory)


@fieldwise_init
struct EventDefinition[
    P: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](EventDefinitionView, EventMetadataView, UnsafeAuditedCapture):
    comptime Payload = Self.P
    comptime Success = Self.A
    comptime Error = Self.E
    var _group: EventGroupId
    var _tag: EventTag
    var _version: EventVersion
    var _payload: BoxedPureCodec[Self.P, JsonValue]
    var _success: BoxedPureCodec[Self.A, JsonValue]
    var _error: BoxedPureCodec[Self.E, JsonValue]
    var _payload_binary: SchemaBinary
    var _success_binary: SchemaBinary
    var _error_binary: SchemaBinary
    var _memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        # The three binary descriptors retain the same codec AST owners and
        # explicitly selected immutable format identities; no R value is held.

    @staticmethod
    def new(
        var shape: EventShape,
        var codecs: EventCodecs[Self.P, Self.A, Self.E],
        var formats: EventBinaryFormats,
        memory: PreparedMemory,
    ) raises EventCodecError -> Self:
        var group, tag, version = shape^.into_parts()
        var payload, success, error = codecs^.into_parts()
        var payload_id, success_id, error_id, limits = formats^.into_parts()
        var payload_binary = _binary(payload, payload_id^, limits)
        var success_binary = _binary(success, success_id^, limits)
        var error_binary = _binary(error, error_id^, limits)
        var selected: PreparedMemory
        try:
            selected = memory.try_clone()
        except failure:
            raise EventCodecError.binary(BinaryError.backing(failure))
        return Self(
            group^,
            tag^,
            version,
            payload^,
            success^,
            error^,
            payload_binary^,
            success_binary^,
            error_binary^,
            selected^,
        )

    def definition(
        ref self,
    ) -> ref[self] EventDefinition[Self.P, Self.A, Self.E]:
        return self

    def group(ref self) -> ref[self] EventGroupId:
        return self._group

    def tag(ref self) -> ref[self] EventTag:
        return self._tag

    def version(self) -> EventVersion:
        return self._version

    def try_clone_memory(self) raises MemoryError -> Self:
        """Retain the same typed codec/format owners; invoke no application codec.
        """
        return Self(
            self._group.try_clone(),
            self._tag.try_clone(),
            self._version,
            self._payload.try_clone(),
            self._success.try_clone(),
            self._error.try_clone(),
            self._payload_binary.try_clone_memory(),
            self._success_binary.try_clone_memory(),
            self._error_binary.try_clone_memory(),
            self._memory.try_clone(),
        )

    def try_clone(self) raises EventCodecError -> Self:
        var group: EventGroupId
        var tag: EventTag
        var payload: BoxedPureCodec[Self.P, JsonValue]
        var success: BoxedPureCodec[Self.A, JsonValue]
        var error: BoxedPureCodec[Self.E, JsonValue]
        var memory: PreparedMemory
        try:
            group = self._group.try_clone()
            tag = self._tag.try_clone()
            payload = self._payload.try_clone()
            success = self._success.try_clone()
            error = self._error.try_clone()
            memory = self._memory.try_clone()
        except failure:
            raise EventCodecError.binary(BinaryError.backing(failure))
        var payload_binary: SchemaBinary
        var success_binary: SchemaBinary
        var error_binary: SchemaBinary
        try:
            payload_binary = self._payload_binary.try_clone()
            success_binary = self._success_binary.try_clone()
            error_binary = self._error_binary.try_clone()
        except failure:
            raise EventCodecError.binary(failure^)
        return Self(
            group^,
            tag^,
            self._version,
            payload^,
            success^,
            error^,
            payload_binary^,
            success_binary^,
            error_binary^,
            memory^,
        )

    def _validate(self, envelope: EventEnvelope) raises EventCodecError:
        if envelope.group != self._group:
            raise EventCodecError.group_mismatch()
        if envelope.tag != self._tag:
            raise EventCodecError.tag_mismatch()
        if envelope.version != self._version:
            raise EventCodecError.version_mismatch()

    def decode_payload(
        self, envelope: EventEnvelope
    ) raises EventCodecError -> Self.P:
        self._validate(envelope)
        try:
            return self._payload_binary.decode_typed(
                self._payload, envelope.payload.as_span(), self._memory
            )
        except failure:
            raise EventCodecError.binary(failure^)

    def decode_outcome(
        self, envelope: EventEnvelope
    ) raises EventCodecError -> Outcome[Self.A, Self.E]:
        self._validate(envelope)
        if not envelope.outcome:
            raise EventCodecError.missing_outcome()
        ref outcome = envelope.outcome.value()
        if outcome.kind.is_succeeded():
            try:
                return .success(
                    self._success_binary.decode_typed(
                        self._success, outcome.payload.as_span(), self._memory
                    )
                )
            except failure:
                raise EventCodecError.binary(failure^)
        try:
            return .failure(
                self._error_binary.decode_typed(
                    self._error, outcome.payload.as_span(), self._memory
                )
            )
        except failure:
            raise EventCodecError.binary(failure^)

    def encode_outcome(
        self, outcome: Outcome[Self.A, Self.E]
    ) raises EventCodecError -> EncodedEventOutcome:
        def success(
            value: Self.A,
        ) {self} -> Outcome[EncodedEventOutcome, EventCodecError]:
            try:
                return .success(
                    EncodedEventOutcome.succeeded(
                        _encode(
                            self._success_binary,
                            self._success,
                            value,
                            self._memory,
                        )
                    )
                )
            except failure:
                return .failure(failure^)

        def failure(
            value: Self.E,
        ) {self} -> Outcome[EncodedEventOutcome, EventCodecError]:
            try:
                return .success(
                    EncodedEventOutcome.failed(
                        _encode(
                            self._error_binary, self._error, value, self._memory
                        )
                    )
                )
            except issue:
                return .failure(issue^)

        return outcome.visit(success, failure).take()

    def _envelope(
        self,
        var journal: EventJournalId,
        var aggregate: AggregateId,
        var id: EventId,
        payload: Self.P,
        var outcome: Optional[EncodedEventOutcome],
        occurred_at: UtcMillis,
    ) raises EventCodecError -> EventEnvelope:
        var bytes = _encode(
            self._payload_binary, self._payload, payload, self._memory
        )
        try:
            return EventEnvelope(
                journal^,
                aggregate^,
                id^,
                self._group.try_clone(),
                self._tag.try_clone(),
                self._version,
                bytes^,
                outcome^,
                occurred_at,
            )
        except failure:
            raise EventCodecError.binary(BinaryError.backing(failure))

    def envelope(
        self,
        var journal: EventJournalId,
        var aggregate: AggregateId,
        var id: EventId,
        payload: Self.P,
        none: NoneType,
        occurred_at: UtcMillis,
    ) raises EventCodecError -> EventEnvelope:
        return self._envelope(
            journal^, aggregate^, id^, payload, None, occurred_at
        )

    def envelope(
        self,
        var journal: EventJournalId,
        var aggregate: AggregateId,
        var id: EventId,
        payload: Self.P,
        outcome: Outcome[Self.A, Self.E],
        occurred_at: UtcMillis,
    ) raises EventCodecError -> EventEnvelope:
        # Payload encoding precedes outcome encoding as in the reference.
        var bytes = _encode(
            self._payload_binary, self._payload, payload, self._memory
        )
        var encoded = self.encode_outcome(outcome)
        try:
            return EventEnvelope(
                journal^,
                aggregate^,
                id^,
                self._group.try_clone(),
                self._tag.try_clone(),
                self._version,
                bytes^,
                Optional(encoded^),
                occurred_at,
            )
        except failure:
            raise EventCodecError.binary(BinaryError.backing(failure))
