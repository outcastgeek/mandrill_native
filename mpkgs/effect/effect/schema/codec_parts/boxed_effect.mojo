"""Owning heterogeneous raw/public codec dispatch with exact typed roles."""
from std.builtin.rebind import rebind, rebind_var
from ..effect import RawCodec
from ..ast import SchemaAst
from ..context import ParseContext
from ..issue import SchemaIssue
from ..owned_writer import JsonWriter
from ...core.computation import Effect
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    SharedErasedLease,
)


@fieldwise_init
struct _Methods[
    A: Movable & Deinitable,
    Input: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
](Movable):
    var decode: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var Self.Input,
        var Optional[ParseContext],
        mut PreparedMemory,
    ) thin -> Effect[Self.A, SchemaIssue, Self.D]
    var decode_raw: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var Self.Input,
        var Optional[ParseContext],
        mut PreparedMemory,
    ) thin -> Effect[Self.A, SchemaIssue, Self.D]
    var encode: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var Self.A,
        var Optional[ParseContext],
        mut PreparedMemory,
    ) thin -> Effect[Self.Input, SchemaIssue, Self.R]
    var encode_raw: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var Self.A,
        var Optional[ParseContext],
        mut PreparedMemory,
    ) thin -> Effect[Self.Input, SchemaIssue, Self.R]
    var validate: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var Self.A,
        var Optional[ParseContext],
        mut PreparedMemory,
    ) thin -> Effect[Self.A, SchemaIssue, Self.R]
    var validate_raw: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var Self.A,
        var Optional[ParseContext],
        mut PreparedMemory,
    ) thin -> Effect[Self.A, SchemaIssue, Self.R]
    var write: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var Self.A,
        var JsonWriter,
        mut PreparedMemory,
    ) thin -> Effect[JsonWriter, SchemaIssue, Self.R]
    var write_raw: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var Self.A,
        var JsonWriter,
        mut PreparedMemory,
    ) thin -> Effect[JsonWriter, SchemaIssue, Self.R]
    var query: def(Pointer[UInt8, MutUnsafeUntrackedOrigin], Int) thin -> Bool
    var default: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.A, mut Optional[ParseContext]
    ) thin -> Outcome[NoneType, SchemaIssue]

    def copy_methods(self) -> Self:
        return Self(
            self.decode,
            self.decode_raw,
            self.encode,
            self.encode_raw,
            self.validate,
            self.validate_raw,
            self.write,
            self.write_raw,
            self.query,
            self.default,
        )


