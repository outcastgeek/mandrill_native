"""Prepared JSON output with iterative traversal and transactional prefixes."""
from .json import JsonValue, ValueKind, _Document
from .context import ParseContext
from .issue import SchemaIssue, SchemaIssueKind
from ..encoding.bytes import PreparedBytePool, PreparedBytes
from ..encoding.output import JsonOutput
from ..memory.storage import (
    PreparedMemory,
    BufferLease,
    MemoryError,
    _checked_mul,
    _checked_add,
)
from ..encoding.owned import EncodingBytes
from std.sys import size_of, align_of
from .prepared_writer import (
    PreparedJsonWriterCapacity,
    _WriterInventory,
    prepare_inventory,
    prepare_staging,
)
from .writer_state import JsonWriterPolicy
from .owned_writer import (
    JsonWriter,
    JsonWriterSink,
    PreparedJsonWriterSinkReservation,
)
from .issue_memory import PreparedIssueMemory
from ..memory.resource_admission import Admission, CapacityUnit
from ..memory.layout import MemoryLayout
from ..memory.storage import MemoryPlan, SharedSlot


@fieldwise_init
struct _WriteFrame(ImplicitlyCopyable):
    var node: Int
    var next: Int
    var emitted: Int


trait _WriteContext(Movable):
    def visit(mut self) raises SchemaIssue:
        ...

    def maximum_bytes(self) -> Int:
        ...

    def maximum_depth(self) -> Int:
        ...


@fieldwise_init
struct _PreparedWriteContext[origin: MutOrigin](_WriteContext):
    var context: Pointer[ParseContext, Self.origin]

    def visit(mut self) raises SchemaIssue:
        self.context[].visit()

    def maximum_bytes(self) -> Int:
        return self.context[].policy.limits.bytes

    def maximum_depth(self) -> Int:
        return self.context[].policy.limits.depth


@fieldwise_init
struct _OrdinaryWriteContext(_WriteContext):
    var maximum: Int

    def visit(mut self) raises SchemaIssue:
        pass

    def maximum_bytes(self) -> Int:
        return self.maximum

    def maximum_depth(self) -> Int:
        return Int.max


