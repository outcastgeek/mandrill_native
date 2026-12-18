"""Cold scoped interpreter edge with shared handles and canonical cleanup custody."""
from ..core.defect import LibraryDefect
from .shared import SharedScope
from .execution import PreparedScopedExecution
from .close_driver import _ScopeCloseDriver
from .owner import ScopeFinalization, ScopeOwner
from ..core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    Exit,
    _GraphState,
    _refused,
)
from ..core.outcome import PrimaryOutcome, FailureReason, Defect, Finalization
from ..core.capture import require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError
from ..memory.cleanup import PreparedCleanupReservation
from ..core.defect import PreparedPanicReservation
from ..runtime.poll import (
    PendingOperation,
    RunContext,
    ComposedOperation,
    _ContinuationBorrow,
)


@fieldwise_init
struct _ScopedRecipe[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var capture: Self.C
    var capacity: Int
    var make: def(
        Self.C, SharedScope[Self.E], mut Self.R
    ) thin raises FailureReason[Self.E] -> Effect[Self.A, Self.E, Self.R]


struct _ScopedRun[
    C: Movable & Deinitable,
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory,
](ComposedOperation):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var _unsafe_recipe: Pointer[
        _ScopedRecipe[Self.C, Self.A, Self.ErrorType, Self.R],
        ImmUnsafeUntrackedOrigin,
    ]
    var _unsafe_env: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var _scope: Optional[SharedScope[Self.ErrorType]]
    var _body: Optional[Effect[Self.A, Self.ErrorType, Self.R]]
    var _state: _GraphState[Self.A, Self.ErrorType, Self.R]
    var _report: Optional[ScopeFinalization[Self.ErrorType]]
    var _value: Optional[Self.A]
    var _done: Bool
    var _closing_started: Bool
    var _primary_transferred: Bool
    var _capacity_mapper: Optional[def(MemoryError) thin -> Self.ErrorType]
    var _execution: Optional[PreparedScopedExecution[Self.ErrorType]]
    var _scope_owner: Optional[ScopeOwner[Self.ErrorType]]
    var _execution_context: Optional[RunContext]
    var _cleanup_reservation: Optional[
        PreparedCleanupReservation[Self.ErrorType]
    ]
    var _close_reservation: Optional[PreparedCleanupReservation[Self.ErrorType]]
    var _checkout_panic: Optional[PreparedPanicReservation]
    var _body_panic: Optional[PreparedPanicReservation]
    var _close_driver: Optional[_ScopeCloseDriver[Self.ErrorType]]

    def __init__(
        out self,
        *,
        unsafe_recipe: Pointer[
            _ScopedRecipe[Self.C, Self.A, Self.ErrorType, Self.R],
            ImmUnsafeUntrackedOrigin,
        ],
        unsafe_env: Pointer[Self.R, MutUnsafeUntrackedOrigin],
        var on_memory: Optional[def(MemoryError) thin -> Self.ErrorType] = None,
        var execution: Optional[PreparedScopedExecution[Self.ErrorType]] = None,
    ):
        # The graph root retains this exact recipe and R through cursor teardown.
        self._unsafe_recipe = unsafe_recipe
        self._unsafe_env = unsafe_env
        self._scope = None
        self._body = None
        self._state = _GraphState[Self.A, Self.ErrorType, Self.R]()
        self._report = None
        self._value = None
        self._done = False
        self._closing_started = False
        self._primary_transferred = False
        self._capacity_mapper = on_memory^
        self._execution = execution^
        self._scope_owner = None
        self._execution_context = None
        self._cleanup_reservation = None
        self._close_reservation = None
        self._checkout_panic = None
        self._body_panic = None
        self._close_driver = None

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if not self._report:
            self._state._request_interrupt()

    def _record(mut self, var body: Exit[Self.A, Self.ErrorType]):
        try:
            self._value = body^.take()
            self._report = ScopeFinalization[Self.ErrorType](
                PrimaryOutcome[Self.ErrorType].succeeded()
            )
        except reason:
            try:
                self._report = ScopeFinalization[Self.ErrorType](
                    reason^.into_primary()
                )
            except details:
                var primary, cleanups = details^._take_parts()
                var report = ScopeFinalization[Self.ErrorType](primary^)
                report.cleanups = cleanups^
                self._report = report^

    def _begin_close(mut self):
        if self._closing_started:
            return
        var rejected = self._scope.value()._unsafe_begin_close(
            self._report.value().take_primary()
        )
        if rejected:
            self._report.value().primary = rejected.take()
        else:
            self._primary_transferred = True
        self._closing_started = True

    def _finish(mut self) -> Exit[Self.A, Self.ErrorType]:
        var close = Exit[NoneType, Self.ErrorType].success(None)
        var closing = self._scope.value()._unsafe_take_report()
        if closing:
            var closed_report = closing.take()
            var ignored, cleanups = closed_report^._take_parts()
            if self._primary_transferred:
                self._report.value().primary = ignored^
            else:
                _ = ignored^
            if self._close_reservation:
                if cleanups.count():
                    close = Exit[NoneType, Self.ErrorType].failure(
                        FailureReason[Self.ErrorType].finalization_failed(
                            Finalization(
                                primary=PrimaryOutcome[
                                    Self.ErrorType
                                ].succeeded(),
                                transferred_cleanups=cleanups^,
                            )
                        )
                    )
                close = self._close_reservation.take().append_reserved_outcome(
                    Exit[NoneType, Self.ErrorType].success(None), close^
                )
            else:
                self._report.value().cleanups.append_custody(cleanups^)
        self._done = True
        self._state = _GraphState[Self.A, Self.ErrorType, Self.R]()
        self._body = None
        self._scope_owner = None
        self._close_driver = None
        var report = self._report.take()
        var reason = report^.into_reason()
        var body: Exit[Self.A, Self.ErrorType]
        if reason:
            self._value = None
            body = Exit[Self.A, Self.ErrorType].failure(reason.take())
        else:
            body = Exit[Self.A, Self.ErrorType].success(self._value.take())
        if self._cleanup_reservation:
            return self._cleanup_reservation.take().append_reserved_outcome(
                body^, close^
            )
        return body^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self._done:
            return None
        if self._execution:
            if not self._execution_context:
                try:
                    self._checkout_panic = (
                        self._execution.value().reserve_panic()
                    )
                    self._body_panic = self._execution.value().reserve_panic()
                    var selected = context.try_capture(
                        self._execution.value().frames.work()
                    )
                    var inherited = selected._cancellation^
                    selected._cancellation = None
                    self._execution.value().frames._configure_context(selected)
                    if inherited:
                        selected._cancellation = inherited.take()
                    self._execution_context = selected^
                except error:
                    self._done = True
                    return Exit[Self.A, Self.ErrorType].failure(
                        FailureReason[Self.ErrorType].expected(
                            self._capacity_mapper.value()(error)
                        )
                    )
            if context.interrupted():
                self._execution_context.value().request_cancel()
            var selected = self._execution_context.take()
            selected._wake_armed = False
            var frontier = _ContinuationBorrow(selected, context)
            var result = self._poll_selected(selected)
            _ = frontier^
            context._inherit_readiness(selected)
            self._execution_context = selected^
            return result^
        return self._poll_selected(context)

    def _poll_selected(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self._done:
            return None
        if not self._scope:
            try:
                if self._execution:
                    var selected = self._execution.value().scopes.checkout(
                        application=self._execution.value().frames.work()
                    )
                    self._scope = selected.handle()
                    self._scope_owner = selected^.into_owner()
                    self._cleanup_reservation = (
                        self._execution.value()
                        .cleanup_config()
                        .reserve_failures(
                            self._execution.value().frames.cleanup()
                        )
                    )
                    self._close_reservation = (
                        self._execution.value()
                        .cleanup_config()
                        .reserve_failures(
                            self._execution.value().frames.cleanup()
                        )
                    )
                else:
                    var work = context.work_memory(self._unsafe_env[].memory())
                    self._scope = SharedScope[Self.ErrorType]._prepare_in(
                        work,
                        self._unsafe_env[].memory(),
                        self._unsafe_recipe[].capacity,
                    )
                self._scope.value()._capture_cleanup_context(context)
                # Admit native loss custody before the body can accept work or
                # register releases. Explicit polling keeps the caller context.
                var driver = _ScopeCloseDriver[Self.ErrorType].prepare(
                    self._scope.value()._state,
                    context.work_memory(self._unsafe_env[].memory()),
                )
                driver.capture_context(context)
                self._close_driver = driver^
            except error:
                self._done = True
                if self._capacity_mapper:
                    return Exit[Self.A, Self.ErrorType].failure(
                        FailureReason[Self.ErrorType].expected(
                            self._capacity_mapper.value()(error)
                        )
                    )
                return _refused[Self.A, Self.ErrorType](error)
            try:
                self._body = self._unsafe_recipe[].make(
                    self._unsafe_recipe[].capture,
                    self._scope.value(),
                    self._unsafe_env[],
                )
            except reason:
                self._record(Exit[Self.A, Self.ErrorType].failure(reason^))
        if not self._report:
            var body = self._state._unsafe_poll(
                self._body.value(), self._unsafe_env[], context
            )
            if not body:
                return None
            self._record(body.take())
        self._begin_close()
        if not self._scope.value().poll_close(context):
            return None
        return self._finish()

    def settle_driver_loss(mut self) -> Self.E:
        if self._done:
            return self.driver_lost()
        if not self._scope:
            return self.driver_lost()
        if not self._report:
            var reason: Optional[Self.E] = None
            if self._body:
                if self._execution_context:
                    var selected = self._execution_context.take()
                    reason = self._state._unsafe_settle_driver_loss(
                        self._body.value(), self._unsafe_env[], selected
                    )
                    self._execution_context = selected^
                else:
                    reason = self._state._unsafe_settle_driver_loss(
                        self._body.value(), self._unsafe_env[]
                    )
            self._record(
                Exit[Self.A, Self.ErrorType].failure(
                    reason.take() if reason else self.driver_lost()
                )
            )
        self._begin_close()
        # The admitted worker waits cooperatively for a checked-out close poll,
        # then runs the existing acknowledged loss roles once. Its native join
        # retains the canonical report until accepted cleanup has settled.
        self._close_driver.value().activate()
        self._close_driver.value().request_loss()
        self._close_driver.value().finish()
        var result = self._finish()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()


def _unsafe_start_scoped[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](recipe: _ScopedRecipe[C, A, E, R], mut env: R) -> _ScopedRun[C, A, E, R]:
    return _ScopedRun[C, A, E, R](
        unsafe_recipe=Pointer[_ScopedRecipe[C, A, E, R], ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=recipe))
        ),
        unsafe_env=Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )


