"""Reusable resource descriptions evaluated under an existing activation owner."""
from .typed import ClusterOwner
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ..scope.shared import SharedScope


@fieldwise_init
struct _Invocation[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable):
    var plan: EntityResourcePlan[Self.A, Self.E, Self.R]
    var scope: SharedScope[Self.E]
    var owner: ClusterOwner


def _evaluate[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](capture: _Invocation[A, E, R], var unit: NoneType, mut env: R) -> Effect[
    A, E, R
]:
    return capture.plan._invoke.value()(
        capture.plan._factory.value()._unsafe_data(),
        capture.scope,
        capture.owner,
    )


@fieldwise_init
struct EntityResourcePlan[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Value = Self.A
    comptime Error = Self.E
    comptime Environment = Self.R
    var _factory: Optional[SharedErasedLease]
    var _invoke: Optional[
        def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin],
            SharedScope[Self.E],
            ClusterOwner,
        ) thin -> Effect[Self.A, Self.E, Self.R]
    ]
    var _construction: Optional[EffectConstruction[Self.E, Self.R]]
    var _on_memory: def(MemoryError) thin -> Self.E
    var _refusal: Optional[MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        # new pairs this exact thunk with an admitted, checked owned F.

    @staticmethod
    def new[
        F: def(SharedScope[Self.E], ClusterOwner) -> Effect[
            Self.A, Self.E, Self.R
        ]
    ](
        var factory: F, construction: EffectConstruction[Self.E, Self.R]
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        var selected = construction.try_clone()
        return Self(
            construction.memory()
            .reserve[F]()
            .initialize(factory^)
            .erase()
            .share(),
            Self._call[F],
            selected^,
            construction._on_memory,
            None,
        )

    @staticmethod
    def _call[
        F: def(SharedScope[Self.E], ClusterOwner) -> Effect[
            Self.A, Self.E, Self.R
        ]
    ](
        owner: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        scope: SharedScope[Self.E],
        activation: ClusterOwner,
    ) -> Effect[Self.A, Self.E, Self.R]:
        return owner.unsafe_bitcast[F]()[](scope, activation)

    def construction(
        ref self,
    ) -> ref[self._construction.value()] EffectConstruction[Self.E, Self.R]:
        return self._construction.value()

    @staticmethod
    def refused(
        var error: MemoryError, on_memory: def(MemoryError) thin -> Self.E
    ) -> Self:
        return Self(None, None, None, on_memory, Optional(error^))

    def clone_or_refused(self) -> Self:
        try:
            return self.try_clone()
        except error:
            return Self.refused(error^, self._on_memory)

    def try_clone(self) raises MemoryError -> Self:
        if self._refusal:
            return Self.refused(self._refusal.value().copy(), self._on_memory)
        return Self(
            self._factory.value().try_clone(),
            self._invoke,
            self._construction.value().try_clone(),
            self._on_memory,
            None,
        )

    def acquire(
        self, scope: SharedScope[Self.E], owner: ClusterOwner
    ) -> Effect[Self.A, Self.E, Self.R]:
        if self._refusal:
            return .refused(self._refusal.value().copy(), self._on_memory)
        try:
            var invocation = _Invocation[Self.A, Self.E, Self.R](
                self.try_clone(), scope.try_clone(), owner.try_clone()
            )
            var deferred = Effect[
                NoneType, Self.E, Self.R
            ].from_result_once_with_storage(
                self._construction.value(),
                Outcome[NoneType, Self.E].success(None),
            )
            return deferred^.flat_map_with_storage[
                _Invocation[Self.A, Self.E, Self.R],
                Self.A,
                _evaluate[Self.A, Self.E, Self.R],
            ](self._construction.value(), invocation^)
        except error:
            return .construction_refused(self._construction.value(), error^)

    @staticmethod
    def from_effect(
        var program: Effect[Self.A, Self.E, Self.R],
        construction: EffectConstruction[Self.E, Self.R],
    ) raises MemoryError -> Self:
        var storage = construction.memory().try_clone()
        var promoted = program.try_clone_recipe(storage)
        return Self.new(
            _Effect[Self.A, Self.E, Self.R](promoted^), construction
        )

    @staticmethod
    def defer[
        F: def() -> Self
    ](
        var factory: F, construction: EffectConstruction[Self.E, Self.R]
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self.new(
            _Defer[Self.A, Self.E, Self.R, F](
                construction.memory().reserve[F]().initialize(factory^).share()
            ),
            construction,
        )

    @staticmethod
    def succeed_with[
        F: def() -> Self.A
    ](
        var value: F, construction: EffectConstruction[Self.E, Self.R]
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self.new(
            _Succeed[Self.A, Self.E, Self.R, F](
                construction.memory().reserve[F]().initialize(value^).share(),
                construction.try_clone(),
            ),
            construction,
        )

    def map[
        B: Movable & Deinitable, F: def(var Self.A) -> B
    ](deinit self, var transform: F) raises MemoryError -> EntityResourcePlan[
        B, Self.E, Self.R
    ]:
        return self^._map[B, F](transform^)

    def _map[
        B: Movable & Deinitable, F: def(var Self.A) -> B
    ](deinit self, var transform: F) raises MemoryError -> EntityResourcePlan[
        B, Self.E, Self.R
    ]:
        require_owned_capture[F]()
        if self._refusal:
            return EntityResourcePlan[B, Self.E, Self.R].refused(
                self._refusal.value().copy(), self._on_memory
            )
        var construction = self._construction.value().try_clone()
        var mapper = (
            construction.memory().reserve[F]().initialize(transform^).share()
        )
        return EntityResourcePlan[B, Self.E, Self.R].new(
            _Map[Self.A, B, Self.E, Self.R, F](self^, mapper^), construction
        )

    def flat_map[
        B: Movable & Deinitable,
        F: def(var Self.A) -> EntityResourcePlan[B, Self.E, Self.R],
    ](deinit self, var next: F) raises MemoryError -> EntityResourcePlan[
        B, Self.E, Self.R
    ]:
        require_owned_capture[F]()
        if self._refusal:
            return EntityResourcePlan[B, Self.E, Self.R].refused(
                self._refusal.value().copy(), self._on_memory
            )
        var construction = self._construction.value().try_clone()
        var factory = (
            construction.memory().reserve[F]().initialize(next^).share()
        )
        return EntityResourcePlan[B, Self.E, Self.R].new(
            _FlatMap[Self.A, B, Self.E, Self.R, F](self^, factory^),
            construction,
        )

    def map_error[
        F: Movable & Deinitable, M: def(var Self.E) -> F
    ](
        deinit self,
        source: EffectConstruction[Self.E, Self.R],
        target: EffectConstruction[F, Self.R],
        execution: PreparedScopedExecution[Self.E],
        cleanup: PreparedCleanupConfig[F],
        var mapper: M,
    ) -> EntityResourcePlan[Self.A, F, Self.R]:
        require_owned_capture[M]()
        try:
            var held = target.memory().reserve[M]().initialize(mapper^).share()
            var factory = _MappedPlan[Self.A, Self.E, F, Self.R, M](
                self^,
                source.try_clone(),
                target.try_clone(),
                execution.try_clone(),
                cleanup.try_clone(),
                held^,
            )
            return EntityResourcePlan[Self.A, F, Self.R].new(factory^, target)
        except error:
            return EntityResourcePlan[Self.A, F, Self.R].refused(
                error^, target._on_memory
            )

    @staticmethod
    def from_body[
        F: NativeEntityPlanBodyFactory
    ](var factory: F, construction: EffectConstruction[Self.E, Self.R]) -> Self:
        from .entity_resource_native import from_body

        comptime assert (
            Self.A == F.Value and Self.E == F.Error and Self.R == F.Environment
        ), "native entity plan roles must match"
        var result = from_body(
            factory^,
            rebind[EffectConstruction[F.Error, F.Environment]](construction),
        )
        return rebind_var[Self](result^)


@fieldwise_init
struct _Effect[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable, def(SharedScope[E], ClusterOwner) -> Effect[A, E, R]):
    var program: Effect[Self.A, Self.E, Self.R]

    def __call__(
        self, scope: SharedScope[Self.E], owner: ClusterOwner
    ) -> Effect[Self.A, Self.E, Self.R]:
        try:
            return self.program.try_clone_shared()
        except error:
            return .refused(error^, self.program._on_memory)


@fieldwise_init
struct _Defer[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def() -> EntityResourcePlan[A, E, R],
](Movable, def(SharedScope[E], ClusterOwner) -> Effect[A, E, R]):
    var factory: SharedSlot[Self.F]

    def __call__(
        self, scope: SharedScope[Self.E], owner: ClusterOwner
    ) -> Effect[Self.A, Self.E, Self.R]:
        return self.factory.value()().acquire(scope, owner)


@fieldwise_init
struct _Succeed[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def() -> A,
](Movable, def(SharedScope[E], ClusterOwner) -> Effect[A, E, R]):
    var factory: SharedSlot[Self.F]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    def value(
        factory: SharedSlot[Self.F], mut env: Self.R
    ) -> Exit[Self.A, Self.E]:
        return .success(factory.value()())

    def __call__(
        self, scope: SharedScope[Self.E], owner: ClusterOwner
    ) -> Effect[Self.A, Self.E, Self.R]:
        try:
            return .leaf_reason_with_storage[SharedSlot[Self.F], Self.value](
                self.construction, self.factory.try_clone()
            )
        except error:
            return .construction_refused(self.construction, error^)


@fieldwise_init
struct _Map[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(var A) -> B,
](Movable, def(SharedScope[E], ClusterOwner) -> Effect[B, E, R]):
    var source: EntityResourcePlan[Self.A, Self.E, Self.R]
    var mapper: SharedSlot[Self.F]

    @staticmethod
    def map(mapper: SharedSlot[Self.F], var value: Self.A) -> Self.B:
        return mapper.value()(value^)

    def __call__(
        self, scope: SharedScope[Self.E], owner: ClusterOwner
    ) -> Effect[Self.B, Self.E, Self.R]:
        try:
            return self.source.acquire(scope, owner).map_with_storage[
                SharedSlot[Self.F], Self.B, Self.map
            ](self.source.construction(), self.mapper.try_clone())
        except error:
            return .construction_refused(self.source.construction(), error^)


@fieldwise_init
struct _Next[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(var A) -> EntityResourcePlan[B, E, R],
](Movable):
    var factory: SharedSlot[Self.F]
    var scope: SharedScope[Self.E]
    var owner: ClusterOwner


@fieldwise_init
struct _FlatMap[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(var A) -> EntityResourcePlan[B, E, R],
](Movable, def(SharedScope[E], ClusterOwner) -> Effect[B, E, R]):
    var source: EntityResourcePlan[Self.A, Self.E, Self.R]
    var factory: SharedSlot[Self.F]

    @staticmethod
    def next(
        capture: _Next[Self.A, Self.B, Self.E, Self.R, Self.F],
        var value: Self.A,
        mut env: Self.R,
    ) -> Effect[Self.B, Self.E, Self.R]:
        return capture.factory.value()(value^).acquire(
            capture.scope, capture.owner
        )

    def __call__(
        self, scope: SharedScope[Self.E], owner: ClusterOwner
    ) -> Effect[Self.B, Self.E, Self.R]:
        try:
            var next = _Next[Self.A, Self.B, Self.E, Self.R, Self.F](
                self.factory.try_clone(), scope.try_clone(), owner.try_clone()
            )
            return self.source.acquire(scope, owner).flat_map_with_storage[
                _Next[Self.A, Self.B, Self.E, Self.R, Self.F], Self.B, Self.next
            ](self.source.construction(), next^)
        except error:
            return .construction_refused(self.source.construction(), error^)


# Resource callbacks run in one explicitly owned Inner environment. The outer
# activation driver owns its scope and this environment until passivation.
from std.utils import Variant
from std.builtin.rebind import rebind, rebind_var
from .activation_table import HasClusterActivationStore
from .types import ClusterAddress as RawAddress
from ..core.identity import _ErasedIdentity
from ..core.shared_environment import SharedEnvironment
from ..core.outcome import FailureReason, PrimaryOutcome, Defect
from ..core.defect import LibraryDefect
from ..runtime.poll import PendingOperation, RunContext
from ..scope.owner import ResourceValue
from ..scope.resource import (
    ResourceBinding,
    ResourceAdmission,
    _OwnedEffectAcquire,
    _ReleaseEnvironment,
)
from ..scope.child import map_program
from ..scope.child import make_child
from ..scope.execution import PreparedScopedExecution
from ..memory.cleanup import PreparedCleanupConfig
from ..time.duration import UtcMillis


@fieldwise_init
struct _ResourceFailure[E: Movable & Deinitable](Movable):
    var value: Self.E


@fieldwise_init
struct _StoreFailure[E: Movable & Deinitable](Movable):
    var value: Self.E


@fieldwise_init
struct _Stale(ImplicitlyCopyable):
    pass


struct EntityResourceError[E: Movable & Deinitable, B: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        _ResourceFailure[Self.E], _StoreFailure[Self.B], _Stale
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()

    @staticmethod
    def resource(var value: Self.E) -> Self:
        return Self(_ResourceFailure[Self.E](value^))

    @staticmethod
    def store(var value: Self.B) -> Self:
        return Self(_StoreFailure[Self.B](value^))

    @staticmethod
    def stale_ownership() -> Self:
        return Self(_Stale())

    def is_stale_ownership(self) -> Bool:
        return self._arm.isa[_Stale]()

    def is_resource(self) -> Bool:
        return self._arm.isa[_ResourceFailure[Self.E]]()

    def is_store(self) -> Bool:
        return self._arm.isa[_StoreFailure[Self.B]]()


@fieldwise_init
struct _ResourceMap[E: Movable & Deinitable, B: Movable & Deinitable](
    Movable, def(var E) -> EntityResourceError[E, B]
):
    def __call__(
        self, var error: Self.E
    ) -> EntityResourceError[Self.E, Self.B]:
        return .resource(error^)


@fieldwise_init
struct EntityResource[
    T: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable, UnsafeAuditedCapture):
    var _acquire: SharedErasedLease
    var _release: SharedErasedLease
    var _get: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], ClusterOwner
    ) thin -> Effect[Self.T, Self.E, Self.R]
    var _put: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], var Self.T
    ) thin -> Effect[NoneType, Self.E, Self.R]
    var _construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        # new alone pairs the two typed thunks with checked F/G allocations.

    @staticmethod
    def new[
        F: def(ClusterOwner) -> Effect[Self.T, Self.E, Self.R],
        G: def(var Self.T) -> Effect[NoneType, Self.E, Self.R],
    ](
        var acquire: F,
        var release: G,
        construction: EffectConstruction[Self.E, Self.R],
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        require_owned_capture[G]()
        return Self(
            construction.memory()
            .reserve[F]()
            .initialize(acquire^)
            .erase()
            .share(),
            construction.memory()
            .reserve[G]()
            .initialize(release^)
            .erase()
            .share(),
            Self._acquire_call[F],
            Self._release_call[G],
            construction.try_clone(),
        )

    @staticmethod
    def _acquire_call[
        F: def(ClusterOwner) -> Effect[Self.T, Self.E, Self.R]
    ](
        owner: Pointer[UInt8, MutUnsafeUntrackedOrigin], activation: ClusterOwner
    ) -> Effect[Self.T, Self.E, Self.R]:
        return owner.unsafe_bitcast[F]()[](activation)

    @staticmethod
    def _release_call[
        G: def(var Self.T) -> Effect[NoneType, Self.E, Self.R]
    ](owner: Pointer[UInt8, MutUnsafeUntrackedOrigin], var value: Self.T) -> Effect[
        NoneType, Self.E, Self.R
    ]:
        return owner.unsafe_bitcast[G]()[](value^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._acquire.try_clone(),
            self._release.try_clone(),
            self._get,
            self._put,
            self._construction.try_clone(),
        )

    def open[
        Inner: HasMemory & HasClusterActivationStore & Deinitable,
        Outer: HasMemory & Deinitable,
        Now: def() -> Effect[UtcMillis, Self.E, Inner],
    ](
        self,
        construction: EffectConstruction[
            EntityResourceError[Self.E, Inner.ActivationStore.Error], Outer
        ],
        cleanup: PreparedCleanupConfig[
            EntityResourceError[Self.E, Inner.ActivationStore.Error]
        ],
        scope: SharedScope[
            EntityResourceError[Self.E, Inner.ActivationStore.Error]
        ],
        owner: ClusterOwner,
        environment: SharedEnvironment[Inner],
        var now: Now,
    ) -> Effect[
        ResourceValue[Self.T],
        EntityResourceError[Self.E, Inner.ActivationStore.Error],
        Outer,
    ]:
        comptime assert (
            Inner == Self.R
        ), "resource callbacks retain their original environment type"
        comptime Machine = _OpenResource[Self.T, Self.E, Inner, Outer, Now]
        try:
            var resource = rebind_var[EntityResource[Self.T, Self.E, Inner]](
                self.try_clone()
            )
            var data = Machine.Data(
                resource^,
                owner.try_clone(),
                environment.try_clone(),
                construction.try_clone(),
                cleanup.try_clone(),
                scope.try_clone(),
                construction.memory().reserve[Now]().initialize(now^).share(),
            )
            var capture = (
                construction.memory()
                .reserve[Machine.Data]()
                .initialize(data^)
                .share()
            )
            var acquired = Effect[
                ResourceValue[Self.T], Machine.Error, Outer
            ].pending_reason_with_storage[
                SharedSlot[Machine.Data], Machine.Admission, Machine._start
            ](
                construction, capture.try_clone()
            )
            return acquired^.flat_map_with_storage[
                SharedSlot[Machine.Data], ResourceValue[Self.T], Machine._fence
            ](construction, capture^)
        except error:
            return .construction_refused(construction, error^)

    def plan[
        Inner: HasMemory & HasClusterActivationStore & Deinitable,
        Outer: HasMemory & Deinitable,
        Now: def() -> Effect[UtcMillis, Self.E, Inner],
    ](
        self,
        construction: EffectConstruction[
            EntityResourceError[Self.E, Inner.ActivationStore.Error], Outer
        ],
        cleanup: PreparedCleanupConfig[
            EntityResourceError[Self.E, Inner.ActivationStore.Error]
        ],
        environment: SharedEnvironment[Inner],
        var now: Now,
    ) -> EntityResourcePlan[
        ResourceValue[Self.T],
        EntityResourceError[Self.E, Inner.ActivationStore.Error],
        Outer,
    ]:
        comptime assert (
            Inner == Self.R
        ), "resource plan must preserve its business environment"
        comptime Factory = _ResourcePlan[Self.T, Self.E, Inner, Outer, Now]
        comptime Plan = EntityResourcePlan[
            ResourceValue[Self.T],
            EntityResourceError[Self.E, Inner.ActivationStore.Error],
            Outer,
        ]
        try:
            var factory = Factory(
                rebind_var[EntityResource[Self.T, Self.E, Inner]](
                    self.try_clone()
                ),
                construction.try_clone(),
                cleanup.try_clone(),
                environment.try_clone(),
                construction.memory().reserve[Now]().initialize(now^).share(),
            )
            return Plan.new(factory^, construction)
        except error:
            return Plan.refused(error^, construction._on_memory)


@fieldwise_init
struct _ResourceShell[R: HasMemory & Deinitable](HasMemory, Movable):
    var controls: PreparedMemory
    var environment: SharedEnvironment[Self.R]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


@fieldwise_init
struct _ReleaseResource[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & Deinitable,
](Movable):
    comptime Error = EntityResourceError[Self.E, Self.R.ActivationStore.Error]
    comptime Shell = _ResourceShell[Self.R]
    var resource: EntityResource[Self.T, Self.E, Self.R]
    var construction: EffectConstruction[Self.Error, Self.Shell]
    var cleanup: PreparedCleanupConfig[Self.Error]
    var environment: SharedEnvironment[Self.R]
    var release_environment: SharedSlot[
        _ReleaseEnvironment[NoneType, Self.Shell]
    ]


def _release_resource[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & Deinitable,
](
    capture: _ReleaseResource[T, E, R],
    var value: T,
    primary: PrimaryOutcome[EntityResourceError[E, R.ActivationStore.Error]],
) raises FailureReason[
    EntityResourceError[E, R.ActivationStore.Error]
] -> _OwnedEffectAcquire[
    NoneType,
    NoneType,
    EntityResourceError[E, R.ActivationStore.Error],
    _ResourceShell[R],
]:
    comptime Error = EntityResourceError[E, R.ActivationStore.Error]
    try:
        var selected = EffectConstruction[Error, R](
            capture.construction.memory().try_clone(),
            capture.construction._on_memory,
        )
        var source = capture.resource._put(
            capture.resource._release._unsafe_data(), value^
        )
        var mapped = map_program(
            source^,
            selected,
            capture.cleanup,
            _ResourceMap[E, R.ActivationStore.Error](),
        )
        var provided = capture.environment.provide(
            mapped^, capture.construction
        )
        return _OwnedEffectAcquire[
            NoneType, NoneType, Error, _ResourceShell[R]
        ](provided^, capture.release_environment.try_clone())
    except error:
        raise FailureReason[Error].expected(
            capture.construction._on_memory(error)
        )


@fieldwise_init
struct _OpenData[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & Deinitable,
    Outer: HasMemory & Deinitable,
    Now: def() -> Effect[UtcMillis, E, R],
](Movable):
    comptime Error = EntityResourceError[Self.E, Self.R.ActivationStore.Error]
    var resource: EntityResource[Self.T, Self.E, Self.R]
    var owner: ClusterOwner
    var environment: SharedEnvironment[Self.R]
    var construction: EffectConstruction[Self.Error, Self.Outer]
    var cleanup: PreparedCleanupConfig[Self.Error]
    var scope: SharedScope[Self.Error]
    var now: SharedSlot[Self.Now]


@fieldwise_init
struct _FenceValue[D: Movable & Deinitable, T: Movable & Deinitable](Movable):
    var data: SharedSlot[Self.D]
    var value: Optional[ResourceValue[Self.T]]


struct _Admission[
    T: Movable & Deinitable,
    EType: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = ResourceValue[Self.T]
    comptime Error = EntityResourceError[
        Self.EType, Self.R.ActivationStore.Error
    ]
    comptime E = FailureReason[Self.Error]
    comptime Shell = _ResourceShell[Self.R]
    comptime Capture = _ReleaseResource[Self.T, Self.EType, Self.R]
    comptime Release = _OwnedEffectAcquire[
        NoneType, NoneType, Self.Error, Self.Shell
    ]
    comptime Binding = ResourceBinding[
        Self.Capture,
        Self.T,
        Self.Error,
        Self.Shell,
        Self.Release,
        _release_resource[Self.T, Self.EType, Self.R],
    ]
    comptime Child = ResourceAdmission[
        Self.Capture,
        Self.T,
        Self.Error,
        Self.Shell,
        Self.Release,
        _release_resource[Self.T, Self.EType, Self.R],
    ].Operation
    var binding: Optional[Self.Binding]
    var shell: Optional[Self.Shell]
    var scope: SharedScope[Self.Error]
    var child: Optional[Self.Child]
    var on_memory: def(MemoryError) thin -> Self.Error

    def __init__(
        out self,
        var binding: Self.Binding,
        var shell: Self.Shell,
        var scope: SharedScope[Self.Error],
        on_memory: def(MemoryError) thin -> Self.Error,
    ):
        self.binding = binding^
        self.shell = shell^
        self.scope = scope^
        self.child = None
        self.on_memory = on_memory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.EType]()
        require_owned_capture[Self.R]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.child:
            self.child.value().request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Error]]:
        if not self.child:
            if not self.binding or not self.shell:
                return None
            var binding = self.binding.take()
            try:
                self.child = binding.admit_scoped(
                    self.scope, self.shell.take(), context
                ).run()
            except error:
                return Exit[Self.A, Self.Error].failure(
                    .expected(self.on_memory(error))
                )
        return self.child.value().poll(context)

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.Error]:
        if self.child:
            return self.child.value().settle_driver_loss_outcome()
        return .failure(self.driver_lost())


