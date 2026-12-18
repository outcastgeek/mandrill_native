"""Prepared immutable JSON documents and an iterative bounded UTF-8 parser."""
from .json_kind import PreparedJsonKind
from .records.object_assembly import PreparedObjectAssembly
from .issue import SchemaIssue, SchemaIssueKind, SchemaResource
from .context import ParseContext, ParsePolicy
from ..encoding.bytes import ByteBuffer, PreparedBytes
from ..memory.storage import (
    PreparedMemory,
    Region,
    SlotPool,
    PoolLease,
    SlotLease,
    SharedSlot,
    BufferLease,
    MemoryError,
    Reservation,
    _checked_mul,
    _checked_add,
    MemoryPlan,
    Partition,
)
from std.memory import unsafe_memcpy
from std.sys import size_of, align_of
from std.collections.string import StringSpan
from std.math import isfinite
from .writer import PreparedJsonWriterPool
from .owned_writer import JsonWriter
from .writer_state import JsonWriterPolicy
from ..encoding.output import JsonOutput
from ..encoding.owned import EncodingBytes


struct ValueKind:
    comptime null = 0
    comptime boolean = 1
    comptime number = 2
    comptime string = 3
    comptime array = 4
    comptime object = 5
    # Diagnostic categories distinguish strict integer tokens from other JSON
    # numbers while retaining the six actual document-node discriminants above.
    comptime integer = 6
    comptime binary = 7
    comptime sequence = Self.array
    comptime record = Self.object


struct PreparedJsonParserCapacity(ImplicitlyCopyable):
    var nodes_per_document: Int
    var text_bytes_per_document: Int
    var depth_per_document: Int
    var documents: Int

    def __init__(
        out self,
        nodes_per_document: Int,
        text_bytes_per_document: Int,
        depth_per_document: Int,
        documents: Int = 1,
    ):
        self.nodes_per_document = nodes_per_document
        self.text_bytes_per_document = text_bytes_per_document
        self.depth_per_document = depth_per_document
        self.documents = documents

    def backing_width(self) raises MemoryError -> Int:
        if (
            self.nodes_per_document < 0
            or self.text_bytes_per_document < 0
            or self.depth_per_document < 0
            or self.documents < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        return max(
            1,
            self.text_bytes_per_document,
            _checked_mul(self.nodes_per_document, size_of[_Node]()),
            _checked_mul(self.depth_per_document, size_of[_Frame]()),
        )

    def storage_bytes(self) raises MemoryError -> Int:
        var total = PreparedMemory.storage_bytes(
            self.documents, size_of[_Document]()
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                _checked_mul(self.documents, 3), self.backing_width()
            ),
        )
        return _checked_add(
            total, PreparedMemory.storage_bytes(1, size_of[_Inventory]())
        )

    def demand(self) raises MemoryError -> PreparedJsonParserDemand:
        return PreparedJsonParserDemand(
            self.storage_bytes(),
            MemoryLayout.of[_DocumentLease](),
            self.documents,
            _checked_mul(
                self.documents,
                _checked_mul(self.nodes_per_document, size_of[_Node]()),
            ),
            _checked_mul(self.documents, self.text_bytes_per_document),
            _checked_mul(
                self.documents,
                _checked_mul(self.depth_per_document, size_of[_Frame]()),
            ),
            PreparedMemory.storage_bytes(self.documents, size_of[_Document]()),
            PreparedMemory.storage_bytes(
                _checked_mul(self.documents, 3), self.backing_width()
            ),
            PreparedMemory.storage_bytes(1, size_of[_Inventory]()),
        )


from ..memory.layout import MemoryLayout


@fieldwise_init
struct PreparedJsonParserDemand(ImplicitlyCopyable):
    var region_bytes: Int
    var frame_layout: MemoryLayout
    var frames: Int
    var node_bytes: Int
    var text_bytes: Int
    var stack_bytes: Int
    var slot_bytes: Int
    var backing_bytes: Int
    var control_bytes: Int


struct _ParserRecords:
    pass


struct _ParserBacking:
    pass


struct _ParserControls:
    pass


@fieldwise_init
struct _Node(ImplicitlyCopyable):
    var kind: Int
    var parent: Int
    var first: Int
    var last: Int
    var next: Int
    var count: Int
    var start: Int
    var length: Int
    var key_start: Int
    var key_length: Int
    var ordinal: Int
    var boolean: Bool


@fieldwise_init
struct _Frame(ImplicitlyCopyable):
    var node: Int
    var phase: Int
    var count: Int


