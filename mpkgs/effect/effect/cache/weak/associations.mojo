"""Weak association rows and prepared unpublished-generation claims."""
from std.utils import Variant
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    PoolLease,
    SharedSlot,
    SharedErasedLease,
)
from ...memory.buffer import PreparedValues
from ..index import CacheList
from ..shared import WeakValue
from .partition import CachePartition
from .values import StrongEntry, WeakEntry, identity_equal


@fieldwise_init
struct Association[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var identity: WeakValue[Self.K]
    var partition: CachePartition
    var entry: Optional[WeakEntry[Self.K, Self.A, Self.E]]
    var pending: UInt
    var generation: UInt128

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def is_live(self) -> Bool:
        if self.pending != 0:
            return True
        if self.entry:
            return self.entry.value().is_live()
        return False

    def upgrade(
        self, stale: Optional[WeakEntry[Self.K, Self.A, Self.E]]
    ) raises MemoryError -> Optional[StrongEntry[Self.K, Self.A, Self.E]]:
        if not self.entry:
            return None
        if stale and self.entry.value().same_entry(stale.value()):
            return None
        return self.entry.value().upgrade()


@fieldwise_init
struct NewAssociation(ImplicitlyCopyable, Movable):
    var generation: Optional[UInt128]


struct AssociationSelection[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _arm: Variant[StrongEntry[Self.K, Self.A, Self.E], NewAssociation]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var arm: Variant[StrongEntry[Self.K, Self.A, Self.E], NewAssociation],
    ):
        self._arm = arm^

    @staticmethod
    def existing(var entry: StrongEntry[Self.K, Self.A, Self.E]) -> Self:
        return Self(
            Variant[StrongEntry[Self.K, Self.A, Self.E], NewAssociation](entry^)
        )

    @staticmethod
    def new(generation: Optional[UInt128]) -> Self:
        return Self(
            Variant[StrongEntry[Self.K, Self.A, Self.E], NewAssociation](
                NewAssociation(generation)
            )
        )

    def is_existing(self) -> Bool:
        return self._arm.isa[StrongEntry[Self.K, Self.A, Self.E]]()

    def into_parts(
        deinit self,
    ) -> Tuple[
        Optional[StrongEntry[Self.K, Self.A, Self.E]], Optional[UInt128]
    ]:
        if self.is_existing():
            return (
                self._arm^.unwrap[StrongEntry[Self.K, Self.A, Self.E]](),
                None,
            )
        var selected = self._arm^.unwrap[NewAssociation]()
        return None, selected.generation


struct Associations[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """Caller serializes this table; returned strong entries retire off-gate."""

    var rows: CacheList[Association[Self.K, Self.A, Self.E]]
    var generation: UInt128

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self, *, var rows: CacheList[Association[Self.K, Self.A, Self.E]]
    ):
        self.rows = rows^
        self.generation = 0

    @staticmethod
    def ordinary(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(rows=CacheList[Association[Self.K, Self.A, Self.E]](memory))

    @staticmethod
    def prepared(
        var rows: PoolLease[PreparedValues[Association[Self.K, Self.A, Self.E]]]
    ) -> Self:
        return Self(
            rows=CacheList[Association[Self.K, Self.A, Self.E]](loan=rows^)
        )

    def is_prepared(self) -> Bool:
        return Bool(self.rows.prepared)

    def _row(
        mut self, index: Int
    ) -> ref[self] Association[Self.K, Self.A, Self.E]:
        # Selections establish the initialized-prefix bound. The exclusive
        # table borrow owns both ordinary and prepared row storage.
        return Pointer[Association[Self.K, Self.A, Self.E], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.rows.get(index)))
        )[]

    def prune(
        mut self, stale: Optional[WeakEntry[Self.K, Self.A, Self.E]] = None
    ):
        var index = 0
        while index < len(self.rows):
            ref row = self.rows.get(index)
            var keep = row.is_live()
            if keep and not self.is_prepared() and stale and row.entry:
                keep = not row.entry.value().same_entry(stale.value())
            if keep:
                index += 1
            else:
                var removed = self.rows.remove(index)
                _ = removed^

    def select(
        mut self,
        identity: WeakValue[Self.K],
        partition: CachePartition,
        stale: Optional[WeakEntry[Self.K, Self.A, Self.E]] = None,
    ) raises MemoryError -> AssociationSelection[Self.K, Self.A, Self.E]:
        self.prune(stale)
        var prepared = self.is_prepared()
        for index in range(len(self.rows)):
            ref row = self._row(index)
            if (
                not identity_equal(row.identity, identity)
                or row.partition != partition
            ):
                continue
            var existing = row.upgrade(stale)
            if existing:
                return AssociationSelection[Self.K, Self.A, Self.E].existing(
                    existing.take()
                )
            if prepared:
                if row.pending == UInt.max:
                    raise MemoryError(MemoryError.OwnerLimit)
                row.pending += 1
                return AssociationSelection[Self.K, Self.A, Self.E].new(
                    row.generation
                )
        if not prepared:
            return AssociationSelection[Self.K, Self.A, Self.E].new(None)
        if self.generation == UInt128.max:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        self.rows.try_reserve_additional(1)
        var next_generation = self.generation + 1
        var next = Association[Self.K, Self.A, Self.E](
            identity.try_clone(),
            partition.try_clone(),
            None,
            1,
            next_generation,
        )
        self.rows.push_reserved(next^)
        self.generation = next_generation
        return AssociationSelection[Self.K, Self.A, Self.E].new(next_generation)

    def publish(
        mut self,
        generation: Optional[UInt128],
        entry: StrongEntry[Self.K, Self.A, Self.E],
        var weak: WeakEntry[Self.K, Self.A, Self.E],
    ) raises MemoryError -> Tuple[
        Bool,
        Optional[StrongEntry[Self.K, Self.A, Self.E]],
        Optional[WeakEntry[Self.K, Self.A, Self.E]],
    ]:
        if not self.is_prepared():
            self.rows.try_reserve_additional(1)
            ref key = entry.value().key.value()
            var row = Association[Self.K, Self.A, Self.E](
                key.identity.try_clone(), key.partition.try_clone(), weak^, 0, 0
            )
            self.rows.push_reserved(row^)
            return True, None, None
        if entry.value().is_invalidated():
            return False, None, weak^
        for index in range(len(self.rows)):
            ref row = self._row(index)
            if not generation or row.generation != generation.value():
                continue
            var previous = row.upgrade(None)
            if not previous or previous.value().value().is_invalidated():
                row.entry = weak^
                return True, previous^, None
            return True, previous^, weak^
        return False, None, weak^

    def release_claim(mut self, generation: UInt128) -> Bool:
        """Release one counted claim; return False when no claim remains.

        Prepared rows are pruned after either result. Ordinary tables have no
        generation claims; affine claim destruction may ignore this status.
        """
        if not self.is_prepared():
            return False
        var released = False
        for index in range(len(self.rows)):
            ref row = self._row(index)
            if row.generation == generation:
                if row.pending != 0:
                    row.pending -= 1
                    released = True
                break
        self.prune()
        return released


