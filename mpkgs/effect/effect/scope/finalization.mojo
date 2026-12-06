"""Protected finalization of Effect recipes using admitted cleanup records."""

from ..core.defect import LibraryDefect
from .owner import finish_cleanup
from ..core.computation import (
    Effect,
    EffectConstruction,
    Exit,
    HasMemory,
    _GraphState,
    _cancel_success,
    _refused,
    _capacity_exit,
)
from ..core.outcome import CleanupRecord, Defect, FailureReason
from ..memory.storage import MemoryError, PreparedMemory, Reservation
from ..runtime.poll import (
    PendingOperation,
    RunContext,
    ComposedOperation,
    _poll_operation,
    _ContinuationBorrow,
)


@fieldwise_init
struct _Recipes[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable
):
    var body: Effect[Self.A, Self.E, Self.R]
    var cleanup: Effect[NoneType, Self.E, Self.R]
    var on_memory: Optional[def(MemoryError) thin -> Self.E]


struct _Ensured[
    AType: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory,
    interrupt_only: Bool,
](ComposedOperation):
    comptime A = Self.AType
    comptime E = FailureReason[Self.ErrorType]
    comptime Recipes = _Recipes[Self.A, Self.ErrorType, Self.R]
    var _recipes: Pointer[Self.Recipes, ImmUntrackedOrigin]
    var _env: Pointer[Self.R, MutUntrackedOrigin]
    var _body: _GraphState[Self.A, Self.ErrorType, Self.R]
    var _cleanup: _GraphState[NoneType, Self.ErrorType, Self.R]
    var _primary: Optional[Exit[Self.A, Self.ErrorType]]
    var _record: Optional[Reservation[CleanupRecord[Self.ErrorType]]]
    var _cleanup_context: Optional[RunContext]
    var _root: Int
    var _done: Bool

    def __init__(
        out self,
        *,
        unsafe_recipes: Pointer[Self.Recipes, ImmUntrackedOrigin],
        unsafe_env: Pointer[Self.R, MutUntrackedOrigin],
    ):
        # The enclosing graph retains both original owners through settlement.
        self._recipes = unsafe_recipes
        self._env = unsafe_env
        self._body = _GraphState[Self.A, Self.ErrorType, Self.R]()
        self._cleanup = _GraphState[NoneType, Self.ErrorType, Self.R]()
        self._primary = None
        self._record = None
        self._cleanup_context = None
        self._root = unsafe_env[].memory()._allocation_identity()
        self._done = False

    def __deinit__(deinit self):
        _ = self._cleanup^
        _ = self._body^
        _ = self._cleanup_context^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.RunDriverDropped, code=4102)
        )

    def request_interrupt(mut self):
        if not self._primary and not self._done:
            self._body._request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self._done:
            return None
        if not self._record:
            try:
                var cleanup_context = context._cleanup_context()
                var cleanup_memory = context.cleanup_memory(
                    self._env[].memory()
                )
                self._record = cleanup_memory.reserve[
                    CleanupRecord[Self.ErrorType]
                ]()
                self._cleanup_context = cleanup_context^
            except error:
                self._done = True
                return _capacity_exit[Self.A, Self.ErrorType](
                    self._recipes[].on_memory, error
                )
        if not self._primary:
            self._primary = self._body._unsafe_poll(
                self._recipes[].body, self._env[], context
            )
            if not self._primary:
                return None
            comptime if Self.interrupt_only:
                var primary = self._primary.take()
                var interrupted = primary.visit(
                    lambda (value: Self.A) -> Bool: False,
                    lambda (
                        reason: Self.E
                    ) -> Bool: reason._primary_is_interrupted(),
                )
                if not interrupted:
                    self._done = True
                    self._record = None
                    context._preserve_terminal_success = True
                    return primary^
                self._primary = primary^

        var cleanup: Optional[Exit[NoneType, Self.ErrorType]]
        if self._root != self._env[].memory()._allocation_identity():
            cleanup = _refused[NoneType, Self.ErrorType](
                MemoryError(MemoryError.InvalidLayout)
            )
        else:
            var frontier = _ContinuationBorrow(
                self._cleanup_context.value(), context
            )
            cleanup = self._cleanup._unsafe_poll(
                self._recipes[].cleanup,
                self._env[],
                self._cleanup_context.value(),
            )
            _ = frontier^
            context._inherit_readiness(self._cleanup_context.value())
        if not cleanup:
            return None
        self._done = True
        # Body cancellation was classified before its terminal Exit was owned.
        # Cleanup settles that Exit; a later interrupt cannot replace it.
        context._preserve_terminal_success = True
        return finish_cleanup(
            self._primary.take(), cleanup.take(), self._record.take()
        )

    def settle_driver_loss(mut self) -> Self.E:
        if not self._record:
            return self.driver_lost()
        var primary = Exit[Self.A, Self.ErrorType].failure(self.driver_lost())
        if self._primary:
            primary = self._primary.take()
        else:
            var settled = self._body._unsafe_settle_driver_loss(
                self._recipes[].body, self._env[]
            )
            if settled:
                primary = Exit[Self.A, Self.ErrorType].failure(settled.take())
        comptime if Self.interrupt_only:
            var interrupted = primary.visit(
                lambda (value: Self.A) -> Bool: False,
                lambda (
                    reason: Self.E
                ) -> Bool: reason._primary_is_interrupted(),
            )
            if not interrupted:
                self._record = None
                try:
                    _ = primary^.take()
                    return self.driver_lost()
                except reason:
                    return reason^

        # Loss still starts a previously unstarted cleanup under protection.
        # One poll executes synchronous cleanup; a suspended operation must
        # acknowledge through its own loss role instead of being spun here.
        var cleanup: Optional[Exit[NoneType, Self.ErrorType]]
        if self._root != self._env[].memory()._allocation_identity():
            cleanup = _refused[NoneType, Self.ErrorType](
                MemoryError(MemoryError.InvalidLayout)
            )
        else:
            cleanup = self._cleanup._unsafe_poll(
                self._recipes[].cleanup,
                self._env[],
                self._cleanup_context.value(),
            )
            if not cleanup:
                # Keep a joined successful cleanup as success, rather than
                # confusing its absent failure reason with absent settlement.
                cleanup = self._cleanup._settle_driver_loss_exit(
                    self._recipes[].cleanup,
                    self._env[],
                    self._cleanup_context.value(),
                )
        if not cleanup:
            cleanup = Exit[NoneType, Self.ErrorType].failure(
                Self.E.defected(
                    Defect.library(
                        LibraryDefect.ScopeCloseDriverDropped, code=4106
                    )
                )
            )
        var result = finish_cleanup(
            primary^, cleanup.take(), self._record.take()
        )
        self._done = True
        try:
            _ = result^.take()
            return self.driver_lost()
        except error:
            return error^


