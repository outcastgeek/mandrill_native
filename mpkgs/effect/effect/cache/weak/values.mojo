"""Weak key identities, cold load ownership, and consumer-held cache entries."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, HasMemory
from ...memory.storage import PreparedMemory, MemoryError, _Gate, _record
from ..entry import IndexEntry, WeakIndexEntry
from ..runtime import Entry
from ..shared import SharedValue, WeakValue
from .partition import CachePartition


@fieldwise_init
struct WeakEnvironment(HasMemory, UnsafeAuditedCapture):
    """Only wrapper storage remains after the requester's complete R is bound.
    """

    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.controls.try_clone())


def identity_equal[
    K: Movable & Deinitable
](left: WeakValue[K], right: WeakValue[K]) -> Bool:
    """Compare retained weak generations, never application key equality."""
    return (
        left.owner._unsafe_header == right.owner._unsafe_header
        and left.owner._unsafe_index == right.owner._unsafe_index
        and left.owner._unsafe_generation == right.owner._unsafe_generation
    )


def identity_live[K: Movable & Deinitable](identity: WeakValue[K]) -> Bool:
    var gate = _Gate(identity.owner._unsafe_header)
    var record = _record(
        identity.owner._unsafe_header, identity.owner._unsafe_index
    )
    var live = (
        record[].generation == identity.owner._unsafe_generation
        and record[].owners > 0
        and record[].initialized
        and record[].shared
    )
    _ = gate^
    _ = identity
    return live


struct Key[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var identity: WeakValue[Self.K]
    var partition: CachePartition
    var gate: BlockingSpinLock
    var load: Optional[Effect[Self.A, Self.E, WeakEnvironment]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        # Core provide owns the original requester's R inside this cold graph.

    def __init__(
        out self,
        var identity: WeakValue[Self.K],
        var partition: CachePartition,
        var load: Effect[Self.A, Self.E, WeakEnvironment],
    ):
        Self.audit_capture()
        self.identity = identity^
        self.partition = partition^
        self.gate = BlockingSpinLock()
        self.load = load^

    def __init__(
        out self,
        var identity: WeakValue[Self.K],
        var partition: CachePartition,
        var load: Optional[Effect[Self.A, Self.E, WeakEnvironment]],
    ):
        Self.audit_capture()
        self.identity = identity^
        self.partition = partition^
        self.gate = BlockingSpinLock()
        self.load = load^

    @staticmethod
    def without_load(
        var identity: WeakValue[Self.K], var partition: CachePartition
    ) -> Self:
        """An invalidation identity owns no producer recipe."""
        return Self(identity^, partition^, None)

    @staticmethod
    def from_program[
        R: HasMemory & Deinitable, retain: def(R) thin raises MemoryError -> R
    ](
        var identity: WeakValue[Self.K],
        var partition: CachePartition,
        var program: Effect[Self.A, Self.E, R],
        var environment: R,
        construction: PreparedMemory,
    ) -> Self:
        """Bind an owned requester R through the canonical provided recipe."""
        var load = program^.provide_unclassified[WeakEnvironment, retain](
            environment^, construction
        )
        return Self(identity^, partition^, load^)

    def equals(self, other: Self) -> Bool:
        return identity_equal(
            self.identity, other.identity
        ) and self.partition.equals(other.partition)

    def take_load(self) -> Optional[Effect[Self.A, Self.E, WeakEnvironment]]:
        """Transfer the one cold recipe; competing consumers receive None."""
        var pointer = Pointer[Self, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        var result: Optional[Effect[Self.A, Self.E, WeakEnvironment]] = None
        with BlockingScopedLock(pointer[].gate):
            if pointer[].load:
                result = pointer[].load.take()
        _ = self
        return result^


comptime StrongEntry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
] = IndexEntry[Entry[Key[K, A, E], A, E]]
comptime WeakEntry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
] = WeakIndexEntry[Entry[Key[K, A, E], A, E]]


@fieldwise_init
struct WeakCacheValue[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """The consumer pins both the settled association and its shared payload."""

    var _entry: StrongEntry[Self.K, Self.A, Self.E]
    var _value: SharedValue[Self.A]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def try_clone(self) raises MemoryError -> Self:
        var entry = self._entry.try_clone()
        var value = self._value.try_clone()
        return Self(entry^, value^)

    def with_value[
        B: Movable & Deinitable, Inspect: def(Self.A) -> B
    ](self, inspect: Inspect) -> B:
        return self._value.with_value[B, Inspect](inspect)
