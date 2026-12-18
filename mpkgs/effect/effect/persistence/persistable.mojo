"""Stable input identity and strict versioned stored outcomes; no store capture."""
from std.utils import Variant
from ..data.primary_key import (
    KeyDomain,
    KeyNamespace,
    StableKey,
    PreparedKeySegments,
    PreparedKeyError,
)
from ..schema.codec_parts.boxed import BoxedPureCodec
from ..schema.variants.outcomes import StoredOutcomeCodec, stored_outcome_codec
from ..schema.variants.outcome_values import StoredOutcome
from ..schema.json import JsonValue, JsonParser, ValueKind
from ..schema.document import growing_document
from ..schema.context import (
    ParseLimits,
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from ..schema.issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..schema.validation import check_json_limits
from ..schema.owned_writer import JsonWriter
from ..schema.writer import JsonWriterPolicy
from ..schema.issue import SchemaResource
from ..core.encoded import EncodedBytes
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..encoding.owned import EncodingBytes
from ..encoding.bytes import PreparedBytePool, ByteBuffer
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedErasedLease,
    MemoryPlan,
    Partition,
    _checked_add,
)
from .version import RecordVersion, RecordVersionError
from std.sys import size_of


@fieldwise_init
struct RecordPolicy(Movable):
    var _version: RecordVersion
    var _limits: ParseLimits

    @staticmethod
    def new(var version: RecordVersion, limits: ParseLimits) -> Self:
        return Self(version^, limits)

    def version(ref self) -> ref[self] RecordVersion:
        return self._version

    def limits(self) -> ParseLimits:
        return self._limits

    def into_parts(deinit self) -> Tuple[RecordVersion, ParseLimits]:
        return self._version^, self._limits


@fieldwise_init
struct _Codec(Movable):
    var issue: SchemaIssue

    def take(deinit self) -> SchemaIssue:
        return self.issue^


@fieldwise_init
struct _VersionMismatch(ImplicitlyCopyable):
    pass


struct PersistedRecordError(Movable, UnsafeAuditedCapture):
    var _arm: Variant[_Codec, _VersionMismatch]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SchemaIssue]()

    def __init__(out self, var arm: Variant[_Codec, _VersionMismatch]):
        self._arm = arm^

    @staticmethod
    def codec(var issue: SchemaIssue) -> Self:
        return Self(_Codec(issue^))

    @staticmethod
    def version_mismatch() -> Self:
        return Self(_VersionMismatch())

    def is_codec(self) -> Bool:
        return self._arm.isa[_Codec]()

    def is_version_mismatch(self) -> Bool:
        return self._arm.isa[_VersionMismatch]()

    def into_parts(deinit self) -> Variant[_Codec, _VersionMismatch]:
        return self._arm^

    def take_codec(deinit self) raises Self -> SchemaIssue:
        if not self.is_codec():
            raise self^
        var arm = self._arm^
        return arm^.unwrap[_Codec]().take()


struct _ByteCells:
    pass


def _freeze(
    bytes: EncodingBytes, memory: PreparedMemory
) raises MemoryError -> EncodedBytes:
    var cells = Partition[_ByteCells](1, size_of[ByteBuffer]())
    var plan = MemoryPlan(
        _checked_add(PreparedMemory.storage_bytes(0, 0), cells.storage_bytes()),
        backing=memory,
    )
    var pool = PreparedBytePool(
        plan.partition(cells), memory, memory, len(bytes.as_slice())
    )
    var output = pool.checkout()
    output.extend(bytes.as_slice())
    return EncodedBytes(output^.share(memory))


def _missing(name: StaticString) -> SchemaIssue:
    var issue = SchemaIssue(SchemaIssueKind.missing_field)
    issue.detail = IssueSegment.field(name)
    return issue^


