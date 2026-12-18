"""Per-run owning environment projection through the existing provided cursor."""
from std.memory import Pointer
from .capture import UnsafeAuditedCapture, require_owned_capture
from .computation import Effect, EffectConstruction, _ProvidedOperation
from ..memory.storage import HasMemory, MemoryError, PreparedMemory
from ..runtime.poll import RunContext


@fieldwise_init
struct _ProjectedRecipe[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var source: Effect[Self.A, Self.E, Self.Inner]
    var capture: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()


def _project[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    Outer: HasMemory & Deinitable,
    C: Movable & Deinitable,
    project: def(C, Outer) thin raises MemoryError -> Inner,
](
    recipe: _ProjectedRecipe[A, E, Inner, C],
    mut env: Outer,
    context: RunContext,
) raises MemoryError -> _ProvidedOperation[A, E, Inner]:
    var loss_context = context._cleanup_context()
    var projected = project(recipe.capture, env)
    # SAFETY: the outer pending node retains this exact source recipe and its
    # capture until the child cursor retires. The operation owns projected R.
    return _ProvidedOperation[A, E, Inner](
        unsafe_program=Pointer[Effect[A, E, Inner], ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=recipe.source))
        ),
        environment=projected^,
        failure=None,
        loss_context=loss_context^,
    )


def project_environment[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    //,
    C: Movable & Deinitable,
    Outer: HasMemory & Deinitable,
    project: def(C, Outer) thin raises MemoryError -> Inner,
](
    var source: Effect[A, E, Inner],
    construction: EffectConstruction[E, Outer],
    var capture: C,
) -> Effect[A, E, Outer]:
    comptime Recipe = _ProjectedRecipe[A, E, Inner, C]
    comptime Op = _ProvidedOperation[A, E, Inner]
    var bound = source._unsafe_cleanup_bound
    var result = Effect[A, E, Outer].pending_reason_with_storage[
        Recipe, Op, _project[A, E, Inner, Outer, C, project]
    ](construction, Recipe(source^, capture^))
    result._unsafe_cleanup_bound = bound
    return result^


def project_environment_selected[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Inner: HasMemory & Deinitable,
    //,
    C: Movable & Deinitable,
    Outer: HasMemory & Deinitable,
    project: def(C, Outer) thin raises MemoryError -> Inner,
](
    var source: Effect[A, E, Inner],
    var capture: C,
    storage: PreparedMemory,
    on_memory: Optional[def(MemoryError) thin -> E],
) -> Effect[A, E, Outer]:
    """Keep the source's optional capacity policy during checked projection."""
    if case .some(mapper) = on_memory:
        var construction: EffectConstruction[E, Outer]
        try:
            construction = EffectConstruction[E, Outer](
                storage.try_clone(), mapper
            )
        except error:
            return .refused(error^, on_memory)
        return project_environment[C, Outer, project](
            source^, construction, capture^
        )
    comptime Recipe = _ProjectedRecipe[A, E, Inner, C]
    comptime Op = _ProvidedOperation[A, E, Inner]
    var bound = source._unsafe_cleanup_bound
    var result = Effect[A, E, Outer].pending_reason_unclassified[
        Recipe, Op, _project[A, E, Inner, Outer, C, project]
    ](Recipe(source^, capture^), storage)
    result._unsafe_cleanup_bound = bound
    return result^
