"""Reusable acquisition/release descriptions over the canonical scope engine."""
from .acquisition import (
    _acquire_effect_in_scope_shared,
    _acquire_effect_in_scope_shared_with_storage,
    ResourceAcquisition,
)
from .layout import effect_acquisition_execution_layout
from ..memory.layout import MemoryLayout
from .owner import ResourceValue, _ScopeMetadata
from .shared import SharedScope
from .execution import PreparedScopedExecution
from .scoped import scoped, scoped_with_storage, _ScopedRun
from ..core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    Exit,
    _GraphState,
)
from ..core.outcome import PrimaryOutcome, FailureReason, Refusal, Defect
from ..core.defect import LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..runtime.poll import (
    PendingOperation,
    RunContext,
    ComposedOperation,
    _ContinuationBorrow,
)


struct ResourceBinding[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
](Movable, UnsafeAuditedCapture):
    comptime A = ResourceValue[Self.T]
    comptime Value = ResourceValue[Self.T]
    comptime Error = Self.E
    comptime Environment = Self.R
    var _acquire: Effect[Self.T, Self.E, Self.R]
    var _release: SharedSlot[Self.C]

    def __init__(
        out self,
        *,
        var unsafe_acquire: Effect[Self.T, Self.E, Self.R],
        var unsafe_release: SharedSlot[Self.C],
    ):
        self._acquire = unsafe_acquire^
        self._release = unsafe_release^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Release]()
        comptime assert (
            Self.Release.A == NoneType
            and Self.Release.E == FailureReason[Self.E]
        ), "release must match binding"

    @staticmethod
    def new(
        var acquisition: Effect[Self.T, Self.E, Self.R],
        var capture: Self.C,
        mut construction: PreparedMemory,
    ) raises MemoryError -> Self:
        """Retain typed release ownership without executing acquisition."""
        Self.audit_capture()
        var shared = acquisition._try_clone_preserving_refusal(construction)
        var held = construction.reserve[Self.C]().initialize(capture^).share()
        return Self(unsafe_acquire=shared^, unsafe_release=held^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_acquire=self._acquire.try_clone_shared(),
            unsafe_release=self._release.try_clone(),
        )

    def acquire_scoped[
        on_memory: def(MemoryError) thin -> Self.E
    ](
        self, scope: SharedScope[Self.E], mut construction: PreparedMemory
    ) -> Effect[ResourceValue[Self.T], Self.E, Self.R]:
        try:
            return _acquire_effect_in_scope_shared[
                Self.C,
                Self.T,
                Self.E,
                Self.R,
                Self.Release,
                Self.release,
                on_memory,
            ](
                self._acquire.try_clone_shared(),
                self._release,
                scope,
                construction,
            )
        except error:
            var refused = Effect[ResourceValue[Self.T], Self.E, Self.R](
                on_memory
            )
            refused._refusal = error^
            return refused^

    def acquire_scoped_with_storage(
        self,
        construction: EffectConstruction[Self.E, Self.R],
        scope: SharedScope[Self.E],
    ) -> Effect[ResourceValue[Self.T], Self.E, Self.R]:
        try:
            return _acquire_effect_in_scope_shared_with_storage[
                Self.C, Self.T, Self.E, Self.R, Self.Release, Self.release
            ](
                construction,
                self._acquire.try_clone_shared(),
                self._release,
                scope,
            )
        except error:
            return Effect[ResourceValue[Self.T], Self.E, Self.R].refused(
                error^, construction._on_memory
            )

    def use_with_storage[
        U: Movable & Deinitable,
        A: Movable & Deinitable,
        use: def(U, var ResourceValue[Self.T], mut Self.R) thin -> Effect[
            A, Self.E, Self.R
        ],
    ](
        self,
        construction: EffectConstruction[Self.E, Self.R],
        var capture: U,
        execution: PreparedScopedExecution[Self.E],
    ) -> Effect[A, Self.E, Self.R]:
        require_owned_capture[U]()
        require_owned_capture[A]()
        Self.audit_capture()
        comptime Recipe = _UseResource[
            Self.C, Self.T, Self.E, Self.R, Self.Release, U, A
        ]
        try:
            var recipe = _prepare_use_recipe[
                Self.C,
                Self.T,
                Self.E,
                Self.R,
                Self.Release,
                Self.release,
                U,
                A,
                use,
            ](self._acquire, self._release, capture^, construction)
            return scoped_with_storage[
                Recipe,
                A,
                Self.E,
                Self.R,
                _start_use_resource[
                    Self.C, Self.T, Self.E, Self.R, Self.Release, U, A
                ],
            ](construction, recipe^, 0, execution.try_clone())
        except error:
            return Effect[A, Self.E, Self.R].refused(
                error^, construction._on_memory
            )

    def admit_scoped(
        self,
        scope: SharedScope[Self.E],
        var environment: Self.R,
        mut context: RunContext,
    ) raises MemoryError -> ResourceAdmission[
        Self.C, Self.T, Self.E, Self.R, Self.Release, Self.release
    ]:
        """Own R and all release controls before an external producer starts.

        The returned single-use token can run the acquisition description or
        settle an already-produced raw Exit through that same admission.
        """
        comptime Held = _ReleaseEnvironment[Self.C, Self.R]
        comptime Acquire = _OwnedEffectAcquire[Self.C, Self.T, Self.E, Self.R]
        comptime Op = ResourceAcquisition[
            Held,
            Self.T,
            Self.E,
            Acquire,
            Self.Release,
            _release_environment[
                Self.C, Self.T, Self.E, Self.R, Self.Release, Self.release
            ],
        ]
        if not scope._state.value().memory._shares_allocation(
            environment.memory()
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var program = self._acquire.try_clone_shared()
        var capture = self._release.try_clone()
        var root = (
            scope._state.value()
            .resource_memory.reserve[Held]()
            .initialize(Held(capture^, environment^))
            .share()
        )
        var admitted = Op._unsafe_prepare(
            scope,
            root,
            root.value().environment.memory(),
            context._cleanup_context(),
        )
        var invocation = root.try_clone()
        var captured = context.try_capture(scope._state.value().resource_memory)
        admitted._acquire = Acquire(program^, invocation^, captured^)
        _ = root^
        return ResourceAdmission[
            Self.C, Self.T, Self.E, Self.R, Self.Release, Self.release
        ](unsafe_operation=admitted^)

    def use_with[
        U: Movable & Deinitable,
        A: Movable & Deinitable,
        use: def(U, var ResourceValue[Self.T], mut Self.R) thin -> Effect[
            A, Self.E, Self.R
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        self,
        var capture: U,
        mut construction: PreparedMemory,
        registration_capacity: Int = 1,
    ) -> Effect[A, Self.E, Self.R]:
        """Pass a checked owning handle; publish only after protected release.
        """
        require_owned_capture[U]()
        require_owned_capture[A]()
        Self.audit_capture()
        comptime Recipe = _UseResource[
            Self.C, Self.T, Self.E, Self.R, Self.Release, U, A
        ]
        try:
            var selected = EffectConstruction[Self.E, Self.R](
                construction.try_clone(), on_memory
            )
            var recipe = _prepare_use_recipe[
                Self.C,
                Self.T,
                Self.E,
                Self.R,
                Self.Release,
                Self.release,
                U,
                A,
                use,
            ](self._acquire, self._release, capture^, selected)
            return scoped_with_storage[
                Recipe,
                A,
                Self.E,
                Self.R,
                _start_use_resource[
                    Self.C, Self.T, Self.E, Self.R, Self.Release, U, A
                ],
            ](selected, recipe^, registration_capacity)
        except error:
            var refused = Effect[A, Self.E, Self.R](on_memory)
            refused._refusal = error^
            return refused^


@fieldwise_init
struct _ReleaseCallback[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    Release: PendingOperation,
](Movable, UnsafeAuditedCapture):
    var capture: SharedSlot[Self.C]
    var apply: def(
        Self.C, var Self.T, PrimaryOutcome[Self.E]
    ) thin raises FailureReason[Self.E] -> Self.Release

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Release]()
        comptime assert (
            Self.Release.A == NoneType
            and Self.Release.E == FailureReason[Self.E]
        ), "release must match binding"


def _runtime_release[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    Release: PendingOperation,
](
    callback: _ReleaseCallback[C, T, E, Release],
    var value: T,
    primary: PrimaryOutcome[E],
) raises FailureReason[E] -> Release:
    return callback.apply(callback.capture.value(), value^, primary)


@fieldwise_init
struct _UseCallback[
    U: Movable & Deinitable,
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var capture: Self.U
    var apply: def(
        Self.U, var ResourceValue[Self.T], mut Self.R
    ) thin -> Effect[Self.A, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.U]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()


@fieldwise_init
struct _UseResource[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Release: PendingOperation,
    U: Movable & Deinitable,
    A: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var acquire: Effect[Self.T, Self.E, Self.R]
    var release: SharedSlot[
        _ReleaseCallback[Self.C, Self.T, Self.E, Self.Release]
    ]
    var capture: SharedSlot[
        _UseCallback[Self.U, Self.T, Self.A, Self.E, Self.R]
    ]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            _ReleaseCallback[Self.C, Self.T, Self.E, Self.Release]
        ]()
        require_owned_capture[
            _UseCallback[Self.U, Self.T, Self.A, Self.E, Self.R]
        ]()


def _prepare_use_recipe[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
    U: Movable & Deinitable,
    A: Movable & Deinitable,
    use: def(U, var ResourceValue[T], mut R) thin -> Effect[A, E, R],
](
    acquire: Effect[T, E, R],
    release_capture: SharedSlot[C],
    var capture: U,
    construction: EffectConstruction[E, R],
) raises MemoryError -> _UseResource[C, T, E, R, Release, U, A]:
    # Both typed callback owners and the continuation are admitted before the
    # acquisition graph can execute. Function values remain runtime fields.
    var program = acquire.try_clone_shared()
    var release_owner = release_capture.try_clone()
    var held_release = (
        construction.memory()
        .reserve[_ReleaseCallback[C, T, E, Release]]()
        .initialize(_ReleaseCallback[C, T, E, Release](release_owner^, release))
        .share()
    )
    var held_use = (
        construction.memory()
        .reserve[_UseCallback[U, T, A, E, R]]()
        .initialize(_UseCallback[U, T, A, E, R](capture^, use))
        .share()
    )
    return _UseResource[C, T, E, R, Release, U, A](
        program^, held_release^, held_use^, construction.try_clone()
    )


def _use_resource[
    U: Movable & Deinitable,
    T: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    owner: SharedSlot[_UseCallback[U, T, A, E, R]],
    var resource: ResourceValue[T],
    mut env: R,
) -> Effect[A, E, R]:
    return owner.value().apply(owner.value().capture, resource^, env)


def _start_use_resource[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Release: PendingOperation,
    U: Movable & Deinitable,
    A: Movable & Deinitable,
](
    recipe: _UseResource[C, T, E, R, Release, U, A],
    scope: SharedScope[E],
    mut env: R,
) raises FailureReason[E] -> Effect[A, E, R]:
    try:
        var callback = recipe.capture.try_clone()
        var program = recipe.acquire.try_clone_shared()
        var acquire = _acquire_effect_in_scope_shared_with_storage[
            _ReleaseCallback[C, T, E, Release],
            T,
            E,
            R,
            Release,
            _runtime_release[C, T, E, Release],
        ](recipe.construction, program^, recipe.release, scope)
        return acquire^.flat_map_with_storage[
            SharedSlot[_UseCallback[U, T, A, E, R]],
            A,
            _use_resource[U, T, A, E, R],
        ](recipe.construction, callback^)
    except error:
        raise FailureReason[E].expected(
            recipe.construction.capacity_error(error)
        )


@fieldwise_init
struct _ReleaseEnvironment[C: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable
):
    var capture: SharedSlot[Self.C]
    var environment: Self.R


def _release_environment[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
](
    capture: _ReleaseEnvironment[C, R], var value: T, primary: PrimaryOutcome[E]
) raises FailureReason[E] -> Release:
    return release(capture.capture.value(), value^, primary)


struct _OwnedEffectAcquire[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    Error: Movable & Deinitable,
    R: HasMemory & Deinitable,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.T
    comptime E = FailureReason[Self.Error]
    var _program: Effect[Self.T, Self.Error, Self.R]
    var _env: SharedSlot[_ReleaseEnvironment[Self.C, Self.R]]
    var _state: _GraphState[Self.T, Self.Error, Self.R]
    var _supplied: Optional[Exit[Self.T, Self.Error]]
    var _context: Optional[RunContext]

    def __init__(
        out self,
        var program: Effect[Self.T, Self.Error, Self.R],
        var env: SharedSlot[_ReleaseEnvironment[Self.C, Self.R]],
        var context: Optional[RunContext] = None,
    ):
        self._program = program^
        self._env = env^
        self._state = _GraphState[Self.T, Self.Error, Self.R]()
        self._supplied = None
        self._context = context^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.Error]()
        require_owned_capture[Self.R]()

    def __deinit__(deinit self):
        _ = self._state^
        _ = self._program^
        _ = self._env^
        _ = self._context^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self._context:
            if self._context.value().mask_depth != 0:
                return
            self._context.value().cancellation_requested = True
        self._state._request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.T, Self.Error]]:
        if self._supplied:
            return self._supplied.take()
        if self._context:
            if context.interrupted():
                self._context.value().cancellation_requested = True
            # Keep the captured execution identity, including its real wake
            # channel. A different observing driver keeps cooperative polling;
            # it must never park on an unrelated channel.
            self._context.value()._wake_armed = False
            var frontier = _ContinuationBorrow(self._context.value(), context)
            var result = self._state._unsafe_poll_acquisition(
                self._program,
                self._env._unsafe_mut_pointer()[].environment,
                self._context.value(),
            )
            _ = frontier^
            context._inherit_readiness(self._context.value())
            return result^
        return self._state._unsafe_poll_acquisition(
            self._program,
            self._env._unsafe_mut_pointer()[].environment,
            context,
        )

    def settle_driver_loss_outcome(mut self) -> Exit[Self.T, Self.Error]:
        if self._supplied:
            return self._supplied.take()
        var settled: Optional[Exit[Self.T, Self.Error]]
        if self._context:
            settled = self._state._unsafe_settle_acquisition_driver_loss(
                self._program,
                self._env._unsafe_mut_pointer()[].environment,
                self._context.value(),
            )
        else:
            settled = self._state._unsafe_settle_acquisition_driver_loss(
                self._program, self._env._unsafe_mut_pointer()[].environment
            )
        if settled:
            return settled.take()
        return Exit[Self.T, Self.Error].failure(self.driver_lost())


