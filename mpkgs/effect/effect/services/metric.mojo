"""Typed metric samples and prepared provider-neutral aggregation."""
from std.collections import Dict
from std.builtin.comparable import Comparable
from ..memory.buffer import PreparedValues
from std.math import isfinite
from std.sys import size_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .text import PreparedText
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory
from ..core.outcome import Outcome
from ..core.text_validation import validated_nonblank
from ..encoding.bytes import PreparedBytePool, PreparedBytes
from ..encoding.owned import EncodingBytes
from ..encoding.text import RegionalText
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
    Region,
    RegionKey,
    _checked_add,
)
from ..time.schedule import Duration


struct _MetricLock[T: Movable & Deinitable, origin: ImmOrigin]:
    var _owner: Pointer[SharedSlot[Self.T], Self.origin]
    var _lock: BlockingScopedLock[origin=MutUnsafeUntrackedOrigin]

    def __init__(
        out self,
        owner: Pointer[SharedSlot[Self.T], Self.origin],
        gate: Pointer[BlockingSpinLock, MutUnsafeUntrackedOrigin],
    ):
        self._owner = owner
        self._lock = BlockingScopedLock(gate)

    def __enter__(mut self):
        self._lock.__enter__()

    def __exit__(mut self):
        self._lock.__exit__()
        _ = self._owner[]


@fieldwise_init
struct MetricError(Equatable, ImplicitlyCopyable, Movable, Writable):
    var code: Int
    comptime EmptyName = 1
    comptime EmptyLabel = 2
    comptime WrongKind = 3
    comptime NonFiniteGauge = 4
    comptime CapacityReached = 5
    comptime Overflow = 6

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def write_to(self, mut writer: Some[Writer]):
        match self.code:
            case 1:
                writer.write("EmptyName")
            case 2:
                writer.write("EmptyLabel")
            case 3:
                writer.write("WrongKind")
            case 4:
                writer.write("NonFiniteGauge")
            case 5:
                writer.write("CapacityReached")
            case 6:
                writer.write("Overflow")
            case _:
                writer.write("MetricError(", self.code, ")")


@fieldwise_init
struct MetricKind(Comparable, ImplicitlyCopyable, Movable):
    var code: Int
    comptime counter = Self(0)
    comptime gauge = Self(1)
    comptime latency = Self(2)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def __lt__(self, other: Self) -> Bool:
        return self.code < other.code

    def __le__(self, other: Self) -> Bool:
        return self.code <= other.code

    def __gt__(self, other: Self) -> Bool:
        return self.code > other.code

    def __ge__(self, other: Self) -> Bool:
        return self.code >= other.code


@fieldwise_init
struct MetricDomain(Comparable, ImplicitlyCopyable, Movable):
    var code: Int
    comptime general = Self(0)
    comptime queue = Self(1)
    comptime retry = Self(2)
    comptime commit = Self(3)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def __lt__(self, other: Self) -> Bool:
        return self.code < other.code

    def __le__(self, other: Self) -> Bool:
        return self.code <= other.code

    def __gt__(self, other: Self) -> Bool:
        return self.code > other.code

    def __ge__(self, other: Self) -> Bool:
        return self.code >= other.code


struct MetricName(Comparable, Movable):
    """Stable UTF-8 bytes funded by controls; String is a caller input boundary.
    """

    var _text: RegionalText

    def __init__(
        out self, var name: String, controls: PreparedMemory
    ) raises PreparedMetricError:
        if not validated_nonblank(StringSpan(name).as_bytes()):
            raise PreparedMetricError(MetricError(MetricError.EmptyName))
        try:
            self._text = RegionalText.from_text(StringSpan(name), controls)
        except error:
            raise PreparedMetricError(error)

    def __init__(out self, *, var unsafe_text: RegionalText):
        self._text = unsafe_text^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_text=self._text.try_clone())

    def as_str(self) -> StringSpan[origin_of(self)]:
        var text = self._text.as_str()
        # This immutable name retains the exact regional bytes for its borrow.
        return StringSpan[origin_of(self)](
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(text.as_bytes().unsafe_ptr())
                ),
                length=text.byte_length(),
            )
        )

    def __eq__(self, other: Self) -> Bool:
        return self.as_str() == other.as_str()

    def __lt__(self, other: Self) -> Bool:
        return self.as_str() < other.as_str()

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other


@fieldwise_init
struct MetricDescriptor(Comparable, Movable):
    var name: MetricName
    var kind: MetricKind
    var domain: MetricDomain

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.name.try_clone(), self.kind, self.domain)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.kind == other.kind
            and self.domain == other.domain
        )

    def __lt__(self, other: Self) -> Bool:
        if self.name != other.name:
            return self.name < other.name
        if self.kind != other.kind:
            return self.kind.code < other.kind.code
        return self.domain.code < other.domain.code

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other

    @staticmethod
    def queue_depth(var name: MetricName) -> Self:
        return Self(name^, .gauge, .queue)

    @staticmethod
    def retry_attempts(var name: MetricName) -> Self:
        return Self(name^, .counter, .retry)

    @staticmethod
    def commit_latency(var name: MetricName) -> Self:
        return Self(name^, .latency, .commit)


@fieldwise_init
struct _OwnedLabels(Movable):
    var text: EncodingBytes
    var offsets: PreparedValues[_Label]


