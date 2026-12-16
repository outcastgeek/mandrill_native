"""One heterogeneous routing kernel for ordinary and prepared JSON objects."""
from std.builtin.rebind import rebind, rebind_var
from std.collections.string import StringSpan
from .object_definition import (
    ObjectConstraintDefinition,
    ObjectConstraints,
    PreparedObjectConstraints,
    DeclaredProperty,
    PatternProperty,
    PreparedPatternProperty,
    MultiplePatternPolicy,
    SelectedRoutes,
)
from .string import CheckedStringPattern
from ..codec import UnconfiguredCodec, RawPureCodec
from ..codec_parts.boxed import BoxedPureCodec
from ..ast import SchemaAst, HasSchemaAst
from ..json import (
    JsonValue,
    PreparedJsonString,
    PreparedJsonParserPool,
    ValueKind,
    _equal,
)
from ..strings import SchemaString
from ..context import ParseContext, ParsePolicy
from ..kinds import value_kind
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource, IssueSegment
from ..issue_memory import PreparedIssueMemory, selected_issue_at
from ..validation_pool import (
    PreparedJsonValidationPool,
    physical_cause,
    scan_issue_owned,
    _resource,
)
from ..validation import check_json_limits
from ..prepared_array import PreparedJsonArrayPool
from ..records.object_values import PreparedObjectValue, PreparedObjectEntry
from ..records.owned_object import OwnedObjectValue
from ..document import admit_document, growing_document, PreparedJsonDocument
from ..writer import PreparedJsonWriterPool
from ..owned_writer import JsonWriter
from ..writer_state import JsonWriterPolicy
from ..variants.budget import Budget
from ..variants.alternatives import _Errors
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...encoding.owned import EncodingBytes
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


def _child(
    context: Optional[ParseContext], segment: IssueSegment
) raises SchemaIssue -> Optional[ParseContext]:
    if not context:
        return None
    var copied: IssueSegment
    try:
        copied = segment.try_clone()
    except error:
        raise SchemaIssue.backing(error)
    return context.value().child(copied^)


