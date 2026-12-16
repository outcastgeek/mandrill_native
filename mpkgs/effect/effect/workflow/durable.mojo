"""Restricted durable descriptions over the canonical Effect graph."""
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError
from ..runtime.graph_future.context import GraphFutureContext
from ..runtime.graph_future.binding import Binding


struct Durable[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var _effect: Effect[Self.A, Self.E, Self.R]

    def __init__(
        out self, *, var unsafe_effect: Effect[Self.A, Self.E, Self.R]
    ):
        """Internal adapter constructor; ordinary Effects have no public lift.
        """
        self._effect = unsafe_effect^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Effect[Self.A, Self.E, Self.R]]()

    @staticmethod
    def _from_effect(var effect: Effect[Self.A, Self.E, Self.R]) -> Self:
        return Self(unsafe_effect=effect^)

    def _into_effect(deinit self) -> Effect[Self.A, Self.E, Self.R]:
        return self._effect^

    def try_clone(
        mut self, mut construction: PreparedMemory
    ) raises MemoryError -> Self:
        return Self._from_effect(self._effect.try_clone_recipe(construction))

    @staticmethod
    def succeed_with[
        C: Movable & Deinitable, produce: def(C) thin -> Self.A
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        return Self._from_effect(
            Effect[Self.A, Self.E, Self.R].sync_with_storage[C, produce](
                construction, capture^
            )
        )

    @staticmethod
    def succeed_once[
        C: Movable & Deinitable, produce: def(var C) thin -> Self.A
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        return Self._from_effect(
            Effect[Self.A, Self.E, Self.R].sync_once_with_storage[C, produce](
                construction, capture^
            )
        )

    @staticmethod
    def from_result_once(
        construction: EffectConstruction[Self.E, Self.R],
        var result: Outcome[Self.A, Self.E],
    ) -> Self:
        return Self._from_effect(
            Effect[Self.A, Self.E, Self.R].from_result_once_with_storage(
                construction, result^
            )
        )

    @staticmethod
    def _unit(unused: NoneType) -> NoneType:
        return None

    @staticmethod
    def _deferred[
        C: Movable & Deinitable, factory: def(C) thin -> Self
    ](capture: C, var unused: NoneType, mut env: Self.R) -> Effect[
        Self.A, Self.E, Self.R
    ]:
        return factory(capture)._into_effect()

    @staticmethod
    def defer[
        C: Movable & Deinitable, factory: def(C) thin -> Self
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        var seed = Effect[NoneType, Self.E, Self.R].sync_with_storage[
            NoneType, Self._unit
        ](construction, None)
        return Self._from_effect(
            seed
            ^.flat_map_with_storage[C, Self.A, Self._deferred[C, factory]](
                construction, capture^
            )
        )

    def map[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        transform: def(C, var Self.A) thin -> B,
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var capture: C,
    ) -> Durable[B, Self.E, Self.R]:
        return Durable[B, Self.E, Self.R]._from_effect(
            self._effect
            ^.map_with_storage[C, B, transform](construction, capture^)
        )

    def map_error[
        C: Movable & Deinitable,
        F: Movable & Deinitable,
        transform: def(C, var Self.E) thin -> F,
    ](
        deinit self, construction: EffectConstruction[F, Self.R], var capture: C
    ) -> Durable[Self.A, F, Self.R]:
        return Durable[Self.A, F, Self.R]._from_effect(
            self._effect
            ^.map_error_with_storage[C, F, transform](construction, capture^)
        )

    @staticmethod
    def _next[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(C, var Self.A) thin -> Durable[B, Self.E, Self.R],
    ](capture: C, var value: Self.A, mut env: Self.R) -> Effect[
        B, Self.E, Self.R
    ]:
        return next(capture, value^)._into_effect()

    def flat_map[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(C, var Self.A) thin -> Durable[B, Self.E, Self.R],
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var capture: C,
    ) -> Durable[B, Self.E, Self.R]:
        return Durable[B, Self.E, Self.R]._from_effect(
            self._effect
            ^.flat_map_with_storage[C, B, Self._next[C, B, next]](
                construction, capture^
            )
        )


struct DurableContext[E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var _graph: GraphFutureContext[Self.E, Self.R]

    def __init__(
        out self, *, var unsafe_graph: GraphFutureContext[Self.E, Self.R]
    ):
        self._graph = unsafe_graph^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[GraphFutureContext[Self.E, Self.R]]()

    @staticmethod
    def _from_graph(var graph: GraphFutureContext[Self.E, Self.R]) -> Self:
        return Self(unsafe_graph=graph^)

    def try_clone(self) raises MemoryError -> Self:
        return Self._from_graph(self._graph.try_clone())

    def bind[
        A: Movable & Deinitable
    ](ref self, var program: Durable[A, Self.E, Self.R]) -> Binding[
        A, Self.E, Self.R
    ]:
        return self._graph.bind(program^._into_effect())


from .durable_native import (
    NativeDurableBodyFactory,
    NativeDurableOnceBodyFactory,
)
from ..scope.execution import PreparedScopedExecution
from std.builtin.rebind import rebind_var


__extension Durable:
    @staticmethod
    def from_body[
        F: NativeDurableBodyFactory
    ](
        construction: EffectConstruction[Self.E, Self.R],
        execution: PreparedScopedExecution[Self.E],
        var factory: F,
    ) -> Self:
        from .durable_native import from_body

        comptime assert (
            F.Value == Self.A and F.Error == Self.E and F.Environment == Self.R
        ), "native Durable body must preserve A/E/R"
        return rebind_var[Self](
            from_body[F](
                rebind[EffectConstruction[F.Error, F.Environment]](
                    construction
                ),
                rebind[PreparedScopedExecution[F.Error]](execution),
                factory^,
            )
        )

    @staticmethod
    def from_body_once[
        F: NativeDurableOnceBodyFactory
    ](
        construction: EffectConstruction[Self.E, Self.R],
        execution: PreparedScopedExecution[Self.E],
        var factory: F,
    ) -> Self:
        from .durable_native import from_body_once

        comptime assert (
            F.Value == Self.A and F.Error == Self.E and F.Environment == Self.R
        ), "affine Durable body must preserve A/E/R"
        return rebind_var[Self](
            from_body_once[F](
                rebind[EffectConstruction[F.Error, F.Environment]](
                    construction
                ),
                rebind[PreparedScopedExecution[F.Error]](execution),
                factory^,
            )
        )


# Static DSL hooks delegate to the existing engines; no Effect lift is public.
from .types import HasWorkflowEngine, DeadlineWait
from ..time.duration import HasWallClock
from .identity import WorkflowRunId
from .wait import RecordedDeadline
from .activity_definition import WorkflowActivity
from .typed_activity import ActivityAttempt, ActivityRunError
from .durable_deferred import (
    DurableDeferred,
    DurableSignalWait,
    DurableSignalError,
)
from .durable_clock import DurableClockError
from .journal.child_values import ChildWait, ChildTerminal


__extension Durable:
    @staticmethod
    def for_each[
        C: Movable & Deinitable,
        Items: IterableOwned & Movable & Deinitable,
        Item: Movable & Deinitable,
        items: def(C) thin -> Items,
        body: def(C, var Item) thin -> Durable[NoneType, Self.E, Self.R],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut construction: PreparedMemory) -> Self:
        from .durable_dsl import for_each

        comptime assert (
            Self.A == NoneType
        ), "Durable.for_each requires a unit success role"
        return rebind_var[Self](
            for_each[C, Items, Item, Self.E, Self.R, items, body, on_memory](
                capture^, construction
            )
        )

    @staticmethod
    def activity[
        A: Movable & Deinitable,
        DE: Movable & Deinitable,
        BE: Movable & Deinitable,
        Env: HasMemory & HasWorkflowEngine,
        F: def() -> Effect[Outcome[A, DE], BE, Env],
    ](
        construction: EffectConstruction[
            ActivityRunError[Env.Engine.Error, BE], Env
        ],
        description: WorkflowActivity[A, DE],
        var run: WorkflowRunId,
        attempt: ActivityAttempt,
        var body: F,
    ) -> Durable[Outcome[A, DE], ActivityRunError[Env.Engine.Error, BE], Env]:
        from .durable_dsl import activity

        comptime assert (
            Self.A == NoneType and Self.R == Env
        ), "Durable.activity must preserve its unit DSL and environment roles"
        return activity[A, DE, BE, Env, F](
            construction, description, run^, attempt, body^
        )

    @staticmethod
    def signal[
        A: Movable & Deinitable, Env: HasMemory & HasWorkflowEngine
    ](
        construction: EffectConstruction[
            DurableSignalError[Env.Engine.Error], Env
        ],
        token: DurableDeferred[A],
    ) -> Durable[
        DurableSignalWait[A], DurableSignalError[Env.Engine.Error], Env
    ]:
        from .durable_dsl import signal

        comptime assert (
            Self.A == NoneType and Self.R == Env
        ), "Durable.signal must preserve its unit DSL and environment roles"
        return signal[A, Env](construction, token)

    @staticmethod
    def deadline[
        Env: HasMemory & HasWorkflowEngine & HasWallClock,
        on_memory: def(MemoryError) thin -> Env.Engine.Error,
    ](
        var run: WorkflowRunId,
        var value: RecordedDeadline,
        mut construction: PreparedMemory,
    ) -> Durable[
        DeadlineWait,
        DurableClockError[Env.Engine.Error, Env.WallClockType.Failure],
        Env,
    ]:
        from .durable_dsl import deadline

        comptime assert (
            Self.A == NoneType and Self.R == Env
        ), "Durable.deadline must preserve its unit DSL and environment roles"
        return deadline[Env, on_memory](run^, value^, construction)

    @staticmethod
    def child_wait[
        Env: HasMemory & HasWorkflowEngine
    ](
        construction: EffectConstruction[Env.Engine.Error, Env],
        var parent: WorkflowRunId,
        var child: WorkflowRunId,
    ) -> Durable[
        ChildWait[ChildTerminal[Env.Engine.Bytes]], Env.Engine.Error, Env
    ]:
        from .durable_dsl import child_wait

        comptime assert (
            Self.A == NoneType and Self.R == Env
        ), "Durable.child_wait must preserve its unit DSL and environment roles"
        return child_wait[Env](construction, parent^, child^)


from .durable_branch import DurableBranch
from .durable_retry import DurableRetryPolicy, DurableRetryError
from .durable_parallel import DurableParallelError
from ..memory.buffer import PreparedValues
from ..runtime.shared_fork import HasTaskSpawner
from ..runtime.parallel import PositiveWidth


__extension Durable:
    @staticmethod
    def retry[
        V: Movable & Deinitable,
        D: Movable & Deinitable,
        B: Movable & Deinitable,
        Env: HasMemory & HasWorkflowEngine,
        F: def() -> Effect[Outcome[V, D], B, Env],
    ](
        construction: EffectConstruction[
            DurableRetryError[Env.Engine.Error, B], Env
        ],
        var run: WorkflowRunId,
        var branch: DurableBranch[V, D, B, Env, F],
        policy: DurableRetryPolicy,
    ) -> Durable[Outcome[V, D], DurableRetryError[Env.Engine.Error, B], Env]:
        from .durable_dsl import retry

        comptime assert (
            Self.A == NoneType and Self.R == Env
        ), "Durable.retry must preserve its unit DSL and environment roles"
        return retry[V, D, B, Env, F](construction, run^, branch^, policy)

    @staticmethod
    def retry_mapped[
        V: Movable & Deinitable,
        D: Movable & Deinitable,
        B: Movable & Deinitable,
        Env: HasMemory & HasWorkflowEngine,
        F: def() -> Effect[Outcome[V, D], B, Env],
        T: Movable & Deinitable,
    ](
        construction: EffectConstruction[T, Env],
        var run: WorkflowRunId,
        var branch: DurableBranch[V, D, B, Env, F],
        policy: DurableRetryPolicy,
        map_retry: def(var DurableRetryError[Env.Engine.Error, B]) thin -> T,
    ) -> Durable[Outcome[V, D], T, Env]:
        from .durable_dsl import retry_mapped

        comptime assert Self.A == NoneType and Self.R == Env, (
            "Durable.retry_mapped must preserve its unit DSL and environment"
            " roles"
        )
        return retry_mapped[V, D, B, Env, F, T](
            construction, run^, branch^, policy, map_retry
        )

    @staticmethod
    def parallel[
        V: Movable & Deinitable,
        D: Movable & Deinitable,
        B: Movable & Deinitable,
        Env: HasTaskSpawner & HasWorkflowEngine & Deinitable,
        F: def() -> Effect[Outcome[V, D], B, Env],
    ](
        construction: EffectConstruction[
            DurableParallelError[Env.Engine.Error, B], Env
        ],
        execution: PreparedScopedExecution[
            DurableParallelError[Env.Engine.Error, B]
        ],
        var run: WorkflowRunId,
        attempt: ActivityAttempt,
        width: PositiveWidth,
        var branches: PreparedValues[DurableBranch[V, D, B, Env, F]],
    ) -> Durable[
        PreparedValues[Outcome[V, D]],
        DurableParallelError[Env.Engine.Error, B],
        Env,
    ]:
        from .durable_dsl import parallel

        comptime assert (
            Self.A == NoneType and Self.R == Env
        ), "Durable.parallel must preserve its unit DSL and environment roles"
        return parallel[V, D, B, Env, F](
            construction, execution, run^, attempt, width, branches^
        )

    @staticmethod
    def parallel_mapped[
        V: Movable & Deinitable,
        D: Movable & Deinitable,
        B: Movable & Deinitable,
        Env: HasTaskSpawner & HasWorkflowEngine & Deinitable,
        F: def() -> Effect[Outcome[V, D], B, Env],
        T: Movable & Deinitable,
        map_branch: def(
            var DurableParallelError[Env.Engine.Error, B]
        ) thin -> T,
    ](
        construction: EffectConstruction[T, Env],
        execution: PreparedScopedExecution[T],
        var run: WorkflowRunId,
        attempt: ActivityAttempt,
        width: PositiveWidth,
        var branches: PreparedValues[DurableBranch[V, D, B, Env, F]],
    ) -> Durable[PreparedValues[Outcome[V, D]], T, Env]:
        from .durable_dsl import parallel_mapped

        comptime assert Self.A == NoneType and Self.R == Env, (
            "Durable.parallel_mapped must preserve its unit DSL and environment"
            " roles"
        )
        return parallel_mapped[V, D, B, Env, F, T, map_branch](
            construction, execution, run^, attempt, width, branches^
        )

    @staticmethod
    def parallel_retry[
        V: Movable & Deinitable,
        D: Movable & Deinitable,
        B: Movable & Deinitable,
        Env: HasTaskSpawner & HasWorkflowEngine & Deinitable,
        F: def() -> Effect[Outcome[V, D], B, Env],
    ](
        construction: EffectConstruction[
            DurableRetryError[Env.Engine.Error, B], Env
        ],
        execution: PreparedScopedExecution[
            DurableRetryError[Env.Engine.Error, B]
        ],
        var run: WorkflowRunId,
        width: PositiveWidth,
        policy: DurableRetryPolicy,
        var branches: PreparedValues[DurableBranch[V, D, B, Env, F]],
    ) -> Durable[
        PreparedValues[Outcome[V, D]],
        DurableRetryError[Env.Engine.Error, B],
        Env,
    ]:
        from .durable_dsl import parallel_retry

        comptime assert Self.A == NoneType and Self.R == Env, (
            "Durable.parallel_retry must preserve its unit DSL and environment"
            " roles"
        )
        return parallel_retry[V, D, B, Env, F](
            construction, execution, run^, width, policy, branches^
        )

    @staticmethod
    def parallel_retry_mapped[
        V: Movable & Deinitable,
        D: Movable & Deinitable,
        B: Movable & Deinitable,
        Env: HasTaskSpawner & HasWorkflowEngine & Deinitable,
        F: def() -> Effect[Outcome[V, D], B, Env],
        T: Movable & Deinitable,
        map_retry: def(var DurableRetryError[Env.Engine.Error, B]) thin -> T,
    ](
        construction: EffectConstruction[T, Env],
        execution: PreparedScopedExecution[T],
        var run: WorkflowRunId,
        width: PositiveWidth,
        policy: DurableRetryPolicy,
        var branches: PreparedValues[DurableBranch[V, D, B, Env, F]],
    ) -> Durable[PreparedValues[Outcome[V, D]], T, Env]:
        from .durable_dsl import parallel_retry_mapped

        comptime assert Self.A == NoneType and Self.R == Env, (
            "Durable.parallel_retry_mapped must preserve its unit DSL and"
            " environment roles"
        )
        return parallel_retry_mapped[V, D, B, Env, F, T, map_retry](
            construction, execution, run^, width, policy, branches^
        )


from .durable_race import DurableRaceError
from .identity import WorkflowRaceId


__extension Durable:
    @staticmethod
    def race[
        V: Movable & Deinitable,
        D: Movable & Deinitable,
        B: Movable & Deinitable,
        Env: HasTaskSpawner & HasWorkflowEngine & Deinitable,
        L: def() -> Effect[Outcome[V, D], B, Env],
        F: def() -> Effect[Outcome[V, D], B, Env],
    ](
        construction: EffectConstruction[
            DurableRaceError[Env.Engine.Error, B], Env
        ],
        execution: PreparedScopedExecution[
            DurableRaceError[Env.Engine.Error, B]
        ],
        var run: WorkflowRunId,
        var race: WorkflowRaceId,
        attempt: ActivityAttempt,
        var left: DurableBranch[V, D, B, Env, L],
        var right: DurableBranch[V, D, B, Env, F],
    ) -> Durable[Outcome[V, D], DurableRaceError[Env.Engine.Error, B], Env]:
        from .durable_dsl import race as build_race

        comptime assert (
            Self.A == NoneType and Self.R == Env
        ), "Durable.race must preserve its unit DSL and environment roles"
        return build_race[V, D, B, Env, L, F](
            construction, execution, run^, race^, attempt, left^, right^
        )

    @staticmethod
    def race_mapped[
        V: Movable & Deinitable,
        D: Movable & Deinitable,
        B: Movable & Deinitable,
        Env: HasTaskSpawner & HasWorkflowEngine & Deinitable,
        L: def() -> Effect[Outcome[V, D], B, Env],
        F: def() -> Effect[Outcome[V, D], B, Env],
        T: Movable & Deinitable,
        map_race: def(var DurableRaceError[Env.Engine.Error, B]) thin -> T,
    ](
        construction: EffectConstruction[T, Env],
        execution: PreparedScopedExecution[T],
        var run: WorkflowRunId,
        var race: WorkflowRaceId,
        attempt: ActivityAttempt,
        var left: DurableBranch[V, D, B, Env, L],
        var right: DurableBranch[V, D, B, Env, F],
    ) -> Durable[Outcome[V, D], T, Env]:
        from .durable_dsl import race_mapped

        comptime assert Self.A == NoneType and Self.R == Env, (
            "Durable.race_mapped must preserve its unit DSL and environment"
            " roles"
        )
        return race_mapped[V, D, B, Env, L, F, T, map_race](
            construction, execution, run^, race^, attempt, left^, right^
        )