struct _Document(Movable):
    var nodes: Optional[BufferLease]
    var text: Optional[ByteBuffer]
    var stack: Optional[BufferLease]
    var used: Int
    var _growing: Optional[PreparedMemory]

    def __init__(
        out self, backing: PreparedMemory, capacity: PreparedJsonParserCapacity
    ) raises MemoryError:
        if (
            capacity.nodes_per_document < 0
            or capacity.text_bytes_per_document < 0
            or capacity.depth_per_document < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        self.nodes = backing.allocate_bytes(
            _checked_mul(capacity.nodes_per_document, size_of[_Node]()),
            align_of[_Node](),
        )
        self.text = ByteBuffer(
            backing.allocate_bytes(capacity.text_bytes_per_document)
        )
        self.stack = backing.allocate_bytes(
            _checked_mul(capacity.depth_per_document, size_of[_Frame]()),
            align_of[_Frame](),
        )
        self.used = 0
        self._growing = None

    def __init__(out self, *, var growing: PreparedMemory):
        self.nodes = None
        self.text = None
        self.stack = None
        self.used = 0
        self._growing = growing^

    @staticmethod
    def growing(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(growing=memory.try_clone())

    def node_capacity(self) -> Int:
        if not self.nodes:
            return 0
        return len(self.nodes.value()) // size_of[_Node]()

    def text_len(self) -> Int:
        if not self.text:
            return 0
        return len(self.text.value())

    def stack_capacity(self) -> Int:
        if not self.stack:
            return 0
        return len(self.stack.value()) // size_of[_Frame]()

    def clear_text(mut self):
        if self.text:
            self.text.value().clear()

    def extend_text(
        mut self, bytes: Span[mut=False, UInt8, _]
    ) raises MemoryError:
        if len(bytes) == 0:
            return
        self.reserve_text(_checked_add(self.text_len(), len(bytes)))
        self.text.value().extend(bytes)

    def reserve_nodes(mut self, needed: Int) raises MemoryError:
        var capacity = self.node_capacity()
        if needed <= capacity:
            return
        if not self._growing:
            raise MemoryError(MemoryError.NoSlot)
        var grown = needed
        if capacity <= Int.max // 2:
            grown = max(grown, capacity * 2)
        var replacement: BufferLease
        try:
            replacement = self._growing.value().allocate_bytes(
                _checked_mul(grown, size_of[_Node]()), align_of[_Node]()
            )
        except error:
            if grown > needed:
                replacement = self._growing.value().allocate_bytes(
                    _checked_mul(needed, size_of[_Node]()), align_of[_Node]()
                )
            else:
                raise error^
        var target = Pointer[_Node, MutUnsafeUntrackedOrigin](
            unsafe_from_address=replacement.address()
        )
        # SAFETY: only the initialized scalar-node prefix is copied. Both
        # backing owners remain alive until the complete copy is installed.
        if self.used > 0 and self.nodes:
            unsafe_memcpy(
                dest=target, src=self._unsafe_node(0), count=self.used
            )
            _ = self.nodes.value().address()
            _ = replacement.address()
        self.nodes = replacement^

    def reserve_text(mut self, needed: Int) raises MemoryError:
        var capacity = len(self.text.value()._storage) if self.text else 0
        if needed <= capacity:
            return
        if not self._growing:
            raise MemoryError(MemoryError.ValueTooLarge, needed, capacity)
        var grown = needed
        if capacity <= Int.max // 2:
            grown = max(grown, capacity * 2)
        var storage: BufferLease
        try:
            storage = self._growing.value().allocate_bytes(grown)
        except error:
            if grown > needed:
                storage = self._growing.value().allocate_bytes(needed)
            else:
                raise error^
        var replacement = ByteBuffer(storage^)
        if self.text:
            replacement.extend(self.text.value().as_span())
        self.text = replacement^

    def reserve_stack(
        mut self, needed: Int, initialized: Int
    ) raises MemoryError:
        var capacity = self.stack_capacity()
        if needed <= capacity:
            return
        if not self._growing:
            raise MemoryError(MemoryError.NoSlot)
        var grown = needed
        if capacity <= Int.max // 2:
            grown = max(grown, capacity * 2)
        var replacement: BufferLease
        try:
            replacement = self._growing.value().allocate_bytes(
                _checked_mul(grown, size_of[_Frame]()), align_of[_Frame]()
            )
        except error:
            if grown > needed:
                replacement = self._growing.value().allocate_bytes(
                    _checked_mul(needed, size_of[_Frame]()), align_of[_Frame]()
                )
            else:
                raise error^
        if initialized > 0 and self.stack:
            var previous = Pointer[_Frame, MutUnsafeUntrackedOrigin](
                unsafe_from_address=self.stack.value().address()
            )
            var target = Pointer[_Frame, MutUnsafeUntrackedOrigin](
                unsafe_from_address=replacement.address()
            )
            unsafe_memcpy(dest=target, src=previous, count=initialized)
            _ = self.stack.value().address()
            _ = replacement.address()
        self.stack = replacement^

    def _unsafe_node(self, index: Int) -> Pointer[_Node, MutUnsafeUntrackedOrigin]:
        # SAFETY obligation on this private primitive: index names one admitted
        # node. Public readers check it; parser checks before initialization.
        return Pointer[_Node, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self.nodes.value().address()
        ).unsafe_offset(index)

    def read(self, index: Int) raises SchemaIssue -> _Node:
        if index < 0 or index >= self.used or index >= self.node_capacity():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        # SAFETY: initialized nodes occupy exactly the prefix checked above.
        return self._unsafe_node(index)[]

    def text_span(
        self, start: Int, length: Int
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        var current = self.text_len()
        if (
            start < 0
            or length < 0
            or start > current
            or length > current - start
        ):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if not self.text:
            return Span[mut=False, UInt8, origin_of(self)]()
        var text = self.text.value().as_span()
        # SAFETY: self retains the byte allocation, and the range is checked.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(text.unsafe_ptr()) + start,
            ),
            length=length,
        )


@fieldwise_init
struct _DocumentLease(Movable):
    """Exclusive document ownership from a prepared pool or ordinary R slot."""

    var _pooled: Optional[PoolLease[_Document]]
    var _ordinary: Optional[SlotLease[_Document]]

    def value(ref self) -> ref[self] _Document:
        if self._pooled:
            ref document = self._pooled.value().value()
            # SAFETY: this exact lease retains the selected document for the
            # complete returned borrow, with ref-self preserving mutability.
            return Pointer[_Document, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=document))
            )[]
        ref document = self._ordinary.value().value()
        return Pointer[_Document, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=document))
        )[]


struct _Inventory(Movable):
    var documents: SlotPool[_Document]

    def __init__(out self, var documents: SlotPool[_Document]):
        self.documents = documents^

    def __deinit__(deinit self):
        self.documents.close()


