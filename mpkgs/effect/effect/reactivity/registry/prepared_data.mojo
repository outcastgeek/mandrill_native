"""Finite flat-edge graph records and admitted mutation working sets."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock
from .identity import AtomId, AtomKind
from .error import AtomRegistryError
from .collections import MapEntry, insert_reserved
from ..prepared_invalidation import PreparedInvalidationError, InvalidationKey
from ...memory.storage import MemoryError, PoolLease
from ...memory.buffer import PreparedValues
from ...cache.index import CacheList
from ...core.capture import UnsafeAuditedCapture


struct PreparedAtomRegistryError(Movable, UnsafeAuditedCapture, Writable):
    comptime Registry = 1
    comptime Memory = 2
    comptime Invalidation = 3
    var _arm: Variant[AtomRegistryError, MemoryError, PreparedInvalidationError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        *,
        var arm: Variant[
            AtomRegistryError, MemoryError, PreparedInvalidationError
        ],
    ):
        self._arm = arm^

    @staticmethod
    def from_registry(var error: AtomRegistryError) -> Self:
        return Self(
            arm=Variant[
                AtomRegistryError, MemoryError, PreparedInvalidationError
            ](error^)
        )

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        return Self(
            arm=Variant[
                AtomRegistryError, MemoryError, PreparedInvalidationError
            ](error.copy())
        )

    @staticmethod
    def from_invalidation(var error: PreparedInvalidationError) -> Self:
        return Self(
            arm=Variant[
                AtomRegistryError, MemoryError, PreparedInvalidationError
            ](error^)
        )

    def kind(self) -> Int:
        if self._arm.isa[AtomRegistryError]():
            return Self.Registry
        if self._arm.isa[MemoryError]():
            return Self.Memory
        return Self.Invalidation

    def take_registry(deinit self) -> Optional[AtomRegistryError]:
        if self._arm.isa[AtomRegistryError]():
            return self._arm^.unwrap[AtomRegistryError]()
        return None

    def take_memory(deinit self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm^.unwrap[MemoryError]()
        return None

    def take_invalidation(deinit self) -> Optional[PreparedInvalidationError]:
        if self._arm.isa[PreparedInvalidationError]():
            return self._arm^.unwrap[PreparedInvalidationError]()
        return None

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PreparedAtomRegistryError(", self.kind(), ")")


@fieldwise_init
struct PreparedNode(Movable, UnsafeAuditedCapture):
    var kind: AtomKind
    var owner: UInt64
    var version: UInt64
    var evaluation: Optional[UInt64]
    var invalidated: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct Edge(Movable, UnsafeAuditedCapture):
    var dependency: AtomId
    var dependent: AtomId

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct Observation(Movable, UnsafeAuditedCapture):
    var id: AtomId
    var version: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def clear_values[T: Movable & Deinitable](mut values: PreparedValues[T]):
    while len(values):
        var retired = values.pop()
        _ = retired^


@fieldwise_init
struct Work(Movable, UnsafeAuditedCapture):
    var walk: PreparedValues[AtomId]
    var proposed: PreparedValues[AtomId]
    var aliases: PreparedValues[Edge]
    var keys: PreparedValues[InvalidationKey]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def clear(mut self):
        clear_values(self.walk)
        clear_values(self.proposed)
        clear_values(self.aliases)
        clear_values(self.keys)


@fieldwise_init
struct Workspace(Movable):
    var lease: PoolLease[Work]

    def __deinit__(deinit self):
        self.lease.value().clear()
        _ = self.lease^

    def value(ref self) -> ref[self] Work:
        return Pointer[Work, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.lease.value()))
        )[]


def sort_ids(mut values: PreparedValues[AtomId]):
    var pointer = values._unsafe_ptr()
    for index in range(1, len(values)):
        var current = pointer.unsafe_offset(index).unsafe_take_pointee()
        var position = index
        while position > 0 and current.less(
            pointer.unsafe_offset(position - 1)[]
        ):
            pointer.unsafe_offset(position).unsafe_write(
                pointer.unsafe_offset(position - 1).unsafe_take_pointee()
            )
            position -= 1
        pointer.unsafe_offset(position).unsafe_write(current^)


def contains(values: PreparedValues[AtomId], id: AtomId) -> Bool:
    for index in range(len(values)):
        if values._unsafe_at(index).equals(id):
            return True
    return False


struct PreparedGraph(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var disposed: Bool
    var next_stamp: Optional[UInt64]
    var nodes: PreparedValues[MapEntry[PreparedNode]]
    var edges: PreparedValues[Edge]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var nodes: PreparedValues[MapEntry[PreparedNode]],
        var edges: PreparedValues[Edge],
    ):
        self.gate = BlockingSpinLock()
        self.disposed = False
        self.next_stamp = UInt64(1)
        self.nodes = nodes^
        self.edges = edges^

    def position(self, id: AtomId) -> Int:
        var low = 0
        var high = len(self.nodes)
        while low < high:
            var middle = low + (high - low) // 2
            if self.nodes._unsafe_at(middle).id.less(id):
                low = middle + 1
            else:
                high = middle
        return low

    def find(self, id: AtomId) -> Int:
        var index = self.position(id)
        if index < len(self.nodes) and self.nodes._unsafe_at(index).id.equals(
            id
        ):
            return index
        return -1

    def node(ref self, index: Int) -> ref[self] PreparedNode:
        return Pointer[PreparedNode, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.nodes._unsafe_at(index).value)
            )
        )[]

    def live(self) raises PreparedAtomRegistryError:
        if self.disposed:
            raise PreparedAtomRegistryError.from_registry(
                AtomRegistryError.disposed()
            )

    def owned(
        self, id: AtomId, owner: UInt64
    ) raises PreparedAtomRegistryError -> Int:
        self.live()
        var position = self.find(id)
        if position < 0:
            raise PreparedAtomRegistryError.from_registry(
                AtomRegistryError.missing(id)
            )
        if self.node(position).owner != owner:
            raise PreparedAtomRegistryError.from_registry(
                AtomRegistryError.stale_owner(id)
            )
        return position

    def stamp(self, id: AtomId) raises PreparedAtomRegistryError -> UInt64:
        if not self.next_stamp:
            raise PreparedAtomRegistryError.from_registry(
                AtomRegistryError.generation_exhausted(id)
            )
        return self.next_stamp.value()

    def advance(mut self, stamp: UInt64):
        if stamp == UInt64.max:
            self.next_stamp = None
        else:
            self.next_stamp = stamp + 1

    def walk(
        self, start: AtomId, reverse: Bool, mut work: PreparedValues[AtomId]
    ) raises PreparedAtomRegistryError:
        clear_values(work)
        try:
            work.append(start.try_clone())
            var position = 0
            while position < len(work):
                for index in range(len(self.edges)):
                    ref edge = self.edges._unsafe_at(index)
                    if reverse:
                        if edge.dependency.equals(
                            work._unsafe_at(position)
                        ) and not contains(work, edge.dependent):
                            work.append(edge.dependent.try_clone())
                    else:
                        if edge.dependent.equals(
                            work._unsafe_at(position)
                        ) and not contains(work, edge.dependency):
                            work.append(edge.dependency.try_clone())
                position += 1
        except error:
            raise PreparedAtomRegistryError.from_memory(error)
        sort_ids(work)

    def validate(
        self,
        id: AtomId,
        proposed: PreparedValues[AtomId],
        mut walk: PreparedValues[AtomId],
    ) raises PreparedAtomRegistryError:
        for index in range(len(proposed)):
            ref dependency = proposed._unsafe_at(index)
            if self.find(dependency) < 0:
                raise PreparedAtomRegistryError.from_registry(
                    AtomRegistryError.missing(dependency)
                )
            if not dependency.equals(id):
                self.walk(dependency, False, walk)
            if dependency.equals(id) or contains(walk, id):
                raise PreparedAtomRegistryError.from_registry(
                    AtomRegistryError.dependency_cycle(id, dependency)
                )
        var retained = 0
        for index in range(len(self.edges)):
            if not self.edges._unsafe_at(index).dependent.equals(id):
                retained += 1
        if len(proposed) > self.edges.capacity() - retained:
            raise PreparedAtomRegistryError.from_memory(
                MemoryError(MemoryError.CollectionReservationFailed)
            )

    def install(mut self, id: AtomId, mut aliases: PreparedValues[Edge]):
        var index = 0
        while index < len(self.edges):
            if self.edges._unsafe_at(index).dependent.equals(id):
                var retired = CacheList[Edge]._remove(self.edges, index)
                _ = retired^
            else:
                index += 1
        while len(aliases):
            var next = aliases.pop_front()
            self.edges._unsafe_append_reserved(next.take())

    def mark(
        mut self, id: AtomId, stamp: UInt64, affected: PreparedValues[AtomId]
    ):
        var position = self.find(id)
        self.node(position).version = stamp
        self.advance(stamp)
        self.mark_dependents(id, affected)

    def mark_dependents(mut self, id: AtomId, affected: PreparedValues[AtomId]):
        for index in range(len(affected)):
            ref dependent = affected._unsafe_at(index)
            if dependent.equals(id):
                continue
            var position = self.find(dependent)
            if position >= 0:
                self.node(position).invalidated = True
