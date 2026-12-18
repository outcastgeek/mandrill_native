"""Mapped child lifetimes over the existing scope/resource and graph engines."""
from .shared import SharedScope, ScopeCloseOperation
from .prepared import PreparedScopeOwner
from .execution import PreparedScopedExecution
from .resource import ResourceBinding
from .owner import ResourceValue
from ..core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    Exit,
    _GraphState,
)
from ..core.outcome import Outcome, FailureReason, PrimaryOutcome, Defect
from ..core.defect import LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot, SlotLease
from ..memory.cleanup import PreparedCleanupConfig, PreparedExitMapper
from ..runtime.poll import (
    PendingOperation,
    RunContext,
    ComposedOperation,
    _poll_operation,
)


@fieldwise_init
struct _Child[
    E: Movable & Deinitable, F: Movable & Deinitable, M: def(var E) -> F
](Movable, UnsafeAuditedCapture):
    var owner: PreparedScopeOwner[Self.E]
    var scope: SharedScope[Self.E]
    var close: ScopeCloseOperation[Self.E]
    var mapper: PreparedExitMapper[Self.F]
    var map: SharedSlot[Self.M]
    var context: RunContext
    var terminal: SlotLease[Optional[Exit[NoneType, Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.M]()

    def into_parts(
        deinit self,
    ) -> Tuple[
        PreparedScopeOwner[Self.E],
        SharedScope[Self.E],
        ScopeCloseOperation[Self.E],
        PreparedExitMapper[Self.F],
        SharedSlot[Self.M],
        RunContext,
        SlotLease[Optional[Exit[NoneType, Self.E]]],
    ]:
        return (
            self.owner^,
            self.scope^,
            self.close^,
            self.mapper^,
            self.map^,
            self.context^,
            self.terminal^,
        )


struct _Close[
    EType: Movable & Deinitable,
    FType: Movable & Deinitable,
    M: def(var EType) -> FType,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Self.FType]
    var child: Optional[_Child[Self.EType, Self.FType, Self.M]]

    def __init__(out self, var child: _Child[Self.EType, Self.FType, Self.M]):
        self.child = child^

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Child[Self.EType, Self.FType, Self.M].audit_capture()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.ScopeCloseDriverDropped))

    def request_interrupt(mut self):
        pass

    def _finish(mut self) -> Outcome[NoneType, Self.E]:
        var owner, scope, close, mapper, map, context, terminal = (
            self.child.take().into_parts()
        )
        var report = scope._unsafe_take_report()
        if not report:
            _ = close^
            _ = context^
            _ = owner^
            return .failure(self.driver_lost())
        var reason = report.take().into_reason()
        terminal.value() = (
            Exit[NoneType, Self.EType]
            .failure(reason.take()) if reason else Exit[NoneType, Self.EType]
            .success(None)
        )

        def convert(var error: Self.EType) {map} -> Self.FType:
            return map.value()(error^)

        var outcome = mapper^.map(terminal.value().take(), convert)
        _ = close^
        _ = context^
        _ = owner^
        return outcome^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if not self.child:
            return None
        var closed = _poll_operation(
            self.child.value().close, self.child.value().context
        )
        context._inherit_readiness(self.child.value().context)
        if not closed:
            return None
        try:
            _ = closed.take().take()
        except reason:
            # A close transport failure still settles the canonical child drain.
            _ = self.child.value().close.settle_driver_loss()
        return self._finish()

    def settle_driver_loss(mut self) -> Self.E:
        if not self.child:
            return self.driver_lost()
        # A lost driver can arrive before the first release poll. Establish the
        # existing canonical close under protection before asking it to settle.
        _ = _poll_operation(
            self.child.value().close, self.child.value().context
        )
        _ = self.child.value().close.settle_driver_loss()
        var result = self._finish()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()


