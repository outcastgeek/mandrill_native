"""Typed inert entity/resource declarations over the canonical Cluster APIs."""
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ..cache.index import CacheList
from ..scope.shared import SharedScope
from ..rpc.typed_operation import RpcOperation
from ..rpc.typed_handler import RpcHandler
from ..rpc.wire import RpcEnvelopePolicy
from .typed import ClusterAddress, ClusterOwner
from .identity import ClusterEntityType
from .entity_resource import EntityResourcePlan
from .entity_definition import (
    EntityDefinition,
    ClusterDefinition,
    ClusterDefinitionError,
)
from .entity_dispatcher import (
    EntityDispatcher,
    EntityRegistrationError,
    EntityDispatchError,
)


@fieldwise_init
struct _Bound[
    S: Movable & Deinitable,
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    R: HasMemory,
    F: def(var SharedSlot[S], var Q) -> Effect[A, D, R],
](Movable, def(var Q) -> Effect[A, D, R]):
    var state: SharedSlot[Self.S]
    var callback: SharedSlot[Self.F]
    var construction: EffectConstruction[Self.D, Self.R]

    def __call__(self, var request: Self.Q) -> Effect[Self.A, Self.D, Self.R]:
        try:
            return self.callback.value()(self.state.try_clone(), request^)
        except error:
            return .construction_refused(self.construction, error^)


