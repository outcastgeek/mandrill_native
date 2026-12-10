"""Version-one stored terminal outcomes with exact fields and typed A/E data."""
from .outcome_values import (
    StoredOutcome,
    StoredPrimary,
    StoredCleanup,
    StoredFinalization,
    StoredDefect,
    _Success,
    _Expected,
    _Succeeded,
    _Interrupted,
)
from ..codec import RawPureCodec, ReusablePureCodec, UnconfiguredCodec
from ..ast import HasSchemaAst, SchemaAst, SchemaShape
from ..json import JsonValue, ValueKind, PreparedJsonParserPool
from ..document import PreparedJsonDocument, admit_document, growing_document
from ..context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from ..validation import check_json_limits
from ..validation_pool import physical_cause
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ...core.defect import DefectKind, LibraryDefect
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from ...encoding.owned import EncodingBytes
from std.builtin.rebind import rebind_var


def _at(
    var issue: SchemaIssue, name: StaticString, memory: PreparedMemory
) -> SchemaIssue:
    try:
        issue.prepend_owned(IssueSegment.field(name), memory)
    except error:
        if physical_cause(issue):
            return issue^
        return SchemaIssue.backing(error)
    return issue^


def _field(
    value: JsonValue, name: StaticString, memory: PreparedMemory
) raises SchemaIssue -> JsonValue:
    var item = value.field(name.as_bytes())
    if item:
        return item.take()
    var issue = SchemaIssue(SchemaIssueKind.missing_field)
    issue.detail = IssueSegment.field(name)
    raise _at(issue^, name, memory)


def _object(value: JsonValue) raises SchemaIssue:
    if value.kind() != ValueKind.object:
        raise SchemaIssue(
            SchemaIssueKind.type_mismatch, 0, ValueKind.object, value.kind()
        )


def _exact(
    value: JsonValue,
    memory: PreparedMemory,
    first: StaticString,
    second: StaticString = "",
    third: StaticString = "",
    fourth: StaticString = "",
    fifth: StaticString = "",
) raises SchemaIssue:
    _object(value)
    var cursor = value.view().first_child()
    while cursor:
        var field = cursor.value()
        var bytes = field.member_name()
        var name = StringSpan(unsafe_from_utf8=bytes)
        if (
            name == first
            or (second != "" and name == second)
            or (third != "" and name == third)
            or (fourth != "" and name == fourth)
            or (fifth != "" and name == fifth)
        ):
            cursor = field.next_sibling()
            continue
        var issue = SchemaIssue(SchemaIssueKind.unknown_field)
        try:
            issue.detail = IssueSegment.owned_field(bytes, memory)
        except error:
            raise SchemaIssue.backing(error)
        raise issue^


def _string(
    value: JsonValue,
) raises SchemaIssue -> StringSpan[origin_of(value)]:
    if value.kind() != ValueKind.string:
        raise SchemaIssue(
            SchemaIssueKind.type_mismatch, 0, ValueKind.string, value.kind()
        )
    return StringSpan(unsafe_from_utf8=value.text())


def _tag(
    value: JsonValue, memory: PreparedMemory
) raises SchemaIssue -> JsonValue:
    var kind = _field(value, "kind", memory)
    if kind.kind() != ValueKind.string:
        raise _at(
            SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.string, kind.kind()
            ),
            "kind",
            memory,
        )
    return kind^


def _uint(value: JsonValue) raises SchemaIssue -> Optional[UInt64]:
    if value.kind() != ValueKind.number:
        return None
    var text = value.text()
    if len(text) == 0:
        return None
    var number = UInt64(0)
    for byte in text:
        if byte < UInt8(48) or byte > UInt8(57):
            return None
        var digit = UInt64(byte - UInt8(48))
        if number > (UInt64.max - digit) // 10:
            return None
        number = number * 10 + digit
    return number


def _empty() -> Span[mut=False, UInt8, ImmStaticOrigin]:
    return Span[mut=False, UInt8, ImmStaticOrigin]()


def _text(
    mut document: PreparedJsonDocument, value: StringSpan, depth: Int
) raises SchemaIssue -> Int:
    return document.make(ValueKind.string, depth, value.as_bytes())


def _number(
    mut document: PreparedJsonDocument,
    value: UInt64,
    depth: Int,
    memory: PreparedMemory,
) raises SchemaIssue -> Int:
    var text: EncodingBytes
    try:
        text = EncodingBytes(memory)
        value.write_to(text)
        text.check_write()
    except error:
        raise SchemaIssue.backing(error)
    return document.make(ValueKind.number, depth, text.as_slice())


