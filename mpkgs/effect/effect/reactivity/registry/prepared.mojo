"""Finite atom graph transitions commit only through admitted invalidation fanout."""
from std.utils.lock import BlockingScopedLock
from .identity import AtomId, AtomKind
from .error import AtomRegistryError
from .collections import MapEntry, insert_reserved
from .prepared_data import (
    PreparedGraph,
    PreparedNode,
    Edge,
    Observation,
    Work,
    Workspace,
    PreparedAtomRegistryError,
    clear_values,
    contains,
)
from .prepared_memory import (
    PreparedAtomRegistryCapacity,
    PreparedRegistryStorage,
)
from ..prepared_invalidation import (
    PreparedInvalidationRegistry,
    InvalidationKey,
)
from ...memory.storage import (
    MemoryPlan,
    MemoryError,
    SharedSlot,
    WeakSlot,
    SlotPool,
    PoolLease,
    _record,
)
from ...memory.buffer import PreparedValues
from ...cache.index import CacheList
from ...concurrent.pub_sub import PubSubShutdown
from ...core.capture import UnsafeAuditedCapture


@fieldwise_init
struct PreparedAtomOwner(Movable, UnsafeAuditedCapture):
    var _graph: WeakSlot[PreparedGraph]
    var _id: AtomId
    var _stamp: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def id(ref self) -> ref[self] AtomId:
        return self._id

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._graph.try_clone(), self._id.try_clone(), self._stamp)


