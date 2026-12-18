"""Canonical namespaced identities with physically admitted shared byte owners."""
from std.collections import Array
from std.memory import unsafe_memcpy
from std.sys import size_of
from std.builtin.comparable import Equatable
from std.hash import Hashable, Hasher
from std.collections.string import StringSpan
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.text_validation import validated_nonblank
from ..core.encoded import EncodedValue
from ..encoding.bytes import (
    PreparedBytePool,
    PreparedBytes,
    SharedPreparedBytes,
    ByteBuffer,
    _Inventory,
)
from ..memory.buffer import PreparedValues
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    BufferLease,
    SharedSlot,
    MemoryError,
    Region,
)


trait KeyDomain:
    """The stable domain tag is part of serialized identity, not a process hash.
    """

    comptime TAG: String


@fieldwise_init
struct KeyError(Copyable, Movable, Writable):
    var code: Int
    comptime EmptyDomain = 1
    comptime EmptyNamespace = 2
    comptime LengthOverflow = 3
    comptime AllocationFailed = 4
    comptime Truncated = 5
    comptime UnsupportedVersion = 6
    comptime WrongDomain = 7
    comptime InvalidUtf8 = 8
    comptime InvalidSegment = 9
    comptime TrailingBytes = 10


@fieldwise_init
struct PreparedKeyError(Movable, Writable):
    """Validation and original physical backing refusal remain distinct."""

    var key: Optional[KeyError]
    var memory: Optional[MemoryError]

    @staticmethod
    def invalid(error: KeyError) -> Self:
        return Self(error.copy(), None)

    @staticmethod
    def refused(var error: MemoryError) -> Self:
        return Self(None, error^)


def _copy_bytes(
    source: Span[mut=False, UInt8, _], memory: PreparedMemory
) raises MemoryError -> SharedSlot[BufferLease]:
    var owner = memory.reserve[BufferLease]()
    var count = len(source)
    var buffer = memory.allocate_bytes(count, alignment=1)
    if count > 0:
        var dest = Pointer[UInt8, MutUnsafeUntrackedOrigin](
            unsafe_from_address=buffer.address()
        )
        unsafe_memcpy(dest=dest, src=source.unsafe_ptr(), count=count)
        _ = buffer.address()
    return owner^.initialize(buffer^).share()


def _bytes(
    owner: SharedSlot[BufferLease],
) -> Span[mut=False, UInt8, origin_of(owner)]:
    # SAFETY: the immutable counted owner retains the actual byte allocation.
    return Span(
        unsafe_ptr=Pointer[UInt8, origin_of(owner)](
            unsafe_from_address=owner.value().address()
        ),
        length=len(owner.value()),
    )


def _utf8(input: Span[mut=False, UInt8, _]) raises KeyError:
    try:
        _ = StringSpan(from_utf8=input)
    except:
        raise KeyError(KeyError.InvalidUtf8)


def _read_exact[
    origin: ImmOrigin
](
    source: Span[mut=False, UInt8, origin], mut cursor: Int, length: Int
) raises KeyError -> Span[mut=False, UInt8, origin]:
    if (
        length < 0
        or cursor < 0
        or cursor > len(source)
        or length > len(source) - cursor
    ):
        raise KeyError(KeyError.Truncated)
    var start = cursor
    cursor += length
    return source[start:cursor]


def _read_word(
    source: Span[mut=False, UInt8, _], mut cursor: Int
) raises KeyError -> UInt64:
    var bytes = _read_exact(source, cursor, 8)
    var result = UInt64(0)
    for index in range(8):
        result = (result << 8) | UInt64(bytes[index])
    return result


def _read_bytes[
    origin: ImmOrigin
](
    source: Span[mut=False, UInt8, origin], mut cursor: Int
) raises KeyError -> Span[mut=False, UInt8, origin]:
    var length = _read_word(source, cursor)
    if length > UInt64.max - UInt64(cursor):
        raise KeyError(KeyError.LengthOverflow)
    if length > UInt64(len(source) - cursor):
        raise KeyError(KeyError.Truncated)
    return _read_exact(source, cursor, Int(length))


