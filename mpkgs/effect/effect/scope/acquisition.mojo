"""Preadmitted async acquisition with an owning resource handoff."""
from ..core.defect import LibraryDefect
from .owner import (
    ScopeOwner,
    ScopeFinalization,
    ResourceValue,
    _Admission,
    _Finalizer,
    _FinalizerPointer,
    _prepare_resource,
    _CleanupPollContext,
)
from .shared import SharedScope, ScopeEntryPromise
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    _GraphState,
)
from ..core.outcome import (
    Outcome,
    PrimaryOutcome,
    FailureReason,
    Refusal,
    Defect,
    Finalization,
    CleanupCustody,
)
from ..runtime.poll import (
    RunContext,
    PendingOperation,
    ComposedOperation,
    _poll_operation,
)
from ..memory.cleanup import PreparedCleanupConfig, PreparedCleanupReservation
from std.builtin.rebind import rebind_var


trait HasSharedScope(Movable):
    comptime E: Movable & Deinitable

    def shared_scope(self) raises MemoryError -> SharedScope[Self.E]:
        ...


@fieldwise_init
struct _CapturedRelease[C: Movable & Deinitable, Op: PendingOperation](
    Movable, UnsafeAuditedCapture
):
    var capture: SharedSlot[Self.C]
    var operation: Optional[Self.Op]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.Op]()


def _poll_captured[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    C: Movable & Deinitable,
    Op: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Op,
](
    address: _FinalizerPointer,
    primary: PrimaryOutcome[E],
    mut context: RunContext,
) -> Optional[Outcome[NoneType, FailureReason[E]]]:
    comptime assert Op.A == NoneType, "release must return None"
    comptime assert Op.E == FailureReason[E], "release error must match scope"
    var pointer = address.unsafe_bitcast[
        _Finalizer[T, _CapturedRelease[C, Op]]
    ]()
    if not pointer[].release.operation:
        var ready, value = pointer[].begin_take()
        if not ready:
            return None
        if not value:
            return Outcome[NoneType, FailureReason[E]].success(None)
        try:
            pointer[].release.operation = release(
                pointer[].release.capture.value(), value.take(), primary
            )
        except reason:
            return Outcome[NoneType, FailureReason[E]].failure(reason^)
    if pointer[].cleanup_context:
        var protected = _CleanupPollContext(
            Pointer(to=pointer[].cleanup_context.value()), Pointer(to=context)
        )
        var ready = _poll_operation(
            pointer[].release.operation.value(), protected.context()
        )
        _ = protected^
        return rebind_var[Optional[Outcome[NoneType, FailureReason[E]]]](ready^)
    return rebind_var[Optional[Outcome[NoneType, FailureReason[E]]]](
        _poll_operation(pointer[].release.operation.value(), context)
    )


def _lose_captured[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    C: Movable & Deinitable,
    Op: PendingOperation,
](address: _FinalizerPointer) -> Optional[FailureReason[E]]:
    comptime assert Op.E == FailureReason[E], "release error must match scope"
    var pointer = address.unsafe_bitcast[
        _Finalizer[T, _CapturedRelease[C, Op]]
    ]()
    if pointer[].release.operation:
        return rebind_var[FailureReason[E]](
            pointer[].release.operation.value().settle_driver_loss()
        )
    return FailureReason[E].defected(
        Defect.library(LibraryDefect.ScopeCloseDriverDropped)
    )


