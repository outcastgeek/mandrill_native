"""Distinct stable-byte and validated textual identities with prepared ownership."""
from std.collections.string import StringSpan
from std.builtin.comparable import Comparable
from std.hash import Hashable, Hasher
from std.utils import Variant
from ..memory.storage import SharedSlot, BufferLease, MemoryError
from ..data.primary_key import StableKey, KeyDomain
from .encoded import EncodedValue, EncodedBytes
from .capture import UnsafeAuditedCapture
from .text_validation import validated_nonblank


@fieldwise_init
struct IdentityTextError(ImplicitlyCopyable, Movable):
    comptime Empty = 1
    comptime InvalidUtf8 = 2
    var code: Int


def _less(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    for index in range(min(len(left), len(right))):
        if left[index] != right[index]:
            return left[index] < right[index]
    return len(left) < len(right)


struct StableIdentity[Role: AnyType](
    Comparable, EncodedValue, Hashable, UnsafeAuditedCapture
):
    """A role-distinct identity retaining exact validated StableKey bytes."""

    comptime RoleType = Self.Role
    var _bytes: SharedSlot[BufferLease]

    def __init__(out self, *, var unsafe_bytes: SharedSlot[BufferLease]):
        """Unsafe: bytes must be a previously validated stable key encoding."""
        self._bytes = unsafe_bytes^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the checked owner retains its immutable encoded key buffer.
        pass

    @staticmethod
    def from_stable[D: KeyDomain](var key: StableKey[D]) -> Self:
        return Self(unsafe_bytes=key^.into_bytes())

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_bytes=self._bytes.try_clone())

    def byte_length(self) -> Int:
        return len(self._bytes.value())

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        # SAFETY: this span borrows the retained immutable BufferLease owner.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=self._bytes.value().address()
            ),
            length=self.byte_length(),
        )

    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)

    def __lt__(self, other: Self) -> Bool:
        return _less(self.as_bytes(), other.as_bytes())

    def __le__(self, other: Self) -> Bool:
        return not other.__lt__(self)

    def __gt__(self, other: Self) -> Bool:
        return other.__lt__(self)

    def __ge__(self, other: Self) -> Bool:
        return not self.__lt__(other)

    def __hash__(self, mut hasher: Some[Hasher]):
        hasher.update(self.as_bytes())

    def equals(self, other: Self) -> Bool:
        var left = self.as_bytes()
        var right = other.as_bytes()
        if len(left) != len(right):
            return False
        for index in range(len(left)):
            if left[index] != right[index]:
                return False
        return True

    def into_bytes(deinit self) -> SharedSlot[BufferLease]:
        return self._bytes^


struct TextIdentity[Role: AnyType](
    Comparable, EncodedValue, Hashable, UnsafeAuditedCapture
):
    """A role-distinct UTF-8 name that is nonempty after Unicode trimming."""

    comptime RoleType = Self.Role
    var _bytes: EncodedBytes

    def __init__(out self, *, var unsafe_validated: EncodedBytes):
        """Unsafe: bytes must be valid UTF-8 and nonblank under Unicode White_Space.
        """
        self._bytes = unsafe_validated^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the immutable prepared byte owner outlives every borrowed view.
        EncodedBytes.audit_capture()

    @staticmethod
    def from_bytes(var value: EncodedBytes) raises IdentityTextError -> Self:
        var span = value.as_span()
        try:
            _ = StringSpan(from_utf8=span)
        except:
            raise IdentityTextError(IdentityTextError.InvalidUtf8)
        if not validated_nonblank(span):
            raise IdentityTextError(IdentityTextError.Empty)
        return Self(unsafe_validated=value^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_validated=self._bytes.try_clone())

    def byte_length(self) -> Int:
        return self._bytes.byte_length()

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self._bytes.as_span()

    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)

    def __lt__(self, other: Self) -> Bool:
        return _less(self.as_bytes(), other.as_bytes())

    def __le__(self, other: Self) -> Bool:
        return not other.__lt__(self)

    def __gt__(self, other: Self) -> Bool:
        return other.__lt__(self)

    def __ge__(self, other: Self) -> Bool:
        return not self.__lt__(other)

    def __hash__(self, mut hasher: Some[Hasher]):
        hasher.update(self.as_bytes())

    def into_bytes(deinit self) -> EncodedBytes:
        return self._bytes^

    def equals(self, other: Self) -> Bool:
        return self._bytes.equals(other._bytes)