struct _OpenResource[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & Deinitable,
    Outer: HasMemory & Deinitable,
    Now: def() -> Effect[UtcMillis, E, R],
]:
    comptime Error = EntityResourceError[Self.E, Self.R.ActivationStore.Error]
    comptime Data = _OpenData[Self.T, Self.E, Self.R, Self.Outer, Self.Now]
    comptime Fence = _FenceValue[Self.Data, Self.T]
    comptime Shell = _ResourceShell[Self.R]
    comptime Admission = _Admission[Self.T, Self.E, Self.R]

    @staticmethod
    def _source(
        capture: SharedSlot[Self.Data], var unit: NoneType, mut env: Self.R
    ) -> Effect[Self.T, Self.E, Self.R]:
        return capture.value().resource._get(
            capture.value().resource._acquire._unsafe_data(),
            capture.value().owner,
        )

    @staticmethod
    def _acquire(
        capture: SharedSlot[Self.Data], mut env: Self.R, context: RunContext
    ) raises MemoryError -> Effect[Self.T, Self.Error, Self.R]:
        ref data = capture.value()
        var source = Effect[
            NoneType, Self.E, Self.R
        ].from_result_once_with_storage(
            data.resource._construction, Outcome[NoneType, Self.E].success(None)
        )
        var deferred = source^.flat_map_with_storage[
            SharedSlot[Self.Data], Self.T, Self._source
        ](data.resource._construction, capture.try_clone())
        var selected = EffectConstruction[Self.Error, Self.R](
            data.construction.memory().try_clone(), data.construction._on_memory
        )
        return map_program(
            deferred^,
            selected,
            data.cleanup,
            _ResourceMap[Self.E, Self.R.ActivationStore.Error](),
        )

    @staticmethod
    def _start(
        capture: SharedSlot[Self.Data], mut env: Self.Outer, context: RunContext
    ) raises MemoryError -> Self.Admission:
        ref data = capture.value()
        var memory = data.scope._state.value().memory.try_clone()
        var selected = EffectConstruction[Self.Error, Self.Shell](
            data.construction.memory().try_clone(), data.construction._on_memory
        )
        var shell = Self.Shell(memory.try_clone(), data.environment.try_clone())
        var release_environment = (
            memory.reserve[_ReleaseEnvironment[NoneType, Self.Shell]]()
            .initialize(
                _ReleaseEnvironment[NoneType, Self.Shell](
                    memory.reserve[NoneType]().initialize(None).share(),
                    Self.Shell(
                        memory.try_clone(), data.environment.try_clone()
                    ),
                )
            )
            .share()
        )
        var release = _ReleaseResource[Self.T, Self.E, Self.R](
            data.resource.try_clone(),
            selected.try_clone(),
            data.cleanup.try_clone(),
            data.environment.try_clone(),
            release_environment^,
        )
        var source = data.environment.provide_with[
            Self.T, Self.Error, Self.Shell, SharedSlot[Self.Data], Self._acquire
        ](selected, capture.try_clone())
        var binding = Self.Admission.Binding.new(source^, release^, memory)
        return Self.Admission(
            binding^,
            shell^,
            data.scope.try_clone(),
            data.construction._on_memory,
        )

    @staticmethod
    def _now(
        capture: SharedSlot[Self.Fence], mut env: Self.R, context: RunContext
    ) raises MemoryError -> Effect[ResourceValue[Self.T], Self.Error, Self.R]:
        ref data = capture.value().data.value()
        var selected = EffectConstruction[Self.Error, Self.R](
            data.construction.memory().try_clone(), data.construction._on_memory
        )
        var now = data.now.value()()
        var mapped = map_program(
            now^,
            selected,
            data.cleanup,
            _ResourceMap[Self.E, Self.R.ActivationStore.Error](),
        )
        return mapped^.flat_map_with_storage[
            SharedSlot[Self.Fence], ResourceValue[Self.T], Self._checked
        ](selected, capture.try_clone())

    @staticmethod
    def _checked(
        capture: SharedSlot[Self.Fence], var now: UtcMillis, mut env: Self.R
    ) -> Effect[ResourceValue[Self.T], Self.Error, Self.R]:
        ref data = capture.value().data.value()
        var selected: EffectConstruction[Self.Error, Self.R]
        try:
            selected = EffectConstruction[Self.Error, Self.R](
                data.construction.memory().try_clone(),
                data.construction._on_memory,
            )
        except error:
            return .refused(error^, data.construction._on_memory)
        comptime assert (
            Self.R.ActivationStore.Key == _ErasedIdentity
        ), "entity resource requires canonical activation identities"
        var expected: type_of(data.owner.try_clone()._erase())
        try:
            expected = data.owner.try_clone()._erase()
        except error:
            return .construction_refused(selected, error^)
        var status: type_of(
            env.cluster_activation_store().activation_inspect_now(
                rebind[RawAddress[Self.R.ActivationStore.Key]](expected.address)
            )
        )
        try:
            status = env.cluster_activation_store().activation_inspect_now(
                rebind[RawAddress[Self.R.ActivationStore.Key]](expected.address)
            )
        except error:
            return .from_result_once_with_storage(
                selected,
                Outcome[ResourceValue[Self.T], Self.Error].failure(
                    .store(error^)
                ),
            )
        if (
            not status
            or not status.value().phase.is_active()
            or not status.value().lease.owner.equals(
                rebind[type_of(status.value().lease.owner)](expected)
            )
            or now.value() >= Int64(status.value().lease.lease_until)
        ):
            return .from_result_once_with_storage(
                selected,
                Outcome[ResourceValue[Self.T], Self.Error].failure(
                    .stale_ownership()
                ),
            )
        var pointer = capture._unsafe_mut_pointer()
        if not pointer[].value:
            return .die_with_storage(
                selected, Defect.library(LibraryDefect.SyncCallbackConsumed)
            )
        return .from_result_once_with_storage(
            selected,
            Outcome[ResourceValue[Self.T], Self.Error].success(
                pointer[].value.take()
            ),
        )

    @staticmethod
    def _fence(
        capture: SharedSlot[Self.Data],
        var value: ResourceValue[Self.T],
        mut env: Self.Outer,
    ) -> Effect[ResourceValue[Self.T], Self.Error, Self.Outer]:
        ref data = capture.value()
        try:
            var holder = (
                data.construction.memory()
                .reserve[Self.Fence]()
                .initialize(Self.Fence(capture.try_clone(), value^))
                .share()
            )
            return data.environment.provide_with[
                ResourceValue[Self.T],
                Self.Error,
                Self.Outer,
                SharedSlot[Self.Fence],
                Self._now,
            ](data.construction, holder^)
        except error:
            return .construction_refused(data.construction, error^)