def _write_key_debug[
    D: KeyDomain
](
    name: StaticString,
    bytes: Span[mut=False, UInt8, _],
    mut writer: Some[Writer],
):
    comptime length = len(D.TAG.as_bytes())
    var tag = Array[UInt8, length](fill=0)
    comptime for index in range(length):
        comptime byte = D.TAG.as_bytes()[index]
        tag[index] = byte
    writer.write(
        name,
        "(domain=",
        StringSpan(unsafe_from_utf8=Span(tag)),
        ", encoded=",
        bytes,
        ")",
    )


struct KeyNamespace[D: KeyDomain](Movable, UnsafeAuditedCapture):
    var _name: SharedSlot[BufferLease]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Only checked immutable bytes are retained; D is compile-time metadata.
        pass

    def __init__(
        out self, name: Span[mut=False, UInt8, _], memory: PreparedMemory
    ) raises PreparedKeyError:
        comptime if not validated_nonblank(Self.D.TAG.as_bytes()):
            raise PreparedKeyError.invalid(KeyError(KeyError.EmptyDomain))
        try:
            _utf8(name)
        except error:
            raise PreparedKeyError.invalid(error)
        if not validated_nonblank(name):
            raise PreparedKeyError.invalid(KeyError(KeyError.EmptyNamespace))
        try:
            self._name = _copy_bytes(name, memory)
        except error:
            raise PreparedKeyError.refused(error^)

    def __init__(
        out self, name: StringSpan, memory: PreparedMemory
    ) raises PreparedKeyError:
        self = Self(name.as_bytes(), memory)

    def __init__(
        out self, name: String, memory: PreparedMemory
    ) raises PreparedKeyError:
        self = Self(name.as_bytes(), memory)

    def __init__(out self, *, var unsafe_name: SharedSlot[BufferLease]):
        self._name = unsafe_name^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_name=self._name.try_clone())

    def name(self) -> StringSpan[origin_of(self)]:
        return StringSpan(unsafe_from_utf8=self.name_bytes())

    def name_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=self._name.value().address()
            ),
            length=len(self._name.value()),
        )


