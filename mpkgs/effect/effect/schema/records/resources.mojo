"""Explicit record storage roles with ordinary R and prepared diagnostics."""
from std.utils import Variant
from std.collections.string import StringSpan
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..issue_memory import PreparedIssueMemory
from ..issue_accumulator import PreparedIssueAccumulator
from ..validation_pool import (
    PreparedJsonValidationPool,
    IssueScan,
    physical_cause,
    scan_issue_owned,
)
from ..validation import check_json_limits
from ..prepared_array import PreparedJsonArrayPool
from ..json import JsonValue, PreparedJsonParserPool
from ..ast import SchemaAst, SchemaProperty
from ..ast_text import SchemaText
from ..document import PreparedJsonDocument, admit_document, growing_document
from ..owned_writer import JsonWriter
from ..writer_state import JsonWriterPolicy
from ...encoding.bytes import PreparedBytePool
from ...memory.storage import PreparedMemory, MemoryError, _checked_add
from ...memory.buffer import PreparedValues


struct PreparedRecordIssues(Movable):
    """Select the actual entry-array bank or full prepared diagnostic memory."""

    var _arm: Variant[PreparedJsonArrayPool[SchemaIssue], PreparedIssueMemory]

    def __init__(
        out self,
        var arm: Variant[
            PreparedJsonArrayPool[SchemaIssue], PreparedIssueMemory
        ],
    ):
        self._arm = arm^

    @staticmethod
    def array(var pool: PreparedJsonArrayPool[SchemaIssue]) -> Self:
        return Self(
            Variant[PreparedJsonArrayPool[SchemaIssue], PreparedIssueMemory](
                pool^
            )
        )

    @staticmethod
    def memory(var issues: PreparedIssueMemory) -> Self:
        return Self(
            Variant[PreparedJsonArrayPool[SchemaIssue], PreparedIssueMemory](
                issues^
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[PreparedJsonArrayPool[SchemaIssue]]():
            return Self.array(
                self._arm[PreparedJsonArrayPool[SchemaIssue]].try_clone()
            )
        return Self.memory(self._arm[PreparedIssueMemory].try_clone())

    def pool(
        ref self,
    ) raises MemoryError -> ref[self] PreparedJsonArrayPool[SchemaIssue]:
        if self._arm.isa[PreparedJsonArrayPool[SchemaIssue]]():
            ref pool = self._arm[PreparedJsonArrayPool[SchemaIssue]]
            return Pointer[PreparedJsonArrayPool[SchemaIssue], origin_of(self)](
                unsafe_from_address=Int(Pointer(to=pool))
            )[]
        ref pool = self._arm[PreparedIssueMemory].child_pool()
        return Pointer[PreparedJsonArrayPool[SchemaIssue], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=pool))
        )[]

    def issue_memory(self) raises MemoryError -> Optional[PreparedIssueMemory]:
        if self._arm.isa[PreparedIssueMemory]():
            return self._arm[PreparedIssueMemory].try_clone()
        return None


