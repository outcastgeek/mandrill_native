"""Immutable prepared encoded values shared by journals and transport stores."""
from ..memory.storage import MemoryError
from ..encoding.bytes import SharedPreparedBytes
from .capture import UnsafeAuditedCapture, require_owned_capture


trait EncodedValue(Deinitable, Movable):
    """Owned immutable bytes with checked retention and content identity."""

    def try_clone(self) raises MemoryError -> Self:
        ...

    def equals(self, other: Self) -> Bool:
        ...

    def byte_length(self) -> Int:
        ...


@fieldwise_init
struct EncodedBytes(EncodedValue, UnsafeAuditedCapture):
    """Immutable encoded bytes retaining a checked prepared payload owner."""

    var storage: SharedPreparedBytes

    def into_storage(deinit self) -> SharedPreparedBytes:
        """Transfer the immutable owner without copying or new admission."""
        return self.storage^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the immutable owner retains its occupied prepared buffer cell.
        require_owned_capture[SharedPreparedBytes]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.storage.try_clone())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return self.storage.as_span()

    def equals(self, other: Self) -> Bool:
        if len(self.storage) != len(other.storage):
            return False
        var left = self.storage.as_span()
        var right = other.storage.as_span()
        for index in range(len(left)):
            if left[index] != right[index]:
                return False
        return True

    def byte_length(self) -> Int:
        return len(self.storage)