struct PreparedJsonWriterPool(Movable):
    var _outputs: Optional[PreparedBytePool]
    var _scratch: PreparedMemory
    var _depth: Int
    var _structural: Optional[SharedSlot[_WriterInventory]]
    var _issues: Optional[PreparedIssueMemory]
    var _admission: Optional[Admission[1]]

    def __init__(
        out self, outputs: PreparedBytePool, scratch: PreparedMemory, depth: Int
    ) raises MemoryError:
        if depth <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        _ = _checked_mul(depth, size_of[_WriteFrame]())
        self._outputs = outputs.try_clone()
        self._scratch = scratch.try_clone()
        self._depth = depth
        self._structural = None
        self._issues = None
        self._admission = None

    def __init__(
        out self,
        *,
        var structural: SharedSlot[_WriterInventory],
        var scratch: PreparedMemory,
        depth: Int,
        var outputs: Optional[PreparedBytePool] = None,
    ):
        self._outputs = outputs^
        self._scratch = scratch^
        self._depth = depth
        self._structural = structural^
        self._issues = None
        self._admission = None

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedJsonWriterCapacity,
        frames: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            structural=prepare_inventory(plan, capacity, frames),
            scratch=frames.try_clone(),
            depth=capacity.tree_frames,
            outputs=prepare_staging(plan, capacity),
        )

    def try_clone(self) raises MemoryError -> Self:
        var result: Self
        if self._structural:
            var outputs: Optional[PreparedBytePool] = None
            if self._outputs:
                outputs = self._outputs.value().try_clone()
            result = Self(
                structural=self._structural.value().try_clone(),
                scratch=self._scratch.try_clone(),
                depth=self._depth,
                outputs=outputs^,
            )
        else:
            result = Self(self._outputs.value(), self._scratch, self._depth)
        if self._issues:
            result._issues = self._issues.value().try_clone()
        if self._admission:
            result._admission = self._admission.value().try_clone()
        return result^

    def with_issue_memory(deinit self, var issues: PreparedIssueMemory) -> Self:
        self._issues = issues^
        return self^

    def with_prepared_issue_memory(
        deinit self, var issues: PreparedIssueMemory
    ) -> Self:
        return self^.with_issue_memory(issues^)

    def with_admission(
        deinit self, var admission: Admission[1]
    ) raises MemoryError -> Self:
        if admission.capacities()[0].unit != CapacityUnit.Slots:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        self._admission = admission^
        return self^

    def _admit(
        self,
        policy: JsonWriterPolicy,
        counting: Bool = False,
        serde: Bool = False,
        charge: Bool = True,
    ) raises MemoryError -> JsonWriter:
        var writer: JsonWriter
        if self._structural:
            writer = JsonWriter._from_inventory(
                self._structural.value(), policy, counting, serde
            )
        else:
            # Legacy descriptors hold an actual existing output slot as their
            # physical writer authority. The same canonical structural engine
            # funds growth/snapshots from this descriptor's selected R scratch.
            # No structural-pool quota is bypassed by the staging checkout API.
            policy.validate()
            var output = self._outputs.value().checkout()
            try:
                writer = JsonWriter.new(policy, self._scratch)
            except issue:
                if issue.memory:
                    raise issue.memory.take()
                raise MemoryError(MemoryError.InvalidLayout)
            writer._legacy = output^
            writer._counting = counting
            writer._serde = serde
        if self._issues:
            writer._issues = self._issues.value().try_clone()
        if charge:
            self._charge(writer)
        return writer^

    def _charge(self, mut writer: JsonWriter) raises MemoryError:
        if self._admission:
            var work: Array[UInt, 1] = [1]
            var control: Array[UInt, 1] = [0]
            writer._quota = self._admission.value().reserve(work, control)

    def admit_buffered(
        self, policy: JsonWriterPolicy
    ) raises MemoryError -> JsonWriter:
        from .owned_writer import JsonWriter

        return self._admit(policy)

    def admit_counting(
        self, policy: JsonWriterPolicy
    ) raises MemoryError -> JsonWriter:
        from .owned_writer import JsonWriter

        return self._admit(policy, counting=True)

    def admit_serde_buffered(
        self, policy: JsonWriterPolicy
    ) raises MemoryError -> JsonWriter:
        from .owned_writer import JsonWriter

        return self._admit(policy, serde=True)

    def admit_serde_counting(
        self, policy: JsonWriterPolicy
    ) raises MemoryError -> JsonWriter:
        return self._admit(policy, counting=True, serde=True)

    @staticmethod
    def sink_layout[S: JsonWriterSink]() -> MemoryLayout:
        from ..memory.layout import MemoryLayout

        return MemoryLayout(size_of[S](), align_of[S]())

    def reserve_sink[
        S: JsonWriterSink
    ](
        self, policy: JsonWriterPolicy
    ) raises MemoryError -> PreparedJsonWriterSinkReservation[S]:
        var writer = self._admit(policy, charge=False)
        var frame = self._scratch.reserve[S]()
        self._charge(writer)
        return PreparedJsonWriterSinkReservation[S](writer^, frame^)

    def admit_sink[
        S: JsonWriterSink, F: def() -> S
    ](self, policy: JsonWriterPolicy, var factory: F) raises Tuple[
        MemoryError, F
    ] -> JsonWriter:
        var reservation: PreparedJsonWriterSinkReservation[S]
        try:
            reservation = self.reserve_sink[S](policy)
        except error:
            raise (error^, factory^)
        return reservation^.publish(factory())

    def checkout(self) raises SchemaIssue -> PreparedBytes:
        try:
            if not self._outputs:
                raise MemoryError(MemoryError.MissingRuntimeStorage)
            return self._outputs.value().checkout()
        except error:
            raise SchemaIssue.backing(error)

    def write(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> PreparedBytes:
        var output = self.checkout()
        self.write_into(value, output, context)
        return output^

    def write_into[
        Output: JsonOutput
    ](
        self,
        value: JsonValue,
        mut output: Output,
        mut context: ParseContext,
    ) raises SchemaIssue:
        var start = len(output)
        var scratch: BufferLease
        var owner: type_of(value._unsafe_owner)
        try:
            scratch = self._scratch.allocate_bytes(
                _checked_mul(self._depth, size_of[_WriteFrame]()),
                align_of[_WriteFrame](),
            )
            owner = value._unsafe_owner.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        # SAFETY: owner^ and scratch^ remain explicitly retained through traversal.
        var writer = _Writer(
            Pointer[_Document, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=owner.value().value()))
            ),
            Pointer[_WriteFrame, MutUnsafeUntrackedOrigin](
                unsafe_from_address=scratch.address()
            ),
            self._depth,
            start,
            None,
            None,
        )
        var selected = _PreparedWriteContext[origin_of(context)](
            Pointer(to=context)
        )
        try:
            writer.write(value._index, output, selected)
        except issue:
            try:
                output.truncate(start)
            except:
                pass
            _ = writer^
            _ = owner^
            _ = scratch^
            raise issue^
        _ = writer^
        _ = owner^
        _ = scratch^