struct RecordDiagnostics(Movable):
    var _arm: Variant[PreparedIssueMemory, PreparedMemory]

    def __init__(
        out self, var arm: Variant[PreparedIssueMemory, PreparedMemory]
    ):
        self._arm = arm^

    @staticmethod
    def selected(
        context: Optional[ParseContext],
        fallback: Optional[PreparedIssueMemory],
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        try:
            if context:
                var selected = context.value().issue_memory()
                if selected:
                    return Self(
                        Variant[PreparedIssueMemory, PreparedMemory](
                            selected.take()
                        )
                    )
            if fallback:
                return Self(
                    Variant[PreparedIssueMemory, PreparedMemory](
                        fallback.value().try_clone()
                    )
                )
            return Self(
                Variant[PreparedIssueMemory, PreparedMemory](memory.try_clone())
            )
        except error:
            raise SchemaIssue.backing(error)

    @staticmethod
    def selected(
        context: Optional[ParseContext], fallback: PreparedIssueMemory
    ) raises SchemaIssue -> Self:
        try:
            if context:
                var selected = context.value().issue_memory()
                if selected:
                    return Self(
                        Variant[PreparedIssueMemory, PreparedMemory](
                            selected.take()
                        )
                    )
            return Self(
                Variant[PreparedIssueMemory, PreparedMemory](
                    fallback.try_clone()
                )
            )
        except error:
            raise SchemaIssue.backing(error)

    @staticmethod
    def writer(writer: JsonWriter) raises SchemaIssue -> Self:
        try:
            if writer._issues:
                return Self(
                    Variant[PreparedIssueMemory, PreparedMemory](
                        writer._issues.value().try_clone()
                    )
                )
            return Self(
                Variant[PreparedIssueMemory, PreparedMemory](
                    writer._memory.try_clone()
                )
            )
        except error:
            raise SchemaIssue.backing(error)

    def field(
        self, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> IssueSegment:
        try:
            if self._arm.isa[PreparedIssueMemory]():
                return self._arm[PreparedIssueMemory].field(name)
            return IssueSegment.owned_field(name, self._arm[PreparedMemory])
        except error:
            raise SchemaIssue.backing(error)

    def prefix(
        self, var issue: SchemaIssue, name: Span[mut=False, UInt8, _]
    ) -> SchemaIssue:
        var physical = Bool(physical_cause(issue))
        var segment: IssueSegment
        try:
            segment = self.field(name)
        except decoration:
            if physical:
                return issue^
            return decoration^
        try:
            if self._arm.isa[PreparedIssueMemory]():
                self._arm[PreparedIssueMemory].at(issue, segment^)
            else:
                issue.prepend_owned(segment^, self._arm[PreparedMemory])
        except error:
            if physical:
                return issue^
            return SchemaIssue.backing(error)
        return issue^

    def unknown(self, name: Span[mut=False, UInt8, _]) -> SchemaIssue:
        var issue = SchemaIssue(SchemaIssueKind.unknown_field)
        try:
            issue.detail = self.field(name)
        except refused:
            return refused^
        return issue^


struct _OrdinaryAccumulator(Movable):
    var issues: PreparedValues[SchemaIssue]
    var memory: PreparedMemory
    var policy: ParsePolicy
    var nodes: Int
    var stopped: Bool
    var terminal: Bool
    var fatal: Optional[SchemaIssue]

    def __init__(
        out self, memory: PreparedMemory, policy: ParsePolicy
    ) raises MemoryError:
        self.memory = memory.try_clone()
        self.issues = PreparedValues[SchemaIssue](
            memory, min(2, policy.limits.issues)
        )
        self.policy = policy
        self.nodes = 0
        self.stopped = False
        self.terminal = False
        self.fatal = None

    def require_entries(mut self, required: Int) raises MemoryError:
        if required < 0:
            raise MemoryError(MemoryError.InvalidRange)
        if required > self.issues.capacity():
            self.issues.reserve_capacity(self.memory, required)

    def begin_fields(mut self):
        if not self.terminal:
            self.stopped = False

    def _append(mut self, var issue: SchemaIssue) raises SchemaIssue:
        try:
            if len(self.issues) == self.issues.capacity():
                var capacity = self.issues.capacity()
                var required = _checked_add(len(self.issues), 1)
                var grown = max(required, 1)
                if capacity <= Int.max // 2:
                    grown = max(grown, capacity * 2)
                try:
                    self.issues.reserve_capacity(self.memory, grown)
                except error:
                    if grown > required:
                        self.issues.reserve_capacity(self.memory, required)
                    else:
                        raise error^
            self.issues.append(issue^)
        except error:
            raise SchemaIssue.backing(error)

    def record(mut self, var issue: SchemaIssue) raises SchemaIssue:
        if self.stopped:
            raise issue^
        var direct = physical_cause(issue)
        if direct:
            self.fatal = issue^
            self.stopped = True
            self.terminal = True
            return
        var scan = scan_issue_owned(issue, self.memory)
        if scan.physical:
            self.fatal = scan.physical.take()
            try:
                self._append(issue^)
            except:
                # The already identified body memory cause remains primary
                # if retaining its diagnostic wrapper also exhausts R.
                pass
            self.stopped = True
            self.terminal = True
            return
        var nodes = (
            Int.max if scan.count
            > Int.max - self.nodes else self.nodes + scan.count
        )
        var wrapper = Int(len(self.issues) > 0)
        if nodes > self.policy.limits.issues - wrapper:
            while len(self.issues):
                _ = self.issues.pop()
            self._append(SchemaIssue(SchemaIssueKind.issue_limit))
            self.nodes = 1
            self.stopped = True
            self.terminal = True
            return
        self._append(issue^)
        self.nodes = nodes
        self.terminal = not self.policy.errors.accumulate or scan.resource
        self.stopped = self.terminal or nodes >= self.policy.limits.issues

    def finish(deinit self) -> Optional[SchemaIssue]:
        if self.fatal:
            var fatal = self.fatal.take()
            if len(self.issues) and len(fatal.children()) == 0:
                fatal.with_children(self.issues^)
            return fatal^
        if len(self.issues) == 0:
            return None
        if len(self.issues) == 1:
            return self.issues.pop_front()
        var issue = SchemaIssue(SchemaIssueKind.multiple)
        issue.with_children(self.issues^)
        return issue^


struct RecordAccumulator(Movable):
    var _arm: Variant[PreparedIssueAccumulator, _OrdinaryAccumulator]

    def __init__(
        out self,
        var arm: Variant[PreparedIssueAccumulator, _OrdinaryAccumulator],
    ):
        self._arm = arm^

    @staticmethod
    def ordinary(
        memory: PreparedMemory, policy: ParsePolicy
    ) raises MemoryError -> Self:
        return Self(
            Variant[PreparedIssueAccumulator, _OrdinaryAccumulator](
                _OrdinaryAccumulator(memory, policy)
            )
        )

    @staticmethod
    def prepared(
        pool: PreparedJsonArrayPool[SchemaIssue],
        validation: PreparedJsonValidationPool,
        policy: ParsePolicy,
    ) raises MemoryError -> Self:
        return Self(
            Variant[PreparedIssueAccumulator, _OrdinaryAccumulator](
                PreparedIssueAccumulator.admit(pool, validation, policy)
            )
        )

    def is_stopped(self) -> Bool:
        if self._arm.isa[PreparedIssueAccumulator]():
            return self._arm[PreparedIssueAccumulator].is_stopped()
        return self._arm[_OrdinaryAccumulator].stopped

    def unknown_stopped(self) -> Bool:
        if self._arm.isa[PreparedIssueAccumulator]():
            return self._arm[PreparedIssueAccumulator].unknown_stopped()
        return self._arm[_OrdinaryAccumulator].terminal

    def require_entries(mut self, required: Int) raises MemoryError:
        if self._arm.isa[PreparedIssueAccumulator]():
            self._arm[PreparedIssueAccumulator].require_entries(required)
        else:
            self._arm[_OrdinaryAccumulator].require_entries(required)

    def begin_fields(mut self):
        if self._arm.isa[PreparedIssueAccumulator]():
            self._arm[PreparedIssueAccumulator].begin_fields()
        else:
            self._arm[_OrdinaryAccumulator].begin_fields()

    def record(mut self, var issue: SchemaIssue) raises SchemaIssue:
        if self._arm.isa[PreparedIssueAccumulator]():
            self._arm[PreparedIssueAccumulator].record(issue^)
        else:
            self._arm[_OrdinaryAccumulator].record(issue^)

    def record_unknown(mut self, var issue: SchemaIssue) raises SchemaIssue:
        self.begin_fields()
        self.record(issue^)

    def finish(deinit self) -> Optional[SchemaIssue]:
        if self._arm.isa[PreparedIssueAccumulator]():
            var accumulator = self._arm^.unwrap[PreparedIssueAccumulator]()
            return accumulator^.finish()
        var accumulator = self._arm^.unwrap[_OrdinaryAccumulator]()
        return accumulator^.finish()


struct RecordResources(Movable):
    var output: Optional[PreparedJsonParserPool]
    var issue_entries: Optional[PreparedJsonArrayPool[SchemaIssue]]
    var validation: Optional[PreparedJsonValidationPool]
    var issues: Optional[PreparedIssueMemory]
    var names: Optional[PreparedBytePool]
    var controls: PreparedMemory
    var policy: ParsePolicy
    var _prepared_mode: Bool

    def __init__(
        out self,
        var output: PreparedJsonParserPool,
        var issue_entries: PreparedJsonArrayPool[SchemaIssue],
        var validation: PreparedJsonValidationPool,
        var issues: PreparedIssueMemory,
        var names: PreparedBytePool,
        var controls: PreparedMemory,
        policy: ParsePolicy,
    ):
        self.output = output^
        self.issue_entries = issue_entries^
        self.validation = validation^
        self.issues = issues^
        self.names = names^
        self.controls = controls^
        self.policy = policy
        self._prepared_mode = True

    def __init__(
        out self,
        var output: PreparedJsonParserPool,
        var selected: PreparedRecordIssues,
        var validation: PreparedJsonValidationPool,
        var names: PreparedBytePool,
        var controls: PreparedMemory,
        policy: ParsePolicy,
    ) raises MemoryError:
        self.output = output^
        self.issue_entries = selected.pool().try_clone()
        self.validation = validation^
        self.issues = selected.issue_memory()
        self.names = names^
        self.controls = controls^
        self.policy = policy
        self._prepared_mode = True

    def __init__(
        out self,
        *,
        var output: Optional[PreparedJsonParserPool],
        var issue_entries: Optional[PreparedJsonArrayPool[SchemaIssue]],
        var validation: Optional[PreparedJsonValidationPool],
        var issues: Optional[PreparedIssueMemory],
        var names: Optional[PreparedBytePool],
        var controls: PreparedMemory,
        policy: ParsePolicy,
        prepared: Bool,
    ):
        self.output = output^
        self.issue_entries = issue_entries^
        self.validation = validation^
        self.issues = issues^
        self.names = names^
        self.controls = controls^
        self.policy = policy
        self._prepared_mode = prepared

    @staticmethod
    def ordinary(
        controls: PreparedMemory, policy: ParsePolicy
    ) raises MemoryError -> Self:
        return Self(
            output=None,
            issue_entries=None,
            validation=None,
            issues=None,
            names=None,
            controls=controls.try_clone(),
            policy=policy,
            prepared=False,
        )

    @staticmethod
    def prepared_diagnostics(
        issues: PreparedIssueMemory,
        validation: PreparedJsonValidationPool,
        controls: PreparedMemory,
        policy: ParsePolicy,
    ) raises MemoryError -> Self:
        return Self(
            output=None,
            issue_entries=issues.child_pool().try_clone(),
            validation=validation.try_clone(),
            issues=issues.try_clone(),
            names=None,
            controls=controls.try_clone(),
            policy=policy,
            prepared=True,
        )

    def try_clone(self) raises MemoryError -> Self:
        var output: Optional[PreparedJsonParserPool] = None
        var entries: Optional[PreparedJsonArrayPool[SchemaIssue]] = None
        var validation: Optional[PreparedJsonValidationPool] = None
        var issues: Optional[PreparedIssueMemory] = None
        var names: Optional[PreparedBytePool] = None
        if self.output:
            output = self.output.value().try_clone()
        if self.issue_entries:
            entries = self.issue_entries.value().try_clone()
        if self.validation:
            validation = self.validation.value().try_clone()
        if self.issues:
            issues = self.issues.value().try_clone()
        if self.names:
            names = self.names.value().try_clone()
        return Self(
            output=output^,
            issue_entries=entries^,
            validation=validation^,
            issues=issues^,
            names=names^,
            controls=self.controls.try_clone(),
            policy=self.policy,
            prepared=self._prepared_mode,
        )

    def requires_unknown_overflow(self) -> Bool:
        return self._prepared_mode

    def diagnostics(
        self, context: Optional[ParseContext]
    ) raises SchemaIssue -> RecordDiagnostics:
        return RecordDiagnostics.selected(context, self.issues, self.controls)

    def field(
        self, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> IssueSegment:
        var context: Optional[ParseContext] = None
        return self.diagnostics(context).field(name)

    def unknown(self, name: Span[mut=False, UInt8, _]) -> SchemaIssue:
        var context: Optional[ParseContext] = None
        try:
            return self.diagnostics(context).unknown(name)
        except issue:
            return issue^

    def prefix(
        self, var issue: SchemaIssue, name: Span[mut=False, UInt8, _]
    ) -> SchemaIssue:
        var context: Optional[ParseContext] = None
        var diagnostics: RecordDiagnostics
        try:
            diagnostics = self.diagnostics(context)
        except decoration:
            if physical_cause(issue):
                return issue^
            return decoration^
        return diagnostics.prefix(issue^, name)

    def property[
        origin: ImmOrigin
    ](
        self,
        name: Span[mut=False, UInt8, origin],
        var ast: SchemaAst,
        required: Bool,
        var default: Optional[JsonValue],
    ) raises SchemaIssue -> SchemaProperty:
        var text: StringSpan[origin]
        try:
            text = StringSpan(from_utf8=name)
        except:
            raise SchemaIssue(SchemaIssueKind.invalid_utf8)
        var frozen: SchemaText
        try:
            if self.names:
                var bytes = self.names.value().checkout()
                bytes.extend(name)
                frozen = SchemaText(bytes^.share(self.controls))
            else:
                frozen = SchemaText.from_text(text, self.controls)
        except error:
            raise SchemaIssue.backing(error)
        return SchemaProperty.named(frozen^, ast^, required, default^)

    def accumulator(
        self, policy: ParsePolicy
    ) raises MemoryError -> RecordAccumulator:
        if self._prepared_mode:
            if not self.issue_entries or not self.validation:
                raise MemoryError(MemoryError.MissingRuntimeStorage)
            return RecordAccumulator.prepared(
                self.issue_entries.value(), self.validation.value(), policy
            )
        return RecordAccumulator.ordinary(self.controls, policy)

    def scan_issue(self, issue: SchemaIssue) raises SchemaIssue -> IssueScan:
        if self.validation:
            return self.validation.value().scan_issue(issue)
        return scan_issue_owned(issue, self.controls)

    def count_issue(self, issue: SchemaIssue) raises SchemaIssue -> Int:
        return self.scan_issue(issue).count

    def check_limits(
        self, value: JsonValue, policy: ParsePolicy
    ) raises SchemaIssue:
        if self.validation:
            self.validation.value().check_parse_limits(value, policy)
            return
        check_json_limits(value, policy)
        var writer = JsonWriter.new(
            JsonWriterPolicy(policy.limits.bytes, policy.limits.depth),
            self.controls,
        )
        writer._counting = True
        writer._serde = True
        writer.tree(value)
        if not writer._complete():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def admit_document(
        self, policy: ParsePolicy
    ) raises SchemaIssue -> PreparedJsonDocument:
        if self.output:
            return admit_document(self.output.value(), policy)
        return growing_document(self.controls, policy)