struct BoxedCodec[
    Value: Movable & Deinitable,
    Input: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
](RawCodec, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime Encoded = Self.Input
    comptime DecodeEnv = Self.D
    comptime EncodeEnv = Self.R
    var metadata: SchemaAst
    var _owner: SharedErasedLease
    var _methods: _Methods[Self.A, Self.Encoded, Self.D, Self.R]

    def __init__(
        out self,
        *,
        var metadata: SchemaAst,
        var unsafe_owner: SharedErasedLease,
        var unsafe_methods: _Methods[Self.A, Self.Encoded, Self.D, Self.R],
    ):
        """Unsafe: every thunk is paired with this exact owned codec layout."""
        self.metadata = metadata^
        self._owner = unsafe_owner^
        self._methods = unsafe_methods^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The only checked constructor installs all typed callbacks together
        # with C's matching audited owner. Payloads and R are never erased.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.Encoded]()

    @staticmethod
    def _roles[C: RawCodec]():
        comptime assert (
            C.A == Self.A and C.Encoded == Self.Encoded
        ), "boxed codec payload roles must match"
        comptime assert (
            C.DecodeEnv == Self.D and C.EncodeEnv == Self.R
        ), "boxed codec environment roles must match"

    @staticmethod
    def from_codec[
        C: RawCodec
    ](var codec: C, memory: PreparedMemory) raises MemoryError -> Self:
        Self._roles[C]()
        require_owned_capture[C]()
        comptime if C == Self:
            return rebind_var[Self](codec^)
        var metadata = codec.ast().try_clone()
        var owner = memory.reserve[C]().initialize(codec^).erase().share()
        var methods = _Methods[Self.A, Self.Encoded, Self.D, Self.R](
            Self._decode[C, False],
            Self._decode[C, True],
            Self._encode[C, False],
            Self._encode[C, True],
            Self._validate[C, False],
            Self._validate[C, True],
            Self._write[C, False],
            Self._write[C, True],
            Self._query[C],
            Self._default[C],
        )
        return Self(
            metadata=metadata^, unsafe_owner=owner^, unsafe_methods=methods^
        )

    @staticmethod
    def _decode[
        C: RawCodec, raw: Bool
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        Self._roles[C]()
        comptime if raw:
            var result = pointer.unsafe_bitcast[C]()[].decode_raw(
                rebind_var[C.Encoded](value^), context^, construction
            )
            return rebind_var[Effect[Self.A, SchemaIssue, Self.D]](result^)
        else:
            var result = pointer.unsafe_bitcast[C]()[].decode_in(
                rebind_var[C.Encoded](value^), context^, construction
            )
            return rebind_var[Effect[Self.A, SchemaIssue, Self.D]](result^)

    @staticmethod
    def _encode[
        C: RawCodec, raw: Bool
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.R]:
        Self._roles[C]()
        comptime if raw:
            var result = pointer.unsafe_bitcast[C]()[].encode_raw(
                rebind_var[C.A](value^), context^, construction
            )
            return rebind_var[Effect[Self.Encoded, SchemaIssue, Self.R]](
                result^
            )
        else:
            var result = pointer.unsafe_bitcast[C]()[].encode_in(
                rebind_var[C.A](value^), context^, construction
            )
            return rebind_var[Effect[Self.Encoded, SchemaIssue, Self.R]](
                result^
            )

    @staticmethod
    def _validate[
        C: RawCodec, raw: Bool
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        Self._roles[C]()
        comptime if raw:
            var result = pointer.unsafe_bitcast[C]()[].validate_raw(
                rebind_var[C.A](value^), context^, construction
            )
            return rebind_var[Effect[Self.A, SchemaIssue, Self.R]](result^)
        else:
            var result = pointer.unsafe_bitcast[C]()[].validate_in(
                rebind_var[C.A](value^), context^, construction
            )
            return rebind_var[Effect[Self.A, SchemaIssue, Self.R]](result^)

    @staticmethod
    def _write[
        C: RawCodec, raw: Bool
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.R]:
        Self._roles[C]()
        comptime if raw:
            var result = pointer.unsafe_bitcast[C]()[].write_raw(
                rebind_var[C.A](value^), writer^, construction
            )
            return rebind_var[Effect[JsonWriter, SchemaIssue, Self.R]](result^)
        else:
            var result = pointer.unsafe_bitcast[C]()[].write_into_once(
                rebind_var[C.A](value^), writer^, construction
            )
            return rebind_var[Effect[JsonWriter, SchemaIssue, Self.R]](result^)

    @staticmethod
    def _query[
        C: RawCodec
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin], role: Int) -> Bool:
        if role == 0:
            return pointer.unsafe_bitcast[C]()[].has_validator()
        if role == 1:
            return pointer.unsafe_bitcast[C]()[].has_writer()
        return pointer.unsafe_bitcast[C]()[].has_default_validator()

    @staticmethod
    def _default[
        C: RawCodec
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.A,
        mut context: Optional[ParseContext],
    ) -> Outcome[NoneType, SchemaIssue]:
        Self._roles[C]()
        try:
            pointer.unsafe_bitcast[C]()[].validate_default_in_ref(
                rebind[C.A](value), context
            )
            return .success(None)
        except issue:
            return .failure(issue^)

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            metadata=self.metadata.try_clone(),
            unsafe_owner=self._owner.try_clone(),
            unsafe_methods=self._methods.copy_methods(),
        )

    def has_validator(self) -> Bool:
        return self._methods.query(self._owner._unsafe_data(), 0)

    def has_writer(self) -> Bool:
        return self._methods.query(self._owner._unsafe_data(), 1)

    def has_default_validator(self) -> Bool:
        return self._methods.query(self._owner._unsafe_data(), 2)

    def decode(
        self, var value: Self.Encoded, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        return self.decode_in(value^, None, construction)

    def encode(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.R]:
        return self.encode_in(value^, None, construction)

    def validate_once(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        return self.validate_in(value^, None, construction)

    def decode_in(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        return self._methods.decode(
            self._owner._unsafe_data(), value^, context^, construction
        )

    def encode_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.R]:
        return self._methods.encode(
            self._owner._unsafe_data(), value^, context^, construction
        )

    def validate_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        return self._methods.validate(
            self._owner._unsafe_data(), value^, context^, construction
        )

    def write_into_once(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.R]:
        return self._methods.write(
            self._owner._unsafe_data(), value^, writer^, construction
        )

    def decode_raw(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        return self._methods.decode_raw(
            self._owner._unsafe_data(), value^, context^, construction
        )

    def encode_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.R]:
        return self._methods.encode_raw(
            self._owner._unsafe_data(), value^, context^, construction
        )

    def validate_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        return self._methods.validate_raw(
            self._owner._unsafe_data(), value^, context^, construction
        )

    def write_raw(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.R]:
        return self._methods.write_raw(
            self._owner._unsafe_data(), value^, writer^, construction
        )

    def validate_default_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        _ = self._methods.default(
            self._owner._unsafe_data(), value, context
        ).take()

    def validate_default(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        var selected: Optional[ParseContext]
        try:
            selected = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        self.validate_default_in_ref(value, selected)
