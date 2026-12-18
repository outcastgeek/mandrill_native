"""Checked incremental JSON documents with R-owned buffers, sinks and boundaries."""
from .context import ParseContext
from .writer import PreparedJsonWriterPool
from .json import JsonValue, ValueKind
from .issue import SchemaIssue, SchemaIssueKind, IssueSegment, SchemaResource
from .issue_memory import PreparedIssueMemory
from .writer_state import (
    JsonWriterPolicy,
    ByteLimitAttempt,
    WriterBoundary,
    _WriterStorage,
    _Container,
    _NameSpan,
    _TreeFrame,
    _BoundaryLease,
)
from .prepared_writer import _WriterLease, _WriterInventory
from .numbers.managed import ManagedNumber
from ..encoding.bytes import PreparedBytes
from ..encoding.owned import EncodingBytes
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
    SlotPool,
    Reservation,
    _checked_add,
)
from ..memory.buffer import PreparedValues
from std.collections.string import StringSpan
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.resource_admission import AdmissionBundle


def _reserve_geometric[
    T: Movable & Deinitable
](
    mut values: PreparedValues[T],
    memory: PreparedMemory,
    required: Int,
) raises MemoryError:
    var cap = values.capacity()
    if required <= cap:
        return
    var grown = required
    if cap <= Int.max // 2:
        grown = max(grown, cap * 2)
    try:
        values.reserve_capacity(memory, grown)
    except error:
        if grown > required:
            values.reserve_capacity(memory, required)
        else:
            raise error^


trait JsonWriterSink(Deinitable, Movable):
    def write(mut self, bytes: Span[mut=False, UInt8, _]) raises SchemaIssue:
        ...

    def finish(mut self) raises SchemaIssue:
        ...


def _sink_write[
    S: JsonWriterSink
](
    owner: SharedErasedLease, bytes: Span[mut=False, UInt8, _]
) raises SchemaIssue:
    # SAFETY: unique writer custody retains this exact typed S, with no exposed aliases.
    Pointer[S, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(owner._unsafe_data())
    )[].write(bytes)


def _sink_finish[
    S: JsonWriterSink
](owner: SharedErasedLease) raises SchemaIssue:
    Pointer[S, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(owner._unsafe_data())
    )[].finish()