struct MetricLabels(Comparable, Movable, UnsafeAuditedCapture):
    """Canonical R-backed snapshot with read-only borrowed map access.

    The consumed Dict and its native Strings are interop inputs, retired after
    snapshot construction. The retained byte prefix and index rows use R.
    """

    # Both the byte prefix and canonical index rows live in the selected R.
    var _labels: Optional[SharedSlot[_OwnedLabels]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[SharedSlot[_OwnedLabels]]]()

    def __init__(
        out self, var labels: Dict[String, String], controls: PreparedMemory
    ) raises PreparedMetricError:
        for name in labels:
            if not validated_nonblank(StringSpan(name).as_bytes()):
                raise PreparedMetricError(MetricError(MetricError.EmptyLabel))
        self._labels = None
        if not len(labels):
            return
        try:
            var owner = controls.reserve[_OwnedLabels]()
            var length = 0
            for entry in labels.items():
                length = _checked_add(
                    length,
                    _checked_add(
                        entry.key.byte_length(), entry.value.byte_length()
                    ),
                )
            var text = EncodingBytes(controls)
            text.reserve_exact(length)
            var offsets = PreparedValues[_Label](controls, len(labels))
            # Match BTreeMap lexical order without a temporary heap collection.
            for index in range(len(labels)):
                for entry in labels.items():
                    var rank = 0
                    for other in labels.items():
                        if other.key < entry.key:
                            rank += 1
                    if rank == index:
                        var start = len(text)
                        text.extend(StringSpan(entry.key).as_bytes())
                        var split = len(text)
                        text.extend(StringSpan(entry.value).as_bytes())
                        offsets._unsafe_append_reserved(
                            _Label(start, split, len(text))
                        )
                        break
            self._labels = (
                owner^.initialize(_OwnedLabels(text^, offsets^)).share()
            )
        except error:
            raise PreparedMetricError(error)

    def __init__(out self):
        self._labels = None

    def try_clone(self) raises MemoryError -> Self:
        var result = Self()
        if case .some(owner) = self._labels:
            result._labels = owner.try_clone()
        return result^

    def _label_count(self) -> Int:
        if case .some(owner) = self._labels:
            return len(owner.value().offsets)
        return 0

    def as_map(self) -> MetricLabelMap[origin_of(self)]:
        return MetricLabelMap(Pointer(to=self))

    def _entry_at(
        self, index: Int
    ) -> Tuple[StringSpan[origin_of(self)], StringSpan[origin_of(self)]]:
        if index < 0 or index >= self._label_count():
            return (
                StringSpan[origin_of(self)](),
                StringSpan[origin_of(self)](),
            )
        ref owner = self._labels.value().value()
        var offset = owner.offsets._unsafe_at(index)
        var bytes = owner.text.as_slice()
        # Labels own this immutable byte prefix and its checked canonical spans.
        var pointer = Pointer[UInt8, origin_of(self)](
            unsafe_from_address=Int(bytes.unsafe_ptr())
        )
        var key = StringSpan[origin_of(self)](
            unsafe_from_utf8=Span(
                unsafe_ptr=pointer.unsafe_offset(offset.name),
                length=offset.value - offset.name,
            )
        )
        var value = StringSpan[origin_of(self)](
            unsafe_from_utf8=Span(
                unsafe_ptr=pointer.unsafe_offset(offset.value),
                length=offset.end - offset.value,
            )
        )
        return key, value

    def __eq__(self, other: Self) -> Bool:
        if len(self.as_map()) != len(other.as_map()):
            return False
        for index in range(len(self.as_map())):
            var left = self._entry_at(index)
            var right = other._entry_at(index)
            if left[0] != right[0] or left[1] != right[1]:
                return False
        return True

    def __lt__(self, other: Self) -> Bool:
        for index in range(min(len(self.as_map()), len(other.as_map()))):
            var left = self._entry_at(index)
            var right = other._entry_at(index)
            if left[0] != right[0]:
                return left[0] < right[0]
            if left[1] != right[1]:
                return left[1] < right[1]
        return len(self.as_map()) < len(other.as_map())

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other


@fieldwise_init
struct MetricLabelEntry[origin: ImmOrigin](ImplicitlyCopyable):
    var key: StringSpan[Self.origin]
    var value: StringSpan[Self.origin]


@fieldwise_init
struct MetricLabelItems[origin: ImmOrigin](ImplicitlyCopyable, Iterator):
    comptime Element = MetricLabelEntry[Self.origin]
    var _owner: Pointer[MetricLabels, Self.origin]
    var _index: Int

    def __iter__(self) -> Self:
        return self

    def __next__(mut self) raises StopIteration -> Self.Element:
        if self._index >= self._owner[]._label_count():
            raise StopIteration()
        var pair = self._owner[]._entry_at(self._index)
        self._index += 1
        # The iterator borrows that exact immutable labels owner. Reattach each
        # projected byte view to the owner rather than this iterator's address.
        var key = StringSpan[Self.origin](
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Self.origin](
                    unsafe_from_address=Int(pair[0].as_bytes().unsafe_ptr())
                ),
                length=pair[0].byte_length(),
            )
        )
        var value = StringSpan[Self.origin](
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Self.origin](
                    unsafe_from_address=Int(pair[1].as_bytes().unsafe_ptr())
                ),
                length=pair[1].byte_length(),
            )
        )
        return Self.Element(key, value)


@fieldwise_init
struct MetricLabelMap[origin: ImmOrigin](ImplicitlyCopyable, Sized):
    """Read-only canonical map view; iteration never copies the retained text.
    """

    var _owner: Pointer[MetricLabels, Self.origin]

    def __len__(self) -> Int:
        return self._owner[]._label_count()

    def items(self) -> MetricLabelItems[Self.origin]:
        return MetricLabelItems(self._owner, 0)

    def get(self, key: StringSpan) -> Optional[StringSpan[Self.origin]]:
        for entry in self.items():
            if entry.key == key:
                return entry.value
        return None

    def __contains__(self, key: StringSpan) -> Bool:
        return Bool(self.get(key))

    def __getitem__(
        self, key: StringSpan
    ) raises MemoryError -> StringSpan[Self.origin]:
        if case .some(value) = self.get(key):
            return value
        raise MemoryError(MemoryError.InvalidRange)


@fieldwise_init
struct GaugeValue(Equatable, ImplicitlyCopyable, Movable):
    var is_float: Bool
    var integer: Int128
    var number: Float64

    @staticmethod
    def integer_value(value: Int128) -> Self:
        return Self(False, value, 0.0)

    @staticmethod
    def floating(value: Float64) -> Self:
        return Self(True, Int128(0), value)

    def __eq__(self, other: Self) -> Bool:
        if self.is_float != other.is_float:
            return False
        return (
            self.number
            == other.number if self.is_float else self.integer
            == other.integer
        )


