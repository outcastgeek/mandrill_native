"""Admitted managed JSON assembly used by schema-binary decoding."""
from .json import (
    PreparedJsonParserPool,
    JsonValue,
    PreparedJsonValue,
    PreparedJsonString,
    ValueKind,
    _Document,
    _DocumentLease,
    _Node,
    _Parser,
    _equal,
)
from .context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from .issue import SchemaIssue, SchemaIssueKind, SchemaResource
from .ast import _compare
from ..memory.storage import (
    PreparedMemory,
    Reservation,
    PoolLease,
    MemoryError,
    _checked_add,
)
from std.collections.string import StringSpan
from std.sys import size_of
from .collections.object_representation import PreparedObjectNames
from .validation_pool import PreparedJsonValidationPool
from .validation import check_json_limits
from .owned_writer import JsonWriter
from .writer_state import JsonWriterPolicy
from .issue_memory import PreparedIssueMemory


@fieldwise_init
struct PreparedJsonDocument(Movable):
    var _document: _DocumentLease
    var _publication: Reservation[_DocumentLease]
    var _policy: ParsePolicy
    var _bytes: Int
    var _writer: Optional[JsonWriter]

    def _charge(mut self, count: Int) raises SchemaIssue:
        if count < 0 or count > self._policy.limits.bytes - self._bytes:
            var observed = (
                Int.max if count
                > Int.max - self._bytes else count + self._bytes
            )
            raise SchemaIssue(
                SchemaIssueKind.byte_limit,
                0,
                self._policy.limits.bytes,
                observed,
            )
        self._bytes += count

    def _quote(mut self, text: Span[mut=False, UInt8, _]) raises SchemaIssue:
        self._charge(2)
        for byte in text:
            var count = 1
            if (
                byte == UInt8(34)
                or byte == UInt8(92)
                or byte == UInt8(8)
                or byte == UInt8(12)
                or byte == UInt8(10)
                or byte == UInt8(13)
                or byte == UInt8(9)
            ):
                count = 2
            elif byte < UInt8(32):
                count = 6
            self._charge(count)

    def make(
        mut self,
        kind: Int,
        depth: Int,
        text: Span[mut=False, UInt8, _],
        boolean: Bool = False,
    ) raises SchemaIssue -> Int:
        if kind < ValueKind.null or kind > ValueKind.object:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if depth > self._policy.limits.depth:
            raise SchemaIssue(
                SchemaIssueKind.depth_limit, 0, self._policy.limits.depth, depth
            )
        ref document = self._document.value()
        if document.used >= self._policy.limits.nodes:
            raise SchemaIssue(
                SchemaIssueKind.node_limit,
                0,
                self._policy.limits.nodes,
                document.used + 1,
            )
        try:
            document.reserve_nodes(_checked_add(document.used, 1))
        except error:
            raise SchemaIssue.backing(error)
        var start = len(document.text)
        if kind == ValueKind.string:
            try:
                _ = StringSpan(from_utf8=text)
            except:
                raise SchemaIssue(SchemaIssueKind.invalid_utf8)
            self._quote(text)
            try:
                document.reserve_text(
                    _checked_add(len(document.text), len(text))
                )
                document.text.extend(text)
            except error:
                raise SchemaIssue.backing(error)
        elif kind == ValueKind.number:
            try:
                document.reserve_text(
                    _checked_add(len(document.text), len(text))
                )
            except error:
                raise SchemaIssue.backing(error)
            var parser = _Parser(
                text,
                Pointer[_Document, MutUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=document))
                ),
                self._policy,
            )
            var parsed_start, parsed_length = parser._number()
            if parser._position != len(text):
                raise SchemaIssue(SchemaIssueKind.invalid_number)
            _ = parser^
            self._charge(parsed_length)
            start = parsed_start
        elif kind == ValueKind.null:
            self._charge(4)
        elif kind == ValueKind.boolean:
            self._charge(4 if boolean else 5)
        else:
            self._charge(2)
        var index = document.used
        document._unsafe_node(index).unsafe_write(
            _Node(kind, -1, -1, -1, -1, 0, start, len(text), -1, 0, 0, boolean)
        )
        # This typed retained owner use follows the immediate raw node write.
        document.used += 1
        return index

    def append(
        mut self,
        parent: Int,
        child: Int,
        name: Span[mut=False, UInt8, _],
        reserved_name: Optional[Tuple[Int, Int]] = None,
    ) raises SchemaIssue:
        ref document = self._document.value()
        var collection = document.read(parent)
        var value = document.read(child)
        if (
            collection.kind != ValueKind.array
            and collection.kind != ValueKind.object
        ) or value.parent >= 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if collection.count >= self._policy.limits.collection:
            raise SchemaIssue(
                SchemaIssueKind.collection_limit,
                0,
                self._policy.limits.collection,
                collection.count + 1,
            )
        if collection.count:
            self._charge(1)
        if collection.kind == ValueKind.object:
            try:
                _ = StringSpan(from_utf8=name)
            except:
                raise SchemaIssue(SchemaIssueKind.invalid_utf8)
            self._quote(name)
            self._charge(1)
            if reserved_name:
                var start, count = reserved_name.value()
                if (
                    start < 0
                    or count != len(name)
                    or start > len(document.text) - count
                ):
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                value.key_start = start
                value.key_length = count
            else:
                value.key_start = len(document.text)
                value.key_length = len(name)
                try:
                    document.reserve_text(
                        _checked_add(len(document.text), len(name))
                    )
                    document.text.extend(name)
                except error:
                    raise SchemaIssue.backing(error)
        value.parent = parent
        if collection.kind == ValueKind.object and document._growing:
            # Rust's ordinary JSON map has sorted keys. Managed documents
            # retain input/schema order. Relink initialized scalar records;
            # no text pointer or mutable node reference survives a growth.
            var previous = -1
            var current = collection.first
            var ordinal = 0
            while current >= 0:
                var existing = document.read(current)
                var key = document.text_span(
                    existing.key_start, existing.key_length
                )
                if _compare(key, name) > 0:
                    break
                previous = current
                current = existing.next
                ordinal += 1
            value.ordinal = ordinal
            value.next = current
            if previous >= 0:
                var previous_node = document.read(previous)
                previous_node.next = child
                document._unsafe_node(previous).unsafe_write(previous_node)
            else:
                collection.first = child
            if current < 0:
                collection.last = child
            while current >= 0:
                var existing = document.read(current)
                existing.ordinal += 1
                document._unsafe_node(current).unsafe_write(existing)
                current = existing.next
        else:
            value.ordinal = collection.count
            if collection.last >= 0:
                var previous = document.read(collection.last)
                previous.next = child
                document._unsafe_node(collection.last).unsafe_write(previous)
            else:
                collection.first = child
            collection.last = child
        collection.count += 1
        document._unsafe_node(parent).unsafe_write(collection)
        document._unsafe_node(child).unsafe_write(value)
        _ = document.used

    def find(
        self, parent: Int, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        ref document = self._document.value()
        var current = document.read(parent).first
        while current >= 0:
            var node = document.read(current)
            var key = document.text_span(node.key_start, node.key_length)
            var equal = len(key) == len(name)
            if equal:
                for index in range(len(key)):
                    if key[index] != name[index]:
                        equal = False
                        break
            if equal:
                return True
            current = node.next
        return False

    def finish(deinit self, root: Int) raises SchemaIssue -> JsonValue:
        _ = self._document.value().read(root)
        var value = JsonValue(
            unsafe_owner=self._publication^.initialize(self._document^).share(),
            index=root,
        )
        if self._writer:
            self._writer.value().tree(value)
            if not self._writer.value()._complete():
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return value^

    def parse_bytes(
        deinit self,
        input: Span[mut=False, UInt8, _],
        retain_members: Bool = False,
    ) raises SchemaIssue -> JsonValue:
        """Parse writer staging into this already admitted document generation.
        """
        self._document.value().used = 0
        self._document.value().text.clear()
        var parser = _Parser(
            input,
            Pointer[_Document, MutUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=self._document.value()))
            ),
            self._policy,
        )
        parser._retain_members = retain_members
        var root = parser.parse()
        _ = parser^
        return self^.finish(root)

    def preflight_array(
        mut self, root: Int, additional: Int = 1
    ) raises SchemaIssue:
        var node = self._document.value().read(root)
        if node.kind != ValueKind.array or additional < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if additional > self._policy.limits.collection - node.count:
            raise SchemaIssue(SchemaIssueKind.collection_limit)
        if additional > self._policy.limits.nodes - self._document.value().used:
            raise SchemaIssue(SchemaIssueKind.node_limit)
        if additional > 0 and self._policy.limits.depth < 2:
            raise SchemaIssue(SchemaIssueKind.depth_limit)
        try:
            self._document.value().reserve_nodes(
                _checked_add(self._document.value().used, additional)
            )
        except error:
            raise SchemaIssue.backing(error)

    def preflight_object(
        mut self,
        root: Int,
        name: Span[mut=False, UInt8, _],
        additional: Int = 1,
        check_duplicate: Bool = True,
    ) raises SchemaIssue:
        var node = self._document.value().read(root)
        if node.kind != ValueKind.object or additional < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if check_duplicate and self.find(root, name):
            raise SchemaIssue(SchemaIssueKind.duplicate_field)
        if additional > self._policy.limits.collection - node.count:
            raise SchemaIssue(SchemaIssueKind.collection_limit)
        if additional > self._policy.limits.nodes - self._document.value().used:
            raise SchemaIssue(SchemaIssueKind.node_limit)
        if additional > 0 and self._policy.limits.depth < 2:
            raise SchemaIssue(SchemaIssueKind.depth_limit)
        try:
            _ = StringSpan(from_utf8=name)
        except:
            raise SchemaIssue(SchemaIssueKind.invalid_utf8)
        var bytes = self._bytes
        try:
            if node.count:
                self._charge(1)
            self._quote(name)
            self._charge(2)  # Colon and the shortest possible child token.
        except issue:
            self._bytes = bytes
            raise issue^
        self._bytes = bytes
        try:
            self._document.value().reserve_nodes(
                _checked_add(self._document.value().used, additional)
            )
            self._document.value().reserve_text(
                _checked_add(len(self._document.value().text), len(name))
            )
        except error:
            raise SchemaIssue.backing(error)

    def reserve_member_name(
        mut self, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Tuple[Int, Int]:
        ref document = self._document.value()
        var start = len(document.text)
        try:
            document.reserve_text(_checked_add(start, len(name)))
            document.text.extend(name)
        except error:
            raise SchemaIssue.backing(error)
        return start, len(name)

    def preflight_names(
        mut self, root: Int, names: Span[mut=False, PreparedJsonString, _]
    ) raises SchemaIssue:
        self.preflight_names_view(root, _PreparedJsonNames(names))

    def preflight_names_view[
        N: PreparedObjectNames
    ](mut self, root: Int, names: N) raises SchemaIssue:
        if names.count() < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var node = self._document.value().read(root)
        if node.kind != ValueKind.object:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if names.count() > self._policy.limits.collection - node.count:
            raise SchemaIssue(SchemaIssueKind.collection_limit)
        if (
            names.count()
            > self._policy.limits.nodes - self._document.value().used
        ):
            raise SchemaIssue(SchemaIssueKind.node_limit)
        if names.count() > 0 and self._policy.limits.depth < 2:
            raise SchemaIssue(SchemaIssueKind.depth_limit)
        var text = len(self._document.value().text)
        var bytes = self._bytes
        try:
            for index in range(names.count()):
                var name = names.name(index)
                try:
                    _ = StringSpan(from_utf8=name)
                except:
                    raise SchemaIssue(SchemaIssueKind.invalid_utf8)
                if self.find(root, name):
                    raise SchemaIssue(SchemaIssueKind.duplicate_field)
                for previous in range(index):
                    if _equal(names.name(previous), name):
                        raise SchemaIssue(SchemaIssueKind.duplicate_field)
                if node.count or index:
                    self._charge(1)
                self._quote(name)
                self._charge(2)
                try:
                    text = _checked_add(text, len(name))
                except error:
                    raise SchemaIssue.backing(error)
        except issue:
            self._bytes = bytes
            raise issue^
        self._bytes = bytes
        try:
            self._document.value().reserve_nodes(
                _checked_add(self._document.value().used, names.count())
            )
            self._document.value().reserve_text(text)
        except error:
            raise SchemaIssue.backing(error)

    def copy_value(
        mut self, value: JsonValue, depth: Int = 1
    ) raises SchemaIssue -> Int:
        """Copy an immutable subtree using its links, with no temporary arena.
        """
        return self.copy_view(value.view(), depth)

    def copy_view(
        mut self, value: PreparedJsonValue[_], depth: Int = 1
    ) raises SchemaIssue -> Int:
        ref source = value._document[]
        var current = value._index
        var parent = -1
        var root = -1
        var level = depth
        while True:
            var node = source.read(current)
            var text = Span[mut=False, UInt8, origin_of(source)]()
            if node.kind == ValueKind.string or node.kind == ValueKind.number:
                text = source.text_span(node.start, node.length)
            var copied = self.make(node.kind, level, text, node.boolean)
            if root < 0:
                root = copied
            if parent >= 0:
                var name = Span[mut=False, UInt8, origin_of(source)]()
                if node.key_start >= 0:
                    name = source.text_span(node.key_start, node.key_length)
                self.append(parent, copied, name)
            if node.first >= 0:
                current = node.first
                parent = copied
                level += 1
                continue
            while current != value._index:
                node = source.read(current)
                if node.next >= 0:
                    current = node.next
                    break
                current = node.parent
                parent = self._document.value().read(parent).parent
                level -= 1
            else:
                return root

    def view(
        self, root: Int
    ) raises SchemaIssue -> PreparedJsonValue[origin_of(self)]:
        _ = self._document.value().read(root)
        return PreparedJsonValue(
            unsafe_document=Pointer[_Document, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self._document.value()))
            ),
            unsafe_index=root,
        )

    def merge_root(mut self, value: JsonValue) raises SchemaIssue -> Int:
        return self._merge_copy(value.view())

    def _merge_copy(
        mut self, value: PreparedJsonValue[_]
    ) raises SchemaIssue -> Int:
        var policy = self._policy
        self._policy.limits = ParseLimits(
            Int.max, Int.max, Int.max, Int.max, Int.max
        )
        var root: Int
        try:
            root = self.copy_view(value)
        except issue:
            self._policy = policy
            raise issue^
        self._policy = policy
        return root

    def merge_value(
        mut self,
        target: Int,
        value: JsonValue,
        issues: Optional[PreparedIssueMemory] = None,
    ) raises SchemaIssue:
        self.merge_view(target, value.view(), issues)

    def merge_view(
        mut self,
        target: Int,
        source: PreparedJsonValue[_],
        issues: Optional[PreparedIssueMemory] = None,
    ) raises SchemaIssue:
        from .numbers.literal import numeric_structural_equal

        if (
            self.view(target).kind() == ValueKind.object
            and source.kind() == ValueKind.object
        ):
            var next = source.first_child()
            while next:
                var child = next.take()
                var name = child.property_name()
                if not name:
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                var existing = self.view(target).get(name.value())
                if existing:
                    try:
                        self.merge_view(existing.value()._index, child, issues)
                    except issue:
                        raise self._merge_locate(
                            issue^, name.value().as_bytes(), issues
                        )
                else:
                    var copied = self._merge_copy(child)
                    var policy = self._policy
                    self._policy.limits.collection = Int.max
                    self._policy.limits.bytes = Int.max
                    try:
                        self.append(target, copied, name.value().as_bytes())
                    except issue:
                        self._policy = policy
                        raise issue^
                    self._policy = policy
                next = child.next_sibling()
            return
        if not numeric_structural_equal(self.view(target), source):
            raise SchemaIssue(SchemaIssueKind.merge_conflict)

    def _merge_locate(
        self,
        var issue: SchemaIssue,
        name: Span[mut=False, UInt8, _],
        fallback: Optional[PreparedIssueMemory],
    ) -> SchemaIssue:
        from .validation_pool import physical_cause

        try:
            if self._writer and self._writer.value()._issues:
                ref memory = self._writer.value()._issues.value()
                memory.at(issue, memory.field(name))
            elif fallback:
                fallback.value().at(issue, fallback.value().field(name))
            else:
                raise MemoryError(MemoryError.UnsupportedRunContract)
            return issue^
        except error:
            if physical_cause(issue):
                return issue^
            return SchemaIssue.backing(error)

    def finish_merge(
        deinit self, root: Int, validation: PreparedJsonValidationPool
    ) raises SchemaIssue -> JsonValue:
        var policy = self._policy
        var value = self^.finish(root)
        validation.check_parse_limits(value, policy)
        return value^

    def finish_merge_for_writer(
        deinit self, root: Int
    ) raises SchemaIssue -> JsonValue:
        self._writer = None
        return self^.finish(root)


