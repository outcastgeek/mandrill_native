"""Resource authoring infers roles and preserves lazy scoped execution."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_false, assert_true
from effect.authoring.resources import (
    provide_some,
    provide_layer,
    scoped,
    ensuring,
    on_interrupt,
    uninterruptible,
)
from effect.core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    _GraphState,
)
from effect.core.outcome import Outcome, FailureReason, PrimaryOutcome, Refusal
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
)
from effect.runtime.poll import RunContext, PendingOperation
from effect.scope.layer import Layer
from effect.scope.owner import ScopeOwner
from effect.scope.shared import SharedScope
from effect.scope.finalization import (
    ensuring as direct_ensuring,
    on_interrupt as direct_on_interrupt,
)


@fieldwise_init
struct Facts(Movable):
    var projections: Atomic[Int64]
    var layers: Atomic[Int64]
    var cleanups: Atomic[Int64]
    var mask: Atomic[Int64]


@fieldwise_init
struct Env(HasMemory):
    var frames: PreparedMemory
    var facts: SharedSlot[Facts]
    var number: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct Inner(HasMemory):
    var frames: PreparedMemory
    var number: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct Capture(Movable):
    var offset: SlotLease[Int]


def refuse(error: MemoryError) -> Int:
    return -error.code


def wrong_memory() -> Int:
    return -999


def project(capture: Capture, outer: Env) raises MemoryError -> Inner:
    _ = outer.facts._unsafe_mut_pointer()[].projections.fetch_add(1)
    return Inner(
        outer.frames.try_clone(), outer.number + capture.offset.value()
    )


def read_inner(unused: NoneType, mut env: Inner) -> Outcome[Int, Int]:
    return .success(env.number)


def constant(unused: NoneType, mut env: Env) -> Outcome[Int, Int]:
    return .success(42)


def cleanup(unused: NoneType, mut env: Env) -> Outcome[NoneType, Int]:
    _ = env.facts._unsafe_mut_pointer()[].cleanups.fetch_add(1)
    return .success(None)


def build_layer(
    offset: Int, mut scope: ScopeOwner[Int], mut env: Env
) -> Outcome[Inner, Int]:
    _ = env.facts._unsafe_mut_pointer()[].layers.fetch_add(1)
    try:
        return .success(Inner(env.frames.try_clone(), env.number + offset))
    except error:
        return .failure(refuse(error))


def scoped_body(
    capture: Capture, scope: SharedScope[Int], mut env: Env
) raises FailureReason[Int] -> Effect[Int, Int, Env]:
    var facts: SharedSlot[Facts]
    try:
        facts = env.facts.try_clone()
    except error:
        raise FailureReason[Int].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )

    def release(
        primary: PrimaryOutcome[Int],
    ) raises FailureReason[Int] {var facts^}:
        _ = facts._unsafe_mut_pointer()[].cleanups.fetch_add(1)

    scope.add_finalizer(env.memory(), release^)
    return Effect[Int, Int, Env].leaf[Int, scoped_value, refuse](
        capture.offset.value(), env.frames
    )


def scoped_value(number: Int, mut env: Env) -> Outcome[Int, Int]:
    return .success(number)


@fieldwise_init
struct Delayed(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var facts: Optional[SharedSlot[Facts]]
    var pending: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, FailureReason[Int]]]:
        if case .some(facts) = self.facts:
            facts._unsafe_mut_pointer()[].mask.store(Int64(context.mask_depth))
        if self.pending:
            self.pending = False
            return None
        if context.interrupted():
            return Outcome[Int, FailureReason[Int]].failure(.interrupted())
        return Outcome[Int, FailureReason[Int]].success(42)

    def cancelled(self) -> FailureReason[Int]:
        return .interrupted()

    def driver_lost(self) -> FailureReason[Int]:
        return .interrupted()


def delayed(unused: NoneType, mut env: Env) -> Delayed:
    try:
        return Delayed(env.facts.try_clone(), True)
    except:
        return Delayed(None, True)


def run[
    A: Movable & Deinitable, R: HasMemory
](recipe: Effect[A, Int, R], mut env: R) raises -> A:
    var state = _GraphState[A, Int, R]()
    var context = RunContext()
    while True:
        if case .some(var result) = state._unsafe_poll(recipe, env, context):
            try:
                return result^.take()
            except:
                raise Error("expected authored resource success")


def cleanup_and_mask[
    authored: Bool
](
    mut env: Env,
    construction: EffectConstruction[Int, Env],
    mut memory: PreparedMemory,
) raises:
    var body = Effect[Int, Int, Env].leaf[NoneType, constant, refuse](
        None, memory
    )
    var release = Effect[NoneType, Int, Env].leaf[NoneType, cleanup, refuse](
        None, memory
    )
    var completed: Effect[Int, Int, Env]
    comptime if authored:
        completed = ensuring[refuse](body^, release^, memory)
    else:
        completed = direct_ensuring[Int, Int, Env, refuse](
            body^, release^, memory
        )
    var before = env.facts.value().cleanups.load()
    assert_equal(run(completed, env), 42)
    assert_equal(env.facts.value().cleanups.load(), before + 1)

    var pending = Effect[Int, Int, Env].pending_reason[
        NoneType, Delayed, delayed, refuse
    ](None, memory)
    var interrupted_cleanup = Effect[NoneType, Int, Env].leaf[
        NoneType, cleanup, refuse
    ](None, memory)
    var interrupted: Effect[Int, Int, Env]
    comptime if authored:
        interrupted = on_interrupt[refuse](
            pending^, interrupted_cleanup^, memory
        )
    else:
        interrupted = direct_on_interrupt[Int, Int, Env, refuse](
            pending^, interrupted_cleanup^, memory
        )
    var state = _GraphState[Int, Int, Env]()
    var context = RunContext()
    assert_false(Bool(state._unsafe_poll(interrupted, env, context)))
    context.request_cancel()
    var result: Optional[Outcome[Int, FailureReason[Int]]] = None
    while not result:
        result = state._unsafe_poll(interrupted, env, context)
    var was_interrupted = False
    try:
        _ = result.take().take()
    except reason:
        was_interrupted = reason.is_interrupted()
    assert_true(was_interrupted)
    assert_equal(env.facts.value().cleanups.load(), before + 2)

    var source = Effect[Int, Int, Env].pending_reason[
        NoneType, Delayed, delayed, refuse
    ](None, memory)
    var protected: Effect[Int, Int, Env]
    comptime if authored:
        protected = uninterruptible(construction, source^)
    else:
        protected = source^.uninterruptible_with_storage(construction)
    var protected_state = _GraphState[Int, Int, Env]()
    var protected_context = RunContext()
    assert_false(
        Bool(protected_state._unsafe_poll(protected, env, protected_context))
    )
    assert_true(env.facts.value().mask.load() > 0)
    assert_equal(protected_context.mask_depth, 0)
    var ready: Optional[Outcome[Int, FailureReason[Int]]] = None
    while not ready:
        ready = protected_state._unsafe_poll(protected, env, protected_context)
    assert_equal(protected_context.mask_depth, 0)
    var masked_result: Int
    try:
        masked_result = ready.take().take()
    except:
        raise Error("masked body failed")
    assert_equal(masked_result, 42)


def main() raises:
    comptime assert not conforms_to(Capture, Copyable)
    var memory = PreparedMemory(128, 8192)
    var facts = (
        memory.reserve[Facts]()
        .initialize(
            Facts(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
            )
        )
        .share()
    )
    var env = Env(memory.try_clone(), facts.try_clone(), 10)
    var construction = EffectConstruction[Int, Env](memory.try_clone(), refuse)
    var source = Effect[Int, Int, Inner].leaf[NoneType, read_inner, refuse](
        None, memory
    )
    var projected = provide_some[project](
        construction, source^, Capture(memory.reserve[Int]().initialize(7))
    )
    assert_equal(facts.value().projections.load(), 0)
    assert_equal(run(projected, env), 17)
    env.number = 20
    assert_equal(run(projected, env), 27)
    assert_equal(facts.value().projections.load(), 2)

    var layer = Layer[Env, Int, Inner].make[Int, build_layer, refuse](3, memory)
    var service_body = Effect[Int, Int, Inner].leaf[
        NoneType, read_inner, refuse
    ](None, memory)
    var provided = provide_layer[refuse, wrong_memory](
        layer^, service_body^, memory, 2
    )
    assert_equal(facts.value().layers.load(), 0)
    assert_equal(run(provided, env), 23)
    assert_equal(facts.value().layers.load(), 1)

    var owned_scope = scoped[scoped_body](
        construction, Capture(memory.reserve[Int]().initialize(31)), 2
    )
    assert_equal(facts.value().cleanups.load(), 0)
    assert_equal(run(owned_scope, env), 31)
    assert_equal(run(owned_scope, env), 31)
    assert_equal(facts.value().cleanups.load(), 2)
    # The same result, interruption and cleanup assertions apply to both paths.
    cleanup_and_mask[True](env, construction, memory)
    cleanup_and_mask[False](env, construction, memory)