struct StableKey[D: KeyDomain](
    EncodedValue, Equatable, Hashable, UnsafeAuditedCapture, Writable
):
    """Exact canonical bytes; no implicit cloning or implicit system allocation.
    """

    var _bytes: SharedSlot[BufferLease]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Only checked immutable bytes are retained; D is compile-time metadata.
        pass

    def __init__(out self, *, var unsafe_bytes: SharedSlot[BufferLease]):
        self._bytes = unsafe_bytes^

    @staticmethod
    def validate_encoded(encoded: Span[mut=False, UInt8, _]) raises KeyError:
        var cursor = 0
        var version = _read_exact(encoded, cursor, 1)
        if version[0] != 1:
            raise KeyError(KeyError.UnsupportedVersion)
        var domain = _read_bytes(encoded, cursor)
        comptime domain_length = len(Self.D.TAG.as_bytes())
        if len(domain) != domain_length:
            raise KeyError(KeyError.WrongDomain)
        # Compile-time metadata is folded into octets; no runtime String owner.
        comptime for index in range(domain_length):
            comptime byte = Self.D.TAG.as_bytes()[index]
            if domain[index] != byte:
                raise KeyError(KeyError.WrongDomain)
        if len(domain) == 0:
            raise KeyError(KeyError.EmptyDomain)
        var namespace = _read_bytes(encoded, cursor)
        if len(namespace) == 0:
            raise KeyError(KeyError.EmptyNamespace)
        _utf8(namespace)
        var count = _read_word(encoded, cursor)
        var remaining = count
        while remaining != 0:
            remaining -= 1
            var kind = _read_exact(encoded, cursor, 1)[0]
            var payload = _read_bytes(encoded, cursor)
            if kind == 1:
                _utf8(payload)
            elif kind == 2:
                pass
            elif kind != 3 or len(payload) != 8:
                raise KeyError(KeyError.InvalidSegment)
        if cursor != len(encoded):
            raise KeyError(KeyError.TrailingBytes)

    @staticmethod
    def new[
        Parts: KeyParts
    ](
        namespace: KeyNamespace[Self.D], parts: Parts, memory: PreparedMemory
    ) raises PreparedKeyError -> Self:
        return encode_key(namespace, parts, memory)

    @staticmethod
    def new[
        origin: ImmOrigin
    ](
        namespace: KeyNamespace[Self.D],
        text: StringSpan[origin],
        memory: PreparedMemory,
    ) raises PreparedKeyError -> Self:
        return encode_key(
            namespace, KeySegmentRef[origin].text(text.as_bytes()), memory
        )

    @staticmethod
    def new(
        namespace: KeyNamespace[Self.D], text: String, memory: PreparedMemory
    ) raises PreparedKeyError -> Self:
        return encode_key(namespace, _text_segment(text.as_bytes()), memory)

    @staticmethod
    def new[
        origin: ImmOrigin
    ](
        namespace: KeyNamespace[Self.D],
        bytes: Span[mut=False, UInt8, origin],
        memory: PreparedMemory,
    ) raises PreparedKeyError -> Self:
        return encode_key(
            namespace, KeySegmentRef[origin].binary(bytes), memory
        )

    @staticmethod
    def new[
        count: Int
    ](
        namespace: KeyNamespace[Self.D],
        bytes: Array[UInt8, count],
        memory: PreparedMemory,
    ) raises PreparedKeyError -> Self:
        return Self.new(namespace, Span(bytes).as_imm(), memory)

    @staticmethod
    def new(
        namespace: KeyNamespace[Self.D],
        bytes: List[UInt8],
        memory: PreparedMemory,
    ) raises PreparedKeyError -> Self:
        return Self.new(namespace, Span(bytes).as_imm(), memory)

    @staticmethod
    def new(
        namespace: KeyNamespace[Self.D], value: UInt64, memory: PreparedMemory
    ) raises PreparedKeyError -> Self:
        return encode_key(namespace, KeySegment.unsigned(value), memory)

    @staticmethod
    def from_encoded(
        encoded: Span[mut=False, UInt8, _], memory: PreparedMemory
    ) raises PreparedKeyError -> Self:
        try:
            Self.validate_encoded(encoded)
        except error:
            raise PreparedKeyError.invalid(error)
        try:
            return Self(unsafe_bytes=_copy_bytes(encoded, memory))
        except error:
            raise PreparedKeyError.refused(error^)

    @staticmethod
    def from_bytes(
        var encoded: SharedSlot[BufferLease],
    ) raises KeyError -> Self:
        Self.validate_encoded(_bytes(encoded))
        return Self(unsafe_bytes=encoded^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_bytes=self._bytes.try_clone())

    def bytes_owner(self) raises MemoryError -> SharedSlot[BufferLease]:
        return self._bytes.try_clone()

    def into_bytes(deinit self) -> SharedSlot[BufferLease]:
        return self._bytes^

    def byte_length(self) -> Int:
        return len(self._bytes.value())

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=self._bytes.value().address()
            ),
            length=len(self._bytes.value()),
        )

    def write_to(self, mut writer: Some[Writer]):
        _write_key_debug[Self.D]("StableKey", self.as_bytes(), writer)

    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)

    def __hash__(self, mut hasher: Some[Hasher]):
        hasher.update(self.as_bytes())

    def equals(self, other: Self) -> Bool:
        var left = self.as_bytes()
        var right = other.as_bytes()
        if len(left) != len(right):
            return False
        for index in range(len(left)):
            if left[index] != right[index]:
                return False
        return True