@fieldwise_init
struct ObjectConstraintsCodec[
    Item: Movable & Deinitable, P: CheckedStringPattern, prepared: Bool
](HasSchemaAst, RawPureCodec, UnconfiguredCodec, UnsafeAuditedCapture):
    comptime Name = PreparedJsonString if Self.prepared else SchemaString
    comptime A = PreparedObjectValue[
        Self.Item
    ] if Self.prepared else OwnedObjectValue[Self.Item]
    comptime Encoded = JsonValue
    comptime Definition = ObjectConstraintDefinition[
        Self.Item, Self.Name, Self.P
    ]
    var definition: SharedSlot[Self.Definition]
    var memory: PreparedMemory
    var output: Optional[PreparedJsonParserPool]
    var writers: Optional[PreparedJsonWriterPool]
    var validation: Optional[PreparedJsonValidationPool]
    var issues: Optional[PreparedIssueMemory]
    var entries: Optional[PreparedJsonArrayPool[PreparedObjectEntry[Self.Item]]]
    var route_pool: Optional[PreparedJsonArrayPool[Int]]
    var policy: ParsePolicy
    var metadata: SchemaAst
    var count_operand: IssueSegment
    var validating: Bool
    var writing: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.P]()
        # All routes retain constructor-paired BoxedPureCodec owners. Memory,
        # definition, parser and prepared pools are checked owning capabilities.

    def try_clone(self) raises MemoryError -> Self:
        var issues: Optional[PreparedIssueMemory] = None
        var entries: Optional[
            PreparedJsonArrayPool[PreparedObjectEntry[Self.Item]]
        ] = None
        var routes: Optional[PreparedJsonArrayPool[Int]] = None
        var output: Optional[PreparedJsonParserPool] = None
        var writers: Optional[PreparedJsonWriterPool] = None
        var validation: Optional[PreparedJsonValidationPool] = None
        if self.issues:
            issues = self.issues.value().try_clone()
        if self.entries:
            entries = self.entries.value().try_clone()
        if self.route_pool:
            routes = self.route_pool.value().try_clone()
        if self.output:
            output = self.output.value().try_clone()
        if self.writers:
            writers = self.writers.value().try_clone()
        if self.validation:
            validation = self.validation.value().try_clone()
        return Self(
            self.definition.try_clone(),
            self.memory.try_clone(),
            output^,
            writers^,
            validation^,
            issues^,
            entries^,
            routes^,
            self.policy,
            self.metadata.try_clone(),
            self.count_operand.try_clone(),
            self.validating,
            self.writing,
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def has_type_validator(self) -> Bool:
        return self.validating

    def has_writer(self) -> Bool:
        return self.writing

    def _policy(self, context: Optional[ParseContext]) -> ParsePolicy:
        return context.value().policy if context else self.policy

    def _document(
        self, active: ParsePolicy
    ) raises SchemaIssue -> PreparedJsonDocument:
        comptime if Self.prepared:
            return admit_document(self.output.value(), active)
        else:
            return growing_document(self.memory, active)

    def _check_input(
        self, value: JsonValue, active: ParsePolicy
    ) raises SchemaIssue:
        comptime if Self.prepared:
            self.validation.value().check_parse_limits(value, active)
        else:
            check_json_limits(value, active)
            var writer = JsonWriter.new(
                JsonWriterPolicy(active.limits.bytes, active.limits.depth),
                self.memory,
            )
            writer._counting = True
            writer._serde = True
            writer.tree(value)
            if not writer._complete():
                raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def _constraint(self, count: Bool) raises SchemaIssue:
        var issue = SchemaIssue(SchemaIssueKind.constraint)
        if count:
            issue.detail = IssueSegment.field("propertyCount")
        else:
            issue.detail = IssueSegment.field("multiplePatterns")
        try:
            issue.operand = (
                self.count_operand.try_clone() if count else IssueSegment.field(
                    "reject"
                )
            )
        except error:
            raise SchemaIssue.backing(error)
        raise issue^

    def _count(self, count: Int, active: ParsePolicy) raises SchemaIssue:
        if count > active.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        if (
            count < self.definition.value().minimum
            or count > self.definition.value().maximum
        ):
            self._constraint(True)

    def _name_bytes(
        self, ref name: Self.Name
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(name)]:
        comptime if Self.prepared:
            return rebind[PreparedJsonString](name).as_span()
        else:
            return rebind[SchemaString](name).as_span()

    def _input_name(
        self, child: JsonValue, active: ParsePolicy
    ) raises SchemaIssue -> Self.Name:
        comptime if Self.prepared:
            return rebind_var[Self.Name](
                PreparedJsonString.copy_from(
                    child.member_name(), self.output.value(), active
                )
            )
        else:
            return rebind_var[Self.Name](
                SchemaString.from_utf8(child.member_name(), self.memory)
            )

    def _encoded_name(
        self, name: Self.Name, active: ParsePolicy
    ) raises SchemaIssue -> JsonValue:
        comptime if Self.prepared:
            try:
                return rebind[PreparedJsonString](name)._value.try_clone()
            except error:
                raise SchemaIssue.backing(error)
        else:
            var document = self._document(active)
            var root = document.make(
                ValueKind.string, 1, rebind[SchemaString](name).as_span()
            )
            return document^.finish(root)

    def _segment(
        self, name: Self.Name, property_name: Bool
    ) raises SchemaIssue -> IssueSegment:
        var segment: IssueSegment
        var text = self._name_bytes(name)
        try:
            if self.issues:
                segment = self.issues.value().field(text)
            else:
                segment = IssueSegment.owned_field(text, self.memory)
        except error:
            raise SchemaIssue.backing(error)
        segment.kind = 3 if property_name else 0
        return segment^

    def _prefix(
        self, var issue: SchemaIssue, var segment: IssueSegment
    ) -> SchemaIssue:
        if self.issues:
            return selected_issue_at(self.issues, issue^, segment^)
        try:
            issue.prepend_owned(segment^, self.memory)
        except error:
            if physical_cause(issue):
                return issue^
            return SchemaIssue.backing(error)
        return issue^

    def _slot(self) raises SchemaIssue -> SelectedRoutes:
        try:
            var count = self.definition.value().max_routes()
            if self.route_pool:
                return SelectedRoutes.prepared(self.route_pool.value(), count)
            return SelectedRoutes.ordinary(self.memory, count)
        except error:
            raise SchemaIssue.backing(error)

    def _route(
        ref self, route: Int, name: Self.Name
    ) raises SchemaIssue -> ref[self] BoxedPureCodec[Self.Item, JsonValue]:
        ref definition = self.definition.value()
        if route == 0:
            var text = self._name_bytes(name)
            var declared = definition.declared.as_span()
            for index in range(len(declared)):
                if _equal(declared[index].name.as_span(), text):
                    ref codec = declared[index].codec
                    return Pointer[
                        BoxedPureCodec[Self.Item, JsonValue], origin_of(self)
                    ](unsafe_from_address=Int(Pointer(to=codec)))[]
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var index = route - 1 if route > 0 else 0
        if route > 0 and index < len(definition.patterns):
            ref codec = definition.patterns._unsafe_at(index).codec
            return Pointer[
                BoxedPureCodec[Self.Item, JsonValue], origin_of(self)
            ](unsafe_from_address=Int(Pointer(to=codec)))[]
        if route == -1 and definition.additional:
            ref codec = definition.additional.value()
            return Pointer[
                BoxedPureCodec[Self.Item, JsonValue], origin_of(self)
            ](unsafe_from_address=Int(Pointer(to=codec)))[]
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def _select(
        self,
        name: Self.Name,
        mut context: Optional[ParseContext],
        typed: Bool,
        active: ParsePolicy,
        var admitted: Optional[SelectedRoutes] = None,
    ) raises SchemaIssue -> SelectedRoutes:
        var selected = admitted.take() if admitted else self._slot()
        var path = self._segment(name, True)
        var child = _child(context, path)
        try:
            if typed:
                self.definition.value().names.validate_in_ref(name, child)
            else:
                var encoded = self._encoded_name(name, active)
                _ = self.definition.value().names.decode_in_ref(encoded, child)
        except issue:
            raise self._prefix(issue^, path^)
        var text = self._name_bytes(name)
        ref definition = self.definition.value()
        var declared = definition.declared.as_span()
        for index in range(len(declared)):
            if _equal(declared[index].name.as_span(), text):
                selected.append(0)
                break
        var patterns = definition.patterns.as_span()
        var matched = 0
        for index in range(len(patterns)):
            var matches = (
                patterns[index]
                .pattern.matches_in(
                    text, context.value()
                ) if context else patterns[index]
                .pattern.matches(text)
            )
            if matches:
                matched += 1
                selected.append(index + 1)
        if matched > 1 and not definition.multiple_patterns._all:
            self._constraint(False)
        if len(selected.as_slice()) == 0:
            if definition.additional:
                selected.append(-1)
            else:
                var issue = SchemaIssue(SchemaIssueKind.unknown_field)
                issue.detail = self._segment(name, False)
                raise issue^
        return selected^

    def _reserve(self, count: Int) raises SchemaIssue -> Self.A:
        try:
            comptime if Self.prepared:
                var value = PreparedObjectValue[Self.Item].reserve(
                    self.entries.value()
                )
                if value.capacity() < count:
                    raise MemoryError(MemoryError.NoSlot)
                return rebind_var[Self.A](value^)
            else:
                return rebind_var[Self.A](
                    OwnedObjectValue[Self.Item].reserve(self.memory, count)
                )
        except error:
            raise SchemaIssue.backing(error)

    def _append(
        self, mut output: Self.A, var name: Self.Name, var value: Self.Item
    ) raises SchemaIssue:
        comptime if Self.prepared:
            try:
                rebind[PreparedObjectValue[Self.Item]](output).push(
                    rebind_var[PreparedJsonString](name^), value^
                )
            except error:
                raise SchemaIssue.backing(error)
        else:
            rebind[OwnedObjectValue[Self.Item]](output).push(
                rebind_var[SchemaString](name^), value^
            )

    def _len(self, value: Self.A) -> Int:
        comptime if Self.prepared:
            return len(rebind[PreparedObjectValue[Self.Item]](value))
        else:
            return len(rebind[OwnedObjectValue[Self.Item]](value))

    def _name(
        self, ref value: Self.A, index: Int
    ) raises SchemaIssue -> ref[value] Self.Name:
        comptime if Self.prepared:
            ref name = (
                rebind[PreparedObjectValue[Self.Item]](value)
                .entries()[index]
                ._name
            )
            return Pointer[Self.Name, origin_of(value)](
                unsafe_from_address=Int(Pointer(to=name))
            )[]
        else:
            return rebind[Self.Name](
                rebind[OwnedObjectValue[Self.Item]](value).name(index)
            )

    def _value(
        self, ref value: Self.A, index: Int
    ) raises SchemaIssue -> ref[value] Self.Item:
        comptime if Self.prepared:
            ref item = (
                rebind[PreparedObjectValue[Self.Item]](value)
                .entries()[index]
                .value()
            )
            return Pointer[Self.Item, origin_of(value)](
                unsafe_from_address=Int(Pointer(to=item))
            )[]
        else:
            return rebind[OwnedObjectValue[Self.Item]](value).value(index)

    def _record(
        self,
        var issue: SchemaIssue,
        before: Int,
        mut budget: Budget,
        mut errors: Optional[_Errors],
        active: ParsePolicy,
    ) raises SchemaIssue -> Int:
        if not active.errors.accumulate or _resource(issue):
            raise issue^
        var scan = self.validation.value().scan_issue(
            issue
        ) if Self.prepared else scan_issue_owned(issue, self.memory)
        if scan.physical:
            raise scan.physical.take()
        if scan.resource or not active.errors.accumulate:
            raise issue^
        budget.record(before, scan.count)
        try:
            errors.value().append(issue^)
        except error:
            raise SchemaIssue.backing(error)
        return scan.count

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        var active = self._policy(context)
        self._check_input(value, active)
        if value.kind() != ValueKind.object:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.object,
                value_kind(value),
            )
        var count = value.count()
        self._count(count, active)
        var output = self._reserve(count)
        var max_routes: Int
        try:
            max_routes = max(1, self.definition.value().max_routes())
        except error:
            raise SchemaIssue.backing(error)
        var capacity = active.limits.issues
        if count <= Int.max // max_routes:
            capacity = min(capacity, count * max_routes)
        var errors: Optional[_Errors] = None
        if active.errors.accumulate and capacity:
            try:
                errors = _Errors.reserve(self.memory, capacity, self.issues)
            except error:
                raise SchemaIssue.backing(error)
        var budget = Budget.new(context, active)
        var initial = budget.used()
        var nodes = 0
        var cursor = value.view().first_child()
        for index in range(count):
            if active.errors.accumulate:
                budget.available()
            if not cursor:
                raise SchemaIssue(
                    SchemaIssueKind.collection_limit, 0, count, index
                )
            var current = cursor.value()
            cursor = current.next_sibling()
            var item = value._materialize(current)
            var slot = self._slot()
            var name = self._input_name(item, active)
            var before = budget.used()
            var routes: SelectedRoutes
            try:
                routes = self._select(name, context, False, active, slot^)
            except issue:
                var added = self._record(issue^, before, budget, errors, active)
                nodes = Int.max if added > Int.max - nodes else nodes + added
                continue
            var result: Optional[Self.Item] = None
            var failed = False
            for route in routes.as_slice():
                if active.errors.accumulate:
                    budget.available()
                before = budget.used()
                var path = self._segment(name, False)
                var child = _child(context, path)
                try:
                    var decoded = self._route(route, name).decode_in_ref(
                        item, child
                    )
                    if not result:
                        result = decoded^
                except issue:
                    failed = True
                    var added = self._record(
                        self._prefix(issue^, path^),
                        before,
                        budget,
                        errors,
                        active,
                    )
                    nodes = (
                        Int.max if added > Int.max - nodes else nodes + added
                    )
            if not failed:
                if not result:
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                self._append(output, name^, result.take())
        if errors and errors.value().count():
            if errors.value().count() > 1:
                budget.record(
                    initial, Int.max if nodes == Int.max else nodes + 1
                )
            raise errors.take().into_issue(SchemaIssueKind.multiple)
        return output^

    def decode_in_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            context.value().visit()
        return self.decode_callback_ref(value, context)

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        var selected: Optional[ParseContext]
        try:
            selected = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        return self.decode_in_ref(value, selected)

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        var context: Optional[ParseContext] = None
        return self.decode_in_ref(value, context)

    def _encoded(
        self,
        value: Self.Item,
        name: Self.Name,
        routes: SelectedRoutes,
        mut context: Optional[ParseContext],
        active: ParsePolicy,
        direct: Bool,
        writer_policy: JsonWriterPolicy,
    ) raises SchemaIssue -> JsonValue:
        var merge = self._document(active)
        var root: Optional[Int] = None
        for route in routes.as_slice():
            var path = self._segment(name, False)
            var next: JsonValue
            if direct:
                var parsing = self._document(active)
                var private: JsonWriter
                comptime if Self.prepared:
                    try:
                        private = self.writers.value().admit_buffered(
                            writer_policy
                        )
                    except error:
                        raise SchemaIssue.backing(error)
                else:
                    private = JsonWriter.new(writer_policy, self.memory)
                try:
                    self._route(route, name).write_json_ref(value, private)
                except issue:
                    raise self._prefix(issue^, path^)
                comptime if Self.prepared:
                    var bytes = private^.finish_prepared()
                    next = parsing^.parse_bytes(bytes.as_span())
                else:
                    var bytes = private^.finish()
                    next = parsing^.parse_bytes(bytes.as_slice())
            else:
                var child = _child(context, path)
                try:
                    next = self._route(route, name).encode_in_ref(value, child)
                except issue:
                    raise self._prefix(issue^, path^)
            if root:
                merge.merge_value(root.value(), next, self.issues)
            else:
                root = merge.merge_root(next)
        if not root:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return merge^.finish_merge_for_writer(root.take())

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        var active = self._policy(context)
        self._count(self._len(value), active)
        var document = self._document(active)
        var root = document.make(
            ValueKind.object, 1, Span[mut=False, UInt8, ImmStaticOrigin]()
        )
        for index in range(self._len(value)):
            ref name = self._name(value, index)
            var selected = self._select(name, context, False, active)
            # Only the direct branch uses writer_policy. Borrow the held
            # document's existing counting writer; no extra driver is created.
            var encoded = self._encoded(
                self._value(value, index),
                name,
                selected,
                context,
                active,
                False,
                JsonWriterPolicy(active.limits.bytes, active.limits.depth),
            )
            var child = document.copy_value(encoded, 2)
            document.append(root, child, self._name_bytes(name))
        comptime if Self.prepared:
            return document^.finish_merge(root, self.validation.value())
        else:
            return document^.finish(root)

    def encode_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            context.value().visit()
        return self.encode_callback_ref(value, context)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        var selected: Optional[ParseContext]
        try:
            selected = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        return self.encode_in_ref(value, selected)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        var context: Optional[ParseContext] = None
        return self.encode_in_ref(value, context)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if not self.validating:
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        var active = self._policy(context)
        self._count(self._len(value), active)
        for index in range(self._len(value)):
            ref name = self._name(value, index)
            var routes = self._select(name, context, True, active)
            for route in routes.as_slice():
                var path = self._segment(name, False)
                var child = _child(context, path)
                try:
                    self._route(route, name).validate_in_ref(
                        self._value(value, index), child
                    )
                except issue:
                    raise self._prefix(issue^, path^)

    def validate_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            context.value().visit()
        self.validate_callback_ref(value, context)

    def validate_ref(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        var selected: Optional[ParseContext]
        try:
            selected = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        self.validate_in_ref(value, selected)

    def write_json_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.writing:
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)
        var boundary = writer.boundary()
        try:
            self.write_raw_ref(value, writer)
            writer.complete_value(boundary)
        except issue:
            writer.poison()
            raise issue^

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.writing:
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)
        self._count(self._len(value), self.policy)
        writer.begin_object()
        for index in range(self._len(value)):
            ref name = self._name(value, index)
            var context: Optional[ParseContext] = None
            var selected = self._select(name, context, True, self.policy)
            var encoded = self._encoded(
                self._value(value, index),
                name,
                selected,
                context,
                self.policy,
                True,
                writer.policy(),
            )
            writer.property(StringSpan(unsafe_from_utf8=self._name_bytes(name)))
            writer.tree(encoded)
        writer.end_object()


