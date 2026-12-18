"""Reusable tracked descriptions over the existing Effect and scope graph."""
from std.utils import Variant
from std.builtin.rebind import rebind_var, rebind
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    Exit,
    _GraphState,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    RuntimeErrorMapTarget,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from ..memory.storage import (
    MemoryError,
    PreparedMemory,
    SharedSlot,
    SharedErasedLease,
    Reservation,
)
from ..memory.cleanup import PreparedCleanupConfig, PreparedExitMapper
from ..runtime.poll import PendingOperation, ComposedOperation, RunContext
from ..scope.shared import SharedScope
from ..scope.execution import PreparedScopedExecution
from ..scope.scoped import scoped_with_storage
from .atom_ref.context import AtomReadContext


@fieldwise_init
struct _Recipe[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(EffectConstruction[E, R], var AtomReadContext) -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[Self.E, Self.R]
    var run: Self.F

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()


@fieldwise_init
struct _ReadyRecipe[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable):
    var owner: SharedErasedLease
    var invoke: def(SharedErasedLease, var AtomReadContext) thin -> Effect[
        Self.A, Self.E, Self.R
    ]


@fieldwise_init
struct _TrackingCall[E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var context: AtomReadContext
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[AtomReadContext]()
        require_owned_capture[Self.E]()


def _tracking[
    E: Movable & Deinitable, R: HasMemory
](capture: _TrackingCall[E, R], mut env: R) -> Outcome[AtomReadContext, E]:
    try:
        return .success(capture.context.try_clone())
    except error:
        return .failure(capture.construction.capacity_error(error))


@fieldwise_init
struct _Call[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(EffectConstruction[E, R], var AtomReadContext) -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()


def _call[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(EffectConstruction[E, R], var AtomReadContext) -> Effect[A, E, R],
](
    capture: _Call[A, E, R, F], var context: AtomReadContext, mut env: R
) -> Effect[A, E, R]:
    # Installed only together with an owning _Recipe[A,E,R,F] of this layout.
    var pointer = capture.owner._unsafe_data().unsafe_bitcast[
        _Recipe[A, E, R, F]
    ]()
    return pointer[].run(pointer[].construction, context^)


@fieldwise_init
struct _Simple[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(var AtomReadContext) -> Effect[A, E, R],
](
    Movable,
    def(EffectConstruction[E, R], var AtomReadContext) -> Effect[A, E, R],
):
    var run: Self.F

    def __call__(
        self,
        construction: EffectConstruction[Self.E, Self.R],
        var context: AtomReadContext,
    ) -> Effect[Self.A, Self.E, Self.R]:
        return self.run(context^)


struct AtomProgram[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var _recipe: Variant[_ReadyRecipe[Self.A, Self.E, Self.R], MemoryError]
    var _on_capacity: def(MemoryError) thin -> Self.E

    def __init__(
        out self,
        *,
        var unsafe_recipe: Variant[
            _ReadyRecipe[Self.A, Self.E, Self.R], MemoryError
        ],
        on_capacity: def(MemoryError) thin -> Self.E,
    ):
        self._recipe = unsafe_recipe^
        self._on_capacity = on_capacity

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def refused(
        construction: EffectConstruction[Self.E, Self.R], error: MemoryError
    ) -> Self:
        return Self(
            unsafe_recipe=Variant[
                _ReadyRecipe[Self.A, Self.E, Self.R], MemoryError
            ](error.copy()),
            on_capacity=construction._on_memory,
        )

    @staticmethod
    def with_recipe[
        F: def(
            EffectConstruction[Self.E, Self.R], var AtomReadContext
        ) -> Effect[Self.A, Self.E, Self.R]
    ](construction: EffectConstruction[Self.E, Self.R], var run: F) -> Self:
        require_owned_capture[F]()
        try:
            var retained = construction.try_clone()
            var owner = (
                construction.memory()
                .reserve[_Recipe[Self.A, Self.E, Self.R, F]]()
                .initialize(_Recipe[Self.A, Self.E, Self.R, F](retained^, run^))
                .erase()
                .share()
            )
            var ready = _ReadyRecipe[Self.A, Self.E, Self.R](
                owner^, Self._invoke[F]
            )
            return Self(
                unsafe_recipe=Variant[
                    _ReadyRecipe[Self.A, Self.E, Self.R], MemoryError
                ](ready^),
                on_capacity=construction._on_memory,
            )
        except error:
            return Self.refused(construction, error)

    @staticmethod
    def new[
        F: def(var AtomReadContext) -> Effect[Self.A, Self.E, Self.R]
    ](construction: EffectConstruction[Self.E, Self.R], var run: F) -> Self:
        return Self.with_recipe(
            construction, _Simple[Self.A, Self.E, Self.R, F](run^)
        )

    @staticmethod
    def _invoke[
        F: def(
            EffectConstruction[Self.E, Self.R], var AtomReadContext
        ) -> Effect[Self.A, Self.E, Self.R]
    ](owner: SharedErasedLease, var context: AtomReadContext) -> Effect[
        Self.A, Self.E, Self.R
    ]:
        var pointer = owner._unsafe_data().unsafe_bitcast[
            _Recipe[Self.A, Self.E, Self.R, F]
        ]()
        ref construction = pointer[].construction
        try:
            var call = _Call[Self.A, Self.E, Self.R, F](owner.try_clone())
            var tracking = _TrackingCall[Self.E, Self.R](
                context^, construction.try_clone()
            )
            var start = Effect[
                AtomReadContext, Self.E, Self.R
            ]._leaf_with_storage[
                _TrackingCall[Self.E, Self.R], _tracking[Self.E, Self.R]
            ](
                construction, tracking^
            )
            return start^.flat_map_with_storage[
                _Call[Self.A, Self.E, Self.R, F],
                Self.A,
                _call[Self.A, Self.E, Self.R, F],
            ](construction, call^)
        except error:
            return .construction_refused(construction, error^)

    def try_clone(self) raises MemoryError -> Self:
        if self._recipe.isa[MemoryError]():
            return Self(
                unsafe_recipe=Variant[
                    _ReadyRecipe[Self.A, Self.E, Self.R], MemoryError
                ](self._recipe[MemoryError].copy()),
                on_capacity=self._on_capacity,
            )
        ref source = self._recipe[_ReadyRecipe[Self.A, Self.E, Self.R]]
        var ready = _ReadyRecipe[Self.A, Self.E, Self.R](
            source.owner.try_clone(), source.invoke
        )
        return Self(
            unsafe_recipe=Variant[
                _ReadyRecipe[Self.A, Self.E, Self.R], MemoryError
            ](ready^),
            on_capacity=self._on_capacity,
        )

    def clone(self) -> Self:
        try:
            return self.try_clone()
        except error:
            return Self(
                unsafe_recipe=Variant[
                    _ReadyRecipe[Self.A, Self.E, Self.R], MemoryError
                ](error^),
                on_capacity=self._on_capacity,
            )

    def evaluate(
        self, var context: AtomReadContext
    ) -> Effect[Self.A, Self.E, Self.R]:
        if self._recipe.isa[MemoryError]():
            return .refused(self._recipe[MemoryError].copy(), self._on_capacity)
        ref source = self._recipe[_ReadyRecipe[Self.A, Self.E, Self.R]]
        return source.invoke(source.owner, context^)

    @staticmethod
    def from_effect(
        construction: EffectConstruction[Self.E, Self.R],
        var effect: Effect[Self.A, Self.E, Self.R],
    ) -> Self:
        try:
            var memory = construction.memory().try_clone()
            var shared = effect._try_clone_preserving_refusal(memory)
            return Self.with_recipe(
                construction, _FromEffect[Self.A, Self.E, Self.R](shared^)
            )
        except error:
            return Self.refused(construction, error)

    @staticmethod
    def succeed_with[
        F: def() -> Self.A
    ](construction: EffectConstruction[Self.E, Self.R], var factory: F) -> Self:
        try:
            return Self.with_recipe(
                construction,
                _Succeed[Self.A, Self.E, Self.R, F](
                    construction.capture(factory^)
                ),
            )
        except error:
            return Self.refused(construction, error)

    @staticmethod
    def defer[
        F: def() -> Self
    ](construction: EffectConstruction[Self.E, Self.R], var factory: F) -> Self:
        return Self.with_recipe(
            construction, _Deferred[Self.A, Self.E, Self.R, F](factory^)
        )

    def map[
        B: Movable & Deinitable, F: def(var Self.A) -> B
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var transform: F,
    ) -> AtomProgram[B, Self.E, Self.R]:
        try:
            return AtomProgram[B, Self.E, Self.R].with_recipe(
                construction,
                _Map[Self.A, B, Self.E, Self.R, F](
                    self^, construction.capture(transform^)
                ),
            )
        except error:
            return AtomProgram[B, Self.E, Self.R].refused(construction, error)

    def flat_map[
        B: Movable & Deinitable,
        F: def(var Self.A) -> AtomProgram[B, Self.E, Self.R],
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var next: F,
    ) -> AtomProgram[B, Self.E, Self.R]:
        try:
            return AtomProgram[B, Self.E, Self.R].with_recipe(
                construction,
                _Flat[Self.A, B, Self.E, Self.R, F](
                    self^, construction.capture(next^)
                ),
            )
        except error:
            return AtomProgram[B, Self.E, Self.R].refused(construction, error)


@fieldwise_init
struct _FromEffect[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    Movable,
    def(EffectConstruction[E, R], var AtomReadContext) -> Effect[A, E, R],
):
    var effect: Effect[Self.A, Self.E, Self.R]

    def __call__(
        self,
        construction: EffectConstruction[Self.E, Self.R],
        var context: AtomReadContext,
    ) -> Effect[Self.A, Self.E, Self.R]:
        try:
            return self.effect.try_clone_shared()
        except error:
            return .construction_refused(construction, error^)


def _make_value[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def() -> A,
](factory: SharedSlot[F], mut env: R) -> Outcome[A, E]:
    return .success(factory.value()())


@fieldwise_init
struct _Succeed[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def() -> A,
](
    Movable,
    def(EffectConstruction[E, R], var AtomReadContext) -> Effect[A, E, R],
):
    var factory: SharedSlot[Self.F]

    def __call__(
        self,
        construction: EffectConstruction[Self.E, Self.R],
        var context: AtomReadContext,
    ) -> Effect[Self.A, Self.E, Self.R]:
        try:
            return Effect[Self.A, Self.E, Self.R]._leaf_with_storage[
                SharedSlot[Self.F], _make_value[Self.A, Self.E, Self.R, Self.F]
            ](construction, self.factory.try_clone())
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _Deferred[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def() -> AtomProgram[A, E, R],
](
    Movable,
    def(EffectConstruction[E, R], var AtomReadContext) -> Effect[A, E, R],
):
    var factory: Self.F

    def __call__(
        self,
        construction: EffectConstruction[Self.E, Self.R],
        var context: AtomReadContext,
    ) -> Effect[Self.A, Self.E, Self.R]:
        return self.factory().evaluate(context^)


def _mapped[
    A: Movable & Deinitable, B: Movable & Deinitable, F: def(var A) -> B
](callback: SharedSlot[F], var value: A) -> B:
    return callback.value()(value^)


@fieldwise_init
struct _Map[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(var A) -> B,
](
    Movable,
    def(EffectConstruction[E, R], var AtomReadContext) -> Effect[B, E, R],
):
    var source: AtomProgram[Self.A, Self.E, Self.R]
    var mapper: SharedSlot[Self.F]

    def __call__(
        self,
        construction: EffectConstruction[Self.E, Self.R],
        var context: AtomReadContext,
    ) -> Effect[Self.B, Self.E, Self.R]:
        try:
            var held = self.mapper.try_clone()
            return self.source.evaluate(context^).map_with_storage[
                SharedSlot[Self.F], Self.B, _mapped[Self.A, Self.B, Self.F]
            ](construction, held^)
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _Next[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(var A) -> AtomProgram[B, E, R],
](Movable, UnsafeAuditedCapture):
    var tracking: AtomReadContext
    var next: SharedSlot[Self.F]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()


def _next[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(var A) -> AtomProgram[B, E, R],
](capture: _Next[A, B, E, R, F], var value: A, mut env: R) -> Effect[B, E, R]:
    var tracking: AtomReadContext
    try:
        tracking = capture.tracking.try_clone()
    except error:
        return .construction_refused(capture.construction, error^)
    return capture.next.value()(value^).evaluate(tracking^)


@fieldwise_init
struct _Flat[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(var A) -> AtomProgram[B, E, R],
](
    Movable,
    def(EffectConstruction[E, R], var AtomReadContext) -> Effect[B, E, R],
):
    var source: AtomProgram[Self.A, Self.E, Self.R]
    var next: SharedSlot[Self.F]

    def __call__(
        self,
        construction: EffectConstruction[Self.E, Self.R],
        var context: AtomReadContext,
    ) -> Effect[Self.B, Self.E, Self.R]:
        try:
            var first = context.try_clone()
            var held = _Next[Self.A, Self.B, Self.E, Self.R, Self.F](
                context^, self.next.try_clone(), construction.try_clone()
            )
            return self.source.evaluate(first^).flat_map_with_storage[
                _Next[Self.A, Self.B, Self.E, Self.R, Self.F],
                Self.B,
                _next[Self.A, Self.B, Self.E, Self.R, Self.F],
            ](construction, held^)
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _ErrorMapCell[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    M: def(var E) -> F,
](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var target: Optional[PreparedExitMapper[Self.F]]
    var mapper: SharedSlot[Self.M]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.M]()


@fieldwise_init
struct _ErrorMap[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory,
    M: def(var E) -> F,
](
    Movable,
    def(EffectConstruction[F, R], var AtomReadContext) -> Effect[A, F, R],
):
    var source: AtomProgram[Self.A, Self.E, Self.R]
    var mapper: SharedSlot[Self.M]
    var cleanup: PreparedCleanupConfig[Self.F]

    def __call__(
        self,
        construction: EffectConstruction[Self.F, Self.R],
        var context: AtomReadContext,
    ) -> Effect[Self.A, Self.F, Self.R]:
        try:
            var plan = _MapErrorRun[Self.A, Self.E, Self.F, Self.R, Self.M](
                self.source.try_clone(), context^, construction.try_clone()
            )
            var admission = _MapErrorAdmission[
                Self.A, Self.E, Self.F, Self.R, Self.M
            ](
                self.mapper.try_clone(),
                self.cleanup.try_clone(),
                construction.try_clone(),
            )
            var first = Effect[
                SharedSlot[_ErrorMapCell[Self.A, Self.E, Self.F, Self.M]],
                Self.F,
                Self.R,
            ]._leaf_with_storage[
                _MapErrorAdmission[Self.A, Self.E, Self.F, Self.R, Self.M],
                _admit_error_map[Self.A, Self.E, Self.F, Self.R, Self.M],
            ](
                construction, admission^
            )
            return first^.flat_map_with_storage[
                _MapErrorRun[Self.A, Self.E, Self.F, Self.R, Self.M],
                Self.A,
                _start_error_map[Self.A, Self.E, Self.F, Self.R, Self.M],
            ](construction, plan^)
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _MapErrorAdmission[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory,
    M: def(var E) -> F,
](Movable, UnsafeAuditedCapture):
    var mapper: SharedSlot[Self.M]
    var cleanup: PreparedCleanupConfig[Self.F]
    var construction: EffectConstruction[Self.F, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.M]()


def _admit_error_map[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory,
    M: def(var E) -> F,
](capture: _MapErrorAdmission[A, E, F, R, M], mut env: R) -> Outcome[
    SharedSlot[_ErrorMapCell[A, E, F, M]], F
]:
    try:
        var cell = capture.construction.memory().reserve[
            _ErrorMapCell[A, E, F, M]
        ]()
        var target = PreparedExitMapper[F].admit(
            capture.cleanup, capture.construction.memory()
        )
        var mapping = capture.mapper.try_clone()
        return .success(
            cell
            ^.initialize(
                _ErrorMapCell[A, E, F, M](
                    BlockingSpinLock(), Optional(target^), mapping^
                )
            ).share()
        )
    except error:
        return .failure(capture.construction.capacity_error(error))


@fieldwise_init
struct _MapErrorRun[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory,
    M: def(var E) -> F,
](Movable, UnsafeAuditedCapture):
    var source: AtomProgram[Self.A, Self.E, Self.R]
    var context: AtomReadContext
    var construction: EffectConstruction[Self.F, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.M]()


def _start_error_map[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory,
    M: def(var E) -> F,
](
    capture: _MapErrorRun[A, E, F, R, M],
    var cell: SharedSlot[_ErrorMapCell[A, E, F, M]],
    mut env: R,
) -> Effect[A, F, R]:
    try:
        var context = capture.context.try_clone()
        var storage = capture.construction.memory().try_clone()
        var evaluated = capture.source.evaluate(context^)
        var original = evaluated._try_clone_preserving_refusal(storage)
        var isolated = Effect[
            Exit[A, E], F, R
        ].unsafe_pending_reason_with_storage[
            _MapOriginalRecipe[A, E, R],
            _MapOriginal[A, E, F, R],
            _start_original[A, E, F, R],
        ](
            capture.construction, _MapOriginalRecipe[A, E, R](original^)
        )
        return isolated^.fold_exit_with_storage[
            SharedSlot[_ErrorMapCell[A, E, F, M]],
            A,
            F,
            _map_captured_program_exit[A, E, F, M],
        ](capture.construction, cell^)
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct _MapOriginalRecipe[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable):
    var program: Effect[Self.A, Self.E, Self.R]


struct _MapOriginal[
    AType: Movable & Deinitable,
    SourceError: Movable & Deinitable,
    TargetError: Movable & Deinitable,
    R: HasMemory,
](ComposedOperation):
    comptime A = Exit[Self.AType, Self.SourceError]
    comptime E = FailureReason[Self.TargetError]
    var program: Effect[Self.AType, Self.SourceError, Self.R]
    var graph: _GraphState[Self.AType, Self.SourceError, Self.R]
    var environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var loss: RunContext
    var done: Bool

    def __init__(
        out self,
        var program: Effect[Self.AType, Self.SourceError, Self.R],
        environment: Pointer[Self.R, MutUnsafeUntrackedOrigin],
        var loss: RunContext,
    ):
        self.program = program^
        self.graph = _GraphState[Self.AType, Self.SourceError, Self.R]()
        self.environment = environment
        self.loss = loss^
        self.done = False

    def __deinit__(deinit self):
        _ = self.graph^
        _ = self.loss^
        _ = self.program^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        var result = self.graph._unsafe_poll(
            self.program, self.environment[], context
        )
        if not result:
            return None
        self.done = True
        self.graph = _GraphState[Self.AType, Self.SourceError, Self.R]()
        context._preserve_terminal_success = True
        return Outcome[Self.A, Self.E].success(result.take())

    def request_interrupt(mut self):
        self.graph._request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        var result: Optional[Exit[Self.AType, Self.SourceError]] = None
        if not self.done and self.graph._unsafe_started:
            self.loss.mask_depth = 0
            self.loss.cancellation_requested = True
            result = self.graph._settle_driver_loss_exit(
                self.program, self.environment[], self.loss
            )
        self.done = True
        self.graph = _GraphState[Self.AType, Self.SourceError, Self.R]()
        if result:
            return Outcome[Self.A, Self.E].success(result.take())
        return Outcome[Self.A, Self.E].failure(self.driver_lost())


def _start_original[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory,
](
    capture: _MapOriginalRecipe[A, E, R],
    mut environment: R,
    context: RunContext,
) raises MemoryError -> _MapOriginal[A, E, F, R]:
    # The canonical pending cursor retains this exact recipe and actual R until
    # graph retirement. The pointer is not returned as an application value.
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
    return _MapOriginal[A, E, F, R](
        capture.program.try_clone_shared(),
        Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=environment))
        ),
        loss^,
    )


def _map_captured_program_exit[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    M: def(var E) -> F,
](
    cell: SharedSlot[_ErrorMapCell[A, E, F, M]], var result: Exit[Exit[A, E], F]
) -> Exit[A, F]:
    var original: Exit[A, E]
    try:
        original = result^.take()
    except reason:
        return .failure(reason^)
    return _map_program_exit(cell, original^)


def _map_program_exit[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    M: def(var E) -> F,
](cell: SharedSlot[_ErrorMapCell[A, E, F, M]], var result: Exit[A, E]) -> Exit[
    A, F
]:
    var target: Optional[PreparedExitMapper[F]] = None
    var pointer = cell._unsafe_mut_pointer()
    with BlockingScopedLock(pointer[].gate):
        if pointer[].target:
            target = pointer[].target.take()
    if not target:
        return .failure(
            FailureReason[F].defected(
                Defect.library(LibraryDefect.MissingInterpreterOutcome)
            )
        )

    def map_error(var error: E) {cell} -> F:
        return cell.value().mapper.value()(error^)

    return target.take().map(result^, map_error)


__extension AtomProgram:
    def map_error[
        F: Movable & Deinitable, M: def(var Self.E) -> F
    ](
        deinit self,
        construction: EffectConstruction[F, Self.R],
        cleanup: PreparedCleanupConfig[F],
        var mapper: M,
    ) -> AtomProgram[Self.A, F, Self.R]:
        try:
            var mapping = construction.capture(mapper^)
            var retained = cleanup.try_clone()
            return AtomProgram[Self.A, F, Self.R].with_recipe(
                construction,
                _ErrorMap[Self.A, Self.E, F, Self.R, M](
                    self^, mapping^, retained^
                ),
            )
        except error:
            return AtomProgram[Self.A, F, Self.R].refused(construction, error)


trait AtomBindable(Deinitable, Movable):
    """Marker for canonical inputs; bind overloads enforce their exact roles."""

    pass


__extension AtomProgram(AtomBindable):
    def in_context(
        deinit self,
        var tracking: AtomReadContext,
        scope: SharedScope[Self.E],
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Effect[Self.A, Self.E, Self.R]:
        return self.evaluate(tracking^)


__extension Effect(AtomBindable):
    def in_context(
        deinit self,
        var tracking: AtomReadContext,
        scope: SharedScope[Self.E],
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Self:
        return self^


from ..scope.resource import ResourceBinding


__extension ResourceBinding(AtomBindable):
    def in_context(
        deinit self,
        var tracking: AtomReadContext,
        scope: SharedScope[Self.E],
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Effect[ResourceValue[Self.T], Self.E, Self.R]:
        return self.acquire_scoped_with_storage(construction, scope)


from ..scope.owner import ResourceValue


@fieldwise_init
struct AtomProgramContext[E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var tracking: AtomReadContext
    var scope: SharedScope[Self.E]
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.tracking.try_clone(),
            self.scope.try_clone(),
            self.construction.try_clone(),
        )

    def bind[
        A: Movable & Deinitable
    ](self, var program: AtomProgram[A, Self.E, Self.R]) -> Effect[
        A, Self.E, Self.R
    ]:
        try:
            var scope = self.scope.try_clone()
            var tracking = self.tracking.try_clone()
            return program^.in_context(tracking^, scope, self.construction)
        except error:
            return .construction_refused(self.construction, error^)

    def bind[
        A: Movable & Deinitable
    ](self, var program: Effect[A, Self.E, Self.R]) -> Effect[
        A, Self.E, Self.R
    ]:
        try:
            var scope = self.scope.try_clone()
            var tracking = self.tracking.try_clone()
            return program^.in_context(tracking^, scope, self.construction)
        except error:
            return .construction_refused(self.construction, error^)

    def bind[
        C: Movable & Deinitable,
        T: Movable & Deinitable,
        Release: PendingOperation,
        release: def(
            C, var T, PrimaryOutcome[Self.E]
        ) thin raises FailureReason[Self.E] -> Release,
    ](
        self,
        var program: ResourceBinding[C, T, Self.E, Self.R, Release, release],
    ) -> Effect[ResourceValue[T], Self.E, Self.R] where conforms_to(
        Self.R, HasMemory & Deinitable
    ):
        try:
            var scope = self.scope.try_clone()
            var tracking = self.tracking.try_clone()
            return program^.in_context(tracking^, scope, self.construction)
        except error:
            return .construction_refused(self.construction, error^)

    def cooperate(self) -> Effect[NoneType, Self.E, Self.R]:
        return Effect[NoneType, Self.E, Self.R].pending_reason_with_storage[
            NoneType, _Cooperate[Self.E], _make_cooperate[Self.E, Self.R]
        ](self.construction, None)


from ..runtime.poll import PendingOperation, RunContext


struct _Cooperate[X: Movable & Deinitable](PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Self.X]
    var yielded: Bool

    def __init__(out self):
        self.yielded = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if context.interrupted():
            return Outcome[NoneType, Self.E].failure(Self.E.interrupted())
        if not self.yielded:
            self.yielded = True
            if context._wake:
                context._wake_armed = True
                context._wake.value().notify()
            return None
        return Outcome[NoneType, Self.E].success(None)

    def request_interrupt(mut self):
        pass

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _make_cooperate[
    E: Movable & Deinitable, R: HasMemory
](
    capture: NoneType, mut env: R, context: RunContext
) raises MemoryError -> _Cooperate[E]:
    return _Cooperate[E]()


@fieldwise_init
struct _Body[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(var AtomProgramContext[E, R]) -> Effect[A, E, R],
](
    Movable,
    def(EffectConstruction[E, R], var AtomReadContext) -> Effect[A, E, R],
):
    var factory: SharedSlot[Self.F]
    var execution: PreparedScopedExecution[Self.E]

    def __call__(
        self,
        construction: EffectConstruction[Self.E, Self.R],
        var context: AtomReadContext,
    ) -> Effect[Self.A, Self.E, Self.R]:
        try:
            var run = _BodyRun[Self.A, Self.E, Self.R, Self.F](
                self.factory.try_clone(), context^, construction.try_clone()
            )
            return scoped_with_storage[
                _BodyRun[Self.A, Self.E, Self.R, Self.F],
                Self.A,
                Self.E,
                Self.R,
                _make_body[Self.A, Self.E, Self.R, Self.F],
            ](construction, run^, 0, Optional(self.execution.try_clone()))
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _BodyRun[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(var AtomProgramContext[E, R]) -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture):
    var factory: SharedSlot[Self.F]
    var tracking: AtomReadContext
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()


def _make_body[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    F: def(var AtomProgramContext[E, R]) -> Effect[A, E, R],
](
    capture: _BodyRun[A, E, R, F], scope: SharedScope[E], mut env: R
) raises FailureReason[E] -> Effect[A, E, R]:
    try:
        var context = AtomProgramContext[E, R](
            capture.tracking.try_clone(),
            scope.try_clone(),
            capture.construction.try_clone(),
        )
        return capture.factory.value()(context^)
    except error:
        raise FailureReason[E].expected(
            capture.construction.capacity_error(error)
        )


__extension AtomProgram:
    @staticmethod
    def from_body[
        F: def(var AtomProgramContext[Self.E, Self.R]) -> Effect[
            Self.A, Self.E, Self.R
        ]
    ](
        construction: EffectConstruction[Self.E, Self.R],
        execution: PreparedScopedExecution[Self.E],
        var factory: F,
    ) -> Self:
        try:
            var body = construction.capture(factory^)
            var scoped = execution.try_clone()
            return Self.with_recipe(
                construction, _Body[Self.A, Self.E, Self.R, F](body^, scoped^)
            )
        except error:
            return Self.refused(construction, error)


from .atom_ref.runtime import AtomRef
from .atom_ref.errors import AtomRefError, AtomDependencyError
from .atom.runtime import Atom
from ..concurrent.pub_sub import PayloadView
from ..cache.shared import SharedValue


__extension AtomProgram:
    @staticmethod
    def read[
        Value: Movable & Deinitable
    ](
        construction: EffectConstruction[AtomRefError, Self.R],
        var source: AtomRef[Value],
    ) -> AtomProgram[
        PayloadView[Value], AtomRefError, Self.R
    ] where conforms_to(
        Self.R, HasMemory & Deinitable
    ):
        comptime assert (
            Self.A == PayloadView[Value] and Self.E == AtomRefError
        ), "source read must preserve its exact value and error roles"

        def read(
            selected: EffectConstruction[AtomRefError, Self.R],
            var context: AtomReadContext,
        ) {var source^} -> Effect[PayloadView[Value], AtomRefError, Self.R]:
            try:
                var memory = selected.memory().try_clone()
                return context.read[Value, Self.R](source, memory)
            except error:
                return .construction_refused(selected, error^)

        return AtomProgram[
            PayloadView[Value], AtomRefError, Self.R
        ].with_recipe(construction, read^)

    @staticmethod
    def read_derived[
        Value: Movable & Deinitable, Error: Movable & Deinitable
    ](
        construction: EffectConstruction[AtomDependencyError[Error], Self.R],
        var source: Atom[Value, Error, Self.R],
    ) -> AtomProgram[SharedValue[Value], AtomDependencyError[Error], Self.R]:
        comptime assert (
            Self.A == SharedValue[Value]
            and Self.E == AtomDependencyError[Error]
        ), (
            "derived read must preserve its exact value and dependency error"
            " roles"
        )

        def read(
            selected: EffectConstruction[AtomDependencyError[Error], Self.R],
            var context: AtomReadContext,
        ) {var source^} -> Effect[
            SharedValue[Value], AtomDependencyError[Error], Self.R
        ]:
            try:
                var memory = selected.memory().try_clone()
                return context.read_derived(source, memory)
            except error:
                return .construction_refused(selected, error^)

        return AtomProgram[
            SharedValue[Value], AtomDependencyError[Error], Self.R
        ].with_recipe(construction, read^)


from .atom_native.factory import NativeAtomBodyFactory
from .atom_native.program import native_from_body


__extension AtomProgram:
    @staticmethod
    def from_body[
        F: NativeAtomBodyFactory
    ](
        construction: EffectConstruction[Self.E, Self.R],
        execution: PreparedScopedExecution[Self.E],
        var factory: F,
    ) -> Self where (F.Value == Self.A) where (F.Error == Self.E) where (
        F.Environment == Self.R
    ):
        comptime assert (
            F.Value == Self.A
        ), "native Atom body value must match AtomProgram"
        comptime assert (
            F.Error == Self.E
        ), "native Atom body error must match AtomProgram"
        comptime assert (
            F.Environment == Self.R
        ), "native Atom body environment must match AtomProgram"
        return rebind_var[Self](
            native_from_body[F](
                rebind[EffectConstruction[F.Error, F.Environment]](
                    construction
                ),
                rebind[PreparedScopedExecution[F.Error]](execution),
                factory^,
            )
        )