trait KeyParts:
    """Borrow immediate logical segments without constructing a system Vec.

    Segment tags are 1 UTF-8 text, 2 binary, 3 unsigned network-order u64.
    The fallible segment_count validates consumer parts once before admission.
    Other accessors describe the same immutable parts throughout encoding.
    """

    def segment_count(self) raises KeyError -> Int:
        ...

    def segment_kind(self, segment: Int) -> UInt8:
        ...

    def segment_length(self, segment: Int) -> Int:
        ...

    def segment_byte(self, segment: Int, offset: Int) -> UInt8:
        ...


@fieldwise_init
struct KeySegmentRef[origin: ImmOrigin](Copyable, KeyParts, Movable, Writable):
    var kind: UInt8
    var payload: Span[mut=False, UInt8, Self.origin]
    var unsigned: UInt64

    @staticmethod
    def text(input: Span[mut=False, UInt8, Self.origin]) -> Self:
        return Self(1, input, 0)

    @staticmethod
    def binary(input: Span[mut=False, UInt8, Self.origin]) -> Self:
        return Self(2, input, 0)

    @staticmethod
    def number(value: UInt64) -> Self:
        return Self(3, Span[mut=False, UInt8, Self.origin](), value)

    def segment_count(self) -> Int:
        return 1

    def segment_kind(self, segment: Int) -> UInt8:
        return self.kind

    def segment_length(self, segment: Int) -> Int:
        return 8 if self.kind == 3 else len(self.payload)

    def segment_byte(self, segment: Int, offset: Int) -> UInt8:
        if self.kind == 3:
            return UInt8((self.unsigned >> UInt64((7 - offset) * 8)) & 255)
        return self.payload[offset]


def _text_segment[
    origin: ImmOrigin
](bytes: Span[mut=False, UInt8, origin]) -> KeySegmentRef[origin]:
    return KeySegmentRef[origin].text(bytes)


@fieldwise_init
struct KeySegments[origin: ImmOrigin, count: Int](KeyParts, Movable):
    var values: Array[KeySegmentRef[Self.origin], Self.count]

    def segment_count(self) -> Int:
        return Self.count

    def segment_kind(self, segment: Int) -> UInt8:
        return self.values[segment].kind

    def segment_length(self, segment: Int) -> Int:
        if self.values[segment].kind == 3:
            return 8
        return len(self.values[segment].payload)

    def segment_byte(self, segment: Int, offset: Int) -> UInt8:
        ref value = self.values[segment]
        if value.kind == 3:
            return UInt8((value.unsigned >> UInt64((7 - offset) * 8)) & 255)
        return value.payload[offset]


def encoded_key_size[
    D: KeyDomain, Parts: KeyParts
](namespace: KeyNamespace[D], parts: Parts) raises KeyError -> Int:
    return _encoded_key_size(namespace, parts, parts.segment_count())


def _encoded_key_size[
    D: KeyDomain, Parts: KeyParts
](namespace: KeyNamespace[D], parts: Parts, count: Int) raises KeyError -> Int:
    comptime domain = len(D.TAG.as_bytes())
    var required = 1 + 8 + domain
    var name_length = len(namespace.name_bytes())
    if name_length > Int.max - required - 16:
        raise KeyError(KeyError.LengthOverflow)
    required += 16 + name_length
    if count < 0:
        raise KeyError(KeyError.InvalidSegment)
    for segment in range(count):
        var kind = parts.segment_kind(segment)
        var length = parts.segment_length(segment)
        if kind < 1 or kind > 3 or length < 0 or (kind == 3 and length != 8):
            raise KeyError(KeyError.InvalidSegment)
        if required > Int.max - 9 or length > Int.max - required - 9:
            raise KeyError(KeyError.LengthOverflow)
        required += 9 + length
    return required