struct AssociationClaim[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var generation: Optional[UInt128]
    var release: def(Pointer[UInt8, MutUnsafeUntrackedOrigin], UInt128) thin -> None

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var unsafe_owner: SharedErasedLease,
        generation: Optional[UInt128],
        unsafe_release: def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin], UInt128
        ) thin -> None,
    ):
        self.owner = unsafe_owner^
        self.generation = generation
        self.release = unsafe_release

    @staticmethod
    def from_owner[
        C: Movable & Deinitable,
        release: def(Pointer[C, MutUnsafeUntrackedOrigin], UInt128) thin -> None,
    ](generation: Optional[UInt128], var owner: SharedSlot[C]) -> Self:
        require_owned_capture[C]()
        return Self(
            unsafe_owner=owner^.erase(),
            generation=generation,
            unsafe_release=Self._release[C, release],
        )

    @staticmethod
    def _release[
        C: Movable & Deinitable,
        callback: def(Pointer[C, MutUnsafeUntrackedOrigin], UInt128) thin -> None,
    ](owner: Pointer[UInt8, MutUnsafeUntrackedOrigin], generation: UInt128):
        callback(owner.unsafe_bitcast[C](), generation)

    def __deinit__(deinit self):
        if self.generation:
            self.release(self.owner._unsafe_data(), self.generation.value())
        _ = self.owner^