def _envelope(
    mut document: PreparedJsonDocument, kind: StaticString, depth: Int
) raises SchemaIssue -> Int:
    var root = document.make(ValueKind.object, depth, _empty())
    var tag = _text(document, kind, depth + 1)
    document.append(root, tag, StringSpan("kind").as_bytes())
    return root


def _kind_write(
    mut document: PreparedJsonDocument,
    kind: DefectKind,
    depth: Int,
    memory: PreparedMemory,
) raises SchemaIssue -> Int:
    if kind == DefectKind.Custom:
        return _text(document, "Custom", depth)
    if kind == DefectKind.CallbackPanic:
        return _text(document, "CallbackPanic", depth)
    if kind.tag != 2 or not kind.reason:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var root = document.make(ValueKind.object, depth, _empty())
    var reason = kind.reason.value()
    var value: Int
    if reason.name() == "CleanupOverflow":
        value = document.make(ValueKind.object, depth + 1, _empty())
        var facts = document.make(ValueKind.object, depth + 2, _empty())
        var omitted = _number(
            document, UInt64(reason.omitted), depth + 3, memory
        )
        document.append(facts, omitted, StringSpan("omitted").as_bytes())
        var saturated = document.make(
            ValueKind.boolean, depth + 3, _empty(), reason.saturated
        )
        document.append(facts, saturated, StringSpan("saturated").as_bytes())
        document.append(value, facts, StringSpan("CleanupOverflow").as_bytes())
    else:
        value = _text(document, reason.name(), depth + 1)
    document.append(root, value, StringSpan("Library").as_bytes())
    return root


def _kind_read(
    value: JsonValue, memory: PreparedMemory
) raises SchemaIssue -> DefectKind:
    if value.kind() == ValueKind.string:
        var name = _string(value)
        if name == "Custom":
            return DefectKind.Custom
        if name == "CallbackPanic":
            return DefectKind.CallbackPanic
        raise SchemaIssue(SchemaIssueKind.invalid_tag)
    _exact(value, memory, "Library")
    var library = _field(value, "Library", memory)
    if library.kind() == ValueKind.string:
        var reason = LibraryDefect.from_name(_string(library))
        if reason and reason.value().name() != "CleanupOverflow":
            return DefectKind.Library(reason.take())
        raise SchemaIssue(SchemaIssueKind.invalid_tag)
    _exact(library, memory, "CleanupOverflow")
    var facts = _field(library, "CleanupOverflow", memory)
    # Serde struct-variant payloads retain their default unknown-field policy.
    var omitted = _uint(_field(facts, "omitted", memory))
    if not omitted or omitted.value() > UInt64(UInt.max):
        raise SchemaIssue(SchemaIssueKind.invalid_tag)
    var saturated = _field(facts, "saturated", memory)
    if saturated.kind() != ValueKind.boolean:
        raise SchemaIssue(SchemaIssueKind.invalid_tag)
    return DefectKind.Library(
        LibraryDefect.cleanup_overflow(
            UInt(omitted.take()), saturated.as_bool()
        )
    )


def _defect_read(
    value: JsonValue, memory: PreparedMemory
) raises SchemaIssue -> StoredDefect:
    _exact(value, memory, "kind", "message")
    var kind: DefectKind
    try:
        kind = _kind_read(_field(value, "kind", memory), memory)
    except issue:
        if physical_cause(issue):
            raise _at(issue^, "kind", memory)
        raise _at(SchemaIssue(SchemaIssueKind.invalid_tag), "kind", memory)
    var message = _field(value, "message", memory)
    var text: StringSpan[origin_of(message)]
    try:
        text = _string(message)
    except issue:
        raise _at(issue^, "message", memory)
    try:
        return StoredDefect.from_parts(kind, text, memory)
    except error:
        raise SchemaIssue.backing(error)


def _defect_write(
    mut document: PreparedJsonDocument,
    value: StoredDefect,
    depth: Int,
    memory: PreparedMemory,
) raises SchemaIssue -> Int:
    var root = document.make(ValueKind.object, depth, _empty())
    var kind = _kind_write(document, value.kind(), depth + 1, memory)
    document.append(root, kind, StringSpan("kind").as_bytes())
    var message = _text(document, value.message(), depth + 1)
    document.append(root, message, StringSpan("message").as_bytes())
    return root