struct ResourceAcquisition[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    EType: Movable & Deinitable,
    Acquire: PendingOperation,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[EType]) thin raises FailureReason[
        EType
    ] -> Release,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = ResourceValue[Self.T]
    comptime E = FailureReason[Self.EType]
    comptime Stored = _CapturedRelease[Self.C, Self.Release]
    var _admitted: Optional[_Admission[Self.T, Self.EType, Self.Stored]]
    var _promise: Optional[ScopeEntryPromise[Self.EType]]
    var _capture: Optional[SharedSlot[Self.C]]
    var _acquire: Optional[Self.Acquire]
    var _initial: Optional[Self.E]
    var _rejected: ScopeOwner[Self.EType]
    var _report: Optional[ScopeFinalization[Self.EType]]
    var _cleanup_reservation: Optional[PreparedCleanupReservation[Self.EType]]
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.Acquire.A == Self.T
        ), "acquisition value must match resource"
        comptime assert (
            Self.Acquire.E == Self.E
        ), "acquisition error must match scope"
        comptime assert Self.Release.A == NoneType, "release must return None"
        comptime assert (
            Self.Release.E == Self.E
        ), "release error must match scope"
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.EType]()
        require_owned_capture[Self.Acquire]()
        require_owned_capture[Self.Release]()

    def __init__(out self):
        self._admitted = None
        self._promise = None
        self._capture = None
        self._acquire = None
        self._initial = None
        self._rejected = ScopeOwner[Self.EType](suspending_releases=True)
        self._report = None
        self._cleanup_reservation = None
        self._done = False

    def __deinit__(deinit self):
        if not self._done and (Bool(self._acquire) or Bool(self._report)):
            var lost = self.settle_driver_loss()
            _ = lost^

    @staticmethod
    def prepare(
        scope: SharedScope[Self.EType],
        capture: SharedSlot[Self.C],
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        Self.audit_capture()
        return Self._unsafe_prepare(scope, capture, memory)

    @staticmethod
    def _unsafe_prepare(
        scope: SharedScope[Self.EType],
        capture: SharedSlot[Self.C],
        memory: PreparedMemory,
        var cleanup_context: Optional[RunContext] = None,
        var cleanup_reservation: Optional[
            PreparedCleanupReservation[Self.EType]
        ] = None,
    ) raises MemoryError -> Self:
        # Internal borrowed acquisition cursors require the enclosing graph to
        # retain their exact recipe/R owners through this whole operation.
        if not scope._state.value().memory._shares_allocation(memory):
            raise MemoryError(MemoryError.InvalidLayout)
        var result = Self()
        result._cleanup_reservation = cleanup_reservation^
        if cleanup_context:
            result._rejected._cleanup_context = cleanup_context.take()
        elif scope._state.value().cleanup_context:
            result._rejected._cleanup_context = (
                scope._state.value().cleanup_context.value()._cleanup_context()
            )
        result._promise = scope.reserve_entry()
        result._rejected._resource_application_memory = (
            scope._state.value().memory.try_clone()
        )
        var registration = scope._reserve_registration(
            scope._state.value().resource_memory
        )
        result._admitted = _prepare_resource[Self.T, Self.EType, Self.Stored](
            result._rejected,
            scope._state.value().resource_memory,
            unsafe_registration=registration^,
        )
        result._capture = capture.try_clone()
        return result^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if not self._report and self._acquire:
            self._acquire.value().request_interrupt()

    def _install(
        mut self, var value: Self.T
    ) -> Optional[Outcome[Self.A, Self.E]]:
        var view = self._rejected._register(
            self._admitted.take(),
            value^,
            Self.Stored(self._capture.take(), None),
            _poll_captured[
                Self.T, Self.EType, Self.C, Self.Release, Self.release
            ],
            _lose_captured[Self.T, Self.EType, Self.C, Self.Release],
        )
        var output = view^.into_owned()
        var rejected = self._promise.value()._unsafe_commit(
            unsafe_entry=self._rejected._unsafe_head.take()
        )
        self._promise = None
        if not rejected:
            self._cleanup_reservation = None
            self._done = True
            return Outcome[Self.A, Self.E].success(output^)
        self._rejected._unsafe_head = rejected^
        self._report = ScopeFinalization[Self.EType](
            PrimaryOutcome[Self.EType].defected(
                Defect.library(LibraryDefect.ScopeRegistrationClosed)
            )
        )
        return None

    def _finish_rejected(
        mut self, var report: ScopeFinalization[Self.EType]
    ) -> Self.E:
        # This report exists only after a successful acquisition whose entry
        # was rejected. Bound cleanup custody, keeping the original primary.
        if self._cleanup_reservation:
            var primary, cleanups = report^._take_parts()
            var bounded = CleanupCustody[Self.EType]()
            if cleanups.count():
                self._cleanup_reservation.take().append(
                    bounded,
                    Self.E.finalization_failed(
                        Finalization(
                            primary=PrimaryOutcome[Self.EType].succeeded(),
                            transferred_cleanups=cleanups^,
                        )
                    ),
                )
            else:
                self._cleanup_reservation = None
            var normalized = ScopeFinalization[Self.EType](primary^)
            normalized.cleanups = bounded^
            var reason = normalized^.into_reason()
            return reason.take()
        var reason = report^.into_reason()
        return reason.take()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        comptime assert (
            Self.Acquire.A == Self.T
        ), "acquisition value must match resource"
        comptime assert (
            Self.Acquire.E == Self.E
        ), "acquisition error must match scope"
        if self._done:
            return None
        if self._initial:
            self._cleanup_reservation = None
            self._done = True
            return Outcome[Self.A, Self.E].failure(self._initial.take())
        if not self._report:
            var acquired = _poll_operation(self._acquire.value(), context)
            if not acquired:
                return None
            try:
                var value = rebind_var[Self.T](acquired.take().take())
                self._acquire = None
                var installed = self._install(value^)
                if installed:
                    return installed^
            except error:
                self._done = True
                self._promise = None
                self._admitted = None
                self._capture = None
                self._cleanup_reservation = None
                return Outcome[Self.A, Self.E].failure(
                    rebind_var[Self.E](error^)
                )
        if not self._rejected.poll_close(self._report.value(), context):
            return None
        self._done = True
        return Outcome[Self.A, Self.E].failure(
            self._finish_rejected(self._report.take())
        )

    def settle_driver_loss(mut self) -> Self.E:
        if self._report:
            var prior = self._report.take()
            var primary, cleanups = prior^._take_parts()
            var report = self._rejected.close_collect(primary^)
            cleanups.append_custody(report.cleanups^)
            report.cleanups = cleanups^
            self._done = True
            return self._finish_rejected(report^)
        if self._acquire:
            var settled = self._acquire.value().settle_driver_loss_outcome()
            try:
                var value = rebind_var[Self.T](settled^.take())
                self._acquire = None
                var installed = self._install(value^)
                if installed:
                    # The scope now owns the release record. Losing this
                    # observation cannot discard a successfully acquired T.
                    _ = installed^
                    return self.driver_lost()
                return self.settle_driver_loss()
            except error:
                self._done = True
                self._promise = None
                self._admitted = None
                self._capture = None
                self._cleanup_reservation = None
                return rebind_var[Self.E](error^)
        return self.driver_lost()


def _start_resource[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory & HasSharedScope,
    Acquire: PendingOperation,
    Release: PendingOperation,
    acquire: def(C, mut R) thin raises FailureReason[R.E] -> Acquire,
    release: def(C, var T, PrimaryOutcome[R.E]) thin raises FailureReason[
        R.E
    ] -> Release,
](
    capture: SharedSlot[C], mut env: R, context: RunContext
) -> ResourceAcquisition[C, T, R.E, Acquire, Release, release]:
    comptime Op = ResourceAcquisition[C, T, R.E, Acquire, Release, release]
    var result: Op
    try:
        result = Op._unsafe_prepare(
            env.shared_scope(),
            capture,
            env.memory(),
            context._cleanup_context(),
        )
    except error:
        result = Op()
        result._initial = FailureReason[R.E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )
        return result^
    try:
        result._acquire = acquire(capture.value(), env)
    except reason:
        result._initial = reason^
    return result^


def acquire_resource[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory & HasSharedScope,
    Acquire: PendingOperation,
    Release: PendingOperation,
    acquire: def(C, mut R) thin raises FailureReason[R.E] -> Acquire,
    release: def(C, var T, PrimaryOutcome[R.E]) thin raises FailureReason[
        R.E
    ] -> Release,
    on_memory: def(MemoryError) thin -> R.E,
](var capture: C, mut construction: PreparedMemory) -> Effect[
    ResourceValue[T], R.E, R
]:
    """Acquire lazily, install before cancellation, await any rejected release.
    """
    require_owned_capture[C]()
    comptime Op = ResourceAcquisition[C, T, R.E, Acquire, Release, release]
    Op.audit_capture()
    try:
        var holder = construction.reserve[C]().initialize(capture^).share()
        return Effect[ResourceValue[T], R.E, R].pending_reason[
            SharedSlot[C],
            Op,
            _start_resource[C, T, R, Acquire, Release, acquire, release],
            on_memory,
        ](holder^, construction)
    except error:
        var refused = Effect[ResourceValue[T], R.E, R](on_memory)
        refused._refusal = error^
        return refused^


struct _EffectAcquire[
    T: Movable & Deinitable, EType: Movable & Deinitable, R: HasMemory
](ComposedOperation):
    comptime A = Self.T
    comptime E = FailureReason[Self.EType]
    var _unsafe_program: Pointer[
        Effect[Self.T, Self.EType, Self.R], ImmUnsafeUntrackedOrigin
    ]
    var _unsafe_env: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var _state: _GraphState[Self.T, Self.EType, Self.R]

    def __init__(
        out self,
        *,
        unsafe_program: Pointer[
            Effect[Self.T, Self.EType, Self.R], ImmUnsafeUntrackedOrigin
        ],
        unsafe_env: Pointer[Self.R, MutUnsafeUntrackedOrigin],
    ):
        self._unsafe_program = unsafe_program
        self._unsafe_env = unsafe_env
        self._state = _GraphState[Self.T, Self.EType, Self.R]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self._state._request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.T, Self.E]]:
        # Preserve an already-produced terminal resource for installation while
        # the child sees actual cooperative cancellation and mask state.
        return self._state._unsafe_poll_acquisition(
            self._unsafe_program[], self._unsafe_env[], context
        )

    def settle_driver_loss(mut self) -> Self.E:
        var reason = self._state._unsafe_settle_driver_loss(
            self._unsafe_program[], self._unsafe_env[]
        )
        if reason:
            return reason.take()
        return self.driver_lost()

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.T, Self.E]:
        var settled = self._state._unsafe_settle_acquisition_driver_loss(
            self._unsafe_program[], self._unsafe_env[]
        )
        if settled:
            return settled.take()
        return Outcome[Self.T, Self.E].failure(self.driver_lost())


