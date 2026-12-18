"""Terminal Effect racing using canonical MAX launch, child and scope custody."""
from .max_cpu import (
    MAXCPUProvider,
    HasMAXTaskProvider,
    RawEffectFiberOperation,
    _EffectErrorDomain,
    _MAXStartStorage,
    _EffectStartStorage,
    _prepare_effect_start_checked,
    _complete_queued_effect_start,
    _EffectRaceWitness,
)
from .shared_fork import HasTaskEnvironment
from .poll import PendingOperation, RunContext, _BlockingJoinableOperation
from ..core.computation import (
    Effect,
    EffectConstruction,
    Exit,
    _capacity_reason,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import (
    FailureReason,
    Defect,
    LibraryDefect,
    CleanupCustody,
    CleanupRecord,
    PrimaryOutcome,
    Finalization,
)
from ..memory.storage import (
    HasMemory,
    MemoryError,
    PreparedMemory,
    SharedSlot,
    Reservation,
)
from ..scope.owner import (
    ScopeOwner,
    OwnedFiber,
    _PreparedOwnedChild,
    retain_cleanup_failure,
)
from ..scope.shared import SharedScope


struct _QueuedRaceChild[
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & Deinitable,
    width: Int,
](PendingOperation, UnsafeAuditedCapture, _BlockingJoinableOperation):
    comptime A = Self.Value
    comptime E = FailureReason[Self.Domain]
    comptime Native = RawEffectFiberOperation[
        Self.A, Self.Domain, Self.R, Self.width
    ]
    comptime Worker = Self.Native.Worker
    var worker: Optional[Self.Worker]
    var storage: Optional[
        _MAXStartStorage[Self.Native.Job, Self.Domain, Self.width]
    ]
    var prepared: Optional[
        _EffectStartStorage[Self.A, Self.R, _EffectErrorDomain[Self.Domain]]
    ]
    var recipe: Optional[Effect[Self.A, Self.Domain, Self.R]]
    var environment: Optional[Self.R]
    var native: Optional[Self.Native]
    var witness: SharedSlot[_EffectRaceWitness]
    var index: Int
    var on_memory: Optional[def(MemoryError) thin -> Self.Domain]
    var cancelled_: Bool
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.Domain]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var worker: Self.Worker,
        var storage: Optional[
            _MAXStartStorage[Self.Native.Job, Self.Domain, Self.width]
        ],
        var prepared: _EffectStartStorage[
            Self.A, Self.R, _EffectErrorDomain[Self.Domain]
        ],
        var recipe: Effect[Self.A, Self.Domain, Self.R],
        var environment: Self.R,
        var witness: SharedSlot[_EffectRaceWitness],
        index: Int,
        on_memory: Optional[def(MemoryError) thin -> Self.Domain],
    ):
        self.worker = worker^
        self.storage = storage^
        self.prepared = prepared^
        self.recipe = recipe^
        self.environment = environment^
        self.native = None
        self.witness = witness^
        self.index = index
        self.on_memory = on_memory
        self.cancelled_ = False
        self.done = False

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.cancelled_ = True
        if self.native:
            self.native.value().request_interrupt()

    def _terminal(
        mut self, var exit: Exit[Self.A, Self.Domain], lost: Bool = False
    ) -> Optional[Exit[Self.A, Self.Domain]]:
        self.done = True
        if self.worker:
            self.worker.value()._release_gate()
        if lost:
            self.witness._unsafe_mut_pointer()[].mark_lost(self.index)
        self.witness._unsafe_mut_pointer()[].mark(self.index)
        return exit^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Domain]]:
        if self.done:
            return None
        if context.interrupted():
            self.request_interrupt()
        if not self.native:
            if self.cancelled_:
                return self._terminal(
                    Exit[Self.A, Self.Domain].failure(Self.E.interrupted())
                )
            if self.worker.value()._initial:
                var rejected = self.worker.value().poll(context)
                if not rejected:
                    return None
                try:
                    _ = rejected.take().take()
                except reason:
                    return self._terminal(
                        Exit[Self.A, Self.Domain].failure(reason^), True
                    )
            if not self.worker.value()._try_claim_queued_lanes():
                return None
            var witness: SharedSlot[_EffectRaceWitness]
            try:
                witness = self.witness.try_clone()
            except error:
                return self._terminal(
                    Exit[Self.A, Self.Domain].failure(
                        _capacity_reason[Self.Domain](self.on_memory, error)
                    ),
                    True,
                )
            try:
                self.native = _complete_queued_effect_start[
                    Self.A, Self.R, _EffectErrorDomain[Self.Domain], Self.width
                ](
                    self.recipe.take(),
                    self.environment.take(),
                    self.worker.take(),
                    self.storage.take(),
                    self.prepared.take(),
                    witness^,
                    self.index,
                )
            except reason:
                return self._terminal(
                    Exit[Self.A, Self.Domain].failure(reason^), True
                )
        var ready = self.native.value().poll(context)
        if ready:
            return self._terminal(ready.take())
        return None

    def _wait_for_completion(mut self):
        if self.native:
            self.native.value()._wait_for_completion()

    def settle_driver_loss(mut self) -> Self.E:
        self.request_interrupt()
        if self.native:
            self.done = True
            return self.native.value().settle_driver_loss()
        self.done = True
        return self.driver_lost()