@fieldwise_init
struct _SharedMap[
    E: Movable & Deinitable, F: Movable & Deinitable, M: def(var E) -> F
](Movable, def(var E) -> F):
    var mapper: SharedSlot[Self.M]

    def __call__(self, var error: Self.E) -> Self.F:
        return self.mapper.value()(error^)


@fieldwise_init
struct _MappedPlan[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](Movable, def(SharedScope[F], ClusterOwner) -> Effect[A, F, R]):
    var source: EntityResourcePlan[Self.A, Self.E, Self.R]
    var source_storage: EffectConstruction[Self.E, Self.R]
    var target: EffectConstruction[Self.F, Self.R]
    var execution: PreparedScopedExecution[Self.E]
    var cleanup: PreparedCleanupConfig[Self.F]
    var mapper: SharedSlot[Self.M]

    @staticmethod
    def child(
        capture: Tuple[
            EntityResourcePlan[Self.A, Self.E, Self.R],
            ClusterOwner,
            EffectConstruction[Self.F, Self.R],
            PreparedCleanupConfig[Self.F],
            SharedSlot[Self.M],
        ],
        var scope: SharedScope[Self.E],
        mut env: Self.R,
    ) -> Effect[Self.A, Self.F, Self.R]:
        try:
            var source = capture[0].acquire(scope, capture[1])
            return map_program(
                source^,
                capture[2],
                capture[3],
                _SharedMap[Self.E, Self.F, Self.M](capture[4].try_clone()),
            )
        except error:
            return .construction_refused(capture[2], error^)

    def __call__(
        self, parent: SharedScope[Self.F], owner: ClusterOwner
    ) -> Effect[Self.A, Self.F, Self.R]:
        try:
            var child = make_child(
                self.source_storage,
                self.target,
                self.execution,
                parent,
                self.cleanup,
                _SharedMap[Self.E, Self.F, Self.M](self.mapper.try_clone()),
            )
            comptime Capture = Tuple[
                EntityResourcePlan[Self.A, Self.E, Self.R],
                ClusterOwner,
                EffectConstruction[Self.F, Self.R],
                PreparedCleanupConfig[Self.F],
                SharedSlot[Self.M],
            ]
            var capture = Capture(
                self.source.try_clone(),
                owner.try_clone(),
                self.target.try_clone(),
                self.cleanup.try_clone(),
                self.mapper.try_clone(),
            )
            return child^.flat_map_with_storage[Capture, Self.A, Self.child](
                self.target, capture^
            )
        except error:
            return .construction_refused(self.target, error^)