def _make[
    Item: Movable & Deinitable, P: CheckedStringPattern, prepared: Bool
](
    var definition: ObjectConstraintsCodec[Item, P, prepared].Definition,
    policy: ParsePolicy,
    memory: PreparedMemory,
    var output: Optional[PreparedJsonParserPool],
    var writers: Optional[PreparedJsonWriterPool],
    var validation: Optional[PreparedJsonValidationPool],
    var issues: Optional[PreparedIssueMemory],
    var entries: Optional[PreparedJsonArrayPool[PreparedObjectEntry[Item]]],
    var routes: Optional[PreparedJsonArrayPool[Int]],
) raises SchemaIssue -> ObjectConstraintsCodec[Item, P, prepared]:
    comptime Result = ObjectConstraintsCodec[Item, P, prepared]
    if (
        definition.minimum < 0
        or definition.minimum > definition.maximum
        or definition.maximum > policy.limits.collection
    ):
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    try:
        _ = definition.max_routes()
    except error:
        raise SchemaIssue.backing(error)
    var declared = definition.declared.as_span()
    for index in range(len(declared)):
        for previous in range(index):
            if _equal(
                declared[index].name.as_span(),
                declared[previous].name.as_span(),
            ):
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var validating = definition.names.has_type_validator()
    var writing = True
    for index in range(len(declared)):
        validating = validating and declared[index].codec.has_type_validator()
        writing = writing and declared[index].codec.has_writer()
    var patterns = definition.patterns.as_span()
    for index in range(len(patterns)):
        comptime if prepared:
            if not patterns[index].pattern.has_prepared_cache():
                raise SchemaIssue.backing(
                    MemoryError(MemoryError.UnsupportedRunContract)
                )
        validating = validating and patterns[index].codec.has_type_validator()
        writing = writing and patterns[index].codec.has_writer()
    if definition.additional:
        validating = (
            validating and definition.additional.value().has_type_validator()
        )
        writing = writing and definition.additional.value().has_writer()
    var metadata = SchemaAst.opaque(memory)
    var range: IssueSegment
    var owner: SharedSlot[Result.Definition]
    var selected: PreparedMemory
    try:
        var text = EncodingBytes(memory)
        definition.minimum.write_to(text)
        text.extend("..=".as_bytes())
        definition.maximum.write_to(text)
        text.check_write()
        range = IssueSegment.owned_field(text.as_slice(), memory)
        owner = (
            memory.reserve[Result.Definition]().initialize(definition^).share()
        )
        selected = memory.try_clone()
    except error:
        raise SchemaIssue.backing(error)
    return Result(
        owner^,
        selected^,
        output^,
        writers^,
        validation^,
        issues^,
        entries^,
        routes^,
        policy,
        metadata^,
        range^,
        validating,
        validating and writing,
    )