__extension PreparedJsonParserPool:
    def admit_document(
        self, policy: ParsePolicy
    ) raises SchemaIssue -> PreparedJsonDocument:
        return _admit_document(self, policy, True)


def _admit_document(
    pool: PreparedJsonParserPool, policy: ParsePolicy, configured: Bool
) raises SchemaIssue -> PreparedJsonDocument:
    var publication: Reservation[_DocumentLease]
    var document: PoolLease[_Document]
    try:
        publication = pool._controls.reserve[_DocumentLease]()
    except error:
        raise SchemaIssue.backing(error)
    try:
        document = pool._inventory.value().documents.try_checkout()
    except error:
        if configured:
            raise SchemaIssue.limit(SchemaResource.JsonDocuments)
        raise SchemaIssue.backing(error)
    var writer: Optional[JsonWriter] = None
    if configured:
        if not pool._writers:
            raise SchemaIssue.backing(
                MemoryError(MemoryError.MissingRuntimeStorage)
            )
        try:
            writer = pool._writers.value().admit_counting(
                JsonWriterPolicy(policy.limits.bytes, policy.limits.depth)
            )
        except error:
            if error.code == MemoryError.NoSlot:
                raise SchemaIssue.limit(SchemaResource.RepresentationChecks)
            raise SchemaIssue.backing(error)
    document.value().used = 0
    document.value().text.clear()
    return PreparedJsonDocument(
        _DocumentLease(document^, None), publication^, policy, 0, writer^
    )