@fieldwise_init
struct MetricValue(Equatable, ImplicitlyCopyable, Movable):
    var kind: MetricKind
    var delta: UInt64
    var gauge_value: GaugeValue
    var duration: Duration

    @staticmethod
    def counter(value: UInt64) -> Self:
        return Self(
            .counter, value, GaugeValue.integer_value(Int128(0)), Duration()
        )

    @staticmethod
    def gauge(value: GaugeValue) -> Self:
        return Self(.gauge, 0, value, Duration())

    @staticmethod
    def latency(value: Duration) -> Self:
        return Self(.latency, 0, GaugeValue.integer_value(Int128(0)), value)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == .counter:
            return self.delta == other.delta
        if self.kind == .gauge:
            return self.gauge_value == other.gauge_value
        return self.duration == other.duration


def _validate(kind: MetricKind, value: MetricValue) raises MetricError:
    if kind != value.kind or kind.code < 0 or kind.code > 2:
        raise MetricError(MetricError.WrongKind)
    if (
        kind == .gauge
        and value.gauge_value.is_float
        and not isfinite(value.gauge_value.number)
    ):
        raise MetricError(MetricError.NonFiniteGauge)


struct MetricSample(Movable):
    var descriptor: MetricDescriptor
    var labels: MetricLabels
    var value: MetricValue

    def __init__(
        out self,
        var descriptor: MetricDescriptor,
        var labels: MetricLabels,
        value: MetricValue,
    ) raises MetricError:
        _validate(descriptor.kind, value)
        self.descriptor = descriptor^
        self.labels = labels^
        self.value = value


trait MetricRecorder(Deinitable, Movable):
    comptime Error: Movable & Deinitable

    def record(self, sample: MetricSample) raises Self.Error:
        ...


trait HasMetricRecorder(Movable):
    comptime Recorder: MetricRecorder

    def metric_recorder(ref self) -> ref[self] Self.Recorder:
        ...


@fieldwise_init
struct MetricAggregate(Equatable, ImplicitlyCopyable, Movable):
    var kind: MetricKind
    var counter_total: UInt128
    var gauge: GaugeValue
    var count: UInt64
    var total: Duration
    var minimum: Duration
    var maximum: Duration

    @staticmethod
    def first(value: MetricValue) -> Self:
        return Self(
            value.kind,
            UInt128(value.delta),
            value.gauge_value,
            UInt64(1) if value.kind == .latency else UInt64(0),
            value.duration,
            value.duration,
            value.duration,
        )

    def add(mut self, value: MetricValue) raises MetricError:
        _validate(self.kind, value)
        if self.kind == .counter:
            var delta = UInt128(value.delta)
            if self.counter_total > UInt128.max - delta:
                raise MetricError(MetricError.Overflow)
            self.counter_total += delta
        elif self.kind == .gauge:
            self.gauge = value.gauge_value
        else:
            if self.count == UInt64.max:
                raise MetricError(MetricError.Overflow)
            var total: Duration
            try:
                total = self.total.checked_add(value.duration)
            except:
                raise MetricError(MetricError.Overflow)
            self.count += 1
            self.total = total
            self.minimum = (
                value.duration if value.duration
                < self.minimum else self.minimum
            )
            self.maximum = (
                value.duration if self.maximum
                < value.duration else self.maximum
            )

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == .counter:
            return self.counter_total == other.counter_total
        if self.kind == .gauge:
            return self.gauge == other.gauge
        return (
            self.count == other.count
            and self.total == other.total
            and self.minimum == other.minimum
            and self.maximum == other.maximum
        )


@fieldwise_init
struct MetricFormatError(ImplicitlyCopyable, Movable):
    var code: Int


