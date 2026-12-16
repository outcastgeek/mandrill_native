"""Owned immutable tracing facts shared by run contexts and telemetry services."""
from std.collections import Dict
from std.hash import Hashable, Hasher
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..encoding.bytes import SharedPreparedBytes
from ..encoding.owned import EncodingBytes
from ..encoding.text import RegionalText
from ..memory.storage import (
    SharedSlot,
    PreparedMemory,
    MemoryError,
    _checked_add,
)


struct Annotations(Movable, UnsafeAuditedCapture):
    var values: Dict[String, String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # This is a transient caller-native description. SharedAnnotations
        # snapshots its keys and values into the selected physical region.
        require_owned_capture[String]()

    def __init__(out self, var values: Dict[String, String]):
        self.values = values^

    def __init__(out self):
        self.values = Dict[String, String]()


def _snapshot_annotations(
    annotations: Annotations, controls: PreparedMemory
) raises MemoryError -> SharedSlot[EncodingBytes]:
    var total = 0
    for entry in annotations.values.items():
        total = _checked_add(total, 16)
        total = _checked_add(total, entry.key.byte_length())
        total = _checked_add(total, entry.value.byte_length())
    # Both metadata and the exact byte payload are admitted before copying.
    var reserved = controls.reserve[EncodingBytes]()
    var bytes = EncodingBytes(controls)
    bytes.reserve_exact(total)
    for entry in annotations.values.items():
        for length in [entry.key.byte_length(), entry.value.byte_length()]:
            var bits = UInt64(length)
            for index in range(8):
                bytes.append(UInt8(bits >> UInt64(56 - index * 8)))
        bytes.extend(entry.key.as_bytes())
        bytes.extend(entry.value.as_bytes())
    return reserved^.initialize(bytes^).share()


struct SharedAnnotations(Movable, UnsafeAuditedCapture, Writable):
    var _ordinary: Optional[SharedSlot[EncodingBytes]]
    var _prepared: Optional[SharedPreparedBytes]
    var _count: Int
    var _offset: Int
    var _merged: Optional[SharedSlot[_AnnotationMerge]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Closed recursive owner graph: merge cells contain only two immutable
        # SharedAnnotations owners. No application parameter or borrow is hidden.
        # Recursing through the merge handle would revisit this exact proof.
        require_owned_capture[EncodingBytes]()
        require_owned_capture[SharedPreparedBytes]()

    def __init__(out self):
        self._ordinary = None
        self._prepared = None
        self._count = 0
        self._offset = 0
        self._merged = None

    def __init__(
        out self, var annotations: Annotations, controls: PreparedMemory
    ) raises MemoryError:
        self._count = len(annotations.values)
        self._offset = 0
        self._merged = None
        self._prepared = None
        self._ordinary = None
        if self._count > 0:
            self._ordinary = _snapshot_annotations(annotations, controls)

    def __init__(
        out self,
        *,
        var unsafe_ordinary: Optional[SharedSlot[EncodingBytes]],
        var unsafe_prepared: Optional[SharedPreparedBytes],
        unsafe_count: Int,
        unsafe_offset: Int = 0,
        var unsafe_merged: Optional[SharedSlot[_AnnotationMerge]] = None,
    ):
        """Unsafe: at most one owner contains these validated immutable entries.
        """
        self._ordinary = unsafe_ordinary^
        self._prepared = unsafe_prepared^
        self._count = unsafe_count
        self._offset = unsafe_offset
        self._merged = unsafe_merged^

    def count(self) -> Int:
        if self._merged:
            return self._count
        if self._ordinary:
            return self._count
        if self._prepared:
            var count = 0
            for index in range(self._raw_count()):
                var pair = self._prepared_entry(index)
                if pair and self._first_key(index, pair.value()[0]):
                    count += 1
            return count
        return 0

    def try_clone(self) raises MemoryError -> Self:
        if self._merged:
            return Self(
                unsafe_ordinary=None,
                unsafe_prepared=None,
                unsafe_count=self._count,
                unsafe_merged=self._merged.value().try_clone(),
            )
        if self._ordinary:
            return Self(
                unsafe_ordinary=self._ordinary.value().try_clone(),
                unsafe_prepared=None,
                unsafe_count=self.count(),
            )
        if self._prepared:
            return Self(
                unsafe_ordinary=None,
                unsafe_prepared=self._prepared.value().try_clone(),
                unsafe_count=self._count,
                unsafe_offset=self._offset,
            )
        return Self()

    @staticmethod
    def from_prepared_owner(
        var owner: SharedSlot[Annotations], controls: PreparedMemory
    ) raises MemoryError -> Self:
        """Snapshot the transient callback result using explicit R authority."""
        var count = len(owner.value().values)
        if count == 0:
            return Self()
        return Self(
            unsafe_ordinary=_snapshot_annotations(owner.value(), controls),
            unsafe_prepared=None,
            unsafe_count=count,
        )

    def merge(
        self, overlay: Self, controls: PreparedMemory
    ) raises MemoryError -> Self:
        if overlay.count() == 0:
            return self.try_clone()
        if self.count() == 0:
            return overlay.try_clone()
        var reservation = controls.reserve[_AnnotationMerge]()
        var count = overlay.count()
        for index in range(self.count()):
            var entry = self.entry(index)
            if entry and not overlay.get(entry.value()[0]):
                count += 1
        var owner = (
            reservation
            ^.initialize(
                _AnnotationMerge(self.try_clone(), overlay.try_clone())
            ).share()
        )
        return Self(
            unsafe_ordinary=None,
            unsafe_prepared=None,
            unsafe_count=count,
            unsafe_merged=owner^,
        )

    def _unsafe_span(
        self, bytes: Span[mut=False, UInt8, _]
    ) -> Span[mut=False, UInt8, origin_of(self)]:
        # SAFETY: callers only supply a view into this retained annotation owner.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def entry(
        self, index: Int
    ) -> Optional[
        Tuple[StringSpan[origin_of(self)], StringSpan[origin_of(self)]]
    ]:
        if index < 0 or index >= self.count():
            return None
        if self._merged:
            ref merge = self._merged.value().value()
            # Each side is already canonical. Suppress inherited keys replaced
            # by the overlay, then select lexical rank without allocating text.
            for candidate in range(merge.left.count() + merge.right.count()):
                if candidate < merge.left.count():
                    var pair = merge.left.entry(candidate)
                    if (
                        pair
                        and not merge.right.get(pair.value()[0])
                        and merge.rank(pair.value()[0]) == index
                    ):
                        return (
                            StringSpan(
                                unsafe_from_utf8=self._unsafe_span(
                                    pair.value()[0].as_bytes()
                                )
                            ),
                            StringSpan(
                                unsafe_from_utf8=self._unsafe_span(
                                    pair.value()[1].as_bytes()
                                )
                            ),
                        )
                else:
                    var pair = merge.right.entry(candidate - merge.left.count())
                    if pair and merge.rank(pair.value()[0]) == index:
                        return (
                            StringSpan(
                                unsafe_from_utf8=self._unsafe_span(
                                    pair.value()[0].as_bytes()
                                )
                            ),
                            StringSpan(
                                unsafe_from_utf8=self._unsafe_span(
                                    pair.value()[1].as_bytes()
                                )
                            ),
                        )
            return None
        for candidate in range(self._raw_count()):
            var pair = self._prepared_entry(candidate)
            if not pair or not self._first_key(candidate, pair.value()[0]):
                continue
            var rank = 0
            for other in range(self._raw_count()):
                var previous = self._prepared_entry(other)
                if (
                    previous
                    and self._first_key(other, previous.value()[0])
                    and previous.value()[0] < pair.value()[0]
                ):
                    rank += 1
            if rank == index:
                return pair^
        return None

    def _raw_count(self) -> Int:
        if not self._prepared and not self._ordinary:
            return 0
        return min(
            max(self._count, 0),
            max(len(self._encoded_bytes()) - self._offset, 0) // 16,
        )

    def _encoded_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self._ordinary:
            return self._unsafe_span(self._ordinary.value().value().as_slice())
        if self._prepared:
            return self._unsafe_span(self._prepared.value().as_span())
        return Span[mut=False, UInt8, origin_of(self)]()

    def _first_key(self, index: Int, key: StringSpan) -> Bool:
        for previous in range(index):
            var pair = self._prepared_entry(previous)
            if pair and pair.value()[0] == key:
                return False
        return True

    def _prepared_entry(
        self, index: Int
    ) -> Optional[
        Tuple[StringSpan[origin_of(self)], StringSpan[origin_of(self)]]
    ]:
        if (
            (not self._prepared and not self._ordinary)
            or index < 0
            or index >= self._raw_count()
        ):
            return None
        var bytes = self._encoded_bytes()
        var offset = self._offset
        if offset < 0 or offset > len(bytes):
            return None
        for current in range(index + 1):
            if len(bytes) - offset < 16:
                return None
            var key = UInt64(0)
            var value = UInt64(0)
            for part in range(8):
                key = (key << 8) | UInt64(bytes[offset + part])
                value = (value << 8) | UInt64(bytes[offset + 8 + part])
            offset += 16
            if key > UInt64(len(bytes) - offset):
                return None
            var split = offset + Int(key)
            if value > UInt64(len(bytes) - split):
                return None
            var end = split + Int(value)
            if current == index:
                try:
                    return (
                        StringSpan(
                            from_utf8=self._unsafe_span(bytes[offset:split])
                        ),
                        StringSpan(
                            from_utf8=self._unsafe_span(bytes[split:end])
                        ),
                    )
                except:
                    return None
            offset = end
        return None

    def get(self, key: StringSpan) -> Optional[StringSpan[origin_of(self)]]:
        for index in range(self.count()):
            var found = self.entry(index)
            if found and found.value()[0] == key:
                return found.value()[1]
        return None

    def write_to(self, mut writer: Some[Writer]):
        # Annotation values can contain secrets. Display exposes counts only.
        writer.write("SharedAnnotations(entries=", self.count(), ")")


@fieldwise_init
struct _AnnotationMerge(Movable):
    var left: SharedAnnotations
    var right: SharedAnnotations

    def rank(self, key: StringSpan) -> Int:
        var rank = 0
        for index in range(self.left.count()):
            var pair = self.left.entry(index)
            if (
                pair
                and pair.value()[0] < key
                and not self.right.get(pair.value()[0])
            ):
                rank += 1
        for index in range(self.right.count()):
            var pair = self.right.entry(index)
            if pair and pair.value()[0] < key:
                rank += 1
        return rank


struct SpanId(Equatable, Hashable, Movable, Writable):
    var _ordinary: Optional[RegionalText]
    var _inline: Array[UInt8, 16]
    var _prepared: Optional[SharedPreparedBytes]
    var _offset: Int
    var _length: Int

    def __init__(
        out self, var id: String, controls: PreparedMemory
    ) raises MemoryError:
        self._ordinary = RegionalText.from_text(StringSpan(id), controls)
        self._inline = Array[UInt8, 16](fill=0)
        self._prepared = None
        self._offset = 0
        self._length = 0

    def __init__(
        out self,
        *,
        var unsafe_ordinary: Optional[RegionalText],
        inline: Array[UInt8, 16],
    ):
        """Unsafe: regional text is immutable UTF-8 or inline is ASCII hex."""
        self._ordinary = unsafe_ordinary^
        self._inline = inline.copy()
        self._prepared = None
        self._offset = 0
        self._length = 0

    @staticmethod
    def from_prepared(
        var bytes: SharedPreparedBytes, offset: Int, length: Int
    ) raises MemoryError -> Self:
        if (
            offset < 0
            or length < 0
            or offset > len(bytes)
            or length > len(bytes) - offset
        ):
            raise MemoryError(MemoryError.InvalidRange)
        try:
            _ = StringSpan(from_utf8=bytes.as_span()[offset : offset + length])
        except:
            raise MemoryError(MemoryError.InvalidLayout)
        var result = Self(unsafe_ordinary=None, inline=Array[UInt8, 16](fill=0))
        result._prepared = bytes^
        result._offset = offset
        result._length = length
        return result^

    @staticmethod
    def from_u64(id: UInt64) -> Self:
        var bytes = Array[UInt8, 16](fill=0)
        for index in range(16):
            var digit = UInt8((id >> UInt64(60 - index * 4)) & 15)
            bytes[index] = (
                UInt8(48) + digit if digit < 10 else UInt8(87) + digit
            )
        return Self(unsafe_ordinary=None, inline=bytes)

    def try_clone(self) raises MemoryError -> Self:
        var ordinary: Optional[RegionalText] = None
        if self._ordinary:
            ordinary = self._ordinary.value().try_clone()
        var result = Self(unsafe_ordinary=ordinary^, inline=self._inline)
        if self._prepared:
            result._prepared = self._prepared.value().try_clone()
            result._offset = self._offset
            result._length = self._length
        return result^

    def as_str(self) -> StringSpan[origin_of(self)]:
        if self._prepared:
            var bytes = self._prepared.value().as_span()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                        + self._offset
                    ),
                    length=self._length,
                )
            )
        if self._ordinary:
            var bytes = self._ordinary.value().as_span()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        return StringSpan(unsafe_from_utf8=Span(self._inline))

    def try_to_u64(self) -> Optional[UInt64]:
        """Parse a 1..16 hex-digit `SpanId` back into its `UInt64` value."""
        var s = self.as_str().as_bytes()
        var n = len(s)
        if n == 0 or n > 16:
            return None
        var out = UInt64(0)
        for i in range(n):
            var c = s[i]
            var d: UInt64
            if c >= UInt8(48) and c <= UInt8(57):
                d = UInt64(c - UInt8(48))
            elif c >= UInt8(97) and c <= UInt8(102):
                d = UInt64(c - UInt8(97) + UInt8(10))
            elif c >= UInt8(65) and c <= UInt8(70):
                d = UInt64(c - UInt8(65) + UInt8(10))
            else:
                return None
            out = (out << UInt64(4)) | d
        return out

    def __eq__(self, other: Self) -> Bool:
        return self.as_str() == other.as_str()

    def __hash__(self, mut hasher: Some[Hasher]):
        self.as_str().__hash__(hasher)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("SpanId(", self.as_str(), ")")


