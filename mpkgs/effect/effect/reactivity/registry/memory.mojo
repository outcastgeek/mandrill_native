"""Physical graph-instance storage and last-owner-only graph lease reset."""
from std.utils import Variant
from std.utils.lock import BlockingScopedLock
from std.sys import size_of, align_of
from .identity import AtomId
from .collections import AtomMap, AtomSet, MapEntry
from .graph import Graph, Node
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    SlotPool,
    PoolLease,
    SlotLease,
    SharedSlot,
    MemoryError,
    _Header,
    _checked_add,
    _checked_mul,
)
from ...memory.buffer import PreparedValues
from ...cache.index import _row_bytes, _prepare_rows
from ...core.capture import UnsafeAuditedCapture


@fieldwise_init
struct AtomRegistryMemoryCapacity(ImplicitlyCopyable):
    var instances: Int
    var atoms: Int
    var members_per_set: Int
    var sets_per_instance: Int


struct GraphLeaseOwner(Movable, UnsafeAuditedCapture):
    var _lease: Variant[SlotLease[Graph], PoolLease[Graph]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, *, var ordinary: SlotLease[Graph]):
        self._lease = Variant[SlotLease[Graph], PoolLease[Graph]](ordinary^)

    def __init__(out self, *, var regional: PoolLease[Graph]):
        self._lease = Variant[SlotLease[Graph], PoolLease[Graph]](regional^)

    def value(ref self) -> ref[self] Graph:
        if self._lease.isa[SlotLease[Graph]]():
            return Pointer[Graph, origin_of(self)](
                unsafe_from_address=Int(
                    Pointer(to=self._lease[SlotLease[Graph]].value())
                )
            )[]
        return Pointer[Graph, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self._lease[PoolLease[Graph]].value())
            )
        )[]

    def __deinit__(deinit self):
        if self._lease.isa[PoolLease[Graph]]():
            var graph = Pointer[Graph, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(
                    Pointer(to=self._lease[PoolLease[Graph]].value())
                )
            )
            graph[].reset()
        _ = self._lease^


struct GraphGate[origin: ImmOrigin](Movable):
    var _owner: Pointer[GraphOwner, Self.origin]
    var _pointer: Pointer[Graph, MutUnsafeUntrackedOrigin]
    var _lock: BlockingScopedLock[origin=MutUnsafeUntrackedOrigin]
    var _held: Bool

    def __init__(out self, owner: Pointer[GraphOwner, Self.origin]):
        self._owner = owner
        self._pointer = Pointer[Graph, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=owner[]._owner.value().value()))
        )
        self._lock = BlockingScopedLock(Pointer(to=self._pointer[].gate))
        self._lock.__enter__()
        self._held = True

    def __deinit__(deinit self):
        if self._held:
            self._lock.__exit__()
        _ = self._owner[]

    def value(ref self) -> ref[self] Graph:
        return Pointer[Graph, origin_of(self)](
            unsafe_from_address=Int(self._pointer)
        )[]

    def release(mut self):
        if self._held:
            self._lock.__exit__()
            self._held = False