@fieldwise_init
struct _EffectResourceRecipe[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var capture: SharedSlot[Self.C]
    var program: Effect[Self.T, Self.E, Self.R]


def _unsafe_start_effect_resource[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory & HasSharedScope,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[R.E]) thin raises FailureReason[
        R.E
    ] -> Release,
](
    recipe: _EffectResourceRecipe[C, T, R.E, R], mut env: R, context: RunContext
) -> ResourceAcquisition[
    C, T, R.E, _EffectAcquire[T, R.E, R], Release, release
]:
    comptime Op = ResourceAcquisition[
        C, T, R.E, _EffectAcquire[T, R.E, R], Release, release
    ]
    var result: Op
    try:
        result = Op._unsafe_prepare(
            env.shared_scope(),
            recipe.capture,
            env.memory(),
            context._cleanup_context(),
        )
    except error:
        result = Op()
        result._initial = FailureReason[R.E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )
        return result^
    result._acquire = _EffectAcquire[T, R.E, R](
        unsafe_program=Pointer[Effect[T, R.E, R], ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=recipe.program))
        ),
        unsafe_env=Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )
    return result^


def acquire_effect[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory & HasSharedScope,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[R.E]) thin raises FailureReason[
        R.E
    ] -> Release,
    on_memory: def(MemoryError) thin -> R.E,
](
    var program: Effect[T, R.E, R],
    var capture: C,
    mut construction: PreparedMemory,
) -> Effect[ResourceValue[T], R.E, R]:
    """Acquire an arbitrary Effect and transfer terminal success into scope custody.

    Release owns the selected services in C; no borrowed R is erased into the
    scope. The internal acquisition cursor may borrow R only until installation
    or rejected-release settlement, and retires before its graph root.
    """
    require_owned_capture[C]()
    require_owned_capture[T]()
    require_owned_capture[R.E]()
    require_owned_capture[Release]()
    comptime assert Release.A == NoneType, "release must return None"
    comptime assert (
        Release.E == FailureReason[R.E]
    ), "release error must match scope"
    try:
        var holder = construction.reserve[C]().initialize(capture^).share()
        return Effect[ResourceValue[T], R.E, R]._unsafe_pending_reason_context[
            _EffectResourceRecipe[C, T, R.E, R],
            ResourceAcquisition[
                C, T, R.E, _EffectAcquire[T, R.E, R], Release, release
            ],
            _unsafe_start_effect_resource[C, T, R, Release, release],
            on_memory,
        ](_EffectResourceRecipe[C, T, R.E, R](holder^, program^), construction)
    except error:
        var refused = Effect[ResourceValue[T], R.E, R](on_memory)
        refused._refusal = error^
        return refused^