def _write_word_ptr(
    dest: Pointer[UInt8, MutUnsafeUntrackedOrigin], mut cursor: Int, value: UInt64
):
    for offset in range(8):
        dest[unsafe_offset=cursor + offset] = UInt8(
            (value >> UInt64((7 - offset) * 8)) & 255
        )
    cursor += 8


def _write_key_to_ptr[
    D: KeyDomain, Parts: KeyParts
](
    dest: Pointer[UInt8, MutUnsafeUntrackedOrigin],
    namespace: KeyNamespace[D],
    parts: Parts,
    count: Int,
):
    var cursor = 0
    dest[unsafe_offset=cursor] = 1
    cursor += 1
    comptime domain = len(D.TAG.as_bytes())
    _write_word_ptr(dest, cursor, UInt64(domain))
    comptime for index in range(domain):
        comptime byte = D.TAG.as_bytes()[index]
        dest[unsafe_offset=cursor + index] = byte
    cursor += domain
    var name = namespace.name_bytes()
    var name_len = len(name)
    _write_word_ptr(dest, cursor, UInt64(name_len))
    if name_len > 0:
        unsafe_memcpy(
            dest=dest.unsafe_offset(cursor),
            src=name.unsafe_ptr(),
            count=name_len,
        )
        cursor += name_len
    _write_word_ptr(dest, cursor, UInt64(count))
    for segment in range(count):
        dest[unsafe_offset=cursor] = parts.segment_kind(segment)
        cursor += 1
        var length = parts.segment_length(segment)
        _write_word_ptr(dest, cursor, UInt64(length))
        for index in range(length):
            dest[unsafe_offset=cursor + index] = parts.segment_byte(
                segment, index
            )
        cursor += length


def _write_word_bytes(
    mut output: PreparedBytes, value: UInt64
) raises MemoryError:
    var bytes = Array[UInt8, 8](fill=0)
    for offset in range(8):
        bytes[offset] = UInt8((value >> UInt64((7 - offset) * 8)) & 255)
    output.extend(Span(bytes))


def _write_key_to_bytes[
    D: KeyDomain, Parts: KeyParts
](
    mut output: PreparedBytes,
    namespace: KeyNamespace[D],
    parts: Parts,
    count: Int,
) raises MemoryError:
    output.append(1)
    comptime domain = len(D.TAG.as_bytes())
    _write_word_bytes(output, UInt64(domain))
    comptime if domain > 0:
        var tag = Array[UInt8, domain](fill=0)
        comptime for index in range(domain):
            comptime byte = D.TAG.as_bytes()[index]
            tag[index] = byte
        output.extend(Span(tag))
    var name = namespace.name_bytes()
    _write_word_bytes(output, UInt64(len(name)))
    output.extend(name)
    _write_word_bytes(output, UInt64(count))
    for segment in range(count):
        output.append(parts.segment_kind(segment))
        var length = parts.segment_length(segment)
        _write_word_bytes(output, UInt64(length))
        for index in range(length):
            output.append(parts.segment_byte(segment, index))


def encode_key[
    D: KeyDomain, Parts: KeyParts
](
    namespace: KeyNamespace[D], parts: Parts, memory: PreparedMemory
) raises PreparedKeyError -> StableKey[D]:
    """Encode canonical Rust version1 bytes into caller-selected physical storage.
    """
    var length: Int
    var count: Int
    try:
        count = parts.segment_count()
        length = _encoded_key_size(namespace, parts, count)
    except error:
        raise PreparedKeyError.invalid(error)
    var owner: SharedSlot[BufferLease]
    try:
        var record = memory.reserve[BufferLease]()
        var bytes = memory.allocate_bytes(length, alignment=1)
        var dest = Pointer[UInt8, MutUnsafeUntrackedOrigin](
            unsafe_from_address=bytes.address()
        )
        _write_key_to_ptr(dest, namespace, parts, count)
        _ = bytes.address()
        owner = record^.initialize(bytes^).share()
    except error:
        raise PreparedKeyError.refused(error^)
    try:
        return StableKey[D].from_bytes(owner^)
    except error:
        raise PreparedKeyError.invalid(error)