@fieldwise_init
struct Persistable[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
](Movable, UnsafeAuditedCapture):
    var namespace: KeyNamespace[Self.D]
    var version: RecordVersion
    var key_segments: SharedErasedLease
    var _key: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.I
    ) thin raises PreparedKeyError -> PreparedKeySegments
    var outcome: StoredOutcomeCodec[
        BoxedPureCodec[Self.A, JsonValue], BoxedPureCodec[Self.E, JsonValue]
    ]
    var limits: ParseLimits
    var memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.I]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def new[
        F: def(Self.I) raises PreparedKeyError -> PreparedKeySegments
    ](
        var namespace: KeyNamespace[Self.D],
        var version: RecordVersion,
        var key_segments: F,
        var success: BoxedPureCodec[Self.A, JsonValue],
        var error: BoxedPureCodec[Self.E, JsonValue],
        limits: ParseLimits,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        require_owned_capture[F]()
        var outcome = stored_outcome_codec(success^, error^, limits, memory)
        try:
            var callback = (
                memory.reserve[F]().initialize(key_segments^).erase().share()
            )
            return Self(
                namespace^,
                version^,
                callback^,
                Self._call_key[F],
                outcome^,
                limits,
                memory.try_clone(),
            )
        except failure:
            raise SchemaIssue.backing(failure)

    @staticmethod
    def with_policy[
        F: def(Self.I) raises PreparedKeyError -> PreparedKeySegments
    ](
        var namespace: KeyNamespace[Self.D],
        var policy: RecordPolicy,
        var key_segments: F,
        var success: BoxedPureCodec[Self.A, JsonValue],
        var error: BoxedPureCodec[Self.E, JsonValue],
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        var (version, limits) = policy^.into_parts()
        return Self.new[F](
            namespace^,
            version^,
            key_segments^,
            success^,
            error^,
            limits,
            memory,
        )

    @staticmethod
    def _call_key[
        F: def(Self.I) raises PreparedKeyError -> PreparedKeySegments
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin], input: Self.I
    ) raises PreparedKeyError -> PreparedKeySegments:
        return pointer.unsafe_bitcast[F]()[](input)

    def key(self, input: Self.I) raises PreparedKeyError -> StableKey[Self.D]:
        var segments = self._key(self.key_segments._unsafe_data(), input)
        return StableKey[Self.D].new(self.namespace, segments, self.memory)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.namespace.try_clone(),
            self.version.try_clone(),
            self.key_segments.try_clone(),
            self._key,
            self.outcome.try_clone(),
            self.limits,
            self.memory.try_clone(),
        )

    def encode(
        self, value: StoredOutcome[Self.A, Self.E]
    ) raises SchemaIssue -> EncodedBytes:
        var encoded = self.outcome.encode_ref(value)
        var document = growing_document(self.memory)
        var root = document.make(
            ValueKind.object, 1, Span[mut=False, UInt8, ImmStaticOrigin]()
        )
        var version = document.make(
            ValueKind.string, 2, self.version.as_str().as_bytes()
        )
        document.append(root, version, StringSpan("record_version").as_bytes())
        var outcome = document.copy_value(encoded, 2)
        document.append(root, outcome, StringSpan("outcome").as_bytes())
        var record = document^.finish(root)
        check_json_limits(
            record,
            ParsePolicy(
                self.limits,
                SchemaErrorMode.first(),
                UnknownFields.reject(),
                DuplicateFields.reject(),
            ),
        )
        var writer = JsonWriter.new(
            JsonWriterPolicy(self.limits.bytes, self.limits.depth), self.memory
        )
        writer.tree(record)
        var bytes = writer^.finish()
        try:
            return _freeze(bytes, self.memory)
        except failure:
            raise SchemaIssue.backing(failure)

    def decode(
        self, bytes: EncodedBytes
    ) raises PersistedRecordError -> StoredOutcome[Self.A, Self.E]:
        return self.decode(bytes.as_span())

    def decode(
        self, bytes: Span[mut=False, UInt8, _]
    ) raises PersistedRecordError -> StoredOutcome[Self.A, Self.E]:
        if len(bytes) > self.limits.bytes:
            raise PersistedRecordError.codec(
                SchemaIssue.limit(SchemaResource.Bytes)
            )
        var encoded: JsonValue
        try:
            var parser: JsonParser
            try:
                parser = JsonParser(self.memory)
            except failure:
                raise SchemaIssue.backing(failure)
            encoded = parser.parse(
                bytes,
                ParsePolicy(
                    self.limits,
                    SchemaErrorMode.first(),
                    UnknownFields.reject(),
                    DuplicateFields.reject(),
                ),
            )
            if encoded.kind() != ValueKind.object:
                raise SchemaIssue(
                    SchemaIssueKind.type_mismatch,
                    0,
                    ValueKind.object,
                    encoded.kind(),
                )
            for index in range(encoded.count()):
                var field = encoded.child(index)
                var name = StringSpan(unsafe_from_utf8=field.member_name())
                if name != "record_version" and name != "outcome":
                    var issue = SchemaIssue(SchemaIssueKind.unknown_field)
                    var field_name = field.member_name()
                    try:
                        issue.detail = IssueSegment.owned_field(
                            field_name, self.memory
                        )
                        issue.prepend_owned(
                            IssueSegment.owned_field(field_name, self.memory),
                            self.memory,
                        )
                    except failure:
                        raise SchemaIssue.backing(failure)
                    raise issue^
        except issue:
            raise PersistedRecordError.codec(issue^)
        var version: Optional[JsonValue]
        try:
            version = encoded.field(StringSpan("record_version").as_bytes())
        except issue:
            raise PersistedRecordError.codec(issue^)
        if not version:
            raise PersistedRecordError.codec(_missing("record_version"))
        var version_kind: Int
        var version_matches: Bool
        try:
            version_kind = version.value().kind()
        except issue:
            raise PersistedRecordError.codec(issue^)
        if version_kind != ValueKind.string:
            raise PersistedRecordError.version_mismatch()
        try:
            version_matches = (
                StringSpan(unsafe_from_utf8=version.value().text())
                == self.version.as_str()
            )
        except issue:
            raise PersistedRecordError.codec(issue^)
        if not version_matches:
            raise PersistedRecordError.version_mismatch()
        try:
            var outcome = encoded.field(StringSpan("outcome").as_bytes())
            if not outcome:
                raise _missing("outcome")
            return self.outcome.decode_ref(outcome.value())
        except issue:
            raise PersistedRecordError.codec(issue^)