struct PreparedMetricError(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    var kind: Int
    var _metric: MetricError
    var _memory: MemoryError
    comptime Metric = 1
    comptime Memory = 2
    comptime Formatter = 3
    comptime DuplicateLabel = 4

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[MetricError]()
        require_owned_capture[MemoryError]()

    def __init__(out self, error: MetricError):
        self.kind = Self.Metric
        self._metric = error
        self._memory = MemoryError(0)

    def __init__(out self, error: MemoryError):
        self.kind = Self.Memory
        self._metric = MetricError(0)
        self._memory = error.copy()

    def __init__(out self, *, kind: Int):
        self.kind = kind
        self._metric = MetricError(0)
        self._memory = MemoryError(0)

    def metric(self) -> Optional[MetricError]:
        if self.kind != Self.Metric:
            return None
        return self._metric

    def memory(self) -> Optional[MemoryError]:
        if self.kind != Self.Memory:
            return None
        return self._memory.copy()

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.Metric:
            return self._metric == other._metric
        if self.kind == Self.Memory:
            ref left = self._memory
            ref right = other._memory
            return (
                left.code == right.code
                and left.requested == right.requested
                and left.available == right.available
                and left.resource == right.resource
                and left.control == right.control
                and left.key == right.key
                and left.region == right.region
            )
        return True

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.Metric:
            writer.write("Metric(", self._metric, ")")
        elif self.kind == Self.Memory:
            writer.write("Memory(", self._memory, ")")
        elif self.kind == Self.Formatter:
            writer.write("Formatter")
        else:
            writer.write("DuplicateLabel")


@fieldwise_init
struct _Label(ImplicitlyCopyable, Movable):
    var name: Int
    var value: Int
    var end: Int


def _compare(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Int:
    for index in range(min(len(left), len(right))):
        if left[index] != right[index]:
            return -1 if left[index] < right[index] else 1
    return -1 if len(left) < len(right) else (
        1 if len(left) > len(right) else 0
    )


struct _RecorderTag(Movable):
    def __init__(out self):
        pass


struct PreparedMetricDraft[labels: Int](Movable, UnsafeAuditedCapture):
    var text: PreparedText
    var spans: Array[_Label, Self.labels]
    var count: Int
    var name_length: Int
    var kind: MetricKind
    var domain: MetricDomain
    var owner: SharedSlot[_RecorderTag]
    var _label_limit: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedText]()
        require_owned_capture[MetricKind]()
        require_owned_capture[MetricDomain]()
        require_owned_capture[SharedSlot[_RecorderTag]]()

    def __init__(
        out self,
        var text: PreparedText,
        kind: MetricKind,
        domain: MetricDomain,
        var owner: SharedSlot[_RecorderTag],
        *,
        limit: Int = Self.labels,
    ):
        self.text = text^
        self.spans = Array[_Label, Self.labels](fill=_Label(0, 0, 0))
        self.count = 0
        self.name_length = len(self.text)
        self.kind = kind
        self.domain = domain
        self.owner = owner^
        self._label_limit = limit

    def _push_label[
        F: def(mut PreparedText) raises MetricFormatError -> None
    ](mut self, name: StringSpan, formatter: F,) raises PreparedMetricError:
        if not validated_nonblank(name.as_bytes()):
            raise PreparedMetricError(MetricError(MetricError.EmptyLabel))
        var position = self.count
        for index in range(self.count):
            var label = self.spans[index]
            var compared = _compare(
                name.as_bytes(), self.text.bytes()[label.name : label.value]
            )
            if compared == 0:
                raise PreparedMetricError(
                    kind=PreparedMetricError.DuplicateLabel
                )
            if compared < 0:
                position = index
                break
        if self.count >= self._label_limit:
            raise PreparedMetricError(
                MemoryError(MemoryError.CollectionReservationFailed)
            )
        var start = len(self.text)
        self.text.write_string(name)
        var split = len(self.text)
        try:
            self.text.check()
        except error:
            self._rollback(start)
            raise PreparedMetricError(error)
        var formatter_failed = False
        try:
            formatter(self.text)
        except:
            formatter_failed = True
        try:
            self.text.check()
        except error:
            self._rollback(start)
            raise PreparedMetricError(error)
        if formatter_failed:
            self._rollback(start)
            raise PreparedMetricError(kind=PreparedMetricError.Formatter)
        try:
            _ = self.text.as_str()
        except:
            self._rollback(start)
            raise PreparedMetricError(kind=PreparedMetricError.Formatter)
        var index = self.count
        while index > position:
            self.spans[index] = self.spans[index - 1]
            index -= 1
        self.spans[position] = _Label(start, split, len(self.text))
        self.count += 1

    def _rollback(mut self, start: Int):
        try:
            self.text._bytes.truncate(start)
        except:
            pass
        self.text._failure = None

    def push_label[
        T: Writable
    ](mut self, name: StringSpan, value: T) raises PreparedMetricError:
        def format(mut text: PreparedText) raises MetricFormatError {value}:
            value.write_to(text)

        self._push_label(name, format)

    def push_label[
        F: def(mut PreparedText) raises MetricFormatError -> None
    ](mut self, name: StringSpan, formatter: F,) raises PreparedMetricError:
        self._push_label(name, formatter)


@fieldwise_init
struct _Identity[labels: Int](Movable, UnsafeAuditedCapture):
    var text: PreparedBytes
    var spans: Array[_Label, Self.labels]
    var count: Int
    var name_length: Int
    var kind: MetricKind
    var domain: MetricDomain

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedBytes]()
        require_owned_capture[_Label]()
        require_owned_capture[MetricKind]()
        require_owned_capture[MetricDomain]()


@fieldwise_init
struct PreparedMetricSeries[bound: Int](Movable):
    var _identity: SharedSlot[_Identity[Self.bound]]
    var aggregate: MetricAggregate

    def name(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self._identity.value().text.as_span()[
            : self._identity.value().name_length
        ]

    def kind(self) -> MetricKind:
        return self._identity.value().kind

    def domain(self) -> MetricDomain:
        return self._identity.value().domain

    def label_count(self) -> Int:
        return self._identity.value().count

    def label_name(
        self, index: Int
    ) raises MemoryError -> Span[mut=False, UInt8, origin_of(self)]:
        var identity = self._identity._unsafe_mut_pointer()
        if index < 0 or index >= identity[].count:
            raise MemoryError(MemoryError.InvalidRange, index, identity[].count)
        var label = identity[].spans[index]
        return self._identity.value().text.as_span()[label.name : label.value]

    def label_value(
        self, index: Int
    ) raises MemoryError -> Span[mut=False, UInt8, origin_of(self)]:
        var identity = self._identity._unsafe_mut_pointer()
        if index < 0 or index >= identity[].count:
            raise MemoryError(MemoryError.InvalidRange, index, identity[].count)
        var label = identity[].spans[index]
        return self._identity.value().text.as_span()[label.value : label.end]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._identity.try_clone(), self.aggregate)

    def labels(self) -> PreparedMetricLabelItems[Self.bound, origin_of(self)]:
        return PreparedMetricLabelItems(Pointer(to=self), 0)


@fieldwise_init
struct PreparedMetricLabelItems[bound: Int, origin: ImmOrigin](
    ImplicitlyCopyable, Iterator
):
    comptime Element = MetricLabelEntry[Self.origin]
    var _owner: Pointer[PreparedMetricSeries[Self.bound], Self.origin]
    var _index: Int

    def __iter__(self) -> Self:
        return self

    def __next__(mut self) raises StopIteration -> Self.Element:
        ref identity = self._owner[]._identity.value()
        if self._index >= identity.count:
            raise StopIteration()
        var label = identity.spans[self._index]
        self._index += 1
        var key_bytes = identity.text.as_span()[label.name : label.value]
        var value_bytes = identity.text.as_span()[label.value : label.end]
        var key = StringSpan[Self.origin](
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Self.origin](
                    unsafe_from_address=Int(key_bytes.unsafe_ptr())
                ),
                length=len(key_bytes),
            )
        )
        var value = StringSpan[Self.origin](
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Self.origin](
                    unsafe_from_address=Int(value_bytes.unsafe_ptr())
                ),
                length=len(value_bytes),
            )
        )
        return Self.Element(key, value)