struct PreparedStableKey[D: KeyDomain](
    EncodedValue, Equatable, Hashable, UnsafeAuditedCapture, Writable
):
    var _bytes: SharedPreparedBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()

    def __init__(out self, *, var unsafe_bytes: SharedPreparedBytes):
        self._bytes = unsafe_bytes^

    @staticmethod
    def from_encoded(var encoded: SharedPreparedBytes) raises KeyError -> Self:
        StableKey[Self.D].validate_encoded(encoded.as_span())
        return Self(unsafe_bytes=encoded^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_bytes=self._bytes.try_clone())

    def byte_length(self) -> Int:
        return len(self._bytes)

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self._bytes.as_span()
        # SAFETY: this wrapper owns the immutable counted byte-pool cell.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def into_bytes(deinit self) -> SharedPreparedBytes:
        return self._bytes^

    def write_to(self, mut writer: Some[Writer]):
        _write_key_debug[Self.D]("PreparedStableKey", self.as_bytes(), writer)

    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)

    def __hash__(self, mut hasher: Some[Hasher]):
        hasher.update(self.as_bytes())

    def equals(self, other: Self) -> Bool:
        var left = self.as_bytes()
        var right = other.as_bytes()
        if len(left) != len(right):
            return False
        for index in range(len(left)):
            if left[index] != right[index]:
                return False
        return True