struct StoredOutcomeCodec[S: ReusablePureCodec, F: ReusablePureCodec](
    HasSchemaAst, RawPureCodec, UnconfiguredCodec
):
    comptime A = StoredOutcome[Self.S.A, Self.F.A]
    comptime Encoded = JsonValue
    var success: Self.S
    var error: Self.F
    var policy: ParsePolicy
    var memory: PreparedMemory
    var output: Optional[PreparedJsonParserPool]
    var prepared: Bool
    var _ast: SchemaAst

    def __init__(
        out self,
        var success: Self.S,
        var error: Self.F,
        policy: ParsePolicy,
        var memory: PreparedMemory,
        var output: Optional[PreparedJsonParserPool],
        prepared: Bool,
        var ast: SchemaAst,
    ):
        self.success = success^
        self.error = error^
        self.policy = policy
        self.memory = memory^
        self.output = output^
        self.prepared = prepared
        self._ast = ast^

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def decode_callback_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        return self.decode_unconfigured(value)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        return self.encode_unconfigured(value)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.success.try_clone(),
            self.error.try_clone(),
            self.policy,
            self.memory.try_clone(),
            self._clone_output(),
            self.prepared,
            self._ast.try_clone(),
        )

    def _clone_output(
        self,
    ) raises MemoryError -> Optional[PreparedJsonParserPool]:
        if self.output:
            return self.output.value().try_clone()
        return None

    def _decode_error(self, value: JsonValue) raises SchemaIssue -> Self.F.A:
        comptime assert (
            Self.F.Encoded == JsonValue
        ), "stored expected errors must encode JSON"
        var child = _field(value, "error", self.memory)
        var context: Optional[ParseContext] = None
        try:
            return self.error.decode_in_ref(
                Pointer(to=child).unsafe_bitcast[Self.F.Encoded]()[], context
            )
        except issue:
            raise _at(issue^, "error", self.memory)

    def _encode_error(
        self, mut document: PreparedJsonDocument, value: Self.F.A, depth: Int
    ) raises SchemaIssue -> Int:
        comptime assert (
            Self.F.Encoded == JsonValue
        ), "stored expected errors must encode JSON"
        var context: Optional[ParseContext] = None
        var encoded: Self.F.Encoded
        try:
            encoded = self.error.encode_in_ref(value, context)
        except issue:
            raise _at(issue^, "error", self.memory)
        return document.copy_value(
            Pointer(to=encoded).unsafe_bitcast[JsonValue]()[], depth
        )

    def _primary_read(
        self, value: JsonValue
    ) raises SchemaIssue -> StoredPrimary[Self.F.A]:
        _object(value)
        var tag = _tag(value, self.memory)
        var name = _string(tag)
        if name == "succeeded":
            _exact(value, self.memory, "kind")
            return StoredPrimary[Self.F.A].succeeded()
        if name == "failed":
            _exact(value, self.memory, "kind", "error")
            return StoredPrimary[Self.F.A].failed(self._decode_error(value))
        if name == "defected":
            _exact(value, self.memory, "kind", "defect")
            return StoredPrimary[Self.F.A].defected(
                _defect_read(_field(value, "defect", self.memory), self.memory)
            )
        if name == "interrupted":
            _exact(value, self.memory, "kind")
            return StoredPrimary[Self.F.A].interrupted()
        raise SchemaIssue(SchemaIssueKind.invalid_tag)

    def _cleanup_read(
        self, value: JsonValue
    ) raises SchemaIssue -> StoredCleanup[Self.F.A]:
        _object(value)
        var tag = _tag(value, self.memory)
        var name = _string(tag)
        if name == "failed":
            _exact(value, self.memory, "kind", "error")
            return StoredCleanup[Self.F.A].failed(self._decode_error(value))
        if name == "defected":
            _exact(value, self.memory, "kind", "defect")
            return StoredCleanup[Self.F.A].defected(
                _defect_read(_field(value, "defect", self.memory), self.memory)
            )
        if name == "interrupted":
            _exact(value, self.memory, "kind")
            return StoredCleanup[Self.F.A].interrupted()
        raise SchemaIssue(SchemaIssueKind.invalid_tag)

    def _primary_write(
        self,
        mut document: PreparedJsonDocument,
        value: StoredPrimary[Self.F.A],
        depth: Int,
    ) raises SchemaIssue -> Int:
        if value._arm.isa[_Succeeded]():
            return _envelope(document, "succeeded", depth)
        if value._arm.isa[_Interrupted]():
            return _envelope(document, "interrupted", depth)
        if value._arm.isa[_Expected[Self.F.A]]():
            var root = _envelope(document, "failed", depth)
            var child = self._encode_error(
                document, value._arm[_Expected[Self.F.A]].value, depth + 1
            )
            document.append(root, child, StringSpan("error").as_bytes())
            return root
        var root = _envelope(document, "defected", depth)
        var child = _defect_write(
            document, value._arm[StoredDefect], depth + 1, self.memory
        )
        document.append(root, child, StringSpan("defect").as_bytes())
        return root

    def _cleanup_write(
        self,
        mut document: PreparedJsonDocument,
        value: StoredCleanup[Self.F.A],
        depth: Int,
    ) raises SchemaIssue -> Int:
        if value._arm.isa[_Interrupted]():
            return _envelope(document, "interrupted", depth)
        if value._arm.isa[_Expected[Self.F.A]]():
            var root = _envelope(document, "failed", depth)
            var child = self._encode_error(
                document, value._arm[_Expected[Self.F.A]].value, depth + 1
            )
            document.append(root, child, StringSpan("error").as_bytes())
            return root
        var root = _envelope(document, "defected", depth)
        var child = _defect_write(
            document, value._arm[StoredDefect], depth + 1, self.memory
        )
        document.append(root, child, StringSpan("defect").as_bytes())
        return root

    def decode(
        self, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self.decode_unconfigured(input)

    def decode_unconfigured(
        self, input: JsonValue
    ) raises SchemaIssue -> Self.A:
        comptime assert (
            Self.S.Encoded == JsonValue
        ), "stored success must encode JSON"
        check_json_limits(input, self.policy)
        _object(input)
        var version = _uint(_field(input, "version", self.memory))
        if not version or version.value() != 1:
            var issue = SchemaIssue(SchemaIssueKind.version_mismatch)
            issue.version_expected = 1
            issue.version_actual = version
            raise issue^
        var tag = _tag(input, self.memory)
        var kind = _string(tag)
        if kind == "success":
            _exact(input, self.memory, "version", "kind", "value")
            var child = _field(input, "value", self.memory)
            var context: Optional[ParseContext] = None
            try:
                return Self.A.success(
                    self.success.decode_in_ref(
                        Pointer(to=child).unsafe_bitcast[Self.S.Encoded]()[],
                        context,
                    )
                )
            except issue:
                raise _at(issue^, "value", self.memory)
        if kind == "failure":
            _exact(input, self.memory, "version", "kind", "error")
            return Self.A.failure(self._decode_error(input))
        if kind == "defected":
            _exact(input, self.memory, "version", "kind", "defect")
            return Self.A.defect(
                _defect_read(_field(input, "defect", self.memory), self.memory)
            )
        if kind == "interrupted":
            _exact(input, self.memory, "version", "kind")
            return Self.A.interrupted()
        if kind != "finalization_failed":
            raise SchemaIssue(SchemaIssueKind.invalid_tag)
        _exact(
            input, self.memory, "version", "kind", "primary", "first", "rest"
        )
        var primary: StoredPrimary[Self.F.A]
        try:
            primary = self._primary_read(_field(input, "primary", self.memory))
        except issue:
            raise _at(issue^, "primary", self.memory)
        var first: StoredCleanup[Self.F.A]
        try:
            first = self._cleanup_read(_field(input, "first", self.memory))
        except issue:
            raise _at(issue^, "first", self.memory)
        var rest = _field(input, "rest", self.memory)
        if rest.kind() != ValueKind.array:
            raise _at(
                SchemaIssue(
                    SchemaIssueKind.type_mismatch,
                    0,
                    ValueKind.array,
                    rest.kind(),
                ),
                "rest",
                self.memory,
            )
        var values: PreparedValues[StoredCleanup[Self.F.A]]
        var count = rest.count()
        try:
            values = PreparedValues[StoredCleanup[Self.F.A]](self.memory, count)
        except error:
            raise SchemaIssue.backing(error)
        var cursor = rest.view().first_child()
        for index in range(count):
            var next: StoredCleanup[Self.F.A]
            try:
                if not cursor:
                    raise SchemaIssue(
                        SchemaIssueKind.collection_limit, 0, count, index
                    )
                var item = cursor.value()
                cursor = item.next_sibling()
                next = self._cleanup_read(rest._materialize(item))
            except issue:
                try:
                    issue.prepend_owned(IssueSegment.index(index), self.memory)
                except error:
                    raise SchemaIssue.backing(error)
                raise _at(issue^, "rest", self.memory)
            try:
                values.append(next^)
            except error:
                raise SchemaIssue.backing(error)
        return Self.A.finalization_failed(
            StoredFinalization[Self.F.A](primary^, first^, values^)
        )

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self.encode_unconfigured(value)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        comptime assert (
            Self.S.Encoded == JsonValue
        ), "stored success must encode JSON"
        var document = admit_document(
            self.output.value(), self.policy
        ) if self.prepared else growing_document(self.memory)
        var root: Int
        if value._arm.isa[_Success[Self.S.A]]():
            root = _envelope(document, "success", 1)
            var context: Optional[ParseContext] = None
            var encoded: Self.S.Encoded
            try:
                encoded = self.success.encode_in_ref(
                    value._arm[_Success[Self.S.A]].value, context
                )
            except issue:
                raise _at(issue^, "value", self.memory)
            var child = document.copy_value(
                Pointer(to=encoded).unsafe_bitcast[JsonValue]()[], 2
            )
            document.append(root, child, StringSpan("value").as_bytes())
        elif value._arm.isa[_Expected[Self.F.A]]():
            root = _envelope(document, "failure", 1)
            var child = self._encode_error(
                document, value._arm[_Expected[Self.F.A]].value, 2
            )
            document.append(root, child, StringSpan("error").as_bytes())
        elif value._arm.isa[StoredDefect]():
            root = _envelope(document, "defected", 1)
            var child = _defect_write(
                document, value._arm[StoredDefect], 2, self.memory
            )
            document.append(root, child, StringSpan("defect").as_bytes())
        elif value._arm.isa[_Interrupted]():
            root = _envelope(document, "interrupted", 1)
        else:
            root = _envelope(document, "finalization_failed", 1)
            ref details = value._arm[StoredFinalization[Self.F.A]]
            var primary: Int
            try:
                primary = self._primary_write(document, details.primary, 2)
            except issue:
                raise _at(issue^, "primary", self.memory)
            document.append(root, primary, StringSpan("primary").as_bytes())
            var first: Int
            try:
                first = self._cleanup_write(document, details.first, 2)
            except issue:
                raise _at(issue^, "first", self.memory)
            document.append(root, first, StringSpan("first").as_bytes())
            var rest = document.make(ValueKind.array, 2, _empty())
            for index in range(len(details.rest)):
                var next: Int
                try:
                    next = self._cleanup_write(
                        document, details.rest.as_span()[index], 3
                    )
                except issue:
                    try:
                        issue.prepend_owned(
                            IssueSegment.index(index), self.memory
                        )
                    except error:
                        raise SchemaIssue.backing(error)
                    raise _at(issue^, "rest", self.memory)
                document.append(rest, next, _empty())
            document.append(root, rest, StringSpan("rest").as_bytes())
        var version = document.make(
            ValueKind.number, 2, StringSpan("1").as_bytes()
        )
        document.append(root, version, StringSpan("version").as_bytes())
        var encoded = document^.finish(root)
        check_json_limits(encoded, self.policy)
        return encoded^


def stored_outcome_codec[
    S: ReusablePureCodec, F: ReusablePureCodec
](
    var success: S,
    var error: F,
    limits: ParseLimits,
    memory: PreparedMemory,
    output: PreparedJsonParserPool,
    prepared: Bool = False,
) raises SchemaIssue -> StoredOutcomeCodec[S, F]:
    comptime assert (
        S.Encoded == JsonValue and F.Encoded == JsonValue
    ), "stored outcome requires JSON success/error codecs"
    var policy = ParsePolicy(
        limits,
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var ast = SchemaAst.new(SchemaShape.opaque(), memory)
    try:
        return StoredOutcomeCodec[S, F](
            success^,
            error^,
            policy,
            memory.try_clone(),
            output.try_clone(),
            prepared,
            ast^,
        )
    except failure:
        raise SchemaIssue.backing(failure)


def stored_outcome_codec[
    S: ReusablePureCodec, F: ReusablePureCodec
](
    var success: S, var error: F, limits: ParseLimits, memory: PreparedMemory
) raises SchemaIssue -> StoredOutcomeCodec[S, F]:
    comptime assert (
        S.Encoded == JsonValue and F.Encoded == JsonValue
    ), "stored outcome requires JSON success/error codecs"
    var policy = ParsePolicy(
        limits,
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    var ast = SchemaAst.new(SchemaShape.opaque(), memory)
    try:
        return StoredOutcomeCodec[S, F](
            success^, error^, policy, memory.try_clone(), None, False, ast^
        )
    except failure:
        raise SchemaIssue.backing(failure)