struct _MetricState[series: Int, labels: Int](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var entries: Array[Optional[PreparedMetricSeries[Self.labels]], Self.series]
    var count: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Reviewed fixed lock and inline array; every occupied entry owns its
        # immutable identity. There are no retained borrowed application values.
        require_owned_capture[PreparedMetricSeries[Self.labels]]()

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.entries = Array[
            Optional[PreparedMetricSeries[Self.labels]], Self.series
        ](
            fill_with=lambda (index: Int) -> Optional[
                PreparedMetricSeries[Self.labels]
            ]: None
        )
        self.count = 0

    def insert(
        mut self, index: Int, var entry: PreparedMetricSeries[Self.labels]
    ):
        var cursor = self.count
        while cursor > index:
            self.entries[cursor] = self.entries[cursor - 1].take()
            cursor -= 1
        self.entries[index] = entry^
        self.count += 1


struct _Snapshot[series: Int, labels: Int](Movable, UnsafeAuditedCapture):
    var entries: Array[Optional[PreparedMetricSeries[Self.labels]], Self.series]
    var count: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMetricSeries[Self.labels]]()

    def __init__(out self):
        self.entries = Array[
            Optional[PreparedMetricSeries[Self.labels]], Self.series
        ](
            fill_with=lambda (index: Int) -> Optional[
                PreparedMetricSeries[Self.labels]
            ]: None
        )
        self.count = 0


@fieldwise_init
struct PreparedMetricSnapshot[capacity: Int, labels: Int](Movable, Sized):
    var _slot: SlotLease[_Snapshot[Self.capacity, Self.labels]]

    def count(self) -> Int:
        return self._slot.value().count

    def __len__(self) -> Int:
        return self.count()

    def series(ref self) -> ref[self] Self:
        return self

    def get(
        ref self, index: Int
    ) raises MemoryError -> ref[self] PreparedMetricSeries[Self.labels]:
        if index < 0 or index >= self.count():
            raise MemoryError(MemoryError.InvalidRange, index, self.count())
        ref entry = self._slot.value().entries[index].value()
        # SAFETY: this snapshot owns the admitted page and the returned entry.
        # Reattach its origin to that whole owner, rather than Optional's view.
        return Pointer[PreparedMetricSeries[Self.labels], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=entry))
        )[]


def _compare_identity[
    L: Int
](left: _Identity[L], right: PreparedMetricDraft[L]) -> Int:
    var compared = _compare(
        left.text.as_span()[: left.name_length],
        right.text.bytes()[: right.name_length],
    )
    if compared != 0:
        return compared
    if left.kind != right.kind:
        return -1 if left.kind.code < right.kind.code else 1
    if left.domain != right.domain:
        return -1 if left.domain.code < right.domain.code else 1
    for index in range(min(left.count, right.count)):
        var first = left.spans[index]
        var second = right.spans[index]
        compared = _compare(
            left.text.as_span()[first.name : first.value],
            right.text.bytes()[second.name : second.value],
        )
        if compared != 0:
            return compared
        compared = _compare(
            left.text.as_span()[first.value : first.end],
            right.text.bytes()[second.value : second.end],
        )
        if compared != 0:
            return compared
    return -1 if left.count < right.count else (
        1 if left.count > right.count else 0
    )


def _compare_sample[L: Int](left: _Identity[L], right: MetricSample) -> Int:
    var compared = _compare(
        left.text.as_span()[: left.name_length],
        right.descriptor.name.as_str().as_bytes(),
    )
    if compared != 0:
        return compared
    if left.kind != right.descriptor.kind:
        return -1 if left.kind.code < right.descriptor.kind.code else 1
    if left.domain != right.descriptor.domain:
        return -1 if left.domain.code < right.descriptor.domain.code else 1
    var labels = len(right.labels.as_map())
    for index in range(min(left.count, labels)):
        var span = left.spans[index]
        var entry = right.labels._entry_at(index)
        compared = _compare(
            left.text.as_span()[span.name : span.value], entry[0].as_bytes()
        )
        if compared == 0:
            compared = _compare(
                left.text.as_span()[span.value : span.end], entry[1].as_bytes()
            )
        if compared != 0:
            return compared
    return -1 if left.count < labels else (1 if left.count > labels else 0)