struct PreparedJsonParserPool(Movable):
    var _inventory: SharedSlot[_Inventory]
    var _controls: PreparedMemory
    var _writers: Optional[PreparedJsonWriterPool]

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedJsonParserCapacity,
        frames: PreparedMemory,
    ) raises MemoryError -> Self:
        _ = capacity.storage_bytes()
        var records = plan.partition(
            Partition[_ParserRecords](capacity.documents, size_of[_Document]())
        )
        var backing = plan.partition(
            Partition[_ParserBacking](
                _checked_mul(capacity.documents, 3), capacity.backing_width()
            )
        )
        var controls = plan.partition(
            Partition[_ParserControls](1, size_of[_Inventory]())
        )

        def initialize(
            index: Int,
        ) raises MemoryError {capacity, backing} -> _Document:
            return _Document(backing._memory, capacity)

        var pool = records^.prepare_pool[_Document](initialize)
        return Self(
            inventory=controls._memory.reserve[_Inventory]()
            .initialize(_Inventory(pool^))
            .share(),
            controls=frames.try_clone(),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedJsonParserCapacity,
        frames: PreparedMemory,
        writers: PreparedJsonWriterPool,
    ) raises MemoryError -> Self:
        return Self.prepare(plan, capacity, frames).with_writers(
            writers.try_clone()
        )

    def with_writers(deinit self, var writers: PreparedJsonWriterPool) -> Self:
        self._writers = writers^
        return self^

    def admit_object(
        self, policy: ParsePolicy
    ) raises SchemaIssue -> PreparedObjectAssembly:
        from .records.object_assembly import PreparedObjectAssembly

        return PreparedObjectAssembly.admit(self, policy)

    def parse_with_policy(
        self, input: Span[mut=False, UInt8, _], policy: ParsePolicy
    ) raises SchemaIssue -> JsonValue:
        from .document import admit_document

        return admit_document(self, policy).parse_bytes(input)

    def parse_bytes(
        self, input: Span[mut=False, UInt8, _], policy: ParsePolicy
    ) raises SchemaIssue -> JsonValue:
        return self.parse_with_policy(input, policy)

    def __init__[
        Tag: AnyType
    ](
        out self,
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        capacity: PreparedJsonParserCapacity,
    ) raises MemoryError:
        def initialize(
            index: Int,
        ) raises MemoryError {backing, capacity} -> _Document:
            return _Document(backing, capacity)

        var pool = slots^.prepare_pool[_Document](initialize)
        self._inventory = (
            controls.reserve[_Inventory]().initialize(_Inventory(pool^)).share()
        )
        self._controls = controls.try_clone()
        self._writers = None

    def __init__(
        out self,
        *,
        var inventory: SharedSlot[_Inventory],
        var controls: PreparedMemory,
    ):
        self._inventory = inventory^
        self._controls = controls^
        self._writers = None

    def try_clone(self) raises MemoryError -> Self:
        var result = Self(
            inventory=self._inventory.try_clone(),
            controls=self._controls.try_clone(),
        )
        if self._writers:
            result._writers = self._writers.value().try_clone()
        return result^

    def close(self):
        self._inventory.value().documents.close()

    def parse[
        origin: ImmOrigin
    ](
        self,
        input: Span[mut=False, UInt8, origin],
        mut context: ParseContext,
    ) raises SchemaIssue -> JsonValue:
        from .validation_pool import physical_cause

        var document: PoolLease[_Document]
        var publication: Reservation[_DocumentLease]
        var writer: JsonWriter
        try:
            publication = self._controls.reserve[_DocumentLease]()
        except error:
            raise SchemaIssue.backing(error)
        try:
            document = self._inventory.value().documents.try_checkout()
        except error:
            raise SchemaIssue.limit(SchemaResource.JsonDocuments)
        if not self._writers:
            raise SchemaIssue.backing(
                MemoryError(MemoryError.MissingRuntimeStorage)
            )
        try:
            writer = self._writers.value().admit_counting(
                JsonWriterPolicy(
                    context.policy.limits.bytes, context.policy.limits.depth
                )
            )
        except error:
            raise SchemaIssue.limit(SchemaResource.RepresentationChecks)
        document.value().used = 0
        document.value().clear_text()
        # SAFETY: document^ is explicitly consumed only after all parser accesses
        # below. The parser is lexical and stores no owner-erased input capture.
        var parser = _Parser[origin](
            input,
            Pointer[_Document, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=document.value())),
            ),
            context.policy,
        )
        var root: Int
        try:
            root = parser.parse()
        except issue:
            if issue.kind == SchemaIssueKind.invalid_json and writer._issues:
                issue = writer._issues.value().syntax(issue.offset)
            try:
                if context._issues:
                    var path = context.reserve_issue()
                    parser.write_path(path)
                    issue.with_path(path^)
                elif context._storage and context._storage.value().memory:
                    issue._ordinary_encoded_path = _ordinary_json_path(
                        parser, context._storage.value().memory.value()
                    )
                else:
                    raise SchemaIssue.backing(
                        MemoryError(MemoryError.UnsupportedRunContract)
                    )
            except detail:
                if not physical_cause(issue):
                    issue = detail^
            _ = parser^
            _ = document^
            raise issue^
        _ = parser^
        var value = JsonValue(
            unsafe_owner=publication
            ^.initialize(_DocumentLease(document^, None)).share(),
            index=root,
        )
        writer.tree(value)
        if not writer._complete():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return value^

    def parse_unconfigured(
        self, input: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> JsonValue:
        """Parse wire grammar with physical bounds and no schema policy charge.
        """
        from .context import (
            ParseLimits,
            SchemaErrorMode,
            UnknownFields,
            DuplicateFields,
        )

        var policy = ParsePolicy(
            ParseLimits(Int.max, Int.max, Int.max, Int.max, Int.max),
            SchemaErrorMode.first(),
            UnknownFields.ignore(),
            DuplicateFields.keep_last(),
        )
        var document: PoolLease[_Document]
        var publication: Reservation[_DocumentLease]
        try:
            publication = self._controls.reserve[_DocumentLease]()
            document = self._inventory.value().documents.try_checkout()
        except error:
            raise SchemaIssue.backing(error)
        document.value().used = 0
        document.value().clear_text()
        var parser = _Parser(
            input,
            Pointer[_Document, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=document.value()))
            ),
            policy,
        )
        var root = parser.parse()
        _ = parser^
        return JsonValue(
            unsafe_owner=publication
            ^.initialize(_DocumentLease(document^, None)).share(),
            index=root,
        )