@fieldwise_init
struct _Entry[S: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var owner: SharedErasedLease
    var register: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        mut EntityDispatcher[Self.R],
        SharedSlot[Self.S],
        ClusterEntityType,
    ) thin raises MemoryError -> Outcome[NoneType, EntityRegistrationError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()


@fieldwise_init
struct _Handler[
    S: Movable & Deinitable,
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(var SharedSlot[S], var Q) -> Effect[A, D, R],
](Movable, UnsafeAuditedCapture):
    var operation: RpcOperation[Self.Q, Self.A, Self.D]
    var callback: SharedSlot[Self.F]
    var construction: EffectConstruction[Self.D, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.F]()
        require_owned_capture[RpcOperation[Self.Q, Self.A, Self.D]]()

    @staticmethod
    def register(
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        mut dispatcher: EntityDispatcher[Self.R],
        state: SharedSlot[Self.S],
        kind: ClusterEntityType,
    ) raises MemoryError -> Outcome[NoneType, EntityRegistrationError]:
        ref source = pointer.unsafe_bitcast[Self]()[]
        var handler = RpcHandler[Self.Q, Self.A, Self.D, Self.R].new(
            source.operation.try_clone(),
            _Bound[Self.S, Self.Q, Self.A, Self.D, Self.R, Self.F](
                state.try_clone(),
                source.callback.try_clone(),
                source.construction.try_clone(),
            ),
            source.construction.memory(),
        )
        return dispatcher.register(kind, handler)


@fieldwise_init
struct _Addressed[
    S: Movable & Deinitable,
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(var SharedSlot[S], var Q) -> Effect[A, D, R],
    Accept: def(ClusterAddress, Q) -> Bool,
](Movable, UnsafeAuditedCapture):
    var source: _Handler[Self.S, Self.Q, Self.A, Self.D, Self.R, Self.F]
    var accepts: SharedSlot[Self.Accept]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Handler[Self.S, Self.Q, Self.A, Self.D, Self.R, Self.F].audit_capture()
        require_owned_capture[Self.Accept]()

    @staticmethod
    def register(
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        mut dispatcher: EntityDispatcher[Self.R],
        state: SharedSlot[Self.S],
        kind: ClusterEntityType,
    ) raises MemoryError -> Outcome[NoneType, EntityRegistrationError]:
        ref source = pointer.unsafe_bitcast[Self]()[]
        var handler = RpcHandler[Self.Q, Self.A, Self.D, Self.R].new(
            source.source.operation.try_clone(),
            _Bound[Self.S, Self.Q, Self.A, Self.D, Self.R, Self.F](
                state.try_clone(),
                source.source.callback.try_clone(),
                source.source.construction.try_clone(),
            ),
            source.source.construction.memory(),
        )
        return dispatcher.register_addressed(
            kind,
            handler,
            _Accept[Self.Q, Self.Accept](source.accepts.try_clone()),
        )


@fieldwise_init
struct _Accept[Q: Movable & Deinitable, F: def(ClusterAddress, Q) -> Bool](
    Movable, def(ClusterAddress, Q) -> Bool
):
    var callback: SharedSlot[Self.F]

    def __call__(self, address: ClusterAddress, request: Self.Q) -> Bool:
        return self.callback.value()(address, request)


@fieldwise_init
struct _Register[S: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable,
    def(
        var SharedSlot[S], RpcEnvelopePolicy
    ) raises MemoryError -> Outcome[
        EntityDispatcher[R], EntityRegistrationError
    ],
):
    var kind: ClusterEntityType
    var handlers: CacheList[_Entry[Self.S, Self.R]]
    var construction: EffectConstruction[EntityDispatchError, Self.R]

    def __call__(
        self, var state: SharedSlot[Self.S], policy: RpcEnvelopePolicy
    ) raises MemoryError -> Outcome[
        EntityDispatcher[Self.R], EntityRegistrationError
    ]:
        var dispatcher = EntityDispatcher[Self.R].new(policy, self.construction)
        for index in range(len(self.handlers)):
            ref handler = self.handlers.get(index)
            var result = handler.register(
                handler.owner._unsafe_data(), dispatcher, state, self.kind
            )
            try:
                _ = result^.take()
            except error:
                return .failure(error^)
        return .success(dispatcher^)


@fieldwise_init
struct EntityBuilder[
    S: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    count: Int,
](Movable):
    var kind: ClusterEntityType
    var resources: EntityResourcePlan[Self.S, Self.E, Self.R]
    var handlers: CacheList[_Entry[Self.S, Self.R]]
    var construction: EffectConstruction[EntityDispatchError, Self.R]

    def handler[
        Q: Movable & Deinitable,
        A: Movable & Deinitable,
        D: Movable & Deinitable,
        F: def(var SharedSlot[Self.S], var Q) -> Effect[A, D, Self.R],
    ](
        deinit self,
        var operation: RpcOperation[Q, A, D],
        var callback: F,
        handler_storage: EffectConstruction[D, Self.R],
    ) raises MemoryError -> EntityBuilder[
        Self.S, Self.E, Self.R, Self.count + 1
    ]:
        require_owned_capture[F]()
        comptime Descriptor = _Handler[Self.S, Q, A, D, Self.R, F]
        var source = Descriptor(
            operation^,
            self.construction.memory()
            .reserve[F]()
            .initialize(callback^)
            .share(),
            handler_storage.try_clone(),
        )
        var owner = (
            self.construction.memory()
            .reserve[Descriptor]()
            .initialize(source^)
            .erase()
            .share()
        )
        self.handlers.append(
            _Entry[Self.S, Self.R](owner^, Descriptor.register)
        )
        return EntityBuilder[Self.S, Self.E, Self.R, Self.count + 1](
            self.kind^, self.resources^, self.handlers^, self.construction^
        )

    def addressed_handler[
        Q: Movable & Deinitable,
        A: Movable & Deinitable,
        D: Movable & Deinitable,
        F: def(var SharedSlot[Self.S], var Q) -> Effect[A, D, Self.R],
        Accept: def(ClusterAddress, Q) -> Bool,
    ](
        deinit self,
        var operation: RpcOperation[Q, A, D],
        var callback: F,
        var accepts: Accept,
        handler_storage: EffectConstruction[D, Self.R],
    ) raises MemoryError -> EntityBuilder[
        Self.S, Self.E, Self.R, Self.count + 1
    ]:
        require_owned_capture[F]()
        require_owned_capture[Accept]()
        comptime Source = _Handler[Self.S, Q, A, D, Self.R, F]
        comptime Descriptor = _Addressed[Self.S, Q, A, D, Self.R, F, Accept]
        var source = Source(
            operation^,
            self.construction.memory()
            .reserve[F]()
            .initialize(callback^)
            .share(),
            handler_storage.try_clone(),
        )
        var accepted = (
            self.construction.memory()
            .reserve[Accept]()
            .initialize(accepts^)
            .share()
        )
        var owner = (
            self.construction.memory()
            .reserve[Descriptor]()
            .initialize(Descriptor(source^, accepted^))
            .erase()
            .share()
        )
        self.handlers.append(
            _Entry[Self.S, Self.R](owner^, Descriptor.register)
        )
        return EntityBuilder[Self.S, Self.E, Self.R, Self.count + 1](
            self.kind^, self.resources^, self.handlers^, self.construction^
        )

    def finish(
        deinit self,
    ) raises MemoryError -> EntityDefinition[Self.S, Self.E, Self.R]:
        comptime assert (
            Self.count > 0
        ), "entity declaration requires a typed handler"
        var identity = self.kind.try_clone()
        var controls = self.construction.memory().try_clone()
        return EntityDefinition[Self.S, Self.E, Self.R].new(
            identity^,
            self.resources^,
            _Register[Self.S, Self.R](
                self.kind^, self.handlers^, self.construction^
            ),
            controls,
        )


def entity[
    S: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    var kind: ClusterEntityType,
    var resources: EntityResourcePlan[S, E, R],
    construction: EffectConstruction[EntityDispatchError, R],
) raises MemoryError -> EntityBuilder[S, E, R, 0]:
    return EntityBuilder[S, E, R, 0](
        kind^,
        resources^,
        CacheList[_Entry[S, R]](construction.memory()),
        construction.try_clone(),
    )


def entity_dispatcher[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Accept: def(ClusterAddress, Q) -> Bool,
](
    policy: RpcEnvelopePolicy,
    kind: ClusterEntityType,
    handler: RpcHandler[Q, A, E, R],
    var accepts: Accept,
    construction: EffectConstruction[EntityDispatchError, R],
) raises MemoryError -> Outcome[EntityDispatcher[R], EntityRegistrationError]:
    return EntityDispatcher[R].from_addressed_handler(
        policy, kind, handler, accepts^, construction
    )


def entity_resource_factory[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(SharedScope[E], ClusterOwner) -> Effect[A, E, R],
](
    construction: EffectConstruction[E, R], var body: F
) raises MemoryError -> EntityResourcePlan[A, E, R]:
    return EntityResourcePlan[A, E, R].new(body^, construction)


def entity_resource_effect[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    construction: EffectConstruction[E, R], var program: Effect[A, E, R]
) raises MemoryError -> EntityResourcePlan[A, E, R]:
    return EntityResourcePlan[A, E, R].from_effect(program^, construction)


@fieldwise_init
struct ClusterBuilder[E: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable
):
    var definition: ClusterDefinition[Self.E, Self.R]

    def entity[
        S: Movable & Deinitable
    ](
        deinit self, var definition: EntityDefinition[S, Self.E, Self.R]
    ) raises MemoryError -> Outcome[Self, ClusterDefinitionError]:
        var result = self.definition.register(definition^)
        try:
            _ = result^.take()
        except error:
            return .failure(error^)
        return .success(self^)

    def dispatcher(
        deinit self,
        var kind: ClusterEntityType,
        var dispatcher: EntityDispatcher[Self.R],
    ) raises MemoryError -> Outcome[Self, ClusterDefinitionError]:
        var result = self.definition.register_dispatcher(kind^, dispatcher^)
        try:
            _ = result^.take()
        except error:
            return .failure(error^)
        return .success(self^)

    def finish(
        deinit self,
    ) -> Outcome[ClusterDefinition[Self.E, Self.R], ClusterDefinitionError]:
        return self.definition^.finish()


def cluster[
    E: Movable & Deinitable, R: HasMemory & Deinitable
](
    policy: RpcEnvelopePolicy, controls: PreparedMemory
) raises MemoryError -> ClusterBuilder[E, R]:
    return ClusterBuilder[E, R](ClusterDefinition[E, R](policy, controls))


from .singleton import ClusterSingleton, SingletonOutcome, SingletonError
from .activation_table import HasClusterActivationStore
from .identity import ActivationId
from ..time.duration import HasWallClock, UtcMillis


def singleton(var address: ClusterAddress) -> ClusterSingleton:
    return ClusterSingleton.new(address^)


def singleton[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock,
    F: def(ClusterOwner) -> Effect[A, B, R],
](
    selected: ClusterSingleton,
    var activation: ActivationId,
    lease_until: UtcMillis,
    var body: F,
    construction: EffectConstruction[
        SingletonError[B, R.ActivationStore.Error, R.WallClockType.Failure], R
    ],
) -> Effect[
    SingletonOutcome[A],
    SingletonError[B, R.ActivationStore.Error, R.WallClockType.Failure],
    R,
]:
    return selected.run[A, B, R, F](
        activation^, lease_until, body^, construction
    )


from .types import AcceptancePolicy, PositiveAttempts, PayloadConflictPolicy
from ..time.schedule import Duration


def acceptance_policy(
    dedup_retention: Duration,
    reply_retention: Duration,
    maximum_attempts: PositiveAttempts,
    payload_conflict: PayloadConflictPolicy,
) -> AcceptancePolicy:
    return AcceptancePolicy.new(
        dedup_retention, reply_retention, maximum_attempts, payload_conflict
    )


from .entity_resource_native import (
    NativeEntityPlanBodyFactory,
    from_body as _entity_resource_body,
)


def entity_resource[
    F: NativeEntityPlanBodyFactory
](
    construction: EffectConstruction[F.Error, F.Environment], var body: F
) -> EntityResourcePlan[F.Value, F.Error, F.Environment]:
    return _entity_resource_body(body^, construction)