struct PreparedMetricRecorder[series: Int, labels: Int](
    HasMetricRecorder, MetricRecorder
):
    comptime Error = PreparedMetricError
    comptime Recorder = Self

    def metric_recorder(ref self) -> ref[self] Self:
        return self

    var _state: SharedSlot[_MetricState[Self.series, Self.labels]]
    var _tag: SharedSlot[_RecorderTag]
    var identities: PreparedBytePool
    var drafts: PreparedBytePool
    var controls: PreparedMemory
    var snapshots: PreparedMemory
    var _limit: Int
    var _label_limit: Int

    def __init__(
        out self,
        states: PreparedMemory,
        var identities: PreparedBytePool,
        var drafts: PreparedBytePool,
        var controls: PreparedMemory,
        var snapshots: PreparedMemory,
    ) raises MemoryError:
        comptime assert (
            Self.series > 0 and Self.labels >= 0
        ), "metric storage capacities must be valid"
        self._state = (
            states.reserve[_MetricState[Self.series, Self.labels]]()
            .initialize(_MetricState[Self.series, Self.labels]())
            .share()
        )
        self._tag = (
            controls.reserve[_RecorderTag]().initialize(_RecorderTag()).share()
        )
        self.identities = identities^
        self.drafts = drafts^
        self.controls = controls^
        self.snapshots = snapshots^
        self._limit = Self.series
        self._label_limit = Self.labels

    @staticmethod
    def prepare[
        IdentityTag: AnyType, DraftTag: AnyType
    ](
        states: PreparedMemory,
        var identity_slots: Region[IdentityTag],
        var draft_slots: Region[DraftTag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        snapshots: PreparedMemory,
        capacity: PreparedMetricCapacity,
    ) raises MemoryError -> Self:
        capacity.validate()
        if (
            capacity.series > Self.series
            or capacity.labels_per_series > Self.labels
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        if (
            identity_slots.select(RegionKey[IdentityTag]()).usage().capacity
            != capacity.series
            or draft_slots.select(RegionKey[DraftTag]()).usage().capacity
            != capacity.drafts
            or snapshots.usage().capacity != capacity.snapshots
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var identities = PreparedBytePool(
            identity_slots^, backing, controls, capacity.bytes_per_series
        )
        var drafts = PreparedBytePool(
            draft_slots^, backing, controls, capacity.bytes_per_series
        )
        var result = Self(
            states,
            identities^,
            drafts^,
            controls.try_clone(),
            snapshots.try_clone(),
        )
        result._limit = capacity.series
        result._label_limit = capacity.labels_per_series
        return result^

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_state=self._state.try_clone(),
            unsafe_tag=self._tag.try_clone(),
            identities=self.identities.try_clone(),
            drafts=self.drafts.try_clone(),
            controls=self.controls.try_clone(),
            snapshots=self.snapshots.try_clone(),
            limit=self._limit,
            label_limit=self._label_limit,
        )

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_MetricState[Self.series, Self.labels]],
        var unsafe_tag: SharedSlot[_RecorderTag],
        var identities: PreparedBytePool,
        var drafts: PreparedBytePool,
        var controls: PreparedMemory,
        var snapshots: PreparedMemory,
        limit: Int = Self.series,
        label_limit: Int = Self.labels,
    ):
        """Unsafe: all owners belong to the same live prepared recorder."""
        self._state = unsafe_state^
        self._tag = unsafe_tag^
        self.identities = identities^
        self.drafts = drafts^
        self.controls = controls^
        self.snapshots = snapshots^
        self._limit = limit
        self._label_limit = label_limit

    def with_capacity(
        deinit self, capacity: MetricCapacity
    ) raises MemoryError -> Self:
        capacity.validate()
        if capacity.limit > Self.series:
            raise MemoryError(
                MemoryError.CapacityExceeded, capacity.limit, Self.series
            )
        self._limit = Self.series if capacity.limit == -1 else capacity.limit
        return self^

    def _reserve_series[
        F: def(mut PreparedText) raises MetricFormatError -> None
    ](
        self,
        formatter: F,
        kind: MetricKind,
        domain: MetricDomain,
    ) raises PreparedMetricError -> PreparedMetricDraft[Self.labels]:
        var text: PreparedText
        var tag: SharedSlot[_RecorderTag]
        try:
            text = PreparedText(self.drafts.checkout())
            tag = self._tag.try_clone()
        except error:
            raise PreparedMetricError(error)
        var formatter_failed = False
        try:
            formatter(text)
        except:
            formatter_failed = True
        try:
            text.check()
        except error:
            raise PreparedMetricError(error)
        if formatter_failed:
            raise PreparedMetricError(kind=PreparedMetricError.Formatter)
        var blank: Bool
        try:
            blank = not validated_nonblank(text.as_str().as_bytes())
        except:
            raise PreparedMetricError(kind=PreparedMetricError.Formatter)
        if blank:
            raise PreparedMetricError(MetricError(MetricError.EmptyName))
        return PreparedMetricDraft[Self.labels](
            text^, kind, domain, tag^, limit=self._label_limit
        )

    def reserve_series[
        T: Writable
    ](
        self,
        name: T,
        kind: MetricKind,
        domain: MetricDomain,
    ) raises PreparedMetricError -> PreparedMetricDraft[Self.labels]:
        def format(mut text: PreparedText) raises MetricFormatError {name}:
            name.write_to(text)

        return self._reserve_series(format, kind, domain)

    def reserve_series[
        F: def(mut PreparedText) raises MetricFormatError -> None
    ](
        self,
        formatter: F,
        kind: MetricKind,
        domain: MetricDomain,
    ) raises PreparedMetricError -> PreparedMetricDraft[Self.labels]:
        return self._reserve_series(formatter, kind, domain)

    def series_count(self) -> Int:
        var pointer = self._state._unsafe_mut_pointer()
        var gate_scope = _MetricLock(
            Pointer(to=self._state), Pointer(to=pointer[].gate)
        )
        with gate_scope:
            return pointer[].count

    def record_prepared(
        self, draft: PreparedMetricDraft[Self.labels], value: MetricValue
    ) raises PreparedMetricError:
        if Int(draft.owner._unsafe_mut_pointer()) != Int(
            self._tag._unsafe_mut_pointer()
        ):
            raise PreparedMetricError(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        if (
            draft.count < 0
            or draft.count > Self.labels
            or draft.name_length < 0
            or draft.name_length > len(draft.text)
        ):
            raise PreparedMetricError(MemoryError(MemoryError.InvalidLayout))
        for index in range(draft.count):
            var span = draft.spans[index]
            if (
                span.name < 0
                or span.name > span.value
                or span.value > span.end
                or span.end > len(draft.text)
            ):
                raise PreparedMetricError(
                    MemoryError(MemoryError.InvalidLayout)
                )
        try:
            _validate(draft.kind, value)
        except error:
            raise PreparedMetricError(error)
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var gate_scope = _MetricLock(
            Pointer(to=self._state), Pointer(to=state.gate)
        )
        with gate_scope:
            var position = state.count
            for index in range(state.count):
                var compared = _compare_identity(
                    state.entries[index].value()._identity.value(), draft
                )
                if compared == 0:
                    try:
                        state.entries[index].value().aggregate.add(value)
                    except error:
                        raise PreparedMetricError(error)
                    return
                if compared > 0:
                    position = index
                    break
            if state.count >= self._limit:
                raise PreparedMetricError(
                    MetricError(MetricError.CapacityReached)
                )
            var text: PreparedText
            var identity: SharedSlot[_Identity[Self.labels]]
            try:
                text = PreparedText(self.identities.checkout())
                text.write_bytes(draft.text.bytes())
                text.check()
                identity = (
                    self.controls.reserve[_Identity[Self.labels]]()
                    .initialize(
                        _Identity[Self.labels](
                            text^.into_bytes(),
                            draft.spans.copy(),
                            draft.count,
                            draft.name_length,
                            draft.kind,
                            draft.domain,
                        )
                    )
                    .share()
                )
            except error:
                raise PreparedMetricError(error)
            state.insert(
                position,
                PreparedMetricSeries[Self.labels](
                    identity^, MetricAggregate.first(value)
                ),
            )

    def record(self, sample: MetricSample) raises PreparedMetricError:
        # Direct samples do not consume formatting drafts, including when every
        # draft is held. Only new resident identities need physical admission.
        try:
            _validate(sample.descriptor.kind, sample.value)
        except error:
            raise PreparedMetricError(error)
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var gate_scope = _MetricLock(
            Pointer(to=self._state), Pointer(to=state.gate)
        )
        with gate_scope:
            var position = state.count
            for index in range(state.count):
                ref identity = state.entries[index].value()._identity.value()
                var compared = _compare_sample(identity, sample)
                if compared == 0:
                    try:
                        state.entries[index].value().aggregate.add(sample.value)
                    except error:
                        raise PreparedMetricError(error)
                    return
                if compared > 0:
                    position = index
                    break
            if state.count >= self._limit:
                raise PreparedMetricError(
                    MetricError(MetricError.CapacityReached)
                )
            var label_count = len(sample.labels.as_map())
            if label_count > self._label_limit:
                raise PreparedMetricError(
                    MemoryError(MemoryError.CollectionReservationFailed)
                )
            var text: PreparedText
            var spans = Array[_Label, Self.labels](fill=_Label(0, 0, 0))
            var owner: SharedSlot[_Identity[Self.labels]]
            try:
                text = PreparedText(self.identities.checkout())
                text.write_string(sample.descriptor.name.as_str())
                var name_length = len(text)
                for index in range(label_count):
                    var entry = sample.labels._entry_at(index)
                    var start = len(text)
                    text.write_string(entry[0])
                    var split = len(text)
                    text.write_string(entry[1])
                    spans[index] = _Label(start, split, len(text))
                text.check()
                owner = (
                    self.controls.reserve[_Identity[Self.labels]]()
                    .initialize(
                        _Identity[Self.labels](
                            text^.into_bytes(),
                            spans^,
                            label_count,
                            name_length,
                            sample.descriptor.kind,
                            sample.descriptor.domain,
                        )
                    )
                    .share()
                )
            except error:
                raise PreparedMetricError(error)
            state.insert(
                position,
                PreparedMetricSeries[Self.labels](
                    owner^, MetricAggregate.first(sample.value)
                ),
            )

    def snapshot(
        self,
    ) raises PreparedMetricError -> PreparedMetricSnapshot[
        Self.series, Self.labels
    ]:
        var snapshot: SlotLease[_Snapshot[Self.series, Self.labels]]
        try:
            snapshot = self.snapshots.reserve[
                _Snapshot[Self.series, Self.labels]
            ]().initialize(_Snapshot[Self.series, Self.labels]())
        except error:
            raise PreparedMetricError(error)
        var pointer = self._state._unsafe_mut_pointer()
        var gate_scope = _MetricLock(
            Pointer(to=self._state), Pointer(to=pointer[].gate)
        )
        with gate_scope:
            for index in range(pointer[].count):
                try:
                    snapshot.value().entries[index] = (
                        pointer[].entries[index].value().try_clone()
                    )
                    snapshot.value().count += 1
                except error:
                    raise PreparedMetricError(error)
        return PreparedMetricSnapshot[Self.series, Self.labels](snapshot^)


def _record_metric[
    R: HasMemory & HasMetricRecorder
](sample: MetricSample, mut env: R,) -> Outcome[NoneType, R.Recorder.Error]:
    try:
        env.metric_recorder().record(sample)
        return Outcome[NoneType, R.Recorder.Error].success(None)
    except error:
        return Outcome[NoneType, R.Recorder.Error].failure(error^)


def record_metric[
    R: HasMemory & HasMetricRecorder,
    on_memory: def(MemoryError) thin -> R.Recorder.Error,
](var sample: MetricSample, mut construction: PreparedMemory) -> Effect[
    NoneType, R.Recorder.Error, R
]:
    return Effect[NoneType, R.Recorder.Error, R].leaf[
        MetricSample, _record_metric[R], on_memory
    ](sample^, construction)


@fieldwise_init
struct MetricCapacity(Equatable, ImplicitlyCopyable, Movable):
    """Cardinality policy; unbounded still observes the supplied physical budget.
    """

    var limit: Int

    @staticmethod
    def unbounded() -> Self:
        return Self(-1)

    @staticmethod
    def bounded(limit: Int) raises MemoryError -> Self:
        if limit <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        return Self(limit)

    def validate(self) raises MemoryError:
        if self.limit == -1 or self.limit > 0:
            return
        raise MemoryError(MemoryError.InvalidRange, self.limit, 1)

    def __eq__(self, other: Self) -> Bool:
        return self.limit == other.limit


@fieldwise_init
struct MetricSeries(Movable):
    var descriptor: MetricDescriptor
    var labels: MetricLabels
    var aggregate: MetricAggregate

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.descriptor.try_clone(), self.labels.try_clone(), self.aggregate
        )