@fieldwise_init
struct IdentityRoleError(ImplicitlyCopyable, Movable):
    var code: Int


struct _ErasedIdentity(EncodedValue, UnsafeAuditedCapture):
    """Internal byte-owner erasure; typed facades alone select the role tag."""

    var _role: Int
    var _arm: Variant[SharedSlot[BufferLease], EncodedBytes]

    def __init__(
        out self,
        *,
        role: Int,
        var unsafe_arm: Variant[SharedSlot[BufferLease], EncodedBytes],
    ):
        self._role = role
        self._arm = unsafe_arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the closed sum retains either exact immutable prepared owner.
        EncodedBytes.audit_capture()

    @staticmethod
    def from_stable[
        Role: AnyType, role: Int
    ](var value: StableIdentity[Role]) -> Self:
        return Self(
            role=role,
            unsafe_arm=Variant[SharedSlot[BufferLease], EncodedBytes](
                value^.into_bytes()
            ),
        )

    @staticmethod
    def from_text[
        Role: AnyType, role: Int
    ](var value: TextIdentity[Role]) -> Self:
        return Self(
            role=role,
            unsafe_arm=Variant[SharedSlot[BufferLease], EncodedBytes](
                value^.into_bytes()
            ),
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[SharedSlot[BufferLease]]():
            return Self(
                role=self._role,
                unsafe_arm=Variant[SharedSlot[BufferLease], EncodedBytes](
                    self._arm[SharedSlot[BufferLease]].try_clone()
                ),
            )
        return Self(
            role=self._role,
            unsafe_arm=Variant[SharedSlot[BufferLease], EncodedBytes](
                self._arm[EncodedBytes].try_clone()
            ),
        )

    def byte_length(self) -> Int:
        if self._arm.isa[SharedSlot[BufferLease]]():
            return len(self._arm[SharedSlot[BufferLease]].value())
        return self._arm[EncodedBytes].byte_length()

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self._arm.isa[SharedSlot[BufferLease]]():
            # SAFETY: this view borrows the owner retained in the active arm.
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=self._arm[SharedSlot[BufferLease]]
                    .value()
                    .address()
                ),
                length=self.byte_length(),
            )
        var bytes = self._arm[EncodedBytes].as_span()
        # SAFETY: self retains the active immutable owner; the rebuilt view
        # carries that outer owner origin rather than the variant projection.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def equals(self, other: Self) -> Bool:
        if self._role != other._role:
            return False
        var left = self.as_bytes()
        var right = other.as_bytes()
        if len(left) != len(right):
            return False
        for index in range(len(left)):
            if left[index] != right[index]:
                return False
        return True

    def into_stable[
        Role: AnyType, role: Int
    ](deinit self) raises IdentityRoleError -> StableIdentity[Role]:
        if self._role != role or not self._arm.isa[SharedSlot[BufferLease]]():
            raise IdentityRoleError(1)
        return StableIdentity[Role](
            unsafe_bytes=self._arm^.unwrap[SharedSlot[BufferLease]]()
        )

    def into_text[
        Role: AnyType, role: Int
    ](deinit self) raises IdentityRoleError -> TextIdentity[Role]:
        if self._role != role or not self._arm.isa[EncodedBytes]():
            raise IdentityRoleError(1)
        return TextIdentity[Role](
            unsafe_validated=self._arm^.unwrap[EncodedBytes]()
        )
