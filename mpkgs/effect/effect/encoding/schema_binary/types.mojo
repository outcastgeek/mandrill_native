"""Prepared schema binary identity, explicit limits and typed causes."""
from ...schema.issue import (
    SchemaIssue,
    SchemaIssueKind,
    SchemaResource,
    IssueSegment,
)
from ...memory.storage import MemoryError, SharedSlot, PreparedMemory
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..owned import EncodingBytes
from ..bytes import SharedPreparedBytes
from ...schema.prepared_array import SharedPreparedJsonArray
from std.collections.string import StringSpan

comptime SCHEMA_BINARY_FORMAT_VERSION = 1


struct BinaryError(Movable, UnsafeAuditedCapture, Writable):
    var code: Int
    var offset: Int
    var needed: Int
    var expected: UInt64
    var actual: UInt64
    var memory: Optional[MemoryError]
    var issue: Optional[SchemaIssue]
    var resource: Int
    var _duplicate: Optional[EncodingBytes]
    var failures: Optional[PreparedValues[BinaryError]]
    var prepared_failures: Optional[SharedPreparedJsonArray[BinaryError]]
    var _prepared_duplicate: Optional[IssueSegment]

    comptime empty_schema_name = 1
    comptime unsupported_format = 2
    comptime schema_name_mismatch = 3
    comptime schema_version_mismatch = 4
    comptime codec_schema_mismatch = 5
    comptime unsupported_opaque = 6
    comptime unsupported_grapheme_length = 7
    comptime unresolved_reference = 8
    comptime invalid_tag = 9
    comptime invalid_union_index = 10
    comptime invalid_utf8 = 11
    comptime invalid_number = 12
    comptime truncated = 13
    comptime trailing_bytes = 14
    comptime length_overflow = 15
    comptime limit_exceeded = 16
    comptime memory_refused = 17
    comptime schema_failed = 18
    comptime duplicate_key_error = 19
    comptime no_union_variant = 20
    comptime prepared_no_union_variant = 21
    comptime prepared_duplicate_key_error = 22

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: recursive edges contain only this closed typed error family;
        # external issue/text owners are independently audited here.
        require_owned_capture[SchemaIssue]()
        require_owned_capture[EncodingBytes]()

    def __init__(
        out self,
        code: Int,
        offset: Int = 0,
        needed: Int = 0,
        expected: UInt64 = 0,
        actual: UInt64 = 0,
    ):
        self.code = code
        self.offset = offset
        self.needed = needed
        self.expected = expected
        self.actual = actual
        self.memory = None
        self.issue = None
        self.resource = 0
        self._duplicate = None
        self.failures = None
        self.prepared_failures = None
        self._prepared_duplicate = None

    def duplicate_key(
        self,
    ) -> Optional[Span[mut=False, UInt8, origin_of(self)]]:
        if self._prepared_duplicate:
            var text = self._prepared_duplicate.value().text().as_bytes()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(text.unsafe_ptr())
                ),
                length=len(text),
            )
        if case .some(ref value) = self._duplicate:
            var text = value.as_slice()
            # SAFETY: this error owns the copied duplicate diagnostic bytes.
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(text.unsafe_ptr())
                ),
                length=len(text),
            )
        return None

    @staticmethod
    def duplicate(var text: EncodingBytes) -> Self:
        var error = Self(Self.duplicate_key_error)
        error._duplicate = text^
        return error^

    @staticmethod
    def limited(resource: Int) -> Self:
        var error = Self(Self.limit_exceeded)
        error.resource = resource
        return error^

    @staticmethod
    def backing(error: MemoryError) -> Self:
        var failure = Self(Self.memory_refused)
        failure.memory = error.copy()
        return failure^

    @staticmethod
    def schema(var issue: SchemaIssue) -> Self:
        var failure = Self(Self.schema_failed)
        failure.issue = issue^
        return failure^

    @staticmethod
    def backing_issue(var issue: SchemaIssue) -> Self:
        if issue.kind == SchemaIssueKind.memory_refused and issue.memory:
            return Self.backing(issue.memory.take())
        if issue.kind == SchemaIssueKind.byte_limit:
            return Self.limited(SchemaResource.Bytes)
        if issue.kind == SchemaIssueKind.depth_limit:
            return Self.limited(SchemaResource.Depth)
        if issue.kind == SchemaIssueKind.node_limit:
            return Self.limited(SchemaResource.Steps)
        if issue.kind == SchemaIssueKind.collection_limit:
            return Self.limited(SchemaResource.Width)
        if issue.kind == SchemaIssueKind.issue_limit:
            return Self.limited(SchemaResource.Issues)
        return Self.schema(issue^)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "BinaryError(code=", self.code, ", offset=", self.offset, ")"
        )