def write_json[
    Output: JsonOutput
](
    value: JsonValue, mut output: Output, memory: PreparedMemory, maximum: Int
) raises SchemaIssue:
    """Ordinary iterative traversal, growing scratch only from the selected R.
    """
    var start = len(output)
    var owner: type_of(value._unsafe_owner)
    var retained: PreparedMemory
    try:
        owner = value._unsafe_owner.try_clone()
        retained = memory.try_clone()
    except error:
        raise SchemaIssue.backing(error)
    var writer = _Writer(
        Pointer[_Document, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=owner.value().value()))
        ),
        Pointer[_WriteFrame, MutUnsafeUntrackedOrigin](
            unsafe_from_address=align_of[_WriteFrame]()
        ),
        0,
        start,
        retained^,
        None,
    )
    var selected = _OrdinaryWriteContext(maximum)
    try:
        writer.write(value._index, output, selected)
    except issue:
        try:
            output.truncate(start)
        except:
            pass
        _ = writer^
        _ = owner^
        raise issue^
    _ = writer^
    _ = owner^


def emit[
    Output: JsonOutput
](mut output: Output, byte: UInt8) raises SchemaIssue:
    try:
        output.append(byte)
    except error:
        raise SchemaIssue.backing(error)


def _write_raw[
    Output: JsonOutput
](
    mut output: Output,
    bytes: Span[mut=False, UInt8, _],
    maximum: Int,
    start: Int,
) raises SchemaIssue:
    var used = len(output) - start
    if len(bytes) > maximum - used:
        var observed = Int.max if len(bytes) > Int.max - used else used + len(
            bytes
        )
        raise SchemaIssue(SchemaIssueKind.byte_limit, 0, maximum, observed)
    try:
        output.extend(bytes)
    except error:
        raise SchemaIssue.backing(error)