struct PreparedJsonValue[origin: ImmOrigin](ImplicitlyCopyable, Sized):
    """An immutable document borrow; navigation retains no new strong owner."""

    var _document: Pointer[_Document, Self.origin]
    var _index: Int

    def __init__(
        out self,
        *,
        unsafe_document: Pointer[_Document, Self.origin],
        unsafe_index: Int,
    ):
        """Unsafe: index names an immutable initialized node retained by origin.
        """
        self._document = unsafe_document
        self._index = unsafe_index

    def kind(self) raises SchemaIssue -> Int:
        return self._document[].read(self._index).kind

    def __len__(self) -> Int:
        return self._document[]._unsafe_node(self._index)[].count

    def is_empty(self) -> Bool:
        return len(self) == 0

    def prepared_kind(self) raises SchemaIssue -> PreparedJsonKind:
        var kind = self.kind()
        if kind == ValueKind.null:
            return PreparedJsonKind.null()
        if kind == ValueKind.boolean:
            return PreparedJsonKind.boolean(self.as_bool())
        if kind == ValueKind.number:
            return PreparedJsonKind.number()
        if kind == ValueKind.string:
            return PreparedJsonKind.string()
        if kind == ValueKind.array:
            return PreparedJsonKind.array()
        return PreparedJsonKind.object()

    def as_bool(self) raises SchemaIssue -> Bool:
        var node = self._document[].read(self._index)
        if node.kind != ValueKind.boolean:
            raise SchemaIssue(SchemaIssueKind.type_mismatch)
        return node.boolean

    def _text(
        self, start: Int, length: Int
    ) raises SchemaIssue -> StringSpan[Self.origin]:
        var bytes = self._document[].text_span(start, length)
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, Self.origin](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )

    def as_str(self) raises SchemaIssue -> Optional[StringSpan[Self.origin]]:
        var node = self._document[].read(self._index)
        if node.kind != ValueKind.string:
            return None
        return self._text(node.start, node.length)

    def number_token(
        self,
    ) raises SchemaIssue -> Optional[StringSpan[Self.origin]]:
        var node = self._document[].read(self._index)
        if node.kind != ValueKind.number:
            return None
        return self._text(node.start, node.length)

    def property_name(
        self,
    ) raises SchemaIssue -> Optional[StringSpan[Self.origin]]:
        var node = self._document[].read(self._index)
        if node.key_start < 0:
            return None
        return self._text(node.key_start, node.key_length)

    def member_name(
        self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, Self.origin]:
        var node = self._document[].read(self._index)
        if node.key_start < 0:
            raise SchemaIssue(SchemaIssueKind.type_mismatch)
        var bytes = self._document[].text_span(node.key_start, node.key_length)
        return Span(
            unsafe_ptr=Pointer[UInt8, Self.origin](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def text(
        self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, Self.origin]:
        var node = self._document[].read(self._index)
        if node.kind != ValueKind.string and node.kind != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.string, node.kind
            )
        var bytes = self._document[].text_span(node.start, node.length)
        return Span(
            unsafe_ptr=Pointer[UInt8, Self.origin](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def as_u64(self) raises SchemaIssue -> UInt64:
        var node = self._document[].read(self._index)
        if node.kind != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.number, node.kind
            )
        var text = self._document[].text_span(node.start, node.length)
        var value = UInt64(0)
        for byte in text:
            var digit = Int(byte) - 48
            if (
                digit < 0
                or digit > 9
                or value > (UInt64.max - UInt64(digit)) // 10
            ):
                raise SchemaIssue(SchemaIssueKind.integer_range)
            value = value * 10 + UInt64(digit)
        return value

    def first_child(self) raises SchemaIssue -> Optional[Self]:
        var next = self._document[].read(self._index).first
        if next < 0:
            return None
        return Self(unsafe_document=self._document, unsafe_index=next)

    def next_sibling(self) raises SchemaIssue -> Optional[Self]:
        var next = self._document[].read(self._index).next
        if next < 0:
            return None
        return Self(unsafe_document=self._document, unsafe_index=next)

    def get(self, name: StringSpan) raises SchemaIssue -> Optional[Self]:
        if self.kind() != ValueKind.object:
            return None
        var next = self.first_child()
        while next:
            var current = next.take()
            var key = current.property_name()
            if key and _equal(key.value().as_bytes(), name.as_bytes()):
                return current
            next = current.next_sibling()
        return None

    def get_index(self, index: Int) raises SchemaIssue -> Optional[Self]:
        if self.kind() != ValueKind.array:
            return None
        if index < 0:
            return None
        var next = self.first_child()
        var position = 0
        while next:
            var current = next.take()
            if position == index:
                return current
            next = current.next_sibling()
            position += 1
        return None


struct JsonValue(Movable, Sized):
    """An owning subtree view retaining the complete prepared document."""

    var _unsafe_owner: SharedSlot[_DocumentLease]
    var _index: Int

    def __init__(
        out self, *, var unsafe_owner: SharedSlot[_DocumentLease], index: Int
    ):
        """Unsafe: publish a valid root with no retained mutable document alias.
        """
        self._unsafe_owner = unsafe_owner^
        self._index = index

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_owner=self._unsafe_owner.try_clone(), index=self._index
        )

    def view(self) -> PreparedJsonValue[origin_of(self)]:
        return PreparedJsonValue(
            unsafe_document=Pointer[_Document, origin_of(self)](
                unsafe_from_address=Int(
                    Pointer(to=self._unsafe_owner.value().value())
                )
            ),
            unsafe_index=self._index,
        )

    def _view_at(self, index: Int) -> PreparedJsonValue[origin_of(self)]:
        return PreparedJsonValue(
            unsafe_document=Pointer[_Document, origin_of(self)](
                unsafe_from_address=Int(
                    Pointer(to=self._unsafe_owner.value().value())
                )
            ),
            unsafe_index=index,
        )

    def _materialize[
        origin: ImmOrigin
    ](self, selected: PreparedJsonValue[origin]) raises SchemaIssue -> Self:
        try:
            return Self(
                unsafe_owner=self._unsafe_owner.try_clone(),
                index=selected._index,
            )
        except error:
            raise SchemaIssue.backing(error)

    def _at_node(self, index: Int) raises SchemaIssue -> Self:
        _ = self._unsafe_owner.value().value().read(index)
        try:
            return Self(
                unsafe_owner=self._unsafe_owner.try_clone(),
                index=index,
            )
        except error:
            raise SchemaIssue.backing(error)

    def __len__(self) -> Int:
        return len(self.view())

    def is_empty(self) -> Bool:
        return len(self) == 0

    def try_get(self, name: StringSpan) raises MemoryError -> Optional[Self]:
        var index = -1
        try:
            var selected = self.view().get(name)
            if selected:
                index = selected.value()._index
        except issue:
            raise MemoryError(MemoryError.InvalidLayout)
        if index < 0:
            return None
        return Self(unsafe_owner=self._unsafe_owner.try_clone(), index=index)

    def try_get_index(self, position: Int) raises MemoryError -> Optional[Self]:
        var index = -1
        try:
            var selected = self.view().get_index(position)
            if selected:
                index = selected.value()._index
        except issue:
            raise MemoryError(MemoryError.InvalidLayout)
        if index < 0:
            return None
        return Self(unsafe_owner=self._unsafe_owner.try_clone(), index=index)

    def try_first_child(self) raises MemoryError -> Optional[Self]:
        var index = -1
        try:
            var selected = self.view().first_child()
            if selected:
                index = selected.value()._index
        except issue:
            raise MemoryError(MemoryError.InvalidLayout)
        if index < 0:
            return None
        return Self(unsafe_owner=self._unsafe_owner.try_clone(), index=index)

    def try_next_sibling(self) raises MemoryError -> Optional[Self]:
        var index = -1
        try:
            var selected = self.view().next_sibling()
            if selected:
                index = selected.value()._index
        except issue:
            raise MemoryError(MemoryError.InvalidLayout)
        if index < 0:
            return None
        return Self(unsafe_owner=self._unsafe_owner.try_clone(), index=index)

    def first_child(self) raises SchemaIssue -> Optional[Self]:
        try:
            return self.try_first_child()
        except error:
            raise SchemaIssue.backing(error)

    def next_sibling(self) raises SchemaIssue -> Optional[Self]:
        try:
            return self.try_next_sibling()
        except error:
            raise SchemaIssue.backing(error)

    def kind(self) raises SchemaIssue -> Int:
        return self._unsafe_owner.value().value().read(self._index).kind

    def count(self) raises SchemaIssue -> Int:
        var node = self._unsafe_owner.value().value().read(self._index)
        if node.kind != ValueKind.array and node.kind != ValueKind.object:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.array, node.kind
            )
        return node.count

    def as_bool(self) raises SchemaIssue -> Bool:
        var node = self._unsafe_owner.value().value().read(self._index)
        if node.kind != ValueKind.boolean:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.boolean, node.kind
            )
        return node.boolean

    def text(
        self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        ref document = self._unsafe_owner.value().value()
        var node = document.read(self._index)
        if node.kind != ValueKind.string and node.kind != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.string, node.kind
            )
        var text = document.text_span(node.start, node.length)
        # SAFETY: this subtree owns the immutable document through the view.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(text.unsafe_ptr()),
            ),
            length=len(text),
        )

    def child(self, position: Int) raises SchemaIssue -> Self:
        ref document = self._unsafe_owner.value().value()
        var node = document.read(self._index)
        if position < 0 or position >= node.count:
            raise SchemaIssue(
                SchemaIssueKind.collection_limit, 0, node.count, position
            )
        var child = node.first
        for _ in range(position):
            child = document.read(child).next
        try:
            return Self(
                unsafe_owner=self._unsafe_owner.try_clone(), index=child
            )
        except error:
            raise SchemaIssue.backing(error)

    def member_name(
        self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        ref document = self._unsafe_owner.value().value()
        var node = document.read(self._index)
        if node.key_start < 0:
            raise SchemaIssue(SchemaIssueKind.type_mismatch)
        var text = document.text_span(node.key_start, node.key_length)
        # SAFETY: member names are immutable ranges in this retained document.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(text.unsafe_ptr()),
            ),
            length=len(text),
        )

    def field(
        self, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Optional[Self]:
        if self.kind() != ValueKind.object:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.object, self.kind()
            )
        ref document = self._unsafe_owner.value().value()
        var current = document.read(self._index).first
        while current >= 0:
            var node = document.read(current)
            if _equal(
                document.text_span(node.key_start, node.key_length), name
            ):
                try:
                    return Self(
                        unsafe_owner=self._unsafe_owner.try_clone(),
                        index=current,
                    )
                except error:
                    raise SchemaIssue.backing(error)
            current = node.next
        return None

    def as_string(self) raises SchemaIssue -> PreparedJsonString:
        if self.kind() != ValueKind.string:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.string, self.kind()
            )
        try:
            return PreparedJsonString(self.try_clone())
        except error:
            raise SchemaIssue.backing(error)

    def as_i64(self) raises SchemaIssue -> Int64:
        if self.kind() != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.number, self.kind()
            )
        var text = self.text()
        var negative = text[0] == UInt8(45)
        var limit = UInt64(Int64.max) + UInt64(negative)
        var value = UInt64(0)
        for index in range(Int(negative), len(text)):
            var digit = Int(text[index]) - 48
            if digit < 0 or digit > 9 or value > (limit - UInt64(digit)) // 10:
                raise SchemaIssue(SchemaIssueKind.integer_range)
            value = value * 10 + UInt64(digit)
        if negative:
            if value == UInt64(Int64.max) + 1:
                return Int64.min
            return -Int64(value)
        return Int64(value)

    def as_u64(self) raises SchemaIssue -> UInt64:
        if self.kind() != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.number, self.kind()
            )
        var text = self.text()
        var value = UInt64(0)
        for byte in text:
            var digit = Int(byte) - 48
            if (
                digit < 0
                or digit > 9
                or value > (UInt64.max - UInt64(digit)) // 10
            ):
                raise SchemaIssue(SchemaIssueKind.integer_range)
            value = value * 10 + UInt64(digit)
        return value

    def as_f64(self) raises SchemaIssue -> Float64:
        if self.kind() != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.number, self.kind()
            )
        var text = self.text()
        var value: Float64
        try:
            # SAFETY: number tokens are validated ASCII JSON grammar. The
            # stock converter reads a borrowed span and uses fixed scratch.
            value = Float64(StringSpan(unsafe_from_utf8=text))
        except:
            raise SchemaIssue(SchemaIssueKind.invalid_number)
        if not isfinite(value):
            raise SchemaIssue(SchemaIssueKind.integer_range)
        return value