@fieldwise_init
struct PreparedAtomEvaluation(Movable, UnsafeAuditedCapture):
    var _owner: PreparedAtomOwner
    var _generation: UInt64
    var _observed: PoolLease[PreparedValues[Observation]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __deinit__(deinit self):
        clear_values(self._observed.value())
        _ = self._observed^


@fieldwise_init
struct PreparedAtomDependencies(Movable, Sized):
    var _values: PoolLease[PreparedValues[AtomId]]

    def __deinit__(deinit self):
        clear_values(self._values.value())
        _ = self._values^

    def __len__(self) -> Int:
        return len(self._values.value())

    def as_span(self) -> Span[mut=False, AtomId, origin_of(self)]:
        var values = self._values.value().as_span()
        return Span(
            unsafe_ptr=Pointer[AtomId, origin_of(self)](
                unsafe_from_address=Int(values.unsafe_ptr())
            ),
            length=len(values),
        )

    def take_next(mut self) -> Optional[AtomId]:
        return self._values.value().pop_front()


struct _Guard[origin: ImmOrigin](Movable):
    var _owner: Pointer[SharedSlot[PreparedGraph], Self.origin]
    var pointer: Pointer[PreparedGraph, MutUnsafeUntrackedOrigin]
    var _lock: BlockingScopedLock[origin=MutUnsafeUntrackedOrigin]
    var held: Bool

    def __init__(
        out self, owner: Pointer[SharedSlot[PreparedGraph], Self.origin]
    ):
        self._owner = owner
        self.pointer = owner[]._unsafe_mut_pointer()
        self._lock = BlockingScopedLock(Pointer(to=self.pointer[].gate))
        self._lock.__enter__()
        self.held = True

    def __deinit__(deinit self):
        if self.held:
            self._lock.__exit__()
        _ = self._owner[]

    def release(mut self):
        if self.held:
            self._lock.__exit__()
            self.held = False

    def value(ref self) -> ref[self] PreparedGraph:
        return Pointer[PreparedGraph, origin_of(self)](
            unsafe_from_address=Int(self.pointer)
        )[]


@fieldwise_init
struct _Mutation[origin: ImmOrigin](Movable):
    # Trusted synchronous callback, used only on the publisher's current stack.
    # The gate anchors the graph owner and each pointer's initialized custody.
    var gate: Pointer[_Guard[Self.origin], MutUnsafeUntrackedOrigin]
    var work: Pointer[Work, MutUnsafeUntrackedOrigin]
    var id: Pointer[AtomId, ImmUnsafeUntrackedOrigin]
    var kind: Int
    var stamp: UInt64
    var position: Int
    var install: Bool


def _commit[origin: ImmOrigin](capture: _Mutation[origin]):
    var graph = capture.gate[].pointer
    if capture.kind == 0:
        graph[].install(capture.id[], capture.work[].aliases)
        var position = graph[].find(capture.id[])
        graph[].node(position).invalidated = True
    elif capture.kind == 1:
        if capture.install:
            graph[].install(capture.id[], capture.work[].aliases)
        graph[].mark(capture.id[], capture.stamp, capture.work[].walk)
    else:
        graph[].mark_dependents(capture.id[], capture.work[].walk)
        var index = 0
        while index < len(graph[].edges):
            ref edge = graph[].edges._unsafe_at(index)
            if edge.dependency.equals(capture.id[]) or edge.dependent.equals(
                capture.id[]
            ):
                var retired = CacheList[Edge]._remove(graph[].edges, index)
                _ = retired^
            else:
                index += 1
        var removed = CacheList[MapEntry[PreparedNode]]._remove(
            graph[].nodes, capture.position
        )
        _ = removed^
    # Publication cannot wake a reader until both graph and revision gates
    # are released. No fallible retention occurs in this metadata transition.
    capture.gate[].release()


@fieldwise_init
struct PreparedAtomRegistry(Movable, UnsafeAuditedCapture):
    var _storage: PreparedRegistryStorage
    var _invalidations: PreparedInvalidationRegistry
    var _identity_limit: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedAtomRegistryCapacity,
        invalidations: PreparedInvalidationRegistry,
    ) raises MemoryError -> Self:
        _ = capacity.storage_bytes()
        var retained = invalidations.try_clone()
        return Self(
            PreparedRegistryStorage.prepare(plan, capacity),
            retained^,
            capacity.bytes_per_identity,
        )

    def try_clone(self) raises MemoryError -> Self:
        var storage = PreparedRegistryStorage(
            self._storage.graph.try_clone(),
            self._storage.operations.try_clone(),
            self._storage.evaluations.try_clone(),
            self._storage.snapshots.try_clone(),
        )
        return Self(
            storage^, self._invalidations.try_clone(), self._identity_limit
        )

    def invalidations(ref self) -> ref[self] PreparedInvalidationRegistry:
        return self._invalidations

    def _same(self, owner: PreparedAtomOwner) -> Bool:
        return (
            owner._graph._unsafe_header == self._storage.graph._unsafe_header
            and owner._graph._unsafe_index == self._storage.graph._unsafe_index
            and owner._graph._unsafe_generation
            == _record(
                self._storage.graph._unsafe_header,
                self._storage.graph._unsafe_index,
            )[].generation
        )

    def _check(self, owner: PreparedAtomOwner) raises PreparedAtomRegistryError:
        if not self._same(owner):
            raise PreparedAtomRegistryError.from_registry(
                AtomRegistryError.stale_owner(owner._id)
            )

    def _identity(self, id: AtomId) raises PreparedAtomRegistryError:
        if len(id.as_bytes()) > self._identity_limit:
            raise PreparedAtomRegistryError.from_memory(
                MemoryError(
                    MemoryError.ValueTooLarge,
                    len(id.as_bytes()),
                    self._identity_limit,
                )
            )

    def _guard(ref self) -> _Guard[origin_of(self)]:
        return _Guard(
            Pointer[SharedSlot[PreparedGraph], origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self._storage.graph))
            )
        )

    def _work(self) raises PreparedAtomRegistryError -> Workspace:
        try:
            return Workspace(self._storage.operations.try_checkout())
        except error:
            raise PreparedAtomRegistryError.from_memory(error)

    def _propose(
        self, dependencies: Span[mut=False, AtomId, _], mut work: Work
    ) raises PreparedAtomRegistryError:
        for index in range(len(dependencies)):
            ref id = dependencies[index]
            self._identity(id)
            var position = 0
            while position < len(work.proposed) and work.proposed._unsafe_at(
                position
            ).less(id):
                position += 1
            if position < len(work.proposed) and work.proposed._unsafe_at(
                position
            ).equals(id):
                continue
            if len(work.proposed) == work.proposed.capacity():
                raise PreparedAtomRegistryError.from_memory(
                    MemoryError(MemoryError.CollectionReservationFailed)
                )
            try:
                insert_reserved(work.proposed, position, id.try_clone())
            except error:
                raise PreparedAtomRegistryError.from_memory(error)

    def _aliases(
        self, id: AtomId, mut work: Work
    ) raises PreparedAtomRegistryError:
        try:
            for index in range(len(work.proposed)):
                work.aliases.append(
                    Edge(
                        work.proposed._unsafe_at(index).try_clone(),
                        id.try_clone(),
                    )
                )
        except error:
            raise PreparedAtomRegistryError.from_memory(error)

    def _keys(
        self,
        ids: PreparedValues[AtomId],
        mut keys: PreparedValues[InvalidationKey],
    ) raises PreparedAtomRegistryError:
        try:
            for index in range(len(ids)):
                keys.append(ids._unsafe_at(index).invalidation_key())
        except error:
            raise PreparedAtomRegistryError.from_memory(error)

    def register(
        self, id: AtomId, kind: AtomKind
    ) raises PreparedAtomRegistryError -> PreparedAtomOwner:
        var gate = self._guard()
        gate.value().live()
        var position = gate.value().position(id)
        if position < len(gate.value().nodes) and gate.value().nodes._unsafe_at(
            position
        ).id.equals(id):
            raise PreparedAtomRegistryError.from_registry(
                AtomRegistryError.duplicate(id)
            )
        self._identity(id)
        var stamp = gate.value().stamp(id)
        if len(gate.value().nodes) == gate.value().nodes.capacity():
            raise PreparedAtomRegistryError.from_memory(
                MemoryError(MemoryError.CollectionReservationFailed)
            )
        var owner: PreparedAtomOwner
        var key: AtomId
        try:
            owner = PreparedAtomOwner(
                self._storage.graph.downgrade(), id.try_clone(), stamp
            )
            key = id.try_clone()
            insert_reserved(
                gate.value().nodes,
                position,
                MapEntry[PreparedNode](
                    key^, PreparedNode(kind, stamp, stamp, None, False)
                ),
            )
        except error:
            raise PreparedAtomRegistryError.from_memory(error)
        gate.value().advance(stamp)
        return owner^

    def replace_dependencies(
        self, owner: PreparedAtomOwner, dependencies: Span[mut=False, AtomId, _]
    ) raises PreparedAtomRegistryError:
        self._check(owner)
        var work = self._work()
        self._propose(dependencies, work.value())
        var gate = self._guard()
        var position = gate.value().owned(owner._id, owner._stamp)
        if not gate.value().node(position).kind.is_derived():
            raise PreparedAtomRegistryError.from_registry(
                AtomRegistryError.not_derived(owner._id)
            )
        gate.value().validate(
            owner._id, work.value().proposed, work.value().walk
        )
        self._aliases(owner._id, work.value())
        gate.value().install(owner._id, work.value().aliases)

    def dependencies_of(
        self, owner: PreparedAtomOwner
    ) raises PreparedAtomRegistryError -> PreparedAtomDependencies:
        self._check(owner)
        var gate = self._guard()
        _ = gate.value().owned(owner._id, owner._stamp)
        var result: PreparedAtomDependencies
        try:
            result = PreparedAtomDependencies(
                self._storage.snapshots.try_checkout()
            )
            for index in range(len(gate.value().edges)):
                ref edge = gate.value().edges._unsafe_at(index)
                if edge.dependent.equals(owner._id):
                    result._values.value().append(edge.dependency.try_clone())
        except error:
            raise PreparedAtomRegistryError.from_memory(error)
        return result^

    def begin_evaluation(
        self, owner: PreparedAtomOwner
    ) raises PreparedAtomRegistryError -> PreparedAtomEvaluation:
        self._check(owner)
        var gate = self._guard()
        var position = gate.value().owned(owner._id, owner._stamp)
        if not gate.value().node(position).kind.is_derived():
            raise PreparedAtomRegistryError.from_registry(
                AtomRegistryError.not_derived(owner._id)
            )
        var generation = gate.value().stamp(owner._id)
        var observed: PoolLease[PreparedValues[Observation]]
        var retained: PreparedAtomOwner
        try:
            observed = self._storage.evaluations.try_checkout()
            retained = owner.try_clone()
        except error:
            raise PreparedAtomRegistryError.from_memory(error)
        gate.value().node(position).evaluation = generation
        gate.value().node(position).invalidated = False
        gate.value().advance(generation)
        return PreparedAtomEvaluation(retained^, generation, observed^)

    def observe(
        self,
        mut evaluation: PreparedAtomEvaluation,
        dependency: PreparedAtomOwner,
    ) raises PreparedAtomRegistryError:
        self._check(evaluation._owner)
        self._check(dependency)
        var gate = self._guard()
        var position = gate.value().owned(dependency._id, dependency._stamp)
        var version = gate.value().node(position).version
        for index in range(len(evaluation._observed.value())):
            if (
                evaluation._observed.value()
                ._unsafe_at(index)
                .id.equals(dependency._id)
            ):
                return
        if (
            len(evaluation._observed.value())
            == evaluation._observed.value().capacity()
        ):
            raise PreparedAtomRegistryError.from_memory(
                MemoryError(MemoryError.CollectionReservationFailed)
            )
        try:
            evaluation._observed.value().append(
                Observation(dependency._id.try_clone(), version)
            )
        except error:
            raise PreparedAtomRegistryError.from_memory(error)

    def is_current(self, evaluation: PreparedAtomEvaluation) -> Bool:
        if not self._same(evaluation._owner):
            return False
        var gate = self._guard()
        try:
            var position = gate.value().owned(
                evaluation._owner._id, evaluation._owner._stamp
            )
            return not gate.value().node(
                position
            ).invalidated and gate.value().node(
                position
            ).evaluation == Optional(
                evaluation._generation
            )
        except:
            return False

    def _publish[
        origin: ImmOrigin
    ](
        self,
        mut gate: _Guard[origin],
        mut work: Work,
        id: AtomId,
        kind: Int,
        stamp: UInt64,
        position: Int,
        install: Bool,
    ) raises PreparedAtomRegistryError:
        var capture = _Mutation[origin](
            Pointer[_Guard[origin], MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=gate))
            ),
            Pointer[Work, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=work))
            ),
            Pointer[AtomId, ImmUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=id))
            ),
            kind,
            stamp,
            position,
            install,
        )
        try:
            _ = self._invalidations._unsafe_publish_guarded[
                _Mutation[origin], _commit[origin]
            ](work.keys.as_span().as_imm(), capture^)
        except error:
            raise PreparedAtomRegistryError.from_invalidation(error^)

    def _commit_evaluation(
        self, evaluation: PreparedAtomEvaluation, install_dependencies: Bool
    ) raises PreparedAtomRegistryError -> Bool:
        self._check(evaluation._owner)
        var gate = self._guard()
        gate.value().live()
        var position = gate.value().find(evaluation._owner._id)
        if position < 0:
            raise PreparedAtomRegistryError.from_registry(
                AtomRegistryError.missing(evaluation._owner._id)
            )
        if (
            gate.value().node(position).owner != evaluation._owner._stamp
            or gate.value().node(position).evaluation
            != Optional(evaluation._generation)
            or gate.value().node(position).invalidated
        ):
            return False
        var work = self._work()
        if install_dependencies:
            var observed = evaluation._observed.value().as_span()
            # Observation rows retain first versions; proposed edges are sorted.
            for index in range(len(observed)):
                var insertion = 0
                while insertion < len(
                    work.value().proposed
                ) and work.value().proposed._unsafe_at(insertion).less(
                    observed[index].id
                ):
                    insertion += 1
                try:
                    insert_reserved(
                        work.value().proposed,
                        insertion,
                        observed[index].id.try_clone(),
                    )
                except error:
                    raise PreparedAtomRegistryError.from_memory(error)
            gate.value().validate(
                evaluation._owner._id, work.value().proposed, work.value().walk
            )
            self._aliases(evaluation._owner._id, work.value())
        var current = True
        if install_dependencies:
            for index in range(len(evaluation._observed.value())):
                ref observed = evaluation._observed.value()._unsafe_at(index)
                var target = gate.value().find(observed.id)
                if (
                    target < 0
                    or gate.value().node(target).version != observed.version
                ):
                    current = False
        if not current:
            self._keys(work.value().proposed, work.value().keys)
            self._publish(
                gate, work.value(), evaluation._owner._id, 0, 0, position, True
            )
            return False
        var stamp = gate.value().stamp(evaluation._owner._id)
        gate.value().walk(evaluation._owner._id, True, work.value().walk)
        self._keys(work.value().walk, work.value().keys)
        self._publish(
            gate,
            work.value(),
            evaluation._owner._id,
            1,
            stamp,
            position,
            install_dependencies,
        )
        return True

    def commit_evaluation(
        self, var evaluation: PreparedAtomEvaluation
    ) raises PreparedAtomRegistryError -> Bool:
        return self._commit_evaluation(evaluation, True)

    def commit_evaluation_without_dependencies(
        self, var evaluation: PreparedAtomEvaluation
    ) raises PreparedAtomRegistryError -> Bool:
        return self._commit_evaluation(evaluation, False)

    def changed(
        self, owner: PreparedAtomOwner
    ) raises PreparedAtomRegistryError:
        self._check(owner)
        var gate = self._guard()
        _ = gate.value().owned(owner._id, owner._stamp)
        var stamp = gate.value().stamp(owner._id)
        var work = self._work()
        gate.value().walk(owner._id, True, work.value().walk)
        self._keys(work.value().walk, work.value().keys)
        self._publish(gate, work.value(), owner._id, 1, stamp, 0, False)

    def remove(
        self, owner: PreparedAtomOwner
    ) raises PreparedAtomRegistryError -> Bool:
        self._check(owner)
        var gate = self._guard()
        gate.value().live()
        var position = gate.value().find(owner._id)
        if position < 0 or gate.value().node(position).owner != owner._stamp:
            return False
        var work = self._work()
        gate.value().walk(owner._id, True, work.value().walk)
        self._keys(work.value().walk, work.value().keys)
        self._publish(gate, work.value(), owner._id, 2, 0, position, False)
        return True

    def dispose(
        self, mode: PubSubShutdown
    ) raises PreparedAtomRegistryError -> Bool:
        var gate = self._guard()
        if gate.value().disposed:
            return False
        gate.value().disposed = True
        clear_values(gate.value().edges)
        clear_values(gate.value().nodes)
        gate.release()
        _ = self._invalidations.shutdown_now(mode)
        return True
