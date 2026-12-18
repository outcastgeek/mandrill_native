"""Cold MAX task admission into an explicitly supplied domain-typed scope."""
from .max_cpu import (
    MAXCPUProvider,
    HasMAXTaskProvider,
    RawEffectFiberOperation,
    _EffectErrorDomain,
    _MAXStartStorage,
    _complete_effect_start,
)
from .poll import RunContext
from ..core.computation import Effect, EffectConstruction, Exit
from ..core.outcome import FailureReason, Refusal
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import HasMemory, PreparedMemory, MemoryError
from ..scope.owner import ScopeOwner, OwnedFiber
from ..scope.shared import SharedScope


trait HasTaskEnvironment(HasMemory):
    """R supplies an owning task context; no implicit R copy is performed.

    Shared services keep their identities in the child. The implementation
    selects its child allocations from the same application memory authority.
    The factory runs after task and scope admission, before business work.
    """

    def task_environment(self) raises MemoryError -> Self:
        ...


comptime HasTaskSpawner = HasTaskEnvironment & HasMAXTaskProvider


@fieldwise_init
struct _Capture[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var input: Self.C
    var recipe: Effect[Self.A, Self.E, Self.R]
    var scope: SharedScope[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


struct _Fork[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    ParentR: HasMemory & HasMAXTaskProvider & Deinitable,
    ChildR: HasMemory & Deinitable,
    make_child: def(C, ParentR) thin raises FailureReason[E] -> ChildR,
]:
    comptime Op = RawEffectFiberOperation[
        Self.A, Self.E, Self.ChildR, Self.ParentR.task_width
    ]
    comptime Handle = OwnedFiber[Self.Op, Self.E]
    comptime Capture = _Capture[Self.C, Self.A, Self.E, Self.ChildR]

    @staticmethod
    def apply(
        capture: Self.Capture, mut env: Self.ParentR, mut context: RunContext
    ) -> Exit[Self.Handle, Self.E]:
        var memory: PreparedMemory
        var facade: ScopeOwner[Self.E]
        try:
            memory = env.memory().try_clone()
            # This nonowning facade adopts children into the supplied shared
            # scope; its destruction does not close the actual scope owner.
            facade = ScopeOwner[Self.E]._unsafe_metadata_facade(
                capture.scope._state
            )
        except error:
            return Exit[Self.Handle, Self.E].failure(
                FailureReason[Self.E].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        var provider = Pointer[
            MAXCPUProvider[Self.ParentR.task_width], MutUnsafeUntrackedOrigin
        ](unsafe_from_address=Int(Pointer(to=env.task_provider())))
        var parent = Pointer[Self.ParentR, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        )

        def start(
            mut child: RunContext,
        ) raises FailureReason[Self.E] {
            capture, memory, provider, parent
        } -> Self.Op:
            var worker = Self.Op.Worker(
                policy_storage=None, race=False, selected_width=None
            )
            var storage: Optional[
                _MAXStartStorage[Self.Op.Job, Self.E, Self.ParentR.task_width]
            ]
            try:
                storage = worker._prepare_start(provider[], memory)
            except error:
                raise FailureReason[Self.E].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            if worker._initial:
                var refusal_context = RunContext()
                var refused = worker.poll(refusal_context)
                _ = refused.take().take()
            var environment = Self.make_child(capture.input, parent[])
            var recipe: Effect[Self.A, Self.E, Self.ChildR]
            try:
                recipe = capture.recipe.try_clone_shared()
            except error:
                raise FailureReason[Self.E].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            return _complete_effect_start[
                Self.A,
                Self.ChildR,
                _EffectErrorDomain[Self.E],
                Self.ParentR.task_width,
            ](
                recipe^,
                environment^,
                worker^,
                storage^,
                provider[],
                memory,
                child,
            )

        try:
            return Exit[Self.Handle, Self.E].success(
                facade._fork_owned_with_context(memory, context, start)
            )
        except reason:
            return Exit[Self.Handle, Self.E].failure(reason^)


def fork_shared_effect_recipe_with_storage[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    ParentR: HasMemory & HasMAXTaskProvider & Deinitable,
    ChildR: HasMemory & Deinitable,
    make_child: def(C, ParentR) thin raises FailureReason[E] -> ChildR,
](
    construction: EffectConstruction[E, ParentR],
    var input: C,
    var recipe: Effect[A, E, ChildR],
    scope: SharedScope[E],
) -> Effect[
    OwnedFiber[RawEffectFiberOperation[A, E, ChildR, ParentR.task_width], E],
    E,
    ParentR,
]:
    """Keep the existing MAX/scope admission with the caller's selected policy.
    """
    comptime Factory = _Fork[C, A, E, ParentR, ChildR, make_child]
    try:
        var memory = construction.memory().try_clone()
        var retained = scope.try_clone()
        var shared = recipe._try_clone_preserving_refusal(memory)
        return Effect[Factory.Handle, E, ParentR].leaf_context_with_storage[
            Factory.Capture,
            Factory.apply,
        ](construction, Factory.Capture(input^, shared^, retained^))
    except error:
        return Effect[Factory.Handle, E, ParentR].construction_refused(
            construction, error^
        )


def fork_shared_effect_recipe[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    ParentR: HasMemory & HasMAXTaskProvider & Deinitable,
    ChildR: HasMemory & Deinitable,
    make_child: def(C, ParentR) thin raises FailureReason[E] -> ChildR,
    on_memory: def(MemoryError) thin -> E,
](
    var input: C,
    var recipe: Effect[A, E, ChildR],
    scope: SharedScope[E],
    mut construction: PreparedMemory,
) -> Effect[
    OwnedFiber[RawEffectFiberOperation[A, E, ChildR, ParentR.task_width], E],
    E,
    ParentR,
]:
    """Reuse canonical MAX workers and scope settlement without a new executor.
    """
    comptime Factory = _Fork[C, A, E, ParentR, ChildR, make_child]
    try:
        var retained = scope.try_clone()
        var shared = recipe._try_clone_preserving_refusal(construction)
        return Effect[Factory.Handle, E, ParentR].leaf_context[
            Factory.Capture, Factory.apply, on_memory
        ](Factory.Capture(input^, shared^, retained^), construction)
    except error:
        return Effect[Factory.Handle, E, ParentR].refused(error^, on_memory)