@fieldwise_init
struct GraphOwner(Movable, UnsafeAuditedCapture):
    var _owner: SharedSlot[GraphLeaseOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def ordinary(memory: PreparedMemory) raises MemoryError -> Self:
        var owner = memory.reserve[GraphLeaseOwner]()
        var graph = memory.reserve[Graph]().initialize(Graph(memory))
        return Self(owner^.initialize(GraphLeaseOwner(ordinary=graph^)).share())

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def same_owner(self, other: Self) -> Bool:
        return Int(Pointer(to=self._owner.value())) == Int(
            Pointer(to=other._owner.value())
        )

    def lock(ref self) -> GraphGate[origin_of(self)]:
        return GraphGate(Pointer(to=self))


struct _Graphs:
    pass


struct _Owners:
    pass


struct _Nodes:
    pass


struct _Reverse:
    pass


struct _Sets:
    pass


@fieldwise_init
struct AtomRegistryMemory(Movable, UnsafeAuditedCapture):
    var _graphs: SlotPool[Graph]
    var _owners: PreparedMemory
    var recipes: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def storage_bytes(
        capacity: AtomRegistryMemoryCapacity,
    ) raises MemoryError -> Int:
        if (
            capacity.instances < 0
            or capacity.atoms < 0
            or capacity.members_per_set < 0
            or capacity.sets_per_instance < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        var graphs = PreparedMemory.storage_bytes(
            capacity.instances,
            size_of[Graph](),
            max(CACHE_LINE_ALIGNMENT, align_of[Graph]()),
        )
        var owners = PreparedMemory.storage_bytes(
            capacity.instances,
            size_of[GraphLeaseOwner](),
            max(CACHE_LINE_ALIGNMENT, align_of[GraphLeaseOwner]()),
        )
        var nodes = PreparedMemory.storage_bytes(
            capacity.instances,
            max(1, _checked_mul(capacity.atoms, size_of[MapEntry[Node]]())),
            max(CACHE_LINE_ALIGNMENT, align_of[MapEntry[Node]]()),
        )
        var reverse = PreparedMemory.storage_bytes(
            capacity.instances,
            max(1, _checked_mul(capacity.atoms, size_of[MapEntry[AtomSet]]())),
            max(CACHE_LINE_ALIGNMENT, align_of[MapEntry[AtomSet]]()),
        )
        var sets = _checked_mul(
            capacity.instances,
            _row_bytes[AtomId](
                capacity.sets_per_instance, capacity.members_per_set
            ),
        )
        return _checked_add(
            _checked_add(graphs, owners),
            _checked_add(_checked_add(nodes, reverse), sets),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: AtomRegistryMemoryCapacity,
        recipes: PreparedMemory,
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity)
        var graphs = plan.partition(
            Partition[_Graphs](
                capacity.instances,
                size_of[Graph](),
                max(CACHE_LINE_ALIGNMENT, align_of[Graph]()),
            )
        )
        var owners = plan.partition(
            Partition[_Owners](
                capacity.instances,
                size_of[GraphLeaseOwner](),
                max(CACHE_LINE_ALIGNMENT, align_of[GraphLeaseOwner]()),
            )
        )
        var nodes = plan.partition(
            Partition[_Nodes](
                capacity.instances,
                max(1, _checked_mul(capacity.atoms, size_of[MapEntry[Node]]())),
                max(CACHE_LINE_ALIGNMENT, align_of[MapEntry[Node]]()),
            )
        )
        var reverse = plan.partition(
            Partition[_Reverse](
                capacity.instances,
                max(
                    1,
                    _checked_mul(capacity.atoms, size_of[MapEntry[AtomSet]]()),
                ),
                max(CACHE_LINE_ALIGNMENT, align_of[MapEntry[AtomSet]]()),
            )
        )

        def initialize(
            index: Int,
        ) raises MemoryError {plan, capacity, nodes, reverse} -> Graph:
            var node_values = PreparedValues[MapEntry[Node]](
                nodes._memory, capacity.atoms
            )
            var reverse_values = PreparedValues[MapEntry[AtomSet]](
                reverse._memory, capacity.atoms
            )
            var sets = _prepare_rows[AtomId, _Sets](
                plan, capacity.sets_per_instance, capacity.members_per_set
            )
            return Graph(
                nodes=AtomMap[Node](prepared=node_values^),
                dependents=AtomMap[AtomSet](prepared=reverse_values^),
                sets=sets^,
            )

        var pool = graphs^.prepare_pool[Graph](initialize)
        return Self(pool^, owners._memory.try_clone(), recipes.try_clone())

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._graphs.try_clone(),
            self._owners.try_clone(),
            self.recipes.try_clone(),
        )

    def checkout(self) raises MemoryError -> GraphOwner:
        var owner = self._owners.reserve[GraphLeaseOwner]()
        var graph = self._graphs.try_checkout()
        return GraphOwner(
            owner^.initialize(GraphLeaseOwner(regional=graph^)).share()
        )
