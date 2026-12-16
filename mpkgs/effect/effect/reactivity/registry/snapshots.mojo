"""Ordered immutable snapshots keep the actual graph registration epoch live."""
from .identity import AtomId
from .collections import AtomSet
from .memory import GraphOwner
from ..invalidation import InvalidationKey, InvalidationKeys
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture


@fieldwise_init
struct AtomChanges(Movable, Sized, UnsafeAuditedCapture):
    var _atoms: Optional[AtomSet]
    var _graph: Optional[GraphOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def empty() -> Self:
        return Self(None, None)

    @staticmethod
    def retained(var atoms: AtomSet, var graph: GraphOwner) -> Self:
        return Self(atoms^, graph^)

    def try_clone(self) raises MemoryError -> Self:
        var graph: Optional[GraphOwner] = None
        var atoms: Optional[AtomSet] = None
        if self._graph:
            graph = self._graph.value().try_clone()
        if self._atoms:
            atoms = self._atoms.value().try_clone()
        return Self(atoms^, graph^)

    def __len__(self) -> Int:
        return len(self._atoms.value()) if self._atoms else 0

    def into_keys(
        deinit self, memory: PreparedMemory
    ) raises MemoryError -> InvalidationKeys:
        var owner = memory.reserve[PreparedValues[InvalidationKey]]()
        var keys = PreparedValues[InvalidationKey](memory, len(self))
        if self._atoms:
            while len(self._atoms.value()):
                var id = self._atoms.value().pop_first()
                keys.append(id.take().into_invalidation_key())
        return InvalidationKeys(unsafe_owner=owner^.initialize(keys^).share())

    def into_iter(deinit self) -> AtomChangeIter:
        return AtomChangeIter(self._atoms^, self._graph^)


@fieldwise_init
struct AtomChangeIter(Movable):
    var _atoms: Optional[AtomSet]
    var _graph: Optional[GraphOwner]

    def take_next(mut self) -> Optional[InvalidationKey]:
        if not self._atoms:
            return None
        var id = self._atoms.value().pop_first()
        if not id:
            return None
        return id.take().into_invalidation_key()


@fieldwise_init
struct AtomDependencies(Movable, Sized, UnsafeAuditedCapture):
    var _members: AtomSet
    var _graph: GraphOwner

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def try_clone(self) raises MemoryError -> Self:
        var graph = self._graph.try_clone()
        return Self(self._members.try_clone(), graph^)

    def contains(self, id: AtomId) -> Bool:
        return self._members.contains(id)

    def __len__(self) -> Int:
        return len(self._members)

    def is_empty(self) -> Bool:
        return len(self) == 0

    def at(ref self, index: Int) -> ref[self] AtomId:
        return Pointer[AtomId, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self._members.at(index)))
        )[]

    def into_iter(deinit self) -> AtomDependencyIter:
        return AtomDependencyIter(self._members^, self._graph^)


@fieldwise_init
struct AtomDependencyIter(Movable):
    var _members: AtomSet
    var _graph: GraphOwner

    def take_next(mut self) -> Optional[AtomId]:
        return self._members.pop_first()
