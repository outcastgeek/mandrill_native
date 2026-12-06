"""Query stages preserve generations, prior successes, and conservative reruns."""
from std.testing import assert_equal, assert_true
from std.collections import Array
from effect.reactivity.query.state import (
    QueryState,
    advance,
    settle,
    observe,
    EvaluationReset,
)
from effect.reactivity.query.errors import ReactiveQueryError
from effect.reactivity.query.memory import (
    ReactiveQueryMemoryCapacity,
    ReactiveQueryMemory,
)
from effect.reactivity.query import ReactiveQuery
from effect.reactivity.async_result import AsyncResult, AsyncResultPhase
from effect.reactivity.invalidation import (
    InvalidationKey,
    InvalidationKeys,
    InvalidationBatch,
    InvalidationRegistry,
)
from effect.concurrent.pub_sub import SubscriptionEvent
from effect.cache.shared import SharedValue
from effect.core.computation import Exit, Effect, HasMemory
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.memory.layout import MemoryLayout
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.concurrent.queue import BoundedQueueCapacity
from effect.concurrent.pub_sub import PubSubOverflow


@fieldwise_init
struct Value(Movable):
    var number: Int


@fieldwise_init
struct Domain(Movable):
    var code: Int


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def capacity(error: MemoryError) -> Domain:
    return Domain(error.code)


def evaluated(
    unused: NoneType, mut environment: Environment
) -> Outcome[Value, Domain]:
    return .success(Value(42))


@fieldwise_init
struct Evaluator(Movable, def() -> Effect[Value, Domain, Environment]):
    var memory: PreparedMemory

    def __call__(self) -> Effect[Value, Domain, Environment]:
        try:
            var selected = self.memory.try_clone()
            return Effect[Value, Domain, Environment].leaf[
                NoneType, evaluated, capacity
            ](None, selected)
        except error:
            return .refused(error^, capacity)


def cold_query() raises:
    var plan = MemoryPlan(33554432)
    var recipes = PreparedMemory(512, 32768)
    var cleanup_pool = PreparedCleanupPool[ReactiveQueryError].prepare(
        plan, 16, 4
    )
    var cleanup = PreparedCleanupConfig[ReactiveQueryError].new(
        cleanup_pool^,
        PreparedMemory(
            32, PreparedCleanupPool[ReactiveQueryError].frame_layout().size()
        ),
    )
    var scopes = PreparedScopePool[ReactiveQueryError].prepare(
        plan, 4, PreparedScopeLimits(8, 0), recipes
    )
    scopes = scopes^.with_cleanup(cleanup.try_clone())
    var frames = RunFrames(
        PreparedMemory(512, 32768), PreparedMemory(512, 32768)
    )
    var execution = PreparedScopedExecution[ReactiveQueryError].try_new(
        scopes, frames
    )
    var memory = ReactiveQueryMemory[Value, Domain].prepare(
        plan,
        ReactiveQueryMemoryCapacity(
            2, 4, 2, 4, 16, 8, 2, MemoryLayout.of[Evaluator]()
        ),
        recipes,
        cleanup,
        execution,
    )
    var registry = InvalidationRegistry.new(
        BoundedQueueCapacity(4), PubSubOverflow.drop_oldest, recipes
    )
    var empty = Span[mut=False, InvalidationKey, ImmStaticOrigin]()
    var query = ReactiveQuery[Value, Domain, Environment].new(
        registry^, empty, Evaluator(recipes.try_clone()), memory
    )
    var owned_input: Array[InvalidationKey, 0] = []
    var another = ReactiveQuery[Value, Domain, Environment].new_with_memory(
        query.registry.try_clone(),
        owned_input^,
        Evaluator(recipes.try_clone()),
        memory,
    )
    _ = another^
    var stream = query.stream()
    var scope_owner = execution.scopes.checkout(application=recipes)
    var scope = scope_owner.handle()
    var opening = stream.open(scope)
    _ = opening^


def main() raises:
    cold_query()
    var memory = PreparedMemory(128, 32768)
    var owner = (
        memory.reserve[QueryState[Value]]()
        .initialize(QueryState[Value]())
        .share()
    )
    var first = advance[Value, Domain](owner)
    var first_arm = first^.take_arm()
    var initial = first_arm^.unwrap[AsyncResult[Value, Domain]]()
    assert_true(initial.phase() == AsyncResultPhase.Initial)
    var second = advance[Value, Domain](owner)
    var second_arm = second^.take_arm()
    var running = second_arm^.unwrap[AsyncResult[Value, Domain]]()
    assert_true(running.phase() == AsyncResultPhase.Running)
    assert_equal(running.generation().value(), UInt64(1))
    assert_true(not running.refreshing())
    var third = advance[Value, Domain](owner)
    var third_arm = third^.take_arm()
    var first_evaluation = third_arm^.unwrap[EvaluationReset[Value]]()
    var generation = first_evaluation.generation
    var concurrent = 0
    try:
        _ = advance[Value, Domain](owner)
    except error:
        concurrent = error.code()
    assert_equal(concurrent, ReactiveQueryError.ConcurrentPull)
    var published = SharedValue[Value].prepare(memory, Value(42))
    var settled = settle[Value, Domain](
        owner,
        generation,
        None,
        UInt64(1),
        Exit[SharedValue[Value], SharedValue[Domain]].success(published^),
        memory,
    )
    _ = first_evaluation^
    assert_true(settled.value().phase() == AsyncResultPhase.Settled)
    # A dependency revision changed during evaluation; the next pull reruns.
    var rerun = advance[Value, Domain](owner)
    var rerun_arm = rerun^.take_arm()
    var refreshing = rerun_arm^.unwrap[AsyncResult[Value, Domain]]()
    assert_equal(refreshing.generation().value(), UInt64(2))
    assert_true(refreshing.refreshing())
    var evaluation = advance[Value, Domain](owner)
    var evaluation_arm = evaluation^.take_arm()
    var reset = evaluation_arm^.unwrap[EvaluationReset[Value]]()
    _ = reset^
    var retry = advance[Value, Domain](owner)
    assert_true(retry.arm.isa[AsyncResult[Value, Domain]]())
    var keys = InvalidationKeys.prepare(
        Span[mut=False, InvalidationKey, ImmStaticOrigin](), memory, 1, 0
    )
    observe(keys, owner, SubscriptionEvent[InvalidationBatch].lagged(1))
