"""The shared atom graph metadata and preflighted dependency transitions."""
from std.utils.lock import BlockingSpinLock
from .identity import AtomId, AtomKind
from .collections import AtomMap, AtomSet
from .error import AtomRegistryError
from ...memory.storage import PreparedMemory, SlotPool, MemoryError
from ...memory.buffer import PreparedValues
from ...cache.index import CacheList
from ...core.capture import UnsafeAuditedCapture


@fieldwise_init
struct Node(Movable, UnsafeAuditedCapture):
    var kind: AtomKind
    var dependencies: AtomSet
    var generation: Optional[UInt64]
    var invalidated: Bool
    var owner: UInt64
    var version: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct Graph(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var disposed: Bool
    var next_generation: Optional[UInt64]
    var next_stamp: Optional[UInt64]
    var nodes: AtomMap[Node]
    var dependents: AtomMap[AtomSet]
    var sets: Optional[SlotPool[PreparedValues[AtomId]]]
    var memory: Optional[PreparedMemory]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self.gate = BlockingSpinLock()
        self.disposed = False
        self.next_generation = UInt64(1)
        self.next_stamp = UInt64(1)
        self.nodes = AtomMap[Node](memory)
        self.dependents = AtomMap[AtomSet](memory)
        self.sets = None
        self.memory = memory.try_clone()

    def __init__(
        out self,
        *,
        var nodes: AtomMap[Node],
        var dependents: AtomMap[AtomSet],
        var sets: SlotPool[PreparedValues[AtomId]],
    ):
        self.gate = BlockingSpinLock()
        self.disposed = False
        self.next_generation = UInt64(1)
        self.next_stamp = UInt64(1)
        self.nodes = nodes^
        self.dependents = dependents^
        self.sets = sets^
        self.memory = None

    def reset(mut self):
        self.nodes.clear()
        self.dependents.clear()
        self.disposed = False
        self.next_generation = UInt64(1)
        self.next_stamp = UInt64(1)

    def ensure_live(self) raises AtomRegistryError:
        if self.disposed:
            raise AtomRegistryError.disposed()

    def node_index(self, id: AtomId) raises AtomRegistryError -> Int:
        self.ensure_live()
        var index = self.nodes.find(id)
        if index < 0:
            raise AtomRegistryError.missing(id)
        return index

    def stamp(self, id: AtomId) raises AtomRegistryError -> UInt64:
        if not self.next_stamp:
            raise AtomRegistryError.generation_exhausted(id)
        return self.next_stamp.value()

    def advance_stamp(mut self, stamp: UInt64):
        if stamp == UInt64.max:
            self.next_stamp = None
        else:
            self.next_stamp = stamp + 1

    def empty_set(self) raises MemoryError -> AtomSet:
        if self.sets:
            return AtomSet(self.sets.value())
        return AtomSet(self.memory.value())

    def empty_work(self) raises MemoryError -> CacheList[AtomId]:
        if self.sets:
            return CacheList[AtomId](loan=self.sets.value().try_checkout())
        return CacheList[AtomId](self.memory.value())

    def register(
        mut self, id: AtomId, kind: AtomKind
    ) raises AtomRegistryError -> UInt64:
        self.ensure_live()
        if self.nodes.find(id) >= 0:
            raise AtomRegistryError.duplicate(id)
        var dependencies: AtomSet
        var dependents: AtomSet
        var node_key: AtomId
        var reverse_key: AtomId
        try:
            self.nodes.admit(id)
            self.dependents.admit(id)
            dependencies = self.empty_set()
            dependents = self.empty_set()
            node_key = id.try_clone()
            reverse_key = id.try_clone()
        except error:
            raise AtomRegistryError.from_memory(error)
        var owner = self.stamp(id)
        try:
            _ = self.nodes.insert(
                node_key^, Node(kind, dependencies^, None, False, owner, owner)
            )
            _ = self.dependents.insert(reverse_key^, dependents^)
        except error:
            raise AtomRegistryError.from_memory(error)
        self.advance_stamp(owner)
        return owner

    def _walk(
        self, start: AtomId, reverse: Bool, target: AtomId, stop: Bool
    ) raises AtomRegistryError -> Tuple[Bool, AtomSet]:
        var pending: AtomSet
        var visited: AtomSet
        try:
            pending = self.empty_set()
            visited = self.empty_set()
            _ = pending.insert(start.try_clone())
            while len(pending):
                var next = pending.pop_first()
                var current = next.take()
                if stop and current.equals(target):
                    return True, visited^
                if visited.contains(current):
                    continue
                _ = visited.insert(current.try_clone())
                var position = self.nodes.find(current)
                if position < 0:
                    continue
                if reverse:
                    var dependents = self.dependents.find(current)
                    if dependents < 0:
                        continue
                    for index in range(
                        len(self.dependents.at_index(dependents))
                    ):
                        ref id = self.dependents.at_index(dependents).at(index)
                        if not visited.contains(id):
                            _ = pending.insert(id.try_clone())
                else:
                    for index in range(
                        len(self.nodes.at_index(position).dependencies)
                    ):
                        ref id = self.nodes.at_index(position).dependencies.at(
                            index
                        )
                        if not visited.contains(id):
                            _ = pending.insert(id.try_clone())
            return False, visited^
        except error:
            raise AtomRegistryError.from_memory(error)

    def walk(
        self, start: AtomId, reverse: Bool
    ) raises AtomRegistryError -> AtomSet:
        var found, visited = self._walk(start, reverse, start, False)
        _ = found
        return visited^

    def reaches(
        self, start: AtomId, target: AtomId
    ) raises AtomRegistryError -> Bool:
        var found, visited = self._walk(start, False, target, True)
        _ = visited^
        return found

    def validate_dependencies(
        self, id: AtomId, proposed: AtomSet
    ) raises AtomRegistryError:
        for index in range(len(proposed)):
            ref dependency = proposed.at(index)
            if self.nodes.find(dependency) < 0:
                raise AtomRegistryError.missing(dependency)
            if dependency.equals(id) or self.reaches(dependency, id):
                raise AtomRegistryError.dependency_cycle(id, dependency)

    def install_dependencies(
        mut self, id: AtomId, proposed: AtomSet
    ) raises AtomRegistryError:
        var position = self.node_index(id)
        var replacement: AtomSet
        var aliases: CacheList[AtomId]
        try:
            replacement = self.empty_set()
            aliases = self.empty_work()
            for index in range(len(proposed)):
                ref dependency = proposed.at(index)
                var reverse = self.dependents.find(dependency)
                if reverse < 0:
                    raise MemoryError(MemoryError.InvalidLayout)
                self.dependents.at_index(reverse).admit(id)
                _ = replacement.insert(dependency.try_clone())
                if not self.nodes.at_index(position).dependencies.contains(
                    dependency
                ):
                    aliases.append(id.try_clone())
        except error:
            raise AtomRegistryError.from_memory(error)
        # All fallible row growth and identity retains precede the first edge
        # mutation. The admitted alias work row is consumed by transfer below.
        var node = Pointer[Node, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self.nodes.at_index(position)))
        )
        var dependencies = Pointer[AtomSet, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=node[].dependencies))
        )
        var old = dependencies.unsafe_take_pointee()
        dependencies.unsafe_write(replacement^)
        for index in range(len(old)):
            ref dependency = old.at(index)
            if not proposed.contains(dependency):
                var reverse = self.dependents.find(dependency)
                if reverse >= 0:
                    _ = self.dependents.at_index(reverse).remove(id)
        for index in range(len(proposed)):
            ref dependency = proposed.at(index)
            if not old.contains(dependency):
                var reverse = self.dependents.find(dependency)
                var alias = aliases.pop_front()
                try:
                    _ = self.dependents.at_index(reverse).insert(alias.take())
                except error:
                    raise AtomRegistryError.from_memory(error)

    def apply_change(
        mut self, id: AtomId, version: UInt64, affected: AtomSet
    ) raises AtomRegistryError:
        var position = self.node_index(id)
        self.nodes.at_index(position).version = version
        self.advance_stamp(version)
        for index in range(len(affected)):
            ref dependent = affected.at(index)
            if dependent.equals(id):
                continue
            var target = self.nodes.find(dependent)
            if target >= 0:
                self.nodes.at_index(target).invalidated = True