@fieldwise_init
struct _BoundEffectResourceRecipe[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var capture: SharedSlot[Self.C]
    var program: Effect[Self.T, Self.E, Self.R]
    var scope: SharedScope[Self.E]
    var cleanup: Optional[PreparedCleanupConfig[Self.E]]


def _unsafe_start_bound_resource[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
](
    recipe: _BoundEffectResourceRecipe[C, T, E, R],
    mut env: R,
    context: RunContext,
) -> ResourceAcquisition[C, T, E, _EffectAcquire[T, E, R], Release, release]:
    comptime Op = ResourceAcquisition[
        C, T, E, _EffectAcquire[T, E, R], Release, release
    ]
    var result: Op
    try:
        result = Op._unsafe_prepare(
            recipe.scope,
            recipe.capture,
            env.memory(),
            context._cleanup_context(),
        )
    except error:
        result = Op()
        result._initial = FailureReason[E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )
        return result^
    result._acquire = _EffectAcquire[T, E, R](
        unsafe_program=Pointer[Effect[T, E, R], ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=recipe.program))
        ),
        unsafe_env=Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )
    return result^


def _acquire_effect_in_scope_shared[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[T, E, R],
    capture: SharedSlot[C],
    scope: SharedScope[E],
    mut construction: PreparedMemory,
) -> Effect[ResourceValue[T], E, R]:
    require_owned_capture[C]()
    require_owned_capture[T]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    require_owned_capture[Release]()
    comptime assert (
        Release.A == NoneType and Release.E == FailureReason[E]
    ), "release must match scope"
    try:
        var held = capture.try_clone()
        var authority = scope.try_clone()
        return Effect[ResourceValue[T], E, R]._unsafe_pending_reason_context[
            _BoundEffectResourceRecipe[C, T, E, R],
            ResourceAcquisition[
                C, T, E, _EffectAcquire[T, E, R], Release, release
            ],
            _unsafe_start_bound_resource[C, T, E, R, Release, release],
            on_memory,
        ](
            _BoundEffectResourceRecipe[C, T, E, R](
                held^, program^, authority^, None
            ),
            construction,
        )
    except error:
        var refused = Effect[ResourceValue[T], E, R](on_memory)
        refused._refusal = error^
        return refused^