def admit_document(
    pool: PreparedJsonParserPool, policy: ParsePolicy
) raises SchemaIssue -> PreparedJsonDocument:
    return pool.admit_document(policy)


def growing_document(
    memory: PreparedMemory, selected: Optional[ParsePolicy] = None
) raises SchemaIssue -> PreparedJsonDocument:
    """Ordinary binary JSON assembly grows only from the selected R memory.

    BinaryLimits own the logical policy. This assembler adds no prepared JSON
    quota; actual region exhaustion remains the typed physical boundary.
    """
    var policy = ParsePolicy(
        ParseLimits(Int.max, Int.max, Int.max, Int.max, Int.max),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    if selected:
        policy = selected.value()
    var result: PreparedJsonDocument
    try:
        var publication = memory.reserve[_DocumentLease]()
        var document = memory.reserve[_Document]().initialize(
            _Document.growing(memory)
        )
        result = PreparedJsonDocument(
            _DocumentLease(None, document^), publication^, policy, 0, None
        )
    except error:
        raise SchemaIssue.backing(error)
    if selected:
        result._writer = JsonWriter.new(
            JsonWriterPolicy(policy.limits.bytes, policy.limits.depth), memory
        )
        result._writer.value()._counting = True
        result._writer.value()._serde = True
    return result^


def admit_document_unconfigured(
    pool: PreparedJsonParserPool,
) raises SchemaIssue -> PreparedJsonDocument:
    """Admit the selected physical document with no configured schema bound."""
    var policy = ParsePolicy(
        ParseLimits(Int.max, Int.max, Int.max, Int.max, Int.max),
        SchemaErrorMode.first(),
        UnknownFields.ignore(),
        DuplicateFields.keep_last(),
    )
    return _admit_document(pool, policy, False)


def locate_json_issue(
    value: JsonValue,
    index: Int,
    var issue: SchemaIssue,
    context: ParseContext,
    property_name: Bool = False,
) -> SchemaIssue:
    from .issue_memory import PreparedIssueMemory
    from .issue import IssueSegment
    from .validation_pool import physical_cause

    var memory: Optional[PreparedIssueMemory]
    try:
        memory = context.issue_memory()
    except error:
        if physical_cause(issue):
            return issue^
        return SchemaIssue.backing(error)
    ref document = value._unsafe_owner.value().value()
    var cursor = index
    var property = property_name
    try:
        while cursor != value._index or property:
            var node = document.read(cursor)
            var segment: IssueSegment
            if node.key_start >= 0:
                var name = document.text_span(node.key_start, node.key_length)
                try:
                    if memory:
                        segment = memory.value().field(name)
                    elif context._ordinary_memory:
                        segment = IssueSegment.owned_field(
                            name, context._ordinary_memory.value()
                        )
                    elif context._storage and context._storage.value().memory:
                        segment = IssueSegment.owned_field(
                            name, context._storage.value().memory.value()
                        )
                    else:
                        raise MemoryError(MemoryError.UnsupportedRunContract)
                except error:
                    if physical_cause(issue):
                        return issue^
                    return SchemaIssue.backing(error)
                if property:
                    segment.kind = 3
            else:
                segment = IssueSegment.index(node.ordinal)
            try:
                if memory:
                    memory.value().at(issue, segment^)
                elif context._ordinary_memory:
                    issue.prepend_owned(
                        segment^, context._ordinary_memory.value()
                    )
                elif context._storage and context._storage.value().memory:
                    issue.prepend_owned(
                        segment^, context._storage.value().memory.value()
                    )
                else:
                    raise MemoryError(MemoryError.UnsupportedRunContract)
            except error:
                if physical_cause(issue):
                    return issue^
                return SchemaIssue.backing(error)
            cursor = node.parent
            property = False
        return issue^
    except failure:
        if physical_cause(issue):
            return issue^
        return failure^


@fieldwise_init
struct _PreparedJsonNames[origin: ImmOrigin](PreparedObjectNames):
    var values: Span[mut=False, PreparedJsonString, Self.origin]

    def count(self) -> Int:
        return len(self.values)

    def name(
        ref self, index: Int
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        if index < 0 or index >= len(self.values):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var bytes = self.values[index].as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )


@fieldwise_init
struct PreparedJsonParseReservation(Movable):
    var _document: PreparedJsonDocument

    def parse(
        deinit self, input: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> JsonValue:
        return self._document^.parse_bytes(input)


__extension PreparedJsonParserPool:
    def reserve_parse(
        self, policy: ParsePolicy
    ) raises MemoryError -> PreparedJsonParseReservation:
        var publication = self._controls.reserve[_DocumentLease]()
        var document = self._inventory.value().documents.try_checkout()
        if not self._writers:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        var writer = self._writers.value().admit_counting(
            JsonWriterPolicy(policy.limits.bytes, policy.limits.depth)
        )
        document.value().used = 0
        document.value().text.clear()
        return PreparedJsonParseReservation(
            PreparedJsonDocument(
                _DocumentLease(document^, None),
                publication^,
                policy,
                0,
                Optional(writer^),
            )
        )
