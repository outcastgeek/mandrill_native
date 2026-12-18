"""Default or exact named weak-cache partition with immutable R-owned bytes."""
from std.collections.string import StringSpan
from std.memory import unsafe_memcpy
from std.utils import Variant
from ...core.capture import UnsafeAuditedCapture
from ...memory.storage import (
    PreparedMemory,
    SharedSlot,
    BufferLease,
    MemoryError,
)


struct CachePartition(Equatable, Movable, UnsafeAuditedCapture):
    """Rust's Default/Named identity; empty Named remains distinct from Default.

    Names are exact UTF-8 strings, including whitespace and embedded NUL. Named
    construction copies bytes into selected memory; cloning retains the same
    immutable physical owner. No caller string borrow is retained.
    """

    var _arm: Variant[NoneType, SharedSlot[BufferLease]]

    def __init__(
        out self, *, var unsafe_arm: Variant[NoneType, SharedSlot[BufferLease]]
    ):
        """Internal: any named buffer must hold immutable valid UTF-8 bytes."""
        self._arm = unsafe_arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The closed sum owns either no payload or a retained immutable buffer.
        pass

    @staticmethod
    def default() -> Self:
        return Self(
            unsafe_arm=Variant[NoneType, SharedSlot[BufferLease]](NoneType())
        )

    @staticmethod
    def named(name: String, memory: PreparedMemory) raises MemoryError -> Self:
        var source = name.as_bytes()
        var owner = memory.reserve[BufferLease]()
        var bytes = memory.allocate_bytes(len(source), alignment=1)
        if len(source) > 0:
            var dest = Pointer[UInt8, MutUnsafeUntrackedOrigin](
                unsafe_from_address=bytes.address()
            )
            unsafe_memcpy(dest=dest, src=source.unsafe_ptr(), count=len(source))
        var retained = owner^.initialize(bytes^).share()
        return Self(
            unsafe_arm=Variant[NoneType, SharedSlot[BufferLease]](retained^)
        )

    def is_default(self) -> Bool:
        return self._arm.isa[NoneType]()

    def name(self) -> Optional[StringSpan[origin_of(self)]]:
        """Borrow the exact name; absence represents only the Default arm."""
        if self.is_default():
            return None
        ref owner = self._arm[SharedSlot[BufferLease]]
        # SAFETY: the named owner was copied from String and is immutable. Its
        # physical buffer remains alive for this borrow of the partition.
        var bytes = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=owner.value().address()
            ),
            length=len(owner.value()),
        ).as_imm()
        return StringSpan(unsafe_from_utf8=bytes)

    def try_clone(self) raises MemoryError -> Self:
        if self.is_default():
            return Self.default()
        var owner = self._arm[SharedSlot[BufferLease]].try_clone()
        return Self(
            unsafe_arm=Variant[NoneType, SharedSlot[BufferLease]](owner^)
        )

    def equals(self, other: Self) -> Bool:
        if self.is_default():
            return other.is_default()
        if other.is_default():
            return False
        guard case .some(left) = self.name() else:
            return False
        guard case .some(right) = other.name() else:
            return False
        return left == right

    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)
