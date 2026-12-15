"""Bounded immutable trace snapshots; text views retain their selected byte owner."""
from std.sys import size_of
from ..runtime.trace import TraceContext, SharedAnnotations, SpanId
from ..encoding.bytes import (
    PreparedBytes,
    SharedPreparedBytes,
    PreparedBytePool,
)
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    Reservation,
    MemoryError,
    Region,
    RegionKey,
    _checked_add,
)


@fieldwise_init
struct PreparedTraceCapacity(ImplicitlyCopyable):
    var snapshots: Int
    var annotations: Int
    var bytes_per_snapshot: Int

    def storage_bytes(
        self, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        if (
            self.snapshots < 0
            or self.annotations < 0
            or self.bytes_per_snapshot < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var total = PreparedBytePool.storage_bytes(
            self.snapshots, _checked_add(self.bytes_per_snapshot, 8), alignment
        )
        return _checked_add(
            total,
            PreparedMemory.storage_bytes(
                self.snapshots, size_of[PreparedBytes](), alignment
            ),
        )


def _word(mut output: PreparedBytes, value: UInt64) raises MemoryError:
    for index in range(8):
        output.append(UInt8((value >> UInt64(56 - 8 * index)) & 255))


struct PreparedTraceAnnotations(Movable):
    """The first failed append is sticky, even when a redactor ignores it."""

    var _bytes: PreparedBytes
    var _publication: Reservation[PreparedBytes]
    var _maximum: Int
    var _count: Int
    var _offset: Int
    var _span_length: Int
    var _failure: Optional[MemoryError]

    def __init__[
        origin: ImmOrigin
    ](
        out self,
        var bytes: PreparedBytes,
        var publication: Reservation[PreparedBytes],
        maximum: Int,
        span: Optional[StringSpan[origin]],
    ) raises MemoryError:
        self._bytes = bytes^
        self._publication = publication^
        self._maximum = maximum
        self._count = 0
        self._span_length = -1
        self._failure = None
        if span:
            self._span_length = span.value().byte_length()
        _word(
            self._bytes,
            UInt64.max if self._span_length < 0 else UInt64(self._span_length),
        )
        if span:
            self._bytes.extend(span.value().as_bytes())
        self._offset = len(self._bytes)

    def push(mut self, key: StringSpan, value: StringSpan) raises MemoryError:
        if self._failure:
            raise self._failure.value().copy()
        try:
            if self._count == self._maximum:
                raise MemoryError(
                    MemoryError.CapacityExceeded, self._count + 1, self._maximum
                )
            _word(self._bytes, UInt64(key.byte_length()))
            _word(self._bytes, UInt64(value.byte_length()))
            self._bytes.extend(key.as_bytes())
            self._bytes.extend(value.as_bytes())
            self._count += 1
        except error:
            self._failure = error.copy()
            raise error^

    def _finish(deinit self) raises MemoryError -> PreparedTraceContext:
        if self._failure:
            raise self._failure.value().copy()
        var count = self._count
        var offset = self._offset
        var length = self._span_length
        var bytes = self._bytes^
        var publication = self._publication^
        return PreparedTraceContext(
            unsafe_bytes=SharedPreparedBytes(
                unsafe_bytes=publication^.initialize(bytes^).share()
            ),
            count=count,
            offset=offset,
            span_length=length,
        )


struct PreparedTraceContext(Movable, Writable):
    var _bytes: SharedPreparedBytes
    var _count: Int
    var _offset: Int
    var _span_length: Int

    def __init__(
        out self,
        *,
        var unsafe_bytes: SharedPreparedBytes,
        count: Int,
        offset: Int,
        span_length: Int,
    ):
        """Unsafe: immutable bytes use this module's validated UTF-8 trace encoding.
        """
        self._bytes = unsafe_bytes^
        self._count = count
        self._offset = offset
        self._span_length = span_length

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_bytes=self._bytes.try_clone(),
            count=self._count,
            offset=self._offset,
            span_length=self._span_length,
        )

    def _view(
        self, start: Int, end: Int
    ) -> Span[mut=False, UInt8, origin_of(self)]:
        # SAFETY: all callers use validated ranges of this immutable owned buffer.
        var bytes = self._bytes.as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr()) + start
            ),
            length=end - start,
        )

    def span(self) -> Optional[StringSpan[origin_of(self)]]:
        if self._span_length < 0:
            return None
        return StringSpan(unsafe_from_utf8=self._view(8, 8 + self._span_length))

    def count(self) -> Int:
        return self._count

    def annotations(ref self) -> ref[self] Self:
        return self

    def entry(
        self, index: Int
    ) -> Optional[
        Tuple[StringSpan[origin_of(self)], StringSpan[origin_of(self)]]
    ]:
        if index < 0 or index >= self._count:
            return None
        var bytes = self._bytes.as_span()
        var offset = self._offset
        for current in range(index + 1):
            var key = UInt64(0)
            var value = UInt64(0)
            for part in range(8):
                key = (key << 8) | UInt64(bytes[offset + part])
                value = (value << 8) | UInt64(bytes[offset + 8 + part])
            offset += 16
            var split = offset + Int(key)
            var end = split + Int(value)
            if current == index:
                return (
                    StringSpan(unsafe_from_utf8=self._view(offset, split)),
                    StringSpan(unsafe_from_utf8=self._view(split, end)),
                )
            offset = end
        return None

    def get(self, key: StringSpan) -> Optional[StringSpan[origin_of(self)]]:
        for index in range(self._count):
            var pair = self.entry(index)
            if pair and pair.value()[0] == key:
                return pair.value()[1]
        return None

    def to_context(self) raises MemoryError -> TraceContext:
        var span: Optional[SpanId] = None
        if self._span_length >= 0:
            span = SpanId.from_prepared(
                self._bytes.try_clone(), 8, self._span_length
            )
        var annotations = SharedAnnotations(
            unsafe_ordinary=None,
            unsafe_prepared=self._bytes.try_clone(),
            unsafe_count=self._count,
            unsafe_offset=self._offset,
        )
        return TraceContext(annotations^, span^)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "PreparedTraceContext(has_span=",
            self._span_length >= 0,
            ", entries=",
            self._count,
            ")",
        )


