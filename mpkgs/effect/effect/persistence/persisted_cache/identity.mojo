"""The original validated stable bytes are the cache's sole equality identity."""
from ...data.primary_key import StableKey, KeyDomain
from ...memory.storage import SharedSlot, BufferLease, MemoryError
from ...core.encoded import EncodedValue
from ...core.capture import UnsafeAuditedCapture


@fieldwise_init
struct PersistedIdentity(EncodedValue, UnsafeAuditedCapture):
    var _bytes: SharedSlot[BufferLease]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_key[D: KeyDomain](var key: StableKey[D]) -> Self:
        return Self(key^.into_bytes())

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._bytes.try_clone())

    def byte_length(self) -> Int:
        return len(self._bytes.value())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        # The retained immutable stable-key owner anchors this exact byte view.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=self._bytes.value().address()
            ),
            length=len(self._bytes.value()),
        )

    def equals(self, other: Self) -> Bool:
        var left = self.as_span()
        var right = other.as_span()
        if len(left) != len(right):
            return False
        for index in range(len(left)):
            if left[index] != right[index]:
                return False
        return True