struct TraceContext(Movable, Writable):
    var annotations: SharedAnnotations
    var span: Optional[SpanId]

    def __init__(out self):
        self.annotations = SharedAnnotations()
        self.span = None

    def __init__(
        out self, var annotations: SharedAnnotations, var span: Optional[SpanId]
    ):
        self.annotations = annotations^
        self.span = span^

    def span_text(self) -> Optional[StringSpan[origin_of(self)]]:
        if not self.span:
            return None
        var text = self.span.value().as_str()
        # SAFETY: this lexical view borrows a span owner retained by this context.
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(text.as_bytes().unsafe_ptr())
                ),
                length=text.byte_length(),
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        var span: Optional[SpanId] = None
        if self.span:
            span = self.span.value().try_clone()
        return Self(self.annotations.try_clone(), span^)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("TraceContext(annotations=", self.annotations, ", span=")
        if self.span:
            writer.write(self.span.value())
        else:
            writer.write("None")
        writer.write(")")


struct TraceSnapshot(Movable):
    var _trace: Optional[TraceContext]
    var _refusal: Optional[MemoryError]

    def __init__(out self):
        self._trace = TraceContext()
        self._refusal = None

    def __init__(out self, context: TraceContext):
        self._trace = None
        self._refusal = None
        try:
            self._trace = context.try_clone()
        except error:
            self._refusal = error^

    def borrow(self) raises MemoryError -> ref[self] TraceContext:
        if self._refusal:
            raise self._refusal.value().copy()
        if not self._trace:
            raise MemoryError(MemoryError.InvalidLayout)
        ref trace = self._trace.value()
        # SAFETY: this snapshot contains the inline owned context for the borrow.
        return Pointer[TraceContext, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=trace))
        )[]

    def retain(self) raises MemoryError -> TraceContext:
        if self._refusal:
            raise self._refusal.value().copy()
        if not self._trace:
            raise MemoryError(MemoryError.InvalidLayout)
        return self._trace.value().try_clone()

    def clone(self) -> Self:
        if self._trace:
            return Self(self._trace.value())
        var result = Self()
        if self._refusal:
            result._trace = None
            result._refusal = self._refusal.value().copy()
        return result^