def write_string[
    Output: JsonOutput
](
    text: Span[mut=False, UInt8, _],
    mut output: Output,
    maximum: Int,
    start: Int,
) raises SchemaIssue:
    _write_raw(output, '"'.as_bytes(), maximum, start)
    var fragment = 0
    for index in range(len(text)):
        var byte = text[index]
        if byte >= UInt8(32) and byte != UInt8(34) and byte != UInt8(92):
            continue
        if fragment < index:
            _write_raw(output, text[fragment:index], maximum, start)
        var escaped = Array[UInt8, 6](fill=0)
        escaped[0] = 92
        var length = 2
        if byte == UInt8(34) or byte == UInt8(92):
            escaped[1] = byte
        elif byte == UInt8(8):
            escaped[1] = 98
        elif byte == UInt8(12):
            escaped[1] = 102
        elif byte == UInt8(10):
            escaped[1] = 110
        elif byte == UInt8(13):
            escaped[1] = 114
        elif byte == UInt8(9):
            escaped[1] = 116
        else:
            escaped[1] = 117
            escaped[2] = 48
            escaped[3] = 48
            var high = Int(byte) >> 4
            var low = Int(byte) & 15
            escaped[4] = UInt8(48 + high if high < 10 else 87 + high)
            escaped[5] = UInt8(48 + low if low < 10 else 87 + low)
            length = 6
        _write_raw(output, Span(escaped)[:length], maximum, start)
        fragment = index + 1
    if fragment < len(text):
        _write_raw(output, text[fragment:], maximum, start)
    _write_raw(output, '"'.as_bytes(), maximum, start)