def _release[
    E: Movable & Deinitable, F: Movable & Deinitable, M: def(var E) -> F
](
    none: NoneType, var child: _Child[E, F, M], primary: PrimaryOutcome[F]
) raises FailureReason[F] -> _Close[E, F, M]:
    # Parent primary is deliberately ignored: child close receives Success(()).
    return _Close[E, F, M](child^)


@fieldwise_init
struct _Acquire[
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](Movable, UnsafeAuditedCapture):
    var source: EffectConstruction[Self.E, Self.R]
    var target: EffectConstruction[Self.F, Self.R]
    var execution: PreparedScopedExecution[Self.E]
    var cleanup: PreparedCleanupConfig[Self.F]
    var map: SharedSlot[Self.M]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.M]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.F]()

    @staticmethod
    def acquire(
        capture: Self, mut env: Self.R, mut context: RunContext
    ) -> Exit[_Child[Self.E, Self.F, Self.M], Self.F]:
        try:
            var protected = context._cleanup_context()
            capture.execution.frames._configure_context(protected)
            protected.mask_depth = max(1, protected.mask_depth)
            var map = capture.map.try_clone()
            var mapper = PreparedExitMapper[Self.F].admit(
                capture.cleanup, capture.target.memory()
            )
            var terminal = (
                capture.execution.frames.work()
                .reserve[Optional[Exit[NoneType, Self.E]]]()
                .initialize(None)
            )
            var owner = capture.execution.scopes.checkout(
                application=capture.execution.frames.work()
            )
            var scope = owner.handle()
            scope._capture_cleanup_context(protected)
            var close = scope.close_operation(capture.execution.frames.work())
            return .success(
                _Child[Self.E, Self.F, Self.M](
                    owner^, scope^, close^, mapper^, map^, protected^, terminal^
                )
            )
        except error:
            return .failure(
                FailureReason[Self.F].expected(capture.target._on_memory(error))
            )


def _handle[
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](
    target: EffectConstruction[F, R],
    var resource: ResourceValue[_Child[E, F, M]],
    mut env: R,
) -> Effect[SharedScope[E], F, R]:
    var result: Optional[
        Outcome[SharedScope[E], MemoryError]
    ] = resource.with_value(
        lambda (child: _Child[E, F, M]) -> Outcome[
            SharedScope[E], MemoryError
        ]: _clone_child[E, F, M](child)
    )
    if not result:
        return .die_with_storage(
            target, Defect.library(LibraryDefect.ResourceScopeEnded)
        )
    var selected = result.take()
    try:
        return .from_result_once_with_storage(
            target, Outcome[SharedScope[E], F].success(selected^.take())
        )
    except error:
        return .construction_refused(target, error^)


def _clone_child[
    E: Movable & Deinitable, F: Movable & Deinitable, M: def(var E) -> F
](child: _Child[E, F, M]) -> Outcome[SharedScope[E], MemoryError]:
    try:
        return .success(child.scope.try_clone())
    except error:
        return .failure(error^)


def make_child[
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var E) -> F,
](
    storage: EffectConstruction[E, R],
    target: EffectConstruction[F, R],
    execution: PreparedScopedExecution[E],
    parent: SharedScope[F],
    cleanup: PreparedCleanupConfig[F],
    var mapper: M,
) -> Effect[SharedScope[E], F, R]:
    comptime Child = _Child[E, F, M]
    comptime Acquire = _Acquire[E, F, R, M]
    comptime Binding = ResourceBinding[
        NoneType, Child, F, R, _Close[E, F, M], _release[E, F, M]
    ]
    try:
        PreparedExitMapper[F].validate_bound(
            cleanup, execution.cleanup_config().retained_entries()
        )
        var map = target.memory().reserve[M]().initialize(mapper^).share()
        var capture = Acquire(
            storage.try_clone(),
            target.try_clone(),
            execution.try_clone(),
            cleanup.try_clone(),
            map^,
        )
        var acquisition = Effect[Child, F, R].leaf_context_with_storage[
            Acquire, Acquire.acquire
        ](target, capture^)
        var memory = target.memory().try_clone()
        var binding = Binding.new(acquisition^, None, memory)
        var acquired = binding.acquire_scoped_with_storage(target, parent)
        return acquired^.flat_map_with_storage[
            EffectConstruction[F, R], SharedScope[E], _handle[E, F, R, M]
        ](target, target.try_clone())
    except error:
        return .construction_refused(target, error^)