struct PreparedKeyPool(Movable):
    """Actual reusable byte cells and fallible counted output ownership."""

    var _pool: PreparedBytePool
    var _controls: PreparedMemory
    var _limit: Int

    @staticmethod
    def storage_bytes(
        count: Int, bytes_per_key: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        """Physical standalone regions, including native headers and alignment.

        Count is nonzero. One native byte backs logical zero-byte cells. The
        counted-output controls use count + 1 slots, each sized for the larger
        of the inventory and PreparedBytes, in their combined control region.
        """
        if count <= 0 or bytes_per_key < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        if count == Int.max:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        var cells = PreparedMemory.storage_bytes(
            count, size_of[ByteBuffer](), alignment
        )
        var backing = PreparedMemory.storage_bytes(
            count, max(bytes_per_key, 1), alignment
        )
        var controls = PreparedMemory.storage_bytes(
            count + 1,
            max(size_of[_Inventory](), size_of[PreparedBytes]()),
            alignment,
        )
        if backing > Int.max - cells or controls > Int.max - cells - backing:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        return cells + backing + controls

    def __init__[
        Tag: AnyType
    ](
        out self,
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        bytes_per_key: Int,
    ) raises MemoryError:
        if bytes_per_key < 0 or slots._memory.usage().capacity == 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var retained = controls.try_clone()
        self._pool = PreparedBytePool(
            slots^, backing, controls, max(bytes_per_key, 1)
        )
        self._controls = retained^
        self._limit = bytes_per_key

    def __init__(
        out self,
        *,
        var unsafe_pool: PreparedBytePool,
        var unsafe_controls: PreparedMemory,
        unsafe_limit: Int,
    ):
        self._pool = unsafe_pool^
        self._controls = unsafe_controls^
        self._limit = unsafe_limit

    def try_clone(self) raises MemoryError -> Self:
        var controls = self._controls.try_clone()
        return Self(
            unsafe_pool=self._pool.try_clone(),
            unsafe_controls=controls^,
            unsafe_limit=self._limit,
        )

    def close(self):
        self._pool.close()

    def encode[
        D: KeyDomain, Parts: KeyParts
    ](
        self, namespace: KeyNamespace[D], parts: Parts
    ) raises PreparedKeyError -> PreparedStableKey[D]:
        var length: Int
        var count: Int
        try:
            count = parts.segment_count()
            length = _encoded_key_size(namespace, parts, count)
        except error:
            raise PreparedKeyError.invalid(error)
        var output: PreparedBytes
        var owner: SharedPreparedBytes
        try:
            var owner_slot = self._controls.reserve[PreparedBytes]()
            output = self._pool.checkout()
            if length > self._limit:
                raise MemoryError(
                    MemoryError.ValueTooLarge, length, self._limit
                )

            _write_key_to_bytes(output, namespace, parts, count)
            # Reserve counted result ownership before publishing the key.
            owner = SharedPreparedBytes(
                unsafe_bytes=owner_slot^.initialize(output^).share()
            )
        except error:
            raise PreparedKeyError.refused(error^)
        try:
            StableKey[D].validate_encoded(owner.as_span())
        except error:
            raise PreparedKeyError.invalid(error)
        return PreparedStableKey[D](unsafe_bytes=owner^)

    def encode[
        D: KeyDomain, origin: ImmOrigin
    ](
        self, namespace: KeyNamespace[D], text: StringSpan[origin]
    ) raises PreparedKeyError -> PreparedStableKey[D]:
        return self.encode(
            namespace, KeySegmentRef[origin].text(text.as_bytes())
        )

    def encode[
        D: KeyDomain
    ](
        self, namespace: KeyNamespace[D], text: String
    ) raises PreparedKeyError -> PreparedStableKey[D]:
        return self.encode(namespace, _text_segment(text.as_bytes()))

    def encode[
        D: KeyDomain, origin: ImmOrigin
    ](
        self, namespace: KeyNamespace[D], bytes: Span[mut=False, UInt8, origin]
    ) raises PreparedKeyError -> PreparedStableKey[D]:
        return self.encode(namespace, KeySegmentRef[origin].binary(bytes))

    def encode[
        D: KeyDomain, count: Int
    ](
        self, namespace: KeyNamespace[D], bytes: Array[UInt8, count]
    ) raises PreparedKeyError -> PreparedStableKey[D]:
        return self.encode(namespace, Span(bytes).as_imm())

    def encode[
        D: KeyDomain
    ](
        self, namespace: KeyNamespace[D], bytes: List[UInt8]
    ) raises PreparedKeyError -> PreparedStableKey[D]:
        return self.encode(namespace, Span(bytes).as_imm())

    def encode[
        D: KeyDomain
    ](
        self, namespace: KeyNamespace[D], value: UInt64
    ) raises PreparedKeyError -> PreparedStableKey[D]:
        return self.encode(namespace, KeySegment.unsigned(value))

    def from_encoded[
        D: KeyDomain
    ](
        self, encoded: Span[mut=False, UInt8, _]
    ) raises PreparedKeyError -> PreparedStableKey[D]:
        try:
            StableKey[D].validate_encoded(encoded)
        except error:
            raise PreparedKeyError.invalid(error)
        try:
            var owner_slot = self._controls.reserve[PreparedBytes]()
            var output = self._pool.checkout()
            if len(encoded) > self._limit:
                raise MemoryError(
                    MemoryError.ValueTooLarge, len(encoded), self._limit
                )
            output.extend(encoded)
            return PreparedStableKey[D](
                unsafe_bytes=SharedPreparedBytes(
                    unsafe_bytes=owner_slot^.initialize(output^).share()
                )
            )
        except error:
            raise PreparedKeyError.refused(error^)


@fieldwise_init
struct KeySegment(KeyParts, Movable, UnsafeAuditedCapture):
    """Owned text/binary data or inline unsigned data, with checked retention.
    """

    var kind: UInt8
    var payload: Optional[SharedSlot[BufferLease]]
    var value: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The only retained data is immutable prepared bytes.
        pass

    @staticmethod
    def text(
        input: Span[mut=False, UInt8, _], memory: PreparedMemory
    ) raises PreparedKeyError -> Self:
        try:
            _utf8(input)
        except error:
            raise PreparedKeyError.invalid(error)
        if len(input) == 0:
            return Self(1, None, 0)
        try:
            return Self(1, _copy_bytes(input, memory), 0)
        except error:
            raise PreparedKeyError.refused(error^)

    @staticmethod
    def text(
        input: StringSpan, memory: PreparedMemory
    ) raises PreparedKeyError -> Self:
        return Self.text(input.as_bytes(), memory)

    @staticmethod
    def text(
        input: String, memory: PreparedMemory
    ) raises PreparedKeyError -> Self:
        return Self.text(input.as_bytes(), memory)

    @staticmethod
    def binary(
        input: Span[mut=False, UInt8, _], memory: PreparedMemory
    ) raises PreparedKeyError -> Self:
        if len(input) == 0:
            return Self(2, None, 0)
        try:
            return Self(2, _copy_bytes(input, memory), 0)
        except error:
            raise PreparedKeyError.refused(error^)

    @staticmethod
    def binary[
        count: Int
    ](
        input: Array[UInt8, count], memory: PreparedMemory
    ) raises PreparedKeyError -> Self:
        return Self.binary(Span(input).as_imm(), memory)

    @staticmethod
    def binary(
        input: List[UInt8], memory: PreparedMemory
    ) raises PreparedKeyError -> Self:
        return Self.binary(Span(input).as_imm(), memory)

    @staticmethod
    def unsigned(value: UInt64) -> Self:
        return Self(3, None, value)

    def try_clone(self) raises MemoryError -> Self:
        var data: Optional[SharedSlot[BufferLease]] = None
        if self.payload:
            data = self.payload.value().try_clone()
        return Self(self.kind, data^, self.value)

    def segment_count(self) -> Int:
        return 1

    def segment_kind(self, segment: Int) -> UInt8:
        return self.kind

    def segment_length(self, segment: Int) -> Int:
        if self.kind == 3:
            return 8
        if self.payload:
            return len(self.payload.value().value())
        return 0

    def segment_byte(self, segment: Int, offset: Int) -> UInt8:
        if self.kind == 3:
            return UInt8((self.value >> UInt64((7 - offset) * 8)) & 255)
        # Encoder supplies only validated in-range offsets; retain the owner
        # across this immutable raw read without allocating an intermediate.
        ref owner = self.payload.value().value()
        var pointer = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=owner.address()
        )
        var byte = pointer[unsafe_offset=offset]
        _ = self.payload
        return byte