@fieldwise_init
struct _Writer(Movable):
    var _unsafe_document: Pointer[_Document, MutUnsafeUntrackedOrigin]
    var _unsafe_frames: Pointer[_WriteFrame, MutUnsafeUntrackedOrigin]
    var _capacity: Int
    var _start: Int
    var _growing: Optional[PreparedMemory]
    var _frames_owner: Optional[BufferLease]

    def _reserve_frames(
        mut self, needed: Int, initialized: Int
    ) raises SchemaIssue:
        if needed <= self._capacity:
            return
        if not self._growing:
            raise SchemaIssue.backing(MemoryError(MemoryError.NoSlot))
        try:
            var grown = needed
            if self._capacity <= Int.max // 2:
                grown = max(grown, self._capacity * 2)
            var replacement: BufferLease
            var allocated = grown
            try:
                replacement = self._growing.value().allocate_bytes(
                    _checked_mul(grown, size_of[_WriteFrame]()),
                    align_of[_WriteFrame](),
                )
            except error:
                if grown > needed:
                    allocated = needed
                    replacement = self._growing.value().allocate_bytes(
                        _checked_mul(needed, size_of[_WriteFrame]()),
                        align_of[_WriteFrame](),
                    )
                else:
                    raise error^
            var target = Pointer[_WriteFrame, MutUnsafeUntrackedOrigin](
                unsafe_from_address=replacement.address()
            )
            # SAFETY: scalar initialized frames are copied before the previous
            # owner retires. No frame pointer crosses this growth boundary.
            for index in range(initialized):
                target.unsafe_offset(index).unsafe_write(
                    self._unsafe_frames[unsafe_offset=index]
                )
            _ = replacement
            self._unsafe_frames = target
            self._frames_owner = replacement^
            self._capacity = allocated
        except error:
            raise SchemaIssue.backing(error)

    def _byte[
        Output: JsonOutput
    ](self, mut output: Output, byte: UInt8, maximum: Int) raises SchemaIssue:
        if len(output) - self._start >= maximum:
            raise SchemaIssue(
                SchemaIssueKind.byte_limit,
                0,
                maximum,
                len(output) - self._start + 1,
            )
        emit(output, byte)

    def _quoted[
        Output: JsonOutput
    ](
        self,
        text: Span[mut=False, UInt8, _],
        mut output: Output,
        maximum: Int,
    ) raises SchemaIssue:
        write_string(text, output, maximum, self._start)

    def _number[
        Output: JsonOutput
    ](
        self, token: Span[mut=False, UInt8, _], mut output: Output, maximum: Int
    ) raises SchemaIssue:
        var exponent = -1
        var inserted = False
        for index in range(len(token)):
            if token[index] == UInt8(69) or token[index] == UInt8(101):
                exponent = index
                inserted = token[index + 1] != UInt8(43) and token[
                    index + 1
                ] != UInt8(45)
                break
        var length = len(token) + Int(inserted)
        var used = len(output) - self._start
        if length > maximum - used:
            var observed = Int.max if length > Int.max - used else used + length
            raise SchemaIssue(SchemaIssueKind.byte_limit, 0, maximum, observed)
        try:
            var total = _checked_add(len(output), length)
            comptime if Output == EncodingBytes:
                # SAFETY: static type equality proves the exact storage and
                # calling convention; this pointer keeps output's mut origin.
                var growing = Pointer(to=output).unsafe_bitcast[EncodingBytes]()
                growing[].reserve(total)
            elif Output == PreparedBytes:
                var prepared = Pointer(to=output).unsafe_bitcast[
                    PreparedBytes
                ]()
                if total > prepared[].capacity():
                    raise MemoryError(
                        MemoryError.ValueTooLarge, total, prepared[].capacity()
                    )
        except error:
            raise SchemaIssue.backing(error)
        for index in range(len(token)):
            emit(output, UInt8(101) if index == exponent else token[index])
            if inserted and index == exponent:
                emit(output, UInt8(43))

    def write[
        Output: JsonOutput, Context: _WriteContext
    ](
        mut self, root: Int, mut output: Output, mut context: Context
    ) raises SchemaIssue:
        var depth = 0
        var current = root
        while True:
            if current >= 0:
                context.visit()
                var node = self._unsafe_document[].read(current)
                if node.kind == ValueKind.null:
                    _write_raw(
                        output,
                        "null".as_bytes(),
                        context.maximum_bytes(),
                        self._start,
                    )
                elif node.kind == ValueKind.boolean:
                    if node.boolean:
                        _write_raw(
                            output,
                            "true".as_bytes(),
                            context.maximum_bytes(),
                            self._start,
                        )
                    else:
                        _write_raw(
                            output,
                            "false".as_bytes(),
                            context.maximum_bytes(),
                            self._start,
                        )
                elif node.kind == ValueKind.string:
                    self._quoted(
                        self._unsafe_document[].text_span(
                            node.start, node.length
                        ),
                        output,
                        context.maximum_bytes(),
                    )
                elif node.kind == ValueKind.number:
                    var token = self._unsafe_document[].text_span(
                        node.start, node.length
                    )
                    self._number(token, output, context.maximum_bytes())
                else:
                    if depth >= context.maximum_depth():
                        raise SchemaIssue(
                            SchemaIssueKind.depth_limit,
                            0,
                            context.maximum_depth(),
                            depth + 1,
                        )
                    self._reserve_frames(depth + 1, depth)
                    self._byte(
                        output,
                        UInt8(91) if node.kind
                        == ValueKind.array else UInt8(123),
                        context.maximum_bytes(),
                    )
                    # SAFETY: depth is below the admitted scratch frame capacity.
                    self._unsafe_frames.unsafe_offset(depth).unsafe_write(
                        _WriteFrame(current, node.first, 0)
                    )
                    depth += 1
                current = -1
            if depth == 0:
                return
            # SAFETY: initialized frames occupy exactly [0, depth).
            var frame = self._unsafe_frames.unsafe_offset(depth - 1)
            var parent = self._unsafe_document[].read(frame[].node)
            if frame[].next < 0:
                self._byte(
                    output,
                    UInt8(93) if parent.kind == ValueKind.array else UInt8(125),
                    context.maximum_bytes(),
                )
                depth -= 1
                continue
            var child = self._unsafe_document[].read(frame[].next)
            if frame[].emitted > 0:
                self._byte(output, UInt8(44), context.maximum_bytes())
            frame[].emitted += 1
            current = frame[].next
            frame[].next = child.next
            if parent.kind == ValueKind.object:
                self._quoted(
                    self._unsafe_document[].text_span(
                        child.key_start, child.key_length
                    ),
                    output,
                    context.maximum_bytes(),
                )
                self._byte(output, UInt8(58), context.maximum_bytes())