@fieldwise_init
struct _MapRecipe[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory,
    M: def(var E) -> F,
](Movable):
    var source: Effect[Self.A, Self.E, Self.R]
    var target: EffectConstruction[Self.F, Self.R]
    var cleanup: PreparedCleanupConfig[Self.F]
    var mapper: SharedSlot[Self.M]


@fieldwise_init
struct AdmittedProgram[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory,
    M: def(var E) -> F,
](Movable, UnsafeAuditedCapture):
    """One terminal and mapping authority, admitted before an owned input claim.

    Attachment transfers the provider description into the original graph
    operation without allocating a second interpreter or another terminal.
    """

    comptime Operation = _Mapped[Self.A, Self.E, Self.F, Self.R, Self.M]
    var prepared: PreparedExitMapper[Self.F]
    var map: SharedSlot[Self.M]
    var terminal: SlotLease[Optional[Exit[Self.A, Self.E]]]
    var loss: RunContext

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.M]()

    @staticmethod
    def admit(
        target: EffectConstruction[Self.F, Self.R],
        cleanup: PreparedCleanupConfig[Self.F],
        var mapper: Self.M,
        context: RunContext,
        fallback: PreparedMemory,
    ) raises MemoryError -> Self:
        var prepared = PreparedExitMapper[Self.F].admit(
            cleanup, target.memory()
        )
        return Self.admit_with_mapper(
            target, prepared^, mapper^, context, fallback
        )

    @staticmethod
    def admit_with_mapper(
        target: EffectConstruction[Self.F, Self.R],
        var prepared: PreparedExitMapper[Self.F],
        var mapper: Self.M,
        context: RunContext,
        fallback: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[Self.M]()
        var map = target.memory().reserve[Self.M]().initialize(mapper^).share()
        return Self.admit_shared(prepared^, map^, context, fallback)

    @staticmethod
    def admit_shared(
        var prepared: PreparedExitMapper[Self.F],
        var map: SharedSlot[Self.M],
        context: RunContext,
        fallback: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[Self.M]()
        var work = context.work_memory(fallback)
        var terminal = work.reserve[
            Optional[Exit[Self.A, Self.E]]
        ]().initialize(None)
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
        return Self(prepared^, map^, terminal^, loss^)

    def into_parts(
        deinit self,
    ) -> Tuple[
        PreparedExitMapper[Self.F],
        SharedSlot[Self.M],
        SlotLease[Optional[Exit[Self.A, Self.E]]],
        RunContext,
    ]:
        return self.prepared^, self.map^, self.terminal^, self.loss^

    def _unsafe_attach(
        deinit self,
        var program: Effect[Self.A, Self.E, Self.R],
        mut environment: Self.R,
    ) -> Self.Operation:
        var prepared, map, terminal, loss = self^.into_parts()
        # The containing pending operation pins the same executing R until
        # this child graph settles, just as the canonical scope cursors do.
        return Self.Operation(
            program^,
            Pointer[Self.R, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=environment))
            ),
            prepared^,
            map^,
            terminal^,
            loss^,
        )