comptime SharedPreparedJsonValue = JsonValue


@fieldwise_init
struct PreparedJsonString(Movable):
    var _value: JsonValue

    @staticmethod
    def copy_from(
        text: Span[mut=False, UInt8, _],
        parser: PreparedJsonParserPool,
        policy: ParsePolicy,
    ) raises SchemaIssue -> Self:
        from .document import admit_document

        var document = admit_document(parser, policy)
        var root = document.make(ValueKind.string, 1, text)
        return Self(document^.finish(root))

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._value.try_clone())

    def as_span(
        self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        if self._value.kind() != ValueKind.string:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.string,
                self._value.kind(),
            )
        var text = self._value.text()
        # SAFETY: this string owns its complete immutable source document.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(text.unsafe_ptr()),
            ),
            length=len(text),
        )


def _equal(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    if len(left) != len(right):
        return False
    for index in range(len(left)):
        if left[index] != right[index]:
            return False
    return True


struct _Parser[origin: ImmOrigin](Movable):
    var _input: Span[mut=False, UInt8, Self.origin]
    var _unsafe_document: Pointer[_Document, MutUnsafeUntrackedOrigin]
    var _policy: ParsePolicy
    var _position: Int
    var _stack_used: Int
    var _error_node: Int
    var _discard: Bool
    var _matching: Bool
    var _match_bytes: Span[mut=False, UInt8, MutUnsafeUntrackedOrigin]
    var _match_position: Int
    var _matched: Bool
    var _retain_members: Bool

    def __init__(
        out self,
        input: Span[mut=False, UInt8, Self.origin],
        document: Pointer[_Document, MutUnsafeUntrackedOrigin],
        policy: ParsePolicy,
    ):
        self._input = input
        self._unsafe_document = document
        self._policy = policy
        self._position = 0
        self._stack_used = 0
        self._error_node = -1
        self._discard = False
        self._matching = False
        self._match_bytes = Span[mut=False, UInt8, MutUnsafeUntrackedOrigin]()
        self._match_position = 0
        self._matched = True
        self._retain_members = False

    def _frame(self, index: Int) -> Pointer[_Frame, MutUnsafeUntrackedOrigin]:
        # SAFETY: every caller checks stack bounds before initializing/reading.
        return Pointer[_Frame, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._unsafe_document[].stack.value().address(),
        ).unsafe_offset(index)

    def _syntax(self) -> SchemaIssue:
        return SchemaIssue(SchemaIssueKind.invalid_json, self._position)

    def _space(mut self):
        while self._position < len(self._input):
            var byte = self._input[self._position]
            if (
                byte != UInt8(32)
                and byte != UInt8(9)
                and byte != UInt8(10)
                and byte != UInt8(13)
            ):
                break
            self._position += 1

    def _read(mut self) raises SchemaIssue -> UInt8:
        if self._position == len(self._input):
            raise self._syntax()
        var byte = self._input[self._position]
        self._position += 1
        return byte

    def _write(mut self, byte: UInt8) raises SchemaIssue:
        if self._matching:
            if (
                self._match_position >= len(self._match_bytes)
                or self._match_bytes[self._match_position] != byte
            ):
                self._matched = False
            self._match_position += 1
            return
        if self._discard:
            return
        try:
            self._unsafe_document[].reserve_text(
                _checked_add(self._unsafe_document[].text_len(), 1)
            )
            self._unsafe_document[].text.value().append(byte)
        except error:
            raise SchemaIssue.backing(error)

    def _write_span(
        mut self, bytes: Span[mut=False, UInt8, _]
    ) raises SchemaIssue:
        var count = len(bytes)
        if count == 0:
            return
        if self._matching:
            if self._matched:
                if count > len(self._match_bytes) - self._match_position:
                    self._matched = False
                else:
                    for index in range(count):
                        if (
                            self._match_bytes[self._match_position + index]
                            != bytes[index]
                        ):
                            self._matched = False
                            break
            self._match_position += count
            return
        if self._discard:
            return
        try:
            self._unsafe_document[].reserve_text(
                _checked_add(self._unsafe_document[].text_len(), count)
            )
            self._unsafe_document[].text.value().extend(bytes)
        except error:
            raise SchemaIssue.backing(error)

    def _hex(mut self) raises SchemaIssue -> Int:
        var result = 0
        for _ in range(4):
            var byte = Int(self._read())
            var digit = byte - 48
            if byte >= 65 and byte <= 70:
                digit = byte - 55
            elif byte >= 97 and byte <= 102:
                digit = byte - 87
            if digit < 0 or digit > 15:
                raise self._syntax()
            result = result * 16 + digit
        return result

    def _unicode(mut self, codepoint: Int) raises SchemaIssue:
        if codepoint <= 0x7F:
            self._write(UInt8(codepoint))
        elif codepoint <= 0x7FF:
            self._write(UInt8(0xC0 | (codepoint >> 6)))
            self._write(UInt8(0x80 | (codepoint & 63)))
        elif codepoint <= 0xFFFF:
            self._write(UInt8(0xE0 | (codepoint >> 12)))
            self._write(UInt8(0x80 | ((codepoint >> 6) & 63)))
            self._write(UInt8(0x80 | (codepoint & 63)))
        else:
            self._write(UInt8(0xF0 | (codepoint >> 18)))
            self._write(UInt8(0x80 | ((codepoint >> 12) & 63)))
            self._write(UInt8(0x80 | ((codepoint >> 6) & 63)))
            self._write(UInt8(0x80 | (codepoint & 63)))

    def _string(mut self) raises SchemaIssue -> Tuple[Int, Int]:
        if self._read() != UInt8(34):
            raise self._syntax()
        var wire_start = self._position
        var start = self._unsafe_document[].text_len()
        var input_len = len(self._input)
        while True:
            var run_start = self._position
            while self._position < input_len:
                var byte = self._input[self._position]
                if byte == UInt8(34) or byte == UInt8(92) or byte < UInt8(32):
                    break
                self._position += 1
            if self._position > run_start:
                self._write_span(
                    Span(
                        unsafe_ptr=self._input.unsafe_ptr().unsafe_offset(
                            run_start
                        ),
                        length=self._position - run_start,
                    )
                )
            var byte = self._read()
            if byte == UInt8(34):
                var raw = Span(
                    unsafe_ptr=self._input.unsafe_ptr().unsafe_offset(
                        wire_start
                    ),
                    length=self._position - wire_start - 1,
                )
                try:
                    _ = StringSpan(from_utf8=raw)
                except error:
                    raise SchemaIssue(
                        SchemaIssueKind.invalid_utf8,
                        wire_start + error.valid_up_to(),
                    )
                return start, self._unsafe_document[].text_len() - start
            if byte < UInt8(32):
                raise self._syntax()
            var escaped = self._read()
            if (
                escaped == UInt8(34)
                or escaped == UInt8(92)
                or escaped == UInt8(47)
            ):
                self._write(escaped)
            elif escaped == UInt8(98):
                self._write(UInt8(8))
            elif escaped == UInt8(102):
                self._write(UInt8(12))
            elif escaped == UInt8(110):
                self._write(UInt8(10))
            elif escaped == UInt8(114):
                self._write(UInt8(13))
            elif escaped == UInt8(116):
                self._write(UInt8(9))
            elif escaped == UInt8(117):
                var codepoint = self._hex()
                if codepoint >= 0xD800 and codepoint <= 0xDBFF:
                    if self._read() != UInt8(92) or self._read() != UInt8(117):
                        raise self._syntax()
                    var low = self._hex()
                    if low < 0xDC00 or low > 0xDFFF:
                        raise self._syntax()
                    codepoint = (
                        0x10000 + ((codepoint - 0xD800) << 10) + low - 0xDC00
                    )
                elif codepoint >= 0xDC00 and codepoint <= 0xDFFF:
                    raise self._syntax()
                self._unicode(codepoint)
            else:
                raise self._syntax()

    def _number(mut self) raises SchemaIssue -> Tuple[Int, Int]:
        var first = self._position
        if self._input[self._position] == UInt8(45):
            self._position += 1
        if self._position == len(self._input):
            raise self._syntax()
        var digit = self._read()
        if digit == UInt8(48):
            if (
                self._position < len(self._input)
                and self._input[self._position] >= UInt8(48)
                and self._input[self._position] <= UInt8(57)
            ):
                raise self._syntax()
        elif digit >= UInt8(49) and digit <= UInt8(57):
            self._digits()
        else:
            raise self._syntax()
        if self._position < len(self._input) and self._input[
            self._position
        ] == UInt8(46):
            self._position += 1
            var begin = self._position
            self._digits()
            if begin == self._position:
                raise self._syntax()
        if self._position < len(self._input) and (
            self._input[self._position] == UInt8(101)
            or self._input[self._position] == UInt8(69)
        ):
            self._position += 1
            if self._position < len(self._input) and (
                self._input[self._position] == UInt8(43)
                or self._input[self._position] == UInt8(45)
            ):
                self._position += 1
            var begin = self._position
            self._digits()
            if begin == self._position:
                raise self._syntax()
        var start = self._unsafe_document[].text_len()
        self._write_span(
            Span(
                unsafe_ptr=self._input.unsafe_ptr().unsafe_offset(first),
                length=self._position - first,
            )
        )
        return start, self._position - first

    def _digits(mut self):
        while (
            self._position < len(self._input)
            and self._input[self._position] >= UInt8(48)
            and self._input[self._position] <= UInt8(57)
        ):
            self._position += 1

    def _literal(mut self, text: StaticString) raises SchemaIssue:
        for byte in text.as_bytes():
            if self._read() != byte:
                raise self._syntax()

    def _start(
        mut self, parent: Int, key_start: Int, key_length: Int, ordinal: Int
    ) raises SchemaIssue -> Int:
        self._space()
        if self._position == len(self._input):
            raise self._syntax()
        ref document = self._unsafe_document[]
        if document.used >= self._policy.limits.nodes:
            raise SchemaIssue(
                SchemaIssueKind.node_limit,
                self._position,
                self._policy.limits.nodes,
                document.used + 1,
            )
        try:
            document.reserve_nodes(_checked_add(document.used, 1))
        except error:
            raise SchemaIssue.backing(error)
        var index = document.used
        document.used += 1
        # SAFETY: the actual arena and logical node capacity were checked.
        var node = document._unsafe_node(index)
        node.unsafe_write(
            _Node(
                -1,
                parent,
                -1,
                -1,
                -1,
                0,
                0,
                0,
                key_start,
                key_length,
                ordinal,
                False,
            )
        )
        self._error_node = index
        var byte = self._input[self._position]
        if byte == UInt8(123) or byte == UInt8(91):
            if self._stack_used >= self._policy.limits.depth:
                raise SchemaIssue(
                    SchemaIssueKind.depth_limit,
                    self._position,
                    self._policy.limits.depth,
                    self._stack_used + 1,
                )
            try:
                document.reserve_stack(
                    _checked_add(self._stack_used, 1), self._stack_used
                )
            except error:
                raise SchemaIssue.backing(error)
            node[].kind = (
                ValueKind.object if byte == UInt8(123) else ValueKind.array
            )
            self._position += 1
            self._frame(self._stack_used).unsafe_write(_Frame(index, 0, 0))
            self._stack_used += 1
            return -1
        if byte == UInt8(34):
            node[].kind = ValueKind.string
            node[].start, node[].length = self._string()
        elif byte == UInt8(116):
            self._literal("true")
            node[].kind = ValueKind.boolean
            node[].boolean = True
        elif byte == UInt8(102):
            self._literal("false")
            node[].kind = ValueKind.boolean
        elif byte == UInt8(110):
            self._literal("null")
            node[].kind = ValueKind.null
        elif byte == UInt8(45) or (byte >= UInt8(48) and byte <= UInt8(57)):
            node[].kind = ValueKind.number
            node[].start, node[].length = self._number()
        else:
            raise self._syntax()
        return index

    def _attach(
        mut self, frame: Pointer[_Frame, MutUnsafeUntrackedOrigin], value: Int
    ) raises SchemaIssue:
        from .ast import _compare

        ref document = self._unsafe_document[]
        var parent = document._unsafe_node(frame[].node)
        var child = document._unsafe_node(value)
        frame[].count += 1
        if frame[].count > self._policy.limits.collection:
            raise SchemaIssue(
                SchemaIssueKind.collection_limit,
                self._position,
                self._policy.limits.collection,
                frame[].count,
            )
        if parent[].kind == ValueKind.object and not self._retain_members:
            var previous = -1
            var cursor = parent[].first
            while cursor >= 0:
                var old = document._unsafe_node(cursor)
                if _equal(
                    document.text_span(old[].key_start, old[].key_length),
                    document.text_span(child[].key_start, child[].key_length),
                ):
                    if self._policy.duplicate_fields.code == 0:
                        raise SchemaIssue(
                            SchemaIssueKind.duplicate_field, self._position
                        )
                    if self._policy.duplicate_fields.code == 2:
                        child[].next = old[].next
                        if previous < 0:
                            parent[].first = value
                        else:
                            document._unsafe_node(previous)[].next = value
                        if old[].next < 0:
                            parent[].last = value
                    frame[].phase = 1
                    return
                previous = cursor
                cursor = old[].next
            if document._growing:
                previous = -1
                cursor = parent[].first
                while cursor >= 0:
                    var old = document._unsafe_node(cursor)
                    if (
                        _compare(
                            document.text_span(
                                old[].key_start, old[].key_length
                            ),
                            document.text_span(
                                child[].key_start, child[].key_length
                            ),
                        )
                        > 0
                    ):
                        break
                    previous = cursor
                    cursor = old[].next
                child[].next = cursor
                if previous < 0:
                    parent[].first = value
                else:
                    document._unsafe_node(previous)[].next = value
                if cursor < 0:
                    parent[].last = value
                parent[].count += 1
                frame[].phase = 1
                return
        if parent[].last >= 0:
            document._unsafe_node(parent[].last)[].next = value
        else:
            parent[].first = value
        parent[].last = value
        parent[].count += 1
        frame[].phase = 1

    def parse(mut self) raises SchemaIssue -> Int:
        if len(self._input) > self._policy.limits.bytes:
            raise SchemaIssue(
                SchemaIssueKind.byte_limit,
                0,
                self._policy.limits.bytes,
                len(self._input),
            )
        _validate_utf8(self._input)
        var completed = self._start(-1, -1, 0, 0)
        while True:
            if completed >= 0:
                if self._stack_used == 0:
                    self._space()
                    if self._position != len(self._input):
                        raise self._syntax()
                    return completed
                self._attach(self._frame(self._stack_used - 1), completed)
                completed = -1
                continue
            var frame = self._frame(self._stack_used - 1)
            var node = self._unsafe_document[]._unsafe_node(frame[].node)
            self._space()
            if self._position == len(self._input):
                raise self._syntax()
            var byte = self._input[self._position]
            var closer = UInt8(93) if node[].kind == ValueKind.array else UInt8(
                125
            )
            if frame[].phase == 1:
                if byte == closer:
                    self._position += 1
                    completed = frame[].node
                    self._stack_used -= 1
                elif byte == UInt8(44):
                    self._position += 1
                    frame[].phase = 2
                else:
                    raise self._syntax()
                continue
            if byte == closer and frame[].phase == 0:
                self._position += 1
                completed = frame[].node
                self._stack_used -= 1
                continue
            var key_start = -1
            var key_length = 0
            if node[].kind == ValueKind.object:
                key_start, key_length = self._string()
                self._space()
                if self._read() != UInt8(58):
                    raise self._syntax()
            completed = self._start(
                frame[].node, key_start, key_length, frame[].count
            )

    def match_string(
        mut self, expected: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        self._matching = True
        self._matched = True
        self._match_position = 0
        self._match_bytes = Span(
            unsafe_ptr=Pointer[UInt8, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(expected.unsafe_ptr())
            ),
            length=len(expected),
        )
        try:
            _ = self._string()
        except issue:
            self._matching = False
            self._match_bytes = Span[mut=False, UInt8, MutUnsafeUntrackedOrigin]()
            raise issue^
        self._matching = False
        self._match_bytes = Span[mut=False, UInt8, MutUnsafeUntrackedOrigin]()
        _ = expected
        return self._matched and self._match_position == len(expected)

    def skip_value(mut self, absolute_depth: Int = 1) raises SchemaIssue:
        """Validate ignored wire bytes using the existing container scratch only.
        """
        var base = self._stack_used
        var discard = self._discard
        self._discard = True
        try:
            self._skip_value(absolute_depth, base)
        except issue:
            self._discard = discard
            self._stack_used = base
            raise issue^
        self._discard = discard
        self._stack_used = base

    def _skip_value(mut self, depth: Int, base: Int) raises SchemaIssue:
        while True:
            self._space()
            if self._position >= len(self._input):
                raise self._syntax()
            var head = self._input[self._position]
            if self._stack_used > base:
                var frame = self._frame(self._stack_used - 1)
                var close = UInt8(
                    125
                ) if frame[].node == ValueKind.object else UInt8(93)
                if head == close and frame[].phase != 1:
                    self._position += 1
                    self._stack_used -= 1
                    if self._stack_used == base:
                        return
                    continue
                if frame[].phase == 2:
                    if self._read() != UInt8(44):
                        raise self._syntax()
                    frame[].phase = 1
                    continue
                if frame[].node == ValueKind.object:
                    _ = self._string()
                    self._space()
                    if self._read() != UInt8(58):
                        raise self._syntax()
                    self._space()
                    if self._position >= len(self._input):
                        raise self._syntax()
                    head = self._input[self._position]
                frame[].phase = 2
            if depth > self._policy.limits.depth - (self._stack_used - base):
                raise SchemaIssue(SchemaIssueKind.depth_limit)
            if head == UInt8(91) or head == UInt8(123):
                try:
                    self._unsafe_document[].reserve_stack(
                        _checked_add(self._stack_used, 1), self._stack_used
                    )
                except error:
                    raise SchemaIssue.backing(error)
                self._frame(self._stack_used).unsafe_write(
                    _Frame(
                        ValueKind.object if head
                        == UInt8(123) else ValueKind.array,
                        0,
                        0,
                    )
                )
                self._stack_used += 1
                self._position += 1
            else:
                if head == UInt8(34):
                    _ = self._string()
                elif head == UInt8(110):
                    self._literal("null")
                elif head == UInt8(116):
                    self._literal("true")
                elif head == UInt8(102):
                    self._literal("false")
                elif head == UInt8(45) or (
                    head >= UInt8(48) and head <= UInt8(57)
                ):
                    _ = self._number()
                else:
                    raise self._syntax()
                if self._stack_used == base:
                    return

    def _path_byte[
        Output: JsonOutput
    ](mut self, mut output: Output, byte: UInt8) raises SchemaIssue:
        try:
            output.append(byte)
        except error:
            raise SchemaIssue.backing(error)

    def write_path[
        Output: JsonOutput
    ](mut self, mut output: Output) raises SchemaIssue:
        if self._error_node < 0:
            return
        # Reuse the admitted parser stack for the reverse parent path.
        var count = 0
        var cursor = self._error_node
        while cursor >= 0:
            var node = self._unsafe_document[].read(cursor)
            if node.parent < 0:
                break
            if count >= self._unsafe_document[].stack_capacity():
                raise SchemaIssue.backing(MemoryError(MemoryError.NoSlot))
            self._frame(count).unsafe_write(_Frame(cursor, 0, 0))
            count += 1
            cursor = node.parent
        while count > 0:
            count -= 1
            var node = self._unsafe_document[].read(self._frame(count)[].node)
            self._path_byte(output, UInt8(47))
            if node.key_start >= 0:
                for byte in self._unsafe_document[].text_span(
                    node.key_start, node.key_length
                ):
                    if byte == UInt8(126):
                        self._path_byte(output, UInt8(126))
                        self._path_byte(output, UInt8(48))
                    elif byte == UInt8(47):
                        self._path_byte(output, UInt8(126))
                        self._path_byte(output, UInt8(49))
                    else:
                        self._path_byte(output, byte)
            else:
                var digits = Array[UInt8, 20](fill=0)
                var used = 0
                var value = node.ordinal
                while True:
                    digits[used] = UInt8(48 + value % 10)
                    used += 1
                    value //= 10
                    if value == 0:
                        break
                while used > 0:
                    used -= 1
                    self._path_byte(output, digits[used])


def _validate_utf8(bytes: Span[mut=False, UInt8, _]) raises SchemaIssue:
    try:
        _ = StringSpan(from_utf8=bytes)
    except error:
        raise SchemaIssue(SchemaIssueKind.invalid_utf8, error.valid_up_to())


struct JsonParser(Movable):
    """Ordinary documents grow from the exact supplied regional authority."""

    var _memory: PreparedMemory

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self._memory = memory.try_clone()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._memory)

    def parse(
        self, input: Span[mut=False, UInt8, _], policy: ParsePolicy
    ) raises SchemaIssue -> JsonValue:
        return self._parse(input, policy)

    def parse_unconfigured(
        self, input: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> JsonValue:
        return self._parse(input, None)

    def _parse(
        self, input: Span[mut=False, UInt8, _], selected: Optional[ParsePolicy]
    ) raises SchemaIssue -> JsonValue:
        from .context import (
            ParseLimits,
            SchemaErrorMode,
            UnknownFields,
            DuplicateFields,
        )

        var policy = ParsePolicy(
            ParseLimits(Int.max, Int.max, Int.max, Int.max, Int.max),
            SchemaErrorMode.first(),
            UnknownFields.ignore(),
            DuplicateFields.keep_last(),
        )
        if selected:
            policy = selected.value()
        var publication: Reservation[_DocumentLease]
        var document: SlotLease[_Document]
        var writer: Optional[JsonWriter] = None
        try:
            publication = self._memory.reserve[_DocumentLease]()
            document = self._memory.reserve[_Document]().initialize(
                _Document.growing(self._memory)
            )
        except error:
            raise SchemaIssue.backing(error)
        if selected:
            writer = JsonWriter.new(
                JsonWriterPolicy(policy.limits.bytes, policy.limits.depth),
                self._memory,
            )
            writer.value()._counting = True
            writer.value()._serde = True
        var parser = _Parser(
            input,
            Pointer[_Document, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=document.value()))
            ),
            policy,
        )
        var root: Int
        try:
            root = parser.parse()
        except issue:
            try:
                issue._ordinary_encoded_path = _ordinary_json_path(
                    parser, self._memory
                )
            except detail:
                if not issue.memory:
                    _ = parser^
                    raise detail^
            _ = parser^
            raise issue^
        _ = parser^
        var value = JsonValue(
            unsafe_owner=publication
            ^.initialize(_DocumentLease(None, document^)).share(),
            index=root,
        )
        if writer:
            writer.value().tree(value)
            if not writer.value()._complete():
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return value^


def _ordinary_json_path[
    origin: ImmOrigin
](
    mut parser: _Parser[origin], memory: PreparedMemory
) raises SchemaIssue -> SharedSlot[EncodingBytes]:
    var path: EncodingBytes
    try:
        path = EncodingBytes(memory)
    except error:
        raise SchemaIssue.backing(error)
    parser.write_path(path)
    try:
        return memory.reserve[EncodingBytes]().initialize(path^).share()
    except error:
        raise SchemaIssue.backing(error)