def json_object_constraints[
    Item: Movable & Deinitable, P: CheckedStringPattern
](
    var constraints: ObjectConstraints[Item, P],
    policy: ParsePolicy,
    memory: PreparedMemory,
    output: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    validation: PreparedJsonValidationPool,
) raises SchemaIssue -> ObjectConstraintsCodec[Item, P, False]:
    return json_object_constraints(constraints^, policy, memory)


def json_object_constraints[
    Item: Movable & Deinitable, P: CheckedStringPattern
](
    var constraints: ObjectConstraints[Item, P],
    policy: ParsePolicy,
    memory: PreparedMemory,
) raises SchemaIssue -> ObjectConstraintsCodec[Item, P, False]:
    return _make[Item, P, False](
        constraints^, policy, memory, None, None, None, None, None, None
    )


def json_prepared_object_constraints[
    Item: Movable & Deinitable, P: CheckedStringPattern
](
    var constraints: PreparedObjectConstraints[Item, P],
    policy: ParsePolicy,
    entries: PreparedJsonArrayPool[PreparedObjectEntry[Item]],
    route_pool: PreparedJsonArrayPool[Int],
    output: PreparedJsonParserPool,
    validation: PreparedJsonValidationPool,
    issues: PreparedIssueMemory,
) raises SchemaIssue -> ObjectConstraintsCodec[Item, P, True]:
    if not output._writers:
        raise SchemaIssue.backing(
            MemoryError(MemoryError.MissingRuntimeStorage)
        )
    var retained_entries: Optional[
        PreparedJsonArrayPool[PreparedObjectEntry[Item]]
    ]
    var retained_routes: Optional[PreparedJsonArrayPool[Int]]
    var retained_issues: Optional[PreparedIssueMemory]
    var retained_output: Optional[PreparedJsonParserPool]
    var retained_writers: Optional[PreparedJsonWriterPool]
    var retained_validation: Optional[PreparedJsonValidationPool]
    try:
        retained_entries = entries.try_clone()
        retained_routes = route_pool.try_clone()
        retained_issues = issues.try_clone()
        retained_output = output.try_clone()
        retained_writers = output._writers.value().try_clone()
        retained_validation = validation.try_clone()
    except error:
        raise SchemaIssue.backing(error)
    return _make[Item, P, True](
        constraints^,
        policy,
        output._controls,
        retained_output^,
        retained_writers^,
        retained_validation^,
        retained_issues^,
        retained_entries^,
        retained_routes^,
    )
