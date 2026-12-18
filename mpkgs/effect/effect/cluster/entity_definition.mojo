"""Resource-aware catalog descriptions and exact-owner live dispatch."""
from std.utils import Variant
from std.builtin.rebind import rebind, rebind_var
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.encoded import EncodedBytes
from ..core.identity import _ErasedIdentity
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ..cache.index import CacheList
from ..rpc.wire import RpcEnvelopePolicy
from ..scope.shared import SharedScope
from ..time.duration import HasWallClock, UtcMillis
from .identity import ClusterEntityType
from .typed import ClusterOwner, ClusterAddress
from .types import SavedReply, ClusterOwner as RawOwner
from .entity_dispatcher import (
    EntityDispatcher,
    EntityRegistrationError,
    EntityDispatchError,
)
from .entity_resource import EntityResourcePlan
from .activation import HasClusterActivationStore
from .activation_table import ActivationPhase


@fieldwise_init
struct _Marker[tag: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Resource[E: Movable & Deinitable](Movable):
    var value: Self.E


@fieldwise_init
struct _Registration(Movable):
    var value: EntityRegistrationError


struct EntityDefinitionError[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arms = Variant[
        _Marker[1], _Resource[Self.E], _Registration, _Marker[4]
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def address_mismatch() -> Self:
        return Self(_Marker[1]())

    @staticmethod
    def resource(var error: Self.E) -> Self:
        return Self(_Resource[Self.E](error^))

    @staticmethod
    def registration(var error: EntityRegistrationError) -> Self:
        return Self(_Registration(error^))

    @staticmethod
    def unknown_entity() -> Self:
        return Self(_Marker[4]())

    def kind(self) -> Int:
        if self._arm.isa[_Marker[1]]():
            return 1
        if self._arm.isa[_Resource[Self.E]]():
            return 2
        if self._arm.isa[_Registration]():
            return 3
        return 4

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


@fieldwise_init
struct _Duplicate(Movable):
    var identity: ClusterEntityType


struct ClusterDefinitionError(Movable):
    var _arm: Variant[_Duplicate, _Marker[2]]

    def __init__(out self, var arm: Variant[_Duplicate, _Marker[2]]):
        self._arm = arm^

    @staticmethod
    def duplicate(var identity: ClusterEntityType) -> Self:
        return Self(_Duplicate(identity^))

    @staticmethod
    def empty() -> Self:
        return Self(_Marker[2]())

    def kind(self) -> Int:
        return 1 if self._arm.isa[_Duplicate]() else 2

    def into_parts(deinit self) -> Variant[_Duplicate, _Marker[2]]:
        return self._arm^


@fieldwise_init
struct _Definition[E: Movable & Deinitable](Movable):
    var value: EntityDefinitionError[Self.E]

    def take(deinit self) -> EntityDefinitionError[Self.E]:
        return self.value^


@fieldwise_init
struct _Store[S: Movable & Deinitable](Movable):
    var value: Self.S


@fieldwise_init
struct _Clock[C: Movable & Deinitable](Movable):
    var value: Self.C


@fieldwise_init
struct _Dispatch(Movable):
    var value: EntityDispatchError


struct EntityActivationError[
    E: Movable & Deinitable, S: Movable & Deinitable, C: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Arms = Variant[
        _Definition[Self.E],
        _Store[Self.S],
        _Clock[Self.C],
        _Marker[4],
        _Marker[5],
        _Dispatch,
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.S]()
        require_owned_capture[Self.C]()

    @staticmethod
    def definition(var error: EntityDefinitionError[Self.E]) -> Self:
        return Self(_Definition[Self.E](error^))

    @staticmethod
    def store(var error: Self.S) -> Self:
        return Self(_Store[Self.S](error^))

    @staticmethod
    def clock(var error: Self.C) -> Self:
        return Self(_Clock[Self.C](error^))

    @staticmethod
    def stale_ownership() -> Self:
        return Self(_Marker[4]())

    @staticmethod
    def address_mismatch() -> Self:
        return Self(_Marker[5]())

    @staticmethod
    def dispatch(var error: EntityDispatchError) -> Self:
        return Self(_Dispatch(error^))

    def kind(self) -> Int:
        if self._arm.isa[_Definition[Self.E]]():
            return 1
        if self._arm.isa[_Store[Self.S]]():
            return 2
        if self._arm.isa[_Clock[Self.C]]():
            return 3
        if self._arm.isa[_Marker[4]]():
            return 4
        if self._arm.isa[_Marker[5]]():
            return 5
        return 6

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


@fieldwise_init
struct _Physical(Movable):
    var error: MemoryError


struct _BuildError[E: Movable & Deinitable](Movable):
    var arm: Variant[_Definition[Self.E], _Physical]

    def __init__(out self, var arm: Variant[_Definition[Self.E], _Physical]):
        self.arm = arm^

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(_Physical(error.copy()))

    @staticmethod
    def logical(var error: EntityDefinitionError[Self.E]) -> Self:
        return Self(_Definition[Self.E](error^))

    def into_parts(deinit self) -> Variant[_Definition[Self.E], _Physical]:
        return self.arm^


def _resource[
    E: Movable & Deinitable
](none: NoneType, var error: E) -> _BuildError[E]:
    return .logical(EntityDefinitionError[E].resource(error^))


@fieldwise_init
struct _Register[
    S: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var SharedSlot[Self.S],
        RpcEnvelopePolicy,
    ) thin raises MemoryError -> Outcome[
        EntityDispatcher[Self.R], EntityRegistrationError
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)

    @staticmethod
    def new[
        F: def(
            var SharedSlot[Self.S], RpcEnvelopePolicy
        ) raises MemoryError -> Outcome[
            EntityDispatcher[Self.R], EntityRegistrationError
        ]
    ](var callback: F, controls: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self(
            controls.reserve[F]().initialize(callback^).erase().share(),
            Self._invoke[F],
        )

    @staticmethod
    def _invoke[
        F: def(
            var SharedSlot[Self.S], RpcEnvelopePolicy
        ) raises MemoryError -> Outcome[
            EntityDispatcher[Self.R], EntityRegistrationError
        ]
    ](
        owner: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var state: SharedSlot[Self.S],
        policy: RpcEnvelopePolicy,
    ) raises MemoryError -> Outcome[
        EntityDispatcher[Self.R], EntityRegistrationError
    ]:
        return owner.unsafe_bitcast[F]()[](state^, policy)


@fieldwise_init
struct _RegistrationBody[
    S: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable):
    var register: _Register[Self.S, Self.E, Self.R]
    var policy: RpcEnvelopePolicy
    var construction: EffectConstruction[_BuildError[Self.E], Self.R]

    @staticmethod
    def apply(
        capture: Self, var state: Self.S, mut env: Self.R
    ) -> Effect[EntityDispatcher[Self.R], _BuildError[Self.E], Self.R]:
        try:
            var owner = (
                capture.construction.memory()
                .reserve[Self.S]()
                .initialize(state^)
                .share()
            )
            var registered = capture.register.invoke(
                capture.register.owner._unsafe_data(), owner^, capture.policy
            )
            var dispatcher: EntityDispatcher[Self.R]
            try:
                dispatcher = registered^.take()
            except error:
                return .from_result_once_with_storage(
                    capture.construction,
                    .failure(
                        _BuildError[Self.E].logical(
                            EntityDefinitionError[Self.E].registration(error^)
                        )
                    ),
                )
            return .from_result_once_with_storage(
                capture.construction, .success(dispatcher^)
            )
        except error:
            return .construction_refused(capture.construction, error^)


@fieldwise_init
struct EntityDefinition[
    S: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable):
    var _type: ClusterEntityType
    var resources: EntityResourcePlan[Self.S, Self.E, Self.R]
    var register: _Register[Self.S, Self.E, Self.R]

    @staticmethod
    def new[
        F: def(
            var SharedSlot[Self.S], RpcEnvelopePolicy
        ) raises MemoryError -> Outcome[
            EntityDispatcher[Self.R], EntityRegistrationError
        ]
    ](
        var entity_type: ClusterEntityType,
        var resources: EntityResourcePlan[Self.S, Self.E, Self.R],
        var register: F,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            entity_type^,
            resources^,
            _Register[Self.S, Self.E, Self.R].new(register^, controls),
        )

    def entity_type(ref self) -> ref[self] ClusterEntityType:
        return self._type

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._type.try_clone(),
            self.resources.try_clone(),
            self.register.try_clone(),
        )

    def activate[
        Runtime: HasMemory
        & HasClusterActivationStore
        & HasWallClock
        & Deinitable
    ](
        self,
        construction: EffectConstruction[
            EntityActivationError[
                Self.E,
                Runtime.ActivationStore.Error,
                Runtime.WallClockType.Failure,
            ],
            Runtime,
        ],
        scope: SharedScope[Self.E],
        owner: ClusterOwner,
        policy: RpcEnvelopePolicy,
    ) -> Effect[
        ActivatedEntity[Runtime],
        EntityActivationError[
            Self.E, Runtime.ActivationStore.Error, Runtime.WallClockType.Failure
        ],
        Runtime,
    ] where (
        Self.R == Runtime
    ):
        comptime Error = EntityActivationError[
            Self.E, Runtime.ActivationStore.Error, Runtime.WallClockType.Failure
        ]
        try:
            var source_storage = EffectConstruction[
                _BuildError[Self.E], Self.R
            ](construction.memory().try_clone(), _BuildError[Self.E].memory)
            var source = self._build(
                scope, owner.try_clone(), policy, source_storage
            )
            var normalized = rebind_var[
                Effect[EntityDispatcher[Runtime], _BuildError[Self.E], Runtime]
            ](source^)
            var mapped = normalized^.map_error_with_storage[
                EffectConstruction[Error, Runtime],
                Error,
                _map_build[Self.E, Runtime],
            ](construction, construction.try_clone())
            return mapped^.flat_map_with_storage[
                _Live[Self.E, Runtime],
                ActivatedEntity[Runtime],
                _Live[Self.E, Runtime].built,
            ](
                construction,
                _Live[Self.E, Runtime](
                    owner.try_clone(), construction.try_clone()
                ),
            )
        except error:
            return .construction_refused(construction, error^)

    def _build(
        self,
        scope: SharedScope[Self.E],
        var owner: ClusterOwner,
        policy: RpcEnvelopePolicy,
        construction: EffectConstruction[_BuildError[Self.E], Self.R],
    ) -> Effect[EntityDispatcher[Self.R], _BuildError[Self.E], Self.R]:
        if not owner.address.entity_type.equals(self._type):
            return .from_result_once_with_storage(
                construction,
                .failure(
                    _BuildError[Self.E].logical(
                        EntityDefinitionError[Self.E].address_mismatch()
                    )
                ),
            )
        try:
            var source = self.resources.acquire(scope, owner)
            var mapped = source^.map_error_with_storage[
                NoneType, _BuildError[Self.E], _resource[Self.E]
            ](construction, None)
            var callback = _RegistrationBody[Self.S, Self.E, Self.R](
                self.register.try_clone(),
                policy.copy(),
                construction.try_clone(),
            )
            return mapped^.flat_map_with_storage[
                type_of(callback),
                EntityDispatcher[Self.R],
                type_of(callback).apply,
            ](construction, callback^)
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _Activation[E: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var identity: ClusterEntityType
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        SharedScope[Self.E],
        var ClusterOwner,
        RpcEnvelopePolicy,
        EffectConstruction[_BuildError[Self.E], Self.R],
    ) thin -> Effect[EntityDispatcher[Self.R], _BuildError[Self.E], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def definition[
        S: Movable & Deinitable
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        scope: SharedScope[Self.E],
        var owner: ClusterOwner,
        policy: RpcEnvelopePolicy,
        construction: EffectConstruction[_BuildError[Self.E], Self.R],
    ) -> Effect[EntityDispatcher[Self.R], _BuildError[Self.E], Self.R]:
        return pointer.unsafe_bitcast[
            EntityDefinition[S, Self.E, Self.R]
        ]()[]._build(scope, owner^, policy, construction)

    @staticmethod
    def dispatcher(
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        scope: SharedScope[Self.E],
        var owner: ClusterOwner,
        policy: RpcEnvelopePolicy,
        construction: EffectConstruction[_BuildError[Self.E], Self.R],
    ) -> Effect[EntityDispatcher[Self.R], _BuildError[Self.E], Self.R]:
        ref entry = pointer.unsafe_bitcast[_Legacy[Self.R]]()[]
        if not owner.address.entity_type.equals(entry.identity):
            return .from_result_once_with_storage(
                construction,
                .failure(
                    _BuildError[Self.E].logical(
                        EntityDefinitionError[Self.E].address_mismatch()
                    )
                ),
            )
        try:
            return .from_result_once_with_storage(
                construction, .success(entry.dispatcher.try_clone())
            )
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _Legacy[R: HasMemory](Movable):
    var identity: ClusterEntityType
    var dispatcher: EntityDispatcher[Self.R]


@fieldwise_init
struct ClusterEntry[E: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable
):
    var _activation: _Activation[Self.E, Self.R]

    @staticmethod
    def definition[
        S: Movable & Deinitable
    ](
        var definition: EntityDefinition[S, Self.E, Self.R],
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        var identity = definition.entity_type().try_clone()
        var owner = (
            controls.reserve[EntityDefinition[S, Self.E, Self.R]]()
            .initialize(definition^)
            .erase()
            .share()
        )
        return Self(
            _Activation[Self.E, Self.R](
                identity^, owner^, _Activation[Self.E, Self.R].definition[S]
            )
        )

    @staticmethod
    def dispatcher(
        var identity: ClusterEntityType,
        var dispatcher: EntityDispatcher[Self.R],
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        var retained = identity.try_clone()
        var owner = (
            controls.reserve[_Legacy[Self.R]]()
            .initialize(_Legacy[Self.R](identity^, dispatcher^))
            .erase()
            .share()
        )
        return Self(
            _Activation[Self.E, Self.R](
                retained^, owner^, _Activation[Self.E, Self.R].dispatcher
            )
        )

    def register_in(
        deinit self, mut catalog: ClusterDefinition[Self.E, Self.R]
    ) raises MemoryError -> Outcome[NoneType, ClusterDefinitionError]:
        return catalog._register(self._activation^)


struct ClusterDefinition[E: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable
):
    var policy: RpcEnvelopePolicy
    var entries: CacheList[_Activation[Self.E, Self.R]]
    var controls: PreparedMemory

    def __init__(
        out self, policy: RpcEnvelopePolicy, controls: PreparedMemory
    ) raises MemoryError:
        self.policy = policy.copy()
        self.entries = CacheList[_Activation[Self.E, Self.R]](controls)
        self.controls = controls.try_clone()

    def register[
        S: Movable & Deinitable
    ](
        mut self, var definition: EntityDefinition[S, Self.E, Self.R]
    ) raises MemoryError -> Outcome[NoneType, ClusterDefinitionError]:
        for index in range(len(self.entries)):
            if self.entries.get(index).identity.equals(
                definition.entity_type()
            ):
                return .failure(
                    ClusterDefinitionError.duplicate(
                        definition.entity_type().try_clone()
                    )
                )
        return (
            ClusterEntry[Self.E, Self.R]
            .definition(definition^, self.controls)
            .register_in(self)
        )

    def register_dispatcher(
        mut self,
        var identity: ClusterEntityType,
        var dispatcher: EntityDispatcher[Self.R],
    ) raises MemoryError -> Outcome[NoneType, ClusterDefinitionError]:
        for index in range(len(self.entries)):
            if self.entries.get(index).identity.equals(identity):
                return .failure(
                    ClusterDefinitionError.duplicate(identity.try_clone())
                )
        return (
            ClusterEntry[Self.E, Self.R]
            .dispatcher(identity^, dispatcher^, self.controls)
            .register_in(self)
        )

    def _register(
        mut self, var entry: _Activation[Self.E, Self.R]
    ) raises MemoryError -> Outcome[NoneType, ClusterDefinitionError]:
        for index in range(len(self.entries)):
            if self.entries.get(index).identity.equals(entry.identity):
                return .failure(
                    ClusterDefinitionError.duplicate(entry.identity.try_clone())
                )
        self.entries.append(entry^)
        return .success(None)

    def finish(deinit self) -> Outcome[Self, ClusterDefinitionError]:
        if len(self.entries) == 0:
            return .failure(ClusterDefinitionError.empty())
        return .success(self^)

    def activate[
        Runtime: HasMemory
        & HasClusterActivationStore
        & HasWallClock
        & Deinitable
    ](
        self,
        construction: EffectConstruction[
            EntityActivationError[
                Self.E,
                Runtime.ActivationStore.Error,
                Runtime.WallClockType.Failure,
            ],
            Runtime,
        ],
        scope: SharedScope[Self.E],
        owner: ClusterOwner,
    ) -> Effect[
        ActivatedEntity[Runtime],
        EntityActivationError[
            Self.E, Runtime.ActivationStore.Error, Runtime.WallClockType.Failure
        ],
        Runtime,
    ] where (
        Self.R == Runtime
    ):
        comptime Error = EntityActivationError[
            Self.E, Runtime.ActivationStore.Error, Runtime.WallClockType.Failure
        ]
        try:
            var source_storage = EffectConstruction[
                _BuildError[Self.E], Self.R
            ](construction.memory().try_clone(), _BuildError[Self.E].memory)
            var source = self._build(scope, owner.try_clone(), source_storage)
            var normalized = rebind_var[
                Effect[EntityDispatcher[Runtime], _BuildError[Self.E], Runtime]
            ](source^)
            var mapped = normalized^.map_error_with_storage[
                EffectConstruction[Error, Runtime],
                Error,
                _map_build[Self.E, Runtime],
            ](construction, construction.try_clone())
            return mapped^.flat_map_with_storage[
                _Live[Self.E, Runtime],
                ActivatedEntity[Runtime],
                _Live[Self.E, Runtime].built,
            ](
                construction,
                _Live[Self.E, Runtime](
                    owner.try_clone(), construction.try_clone()
                ),
            )
        except error:
            return .construction_refused(construction, error^)

    def _build(
        self,
        scope: SharedScope[Self.E],
        var owner: ClusterOwner,
        construction: EffectConstruction[_BuildError[Self.E], Self.R],
    ) -> Effect[EntityDispatcher[Self.R], _BuildError[Self.E], Self.R]:
        for index in range(len(self.entries)):
            ref entry = self.entries.get(index)
            if entry.identity.equals(owner.address.entity_type):
                return entry.invoke(
                    entry.owner._unsafe_data(),
                    scope,
                    owner^,
                    self.policy,
                    construction,
                )
        return .from_result_once_with_storage(
            construction,
            .failure(
                _BuildError[Self.E].logical(
                    EntityDefinitionError[Self.E].unknown_entity()
                )
            ),
        )


struct EntityInfallible(Movable):
    """No first value can be constructed through this owned public interface."""

    def __init__(out self, *, var impossible: Self):
        _ = impossible^


@fieldwise_init
struct ActivatedEntity[R: HasMemory & Deinitable](Movable):
    var dispatcher: EntityDispatcher[Self.R]
    var owner: ClusterOwner

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.dispatcher.try_clone(), self.owner.try_clone())

    def executor[
        Runtime: HasMemory
        & HasClusterActivationStore
        & HasWallClock
        & Deinitable
    ](
        self,
        construction: EffectConstruction[
            EntityActivationError[
                EntityInfallible,
                Runtime.ActivationStore.Error,
                Runtime.WallClockType.Failure,
            ],
            Runtime,
        ],
    ) raises MemoryError -> EntityActivationExecutor[Runtime] where (
        Self.R == Runtime
    ):
        return EntityActivationExecutor[Runtime](
            rebind_var[ActivatedEntity[Runtime]](self.try_clone()),
            construction.try_clone(),
        )

    def execute[
        Runtime: HasMemory
        & HasClusterActivationStore
        & HasWallClock
        & Deinitable
    ](
        self,
        construction: EffectConstruction[
            EntityActivationError[
                EntityInfallible,
                Runtime.ActivationStore.Error,
                Runtime.WallClockType.Failure,
            ],
            Runtime,
        ],
        var address: ClusterAddress,
        var request: EncodedBytes,
    ) -> Effect[
        SavedReply[EncodedBytes],
        EntityActivationError[
            EntityInfallible,
            Runtime.ActivationStore.Error,
            Runtime.WallClockType.Failure,
        ],
        Runtime,
    ] where (
        Self.R == Runtime
    ):
        return _execute[Runtime](
            rebind[ActivatedEntity[Runtime]](self),
            construction,
            address^,
            request^,
        )


def _validate[
    E: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock & Deinitable,
](
    capture: Tuple[
        ClusterOwner,
        EffectConstruction[
            EntityActivationError[
                E, R.ActivationStore.Error, R.WallClockType.Failure
            ],
            R,
        ],
    ],
    mut env: R,
    mut context: RunContext,
) -> Exit[
    NoneType,
    EntityActivationError[E, R.ActivationStore.Error, R.WallClockType.Failure],
]:
    comptime Error = EntityActivationError[
        E, R.ActivationStore.Error, R.WallClockType.Failure
    ]
    comptime assert (
        R.ActivationStore.Key == _ErasedIdentity
    ), "activation store must preserve canonical typed identity roles"
    var now: UtcMillis
    var reading = env.wall_clock().now()
    try:
        now = reading^.take()
    except error:
        return .failure(.expected(Error.clock(error^)))
    var owner: RawOwner[R.ActivationStore.Key]
    try:
        owner = rebind_var[RawOwner[R.ActivationStore.Key]](
            capture[0].try_clone()._erase()
        )
    except error:
        return .failure(.expected(capture[1].capacity_error(error)))
    var status: type_of(
        env.cluster_activation_store().activation_inspect_now(owner.address)
    )
    try:
        status = env.cluster_activation_store().activation_inspect_now(
            owner.address
        )
    except error:
        return .failure(.expected(Error.store(error^)))
    if (
        status
        and status.value().phase.is_active()
        and status.value().lease.owner.equals(owner)
        and now.value() < Int64(status.value().lease.lease_until)
    ):
        return .success(None)
    return .failure(.expected(Error.stale_ownership()))


from ..runtime.poll import RunContext


def _validation[
    E: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock & Deinitable,
](
    owner: ClusterOwner,
    construction: EffectConstruction[
        EntityActivationError[
            E, R.ActivationStore.Error, R.WallClockType.Failure
        ],
        R,
    ],
) -> Effect[
    NoneType,
    EntityActivationError[E, R.ActivationStore.Error, R.WallClockType.Failure],
    R,
]:
    comptime Error = EntityActivationError[
        E, R.ActivationStore.Error, R.WallClockType.Failure
    ]
    try:
        return Effect[NoneType, Error, R].leaf_context_with_storage[
            Tuple[ClusterOwner, EffectConstruction[Error, R]], _validate[E, R]
        ](construction, (owner.try_clone(), construction.try_clone()))
    except error:
        return .construction_refused(construction, error^)


def _map_build[
    E: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock & Deinitable,
](
    construction: EffectConstruction[
        EntityActivationError[
            E, R.ActivationStore.Error, R.WallClockType.Failure
        ],
        R,
    ],
    var error: _BuildError[E],
) -> EntityActivationError[E, R.ActivationStore.Error, R.WallClockType.Failure]:
    var arm = error^.into_parts()
    if arm.isa[_Physical]():
        var physical = arm^.unwrap[_Physical]()
        return construction.capacity_error(physical.error)
    var logical = arm^.unwrap[_Definition[E]]()
    return .definition(logical^.take())


@fieldwise_init
struct _Live[
    E: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & HasWallClock & Deinitable,
](Movable):
    var owner: ClusterOwner
    var construction: EffectConstruction[
        EntityActivationError[
            Self.E, Self.R.ActivationStore.Error, Self.R.WallClockType.Failure
        ],
        Self.R,
    ]

    @staticmethod
    def built(
        capture: Self, var dispatcher: EntityDispatcher[Self.R], mut env: Self.R
    ) -> Effect[
        ActivatedEntity[Self.R],
        EntityActivationError[
            Self.E, Self.R.ActivationStore.Error, Self.R.WallClockType.Failure
        ],
        Self.R,
    ]:
        comptime Error = EntityActivationError[
            Self.E, Self.R.ActivationStore.Error, Self.R.WallClockType.Failure
        ]
        try:
            var active = (
                capture.construction.memory()
                .reserve[ActivatedEntity[Self.R]]()
                .initialize(
                    ActivatedEntity[Self.R](
                        dispatcher^, capture.owner.try_clone()
                    )
                )
                .share()
            )
            var validation = _validation[Self.E, Self.R](
                capture.owner, capture.construction
            )
            return validation^.flat_map_with_storage[
                Tuple[
                    SharedSlot[ActivatedEntity[Self.R]],
                    EffectConstruction[Error, Self.R],
                ],
                ActivatedEntity[Self.R],
                Self.publish,
            ](capture.construction, (active^, capture.construction.try_clone()))
        except error:
            return .construction_refused(capture.construction, error^)

    @staticmethod
    def publish(
        capture: Tuple[
            SharedSlot[ActivatedEntity[Self.R]],
            EffectConstruction[
                EntityActivationError[
                    Self.E,
                    Self.R.ActivationStore.Error,
                    Self.R.WallClockType.Failure,
                ],
                Self.R,
            ],
        ],
        var unit: NoneType,
        mut env: Self.R,
    ) -> Effect[
        ActivatedEntity[Self.R],
        EntityActivationError[
            Self.E, Self.R.ActivationStore.Error, Self.R.WallClockType.Failure
        ],
        Self.R,
    ]:
        try:
            return .from_result_once_with_storage(
                capture[1], .success(capture[0].value().try_clone())
            )
        except error:
            return .construction_refused(capture[1], error^)


@fieldwise_init
struct _Execute[
    R: HasMemory & HasClusterActivationStore & HasWallClock & Deinitable
](Movable):
    var dispatcher: EntityDispatcher[Self.R]
    var address: ClusterAddress
    var request: Effect[
        EncodedBytes,
        EntityActivationError[
            EntityInfallible,
            Self.R.ActivationStore.Error,
            Self.R.WallClockType.Failure,
        ],
        Self.R,
    ]
    var construction: EffectConstruction[
        EntityActivationError[
            EntityInfallible,
            Self.R.ActivationStore.Error,
            Self.R.WallClockType.Failure,
        ],
        Self.R,
    ]

    @staticmethod
    def validated(
        capture: Self, var unit: NoneType, mut env: Self.R
    ) -> Effect[
        SavedReply[EncodedBytes],
        EntityActivationError[
            EntityInfallible,
            Self.R.ActivationStore.Error,
            Self.R.WallClockType.Failure,
        ],
        Self.R,
    ]:
        try:
            var request = capture.request.try_clone_shared()
            return request^.flat_map_with_storage[
                Self, SavedReply[EncodedBytes], Self.dispatch
            ](
                capture.construction,
                Self(
                    capture.dispatcher.try_clone(),
                    capture.address.try_clone(),
                    capture.request.try_clone_shared(),
                    capture.construction.try_clone(),
                ),
            )
        except error:
            return .construction_refused(capture.construction, error^)

    @staticmethod
    def dispatch(
        capture: Self, var request: EncodedBytes, mut env: Self.R
    ) -> Effect[
        SavedReply[EncodedBytes],
        EntityActivationError[
            EntityInfallible,
            Self.R.ActivationStore.Error,
            Self.R.WallClockType.Failure,
        ],
        Self.R,
    ]:
        comptime Error = EntityActivationError[
            EntityInfallible,
            Self.R.ActivationStore.Error,
            Self.R.WallClockType.Failure,
        ]
        try:
            var source = capture.dispatcher.execute(
                capture.address.try_clone(), request^
            )
            return source^.map_error_with_storage[
                NoneType, Error, _dispatch_error[Self.R]
            ](capture.construction, None)
        except error:
            return .construction_refused(capture.construction, error^)


def _dispatch_error[
    R: HasMemory & HasClusterActivationStore & HasWallClock & Deinitable
](none: NoneType, var error: EntityDispatchError) -> EntityActivationError[
    EntityInfallible, R.ActivationStore.Error, R.WallClockType.Failure
]:
    return .dispatch(error^)


def _request(var value: EncodedBytes) -> EncodedBytes:
    return value^


def _execute[
    R: HasMemory & HasClusterActivationStore & HasWallClock & Deinitable
](
    active: ActivatedEntity[R],
    construction: EffectConstruction[
        EntityActivationError[
            EntityInfallible, R.ActivationStore.Error, R.WallClockType.Failure
        ],
        R,
    ],
    var address: ClusterAddress,
    var request: EncodedBytes,
) -> Effect[
    SavedReply[EncodedBytes],
    EntityActivationError[
        EntityInfallible, R.ActivationStore.Error, R.WallClockType.Failure
    ],
    R,
]:
    comptime Error = EntityActivationError[
        EntityInfallible, R.ActivationStore.Error, R.WallClockType.Failure
    ]
    if not address.equals(active.owner.address):
        return .from_result_once_with_storage(
            construction, .failure(Error.address_mismatch())
        )
    try:
        var storage = construction.memory().try_clone()
        var input = Effect[EncodedBytes, Error, R].sync_once_with_storage[
            EncodedBytes, _request
        ](construction, request^)
        var shared_input = input._try_clone_preserving_refusal(storage)
        var capture = _Execute[R](
            active.dispatcher.try_clone(),
            address^,
            shared_input^,
            construction.try_clone(),
        )
        var validation = _validation[EntityInfallible, R](
            active.owner, construction
        )
        return validation^.flat_map_with_storage[
            _Execute[R], SavedReply[EncodedBytes], _Execute[R].validated
        ](construction, capture^)
    except error:
        return .construction_refused(construction, error^)


from .executor import ClusterExecutor


@fieldwise_init
struct EntityActivationExecutor[
    R: HasMemory & HasClusterActivationStore & HasWallClock & Deinitable
](ClusterExecutor, UnsafeAuditedCapture):
    """Selected execution policy paired with the same fenced live dispatcher."""

    comptime Environment = Self.R
    comptime Bytes = EncodedBytes
    comptime Error = EntityActivationError[
        EntityInfallible,
        Self.R.ActivationStore.Error,
        Self.R.WallClockType.Failure,
    ]
    var active: ActivatedEntity[Self.R]
    var construction: EffectConstruction[Self.Error, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ActivatedEntity[Self.R]]()
        require_owned_capture[EffectConstruction[Self.Error, Self.R]]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.active.try_clone(), self.construction.try_clone())

    def execute(
        self, var address: ClusterAddress, var encoded_request: EncodedBytes
    ) -> Effect[SavedReply[EncodedBytes], Self.Error, Self.Environment]:
        return self.active.execute[Self.R](
            self.construction, address^, encoded_request^
        )
