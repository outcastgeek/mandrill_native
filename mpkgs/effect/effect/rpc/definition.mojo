"""Application-owned textual RPC identities and explicit compatibility versions."""
from std.builtin.comparable import Comparable
from std.hash import Hashable, Hasher
from effect.core.identity import (
    TextIdentity,
    IdentityTextError,
    validated_nonblank,
)
from effect.core.encoded import EncodedBytes, EncodedValue
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.storage import MemoryError


struct _Operation:
    pass


struct _Call:
    pass


@fieldwise_init
struct _NameError[Role: AnyType](ImplicitlyCopyable):
    comptime Empty = 1
    comptime InvalidCharacter = 2
    var code: Int


struct _RpcName[Role: AnyType](
    Comparable, EncodedValue, Hashable, UnsafeAuditedCapture
):
    var _text: TextIdentity[Self.Role]

    def __init__(out self, *, var unsafe_validated: TextIdentity[Self.Role]):
        """Unsafe: the validated UTF-8 name must also contain no controls."""
        self._text = unsafe_validated^

    @staticmethod
    @inline(.always)
    def audit_capture():
        TextIdentity[Self.Role].audit_capture()

    @staticmethod
    def validate(value: StringSpan) raises _NameError[Self.Role]:
        if not validated_nonblank(value.as_bytes()):
            raise _NameError[Self.Role](_NameError[Self.Role].Empty)
        for point in value.codepoints():
            var code = Int(point)
            if code <= 0x1F or (code >= 0x7F and code <= 0x9F):
                raise _NameError[Self.Role](
                    _NameError[Self.Role].InvalidCharacter
                )

    @staticmethod
    def from_bytes(
        var value: EncodedBytes,
    ) raises _NameError[Self.Role] -> Self:
        var text: TextIdentity[Self.Role]
        try:
            text = TextIdentity[Self.Role].from_bytes(value^)
        except error:
            raise _NameError[Self.Role](
                _NameError[Self.Role].Empty if error.code
                == IdentityTextError.Empty else _NameError[
                    Self.Role
                ].InvalidCharacter
            )
        var span = StringSpan(unsafe_from_utf8=text.as_bytes())
        Self.validate(span)
        return Self(unsafe_validated=text^)

    def as_str(self) -> StringSpan[origin_of(self)]:
        var bytes = self._text.as_bytes()
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )

    def byte_length(self) -> Int:
        return self._text.byte_length()

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_validated=self._text.try_clone())

    def into_bytes(deinit self) -> EncodedBytes:
        return self._text^.into_bytes()

    def equals(self, other: Self) -> Bool:
        return self._text.equals(other._text)

    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def __hash__(self, mut hasher: Some[Hasher]):
        hasher.update(self._text.as_bytes())


comptime OperationId = _RpcName[_Operation]
comptime OperationIdError = _NameError[_Operation]
comptime RpcCallId = _RpcName[_Call]
comptime RpcCallIdError = _NameError[_Call]


@fieldwise_init
struct RpcVersionError(ImplicitlyCopyable):
    var value: UInt32


struct RpcVersion(Comparable, Hashable, ImplicitlyCopyable):
    var _value: UInt32

    def __init__(out self, value: UInt32) raises RpcVersionError:
        if value == 0:
            raise RpcVersionError(value)
        self._value = value

    def value(self) -> UInt32:
        return self._value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __lt__(self, other: Self) -> Bool:
        return self._value < other._value

    def __le__(self, other: Self) -> Bool:
        return self._value <= other._value

    def __gt__(self, other: Self) -> Bool:
        return self._value > other._value

    def __ge__(self, other: Self) -> Bool:
        return self._value >= other._value

    def __hash__(self, mut hasher: Some[Hasher]):
        self._value.__hash__(hasher)


@fieldwise_init
struct RpcOperationKind(Equatable, ImplicitlyCopyable):
    var _code: Int
    comptime Unary = Self(1)
    comptime Stream = Self(2)

    def __eq__(self, other: Self) -> Bool:
        return self._code == other._code


@fieldwise_init
struct RpcOperationSpec(Movable):
    var id: OperationId
    var version: RpcVersion
    var kind: RpcOperationKind

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.id.try_clone(), self.version, self.kind)
