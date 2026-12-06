"""A named replayable activity branch with caller-owned factory storage."""
from .activity_definition import WorkflowActivity
from .typed_activity import ActivityRunError, ActivityAttempt, run_activity
from .identity import WorkflowRunId
from .types import HasWorkflowEngine
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import Outcome
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot


@fieldwise_init
struct _Body[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
    F: def() -> Effect[Outcome[A, E], B, R],
](Movable, def() -> Effect[Outcome[A, E], B, R]):
    var owner: SharedSlot[Self.F]

    def __call__(self) -> Effect[Outcome[Self.A, Self.E], Self.B, Self.R]:
        return self.owner.value()()


@fieldwise_init
struct DurableBranch[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](Movable):
    var activity: WorkflowActivity[Self.A, Self.E]
    var _body: SharedSlot[Self.F]

    @staticmethod
    def new(
        var activity: WorkflowActivity[Self.A, Self.E],
        var body: Self.F,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            activity^, controls.reserve[Self.F]().initialize(body^).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.activity.try_clone(), self._body.try_clone())

    def id(ref self) -> ref[self] WorkflowActivityId:
        return self.activity.id

    def _into_effect(
        self,
        var run: WorkflowRunId,
        attempt: ActivityAttempt,
        construction: EffectConstruction[
            ActivityRunError[Self.R.Engine.Error, Self.B], Self.R
        ],
    ) -> Effect[
        Outcome[Self.A, Self.E],
        ActivityRunError[Self.R.Engine.Error, Self.B],
        Self.R,
    ]:
        try:
            return run_activity[
                Self.A,
                Self.E,
                Self.B,
                Self.R,
                _Body[Self.A, Self.E, Self.B, Self.R, Self.F],
            ](
                self.activity,
                run^,
                attempt,
                _Body[Self.A, Self.E, Self.B, Self.R, Self.F](
                    self._body.try_clone()
                ),
                construction,
            )
        except error:
            return .construction_refused(construction, error^)


from .identity import WorkflowActivityId
