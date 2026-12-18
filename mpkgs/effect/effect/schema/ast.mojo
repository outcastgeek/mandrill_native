"""Immutable prepared representation trees, weak recursion and shared preparation."""
from .json import JsonValue, _equal
from .context import ParseLimits, UnknownFields
from .issue import SchemaIssue, SchemaIssueKind
from ..encoding.bytes import SharedPreparedBytes
from .ast_text import SchemaText
from ..memory.storage import PreparedMemory, SharedSlot, WeakSlot, MemoryError
from ..memory.buffer import PreparedValues
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from std.collections.string import StringSpan
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.atomic import Atomic
from std.sys import size_of


trait HasSchemaAst(Deinitable, Movable):
    def ast(ref self) -> ref[self] SchemaAst:
        ...


enum PrimitiveShape(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    case any
    case null
    case boolean
    case string
    case integer
    case number
    case binary

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


enum ShapeKind(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    case opaque
    case primitive
    case literal
    case sequence
    case tuple
    case object
    case sum
    case reference
    case checked
    case integer_range
    case unsigned_range
    case string_length
    case string_pattern
    case encoded_view

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def is_wrapper(self) -> Bool:
        match self:
            case .checked | .integer_range | .unsigned_range:
                return True
            case .string_length | .string_pattern | .encoded_view:
                return True
            case .opaque | .primitive | .literal | .sequence:
                return False
            case .tuple | .object | .sum | .reference:
                return False


enum StringLengthUnit(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    case unicode_scalars
    case utf8_bytes
    case graphemes

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct SchemaReference(Movable, UnsafeAuditedCapture):
    var _name: SchemaText
    var _unsafe_target: WeakSlot[_AstNode]
    var _unsafe_phase: SharedSlot[Atomic[Int64]]
    var _controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the weak header has exact _AstNode provenance; no application
        # payload is hidden in this closed representation. Name is an owner.
        require_owned_capture[SchemaText]()
        require_owned_capture[PreparedMemory]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._name.try_clone(),
            self._unsafe_target.try_clone(),
            self._unsafe_phase.try_clone(),
            self._controls.try_clone(),
        )

    def name(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self._name.as_span()
        # SAFETY: the retained name owns this immutable range.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def resolve(self) raises MemoryError -> Optional[SchemaAst]:
        # The phase cell stays at a stable address while the unpublished shape
        # is initialized. Stock sequentially consistent publication prevents a
        # concurrent resolver from reading partially committed shape storage.
        if self._unsafe_phase.value().load() == 0:
            return None
        var target = self._unsafe_target.upgrade()
        if not target:
            return None
        # Resolving shares the shape, but starts empty annotations and a fresh
        # preparation-cache identity, as in the Rust reference.
        return SchemaAst(
            target.take(),
            None,
            self._controls.reserve[_AstPreparation]()
            .initialize(_AstPreparation())
            .share(),
        )


@fieldwise_init
struct SchemaProperty(Movable):
    var _name: Optional[SchemaText]
    var _schema: SchemaAst
    var _required: Bool
    var _default: Optional[JsonValue]

    @staticmethod
    def named(
        var name: SchemaText,
        var schema: SchemaAst,
        required: Bool,
        var pure_default: Optional[JsonValue],
    ) raises SchemaIssue -> Self:
        _name_check(name)
        return Self(name^, schema^, required, pure_default^)

    @staticmethod
    def child(var schema: SchemaAst) -> Self:
        return Self(None, schema^, False, None)

    def try_clone(self) raises MemoryError -> Self:
        var name: Optional[SchemaText] = None
        var value: Optional[JsonValue] = None
        if case .some(ref item) = self._name:
            name = item.try_clone()
        if case .some(ref item) = self._default:
            value = item.try_clone()
        return Self(name^, self._schema.try_clone(), self._required, value^)

    def name(
        self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        guard case .some(ref name) = self._name else:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var bytes = name.as_span()
        # SAFETY: this property retains the name for the view's origin.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def schema(ref self) -> ref[self] SchemaAst:
        return self._schema

    def required(self) -> Bool:
        return self._required

    def pure_default(ref self) -> ref[self] Optional[JsonValue]:
        return self._default


@fieldwise_init
struct Annotation(Movable):
    var name: SchemaText
    var value: SchemaText

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.name.try_clone(), self.value.try_clone())


struct _AstPreparation(Movable):
    var cache_lock: BlockingSpinLock
    var cached_nodes: Int
    var cached_depth: Int

    def __init__(out self):
        self.cache_lock = BlockingSpinLock()
        self.cached_nodes = 0
        self.cached_depth = 0


struct _AstNode(Movable, UnsafeAuditedCapture):
    var kind: ShapeKind
    var primitive: PrimitiveShape
    var children: Optional[PreparedValues[SchemaProperty]]
    var literal: Optional[JsonValue]
    var name: Optional[SchemaText]
    var reference: Optional[SchemaReference]
    var maximum: Optional[Int]
    var unknown_fields: UnknownFields
    var minimum_i64: Int64
    var maximum_i64: Int64
    var minimum_u64: UInt64
    var maximum_u64: UInt64
    var minimum_length: Int
    var maximum_length: Int
    var length_unit: StringLengthUnit
    var pattern_kind: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: all recursive edges are closed typed SchemaAst/WeakSlot links.
        # Their constructors install only owned framework metadata. Audit the
        # two external representation payload carriers once, avoiding recursion.
        require_owned_capture[JsonValue]()
        require_owned_capture[SchemaText]()

    def __init__(out self, kind: ShapeKind):
        self.kind = kind
        self.primitive = PrimitiveShape.any
        self.children = None
        self.literal = None
        self.name = None
        self.reference = None
        self.maximum = None
        self.unknown_fields = UnknownFields.ignore()
        self.minimum_i64 = 0
        self.maximum_i64 = 0
        self.minimum_u64 = 0
        self.maximum_u64 = 0
        self.minimum_length = 0
        self.maximum_length = 0
        self.length_unit = StringLengthUnit.unicode_scalars
        self.pattern_kind = 0


@fieldwise_init
struct SchemaShape(Movable):
    var _unsafe_definition: _AstNode

    def into_node(deinit self) -> _AstNode:
        return self._unsafe_definition^

    @staticmethod
    def opaque() -> Self:
        return Self(_AstNode(ShapeKind.opaque))

    @staticmethod
    def primitive(kind: PrimitiveShape) -> Self:
        var node = _AstNode(ShapeKind.primitive)
        node.primitive = kind
        return Self(node^)

    @staticmethod
    def literal(value: JsonValue) raises SchemaIssue -> Self:
        var node = _AstNode(ShapeKind.literal)
        try:
            node.literal = value.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        return Self(node^)

    @staticmethod
    def sequence(
        var element: SchemaAst, maximum: Optional[Int], memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        if maximum and maximum.value() <= 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var node = _AstNode(ShapeKind.sequence)
        node.maximum = maximum
        try:
            var children = PreparedValues[SchemaProperty](memory, 1)
            children.append(SchemaProperty.child(element^))
            node.children = children^
        except error:
            raise SchemaIssue.backing(error)
        return Self(node^)

    @staticmethod
    def tuple(var children: PreparedValues[SchemaProperty]) -> Self:
        var node = _AstNode(ShapeKind.tuple)
        node.children = children^
        return Self(node^)

    @staticmethod
    def sum(var children: PreparedValues[SchemaProperty]) -> Self:
        var node = _AstNode(ShapeKind.sum)
        node.children = children^
        return Self(node^)

    @staticmethod
    def object(
        var properties: PreparedValues[SchemaProperty],
        unknown_fields: UnknownFields,
    ) raises SchemaIssue -> Self:
        var items = properties.as_span()
        for index in range(len(items)):
            var name = items[index].name()
            for previous in range(index):
                if _equal(name, items[previous].name()):
                    raise SchemaIssue(SchemaIssueKind.duplicate_field)
        var node = _AstNode(ShapeKind.object)
        node.children = properties^
        node.unknown_fields = unknown_fields
        return Self(node^)

    @staticmethod
    def reference(var target: SchemaReference) -> Self:
        var node = _AstNode(ShapeKind.reference)
        node.reference = target^
        return Self(node^)

    @staticmethod
    def _wrapper(
        kind: ShapeKind, var source: SchemaAst, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        if not kind.is_wrapper():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var node = _AstNode(kind)
        try:
            var children = PreparedValues[SchemaProperty](memory, 1)
            children.append(SchemaProperty.child(source^))
            node.children = children^
        except error:
            raise SchemaIssue.backing(error)
        return Self(node^)

    @staticmethod
    def checked(
        var source: SchemaAst,
        var name: SchemaText,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        _text_check(name)
        var shape = Self._wrapper(ShapeKind.checked, source^, memory)
        shape._unsafe_definition.name = name^
        return shape^

    @staticmethod
    def checked_named(
        var source: SchemaAst, name: StringSpan, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        var retained: SchemaText
        try:
            retained = SchemaText.from_text(name, memory)
        except error:
            raise SchemaIssue.backing(error)
        return Self.checked(source^, retained^, memory)

    @staticmethod
    def integer_range(
        var source: SchemaAst,
        minimum: Int64,
        maximum: Int64,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        var shape = Self._wrapper(ShapeKind.integer_range, source^, memory)
        shape._unsafe_definition.minimum_i64 = minimum
        shape._unsafe_definition.maximum_i64 = maximum
        return shape^

    @staticmethod
    def unsigned_range(
        var source: SchemaAst,
        minimum: UInt64,
        maximum: UInt64,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        var shape = Self._wrapper(ShapeKind.unsigned_range, source^, memory)
        shape._unsafe_definition.minimum_u64 = minimum
        shape._unsafe_definition.maximum_u64 = maximum
        return shape^

    @staticmethod
    def string_length(
        var source: SchemaAst,
        minimum: Int,
        maximum: Int,
        unit: StringLengthUnit,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        if minimum < 0 or maximum < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var shape = Self._wrapper(ShapeKind.string_length, source^, memory)
        shape._unsafe_definition.minimum_length = minimum
        shape._unsafe_definition.maximum_length = maximum
        shape._unsafe_definition.length_unit = unit
        return shape^

    @staticmethod
    def string_pattern(
        var source: SchemaAst,
        var pattern: StringPattern,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        var shape = Self._wrapper(ShapeKind.string_pattern, source^, memory)
        var kind, text = pattern^.into_parts()
        shape._unsafe_definition.pattern_kind = kind
        shape._unsafe_definition.name = text^
        return shape^

    @staticmethod
    def encoded_view(
        var source: SchemaAst, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        return Self._wrapper(ShapeKind.encoded_view, source^, memory)


@fieldwise_init
struct SchemaAst(Movable, UnsafeAuditedCapture):
    var _unsafe_shape: SharedSlot[_AstNode]
    var _annotations: Optional[SharedSlot[PreparedValues[Annotation]]]
    var _preparation: SharedSlot[_AstPreparation]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _AstNode.audit_capture()

    @staticmethod
    def slot_bytes() -> Int:
        return max(size_of[_AstNode](), size_of[_AstPreparation]())

    @staticmethod
    def new(
        var shape: SchemaShape, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        try:
            return Self(
                memory.reserve[_AstNode]()
                .initialize(shape^.into_node())
                .share(),
                None,
                memory.reserve[_AstPreparation]()
                .initialize(_AstPreparation())
                .share(),
            )
        except error:
            raise SchemaIssue.backing(error)

    @staticmethod
    def primitive(
        kind: PrimitiveShape, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        return Self.new(SchemaShape.primitive(kind), memory)

    @staticmethod
    def opaque(memory: PreparedMemory) raises SchemaIssue -> Self:
        return Self.new(SchemaShape.opaque(), memory)

    @staticmethod
    def object(
        var fields: PreparedValues[SchemaProperty],
        unknown_fields: UnknownFields,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        return Self.new(SchemaShape.object(fields^, unknown_fields), memory)

    @staticmethod
    def recursive[
        F: def(var SchemaReference) raises SchemaIssue -> SchemaShape
    ](
        var name: SchemaText,
        build: F,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        _name_check(name)
        var root: SharedSlot[_AstNode]
        var phase: SharedSlot[Atomic[Int64]]
        var reference: SchemaReference
        try:
            var node = _AstNode(ShapeKind.opaque)
            root = memory.reserve[_AstNode]().initialize(node^).share()
            phase = (
                memory.reserve[Atomic[Int64]]()
                .initialize(Atomic(Int64(0)))
                .share()
            )
            reference = SchemaReference(
                name^, root.downgrade(), phase.try_clone(), memory.try_clone()
            )
        except error:
            raise SchemaIssue.backing(error)
        var shape = build(reference^)
        # SAFETY: phase=0 prevents safe upgrades during construction; root
        # is the sole strong owner. Typed storage and destructor remain _AstNode.
        var pointer = root._unsafe_mut_pointer()
        var previous = pointer.unsafe_take_pointee()
        pointer.unsafe_write(shape^.into_node())
        phase._unsafe_mut_pointer()[].store(1)
        _ = previous^
        _ = phase^
        try:
            return Self(
                root^,
                None,
                memory.reserve[_AstPreparation]()
                .initialize(_AstPreparation())
                .share(),
            )
        except error:
            raise SchemaIssue.backing(error)

    def try_clone(self) raises MemoryError -> Self:
        var annotations: Optional[SharedSlot[PreparedValues[Annotation]]] = None
        if case .some(ref values) = self._annotations:
            annotations = values.try_clone()
        return Self(
            self._unsafe_shape.try_clone(),
            annotations^,
            self._preparation.try_clone(),
        )

    def derive(
        self, var shape: SchemaShape, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        """New shape/preparation identity with the same immutable annotations.
        """
        var result = Self.new(shape^, memory)
        try:
            if case .some(ref values) = self._annotations:
                result._annotations = values.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        return result^

    def annotation_count(self) -> Int:
        if case .some(ref values) = self._annotations:
            return len(values.value())
        return 0

    def discriminant(self) raises MemoryError -> Optional[SchemaText]:
        return self.annotation("discriminant".as_bytes())

    def annotation(
        self, name: Span[mut=False, UInt8, _]
    ) raises MemoryError -> Optional[SchemaText]:
        if case .some(ref values) = self._annotations:
            var items = values.value().as_span()
            for index in range(len(items)):
                if _equal(items[index].name.as_span(), name):
                    return items[index].value.try_clone()
        return None

    def annotation_at(self, index: Int) raises MemoryError -> Annotation:
        if case .some(ref values) = self._annotations:
            return values.value().get(index).try_clone()
        raise MemoryError(MemoryError.InvalidRange)

    def annotate(
        self,
        var name: SchemaText,
        var value: SchemaText,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        """Transactional sorted snapshot; replacement retains the shape/cache.
        """
        _name_check(name)
        try:
            _ = StringSpan(from_utf8=value.as_span())
        except:
            raise SchemaIssue(SchemaIssueKind.invalid_utf8)
        try:
            var count = self.annotation_count()
            var insertion = count
            var replace = False
            for index in range(count):
                var item = self.annotation_at(index)
                var comparison = _compare(item.name.as_span(), name.as_span())
                if comparison >= 0:
                    insertion = index
                    replace = comparison == 0
                    break
            var reservation = memory.reserve[PreparedValues[Annotation]]()
            var entries = PreparedValues[Annotation](
                memory, count + Int(not replace)
            )
            for index in range(insertion):
                entries.append(self.annotation_at(index))
            entries.append(Annotation(name^, value^))
            for index in range(insertion + Int(replace), count):
                entries.append(self.annotation_at(index))
            var annotations = reservation^.initialize(entries^).share()
            return Self(
                self._unsafe_shape.try_clone(),
                annotations^,
                self._preparation.try_clone(),
            )
        except error:
            raise SchemaIssue.backing(error)

    def annotate_named(
        self, name: StringSpan, value: StringSpan, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        var retained_name: SchemaText
        var retained_value: SchemaText
        try:
            retained_name = SchemaText.from_text(name, memory)
            retained_value = SchemaText.from_text(value, memory)
        except error:
            raise SchemaIssue.backing(error)
        return self.annotate(retained_name^, retained_value^, memory)

    def identity(self) -> Int:
        # SAFETY: this checked owner retains the shape's stable live address.
        return Int(self._unsafe_shape._unsafe_mut_pointer())

    def kind(self) -> ShapeKind:
        return self._unsafe_shape.value().kind

    def primitive_kind(self) -> PrimitiveShape:
        return self._unsafe_shape.value().primitive

    def child_count(self) -> Int:
        if case .some(ref children) = self._unsafe_shape.value().children:
            return len(children)
        return 0

    def child(self, index: Int) raises SchemaIssue -> Self:
        guard case .some(
            ref children
        ) = self._unsafe_shape.value().children else:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        try:
            return children.get(index).schema().try_clone()
        except error:
            raise SchemaIssue.backing(error)

    def reference(self) raises SchemaIssue -> SchemaReference:
        guard case .some(
            ref target
        ) = self._unsafe_shape.value().reference else:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        try:
            return target.try_clone()
        except error:
            raise SchemaIssue.backing(error)

    def prepare(
        self, limits: ParseLimits, scratch: PreparedMemory
    ) raises SchemaIssue:
        var owner: SharedSlot[_AstPreparation]
        try:
            owner = self._preparation.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        # SAFETY: the explicit owner anchor follows the scoped cache gate.
        var node = owner._unsafe_mut_pointer()
        try:
            with BlockingScopedLock(node[].cache_lock):
                if node[].cached_nodes != 0:
                    _within(node[].cached_nodes, node[].cached_depth, limits)
                else:
                    var counts = _prepare(self, limits, scratch)
                    node[].cached_nodes = counts[0]
                    node[].cached_depth = counts[1]
        except issue:
            _ = owner^
            raise issue^
        _ = owner^


def _name_check(name: SchemaText) raises SchemaIssue:
    if len(name) == 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    _text_check(name)


def _text_check(name: SchemaText) raises SchemaIssue:
    try:
        _ = StringSpan(from_utf8=name.as_span())
    except:
        raise SchemaIssue(SchemaIssueKind.invalid_utf8)


def _compare(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Int:
    for index in range(min(len(left), len(right))):
        if left[index] < right[index]:
            return -1
        if left[index] > right[index]:
            return 1
    return Int(len(left) > len(right)) - Int(len(left) < len(right))


def _within(nodes: Int, depth: Int, limits: ParseLimits) raises SchemaIssue:
    if nodes > limits.nodes:
        raise SchemaIssue(SchemaIssueKind.node_limit, 0, limits.nodes, nodes)
    if depth > limits.depth:
        raise SchemaIssue(SchemaIssueKind.depth_limit, 0, limits.depth, depth)


@fieldwise_init
struct _PrepareFrame(Movable):
    var schema: SchemaAst
    var entered: Bool
    var next: Int


def _prepare(
    root: SchemaAst, limits: ParseLimits, scratch: PreparedMemory
) raises SchemaIssue -> Tuple[Int, Int]:
    var stack: PreparedValues[_PrepareFrame]
    try:
        stack = PreparedValues[_PrepareFrame](scratch, limits.depth)
        stack.append(_PrepareFrame(root.try_clone(), False, 0))
    except error:
        raise SchemaIssue.backing(error)
    var nodes = 0
    var depth = 0
    while len(stack) != 0:
        var popped = stack.pop()
        var frame = popped.take()
        if not frame.entered:
            nodes += 1
            var current_depth = len(stack) + 1
            _within(nodes, current_depth, limits)
            depth = max(depth, current_depth)
            var cycle = False
            var active = stack.as_span()
            for index in range(len(active)):
                if active[index].schema.identity() == frame.schema.identity():
                    cycle = True
                    break
            if cycle:
                continue
            ref definition = frame.schema._unsafe_shape.value()
            if (
                (
                    definition.kind == ShapeKind.checked
                    and (
                        not definition.name or len(definition.name.value()) == 0
                    )
                )
                or (
                    definition.kind == ShapeKind.integer_range
                    and definition.minimum_i64 > definition.maximum_i64
                )
                or (
                    definition.kind == ShapeKind.unsigned_range
                    and definition.minimum_u64 > definition.maximum_u64
                )
                or (
                    definition.kind == ShapeKind.string_length
                    and definition.minimum_length > definition.maximum_length
                )
            ):
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            frame.entered = True
        var count = frame.schema.child_count()
        if frame.schema.kind() == ShapeKind.reference:
            count = 1
        if frame.next >= count:
            continue
        # Match source ordering: a new occurrence charges nodes/depth before
        # a recursive back-edge is suppressed, with no hidden traversal cap.
        var child: SchemaAst
        if frame.schema.kind() == ShapeKind.reference:
            var target = frame.schema.reference()
            var resolved: Optional[SchemaAst]
            try:
                resolved = target.resolve()
            except error:
                raise SchemaIssue.backing(error)
            if not resolved:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            child = resolved.take()
        else:
            child = frame.schema.child(frame.next)
        _within(nodes + 1, len(stack) + 2, limits)
        frame.next += 1
        try:
            stack.append(frame^)
            stack.append(_PrepareFrame(child^, False, 0))
        except error:
            raise SchemaIssue.backing(error)
    return nodes, depth


struct StringPattern(Movable):
    var kind: Int
    var text: SchemaText

    def __init__(out self, kind: Int, var text: SchemaText) raises SchemaIssue:
        if kind < 0 or kind > 3:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        try:
            _ = StringSpan(from_utf8=text.as_span())
        except:
            raise SchemaIssue(SchemaIssueKind.invalid_utf8)
        self.kind = kind
        self.text = text^

    def try_clone(self) raises SchemaIssue -> Self:
        var text: SchemaText
        try:
            text = self.text.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        return Self(self.kind, text^)

    def into_parts(deinit self) -> Tuple[Int, SchemaText]:
        return self.kind, self.text^

    def matches(self, text: Span[mut=False, UInt8, _]) -> Bool:
        var pattern = self.text.as_span()
        if len(pattern) > len(text):
            return False
        if self.kind == 0:
            return _equal(pattern, text[: len(pattern)])
        if self.kind == 2:
            return _equal(pattern, text[len(text) - len(pattern) :])
        if self.kind == 3:
            return _equal(pattern, text)
        for start in range(len(text) - len(pattern) + 1):
            if _equal(pattern, text[start : start + len(pattern)]):
                return True
        return False
