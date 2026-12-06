"""Inferred runners over existing recipes and concrete prepared descriptions."""
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import Outcome, FailurePolicy
from ..memory.frames import RunFrames
from ..memory.layout import MemoryLayout
from ..runtime.prepared_protocol import Description
from ..runtime.prepared_graph import (
    lower,
    lower_recipe_layout,
    lower_recipe_slots,
)


def run[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    P: FailurePolicy,
](recipe: Effect[A, E, R], mut environment: R, policy: P) -> Outcome[
    A, E
] where (P.E == E):
    """Infer recipe roles and classify after the existing interpreter settles.
    """
    return recipe.run(environment, policy)


def run_with_frames[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    P: FailurePolicy,
](
    recipe: Effect[A, E, R],
    mut environment: R,
    frames: RunFrames,
    policy: P,
) -> Outcome[A, E] where (P.E == E):
    """Run with the caller's existing independent work/cleanup authorities."""
    return recipe.run_with_frames(environment, frames, policy)


def prepared_execution_layout[D: Description](description: D) -> MemoryLayout:
    """Derive the known descriptor cursor and pending-operation cell geometry.

    This borrows the description without admitting or starting it. Capacity,
    recipe storage and opaque callback/provider working sets remain explicit.
    """
    return Effect[
        D.Value, D.Error, D.Environment
    ].prepared_graph_execution_layout[D]()


def prepared_recipe_layout[D: Description](description: D) -> MemoryLayout:
    """Derive lower's recipe, node and stored-pending capture cell geometry.

    The description already owns its captures. Its admission/provider demands
    remain separate from these three construction reservations.
    """
    return lower_recipe_layout[D]()


def prepared_recipe_slots() -> Int:
    """Return the canonical lowering path's construction reservation count."""
    return lower_recipe_slots()


def run_prepared[
    D: Description, P: FailurePolicy
](
    var description: D,
    construction: EffectConstruction[D.Error, D.Environment],
    mut environment: D.Environment,
    frames: RunFrames,
    policy: P,
) -> Outcome[D.Value, D.Error] where (P.E == D.Error):
    """Lower one checked description and run it with the selected frame banks.

    Construction retains its existing capacity mapper. Lowering and execution
    use the canonical graph path; this helper adds no allocator or run owner.
    """
    var recipe = lower(description^, construction)
    return recipe.run_with_frames(environment, frames, policy)