struct ResourceAdmission[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
](Movable, UnsafeAuditedCapture):
    comptime Operation = ResourceAcquisition[
        _ReleaseEnvironment[Self.C, Self.R],
        Self.T,
        Self.E,
        _OwnedEffectAcquire[Self.C, Self.T, Self.E, Self.R],
        Self.Release,
        _release_environment[
            Self.C, Self.T, Self.E, Self.R, Self.Release, Self.release
        ],
    ]
    var _operation: Self.Operation

    def __init__(out self, *, var unsafe_operation: Self.Operation):
        self._operation = unsafe_operation^

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Operation.audit_capture()

    def run(deinit self) -> Self.Operation:
        """Consume the admission, then poll its cold acquisition normally."""
        return self._operation^

    def settle(
        deinit self, var acquired: Exit[Self.T, Self.E]
    ) -> Self.Operation:
        """Install a native result without executing the acquisition recipe."""
        self._operation._acquire.value()._supplied = acquired^
        return self._operation^


def resource_binding_execution_layout[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
    U: Movable & Deinitable,
    A: Movable & Deinitable,
    use: def(U, var ResourceValue[T], mut R) thin -> Effect[A, E, R],
    on_memory: def(MemoryError) thin -> E,
]() -> MemoryLayout:
    """Binding controls; combine with the acquisition/body producers' demands.
    """
    comptime Recipe = _UseResource[C, T, E, R, Release, U, A]
    comptime ReleaseOwner = _ReleaseCallback[C, T, E, Release]
    comptime UseOwner = _UseCallback[U, T, A, E, R]
    comptime Op = _ScopedRun[Recipe, A, E, R]
    return (
        Effect[A, E, R]
        .pending_execution_layout[Op]()
        .maximum(
            effect_acquisition_execution_layout[
                ReleaseOwner,
                T,
                E,
                R,
                Release,
                _runtime_release[C, T, E, Release],
            ]()
        )
        .maximum(MemoryLayout.of[_ScopeMetadata[E]]())
        .maximum(MemoryLayout.of[Recipe]())
        .maximum(MemoryLayout.of[ReleaseOwner]())
        .maximum(MemoryLayout.of[UseOwner]())
    )