def _unsafe_start[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    interrupt_only: Bool,
](recipes: _Recipes[A, E, R], mut env: R,) -> _Ensured[A, E, R, interrupt_only]:
    return _Ensured[A, E, R, interrupt_only](
        unsafe_recipes=Pointer[_Recipes[A, E, R], ImmUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=recipes))
        ),
        unsafe_env=Pointer[R, MutUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )


def _with_cleanup[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
    interrupt_only: Bool,
](
    var body: Effect[A, E, R],
    var cleanup: Effect[NoneType, E, R],
    mut storage: PreparedMemory,
) -> Effect[A, E, R]:
    var body_bound = 0 if body._refusal else body._unsafe_cleanup_bound
    var cleanup_bound = 0 if cleanup._refusal else cleanup._unsafe_cleanup_bound
    var combined = -1
    # Custody includes both existing reports and at most one record for the
    # cleanup's own primary failure.
    if (
        body_bound >= 0
        and cleanup_bound >= 0
        and body_bound <= Int.max - 1 - cleanup_bound
    ):
        combined = body_bound + cleanup_bound + 1
    var result = Effect[A, E, R].unsafe_pending_reason[
        _Recipes[A, E, R],
        _Ensured[A, E, R, interrupt_only],
        _unsafe_start[A, E, R, interrupt_only],
        on_memory,
    ](_Recipes[A, E, R](body^, cleanup^, on_memory), storage)
    result._unsafe_cleanup_bound = combined
    return result^


