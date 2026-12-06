"""Schema-bound format-1 binary directions with explicit application memory."""
from .types import BinaryIdentity, BinaryLimits, BinaryError
from .traversal import PreparedBinaryTraversalPool, Traversal
from .encode import encode_payload, encode_payload_with_sources, UnionSources
from ...schema.prepared_array import PreparedJsonArrayPool
from .bank import Bank
from .diagnostics import Diagnostics
from ...schema.issue_memory import PreparedIssueMemory
from .decode import decode_payload
from .cursor import Cursor, decode_header
from ...schema.ast import SchemaAst, HasSchemaAst
from ...schema.json import JsonValue, PreparedJsonParserPool
from ...schema.document import (
    PreparedJsonDocument,
    admit_document,
    growing_document,
)
from ...schema.context import ParsePolicy
from ...schema.context import ParseContext
from ...schema.codec import PureCodec, ReusablePureCodec
from ...schema.effect import Codec
from std.builtin.rebind import rebind_var
from ...memory.storage import PreparedMemory, MemoryError
from ..bytes import PreparedBytes, PreparedBytePool
from ..owned import EncodingBytes


struct SchemaBinary(HasSchemaAst):
    var _ast: SchemaAst
    var _identity: BinaryIdentity
    var _limits: BinaryLimits
    var _traversal: Optional[PreparedBinaryTraversalPool]
    var _issues: Optional[PreparedIssueMemory]

    def __init__(
        out self,
        var ast: SchemaAst,
        var identity: BinaryIdentity,
        limits: BinaryLimits,
    ):
        self._ast = ast^
        self._identity = identity^
        self._limits = limits
        self._traversal = None
        self._issues = None

    def __init__(
        out self,
        *,
        var ast: SchemaAst,
        var identity: BinaryIdentity,
        limits: BinaryLimits,
        var traversal: Optional[PreparedBinaryTraversalPool],
        var issues: Optional[PreparedIssueMemory],
    ):
        self._ast = ast^
        self._identity = identity^
        self._limits = limits
        self._traversal = traversal^
        self._issues = issues^

    @staticmethod
    def new(
        var ast: SchemaAst, var identity: BinaryIdentity, limits: BinaryLimits
    ) -> Self:
        return Self(ast^, identity^, limits)

    def try_clone_memory(self) raises MemoryError -> Self:
        """Retain existing descriptor owners without codec or format validation.
        """
        var ast = self._ast.try_clone()
        var identity = self._identity.try_clone_memory()
        var traversal: Optional[PreparedBinaryTraversalPool] = None
        var issues: Optional[PreparedIssueMemory] = None
        if self._traversal:
            traversal = self._traversal.value().try_clone()
        if self._issues:
            issues = self._issues.value().try_clone()
        return Self(
            ast=ast^,
            identity=identity^,
            limits=self._limits,
            traversal=traversal^,
            issues=issues^,
        )

    def try_clone(self) raises BinaryError -> Self:
        var ast: SchemaAst
        var traversal: Optional[PreparedBinaryTraversalPool] = None
        var issues: Optional[PreparedIssueMemory] = None
        try:
            ast = self._ast.try_clone()
            if self._traversal:
                traversal = self._traversal.value().try_clone()
            if self._issues:
                issues = self._issues.value().try_clone()
        except error:
            raise BinaryError.backing(error)
        return Self(
            ast=ast^,
            identity=self._identity.try_clone(),
            limits=self._limits,
            traversal=traversal^,
            issues=issues^,
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def identity(ref self) -> ref[self] BinaryIdentity:
        return self._identity

    def limits(self) -> BinaryLimits:
        return self._limits

    def effect_codec[
        C: Codec & HasSchemaAst
    ](
        self, var codec: C, memory: PreparedMemory
    ) raises BinaryError -> BinaryEffectCodec[C]:
        return BinaryEffectCodec[C].new(self.try_clone(), codec^, memory)

    def with_traversal_pool(
        deinit self, var pool: PreparedBinaryTraversalPool
    ) -> Self:
        return Self(
            ast=self._ast^,
            identity=self._identity^,
            limits=self._limits,
            traversal=pool^,
            issues=self._issues^,
        )

    def with_issue_memory(deinit self, var issues: PreparedIssueMemory) -> Self:
        return Self(
            ast=self._ast^,
            identity=self._identity^,
            limits=self._limits,
            traversal=self._traversal^,
            issues=issues^,
        )

    def _reserve(self, memory: PreparedMemory) raises BinaryError -> Traversal:
        try:
            if self._traversal:
                return self._traversal.value().reserve()
            return Traversal.growing(memory)
        except error:
            raise BinaryError.backing(error)

    def _diagnostics(self) raises BinaryError -> Diagnostics:
        var issues: Optional[PreparedIssueMemory] = None
        try:
            if self._issues:
                issues = self._issues.value().try_clone()
        except error:
            raise BinaryError.backing(error)
        return Diagnostics(True, issues^)

    def encode_json(
        self, value: JsonValue, memory: PreparedMemory
    ) raises BinaryError -> EncodingBytes:
        var output: EncodingBytes
        try:
            output = EncodingBytes(memory)
        except error:
            raise BinaryError.backing(error)
        var stack = self._reserve(memory)
        encode_payload(
            self._ast,
            value,
            self._identity,
            self._limits,
            memory,
            stack,
            output,
            False,
        )
        return output^

    def encode_json_into(
        self,
        value: JsonValue,
        mut output: PreparedBytes,
        memory: PreparedMemory,
    ) raises BinaryError:
        var stack = self._reserve(memory)
        self._encode_reserved(value, output, memory, stack, False)

    def encode_json_into(
        self,
        value: JsonValue,
        mut output: PreparedBytes,
        errors: PreparedJsonArrayPool[BinaryError],
        memory: PreparedMemory,
    ) raises BinaryError:
        var stack = self._reserve(memory)
        var sources = UnionSources[origin_of(errors), ImmStaticOrigin](
            Pointer(to=errors), None, self._diagnostics()
        )
        encode_payload_with_sources(
            self._ast,
            value,
            self._identity,
            self._limits,
            memory,
            stack,
            output,
            False,
            sources,
        )

    def encode_prepared_into(
        self,
        value: JsonValue,
        mut output: PreparedBytes,
        memory: PreparedMemory,
    ) raises BinaryError:
        var stack = self._reserve(memory)
        self._encode_reserved(value, output, memory, stack, True)

    def _encode_reserved(
        self,
        value: JsonValue,
        mut output: PreparedBytes,
        memory: PreparedMemory,
        mut stack: Traversal,
        managed: Bool,
    ) raises BinaryError:
        var sources = UnionSources[ImmStaticOrigin, ImmStaticOrigin](
            None, None, self._diagnostics()
        )
        encode_payload_with_sources(
            self._ast,
            value,
            self._identity,
            self._limits,
            memory,
            stack,
            output,
            managed,
            sources,
        )

    def encode_prepared_into(
        self,
        value: JsonValue,
        mut output: PreparedBytes,
        errors: PreparedJsonArrayPool[BinaryError],
        memory: PreparedMemory,
    ) raises BinaryError:
        var stack = self._reserve(memory)
        var sources = UnionSources[origin_of(errors), ImmStaticOrigin](
            Pointer(to=errors), None, self._diagnostics()
        )
        encode_payload_with_sources(
            self._ast,
            value,
            self._identity,
            self._limits,
            memory,
            stack,
            output,
            True,
            sources,
        )

    def _encode_banked(
        self,
        value: JsonValue,
        mut output: PreparedBytes,
        bank: Bank,
        memory: PreparedMemory,
    ) raises BinaryError:
        var stack = self._reserve(memory)
        var sources = UnionSources[ImmStaticOrigin, origin_of(bank)](
            None, Pointer(to=bank), self._diagnostics()
        )
        encode_payload_with_sources(
            self._ast,
            value,
            self._identity,
            self._limits,
            memory,
            stack,
            output,
            True,
            sources,
        )

    def decode_json[
        origin: ImmOrigin
    ](
        self,
        input: Span[mut=False, UInt8, origin],
        memory: PreparedMemory,
        output: PreparedJsonParserPool,
        policy: ParsePolicy,
    ) raises BinaryError -> JsonValue:
        # Ordinary identity errors precede value-storage admission.
        var offset = decode_header(input, self._identity, self._limits)
        var document: PreparedJsonDocument
        try:
            document = admit_document(output, policy)
        except issue:
            raise BinaryError.backing_issue(issue^)
        var stack = self._reserve(memory)
        var cursor = Cursor[origin](input, offset)
        var root = decode_payload(
            self._ast,
            cursor,
            self._limits,
            memory,
            stack,
            document,
            Diagnostics(False, None),
        )
        if cursor.offset != len(input):
            raise BinaryError(BinaryError.trailing_bytes, cursor.offset)
        try:
            return document^.finish(root)
        except issue:
            raise BinaryError.backing_issue(issue^)

    def decode_json[
        origin: ImmOrigin
    ](
        self, input: Span[mut=False, UInt8, origin], memory: PreparedMemory
    ) raises BinaryError -> JsonValue:
        # The ordinary route admits and grows its document from R, after the
        # source-defined header precedence. It needs no prepared document pool.
        var offset = decode_header(input, self._identity, self._limits)
        var document: PreparedJsonDocument
        try:
            document = growing_document(memory)
        except issue:
            raise BinaryError.backing_issue(issue^)
        var stack = self._reserve(memory)
        var cursor = Cursor[origin](input, offset)
        var root = decode_payload(
            self._ast,
            cursor,
            self._limits,
            memory,
            stack,
            document,
            Diagnostics(False, None),
        )
        if cursor.offset != len(input):
            raise BinaryError(BinaryError.trailing_bytes, cursor.offset)
        try:
            return document^.finish(root)
        except issue:
            raise BinaryError.backing_issue(issue^)

    def decode_prepared[
        origin: ImmOrigin
    ](
        self,
        input: Span[mut=False, UInt8, origin],
        memory: PreparedMemory,
        output: PreparedJsonParserPool,
        policy: ParsePolicy,
    ) raises BinaryError -> JsonValue:
        # Managed source contract admits the document before inspecting input.
        var document: PreparedJsonDocument
        try:
            document = admit_document(output, policy)
        except issue:
            raise BinaryError.backing_issue(issue^)
        var offset = decode_header(input, self._identity, self._limits)
        if not self._traversal:
            raise BinaryError.backing(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        var stack = self._reserve(memory)
        var cursor = Cursor[origin](input, offset)
        var root = decode_payload(
            self._ast,
            cursor,
            self._limits,
            memory,
            stack,
            document,
            self._diagnostics(),
        )
        if cursor.offset != len(input):
            raise BinaryError(BinaryError.trailing_bytes, cursor.offset)
        try:
            return document^.finish(root)
        except issue:
            raise BinaryError.backing_issue(issue^)

    def _require_codec[
        C: PureCodec & HasSchemaAst
    ](self, codec: C) raises BinaryError:
        comptime assert (
            C.Encoded == JsonValue
        ), "schema binary requires a JSON representation codec"
        if self._ast.identity() != codec.ast().identity():
            raise BinaryError(BinaryError.codec_schema_mismatch)

    def encode_typed[
        C: ReusablePureCodec & HasSchemaAst
    ](
        self, codec: C, value: C.A, memory: PreparedMemory
    ) raises BinaryError -> EncodingBytes:
        """Ordinary typed encoding without an invented configured context."""
        self._require_codec(codec)
        var encoded: C.Encoded
        try:
            encoded = codec.encode_ref(value)
        except issue:
            raise BinaryError.schema(issue^)
        var json = rebind_var[JsonValue](encoded^)
        return self.encode_json(json, memory)

    def decode_typed[
        C: ReusablePureCodec & HasSchemaAst, origin: ImmOrigin
    ](
        self,
        codec: C,
        input: Span[mut=False, UInt8, origin],
        memory: PreparedMemory,
    ) raises BinaryError -> C.A:
        """Validate identity, decode bounded bytes and call the original decoder.
        """
        self._require_codec(codec)
        var decoded = self.decode_json(input, memory)
        var encoded = rebind_var[C.Encoded](decoded^)
        try:
            return codec.decode_ref(encoded)
        except issue:
            raise BinaryError.schema(issue^)

    def encode_typed[
        C: PureCodec & HasSchemaAst
    ](
        self,
        codec: C,
        value: C.A,
        mut context: ParseContext,
        memory: PreparedMemory,
    ) raises BinaryError -> EncodingBytes:
        self._require_codec(codec)
        var encoded: C.Encoded
        try:
            encoded = codec.encode(value, context)
        except issue:
            raise BinaryError.schema(issue^)
        var json = rebind_var[JsonValue](encoded^)
        return self.encode_json(json, memory)

    def decode_typed[
        C: PureCodec & HasSchemaAst, origin: ImmOrigin
    ](
        self,
        codec: C,
        input: Span[mut=False, UInt8, origin],
        mut context: ParseContext,
        memory: PreparedMemory,
        output: PreparedJsonParserPool,
        policy: ParsePolicy,
    ) raises BinaryError -> C.A:
        self._require_codec(codec)
        var encoded = self.decode_json(input, memory, output, policy)
        var json = rebind_var[C.Encoded](encoded^)
        try:
            return codec.decode(json, context)
        except issue:
            raise BinaryError.schema(issue^)

    def encode_prepared_typed_into[
        C: ReusablePureCodec & HasSchemaAst
    ](
        self,
        codec: C,
        value: C.A,
        mut context: Optional[ParseContext],
        mut output: PreparedBytes,
        memory: PreparedMemory,
    ) raises BinaryError:
        self._require_codec(codec)
        if not self._traversal:
            raise BinaryError.backing(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        var stack = self._reserve(memory)
        var encoded: C.Encoded
        try:
            encoded = codec.encode_in_ref(value, context)
        except issue:
            raise BinaryError.schema(issue^)
        var json = rebind_var[JsonValue](encoded^)
        self._encode_reserved(json, output, memory, stack, True)

    def encode_prepared_typed_into[
        C: ReusablePureCodec & HasSchemaAst
    ](
        self,
        codec: C,
        value: C.A,
        mut context: Optional[ParseContext],
        mut output: PreparedBytes,
        errors: PreparedJsonArrayPool[BinaryError],
        memory: PreparedMemory,
    ) raises BinaryError:
        self._require_codec(codec)
        if not self._traversal:
            raise BinaryError.backing(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        var stack = self._reserve(memory)
        var encoded: C.Encoded
        try:
            encoded = codec.encode_in_ref(value, context)
        except issue:
            raise BinaryError.schema(issue^)
        var json = rebind_var[JsonValue](encoded^)
        var sources = UnionSources[origin_of(errors), ImmStaticOrigin](
            Pointer(to=errors), None, self._diagnostics()
        )
        encode_payload_with_sources(
            self._ast,
            json,
            self._identity,
            self._limits,
            memory,
            stack,
            output,
            True,
            sources,
        )

    def encode_prepared_typed_into[
        C: PureCodec & HasSchemaAst
    ](
        self,
        codec: C,
        value: C.A,
        mut context: ParseContext,
        mut output: PreparedBytes,
        memory: PreparedMemory,
    ) raises BinaryError:
        self._require_codec(codec)
        if not self._traversal:
            raise BinaryError.backing(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        # Physical traversal admission precedes the genuine encoder callback.
        var stack = self._reserve(memory)
        var encoded: C.Encoded
        try:
            encoded = codec.encode(value, context)
        except issue:
            raise BinaryError.schema(issue^)
        var json = rebind_var[JsonValue](encoded^)
        self._encode_reserved(json, output, memory, stack, True)

    def encode_prepared_typed_into[
        C: PureCodec & HasSchemaAst
    ](
        self,
        codec: C,
        value: C.A,
        mut context: ParseContext,
        mut output: PreparedBytes,
        errors: PreparedJsonArrayPool[BinaryError],
        memory: PreparedMemory,
    ) raises BinaryError:
        self._require_codec(codec)
        if not self._traversal:
            raise BinaryError.backing(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        var stack = self._reserve(memory)
        var encoded: C.Encoded
        try:
            encoded = codec.encode(value, context)
        except issue:
            raise BinaryError.schema(issue^)
        var json = rebind_var[JsonValue](encoded^)
        var sources = UnionSources[origin_of(errors), ImmStaticOrigin](
            Pointer(to=errors), None, self._diagnostics()
        )
        encode_payload_with_sources(
            self._ast,
            json,
            self._identity,
            self._limits,
            memory,
            stack,
            output,
            True,
            sources,
        )

    def decode_prepared_typed[
        C: PureCodec & HasSchemaAst, origin: ImmOrigin
    ](
        self,
        codec: C,
        input: Span[mut=False, UInt8, origin],
        output: PreparedJsonParserPool,
        policy: ParsePolicy,
        mut context: ParseContext,
        memory: PreparedMemory,
    ) raises BinaryError -> C.A:
        self._require_codec(codec)
        var encoded = self.decode_prepared(input, memory, output, policy)
        var json = rebind_var[C.Encoded](encoded^)
        try:
            return codec.decode(json, context)
        except issue:
            raise BinaryError.schema(issue^)

    def decode_typed[
        C: PureCodec & HasSchemaAst, origin: ImmOrigin
    ](
        self,
        codec: C,
        input: Span[mut=False, UInt8, origin],
        mut context: ParseContext,
        memory: PreparedMemory,
    ) raises BinaryError -> C.A:
        self._require_codec(codec)
        var encoded = self.decode_json(input, memory)
        var json = rebind_var[C.Encoded](encoded^)
        try:
            return codec.decode(json, context)
        except issue:
            raise BinaryError.schema(issue^)


from .effect_codec import BinaryEffectCodec