def _series_less(left: MetricSeries, right: MetricSeries) -> Bool:
    if left.descriptor != right.descriptor:
        return left.descriptor < right.descriptor
    return left.labels < right.labels


struct _MemoryMetrics(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var entries: PreparedValues[MetricSeries]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[MetricSeries]()

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.entries = PreparedValues[MetricSeries]()


struct MemoryMetricRecorder(HasMetricRecorder, MetricRecorder):
    """Ordinary growing semantics over explicit R-selected typed storage."""

    comptime Error = PreparedMetricError
    comptime Recorder = Self

    def metric_recorder(ref self) -> ref[self] Self:
        return self

    var _state: SharedSlot[_MemoryMetrics]
    var _values: PreparedMemory
    var _capacity: MetricCapacity

    def __init__(
        out self,
        capacity: MetricCapacity,
        controls: PreparedMemory,
        values: PreparedMemory,
    ) raises MemoryError:
        capacity.validate()
        self._values = values.try_clone()
        self._state = (
            controls.reserve[_MemoryMetrics]()
            .initialize(_MemoryMetrics())
            .share()
        )
        self._capacity = capacity

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_MemoryMetrics],
        var values: PreparedMemory,
        capacity: MetricCapacity,
    ):
        self._state = unsafe_state^
        self._values = values^
        self._capacity = capacity

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_state=self._state.try_clone(),
            values=self._values.try_clone(),
            capacity=self._capacity,
        )

    def record(self, sample: MetricSample) raises PreparedMetricError:
        try:
            _validate(sample.descriptor.kind, sample.value)
        except error:
            raise PreparedMetricError(error)
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var lock = _MetricLock(Pointer(to=self._state), Pointer(to=state.gate))
        with lock:
            for index in range(len(state.entries)):
                ref existing = state.entries._unsafe_at(index)
                if (
                    existing.descriptor == sample.descriptor
                    and existing.labels == sample.labels
                ):
                    try:
                        existing.aggregate.add(sample.value)
                    except error:
                        raise PreparedMetricError(error)
                    return
            if (
                self._capacity.limit >= 0
                and len(state.entries) >= self._capacity.limit
            ):
                raise PreparedMetricError(
                    MetricError(MetricError.CapacityReached)
                )
            if len(state.entries) == Int.max:
                raise PreparedMetricError(MetricError(MetricError.Overflow))
            var entry: MetricSeries
            try:
                entry = MetricSeries(
                    sample.descriptor.try_clone(),
                    sample.labels.try_clone(),
                    MetricAggregate.first(sample.value),
                )
                if len(state.entries) == state.entries.capacity():
                    var current = state.entries.capacity()
                    var required = len(state.entries) + 1
                    var next_capacity = (
                        max(required, current * 2) if current
                        <= Int.max // 2 else required
                    )
                    if (
                        self._capacity.limit >= 0
                        and next_capacity > self._capacity.limit
                    ):
                        next_capacity = self._capacity.limit
                    try:
                        state.entries.reserve_capacity(
                            self._values, next_capacity
                        )
                    except error:
                        if next_capacity > required:
                            state.entries.reserve_capacity(
                                self._values, required
                            )
                        else:
                            raise error^
                state.entries.append(entry^)
            except error:
                raise PreparedMetricError(error)

    def series_count(self) -> Int:
        var pointer = self._state._unsafe_mut_pointer()
        var lock = _MetricLock(
            Pointer(to=self._state), Pointer(to=pointer[].gate)
        )
        with lock:
            return len(pointer[].entries)

    def snapshot(
        self, memory: PreparedMemory
    ) raises MemoryError -> PreparedValues[MetricSeries]:
        var result = PreparedValues[MetricSeries]()
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var lock = _MetricLock(Pointer(to=self._state), Pointer(to=state.gate))
        with lock:
            result.reserve_capacity(memory, len(state.entries))
            # Select immutable lexical ranks without an auxiliary sorting allocation.
            for rank in range(len(state.entries)):
                for index in range(len(state.entries)):
                    var position = 0
                    for other in range(len(state.entries)):
                        if _series_less(
                            state.entries._unsafe_at(other),
                            state.entries._unsafe_at(index),
                        ):
                            position += 1
                    if position == rank:
                        result.append(
                            state.entries._unsafe_at(index).try_clone()
                        )
                        break
        return result^