def scoped[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    make: def(C, SharedScope[E], mut R) thin raises FailureReason[E] -> Effect[
        A, E, R
    ],
    on_memory: def(MemoryError) thin -> E,
](
    var capture: C, registration_capacity: Int, mut construction: PreparedMemory
) -> Effect[A, E, R]:
    """Create one scope per run and settle it before publishing the body outcome.
    """
    require_owned_capture[C]()
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    return Effect[A, E, R].unsafe_pending_reason[
        _ScopedRecipe[C, A, E, R],
        _ScopedRun[C, A, E, R],
        _unsafe_start_scoped[C, A, E, R],
        on_memory,
    ](
        _ScopedRecipe[C, A, E, R](capture^, registration_capacity, make),
        construction,
    )


@fieldwise_init
struct _ScopedStorageRecipe[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var recipe: _ScopedRecipe[Self.C, Self.A, Self.E, Self.R]
    var on_memory: def(MemoryError) thin -> Self.E
    var execution: Optional[PreparedScopedExecution[Self.E]]


def _unsafe_start_scoped_with_storage[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    recipe: _ScopedStorageRecipe[C, A, E, R],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _ScopedRun[C, A, E, R]:
    var execution: Optional[PreparedScopedExecution[E]] = None
    if recipe.execution:
        execution = recipe.execution.value().try_clone()
    return _ScopedRun[C, A, E, R](
        unsafe_recipe=Pointer[_ScopedRecipe[C, A, E, R], ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=recipe.recipe))
        ),
        unsafe_env=Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
        on_memory=recipe.on_memory,
        execution=execution^,
    )


def scoped_with_storage[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    make: def(C, SharedScope[E], mut R) thin raises FailureReason[E] -> Effect[
        A, E, R
    ],
](
    construction: EffectConstruction[E, R],
    var capture: C,
    registration_capacity: Int,
    var execution: Optional[PreparedScopedExecution[E]] = None,
) -> Effect[A, E, R]:
    """Select runtime capacity mapping for the same scoped cursor."""
    require_owned_capture[C]()
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    # The selected graph retains this exact recipe and R until cursor teardown,
    # identical to the existing scoped entry point's audited pointer pairing.
    return Effect[A, E, R].unsafe_pending_reason_with_storage[
        _ScopedStorageRecipe[C, A, E, R],
        _ScopedRun[C, A, E, R],
        _unsafe_start_scoped_with_storage[C, A, E, R],
    ](
        construction,
        _ScopedStorageRecipe[C, A, E, R](
            _ScopedRecipe[C, A, E, R](capture^, registration_capacity, make),
            construction._on_memory,
            execution^,
        ),
    )