@fieldwise_init
struct OwnedKeySegments[count: Int](KeyParts, Movable, UnsafeAuditedCapture):
    var values: Array[KeySegment, Self.count]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[KeySegment]()

    def segment_count(self) -> Int:
        return Self.count

    def segment_kind(self, segment: Int) -> UInt8:
        return self.values[segment].segment_kind(0)

    def segment_length(self, segment: Int) -> Int:
        return self.values[segment].segment_length(0)

    def segment_byte(self, segment: Int, offset: Int) -> UInt8:
        return self.values[segment].segment_byte(0, offset)


struct PreparedKeySegments(KeyParts, Movable, UnsafeAuditedCapture):
    """Runtime-length owned logical parts in the shared prepared value buffer.
    """

    var _values: PreparedValues[KeySegment]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[KeySegment]()
        require_owned_capture[PreparedValues[KeySegment]]()

    def __init__(
        out self, memory: PreparedMemory, capacity: Int
    ) raises MemoryError:
        self._values = PreparedValues[KeySegment](memory, capacity)

    def append(mut self, var value: KeySegment) raises MemoryError:
        self._values.append(value^)

    def segment_count(self) -> Int:
        return len(self._values)

    def segment_kind(self, segment: Int) -> UInt8:
        return self._values.as_span()[segment].segment_kind(0)

    def segment_length(self, segment: Int) -> Int:
        return self._values.as_span()[segment].segment_length(0)

    def segment_byte(self, segment: Int, offset: Int) -> UInt8:
        return self._values.as_span()[segment].segment_byte(0, offset)
