"""Atom identities retain the existing immutable stable-key byte owner."""
from ...data.primary_key import KeyDomain, StableKey
from ...memory.storage import MemoryError
from ...core.capture import UnsafeAuditedCapture
from ..invalidation import InvalidationKey


trait RegistryKey(Deinitable, Movable):
    def try_clone(self) raises MemoryError -> Self:
        ...

    def equals(self, other: Self) -> Bool:
        ...

    def less(self, other: Self) -> Bool:
        ...


struct AtomId(RegistryKey, UnsafeAuditedCapture):
    var _key: InvalidationKey

    def __init__(out self, *, var unsafe_key: InvalidationKey):
        self._key = unsafe_key^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_stable[D: KeyDomain](var key: StableKey[D]) -> Self:
        return Self(unsafe_key=InvalidationKey.from_stable(key^))

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_key=self._key.try_clone())

    def into_invalidation_key(deinit self) -> InvalidationKey:
        return self._key^

    def invalidation_key(self) raises MemoryError -> InvalidationKey:
        return self._key.try_clone()

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self._key.as_bytes()

    def equals(self, other: Self) -> Bool:
        return self._key.equals(other._key)

    def less(self, other: Self) -> Bool:
        return self._key.less(other._key)


struct AtomKind(Equatable, ImplicitlyCopyable):
    var _derived: Bool

    def __init__(out self, *, derived: Bool):
        self._derived = derived

    @staticmethod
    def source() -> Self:
        return Self(derived=False)

    @staticmethod
    def derived() -> Self:
        return Self(derived=True)

    def is_derived(self) -> Bool:
        return self._derived

    def __eq__(self, other: Self) -> Bool:
        return self._derived == other._derived

    def __ne__(self, other: Self) -> Bool:
        return self._derived != other._derived
