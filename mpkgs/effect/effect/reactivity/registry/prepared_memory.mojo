"""Checked physical capacities for the prepared flat-edge registry."""
from std.sys import size_of, align_of
from .identity import AtomId
from .collections import MapEntry
from .prepared_data import PreparedGraph, PreparedNode, Edge, Work, Observation
from ..prepared_invalidation import InvalidationKey
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    SharedSlot,
    SlotPool,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ...memory.buffer import PreparedValues
from ...cache.index import _row_bytes, _prepare_rows
from ...core.capture import UnsafeAuditedCapture


def _bytes[
    T: Movable & Deinitable
](count: Int, width: Int) raises MemoryError -> Int:
    return PreparedMemory.storage_bytes(
        count,
        max(1, _checked_mul(width, size_of[T]())),
        max(CACHE_LINE_ALIGNMENT, align_of[T]()),
    )


@fieldwise_init
struct PreparedAtomRegistryCapacity(ImplicitlyCopyable):
    var atoms: Int
    var edges: Int
    var dependencies: Int
    var operations: Int
    var evaluations: Int
    var snapshots: Int
    var bytes_per_identity: Int

    def validate(self) raises MemoryError:
        if (
            self.atoms <= 0
            or self.edges <= 0
            or self.dependencies <= 0
            or self.operations <= 0
            or self.evaluations <= 0
            or self.snapshots <= 0
            or self.bytes_per_identity < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)

    def storage_bytes(self) raises MemoryError -> Int:
        self.validate()
        var total = _bytes[PreparedGraph](1, 1)
        total = _checked_add(
            total, _bytes[MapEntry[PreparedNode]](1, self.atoms)
        )
        total = _checked_add(total, _bytes[Edge](1, self.edges))
        total = _checked_add(total, _bytes[Work](self.operations, 1))
        total = _checked_add(total, _bytes[AtomId](self.operations, self.atoms))
        total = _checked_add(
            total, _bytes[AtomId](self.operations, self.dependencies)
        )
        # Move-only alias staging is actual typed backing, not a logical permit.
        # It makes checked identity retention finish before guarded mutation.
        total = _checked_add(
            total, _bytes[Edge](self.operations, self.dependencies)
        )
        total = _checked_add(
            total,
            _bytes[InvalidationKey](
                self.operations, max(self.atoms, self.dependencies)
            ),
        )
        total = _checked_add(
            total, _row_bytes[Observation](self.evaluations, self.dependencies)
        )
        return _checked_add(
            total, _row_bytes[AtomId](self.snapshots, self.dependencies)
        )


struct _Graph:
    pass


struct _Nodes:
    pass


struct _Edges:
    pass


struct _Work:
    pass


struct _Walk:
    pass


struct _Proposed:
    pass


struct _Aliases:
    pass


struct _Keys:
    pass


struct _Observations:
    pass


struct _Snapshots:
    pass


@fieldwise_init
struct PreparedRegistryStorage(Movable, UnsafeAuditedCapture):
    var graph: SharedSlot[PreparedGraph]
    var operations: SlotPool[Work]
    var evaluations: SlotPool[PreparedValues[Observation]]
    var snapshots: SlotPool[PreparedValues[AtomId]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PreparedAtomRegistryCapacity
    ) raises MemoryError -> Self:
        _ = capacity.storage_bytes()
        var graph = plan.partition(
            Partition[_Graph](
                1,
                size_of[PreparedGraph](),
                max(CACHE_LINE_ALIGNMENT, align_of[PreparedGraph]()),
            )
        )
        var nodes = plan.partition(
            Partition[_Nodes](
                1,
                _checked_mul(capacity.atoms, size_of[MapEntry[PreparedNode]]()),
                max(CACHE_LINE_ALIGNMENT, align_of[MapEntry[PreparedNode]]()),
            )
        )
        var edges = plan.partition(
            Partition[_Edges](
                1,
                _checked_mul(capacity.edges, size_of[Edge]()),
                max(CACHE_LINE_ALIGNMENT, align_of[Edge]()),
            )
        )
        var walks = plan.partition(
            Partition[_Walk](
                capacity.operations,
                _checked_mul(capacity.atoms, size_of[AtomId]()),
                max(CACHE_LINE_ALIGNMENT, align_of[AtomId]()),
            )
        )
        var proposed = plan.partition(
            Partition[_Proposed](
                capacity.operations,
                _checked_mul(capacity.dependencies, size_of[AtomId]()),
                max(CACHE_LINE_ALIGNMENT, align_of[AtomId]()),
            )
        )
        var aliases = plan.partition(
            Partition[_Aliases](
                capacity.operations,
                _checked_mul(capacity.dependencies, size_of[Edge]()),
                max(CACHE_LINE_ALIGNMENT, align_of[Edge]()),
            )
        )
        var keys = plan.partition(
            Partition[_Keys](
                capacity.operations,
                _checked_mul(
                    max(capacity.atoms, capacity.dependencies),
                    size_of[InvalidationKey](),
                ),
                max(CACHE_LINE_ALIGNMENT, align_of[InvalidationKey]()),
            )
        )
        var work = plan.partition(
            Partition[_Work](
                capacity.operations,
                size_of[Work](),
                max(CACHE_LINE_ALIGNMENT, align_of[Work]()),
            )
        )

        def initialize(
            index: Int,
        ) raises MemoryError {capacity, walks, proposed, aliases, keys} -> Work:
            return Work(
                PreparedValues[AtomId](walks._memory, capacity.atoms),
                PreparedValues[AtomId](proposed._memory, capacity.dependencies),
                PreparedValues[Edge](aliases._memory, capacity.dependencies),
                PreparedValues[InvalidationKey](
                    keys._memory, max(capacity.atoms, capacity.dependencies)
                ),
            )

        var operation_pool = work^.prepare_pool[Work](initialize)
        var observations = _prepare_rows[Observation, _Observations](
            plan, capacity.evaluations, capacity.dependencies
        )
        var snapshots = _prepare_rows[AtomId, _Snapshots](
            plan, capacity.snapshots, capacity.dependencies
        )
        var reservation = graph._memory.reserve[PreparedGraph]()
        var value = PreparedGraph(
            PreparedValues[MapEntry[PreparedNode]](
                nodes._memory, capacity.atoms
            ),
            PreparedValues[Edge](edges._memory, capacity.edges),
        )
        return Self(
            reservation^.initialize(value^).share(),
            operation_pool^,
            observations^,
            snapshots^,
        )