def acquire_effect_in_scope[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[T, E, R],
    var capture: C,
    scope: SharedScope[E],
    mut construction: PreparedMemory,
) -> Effect[ResourceValue[T], E, R]:
    require_owned_capture[C]()
    try:
        var held = construction.reserve[C]().initialize(capture^).share()
        return _acquire_effect_in_scope_shared[
            C, T, E, R, Release, release, on_memory
        ](program^, held, scope, construction)
    except error:
        var refused = Effect[ResourceValue[T], E, R](on_memory)
        refused._refusal = error^
        return refused^


def _unsafe_start_bound_resource_with_storage[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
](
    recipe: _BoundEffectResourceRecipe[C, T, E, R],
    mut env: R,
    context: RunContext,
) raises MemoryError -> ResourceAcquisition[
    C, T, E, _EffectAcquire[T, E, R], Release, release
]:
    comptime Op = ResourceAcquisition[
        C, T, E, _EffectAcquire[T, E, R], Release, release
    ]
    var application = context.work_memory(env.memory())
    var cleanup: Optional[PreparedCleanupReservation[E]] = None
    if recipe.cleanup:
        var controls = context.cleanup_memory(env.memory())
        cleanup = recipe.cleanup.value().reserve_failures(controls)
    var admitted = Op._unsafe_prepare(
        recipe.scope,
        recipe.capture,
        application,
        context._cleanup_context(),
        cleanup^,
    )
    admitted._acquire = _EffectAcquire[T, E, R](
        unsafe_program=Pointer[Effect[T, E, R], ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=recipe.program))
        ),
        unsafe_env=Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )
    return admitted^


def _acquire_effect_in_scope_shared_with_storage[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
](
    construction: EffectConstruction[E, R],
    var program: Effect[T, E, R],
    capture: SharedSlot[C],
    scope: SharedScope[E],
    var cleanup: Optional[PreparedCleanupConfig[E]] = None,
) -> Effect[ResourceValue[T], E, R]:
    require_owned_capture[C]()
    require_owned_capture[T]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    require_owned_capture[Release]()
    comptime assert (
        Release.A == NoneType and Release.E == FailureReason[E]
    ), "release must match scope"
    try:
        var held = capture.try_clone()
        var authority = scope.try_clone()
        # The existing resource cursor borrows this exact pinned recipe and R.
        return Effect[
            ResourceValue[T], E, R
        ].unsafe_pending_reason_with_storage[
            _BoundEffectResourceRecipe[C, T, E, R],
            ResourceAcquisition[
                C, T, E, _EffectAcquire[T, E, R], Release, release
            ],
            _unsafe_start_bound_resource_with_storage[
                C, T, E, R, Release, release
            ],
        ](
            construction,
            _BoundEffectResourceRecipe[C, T, E, R](
                held^, program^, authority^, cleanup^
            ),
        )
    except error:
        return Effect[ResourceValue[T], E, R].refused(
            error^, construction._on_memory
        )