def ensuring[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](
    var body: Effect[A, E, R],
    var cleanup: Effect[NoneType, E, R],
    mut storage: PreparedMemory,
) -> Effect[A, E, R]:
    """Run protected cleanup after an admitted body and before publication."""
    return _with_cleanup[A, E, R, on_memory, False](body^, cleanup^, storage)


def on_interrupt[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](
    var body: Effect[A, E, R],
    var cleanup: Effect[NoneType, E, R],
    mut storage: PreparedMemory,
) -> Effect[A, E, R]:
    """Run protected cleanup when the body's primary outcome is interruption."""
    return _with_cleanup[A, E, R, on_memory, True](body^, cleanup^, storage)


from .owner import ScopeFinalization, retain_cleanup_failure
from ..core.outcome import PrimaryOutcome, CleanupCustody
from ..core.capture import require_owned_capture
from std.builtin.rebind import rebind_var


@fieldwise_init
struct _FactoryRecipes[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var body: Effect[Self.A, Self.E, Self.R]
    var capture: Self.C
    var on_memory: Optional[def(MemoryError) thin -> Self.E]


struct _EnsuringWith[
    C: Movable & Deinitable,
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory,
    Op: PendingOperation,
    make: def(C, PrimaryOutcome[ErrorType], mut R) thin raises FailureReason[
        ErrorType
    ] -> Op,
](ComposedOperation):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    comptime Recipes = _FactoryRecipes[Self.C, Self.A, Self.ErrorType, Self.R]
    var _unsafe_recipes: Pointer[Self.Recipes, ImmUntrackedOrigin]
    var _unsafe_env: Pointer[Self.R, MutUntrackedOrigin]
    var _body: _GraphState[Self.A, Self.ErrorType, Self.R]
    var _report: Optional[ScopeFinalization[Self.ErrorType]]
    var _value: Optional[Self.A]
    var _cleanup: Optional[Self.Op]
    var _record: Optional[Reservation[CleanupRecord[Self.ErrorType]]]
    var _cleanup_context: Optional[RunContext]
    var _root: Int
    var _done: Bool

    def __init__(
        out self,
        *,
        unsafe_recipes: Pointer[Self.Recipes, ImmUntrackedOrigin],
        unsafe_env: Pointer[Self.R, MutUntrackedOrigin],
    ):
        # The graph bridge retains these exact recipe/R owners and retires this
        # cursor before either. The returned Op must independently own its data.
        self._unsafe_recipes = unsafe_recipes
        self._unsafe_env = unsafe_env
        self._body = _GraphState[Self.A, Self.ErrorType, Self.R]()
        self._report = None
        self._value = None
        self._cleanup = None
        self._record = None
        self._cleanup_context = None
        self._root = unsafe_env[].memory()._allocation_identity()
        self._done = False

    def __deinit__(deinit self):
        _ = self._cleanup^
        _ = self._body^
        _ = self._cleanup_context^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.RunDriverDropped, code=4102)
        )

    def request_interrupt(mut self):
        if not self._report:
            self._body._request_interrupt()

    def _record_body(mut self, var exit: Exit[Self.A, Self.ErrorType]):
        try:
            self._value = exit^.take()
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

    def _finish(mut self) -> Exit[Self.A, Self.ErrorType]:
        self._done = True
        self._cleanup = None
        self._record = None
        var report = self._report.take()
        var reason = report^.into_reason()
        if reason:
            self._value = None
            return Exit[Self.A, Self.ErrorType].failure(reason.take())
        return Exit[Self.A, Self.ErrorType].success(self._value.take())

    def _poll_cleanup(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        comptime assert Self.Op.A == NoneType, "finalizer must return None"
        comptime assert Self.Op.E == Self.E, "finalizer error must match body E"
        if not self._cleanup:
            try:
                self._cleanup = Self.make(
                    self._unsafe_recipes[].capture,
                    self._report.value().primary,
                    self._unsafe_env[],
                )
            except reason:
                retain_cleanup_failure(
                    self._report.value().cleanups, reason^, self._record.take()
                )
                return self._finish()
        var frontier = _ContinuationBorrow(
            self._cleanup_context.value(), context
        )
        var result = _poll_operation(
            self._cleanup.value(), self._cleanup_context.value()
        )
        _ = frontier^
        context._inherit_readiness(self._cleanup_context.value())
        if not result:
            return None
        try:
            _ = result.take().take()
        except error:
            retain_cleanup_failure(
                self._report.value().cleanups,
                rebind_var[Self.E](error^),
                self._record.take(),
            )
        return self._finish()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self._done:
            return None
        if not self._record:
            try:
                var cleanup_context = context._cleanup_context()
                var cleanup_memory = context.cleanup_memory(
                    self._unsafe_env[].memory()
                )
                self._record = cleanup_memory.reserve[
                    CleanupRecord[Self.ErrorType]
                ]()
                self._cleanup_context = cleanup_context^
            except error:
                self._done = True
                return _capacity_exit[Self.A, Self.ErrorType](
                    self._unsafe_recipes[].on_memory, error
                )
        if not self._report:
            var body = self._body._unsafe_poll(
                self._unsafe_recipes[].body, self._unsafe_env[], context
            )
            if not body:
                return None
            self._record_body(body.take())
        if self._root != self._unsafe_env[].memory()._allocation_identity():
            # Admission authority cannot be replaced between body and finalizer.
            retain_cleanup_failure(
                self._report.value().cleanups,
                Self.E.defected(
                    Defect(4104, "cleanup allocation root changed")
                ),
                self._record.take(),
            )
            return self._finish()
        return self._poll_cleanup(context)

    def settle_driver_loss(mut self) -> Self.E:
        if self._done:
            return self.driver_lost()
        if not self._report:
            var lost = self._body._unsafe_settle_driver_loss(
                self._unsafe_recipes[].body, self._unsafe_env[]
            )
            self._record_body(
                Exit[Self.A, Self.ErrorType].failure(
                    lost.take() if lost else self.driver_lost()
                )
            )
        if not self._record:
            return self.driver_lost()
        var context = RunContext()
        context.mask_depth = 1
        var ready = self._poll_cleanup(context)
        if ready:
            try:
                _ = ready.take().take()
                return self.driver_lost()
            except reason:
                return reason^
        var settled = self._cleanup.value().settle_driver_loss_outcome()
        try:
            _ = settled^.take()
        except reason:
            retain_cleanup_failure(
                self._report.value().cleanups,
                rebind_var[Self.E](reason^),
                self._record.take(),
            )
        var result = self._finish()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()


def _unsafe_start_ensuring_with[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Op: PendingOperation,
    make: def(C, PrimaryOutcome[E], mut R) thin raises FailureReason[E] -> Op,
](recipes: _FactoryRecipes[C, A, E, R], mut env: R) -> _EnsuringWith[
    C, A, E, R, Op, make
]:
    return _EnsuringWith[C, A, E, R, Op, make](
        unsafe_recipes=Pointer[_FactoryRecipes[C, A, E, R], ImmUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=recipes))
        ),
        unsafe_env=Pointer[R, MutUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )


def ensuring_with[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Op: PendingOperation,
    make: def(C, PrimaryOutcome[E], mut R) thin raises FailureReason[E] -> Op,
    on_memory: def(MemoryError) thin -> E,
](
    var body: Effect[A, E, R], var capture: C, mut storage: PreparedMemory
) -> Effect[A, E, R]:
    """Inspect the full primary without copying E, then await protected cleanup.
    """
    comptime assert Op.A == NoneType, "finalizer must return None"
    comptime assert (
        Op.E == FailureReason[E]
    ), "finalizer error must match body E"
    require_owned_capture[C]()
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    require_owned_capture[Op]()
    return Effect[A, E, R].unsafe_pending_reason[
        _FactoryRecipes[C, A, E, R],
        _EnsuringWith[C, A, E, R, Op, make],
        _unsafe_start_ensuring_with[C, A, E, R, Op, make],
        on_memory,
    ](_FactoryRecipes[C, A, E, R](body^, capture^, on_memory), storage)


def _unsafe_start_ensuring_with_context[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Op: PendingOperation,
    make: def(C, PrimaryOutcome[E], mut R) thin raises FailureReason[E] -> Op,
](
    recipes: _FactoryRecipes[C, A, E, R],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _EnsuringWith[C, A, E, R, Op, make]:
    return _unsafe_start_ensuring_with[C, A, E, R, Op, make](recipes, env)


def ensuring_with_unclassified[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Op: PendingOperation,
    make: def(C, PrimaryOutcome[E], mut R) thin raises FailureReason[E] -> Op,
](
    var body: Effect[A, E, R],
    var capture: C,
    storage: PreparedMemory,
) -> Effect[A, E, R]:
    """Use the same protected finalizer without a fabricated allocation error.
    """
    comptime assert Op.A == NoneType, "finalizer must return None"
    comptime assert (
        Op.E == FailureReason[E]
    ), "finalizer error must match body E"
    require_owned_capture[C]()
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    require_owned_capture[Op]()
    # As in ensuring_with_storage, this native node pins Recipes and R until
    # its cursor has retired; the returned finalizer owns its independent data.
    return Effect[A, E, R].unsafe_pending_reason_unclassified[
        _FactoryRecipes[C, A, E, R],
        _EnsuringWith[C, A, E, R, Op, make],
        _unsafe_start_ensuring_with_context[C, A, E, R, Op, make],
    ](_FactoryRecipes[C, A, E, R](body^, capture^, None), storage)


def ensuring_with_storage[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Op: PendingOperation,
    make: def(C, PrimaryOutcome[E], mut R) thin raises FailureReason[E] -> Op,
](
    construction: EffectConstruction[E, R],
    var body: Effect[A, E, R],
    var capture: C,
) -> Effect[A, E, R]:
    """Use the existing protected finalizer with a runtime-selected policy."""
    comptime assert Op.A == NoneType, "finalizer must return None"
    comptime assert (
        Op.E == FailureReason[E]
    ), "finalizer error must match body E"
    require_owned_capture[C]()
    require_owned_capture[A]()
    require_owned_capture[E]()
    require_owned_capture[R]()
    require_owned_capture[Op]()
    # The canonical pending node pins Recipes and R until the cursor retires.
    return Effect[A, E, R].unsafe_pending_reason_with_storage[
        _FactoryRecipes[C, A, E, R],
        _EnsuringWith[C, A, E, R, Op, make],
        _unsafe_start_ensuring_with_context[C, A, E, R, Op, make],
    ](
        construction,
        _FactoryRecipes[C, A, E, R](body^, capture^, construction._on_memory),
    )


from ..memory.layout import MemoryLayout


def ensuring_execution_layout[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    interrupt_only: Bool = False,
]() -> MemoryLayout:
    """Concrete work-cell demand, including the admitted wrapper and its exit.
    """
    return Effect[A, E, R].pending_execution_layout[
        _Ensured[A, E, R, interrupt_only]
    ]()


def ensuring_with_execution_layout[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Op: PendingOperation,
    make: def(C, PrimaryOutcome[E], mut R) thin raises FailureReason[E] -> Op,
]() -> MemoryLayout:
    return Effect[A, E, R].pending_execution_layout[
        _EnsuringWith[C, A, E, R, Op, make]
    ]()