struct PreparedTracePool(Movable):
    var _snapshots: PreparedBytePool
    var _controls: PreparedMemory
    var _annotations: Int

    def __init__(
        out self,
        *,
        var unsafe_snapshots: PreparedBytePool,
        var controls: PreparedMemory,
        annotations: Int,
    ):
        self._snapshots = unsafe_snapshots^
        self._controls = controls^
        self._annotations = annotations

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        capacity: PreparedTraceCapacity,
    ) raises MemoryError -> Self:
        _ = capacity.storage_bytes()
        if (
            slots.select(RegionKey[Tag]()).usage().capacity
            != capacity.snapshots
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        return Self(
            unsafe_snapshots=PreparedBytePool(
                slots^,
                backing,
                controls,
                _checked_add(capacity.bytes_per_snapshot, 8),
            ),
            controls=controls.try_clone(),
            annotations=capacity.annotations,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_snapshots=self._snapshots.try_clone(),
            controls=self._controls.try_clone(),
            annotations=self._annotations,
        )

    def _begin[
        origin: ImmOrigin
    ](
        self, span: Optional[StringSpan[origin]]
    ) raises MemoryError -> PreparedTraceAnnotations:
        var bytes = self._snapshots.checkout()
        var publication = self._controls.reserve[PreparedBytes]()
        return PreparedTraceAnnotations(
            bytes^, publication^, self._annotations, span
        )

    def try_write[
        T: Movable & Deinitable,
        origin: ImmOrigin,
        F: def(mut PreparedTraceAnnotations) -> T,
    ](
        self, span: Optional[StringSpan[origin]], write: F
    ) raises MemoryError -> Tuple[PreparedTraceContext, T]:
        var output = self._begin(span)
        var result = write(output)
        return (output^._finish(), result^)

    def try_capture(
        self, trace: TraceContext
    ) raises MemoryError -> PreparedTraceContext:
        var span = trace.span_text()
        var output = self._begin(span)
        for index in range(trace.annotations.count()):
            var pair = trace.annotations.entry(index)
            if pair:
                output.push(pair.value()[0], pair.value()[1])
        return output^._finish()

    def try_store[
        origin: ImmOrigin, pair_origin: ImmOrigin
    ](
        self,
        span: Optional[StringSpan[origin]],
        annotations: Span[
            mut=False,
            Tuple[StringSpan[pair_origin], StringSpan[pair_origin]],
            _,
        ],
    ) raises MemoryError -> PreparedTraceContext:
        var empty = TraceContext()
        return self._store(empty, span, annotations)

    def try_store_with_context[
        pair_origin: ImmOrigin
    ](
        self,
        inherited: TraceContext,
        annotations: Span[
            mut=False,
            Tuple[StringSpan[pair_origin], StringSpan[pair_origin]],
            _,
        ],
    ) raises MemoryError -> PreparedTraceContext:
        var span = inherited.span_text()
        return self._store(inherited, span, annotations)

    def _store[
        origin: ImmOrigin, pair_origin: ImmOrigin
    ](
        self,
        inherited: TraceContext,
        span: Optional[StringSpan[origin]],
        annotations: Span[
            mut=False,
            Tuple[StringSpan[pair_origin], StringSpan[pair_origin]],
            _,
        ],
    ) raises MemoryError -> PreparedTraceContext:
        var output = self._begin(span)
        var previous = -1
        var length = inherited.annotations.count() + len(annotations)
        while True:
            var next = -1
            for candidate in range(length):
                if previous >= 0 and not _less(
                    inherited.annotations, annotations, previous, candidate
                ):
                    continue
                if next < 0 or _less(
                    inherited.annotations, annotations, candidate, next
                ):
                    next = candidate
            if next < 0:
                break
            if next < inherited.annotations.count():
                var pair = inherited.annotations.entry(next)
                if pair:
                    _push(output, annotations, pair.value()[0], pair.value()[1])
            else:
                var pair = annotations[next - inherited.annotations.count()]
                _push(output, annotations, pair[0], pair[1])
            previous = next
        return output^._finish()


def _less[
    pair_origin: ImmOrigin
](
    inherited: SharedAnnotations,
    annotations: Span[
        mut=False, Tuple[StringSpan[pair_origin], StringSpan[pair_origin]], _
    ],
    left: Int,
    right: Int,
) -> Bool:
    # Keep indices across iterations rather than erasing borrowed text origins.
    var count = inherited.count()
    if left < count:
        var a = inherited.entry(left)
        if right < count:
            var b = inherited.entry(right)
            return a.value()[0] < b.value()[0]
        return a.value()[0] < annotations[right - count][0]
    if right < count:
        var b = inherited.entry(right)
        return annotations[left - count][0] < b.value()[0]
    return annotations[left - count][0] < annotations[right - count][0]


def _push[
    pair_origin: ImmOrigin
](
    mut output: PreparedTraceAnnotations,
    annotations: Span[
        mut=False, Tuple[StringSpan[pair_origin], StringSpan[pair_origin]], _
    ],
    key: StringSpan,
    fallback: StringSpan,
) raises MemoryError:
    var last = -1
    for index in range(len(annotations)):
        if annotations[index][0] == key:
            last = index
    if last < 0:
        output.push(key, fallback)
    else:
        output.push(key, annotations[last][1])