@fieldwise_init
struct _NowAlias[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def() -> Effect[UtcMillis, E, R],
](Movable, def() -> Effect[UtcMillis, E, R]):
    var factory: SharedSlot[Self.F]

    def __call__(self) -> Effect[UtcMillis, Self.E, Self.R]:
        return self.factory.value()()


@fieldwise_init
struct _ResourcePlan[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasClusterActivationStore & Deinitable,
    Outer: HasMemory & Deinitable,
    Now: def() -> Effect[UtcMillis, E, R],
](
    Movable,
    def(
        SharedScope[EntityResourceError[E, R.ActivationStore.Error]],
        ClusterOwner,
    ) -> Effect[
        ResourceValue[T], EntityResourceError[E, R.ActivationStore.Error], Outer
    ],
):
    comptime Error = EntityResourceError[Self.E, Self.R.ActivationStore.Error]
    var resource: EntityResource[Self.T, Self.E, Self.R]
    var target: EffectConstruction[Self.Error, Self.Outer]
    var cleanup: PreparedCleanupConfig[Self.Error]
    var environment: SharedEnvironment[Self.R]
    var now: SharedSlot[Self.Now]

    def __call__(
        self, scope: SharedScope[Self.Error], owner: ClusterOwner
    ) -> Effect[ResourceValue[Self.T], Self.Error, Self.Outer]:
        try:
            return self.resource.open[
                Self.R, Self.Outer, _NowAlias[Self.E, Self.R, Self.Now]
            ](
                self.target,
                self.cleanup,
                scope,
                owner,
                self.environment,
                _NowAlias[Self.E, Self.R, Self.Now](self.now.try_clone()),
            )
        except error:
            return .construction_refused(self.target, error^)


from .entity_resource_native import NativeEntityPlanBodyFactory