struct _Mapped[
    AType: Movable & Deinitable,
    Source: Movable & Deinitable,
    Target: Movable & Deinitable,
    R: HasMemory,
    M: def(var Source) -> Target,
](ComposedOperation):
    comptime A = Self.AType
    comptime E = FailureReason[Self.Target]
    var source: Effect[Self.AType, Self.Source, Self.R]
    var graph: _GraphState[Self.AType, Self.Source, Self.R]
    var environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var mapper: Optional[PreparedExitMapper[Self.Target]]
    var map: SharedSlot[Self.M]
    var terminal: SlotLease[Optional[Exit[Self.AType, Self.Source]]]
    var loss: RunContext
    var done: Bool

    def __init__(
        out self,
        var source: Effect[Self.AType, Self.Source, Self.R],
        environment: Pointer[Self.R, MutUnsafeUntrackedOrigin],
        var mapper: PreparedExitMapper[Self.Target],
        var map: SharedSlot[Self.M],
        var terminal: SlotLease[Optional[Exit[Self.AType, Self.Source]]],
        var loss: RunContext,
    ):
        self.source = source^
        self.graph = _GraphState[Self.AType, Self.Source, Self.R]()
        self.environment = environment
        self.mapper = mapper^
        self.map = map^
        self.terminal = terminal^
        self.loss = loss^
        self.done = False

    def __deinit__(deinit self):
        # The enclosing pending node pins R through canonical graph retirement.
        _ = self.graph^
        _ = self.source^

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.graph._request_interrupt()

    def _finish(
        mut self, var result: Exit[Self.AType, Self.Source]
    ) -> Exit[Self.A, Self.Target]:
        self.done = True
        self.graph = _GraphState[Self.AType, Self.Source, Self.R]()
        self.terminal.value() = result^
        ref map = self.map

        def convert(var error: Self.Source) {map} -> Self.Target:
            return map.value()(error^)

        return self.mapper.take().map(self.terminal.value().take(), convert)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Target]]:
        if self.done:
            return None
        var result = self.graph._unsafe_poll(
            self.source, self.environment[], context
        )
        if not result:
            return None
        context._preserve_terminal_success = True
        return self._finish(result.take())

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.Target]:
        if self.done:
            return .failure(self.driver_lost())
        self.loss.mask_depth = 0
        self.loss.cancellation_requested = True
        var result: Optional[Exit[Self.AType, Self.Source]] = None
        if self.graph._unsafe_started:
            result = self.graph._settle_driver_loss_exit(
                self.source, self.environment[], self.loss
            )
        if result:
            return self._finish(result.take())
        self.done = True
        return .failure(self.driver_lost())


def _start_map[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory,
    M: def(var E) -> F,
](
    recipe: _MapRecipe[A, E, F, R, M], mut env: R, context: RunContext
) raises MemoryError -> _Mapped[A, E, F, R, M]:
    var prepared = PreparedExitMapper[F].admit(
        recipe.cleanup, recipe.target.memory()
    )
    var controls = AdmittedProgram[A, E, F, R, M].admit_shared(
        prepared^, recipe.mapper.try_clone(), context, env.memory()
    )
    var source = recipe.source.try_clone_shared()
    return controls^._unsafe_attach(source^, env)


def map_program[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    R: HasMemory,
    M: def(var E) -> F,
](
    var program: Effect[A, E, R],
    target: EffectConstruction[F, R],
    cleanup: PreparedCleanupConfig[F],
    var mapper: M,
) -> Effect[A, F, R]:
    """Pre-admit mapping, then drive the original graph with its original policy.
    """
    require_owned_capture[M]()
    try:
        var storage = target.memory().try_clone()
        var source = program._try_clone_preserving_refusal(storage)
        var map = target.memory().reserve[M]().initialize(mapper^).share()
        var recipe = _MapRecipe[A, E, F, R, M](
            source^, target.try_clone(), cleanup.try_clone(), map^
        )
        # The canonical pending graph pins this recipe and R until operation
        # settlement; _start_map's R pointer cannot escape as an app value.
        return Effect[A, F, R].unsafe_pending_reason_with_storage[
            _MapRecipe[A, E, F, R, M],
            _Mapped[A, E, F, R, M],
            _start_map[A, E, F, R, M],
        ](target, recipe^)
    except error:
        return .construction_refused(target, error^)