@fieldwise_init
struct PreparedMetricCapacity(Equatable, ImplicitlyCopyable, Movable, Writable):
    var series: Int
    var labels_per_series: Int
    var bytes_per_series: Int
    var drafts: Int
    var snapshots: Int

    def __eq__(self, other: Self) -> Bool:
        return (
            self.series == other.series
            and self.labels_per_series == other.labels_per_series
            and self.bytes_per_series == other.bytes_per_series
            and self.drafts == other.drafts
            and self.snapshots == other.snapshots
        )

    def validate(self) raises MemoryError:
        if (
            self.series <= 0
            or self.labels_per_series < 0
            or self.bytes_per_series < 0
            or self.drafts <= 0
            or self.snapshots <= 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)

    def storage_bytes[
        series: Int, labels: Int
    ](self, alignment: Int = CACHE_LINE_ALIGNMENT) raises MemoryError -> Int:
        """Demand for matching independent component shapes.

        The actual enclosing MemoryPlan and shared control-region geometry
        remain authoritative; no backing is created by this calculation.
        """
        self.validate()
        if self.series > series or self.labels_per_series > labels:
            raise MemoryError(MemoryError.InvalidLayout)
        var total = PreparedBytePool.storage_bytes(
            self.series, self.bytes_per_series, alignment
        )
        total = _checked_add(
            total,
            PreparedBytePool.storage_bytes(
                self.drafts, self.bytes_per_series, alignment
            ),
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                1, size_of[_MetricState[series, labels]](), alignment
            ),
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                _checked_add(self.series, 1),
                size_of[_Identity[labels]](),
                alignment,
            ),
        )
        return _checked_add(
            total,
            PreparedMemory.storage_bytes(
                self.snapshots, size_of[_Snapshot[series, labels]](), alignment
            ),
        )