@fieldwise_init
struct _Sink(Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var write: def(
        SharedErasedLease, Span[mut=False, UInt8, _]
    ) thin raises SchemaIssue
    var finish: def(SharedErasedLease) thin raises SchemaIssue

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The two thin functions are static exact-S dispatch, with no captured
        # context or borrowed span. Construction audits S before erasing its
        # unique retained owner; only that owner can outlive a write call.
        require_owned_capture[SharedErasedLease]()


@fieldwise_init
struct PreparedJsonOutput(Movable, Sized):
    var _storage: Optional[_WriterLease]
    var _legacy: Optional[PreparedBytes]
    var _inventory: Optional[SharedSlot[_WriterInventory]]
    var _token: Optional[SharedSlot[UInt8]]
    var _quota: Optional[AdmissionBundle[1]]

    def __len__(self) -> Int:
        if self._storage:
            return len(self._storage.value().slot.value().output)
        return len(self._legacy.value())

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes: Span[mut=False, UInt8, MutUnsafeUntrackedOrigin]
        if self._storage:
            var source = self._storage.value().slot.value().output.as_span()
            bytes = Span(
                unsafe_ptr=Pointer[UInt8, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        else:
            var source = self._legacy.value().as_span()
            bytes = Span(
                unsafe_ptr=Pointer[UInt8, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self.as_bytes()


struct JsonWriter(Movable, Sized, Writer):
    var _ordinary: Optional[_WriterStorage]
    var _prepared: Optional[_WriterLease]
    var _legacy: Optional[PreparedBytes]
    var _memory: PreparedMemory
    var _inventory: Optional[SharedSlot[_WriterInventory]]
    var _identity: Optional[SharedSlot[UInt8]]
    var _sink: Optional[_Sink]
    var _policy: JsonWriterPolicy
    var _root: Bool
    var _failed: Bool
    var _emitted: Int
    var _attempt: Optional[ByteLimitAttempt]
    var _counting: Bool
    var _serde: Bool
    var _issues: Optional[PreparedIssueMemory]
    var _quota: Optional[AdmissionBundle[1]]

    def __init__(
        out self,
        *,
        var ordinary: Optional[_WriterStorage],
        var prepared: Optional[_WriterLease],
        var memory: PreparedMemory,
        var inventory: Optional[SharedSlot[_WriterInventory]],
        var identity: Optional[SharedSlot[UInt8]],
        policy: JsonWriterPolicy,
        counting: Bool = False,
        serde: Bool = False,
    ):
        self._ordinary = ordinary^
        self._prepared = prepared^
        self._legacy = None
        self._memory = memory^
        self._inventory = inventory^
        self._identity = identity^
        self._sink = None
        self._policy = policy
        self._root = False
        self._failed = False
        self._emitted = 0
        self._attempt = None
        self._counting = counting
        self._serde = serde
        self._issues = None
        self._quota = None

    def __init__(
        out self, var output: PreparedBytes, var context: ParseContext
    ) raises SchemaIssue:
        # Compatibility for callers already owning a prepared output. Structural
        # scratch uses the context's selected memory, never an ambient allocator.
        if not context._ordinary_memory:
            raise SchemaIssue.backing(
                MemoryError(MemoryError.MissingRuntimeStorage)
            )
        self = Self.new(
            JsonWriterPolicy(
                context.policy.limits.bytes, context.policy.limits.depth
            ),
            context._ordinary_memory.value(),
        )
        self._legacy = output^

    def __init__(
        out self,
        var output: PreparedBytes,
        var context: ParseContext,
        memory: PreparedMemory,
    ) raises SchemaIssue:
        """Adopt an existing byte slot with explicitly selected structural R memory.
        """
        self = Self.new(
            JsonWriterPolicy(
                context.policy.limits.bytes, context.policy.limits.depth
            ),
            memory,
        )
        self._legacy = output^

    @staticmethod
    def new(
        policy: JsonWriterPolicy, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        try:
            policy.validate()
            return Self(
                ordinary=_WriterStorage(memory, 0, 0, 0, 0),
                prepared=None,
                memory=memory.try_clone(),
                inventory=None,
                identity=None,
                policy=policy,
            )
        except error:
            raise SchemaIssue.backing(error)

    @staticmethod
    def prepared(
        pool: PreparedJsonWriterPool, var context: ParseContext
    ) raises SchemaIssue -> Self:
        try:
            return pool.admit_buffered(
                JsonWriterPolicy(
                    context.policy.limits.bytes, context.policy.limits.depth
                )
            )
        except error:
            raise SchemaIssue.backing(error)

    @staticmethod
    def _from_inventory(
        inventory: SharedSlot[_WriterInventory],
        policy: JsonWriterPolicy,
        counting: Bool = False,
        serde: Bool = False,
    ) raises MemoryError -> Self:
        policy.validate()
        var storage = inventory.value().storage.try_checkout()
        var token = inventory.value().tokens.try_checkout().share()
        return Self(
            ordinary=None,
            prepared=_WriterLease(storage^),
            memory=inventory.value().frames.try_clone(),
            inventory=inventory.try_clone(),
            identity=token^,
            policy=policy,
            counting=counting,
            serde=serde,
        )

    @staticmethod
    def with_sink[
        S: JsonWriterSink
    ](
        policy: JsonWriterPolicy, var sink: S, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        var result = Self.new(policy, memory)
        try:
            result._sink = _Sink(
                memory.reserve[S]().initialize(sink^).share().erase(),
                _sink_write[S],
                _sink_finish[S],
            )
        except error:
            raise SchemaIssue.backing(error)
        return result^

    def _state(ref self) -> ref[self] _WriterStorage:
        # SAFETY: self exclusively retains either exact typed backing arm;
        # rebinding the borrow to self preserves its mutability and custody.
        if self._prepared:
            return Pointer[_WriterStorage, origin_of(self)](
                unsafe_from_address=Int(
                    Pointer(to=self._prepared.value().slot.value())
                )
            )[]
        return Pointer[_WriterStorage, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self._ordinary.value()))
        )[]

    def __len__(self) -> Int:
        return self._emitted

    def policy(self) -> JsonWriterPolicy:
        return self._policy

    def poison(mut self):
        self._failed = True

    def byte_limit_attempt(self) -> Optional[ByteLimitAttempt]:
        return self._attempt

    def issue_at(
        self, var issue: SchemaIssue, var segment: IssueSegment
    ) -> SchemaIssue:
        try:
            if self._issues:
                self._issues.value().at(issue, segment^)
            else:
                issue.prepend_owned(segment^, self._memory)
            return issue^
        except error:
            return SchemaIssue.backing(error)

    def _invalid(mut self) -> SchemaIssue:
        self._failed = True
        return SchemaIssue(SchemaIssueKind.invalid_definition)

    def _emit(mut self, bytes: Span[mut=False, UInt8, _]) raises SchemaIssue:
        if self._failed:
            raise self._invalid()
        if len(bytes) > self._policy.bytes - self._emitted:
            self._attempt = ByteLimitAttempt.overflow() if len(
                bytes
            ) > Int.max - self._emitted else ByteLimitAttempt.exceeded(
                self._emitted + len(bytes)
            )
            self._failed = True
            raise SchemaIssue(
                SchemaIssueKind.byte_limit,
                0,
                self._policy.bytes,
                self._attempt.value().attempted().or_else(Int.max),
            )
        if self._sink:
            try:
                self._sink.value().write(self._sink.value().owner, bytes)
            except issue:
                self._failed = True
                raise issue^
            self._emitted += len(bytes)
            return
        try:
            if not self._counting:
                if self._legacy:
                    self._legacy.value().extend(bytes)
                else:
                    var needed = _checked_add(
                        len(self._state().output), len(bytes)
                    )
                    if needed > self._state().output.capacity():
                        if self._prepared:
                            raise MemoryError(MemoryError.NoSlot)
                        _reserve_geometric(
                            self._state().output, self._memory, needed
                        )
                    for byte in bytes:
                        self._state().output._unsafe_append_reserved(byte)
        except issue:
            self._failed = True
            raise SchemaIssue.backing(issue)
        self._emitted += len(bytes)

    def _byte(mut self, byte: UInt8) raises SchemaIssue:
        var one: Array[UInt8, 1] = [byte]
        self._emit(Span(one))

    def _value(mut self) raises SchemaIssue:
        if self._failed:
            raise self._invalid()
        var depth = len(self._state().containers)
        if depth >= self._policy.depth:
            self._failed = True
            raise SchemaIssue(
                SchemaIssueKind.depth_limit, 0, self._policy.depth, depth + 1
            )
        var comma = False
        if depth:
            var frame = self._state().containers._unsafe_at(depth - 1)
            if frame.object:
                if not frame.pending:
                    raise self._invalid()
                self._state().containers._unsafe_at(depth - 1).pending = False
            else:
                if frame.count == Int.max:
                    self._failed = True
                    raise SchemaIssue.backing(
                        MemoryError(MemoryError.ArithmeticOverflow)
                    )
                comma = frame.count > 0
                self._state().containers._unsafe_at(depth - 1).count += 1
        elif self._root:
            raise self._invalid()
        else:
            self._root = True
        if comma:
            self._byte(44)

    def _begin(mut self, object: Bool) raises SchemaIssue:
        var count = len(self._state().containers)
        try:
            if count == self._state().containers.capacity():
                if self._prepared:
                    raise MemoryError(MemoryError.NoSlot)
                _reserve_geometric(
                    self._state().containers,
                    self._memory,
                    _checked_add(count, 1),
                )
            if self._state().serial == UInt64.max:
                raise MemoryError(MemoryError.ArithmeticOverflow)
        except error:
            self._failed = True
            raise SchemaIssue.backing(error)
        self._value()
        self._byte(UInt8(123 if object else 91))
        self._state().serial += 1
        self._state().containers._unsafe_append_reserved(
            _Container(
                object,
                self._state().serial,
                0,
                False,
                len(self._state().index),
                len(self._state().names),
            )
        )

    def begin_array(mut self) raises SchemaIssue:
        self._begin(False)

    def begin_object(mut self) raises SchemaIssue:
        self._begin(True)

    def _end(mut self, object: Bool) raises SchemaIssue:
        if self._failed or len(self._state().containers) == 0:
            raise self._invalid()
        var frame = self._state().containers._unsafe_at(
            len(self._state().containers) - 1
        )
        if frame.object != object or frame.pending:
            raise self._invalid()
        _ = self._state().containers.pop()
        if object:
            while len(self._state().names) > frame.bytes_base:
                _ = self._state().names.pop()
            while len(self._state().index) > frame.names_base:
                _ = self._state().index.pop()
        self._byte(UInt8(125 if object else 93))

    def end_array(mut self) raises SchemaIssue:
        self._end(False)

    def end_object(mut self) raises SchemaIssue:
        self._end(True)

    def _quoted(mut self, text: Span[mut=False, UInt8, _]) raises SchemaIssue:
        self._byte(34)
        for byte in text:
            if byte == 34 or byte == 92:
                self._byte(92)
                self._byte(byte)
            elif byte == 10:
                self._emit("\\n".as_bytes())
            elif byte == 13:
                self._emit("\\r".as_bytes())
            elif byte == 9:
                self._emit("\\t".as_bytes())
            elif self._serde and byte == 8:
                self._emit("\\b".as_bytes())
            elif self._serde and byte == 12:
                self._emit("\\f".as_bytes())
            elif byte < 32:
                var escaped: Array[UInt8, 6] = [92, 117, 48, 48, 48, 48]
                var hex = "0123456789abcdef".as_bytes()
                escaped[4] = hex[Int(byte) >> 4]
                escaped[5] = hex[Int(byte) & 15]
                self._emit(Span(escaped))
            else:
                self._byte(byte)
        self._byte(34)

    def property(mut self, name: StringSpan) raises SchemaIssue:
        if self._failed or len(self._state().containers) == 0:
            raise self._invalid()
        var last = len(self._state().containers) - 1
        var frame = self._state().containers._unsafe_at(last)
        if not frame.object or frame.pending:
            raise self._invalid()
        var text = name.as_bytes()
        for index in range(frame.names_base, len(self._state().index)):
            var span = self._state().index._unsafe_at(index)
            var equal = span.end - span.start == len(text)
            if equal:
                for offset in range(len(text)):
                    if (
                        self._state().names._unsafe_at(span.start + offset)
                        != text[offset]
                    ):
                        equal = False
            if equal:
                self._failed = True
                var issue = SchemaIssue(SchemaIssueKind.duplicate_field)
                try:
                    if self._issues:
                        issue.detail = self._issues.value().field(text)
                    else:
                        issue.detail = IssueSegment.owned_field(
                            text, self._memory
                        )
                except error:
                    raise SchemaIssue.backing(error)
                raise issue^
        try:
            var end = _checked_add(len(self._state().names), len(text))
            if end > self._state().names.capacity():
                if self._prepared:
                    raise MemoryError(MemoryError.NoSlot)
                _reserve_geometric(self._state().names, self._memory, end)
            if len(self._state().index) == self._state().index.capacity():
                if self._prepared:
                    raise MemoryError(MemoryError.NoSlot)
                _reserve_geometric(
                    self._state().index,
                    self._memory,
                    _checked_add(len(self._state().index), 1),
                )
            if frame.count == Int.max:
                raise MemoryError(MemoryError.ArithmeticOverflow)
            for byte in text:
                self._state().names._unsafe_append_reserved(byte)
            self._state().index._unsafe_append_reserved(
                _NameSpan(end - len(text), end)
            )
        except error:
            self._failed = True
            raise SchemaIssue.backing(error)
        self._state().containers._unsafe_at(last).count += 1
        if frame.count:
            self._byte(44)
        self._quoted(text)
        self._byte(58)
        self._state().containers._unsafe_at(last).pending = True

    def string(mut self, value: StringSpan) raises SchemaIssue:
        self._value()
        self._quoted(value.as_bytes())

    def null(mut self) raises SchemaIssue:
        self._value()
        self._emit("null".as_bytes())

    def boolean(mut self, value: Bool) raises SchemaIssue:
        self._value()
        self._emit("true".as_bytes() if value else "false".as_bytes())

    def _unsigned(mut self, value: UInt64, negative: Bool) raises SchemaIssue:
        var buffer = Array[UInt8, 21](fill=0)
        var index = 21
        var remaining = value
        while True:
            index -= 1
            buffer[index] = UInt8(48 + remaining % 10)
            remaining //= 10
            if remaining == 0:
                break
        if negative:
            index -= 1
            buffer[index] = 45
        self._value()
        self._emit(Span(buffer)[index:])

    def i64(mut self, value: Int64) raises SchemaIssue:
        var magnitude = UInt64(-(value + 1)) + 1 if value < 0 else UInt64(value)
        self._unsigned(magnitude, value < 0)

    def u64(mut self, value: UInt64) raises SchemaIssue:
        self._unsigned(value, False)

    def usize(mut self, value: UInt) raises SchemaIssue:
        self._unsigned(UInt64(value), False)

    def number(mut self, token: StringSpan) raises SchemaIssue:
        var parsed = ManagedNumber.parse(token.as_bytes())
        if not parsed or not parsed.value().is_normalized():
            self._failed = True
            raise SchemaIssue(SchemaIssueKind.out_of_range)
        self._value()
        self._emit(token.as_bytes())

    def managed_number(mut self, token: StringSpan) raises SchemaIssue:
        var number = ManagedNumber.parse(token.as_bytes())
        if not number:
            self._failed = True
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self._value()
        if number.value().exponent:
            var index = number.value().exponent.value()
            var bytes = token.as_bytes()
            self._emit(bytes[:index])
            self._emit("e".as_bytes())
            if bytes[index + 1] != 43 and bytes[index + 1] != 45:
                self._emit("+".as_bytes())
            self._emit(bytes[index + 1 :])
        else:
            self._emit(token.as_bytes())

    def boundary(mut self) raises SchemaIssue -> WriterBoundary:
        if self._failed:
            raise self._invalid()
        if self._prepared:
            var token: SharedSlot[UInt8]
            var snapshot: _BoundaryLease
            try:
                token = self._identity.value().try_clone()
                snapshot = _BoundaryLease(
                    self._inventory.value().value().snapshots.try_checkout()
                )
            except:
                self._failed = True
                var issue = SchemaIssue(SchemaIssueKind.writer_boundaries_limit)
                issue.resource = SchemaResource.WriterBoundaries
                raise issue^
            try:
                for index in range(len(self._state().containers)):
                    snapshot.slot.value().frames.append(
                        self._state().containers._unsafe_at(index)
                    )
            except error:
                self._failed = True
                raise SchemaIssue.backing(error)
            return WriterBoundary(token^, self._root, None, snapshot^)
        try:
            if not self._identity:
                self._identity = (
                    self._memory.reserve[UInt8]().initialize(0).share()
                )
            var frames = PreparedValues[_Container](
                self._memory, len(self._state().containers)
            )
            for index in range(len(self._state().containers)):
                frames.append(self._state().containers._unsafe_at(index))
            return WriterBoundary(
                self._identity.value().try_clone(), self._root, frames^, None
            )
        except error:
            self._failed = True
            raise SchemaIssue.backing(error)

    def complete_value(mut self, boundary: WriterBoundary) raises SchemaIssue:
        if self._failed or not self._identity:
            raise self._invalid()
        if Int(self._identity.value()._unsafe_mut_pointer()) != Int(
            boundary.owner._unsafe_mut_pointer()
        ) or boundary.count() != len(self._state().containers):
            raise self._invalid()
        if boundary.count() == 0:
            if boundary.root or not self._root:
                raise self._invalid()
            return
        if boundary.root != self._root:
            raise self._invalid()
        for index in range(boundary.count()):
            var before = boundary.frame(index)
            var after = self._state().containers._unsafe_at(index)
            var last = index + 1 == boundary.count()
            if before.serial != after.serial or before.object != after.object:
                raise self._invalid()
            if before.object:
                if (
                    before.count != after.count
                    or (last and (not before.pending or after.pending))
                    or (not last and before.pending != after.pending)
                ):
                    raise self._invalid()
            elif before.count == Int.max or after.count != before.count + Int(
                last
            ):
                raise self._invalid()

    def tree(mut self, value: JsonValue) raises SchemaIssue:
        ref document = value._unsafe_owner.value().value()
        var current = value._index
        var base = len(self._state().tree)
        try:
            while True:
                if current >= 0:
                    var node = document.read(current)
                    if node.kind == ValueKind.null:
                        self.null()
                    elif node.kind == ValueKind.boolean:
                        self.boolean(node.boolean)
                    elif node.kind == ValueKind.string:
                        self.string(
                            StringSpan(
                                unsafe_from_utf8=document.text_span(
                                    node.start, node.length
                                )
                            )
                        )
                    elif node.kind == ValueKind.number:
                        var token = document.text_span(node.start, node.length)
                        var number = ManagedNumber.parse(token)
                        if not number:
                            self._failed = True
                            raise SchemaIssue(SchemaIssueKind.out_of_range)
                        var signed = number.value().as_i64()
                        var unsigned = number.value().as_u64()
                        if signed:
                            self.i64(signed.value())
                        elif unsigned:
                            self.u64(unsigned.value())
                        else:
                            self.managed_number(
                                StringSpan(unsafe_from_utf8=token)
                            )
                    else:
                        if (
                            len(self._state().tree)
                            == self._state().tree.capacity()
                        ):
                            if self._prepared:
                                raise SchemaIssue.backing(
                                    MemoryError(MemoryError.NoSlot)
                                )
                            try:
                                _reserve_geometric(
                                    self._state().tree,
                                    self._memory,
                                    _checked_add(len(self._state().tree), 1),
                                )
                            except error:
                                raise SchemaIssue.backing(error)
                        if node.kind == ValueKind.array:
                            self.begin_array()
                        else:
                            self.begin_object()
                        self._state().tree._unsafe_append_reserved(
                            _TreeFrame(current, node.first)
                        )
                    current = -1
                if len(self._state().tree) == base:
                    return
                var index = len(self._state().tree) - 1
                var frame = self._state().tree._unsafe_at(index)
                if frame.next < 0:
                    if document.read(frame.node).kind == ValueKind.array:
                        self.end_array()
                    else:
                        self.end_object()
                    _ = self._state().tree.pop()
                    continue
                var child = document.read(frame.next)
                self._state().tree._unsafe_at(index).next = child.next
                if document.read(frame.node).kind == ValueKind.object:
                    self.property(
                        StringSpan(
                            unsafe_from_utf8=document.text_span(
                                child.key_start, child.key_length
                            )
                        )
                    )
                current = frame.next
        except issue:
            self._failed = True
            while len(self._state().tree) > base:
                _ = self._state().tree.pop()
            raise issue^

    def write_value(
        mut self, value: JsonValue, writers: PreparedJsonWriterPool
    ) raises SchemaIssue:
        self.tree(value)

    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        # Raw fragments carry no checked value witness and cannot satisfy finish.
        self._failed = True

    def write_string(mut self, text: StringSpan):
        self.write_bytes(text.as_bytes())

    def _complete(self) -> Bool:
        return (
            not self._failed
            and self._root
            and len(self._state().containers) == 0
        )

    def finish(deinit self) raises SchemaIssue -> EncodingBytes:
        if (
            not self._complete()
            or self._prepared
            or self._legacy
            or self._sink
            or self._counting
        ):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var storage = self._ordinary.take()
        return EncodingBytes.from_values(storage^.into_output(), self._memory^)

    def finish_prepared(deinit self) raises SchemaIssue -> PreparedJsonOutput:
        if (
            not self._complete()
            or not (self._prepared or self._legacy)
            or self._sink
        ):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return PreparedJsonOutput(
            self._prepared^,
            self._legacy^,
            self._inventory^,
            self._identity^,
            self._quota^,
        )

    def finish_sink(deinit self) raises SchemaIssue:
        if not self._complete() or not self._sink:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self._sink.value().finish(self._sink.value().owner)


@fieldwise_init
struct PreparedJsonWriterSinkReservation[S: JsonWriterSink](Movable):
    var writer: JsonWriter
    var frame: Reservation[Self.S]

    def publish(deinit self, var sink: Self.S) -> JsonWriter:
        self.writer._sink = _Sink(
            self.frame^.initialize(sink^).share().erase(),
            _sink_write[Self.S],
            _sink_finish[Self.S],
        )
        return self.writer^
