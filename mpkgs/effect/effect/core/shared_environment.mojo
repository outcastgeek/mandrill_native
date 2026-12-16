"""Explicit shared environments with FIFO exclusive invocation ownership."""
from .computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    Exit,
    _GraphState,
)
from .outcome import Outcome, FailureReason, Defect
from .defect import LibraryDefect
from .capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot, SlotLease
from ..concurrent.semaphore import (
    Semaphore,
    SemaphoreError,
    PositiveWeight,
    PreparedSemaphoreAcquire,
    PreparedSemaphorePermit,
)
from ..runtime.poll import ComposedOperation, RunContext, _poll_operation


@fieldwise_init
struct _Environment[R: HasMemory & Deinitable](Movable, UnsafeAuditedCapture):
    var environment: Self.R
    var gate: Semaphore

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()


@fieldwise_init
struct SharedEnvironment[Inner: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Own the supplied R once; aliases share FIFO invocation authority."""

    var _state: SharedSlot[_Environment[Self.Inner]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Inner]()

    @staticmethod
    def new(
        var environment: Self.Inner, controls: PreparedMemory
    ) raises SemaphoreError -> Self:
        require_owned_capture[Self.Inner]()
        var gate = Semaphore.full(controls, PositiveWeight(1))
        try:
            return Self(
                controls.reserve[_Environment[Self.Inner]]()
                .initialize(_Environment[Self.Inner](environment^, gate^))
                .share()
            )
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def provide[
        A: Movable & Deinitable, E: Movable & Deinitable, Outer: HasMemory
    ](
        self,
        var program: Effect[A, E, Self.Inner],
        target: EffectConstruction[E, Outer],
    ) -> Effect[A, E, Outer]:
        var bound = program._unsafe_cleanup_bound
        var retained: Effect[A, E, Self.Inner]
        try:
            var storage = target.memory().try_clone()
            retained = program._try_clone_preserving_refusal(storage)
        except error:
            return .construction_refused(target, error^)
        var result = self.provide_with[
            A, E, Outer, Effect[A, E, Self.Inner], _provided[A, E, Self.Inner]
        ](target, retained^)
        result._unsafe_cleanup_bound = bound
        return result^

    def provide_with[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        Outer: HasMemory,
        C: Movable & Deinitable,
        make: def(
            C, mut Self.Inner, RunContext
        ) thin raises MemoryError -> Effect[A, E, Self.Inner],
    ](self, target: EffectConstruction[E, Outer], var capture: C) -> Effect[
        A, E, Outer
    ]:
        comptime Recipe = _Recipe[A, E, Self.Inner, Outer, C, make]
        try:
            var recipe = (
                target.memory()
                .reserve[Recipe]()
                .initialize(
                    Recipe(self.try_clone(), capture^, target.try_clone())
                )
                .share()
            )
            return Effect[A, E, Outer].pending_reason_with_storage[
                SharedSlot[Recipe],
                _Run[A, E, Self.Inner, Outer, C, make],
                _start[A, E, Self.Inner, Outer, C, make],
            ](target, recipe^)
        except error:
            return .construction_refused(target, error^)


def _provided[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    program: Effect[A, E, R], mut environment: R, context: RunContext
) raises MemoryError -> Effect[A, E, R]:
    return program.try_clone_shared()


@fieldwise_init
struct _Recipe[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory,
    C: Movable & Deinitable,
    make: def(C, mut Inner, RunContext) thin raises MemoryError -> Effect[
        A, E, Inner
    ],
](Movable, UnsafeAuditedCapture):
    var environment: SharedEnvironment[Self.Inner]
    var capture: Self.C
    var target: EffectConstruction[Self.E, Self.Outer]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Inner]()
        require_owned_capture[Self.C]()
        require_owned_capture[Self.E]()


struct _Run[
    Value: Movable & Deinitable,
    Error: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory,
    C: Movable & Deinitable,
    make: def(C, mut Inner, RunContext) thin raises MemoryError -> Effect[
        Value, Error, Inner
    ],
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.Error]
    comptime Recipe = _Recipe[
        Self.Value, Self.Error, Self.Inner, Self.Outer, Self.C, Self.make
    ]
    var recipe: SharedSlot[Self.Recipe]
    var waiting: Optional[PreparedSemaphoreAcquire]
    var permit: Optional[PreparedSemaphorePermit]
    var program: Optional[Effect[Self.A, Self.Error, Self.Inner]]
    var graph: _GraphState[Self.A, Self.Error, Self.Inner]
    var terminal: SlotLease[Optional[Exit[Self.A, Self.Error]]]
    var loss: RunContext
    var initial: Optional[Self.E]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Recipe]()

    def __init__(
        out self,
        var recipe: SharedSlot[Self.Recipe],
        var terminal: SlotLease[Optional[Exit[Self.A, Self.Error]]],
        var loss: RunContext,
        var waiting: Optional[PreparedSemaphoreAcquire],
        var initial: Optional[Self.E],
    ):
        self.recipe = recipe^
        self.terminal = terminal^
        self.loss = loss^
        self.waiting = waiting^
        self.initial = initial^
        self.permit = None
        self.program = None
        self.graph = _GraphState[Self.A, Self.Error, Self.Inner]()
        self.done = False

    def __deinit__(deinit self):
        # Destroy all borrowed-inner graph state before returning exclusivity.
        _ = self.graph^
        _ = self.program^
        _ = self.permit^
        _ = self.waiting^
        _ = self.recipe^

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.waiting:
            self.waiting.value().request_interrupt()
        if self.permit:
            self.graph._request_interrupt()

    def _gate_failure(self, var error: SemaphoreError) -> Self.E:
        if error.memory:
            return .expected(
                self.recipe.value().target._on_memory(error.memory.take())
            )
        if error.code == SemaphoreError.interrupted:
            return self.cancelled()
        if error.code == SemaphoreError.driver_lost:
            return self.driver_lost()
        # No public alias exposes the private one-permit gate or can close it.
        return .defected(
            Defect.library(LibraryDefect.PreparedEnvironmentAliasMismatch)
        )

    def _finish(
        mut self, var result: Exit[Self.A, Self.Error]
    ) -> Exit[Self.A, Self.Error]:
        self.done = True
        self.terminal.value() = result^
        self.graph = _GraphState[Self.A, Self.Error, Self.Inner]()
        self.program = None
        # Canonical permit destruction returns the invocation before output.
        self.permit = None
        self.waiting = None
        return self.terminal.value().take()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Error]]:
        if self.done:
            return None
        if self.initial:
            return self._finish(.failure(self.initial.take()))
        if not self.permit:
            var acquired = _poll_operation(self.waiting.value(), context)
            if not acquired:
                return None
            try:
                self.permit = acquired.take().take()
            except error:
                return self._finish(.failure(self._gate_failure(error^)))
            self.waiting = None
        var state = self.recipe.value().environment._state._unsafe_mut_pointer()
        # Only this retained permit authorizes a mutable borrow of InnerR.
        if not self.program:
            try:
                self.program = Self.make(
                    self.recipe.value().capture, state[].environment, context
                )
            except error:
                return self._finish(
                    .failure(
                        .expected(self.recipe.value().target._on_memory(error))
                    )
                )
        var result = self.graph._unsafe_poll(
            self.program.value(), state[].environment, context
        )
        if not result:
            return None
        context._preserve_terminal_success = True
        return self._finish(result.take())

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.Error]:
        if self.done:
            return .failure(self.driver_lost())
        if self.initial:
            return self._finish(.failure(self.initial.take()))
        if self.permit and self.program and self.graph._unsafe_started:
            var state = (
                self.recipe.value().environment._state._unsafe_mut_pointer()
            )
            self.loss.mask_depth = 0
            self.loss.cancellation_requested = True
            var result = self.graph._settle_driver_loss_exit(
                self.program.value(), state[].environment, self.loss
            )
            if result:
                return self._finish(result.take())
        return self._finish(.failure(self.driver_lost()))


def _start[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory,
    C: Movable & Deinitable,
    make: def(C, mut Inner, RunContext) thin raises MemoryError -> Effect[
        A, E, Inner
    ],
](
    recipe: SharedSlot[_Recipe[A, E, Inner, Outer, C, make]],
    mut outer: Outer,
    context: RunContext,
) raises MemoryError -> _Run[A, E, Inner, Outer, C, make]:
    comptime Op = _Run[A, E, Inner, Outer, C, make]
    var held = recipe.try_clone()
    var work = context.work_memory(recipe.value().target.memory())
    var terminal = work.reserve[Optional[Exit[A, E]]]().initialize(None)
    var loss = RunContext()
    loss.mask_depth = context.mask_depth
    loss.trace = context.trace.try_clone()
    if context._work_frames:
        loss._work_frames = context._work_frames.value().try_clone()
    if context._cleanup_frames:
        loss._cleanup_frames = context._cleanup_frames.value().try_clone()
    if context._root_cancellations:
        loss._root_cancellations = (
            context._root_cancellations.value().try_clone()
        )
    if context._child_cancellations:
        loss._child_cancellations = (
            context._child_cancellations.value().try_clone()
        )
    var waiting: PreparedSemaphoreAcquire
    try:
        waiting = (
            recipe.value()
            .environment._state.value()
            .gate._engine.acquire(PositiveWeight(1))
        )
    except error:
        var operation = Op(held^, terminal^, loss^, None, None)
        operation.initial = operation._gate_failure(error^)
        return operation^
    return Op(held^, terminal^, loss^, Optional(waiting^), None)