struct BinaryLimits(ImplicitlyCopyable):
    var bytes: Int
    var depth: Int
    var nodes: Int
    var collection: Int
    var steps: Int

    def __init__(
        out self,
        bytes: Int,
        depth: Int,
        nodes: Int,
        collection: Int,
        steps: Int,
    ) raises BinaryError:
        if (
            bytes <= 0
            or depth <= 0
            or nodes <= 0
            or collection <= 0
            or steps <= 0
        ):
            raise BinaryError.schema(
                SchemaIssue(SchemaIssueKind.invalid_definition)
            )
        self.bytes = bytes
        self.depth = depth
        self.nodes = nodes
        self.collection = collection
        self.steps = steps


struct _IdentityName(Movable, Sized):
    var _unsafe_prepared: Optional[SharedPreparedBytes]
    var _unsafe_ordinary: Optional[SharedSlot[EncodingBytes]]

    def __init__(
        out self,
        *,
        var unsafe_prepared: Optional[SharedPreparedBytes],
        var unsafe_ordinary: Optional[SharedSlot[EncodingBytes]],
    ):
        self._unsafe_prepared = unsafe_prepared^
        self._unsafe_ordinary = unsafe_ordinary^

    def __len__(self) -> Int:
        if self._unsafe_prepared:
            return len(self._unsafe_prepared.value())
        return len(self._unsafe_ordinary.value().value())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self._unsafe_prepared:
            var text = self._unsafe_prepared.value().as_span()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(text.unsafe_ptr())
                ),
                length=len(text),
            )
        var text = self._unsafe_ordinary.value().value().as_slice()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(text.unsafe_ptr())
            ),
            length=len(text),
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._unsafe_prepared:
            return Self(
                unsafe_prepared=self._unsafe_prepared.value().try_clone(),
                unsafe_ordinary=None,
            )
        return Self(
            unsafe_prepared=None,
            unsafe_ordinary=self._unsafe_ordinary.value().try_clone(),
        )


def _identity_check(
    name: Span[mut=False, UInt8, _], version: UInt64
) raises BinaryError:
    if len(name) == 0:
        raise BinaryError(BinaryError.empty_schema_name)
    if version == 0:
        raise BinaryError.schema(
            SchemaIssue(SchemaIssueKind.invalid_definition)
        )
    try:
        _ = StringSpan(from_utf8=name)
    except:
        raise BinaryError(BinaryError.invalid_utf8)


struct BinaryIdentity(Movable):
    """Exact nonempty UTF-8 schema name and a nonzero u64 version."""

    var _name: _IdentityName
    var _unsafe_version: UInt64

    def __init__(
        out self, var name: SharedPreparedBytes, version: UInt64
    ) raises BinaryError:
        _identity_check(name.as_span(), version)
        self._name = _IdentityName(unsafe_prepared=name^, unsafe_ordinary=None)
        self._unsafe_version = version

    def __init__(
        out self, var name: _IdentityName, version: UInt64
    ) raises BinaryError:
        _identity_check(name.as_span(), version)
        self._name = name^
        self._unsafe_version = version

    def __init__(
        out self, *, var unsafe_name: _IdentityName, unsafe_version: UInt64
    ):
        """Internal retention bridge for an already validated immutable identity.

        The caller must retain the exact validated name owner and nonzero version;
        this constructor performs no decoding, validation or allocation.
        """
        self._name = unsafe_name^
        self._unsafe_version = unsafe_version

    def try_clone_memory(self) raises MemoryError -> Self:
        return Self(
            unsafe_name=self._name.try_clone(),
            unsafe_version=self._unsafe_version,
        )

    @staticmethod
    def new(
        var name: SharedPreparedBytes, version: UInt64
    ) raises BinaryError -> Self:
        return Self(name^, version)

    @staticmethod
    def new(
        name: Span[mut=False, UInt8, _], version: UInt64, memory: PreparedMemory
    ) raises BinaryError -> Self:
        _identity_check(name, version)
        var retained: _IdentityName
        try:
            var bytes = EncodingBytes(memory)
            bytes.extend(name)
            var owner = (
                memory.reserve[EncodingBytes]().initialize(bytes^).share()
            )
            retained = _IdentityName(
                unsafe_prepared=None, unsafe_ordinary=owner^
            )
        except error:
            raise BinaryError.backing(error)
        return Self(retained^, version)

    def try_clone(self) raises BinaryError -> Self:
        var name: _IdentityName
        try:
            name = self._name.try_clone()
        except error:
            raise BinaryError.backing(error)
        return Self(name^, self._unsafe_version)

    def name(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self._name.as_span()
        # SAFETY: the identity retains immutable name storage across the view.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr()),
            ),
            length=len(bytes),
        )

    def version(self) -> UInt64:
        return self._unsafe_version
