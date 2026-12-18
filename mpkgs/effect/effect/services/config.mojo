"""Typed configuration paths and explicitly prepared synchronous storage."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.builtin.comparable import Comparable
from std.sys import size_of
from ..core.text_validation import validated_nonblank
from ..memory.buffer import PreparedValues
from .text import PreparedText
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, LibraryDefect
from ..core.computation import (
    Effect,
    Exit,
    EffectConstruction,
    HasMemory,
    _GraphState,
)
from ..encoding.bytes import (
    PreparedBytePool,
    PreparedBytes,
    SharedPreparedBytes,
    ByteBuffer,
)
from ..encoding.owned import EncodingBytes
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Region,
    RegionKey,
    _checked_add,
    _checked_mul,
)
from ..schema.json import JsonValue


struct _ConfigLock[T: Movable & Deinitable, origin: ImmOrigin]:
    var owner: Pointer[SharedSlot[Self.T], Self.origin]
    var lock: BlockingScopedLock[origin=MutUnsafeUntrackedOrigin]

    def __init__(
        out self,
        owner: Pointer[SharedSlot[Self.T], Self.origin],
        gate: Pointer[BlockingSpinLock, MutUnsafeUntrackedOrigin],
    ):
        self.owner = owner
        self.lock = BlockingScopedLock(gate)

    def __enter__(mut self):
        self.lock.__enter__()

    def __exit__(mut self):
        self.lock.__exit__()
        _ = self.owner[]


struct ConfigPathError(Copyable, Equatable, Movable, Writable):
    var code: Int
    var memory: Optional[MemoryError]
    comptime EmptyPath = 1
    comptime EmptySegment = 2
    comptime Storage = 3

    def __init__(out self, code: Int):
        self.code = code
        self.memory = None

    def __init__(out self, error: MemoryError):
        self.code = Self.Storage
        self.memory = error.copy()

    def __eq__(self, other: Self) -> Bool:
        if self.code != other.code:
            return False
        if Bool(self.memory) != Bool(other.memory):
            return False
        if self.memory:
            ref left = self.memory.value()
            ref right = other.memory.value()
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
        if self.code == Self.EmptyPath:
            writer.write("EmptyPath")
        elif self.code == Self.EmptySegment:
            writer.write("EmptySegment")
        else:
            writer.write("Storage")


@fieldwise_init
struct _Segments(Movable):
    var bytes: EncodingBytes


struct ConfigPath(Comparable, Movable, Writable):
    """Consumer-owned segments; no delimiter or environment naming policy."""

    var _segments: Optional[SharedSlot[_Segments]]
    var _prepared: Optional[SharedPreparedBytes]
    var _count: Int

    def __init__(
        out self, var segments: List[String], controls: PreparedMemory
    ) raises ConfigPathError:
        if len(segments) == 0:
            raise ConfigPathError(ConfigPathError.EmptyPath)
        for segment in segments:
            if not validated_nonblank(StringSpan(segment).as_bytes()):
                raise ConfigPathError(ConfigPathError.EmptySegment)
        self._count = len(segments)
        self._prepared = None
        try:
            var length = 0
            for segment in segments:
                length = _checked_add(
                    length, _checked_add(8, segment.byte_length())
                )
            var bytes = EncodingBytes(controls)
            bytes.reserve_exact(length)
            for segment in segments:
                var size = UInt64(segment.byte_length())
                for part in range(8):
                    bytes.append(UInt8((size >> UInt64(56 - part * 8)) & 255))
                bytes.extend(StringSpan(segment).as_bytes())
            self._segments = (
                controls.reserve[_Segments]()
                .initialize(_Segments(bytes^))
                .share()
            )
        except error:
            raise ConfigPathError(error)

    def __init__(
        out self,
        *,
        var unsafe_segments: Optional[SharedSlot[_Segments]],
        var unsafe_prepared: Optional[SharedPreparedBytes],
        unsafe_count: Int,
    ):
        """Unsafe: exactly one owner contains the validated nonempty segments.
        """
        self._segments = unsafe_segments^
        self._prepared = unsafe_prepared^
        self._count = unsafe_count

    @staticmethod
    def prepare[
        segment_origin: ImmOrigin
    ](
        segments: Span[mut=False, StringSpan[segment_origin], _],
        keys: PreparedBytePool,
        controls: PreparedMemory,
    ) raises ConfigPathError -> Self:
        if len(segments) == 0:
            raise ConfigPathError(ConfigPathError.EmptyPath)
        for segment in segments:
            if not validated_nonblank(segment.as_bytes()):
                raise ConfigPathError(ConfigPathError.EmptySegment)
        try:
            var bytes = keys.checkout()
            for segment in segments:
                var length = UInt64(segment.byte_length())
                for part in range(8):
                    bytes.append(UInt8((length >> UInt64(56 - part * 8)) & 255))
                bytes.extend(segment.as_bytes())
            var prepared = bytes^.share(controls)
            return Self(
                unsafe_segments=None,
                unsafe_prepared=prepared^,
                unsafe_count=len(segments),
            )
        except error:
            raise ConfigPathError(error)

    def try_clone(self) raises MemoryError -> Self:
        if self._segments:
            return Self(
                unsafe_segments=self._segments.value().try_clone(),
                unsafe_prepared=None,
                unsafe_count=self._count,
            )
        if self._prepared:
            return Self(
                unsafe_segments=None,
                unsafe_prepared=self._prepared.value().try_clone(),
                unsafe_count=self._count,
            )
        raise MemoryError(MemoryError.InvalidLayout)

    def count(self) -> Int:
        if self._segments:
            return min(
                max(self._count, 0),
                len(self._segments.value().value().bytes) // 8,
            )
        if self._prepared:
            return min(max(self._count, 0), len(self._prepared.value()) // 8)
        return 0

    def segment(self, index: Int) -> Optional[StringSpan[origin_of(self)]]:
        if index < 0 or index >= self.count():
            return None
        var input: Span[mut=False, UInt8, origin_of(self)]
        if self._segments:
            var bytes = self._segments.value().value().bytes.as_slice()
            # SAFETY: this whole path retains the immutable encoded byte owner.
            input = Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        elif self._prepared:
            var bytes = self._prepared.value().as_span()
            # SAFETY: this whole path retains the immutable prepared byte owner.
            input = Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        else:
            return None
        var offset = 0
        for current in range(index + 1):
            if len(input) - offset < 8:
                return None
            var length = UInt64(0)
            for part in range(8):
                length = (length << 8) | UInt64(input[offset + part])
            offset += 8
            if length == 0 or length > UInt64(len(input) - offset):
                return None
            if current == index:
                # The origin belongs to this whole path owner, not Optional's
                # transient view. Checked decoding rejects forged byte metadata.
                var bytes = Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(input.unsafe_ptr()) + offset
                    ),
                    length=Int(length),
                )
                try:
                    return StringSpan(from_utf8=bytes)
                except:
                    return None
            offset += Int(length)
        return None

    def equals(self, other: Self) -> Bool:
        if self.count() != other.count():
            return False
        for index in range(self.count()):
            var left = self.segment(index)
            var right = other.segment(index)
            if not left or not right or left.value() != right.value():
                return False
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write("ConfigPath([")
        for index in range(self.count()):
            if index:
                writer.write(", ")
            var segment = self.segment(index)
            if segment:
                segment.value().write_repr_to(writer)
        writer.write("])")

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)

    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)

    def __lt__(self, other: Self) -> Bool:
        for index in range(min(self.count(), other.count())):
            var left = self.segment(index)
            var right = other.segment(index)
            if left.value() != right.value():
                return left.value() < right.value()
        return self.count() < other.count()

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other

    def segments(self) -> ConfigPathSegments[origin_of(self)]:
        return ConfigPathSegments(Pointer(to=self), 0)


@fieldwise_init
struct ConfigPathSegments[origin: ImmOrigin](
    ImplicitlyCopyable, Iterator, Sized
):
    comptime Element = StringSpan[Self.origin]
    var _owner: Pointer[ConfigPath, Self.origin]
    var _index: Int

    def __len__(self) -> Int:
        return self._owner[].count()

    def __iter__(self) -> Self:
        return self

    def get(self, index: Int) -> Optional[Self.Element]:
        var segment = self._owner[].segment(index)
        if not segment:
            return None
        var bytes = segment.value().as_bytes()
        return StringSpan[Self.origin](
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Self.origin](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )

    def __next__(mut self) raises StopIteration -> Self.Element:
        if self._index >= len(self):
            raise StopIteration()
        var value = self.get(self._index)
        self._index += 1
        if value:
            return value.take()
        raise StopIteration()


def _same_bytes(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    if len(left) != len(right):
        return False
    for index in range(len(left)):
        if left[index] != right[index]:
            return False
    return True


trait PreparedConfigStore(Deinitable, Movable):
    comptime Error: Movable & Deinitable

    def try_get(
        self, path: ConfigPath
    ) raises Self.Error -> Optional[JsonValue]:
        ...


trait HasPreparedConfigStore(Movable):
    comptime Store: PreparedConfigStore

    def prepared_config_store(ref self) -> ref[self] Self.Store:
        ...


@fieldwise_init
struct PreparedMemoryConfigCapacity(ImplicitlyCopyable, Movable, Writable):
    var entries: Int
    var segments_per_path: Int
    var key_bytes_per_path: Int

    def validate(self) raises MemoryError:
        if (
            self.entries < 0
            or self.segments_per_path < 0
            or self.key_bytes_per_path < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)

    def demand[
        entry_bound: Int, segment_bound: Int
    ](
        self, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> PreparedMemoryConfigDemand:
        self.validate()
        if (
            self.entries != entry_bound
            or self.segments_per_path > segment_bound
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var total = _checked_add(
            PreparedMemory.storage_bytes(
                1,
                size_of[_ConfigState[entry_bound, segment_bound]](),
                alignment,
            ),
            PreparedBytePool.storage_bytes(
                self.entries, self.key_bytes_per_path, alignment
            ),
        )
        var spans = _checked_mul(
            _checked_mul(self.entries, segment_bound), size_of[_KeySpan]()
        )
        var keys = _checked_mul(self.entries, self.key_bytes_per_path)
        return PreparedMemoryConfigDemand(
            total, total - spans - keys, spans, keys
        )


@fieldwise_init
struct PreparedMemoryConfigDemand(ImplicitlyCopyable, Writable):
    var region_bytes: Int
    var entry_and_state_bytes: Int
    var segment_bytes: Int
    var key_bytes: Int


@fieldwise_init
struct _KeySpan(ImplicitlyCopyable, Movable):
    var start: Int
    var end: Int


struct _ConfigEntry[segments: Int](Movable, UnsafeAuditedCapture):
    var key: PreparedBytes
    var spans: Array[_KeySpan, Self.segments]
    var count: Int
    var value: Optional[JsonValue]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedBytes]()
        require_owned_capture[JsonValue]()

    def __init__(out self, var key: PreparedBytes):
        self.key = key^
        self.spans = Array[_KeySpan, Self.segments](fill=_KeySpan(0, 0))
        self.count = 0
        self.value = None

    def matches(self, path: ConfigPath) -> Bool:
        if not self.value or self.count != path.count():
            return False
        for index in range(self.count):
            var segment = path.segment(index)
            if not segment:
                return False
            var span = self.spans[index]
            if not _same_bytes(
                self.key.as_span()[span.start : span.end],
                segment.value().as_bytes(),
            ):
                return False
        return True

    def replace(mut self, var value: JsonValue) -> Optional[JsonValue]:
        var previous: Optional[JsonValue] = None
        if self.value:
            previous = self.value.take()
        self.value = value^
        return previous^

    def remove(mut self) -> Optional[JsonValue]:
        var previous: Optional[JsonValue] = None
        if self.value:
            previous = self.value.take()
        self.count = 0
        try:
            self.key.truncate(0)
        except:
            pass
        return previous^


struct _ConfigState[capacity: Int, segments: Int](
    Movable, UnsafeAuditedCapture
):
    var gate: BlockingSpinLock
    var entries: Array[Optional[_ConfigEntry[Self.segments]], Self.capacity]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Reviewed fixed lock; each optional entry owns actual prepared key
        # bytes and its immutable document owner. No source reference is stored.
        require_owned_capture[_ConfigEntry[Self.segments]]()

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.entries = Array[
            Optional[_ConfigEntry[Self.segments]], Self.capacity
        ](
            fill_with=lambda (index: Int) -> Optional[
                _ConfigEntry[Self.segments]
            ]: None
        )


@fieldwise_init
struct ConfigSetRefusal(Movable):
    var reason: MemoryError
    var value: JsonValue

    def take_value(deinit self) -> JsonValue:
        return self.value^


trait PreparedConfigSource(Deinitable, Movable):
    comptime SourceError: Movable & Deinitable
    comptime LoadError: Movable & Deinitable

    def load[
        R: HasMemory
    ](
        self,
        var path: ConfigPath,
        construction: EffectConstruction[Self.LoadError, R],
    ) -> Effect[Optional[JsonValue], Self.LoadError, R]:
        ...


trait HasPreparedConfigSource(Movable):
    comptime PreparedSource: PreparedConfigSource

    def prepared_config_source(ref self) -> ref[self] Self.PreparedSource:
        ...


@fieldwise_init
struct _PreparedMemoryLookup[entries: Int, segments: Int](Movable):
    var source: PreparedMemoryConfigSource[Self.entries, Self.segments]
    var path: ConfigPath

    def take_parts(
        deinit self,
    ) -> Tuple[
        PreparedMemoryConfigSource[Self.entries, Self.segments], ConfigPath
    ]:
        return self.source^, self.path^


def _lookup_prepared_memory[
    entries: Int, segments: Int, R: HasMemory
](
    var input: _PreparedMemoryLookup[entries, segments],
    mut environment: R,
) -> Exit[Optional[JsonValue], ConfigError[MemoryError]]:
    var source, path = input^.take_parts()
    try:
        return Exit[Optional[JsonValue], ConfigError[MemoryError]].success(
            source.try_get(path)
        )
    except error:
        return Exit[Optional[JsonValue], ConfigError[MemoryError]].failure(
            FailureReason[ConfigError[MemoryError]].expected(
                ConfigError[MemoryError](
                    kind=.source, path=path^, source=error^
                )
            )
        )


struct PreparedMemoryConfigSource[entries: Int, segments: Int](
    HasPreparedConfigSource,
    HasPreparedConfigStore,
    PreparedConfigSource,
    PreparedConfigStore,
):
    comptime Error = MemoryError
    comptime SourceError = MemoryError
    comptime LoadError = ConfigError[MemoryError]
    comptime PreparedSource = Self
    comptime Store = Self

    def prepared_config_store(ref self) -> ref[self] Self:
        return self

    def prepared_config_source(ref self) -> ref[self] Self:
        return self

    def load[
        R: HasMemory
    ](
        self,
        var path: ConfigPath,
        construction: EffectConstruction[Self.LoadError, R],
    ) -> Effect[Optional[JsonValue], Self.LoadError, R]:
        var source: Self
        try:
            source = self.try_clone()
        except error:
            return Effect[
                Optional[JsonValue], Self.LoadError, R
            ].from_result_once_with_storage(
                construction,
                Outcome[Optional[JsonValue], Self.LoadError].failure(
                    ConfigError[MemoryError](
                        kind=.source, path=path^, source=error^
                    )
                ),
            )
        return Effect[
            Optional[JsonValue], Self.LoadError, R
        ].leaf_once_reason_with_storage[
            _PreparedMemoryLookup[Self.entries, Self.segments],
            _lookup_prepared_memory[Self.entries, Self.segments, R],
        ](
            construction,
            _PreparedMemoryLookup[Self.entries, Self.segments](source^, path^),
        )

    var _state: SharedSlot[_ConfigState[Self.entries, Self.segments]]
    var _keys: PreparedBytePool
    var _capacity: PreparedMemoryConfigCapacity

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        states: PreparedMemory,
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        capacity: PreparedMemoryConfigCapacity,
    ) raises MemoryError -> Self:
        _ = capacity.demand[Self.entries, Self.segments]()
        if slots.select(RegionKey[Tag]()).usage().capacity != capacity.entries:
            raise MemoryError(MemoryError.InvalidLayout)
        return Self(
            states,
            PreparedBytePool(
                slots^, backing, controls, capacity.key_bytes_per_path
            ),
            capacity,
        )

    def __init__(
        out self,
        states: PreparedMemory,
        var keys: PreparedBytePool,
        capacity: PreparedMemoryConfigCapacity,
    ) raises MemoryError:
        capacity.validate()
        if (
            capacity.entries != Self.entries
            or capacity.segments_per_path > Self.segments
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var slot = states.reserve[
            _ConfigState[Self.entries, Self.segments]
        ]().initialize(_ConfigState[Self.entries, Self.segments]())
        for index in range(Self.entries):
            var key = keys.checkout()
            if key.capacity() < capacity.key_bytes_per_path:
                raise MemoryError(
                    MemoryError.ValueTooLarge,
                    capacity.key_bytes_per_path,
                    key.capacity(),
                )
            slot.value().entries[index] = _ConfigEntry[Self.segments](key^)
        self._state = slot^.share()
        self._keys = keys^
        self._capacity = capacity

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_ConfigState[Self.entries, Self.segments]],
        var unsafe_keys: PreparedBytePool,
        capacity: PreparedMemoryConfigCapacity,
    ):
        """Unsafe: both owners belong to the same initialized store."""
        self._state = unsafe_state^
        self._keys = unsafe_keys^
        self._capacity = capacity

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_state=self._state.try_clone(),
            unsafe_keys=self._keys.try_clone(),
            capacity=self._capacity,
        )

    def try_get(
        self, path: ConfigPath
    ) raises MemoryError -> Optional[JsonValue]:
        var pointer = self._state._unsafe_mut_pointer()
        var gate_scope = _ConfigLock(
            Pointer(to=self._state), Pointer(to=pointer[].gate)
        )
        with gate_scope:
            for index in range(Self.entries):
                ref entry = pointer[].entries[index].value()
                if entry.matches(path):
                    return entry.value.value().try_clone()
        return None

    def try_set(
        self, path: ConfigPath, var value: JsonValue
    ) -> Outcome[Optional[JsonValue], ConfigSetRefusal]:
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var gate_scope = _ConfigLock(
            Pointer(to=self._state), Pointer(to=state.gate)
        )
        with gate_scope:
            var free = -1
            for index in range(Self.entries):
                ref entry = state.entries[index].value()
                if entry.matches(path):
                    return Outcome[
                        Optional[JsonValue], ConfigSetRefusal
                    ].success(entry.replace(value^))
                if not entry.value and free < 0:
                    free = index
            if free < 0:
                return Outcome[Optional[JsonValue], ConfigSetRefusal].failure(
                    ConfigSetRefusal(MemoryError(MemoryError.NoSlot), value^)
                )
            if (
                path.count() == 0
                or path.count() > self._capacity.segments_per_path
            ):
                try:
                    var requested = _checked_mul(
                        path.count(), size_of[_KeySpan]()
                    )
                    var available = _checked_mul(
                        self._capacity.segments_per_path, size_of[_KeySpan]()
                    )
                    return Outcome[
                        Optional[JsonValue], ConfigSetRefusal
                    ].failure(
                        ConfigSetRefusal(
                            MemoryError(
                                MemoryError.ValueTooLarge, requested, available
                            ),
                            value^,
                        )
                    )
                except error:
                    return Outcome[
                        Optional[JsonValue], ConfigSetRefusal
                    ].failure(ConfigSetRefusal(error^, value^))
            var required = 0
            for index in range(path.count()):
                var segment = path.segment(index)
                if not segment:
                    return Outcome[
                        Optional[JsonValue], ConfigSetRefusal
                    ].failure(
                        ConfigSetRefusal(
                            MemoryError(MemoryError.InvalidLayout), value^
                        )
                    )
                try:
                    required = _checked_add(
                        required, segment.value().byte_length()
                    )
                except error:
                    return Outcome[
                        Optional[JsonValue], ConfigSetRefusal
                    ].failure(ConfigSetRefusal(error^, value^))
            if required > self._capacity.key_bytes_per_path:
                return Outcome[Optional[JsonValue], ConfigSetRefusal].failure(
                    ConfigSetRefusal(
                        MemoryError(
                            MemoryError.ValueTooLarge,
                            required,
                            self._capacity.key_bytes_per_path,
                        ),
                        value^,
                    )
                )
            ref entry = state.entries[free].value()
            try:
                entry.key.truncate(0)
                entry.count = 0
                for index in range(path.count()):
                    var start = len(entry.key)
                    var segment = path.segment(index)
                    entry.key.extend(segment.value().as_bytes())
                    entry.spans[index] = _KeySpan(start, len(entry.key))
                    entry.count += 1
            except error:
                entry.count = 0
                try:
                    entry.key.truncate(0)
                except:
                    pass
                return Outcome[Optional[JsonValue], ConfigSetRefusal].failure(
                    ConfigSetRefusal(error^, value^)
                )
            entry.value = value^
            return Outcome[Optional[JsonValue], ConfigSetRefusal].success(None)

    def remove(self, path: ConfigPath) -> Optional[JsonValue]:
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var gate_scope = _ConfigLock(
            Pointer(to=self._state), Pointer(to=state.gate)
        )
        with gate_scope:
            for index in range(Self.entries):
                ref entry = state.entries[index].value()
                if entry.matches(path):
                    return entry.remove()
        return None


from std.builtin.rebind import rebind_var
from ..schema.codec import PureCodec, ValidatingCodec
from ..schema.context import ParseContext
from ..schema.issue import SchemaIssue, SchemaIssueKind
from ..schema.validation import check_prepared_json


@fieldwise_init
struct ConfigErrorKind(Equatable, ImplicitlyCopyable, Movable):
    var code: Int
    comptime missing = Self(1)
    comptime invalid = Self(2)
    comptime source = Self(3)
    comptime storage = Self(4)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code


struct ConfigError[SourceError: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, Writable
):
    var _kind: ConfigErrorKind
    var _path: Optional[ConfigPath]
    var _issue: Optional[SchemaIssue]
    var _source: Optional[Self.SourceError]
    var _memory: Optional[MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ConfigPath]()
        require_owned_capture[SchemaIssue]()
        require_owned_capture[Self.SourceError]()

    def __init__(
        out self,
        *,
        kind: ConfigErrorKind,
        var path: Optional[ConfigPath] = None,
        var issue: Optional[SchemaIssue] = None,
        var source: Optional[Self.SourceError] = None,
        var memory: Optional[MemoryError] = None,
    ):
        self._kind = kind
        self._path = path^
        self._issue = issue^
        self._source = source^
        self._memory = memory^

    def kind(self) -> ConfigErrorKind:
        return self._kind

    def path(ref self) -> ref[self] Optional[ConfigPath]:
        return self._path

    def issue(ref self) -> ref[self] Optional[SchemaIssue]:
        return self._issue

    def source_error(ref self) -> ref[self] Optional[Self.SourceError]:
        return self._source

    def memory(ref self) -> ref[self] Optional[MemoryError]:
        return self._memory

    def write_to(self, mut writer: Some[Writer]):
        # Paths, raw values, issue text and provider error text are not exposed.
        if self._kind == .missing:
            writer.write("Missing")
        elif self._kind == .invalid:
            writer.write("Invalid")
        elif self._kind == .source:
            writer.write("Source")
        else:
            writer.write("Storage")

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


trait _ConfigDecoder(Deinitable, Movable):
    comptime A: Movable & Deinitable

    def try_clone(self) raises MemoryError -> Self:
        ...

    def path(ref self) -> ref[self] ConfigPath:
        ...

    def resolve[
        E: Movable & Deinitable
    ](
        self,
        var value: Optional[JsonValue],
        var path: ConfigPath,
        mut context: ParseContext,
    ) raises ConfigError[E] -> Self.A:
        ...


@fieldwise_init
struct _ConfigDefinition[C: PureCodec](Movable):
    var path: ConfigPath
    var codec: Self.C


def _lookup[
    R: HasPreparedConfigStore
](
    path: ConfigPath,
    environment: R,
    context: ParseContext,
) raises ConfigError[
    R.Store.Error
] -> Tuple[ConfigPath, Optional[JsonValue], ParseContext]:
    var retained: Optional[ConfigPath] = None
    var fresh: ParseContext
    try:
        retained = path.try_clone()
        fresh = (
            context.try_clone() if context.is_prepared() else context.fresh()
        )
    except error:
        raise ConfigError[R.Store.Error](
            kind=.storage, path=retained^, memory=error^
        )
    var key = retained.take()
    var value: Optional[JsonValue]
    try:
        value = environment.prepared_config_store().try_get(key)
    except error:
        raise ConfigError[R.Store.Error](kind=.source, path=key^, source=error^)
    return (key^, value^, fresh^)


def _decode_config[
    C: PureCodec, E: Movable & Deinitable
](
    codec: C,
    var path: ConfigPath,
    var value: JsonValue,
    mut context: ParseContext,
) raises ConfigError[E] -> C.A:
    comptime assert (
        C.Encoded == JsonValue
    ), "configuration codec must decode JsonValue"
    try:
        check_prepared_json(value, context)
        var encoded = rebind_var[C.Encoded](value^)
        return codec.decode(encoded, context)
    except issue:
        raise ConfigError[E](kind=.invalid, path=path^, issue=issue^)


def _validate_config_default[
    C: PureCodec
](codec: C, value: C.A, mut context: ParseContext,) raises SchemaIssue:
    comptime if conforms_to(C, ValidatingCodec):
        codec.validate(value, context)
    else:
        raise SchemaIssue(SchemaIssueKind.missing_validator)


struct PreparedConfig[C: PureCodec](_ConfigDecoder):
    comptime A = Self.C.A
    var _definition: SharedSlot[_ConfigDefinition[Self.C]]

    def __init__(
        out self,
        var path: ConfigPath,
        var codec: Self.C,
        controls: PreparedMemory,
    ) raises MemoryError:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "configuration codec must decode JsonValue"
        require_owned_capture[Self.C]()
        require_owned_capture[Self.C.A]()
        self._definition = (
            controls.reserve[_ConfigDefinition[Self.C]]()
            .initialize(_ConfigDefinition[Self.C](path^, codec^))
            .share()
        )

    def __init__(
        out self,
        *,
        var unsafe_definition: SharedSlot[_ConfigDefinition[Self.C]],
    ):
        """Unsafe: transfer a fully validated immutable configuration definition.
        """
        self._definition = unsafe_definition^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_definition=self._definition.try_clone())

    def path(ref self) -> ref[self] ConfigPath:
        ref path = self._definition.value().path
        # SAFETY: this description owns the shared definition for the borrow.
        return Pointer[ConfigPath, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=path))
        )[]

    def resolve[
        E: Movable & Deinitable
    ](
        self,
        var value: Optional[JsonValue],
        var path: ConfigPath,
        mut context: ParseContext,
    ) raises ConfigError[E] -> Self.A:
        if not value:
            raise ConfigError[E](kind=.missing, path=path^)
        return _decode_config[Self.C, E](
            self._definition.value().codec, path^, value.take(), context
        )

    def try_load[
        R: HasPreparedConfigStore
    ](
        self,
        environment: R,
        context: ParseContext,
    ) raises ConfigError[
        R.Store.Error
    ] -> Self.C.A:
        var path, value, fresh = _lookup(
            self._definition.value().path, environment, context
        )
        return self.resolve[R.Store.Error](value^, path^, fresh)

    def with_default[
        D: Movable & Deinitable, make: def(D) thin -> Self.C.A
    ](
        deinit self,
        var capture: D,
        controls: PreparedMemory,
    ) raises MemoryError -> DefaultedPreparedConfig[Self.C, D, make]:
        require_owned_capture[D]()
        var slot = (
            controls.reserve[_DefaultDefinition[Self.C, D]]()
            .initialize(
                _DefaultDefinition[Self.C, D](self._definition^, capture^)
            )
            .share()
        )
        return DefaultedPreparedConfig[Self.C, D, make](unsafe_definition=slot^)


@fieldwise_init
struct _DefaultDefinition[C: PureCodec, D: Movable & Deinitable](Movable):
    var definition: SharedSlot[_ConfigDefinition[Self.C]]
    var capture: Self.D


struct DefaultedPreparedConfig[
    C: PureCodec,
    D: Movable & Deinitable,
    make: def(D) thin -> C.A,
](_ConfigDecoder):
    comptime A = Self.C.A
    var _definition: SharedSlot[_DefaultDefinition[Self.C, Self.D]]

    def __init__(
        out self,
        *,
        var unsafe_definition: SharedSlot[_DefaultDefinition[Self.C, Self.D]],
    ):
        """Unsafe: validated codec/owned default capture initialized together.
        """
        self._definition = unsafe_definition^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_definition=self._definition.try_clone())

    def path(ref self) -> ref[self] ConfigPath:
        ref path = self._definition.value().definition.value().path
        # SAFETY: the default description transitively retains this path owner.
        return Pointer[ConfigPath, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=path))
        )[]

    def resolve[
        E: Movable & Deinitable
    ](
        self,
        var encoded: Optional[JsonValue],
        var path: ConfigPath,
        mut context: ParseContext,
    ) raises ConfigError[E] -> Self.A:
        ref definition = self._definition.value().definition.value()
        if encoded:
            return _decode_config[Self.C, E](
                definition.codec, path^, encoded.take(), context
            )
        var value = Self.make(self._definition.value().capture)
        try:
            _validate_config_default(definition.codec, value, context)
        except issue:
            raise ConfigError[E](kind=.invalid, path=path^, issue=issue^)
        return value^

    def with_default[
        D2: Movable & Deinitable, make2: def(D2) thin -> Self.A
    ](
        deinit self,
        var capture: D2,
        controls: PreparedMemory,
    ) raises MemoryError -> DefaultedPreparedConfig[Self.C, D2, make2]:
        var original = PreparedConfig[Self.C](
            unsafe_definition=self._definition.value().definition.try_clone()
        )
        return original^.with_default[D2, make2](capture^, controls)

    def try_load[
        R: HasPreparedConfigStore
    ](
        self,
        environment: R,
        context: ParseContext,
    ) raises ConfigError[
        R.Store.Error
    ] -> Self.C.A:
        var path, encoded, fresh = _lookup(self.path(), environment, context)
        return self.resolve[R.Store.Error](encoded^, path^, fresh)


from ..core.outcome import Defect, FailureReason, Refusal
from ..runtime.poll import ComposedOperation, RunContext
from ..schema.effect import HasSchema


trait ConfigSource(Deinitable, Movable):
    comptime Error: Movable & Deinitable
    comptime cleanup_bound: Int = -1

    def load[
        R: HasMemory
    ](self, var path: ConfigPath, mut construction: PreparedMemory) -> Effect[
        Optional[JsonValue], Self.Error, R
    ]:
        ...


trait HasConfigSource(Movable):
    comptime Source: ConfigSource

    def config_source(ref self) -> ref[self] Self.Source:
        ...


@fieldwise_init
struct _MemoryEntry(Movable):
    var path: Optional[ConfigPath]
    var value: Optional[JsonValue]

    def replace(mut self, var value: JsonValue) -> Optional[JsonValue]:
        var previous: Optional[JsonValue] = None
        if self.value:
            previous = self.value.take()
        self.value = value^
        return previous^

    def remove(mut self) -> Tuple[Optional[JsonValue], Optional[ConfigPath]]:
        var value: Optional[JsonValue] = None
        var path: Optional[ConfigPath] = None
        if self.value:
            value = self.value.take()
        if self.path:
            path = self.path.take()
        return value^, path^


struct _MemoryState(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var entries: PreparedValues[_MemoryEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_MemoryEntry]()

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.entries = PreparedValues[_MemoryEntry]()


@fieldwise_init
struct _MemoryLookup(Movable):
    var source: MemoryConfigSource
    var path: ConfigPath


def _source_memory(error: MemoryError) -> MemoryError:
    return error.copy()


def _load_memory[
    R: HasMemory
](capture: _MemoryLookup, mut env: R) -> Outcome[
    Optional[JsonValue], MemoryError
]:
    try:
        return Outcome[Optional[JsonValue], MemoryError].success(
            capture.source.try_get(capture.path)
        )
    except error:
        return Outcome[Optional[JsonValue], MemoryError].failure(error^)


struct MemoryConfigSource(
    ConfigSource, HasConfigSource, HasPreparedConfigStore, PreparedConfigStore
):
    comptime Error = MemoryError
    comptime Source = Self
    comptime Store = Self
    comptime cleanup_bound = 0
    var _state: SharedSlot[_MemoryState]
    var _entries: PreparedMemory

    def __init__(
        out self, states: PreparedMemory, entries: PreparedMemory
    ) raises MemoryError:
        self._entries = entries.try_clone()
        self._state = (
            states.reserve[_MemoryState]().initialize(_MemoryState()).share()
        )

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_MemoryState],
        var entries: PreparedMemory,
    ):
        self._state = unsafe_state^
        self._entries = entries^

    def config_source(ref self) -> ref[self] Self:
        return self

    def prepared_config_store(ref self) -> ref[self] Self:
        return self

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_state=self._state.try_clone(),
            entries=self._entries.try_clone(),
        )

    def try_get(
        self, path: ConfigPath
    ) raises MemoryError -> Optional[JsonValue]:
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var lock = _ConfigLock(Pointer(to=self._state), Pointer(to=state.gate))
        with lock:
            for index in range(len(state.entries)):
                ref entry = state.entries._unsafe_at(index)
                if entry.value and entry.path.value() == path:
                    return entry.value.value().try_clone()
        return None

    def set(
        self, path: ConfigPath, var value: JsonValue
    ) -> Outcome[Optional[JsonValue], ConfigSetRefusal]:
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var lock = _ConfigLock(Pointer(to=self._state), Pointer(to=state.gate))
        with lock:
            var empty = -1
            for index in range(len(state.entries)):
                ref entry = state.entries._unsafe_at(index)
                if entry.value and entry.path.value() == path:
                    return Outcome[
                        Optional[JsonValue], ConfigSetRefusal
                    ].success(entry.replace(value^))
                if not entry.value and empty < 0:
                    empty = index
            var key: ConfigPath
            try:
                key = path.try_clone()
                if empty < 0 and len(state.entries) == state.entries.capacity():
                    var current = state.entries.capacity()
                    if current == Int.max:
                        return Outcome[
                            Optional[JsonValue], ConfigSetRefusal
                        ].failure(
                            ConfigSetRefusal(
                                MemoryError(MemoryError.ArithmeticOverflow),
                                value^,
                            )
                        )
                    var required = current + 1
                    var capacity = (
                        max(required, current * 2) if current
                        <= Int.max // 2 else required
                    )
                    try:
                        state.entries.reserve_capacity(self._entries, capacity)
                    except error:
                        if capacity > required:
                            state.entries.reserve_capacity(
                                self._entries, required
                            )
                        else:
                            raise error^
            except error:
                return Outcome[Optional[JsonValue], ConfigSetRefusal].failure(
                    ConfigSetRefusal(error^, value^)
                )
            if empty >= 0:
                state.entries._unsafe_at(empty) = _MemoryEntry(key^, value^)
            else:
                state.entries._unsafe_append_reserved(
                    _MemoryEntry(key^, value^)
                )
            return Outcome[Optional[JsonValue], ConfigSetRefusal].success(None)

    def remove(self, path: ConfigPath) -> Optional[JsonValue]:
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var removed: Optional[JsonValue] = None
        var retired: Optional[ConfigPath] = None
        var lock = _ConfigLock(Pointer(to=self._state), Pointer(to=state.gate))
        with lock:
            for index in range(len(state.entries)):
                ref entry = state.entries._unsafe_at(index)
                if entry.value and entry.path.value() == path:
                    var value, key = entry.remove()
                    removed = value^
                    retired = key^
                    break
        _ = retired^
        return removed^

    def load[
        R: HasMemory
    ](self, var path: ConfigPath, mut construction: PreparedMemory) -> Effect[
        Optional[JsonValue], MemoryError, R
    ]:
        try:
            var source = self.try_clone()
            return Effect[Optional[JsonValue], MemoryError, R].leaf[
                _MemoryLookup, _load_memory[R], _source_memory
            ](_MemoryLookup(source^, path^), construction)
        except error:
            return Effect[Optional[JsonValue], MemoryError, R].refused(
                error^, _source_memory
            )


@fieldwise_init
struct _PathMapper(Movable):
    var path: ConfigPath


def _map_source_error[
    E: Movable & Deinitable
](capture: _PathMapper, var error: E) -> ConfigError[E]:
    try:
        var path = capture.path.try_clone()
        return ConfigError[E](kind=.source, path=path^, source=error^)
    except memory:
        # Checked metadata retention can refuse; preserve the original source
        # payload while reporting that actual storage failure.
        return ConfigError[E](kind=.storage, source=error^, memory=memory^)


def _config_memory[
    E: Movable & Deinitable
](error: MemoryError) -> ConfigError[E]:
    return ConfigError[E](kind=.storage, memory=error.copy())


struct _ConfigOperation[D: _ConfigDecoder, R: HasSchema & HasConfigSource](
    ComposedOperation, UnsafeAuditedCapture
):
    comptime A = Self.D.A
    comptime SourceError = Self.R.Source.Error
    comptime E = FailureReason[ConfigError[Self.SourceError]]
    var _decoder: Optional[Self.D]
    var _context: Optional[ParseContext]
    var _path: Optional[ConfigPath]
    var _source: Optional[
        Effect[Optional[JsonValue], ConfigError[Self.SourceError], Self.R]
    ]
    var _cursor: Optional[
        _GraphState[Optional[JsonValue], ConfigError[Self.SourceError], Self.R]
    ]
    var _environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var _root: Int
    var _failure: Optional[Self.E]
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the parent pending frame retains R until this operation and
        # its child cursor retire. All application state behind it is owned.
        require_owned_capture[Self.D]()
        require_owned_capture[Self.D.A]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.SourceError]()

    def __init__(
        out self, *, unsafe_environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    ):
        """Unsafe: parent R is stable through child cursor retirement."""
        self._decoder = None
        self._context = None
        self._path = None
        self._source = None
        self._cursor = None
        self._environment = unsafe_environment
        self._root = unsafe_environment[].memory()._allocation_identity()
        self._failure = None
        self._done = False

    def __deinit__(deinit self):
        _ = self._cursor^
        _ = self._source^

    @staticmethod
    def create(capture: Self.D, mut env: Self.R) -> Self:
        comptime bound = Self.R.Source.cleanup_bound
        comptime assert (
            bound >= -1 and bound < Int.max
        ), "invalid configuration source cleanup bound"
        var operation = Self(
            unsafe_environment=Pointer[Self.R, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=env))
            )
        )
        try:
            operation._decoder = capture.try_clone()
            operation._context = ParseContext(
                env.schema_policy(), env.schema_issues()
            )
            operation._path = capture.path().try_clone()
            var mapper = _PathMapper(capture.path().try_clone())
            var path = capture.path().try_clone()
            if operation._root != env.memory()._allocation_identity():
                operation._failure = Self.refused(
                    MemoryError(MemoryError.InvalidLayout)
                )
                return operation^
            var construction = env.memory().try_clone()
            var source = env.config_source().load[Self.R](path^, construction)
            if operation._root != env.memory()._allocation_identity():
                operation._failure = Self.refused(
                    MemoryError(MemoryError.InvalidLayout)
                )
                return operation^
            operation._source = source^.map_error_with[
                _PathMapper,
                ConfigError[Self.SourceError],
                _map_source_error[Self.SourceError],
                _config_memory[Self.SourceError],
                cleanup_bound=bound,
            ](mapper^, env.memory())
            operation._cursor = _GraphState[
                Optional[JsonValue], ConfigError[Self.SourceError], Self.R
            ]()
        except error:
            operation._failure = Self.refused(error)
        return operation^

    @staticmethod
    def refused(error: MemoryError) -> Self.E:
        return Self.E.refused(
            Refusal(error.requested, error.available, 0, error.code)
        )

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self._cursor:
            self._cursor.value()._request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        self._done = True
        var settled: Optional[Self.E] = None
        if self._cursor and self._source:
            settled = self._cursor.value()._unsafe_settle_driver_loss(
                self._source.value(), self._environment[]
            )
        self._cursor = None
        self._source = None
        if settled:
            return settled.take()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, ConfigError[Self.SourceError]]]:
        if self._done:
            return None
        if self._failure:
            self._done = True
            return Exit[Self.A, ConfigError[Self.SourceError]].failure(
                self._failure.take()
            )
        if not self._cursor or not self._source:
            self._done = True
            return Exit[Self.A, ConfigError[Self.SourceError]].failure(
                self.driver_lost()
            )
        var ready = self._cursor.value()._unsafe_poll(
            self._source.value(), self._environment[], context
        )
        if not ready:
            return None
        self._cursor = None
        self._source = None
        self._done = True
        var value: Optional[JsonValue]
        try:
            value = ready.take().take()
        except reason:
            return Exit[Self.A, ConfigError[Self.SourceError]].failure(reason^)
        if context.interrupted():
            return Exit[Self.A, ConfigError[Self.SourceError]].failure(
                self.cancelled()
            )
        try:
            var decoded = self._decoder.value().resolve[Self.SourceError](
                value^, self._path.take(), self._context.value()
            )
            if (
                self._root
                != self._environment[].memory()._allocation_identity()
            ):
                return Exit[Self.A, ConfigError[Self.SourceError]].failure(
                    Self.refused(MemoryError(MemoryError.InvalidLayout))
                )
            return Exit[Self.A, ConfigError[Self.SourceError]].success(decoded^)
        except error:
            return Exit[Self.A, ConfigError[Self.SourceError]].failure(
                Self.E.expected(error^)
            )


def _config_load[
    D: _ConfigDecoder, R: HasSchema & HasConfigSource
](
    decoder: D,
    mut construction: PreparedMemory,
) -> Effect[
    D.A, ConfigError[R.Source.Error], R
]:
    try:
        var capture = decoder.try_clone()
        var result = Effect[D.A, ConfigError[R.Source.Error], R].pending_reason[
            D,
            _ConfigOperation[D, R],
            _ConfigOperation[D, R].create,
            _config_memory[R.Source.Error],
        ](capture^, construction)
        result._unsafe_cleanup_bound = R.Source.cleanup_bound
        return result^
    except error:
        return Effect[D.A, ConfigError[R.Source.Error], R].refused(
            error^, _config_memory[R.Source.Error]
        )


struct Config[C: PureCodec](Movable):
    var prepared: PreparedConfig[Self.C]

    def __init__(
        out self,
        var path: ConfigPath,
        var codec: Self.C,
        controls: PreparedMemory,
    ) raises MemoryError:
        self.prepared = PreparedConfig(path^, codec^, controls)

    def __init__(out self, var prepared: PreparedConfig[Self.C]):
        self.prepared = prepared^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.prepared.try_clone())

    def path(ref self) -> ref[self] ConfigPath:
        return self.prepared.path()

    def load[
        R: HasSchema & HasConfigSource
    ](self, mut construction: PreparedMemory) -> Effect[
        Self.C.A, ConfigError[R.Source.Error], R
    ]:
        return _config_load[PreparedConfig[Self.C], R](
            self.prepared, construction
        )

    def with_default[
        D: Movable & Deinitable, make: def(D) thin -> Self.C.A
    ](
        deinit self,
        var capture: D,
        controls: PreparedMemory,
    ) raises MemoryError -> DefaultedConfig[Self.C, D, make]:
        return DefaultedConfig[Self.C, D, make](
            self.prepared^.with_default[D, make](capture^, controls)
        )


@fieldwise_init
struct DefaultedConfig[
    C: PureCodec, D: Movable & Deinitable, make: def(D) thin -> C.A
](Movable):
    var prepared: DefaultedPreparedConfig[Self.C, Self.D, Self.make]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.prepared.try_clone())

    def path(ref self) -> ref[self] ConfigPath:
        return self.prepared.path()

    def load[
        R: HasSchema & HasConfigSource
    ](self, mut construction: PreparedMemory) -> Effect[
        Self.C.A, ConfigError[R.Source.Error], R
    ]:
        return _config_load[
            DefaultedPreparedConfig[Self.C, Self.D, Self.make], R
        ](self.prepared, construction)

    def with_default[
        D2: Movable & Deinitable, make2: def(D2) thin -> Self.C.A
    ](
        deinit self,
        var capture: D2,
        controls: PreparedMemory,
    ) raises MemoryError -> DefaultedConfig[Self.C, D2, make2]:
        return DefaultedConfig[Self.C, D2, make2](
            self.prepared^.with_default[D2, make2](capture^, controls)
        )


from ..schema.effect import Codec


trait _EffectLoader(Deinitable, Movable):
    comptime A: Movable & Deinitable
    comptime cleanup_bound: Int

    def try_clone(self) raises MemoryError -> Self:
        ...

    def path(ref self) -> ref[self] ConfigPath:
        ...

    def has_default(self) -> Bool:
        ...

    def start[
        R: HasSchema & HasConfigSource
    ](self, var value: Optional[JsonValue], mut env: R) -> Effect[
        Self.A, SchemaIssue, R
    ]:
        ...


def _paths(path: ConfigPath) raises MemoryError -> _PathMapper:
    return _PathMapper(path.try_clone())


def _map_schema_error[
    E: Movable & Deinitable
](capture: _PathMapper, var issue: SchemaIssue) -> ConfigError[E]:
    try:
        var path = capture.path.try_clone()
        return ConfigError[E](kind=.invalid, path=path^, issue=issue^)
    except memory:
        return ConfigError[E](kind=.storage, issue=issue^, memory=memory^)


def _after_lookup[
    L: _EffectLoader, R: HasSchema & HasConfigSource
](
    loader: L,
    var value: Optional[JsonValue],
    mut env: R,
) -> Effect[
    L.A, ConfigError[R.Source.Error], R
]:
    try:
        if not value and not loader.has_default():
            return Effect[L.A, ConfigError[R.Source.Error], R].fail_once[
                _config_memory[R.Source.Error]
            ](
                ConfigError[R.Source.Error](
                    kind=.missing, path=loader.path().try_clone()
                ),
                env.memory(),
            )
        var paths = _paths(loader.path())
        var recipe = loader.start[R](value^, env)
        return recipe^.map_error_with[
            _PathMapper,
            ConfigError[R.Source.Error],
            _map_schema_error[R.Source.Error],
            _config_memory[R.Source.Error],
            cleanup_bound=L.cleanup_bound,
        ](paths^, env.memory())
    except error:
        return Effect[L.A, ConfigError[R.Source.Error], R].refused(
            error^, _config_memory[R.Source.Error]
        )


def _effect_load_recipe[
    L: _EffectLoader, R: HasSchema & HasConfigSource
](loader: L, mut env: R) -> Effect[L.A, ConfigError[R.Source.Error], R]:
    comptime bound = R.Source.cleanup_bound
    try:
        var mapper = _paths(loader.path())
        var key = loader.path().try_clone()
        var capture = loader.try_clone()
        var construction = env.memory().try_clone()
        var lookup = env.config_source().load[R](key^, construction)
        var mapped = lookup^.map_error_with[
            _PathMapper,
            ConfigError[R.Source.Error],
            _map_source_error[R.Source.Error],
            _config_memory[R.Source.Error],
            cleanup_bound=bound,
        ](mapper^, env.memory())
        return mapped^.bind_with[
            L,
            L.A,
            _after_lookup[L, R],
            _config_memory[R.Source.Error],
            child_cleanup_bound=L.cleanup_bound,
        ](capture^, env.memory())
    except error:
        return Effect[L.A, ConfigError[R.Source.Error], R].refused(
            error^, _config_memory[R.Source.Error]
        )


def _load_effect[
    L: _EffectLoader, R: HasSchema & HasConfigSource
](loader: L, mut construction: PreparedMemory) -> Effect[
    L.A, ConfigError[R.Source.Error], R
]:
    comptime assert (
        L.cleanup_bound >= -1 and L.cleanup_bound < Int.max
    ), "invalid configuration decode cleanup capacity"
    try:
        return Effect[L.A, ConfigError[R.Source.Error], R].defer[
            L,
            _effect_load_recipe[L, R],
            _config_memory[R.Source.Error],
            child_cleanup_bound=(
                -1 if L.cleanup_bound < 0
                or R.Source.cleanup_bound
                < 0 else max(L.cleanup_bound, R.Source.cleanup_bound)
            ),
        ](loader.try_clone(), construction)
    except error:
        return Effect[L.A, ConfigError[R.Source.Error], R].refused(
            error^, _config_memory[R.Source.Error]
        )


@fieldwise_init
struct _EffectDefinition[C: Codec](Movable):
    var path: ConfigPath
    var codec: Self.C


struct EffectConfig[C: Codec, decode_cleanup_bound: Int = -1](_EffectLoader):
    comptime A = Self.C.A
    comptime cleanup_bound = Self.decode_cleanup_bound
    var _definition: SharedSlot[_EffectDefinition[Self.C]]

    def __init__(
        out self,
        var path: ConfigPath,
        var codec: Self.C,
        controls: PreparedMemory,
    ) raises MemoryError:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "configuration codec must decode JsonValue"
        require_owned_capture[Self.C]()
        require_owned_capture[Self.A]()
        self._definition = (
            controls.reserve[_EffectDefinition[Self.C]]()
            .initialize(_EffectDefinition[Self.C](path^, codec^))
            .share()
        )

    def __init__(
        out self,
        *,
        var unsafe_definition: SharedSlot[_EffectDefinition[Self.C]],
    ):
        self._definition = unsafe_definition^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_definition=self._definition.try_clone())

    def path(ref self) -> ref[self] ConfigPath:
        ref path = self._definition.value().path
        return Pointer[ConfigPath, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=path))
        )[]

    def has_default(self) -> Bool:
        return False

    def start[
        R: HasSchema & HasConfigSource
    ](self, var value: Optional[JsonValue], mut env: R) -> Effect[
        Self.A, SchemaIssue, R
    ]:
        comptime assert (
            Self.C.DecodeEnv == R
        ), "configuration load uses the codec decode environment"
        if not value:
            return Effect[Self.A, SchemaIssue, R].fail_once[_schema_memory](
                SchemaIssue(SchemaIssueKind.missing_field), env.memory()
            )
        var json = value.take()
        var encoded = rebind_var[Self.C.Encoded](json^)
        var recipe = self._definition.value().codec.decode_once(
            encoded^, env.memory()
        )
        return rebind_var[Effect[Self.A, SchemaIssue, R]](recipe^)

    def load[
        R: HasSchema & HasConfigSource
    ](self, mut construction: PreparedMemory) -> Effect[
        Self.A, ConfigError[R.Source.Error], R
    ]:
        return _load_effect[Self, R](self, construction)

    def with_default[
        D: Movable & Deinitable,
        make: def(D, mut Self.C.DecodeEnv) thin -> Effect[
            Self.A, SchemaIssue, Self.C.DecodeEnv
        ],
        default_cleanup_bound: Int = -1,
    ](
        deinit self,
        var capture: D,
        controls: PreparedMemory,
    ) raises MemoryError -> DefaultedEffectConfig[
        Self.C, Self.decode_cleanup_bound, D, make, default_cleanup_bound
    ]:
        require_owned_capture[D]()
        return DefaultedEffectConfig[
            Self.C, Self.decode_cleanup_bound, D, make, default_cleanup_bound
        ](
            definition=controls.reserve[_EffectDefault[Self.C, D]]()
            .initialize(_EffectDefault[Self.C, D](self._definition^, capture^))
            .share()
        )


@fieldwise_init
struct _EffectDefault[C: Codec, D: Movable & Deinitable](Movable):
    var base: SharedSlot[_EffectDefinition[Self.C]]
    var capture: Self.D


@fieldwise_init
struct _ValidationInput[C: Codec](Movable):
    var codec: Self.C
    var value: Self.C.A

    def take_parts(deinit self) -> Tuple[Self.C, Self.C.A]:
        return (self.codec^, self.value^)


def _schema_memory(error: MemoryError) -> SchemaIssue:
    return SchemaIssue.backing(error)


def _validate_owned[
    C: Codec, R: HasSchema
](var input: _ValidationInput[C], mut env: R) -> Outcome[C.A, SchemaIssue]:
    var codec, value = input^.take_parts()
    var context: ParseContext
    try:
        context = ParseContext(env.schema_policy(), env.schema_issues())
    except error:
        return Outcome[C.A, SchemaIssue].failure(SchemaIssue.backing(error))
    try:
        codec.validate_default(value, context)
        return Outcome[C.A, SchemaIssue].success(value^)
    except issue:
        return Outcome[C.A, SchemaIssue].failure(issue^)


def _validate_after_default[
    C: Codec, R: HasSchema
](codec: C, var value: C.A, mut env: R) -> Effect[C.A, SchemaIssue, R]:
    try:
        var capture = _ValidationInput[C](codec.try_clone(), value^)
        return Effect[C.A, SchemaIssue, R].leaf_once[
            _ValidationInput[C], _validate_owned[C, R], _schema_memory
        ](capture^, env.memory())
    except error:
        return Effect[C.A, SchemaIssue, R].refused(error^, _schema_memory)


struct DefaultedEffectConfig[
    C: Codec,
    decode_bound: Int,
    D: Movable & Deinitable,
    make: def(D, mut C.DecodeEnv) thin -> Effect[C.A, SchemaIssue, C.DecodeEnv],
    default_bound: Int,
](_EffectLoader):
    comptime A = Self.C.A
    comptime cleanup_bound = -1 if Self.decode_bound < 0 or Self.default_bound < 0 else max(
        Self.decode_bound, Self.default_bound
    )
    var _definition: SharedSlot[_EffectDefault[Self.C, Self.D]]

    def __init__(
        out self, *, var definition: SharedSlot[_EffectDefault[Self.C, Self.D]]
    ):
        self._definition = definition^

    def try_clone(self) raises MemoryError -> Self:
        return Self(definition=self._definition.try_clone())

    def path(ref self) -> ref[self] ConfigPath:
        ref path = self._definition.value().base.value().path
        return Pointer[ConfigPath, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=path))
        )[]

    def has_default(self) -> Bool:
        return True

    def start[
        R: HasSchema & HasConfigSource
    ](self, var value: Optional[JsonValue], mut env: R) -> Effect[
        Self.A, SchemaIssue, R
    ]:
        comptime assert (
            Self.C.DecodeEnv == R
        ), "configuration load uses the codec decode environment"
        if value:
            var json = value.take()
            var encoded = rebind_var[Self.C.Encoded](json^)
            var recipe = (
                self._definition.value()
                .base.value()
                .codec.decode_once(encoded^, env.memory())
            )
            return rebind_var[Effect[Self.A, SchemaIssue, R]](recipe^)
        try:
            var codec = self._definition.value().base.value().codec.try_clone()
            # Exact type equality above permits the same tracked mutable R view.
            var exact = Pointer(to=env).unsafe_bitcast[Self.C.DecodeEnv]()
            var recipe = Self.make(self._definition.value().capture, exact[])
            var same = rebind_var[Effect[Self.A, SchemaIssue, R]](recipe^)
            return same^.bind_with[
                Self.C,
                Self.A,
                _validate_after_default[Self.C, R],
                _schema_memory,
                child_cleanup_bound=0,
            ](codec^, env.memory())
        except error:
            return Effect[Self.A, SchemaIssue, R].refused(
                error^, _schema_memory
            )

    def load[
        R: HasSchema & HasConfigSource
    ](self, mut construction: PreparedMemory) -> Effect[
        Self.A, ConfigError[R.Source.Error], R
    ]:
        return _load_effect[Self, R](self, construction)

    def with_default[
        D2: Movable & Deinitable,
        make2: def(D2, mut Self.C.DecodeEnv) thin -> Effect[
            Self.A, SchemaIssue, Self.C.DecodeEnv
        ],
        default_cleanup_bound: Int = -1,
    ](
        deinit self,
        var capture: D2,
        controls: PreparedMemory,
    ) raises MemoryError -> DefaultedEffectConfig[
        Self.C, Self.decode_bound, D2, make2, default_cleanup_bound
    ]:
        var original = EffectConfig[Self.C, Self.decode_bound](
            unsafe_definition=self._definition.value().base.try_clone()
        )
        return original^.with_default[D2, make2, default_cleanup_bound](
            capture^, controls
        )
