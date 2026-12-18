"""Data-dependent effectful iteration with one admitted child cursor."""
from .capture import UnsafeAuditedCapture, require_owned_capture
from .computation import (
    Effect,
    EffectConstruction,
    Exit,
    HasMemory,
    _GraphState,
)
from .outcome import Defect, FailureReason, Refusal, LibraryDefect
from ..memory.storage import MemoryError, PreparedMemory
from ..runtime.poll import ComposedOperation, RunContext


@fieldwise_init
struct _LoopRecipe[
    S: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var initial: Effect[Self.S, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Effect[Self.S, Self.E, Self.R]]()


struct _Iteration[
    State: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    Environment: HasMemory,
    condition: def(State, Environment) thin -> Bool,
    body: def(var State, mut Environment) thin -> Effect[
        State, ErrorType, Environment
    ],
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.State
    comptime E = FailureReason[Self.ErrorType]
    var _active: Optional[Effect[Self.State, Self.ErrorType, Self.Environment]]
    var _cursor: Optional[
        _GraphState[Self.State, Self.ErrorType, Self.Environment]
    ]
    var _environment: Pointer[Self.Environment, MutUnsafeUntrackedOrigin]
    var _root: Int
    var _failure: Optional[Self.E]
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the admitted pending frame retires before its parent R. Its
        # cursor borrows the active recipe, which retires after the cursor.
        # The only erased borrow is that parent environment pointer.
        require_owned_capture[Self.State]()
        require_owned_capture[Self.ErrorType]()
        require_owned_capture[Self.Environment]()

    def __init__(
        out self,
        *,
        unsafe_environment: Pointer[Self.Environment, MutUnsafeUntrackedOrigin],
    ):
        """Unsafe: parent R must remain stable through cursor retirement."""
        self._active = None
        self._cursor = None
        self._environment = unsafe_environment
        self._root = unsafe_environment[].memory()._allocation_identity()
        self._failure = None
        self._done = False

    def __deinit__(deinit self):
        # The child cursor borrows _active. Retire it first on every path.
        _ = self._cursor^
        _ = self._active^

    @staticmethod
    def create(
        capture: _LoopRecipe[Self.State, Self.ErrorType, Self.Environment],
        mut environment: Self.Environment,
    ) -> Self:
        var operation = Self(
            unsafe_environment=Pointer[Self.Environment, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=environment))
            )
        )
        try:
            operation._active = capture.initial.try_clone_shared()
            operation._cursor = _GraphState[
                Self.State, Self.ErrorType, Self.Environment
            ]()
        except error:
            operation._failure = Self._refused(error)
        return operation^

    @staticmethod
    def _refused(error: MemoryError) -> Self.E:
        return Self.E.refused(
            Refusal(error.requested, error.available, 0, error.code)
        )

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self._cursor:
            self._cursor.value()._request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        self._done = True
        var failure: Optional[Self.E] = None
        if self._cursor and self._active:
            failure = self._cursor.value()._unsafe_settle_driver_loss(
                self._active.value(), self._environment[]
            )
        self._cursor = None
        self._active = None
        if failure:
            return failure.take()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.State, Self.ErrorType]]:
        if self._done:
            return None
        if self._failure:
            self._done = True
            return Exit[Self.State, Self.ErrorType].failure(
                self._failure.take()
            )
        if not self._active or not self._cursor:
            self._done = True
            return Exit[Self.State, Self.ErrorType].failure(self.driver_lost())
        # Already accepted work must settle, including its cleanup, before
        # cancellation or a later iteration can publish a terminal outcome.
        var completed = self._cursor.value()._unsafe_poll(
            self._active.value(), self._environment[], context
        )
        if not completed:
            return None
        self._cursor = None
        self._active = None
        var state: Self.State
        try:
            state = completed.take().take()
        except reason:
            self._done = True
            return Exit[Self.State, Self.ErrorType].failure(reason^)
        if context.interrupted():
            self._done = True
            return Exit[Self.State, Self.ErrorType].failure(self.cancelled())
        var selected = Self.condition(state, self._environment[])
        if self._root != self._environment[].memory()._allocation_identity():
            self._done = True
            return Exit[Self.State, Self.ErrorType].failure(
                Self._refused(MemoryError(MemoryError.InvalidLayout))
            )
        if context.interrupted():
            self._done = True
            return Exit[Self.State, Self.ErrorType].failure(self.cancelled())
        if not selected:
            self._done = True
            return Exit[Self.State, Self.ErrorType].success(state^)
        var next_recipe = Self.body(state^, self._environment[])
        if self._root != self._environment[].memory()._allocation_identity():
            self._done = True
            return Exit[Self.State, Self.ErrorType].failure(
                Self._refused(MemoryError(MemoryError.InvalidLayout))
            )
        self._active = next_recipe^
        self._cursor = _GraphState[
            Self.State, Self.ErrorType, Self.Environment
        ]()
        # Yield between iterations. No previous child frame or recipe remains.
        return None


def _create_iteration[
    S: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    condition: def(S, R) thin -> Bool,
    body: def(var S, mut R) thin -> Effect[S, E, R],
](
    capture: _LoopRecipe[S, E, R],
    mut environment: R,
    context: RunContext,
) raises MemoryError -> _Iteration[S, E, R, condition, body]:
    return _Iteration[S, E, R, condition, body].create(capture, environment)


def iterate_with_storage[
    S: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    condition: def(S, R) thin -> Bool,
    body: def(var S, mut R) thin -> Effect[S, E, R],
](
    construction: EffectConstruction[E, R],
    var initial: Effect[S, E, R],
) -> Effect[S, E, R]:
    """Retain the existing iteration cursor and the caller's capacity policy."""
    try:
        var storage = construction.memory().try_clone()
        var retained = initial._try_clone_preserving_refusal(storage)
        return Effect[S, E, R].pending_reason_with_storage[
            _LoopRecipe[S, E, R],
            _Iteration[S, E, R, condition, body],
            _create_iteration[S, E, R, condition, body],
        ](construction, _LoopRecipe[S, E, R](retained^))
    except error:
        return Effect[S, E, R].construction_refused(construction, error^)


def iterate[
    S: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    condition: def(S, R) thin -> Bool,
    body: def(var S, mut R) thin -> Effect[S, E, R],
    on_memory: def(MemoryError) thin -> E,
](var initial: Effect[S, E, R], mut storage: PreparedMemory) -> Effect[S, E, R]:
    """Run initial state, then guarded pending bodies using one child cursor.

    Every successful child retires before the next body factory. A failure
    preserves its complete reason and stops the loop. R and the parent context
    supply all iteration storage and cancellation; this creates no executor.
    """
    comptime Capture = _LoopRecipe[S, E, R]
    comptime Operation = _Iteration[S, E, R, condition, body]
    try:
        # Promote the initial graph before an immutable capture can retain it
        # per run. The original owner is consumed, including on refusal.
        var retained = initial._try_clone_preserving_refusal(storage)
        return Effect[S, E, R].pending_reason[
            Capture, Operation, Operation.create, on_memory
        ](Capture(retained^), storage)
    except error:
        return Effect[S, E, R].refused(error^, on_memory)