@fieldwise_init
struct _ResourceAccess[T: Movable & Deinitable, C: Movable & Deinitable](
    Movable
):
    var handle: ResourceValue[Self.T]
    var capture: Self.C


def _read_resource[
    T: Movable & Deinitable,
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    read: def(C, T) thin -> A,
](capture: _ResourceAccess[T, C], mut env: R) -> Exit[A, E]:
    def inspect(value: T) {capture} -> A:
        return read(capture.capture, value)

    var observed = capture.handle.with_value(inspect)
    if observed:
        return Exit[A, E].success(observed.take())
    return Exit[A, E].failure(
        FailureReason[E].defected(
            Defect.library(LibraryDefect.ResourceScopeEnded)
        )
    )


def resource_access[
    T: Movable & Deinitable,
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    read: def(C, T) thin -> A,
    on_memory: def(MemoryError) thin -> E,
](
    handle: ResourceValue[T], var capture: C, mut construction: PreparedMemory
) -> Effect[A, E, R]:
    """Cold access pins T only during the callback and reports ended scope as a defect.
    """
    require_owned_capture[T]()
    require_owned_capture[C]()
    require_owned_capture[A]()
    try:
        return Effect[A, E, R].leaf_reason[
            _ResourceAccess[T, C],
            _read_resource[T, C, A, E, R, read],
            on_memory,
        ](_ResourceAccess[T, C](handle.try_clone(), capture^), construction)
    except error:
        var refused = Effect[A, E, R](on_memory)
        refused._refusal = error^
        return refused^


def resource_admission_execution_layout[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
]() -> MemoryLayout:
    """Owned R cell plus acquisition, finalizer and terminal controls."""
    comptime Held = _ReleaseEnvironment[C, R]
    comptime Op = ResourceAdmission[C, T, E, R, Release, release].Operation
    return (
        effect_acquisition_execution_layout[
            Held,
            T,
            E,
            R,
            Release,
            _release_environment[C, T, E, R, Release, release],
        ]()
        .maximum(MemoryLayout.of[Held]())
        .maximum(Effect[ResourceValue[T], E, R].pending_execution_layout[Op]())
    )