@fieldwise_init
struct _RaceCapture[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable, UnsafeAuditedCapture):
    var left: Effect[Self.A, Self.E, Self.R]
    var right: Effect[Self.A, Self.E, Self.R]
    var scope: SharedScope[Self.E]
    var on_memory: Optional[def(MemoryError) thin -> Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


struct _EffectRace[
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasTaskEnvironment & HasMAXTaskProvider & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.Domain]
    comptime Child = _QueuedRaceChild[
        Self.A, Self.Domain, Self.R, Self.R.task_width
    ]
    comptime Fiber = OwnedFiber[Self.Child, Self.Domain]
    var left: Optional[Self.Fiber]
    var right: Optional[Self.Fiber]
    var left_outcome: Optional[Exit[Self.A, Self.Domain]]
    var right_outcome: Optional[Exit[Self.A, Self.Domain]]
    var witness: SharedSlot[_EffectRaceWitness]
    var cleanup: Optional[Reservation[CleanupRecord[Self.Domain]]]
    var initial: Optional[Self.E]
    var loss_context: RunContext
    var done: Bool
    var started: Bool
    var recipes: Pointer[
        _RaceCapture[Self.A, Self.Domain, Self.R], ImmUnsafeUntrackedOrigin
    ]
    var environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Child]()
        require_owned_capture[Self.Fiber]()

    def __init__(
        out self,
        var witness: SharedSlot[_EffectRaceWitness],
        var cleanup: Reservation[CleanupRecord[Self.Domain]],
        var loss_context: RunContext,
        recipes: Pointer[
            _RaceCapture[Self.A, Self.Domain, Self.R], ImmUnsafeUntrackedOrigin
        ],
        environment: Pointer[Self.R, MutUnsafeUntrackedOrigin],
    ):
        self.left = None
        self.right = None
        self.left_outcome = None
        self.right_outcome = None
        self.witness = witness^
        self.cleanup = cleanup^
        self.initial = None
        self.loss_context = loss_context^
        self.done = False
        self.started = False
        self.recipes = recipes
        self.environment = environment

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.left:
            self.left.value().request_interrupt()
        if self.right:
            self.right.value().request_interrupt()

    def _finish(mut self, index: Int) -> Exit[Self.A, Self.Domain]:
        self.done = True
        var selected: Exit[Self.A, Self.Domain]
        var loser: Optional[Exit[Self.A, Self.Domain]] = None
        var initial = Bool(self.initial)
        if initial:
            selected = Exit[Self.A, Self.Domain].failure(self.initial.take())
            if self.left_outcome:
                loser = self.left_outcome.take()
        elif index == 0:
            selected = self.left_outcome.take()
            loser = self.right_outcome.take()
        else:
            selected = self.right_outcome.take()
            loser = self.left_outcome.take()
        var include_primary: Bool
        if initial or index == 1:
            include_primary = self.witness.value().left_lost.load() != 0
        else:
            include_primary = self.witness.value().right_lost.load() != 0
        var custody = CleanupCustody[Self.Domain]()
        if loser:
            try:
                _ = loser.take().take()
            except reason:
                if include_primary:
                    retain_cleanup_failure(
                        custody, reason^, self.cleanup.take()
                    )
                else:
                    try:
                        _ = reason^.into_primary()
                    except compound:
                        var discarded, cleanups = compound^._take_parts()
                        _ = discarded^
                        custody.append_custody(cleanups^)
        if custody.count() == 0:
            return selected^
        var primary: PrimaryOutcome[Self.Domain]
        var value: Optional[Self.A] = None
        try:
            value = selected^.take()
            primary = PrimaryOutcome[Self.Domain].succeeded()
        except reason:
            try:
                primary = reason^.into_primary()
            except compound:
                var earlier, cleanups = compound^._take_parts()
                cleanups.append_custody(custody^)
                return Exit[Self.A, Self.Domain].failure(
                    Self.E.finalization_failed(
                        Finalization(
                            primary=earlier^, transferred_cleanups=cleanups^
                        )
                    )
                )
        _ = value^
        return Exit[Self.A, Self.Domain].failure(
            Self.E.finalization_failed(
                Finalization(primary=primary^, transferred_cleanups=custody^)
            )
        )

    @staticmethod
    def _launch(
        recipe: Effect[Self.A, Self.Domain, Self.R],
        witness: SharedSlot[_EffectRaceWitness],
        index: Int,
        mut env: Self.R,
        mut scope: ScopeOwner[Self.Domain],
        mut context: RunContext,
        on_memory: Optional[def(MemoryError) thin -> Self.Domain],
    ) raises Self.E -> Self.Fiber:
        var memory: PreparedMemory
        try:
            memory = context.work_memory(env.memory())
        except error:
            raise _capacity_reason[Self.Domain](on_memory, error)
        var provider = Pointer[
            MAXCPUProvider[Self.R.task_width], MutUnsafeUntrackedOrigin
        ](unsafe_from_address=Int(Pointer(to=env.task_provider())))
        var parent = Pointer[Self.R, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        )

        def start(
            mut child: RunContext,
        ) raises Self.E {
            recipe, witness, index, memory, provider, parent, on_memory
        } -> Self.Child:
            var worker = Self.Child.Worker(
                policy_storage=None, race=False, selected_width=None
            )
            var storage: Optional[
                _MAXStartStorage[
                    Self.Child.Native.Job, Self.Domain, Self.R.task_width
                ]
            ]
            var prepared: _EffectStartStorage[
                Self.A, Self.R, _EffectErrorDomain[Self.Domain]
            ]
            var owned: Effect[Self.A, Self.Domain, Self.R]
            var selected: SharedSlot[_EffectRaceWitness]
            var environment: Self.R
            try:
                storage = worker._prepare_queued_start(provider[], memory)
                selected = witness.try_clone()
                owned = recipe.try_clone_shared()
            except error:
                raise _capacity_reason[Self.Domain](on_memory, error)
            if worker._initial:
                var rejected = worker.poll(child)
                if rejected:
                    _ = rejected.take().take()
            try:
                prepared = _prepare_effect_start_checked[
                    Self.A, Self.R, _EffectErrorDomain[Self.Domain]
                ](memory, child)
                environment = parent[].task_environment()
            except error:
                raise _capacity_reason[Self.Domain](on_memory, error)
            return Self.Child(
                worker^,
                storage^,
                prepared^,
                owned^,
                environment^,
                selected^,
                index,
                on_memory,
            )

        var had_parent_link = Bool(context._published)
        try:
            var prepared_child: _PreparedOwnedChild[Self.Child, Self.Domain]
            try:
                prepared_child = scope._prepare_owned_child_checked[Self.Child](
                    memory, context
                )
            except error:
                var parts = error^.into_parts()
                if parts.isa[MemoryError]():
                    raise _capacity_reason[Self.Domain](
                        on_memory, parts^.unwrap[MemoryError]()
                    )
                raise parts^.unwrap[Self.E]()
            return prepared_child^._unsafe_commit(scope, start)
        except reason:
            if not had_parent_link:
                context._published = None
            raise reason^

    def _start_children(mut self, mut context: RunContext):
        var scope: ScopeOwner[Self.Domain]
        try:
            scope = ScopeOwner[Self.Domain]._unsafe_metadata_facade(
                self.recipes[].scope._state
            )
        except error:
            self.initial = _capacity_reason[Self.Domain](
                self.recipes[].on_memory, error
            )
            return
        try:
            self.left = Self._launch(
                self.recipes[].left,
                self.witness,
                0,
                self.environment[],
                scope,
                context,
                self.recipes[].on_memory,
            )
            self.right = Self._launch(
                self.recipes[].right,
                self.witness,
                1,
                self.environment[],
                scope,
                context,
                self.recipes[].on_memory,
            )
        except reason:
            self.initial = reason^
            self.request_interrupt()

    @staticmethod
    def make(
        capture: _RaceCapture[Self.A, Self.Domain, Self.R],
        mut env: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        var memory = context.work_memory(env.memory())
        var witness = (
            memory.reserve[_EffectRaceWitness]()
            .initialize(_EffectRaceWitness())
            .share()
        )
        var cleanup = context.cleanup_memory(env.memory()).reserve[
            CleanupRecord[Self.Domain]
        ]()
        return Self(
            witness^,
            cleanup^,
            context._cleanup_context(),
            Pointer[
                _RaceCapture[Self.A, Self.Domain, Self.R], ImmUnsafeUntrackedOrigin
            ](unsafe_from_address=Int(Pointer(to=capture))),
            Pointer[Self.R, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=env))
            ),
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Domain]]:
        if self.done:
            return None
        if not self.started:
            self.started = True
            self._start_children(context)
        if context.interrupted() or self.initial:
            self.request_interrupt()
        var winner = Int(self.witness.value().selected.load())
        if winner == 0 and self.right:
            self.right.value().request_interrupt()
        if winner == 1 and self.left:
            self.left.value().request_interrupt()
        if self.left and not self.left_outcome:
            try:
                self.left_outcome = self.left.value().poll(context)
            except error:
                self.witness._unsafe_mut_pointer()[].mark_lost(0)
                self.witness._unsafe_mut_pointer()[].mark(0)
                self.left_outcome = Exit[Self.A, Self.Domain].failure(
                    self.driver_lost()
                )
        if self.right and not self.right_outcome:
            try:
                self.right_outcome = self.right.value().poll(context)
            except error:
                self.witness._unsafe_mut_pointer()[].mark_lost(1)
                self.witness._unsafe_mut_pointer()[].mark(1)
                self.right_outcome = Exit[Self.A, Self.Domain].failure(
                    self.driver_lost()
                )
        winner = Int(self.witness.value().selected.load())
        if winner == 0 and self.right:
            self.right.value().request_interrupt()
        if winner == 1 and self.left:
            self.left.value().request_interrupt()
        if (not self.left or self.left_outcome) and (
            not self.right or self.right_outcome
        ):
            if (
                winner == 0 and self.witness.value().left_protected.load() != 0
            ) or (
                winner == 1 and self.witness.value().right_protected.load() != 0
            ):
                context._preserve_terminal_success = True
            return self._finish(winner)
        return None

    def settle_driver_loss(mut self) -> Self.E:
        if not self.started:
            self.done = True
            return self.driver_lost()
        self.request_interrupt()
        if self.left and not self.left_outcome:
            try:
                self.left_outcome = self.left.value().interrupt_and_join()
            except error:
                self.witness._unsafe_mut_pointer()[].mark_lost(0)
                self.witness._unsafe_mut_pointer()[].mark(0)
                self.left_outcome = Exit[Self.A, Self.Domain].failure(
                    self.driver_lost()
                )
        if self.right and not self.right_outcome:
            try:
                self.right_outcome = self.right.value().interrupt_and_join()
            except error:
                self.witness._unsafe_mut_pointer()[].mark_lost(1)
                self.witness._unsafe_mut_pointer()[].mark(1)
                self.right_outcome = Exit[Self.A, Self.Domain].failure(
                    self.driver_lost()
                )
        var result = self._finish(Int(self.witness.value().selected.load()))
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if self.started and not self.done:
            _ = self.settle_driver_loss()


def race_effects_with_storage[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskEnvironment & HasMAXTaskProvider & Deinitable,
](
    construction: EffectConstruction[E, R],
    scope: SharedScope[E],
    var left: Effect[A, E, R],
    var right: Effect[A, E, R],
) -> Effect[A, E, R]:
    """Race actual terminal outcomes, cancel/join the loser, retain its cleanup.
    """
    comptime Op = _EffectRace[A, E, R]
    var memory: PreparedMemory
    var left_owner: Effect[A, E, R]
    var right_owner: Effect[A, E, R]
    var selected: SharedScope[E]
    try:
        memory = construction.memory().try_clone()
        left_owner = left._try_clone_preserving_refusal(memory)
        right_owner = right._try_clone_preserving_refusal(memory)
        selected = scope.try_clone()
    except error:
        return Effect[A, E, R].refused(error^, construction._on_memory)
    return Effect[A, E, R].pending_reason_with_storage[
        _RaceCapture[A, E, R], Op, Op.make
    ](
        construction,
        _RaceCapture[A, E, R](
            left_owner^, right_owner^, selected^, construction._on_memory
        ),
    )
