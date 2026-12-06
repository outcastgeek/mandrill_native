"""Immutable source snapshots, first observations and owner-fenced writes."""
from std.testing import assert_equal, assert_true
from effect.reactivity.atom_ref.runtime import AtomRef, memory_error
from effect.reactivity.atom_ref.context import AtomReadContext
from effect.reactivity.atom_ref.errors import AtomRefError, AtomDependencyError
from effect.reactivity.atom.runtime import Atom
from effect.reactivity.atom_program import AtomProgram
from effect.reactivity.atom_ref.reads import dependency_memory
from effect.cache.shared import SharedValue
from effect.core.computation import EffectConstruction
from effect.concurrent.subscription_ref import SubscriptionRefMemory
from effect.concurrent.semaphore import (
    SemaphoreMemory,
    PositiveWeight,
    _State as SemaphoreState,
)
from effect.reactivity.atom_ref.memory import AtomRefMemory
from effect.memory.storage import MemoryPlan, Partition
from effect.memory.frames import RunFrames
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from std.sys import size_of, align_of
from effect.reactivity.registry.runtime import AtomRegistry
from effect.concurrent.pub_sub import (
    PubSubOverflow,
    PubSubShutdown,
    PubSubError,
    PayloadView,
)
from effect.stream import StreamReader, Chunk
from effect.scope.shared import SharedScope
from effect.concurrent.queue import BoundedQueueCapacity
from effect.core.computation import HasMemory, Effect
from effect.memory.storage import PreparedMemory, MemoryError
from registry import identity


@fieldwise_init
struct Value(Movable):
    var number: Int


@fieldwise_init
struct Environment(HasMemory):
    var controls: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


def run[
    A: Movable & Deinitable
](
    program: Effect[A, AtomRefError, Environment], mut env: Environment
) raises -> A:
    try:
        return program._unsafe_run_exit(env).take()
    except reason:
        raise Error("expected source operation success")


struct PermitRows:
    pass


def prepared_source(
    registry: AtomRegistry, controls: PreparedMemory
) raises -> AtomRef[Value]:
    var plan = MemoryPlan(8 * 1024 * 1024)
    var rows = plan.partition(
        Partition[PermitRows](
            1, size_of[SemaphoreState](), max(64, align_of[SemaphoreState]())
        )
    )
    var permit_memory: SemaphoreMemory
    try:
        permit_memory = SemaphoreMemory.prepare(
            rows^, controls, PositiveWeight(1), 8, controls
        )
    except error:
        raise Error("expected source semaphore memory")
    var publication_cleanup = PreparedCleanupConfig[PubSubError].new(
        PreparedCleanupPool[PubSubError].prepare(plan, 8, 16),
        controls.try_clone(),
    )
    var values = SubscriptionRefMemory[Value](
        BoundedQueueCapacity(8),
        PubSubOverflow.drop_oldest,
        controls.try_clone(),
        controls.try_clone(),
        controls.try_clone(),
        controls.try_clone(),
        controls.try_clone(),
        controls.try_clone(),
        controls.try_clone(),
        publication_cleanup^,
    )
    var cleanup_frames = PreparedMemory(128, 32768)
    var cleanup = PreparedCleanupConfig[AtomRefError].new(
        PreparedCleanupPool[AtomRefError].prepare(plan, 8, 16),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[AtomRefError].prepare(
        plan, 4, PreparedScopeLimits(4, 1), controls
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var frames = RunFrames(controls.try_clone(), cleanup_frames^)
    var execution = PreparedScopedExecution[AtomRefError].try_new(
        scopes, frames
    )
    var memory = AtomRefMemory[Value].new(
        values, permit_memory, controls, controls, execution
    )
    var retained_registry = registry.try_clone()
    var id = identity(controls, 4)
    try:
        return AtomRef[Value].new_with_memory(
            retained_registry^, id^, Value(10), memory
        )
    except error:
        raise Error("expected prepared source construction")


def integer_memory(error: MemoryError) -> Int:
    return -error.code


@fieldwise_init
struct Evaluate(
    Movable, def(var AtomReadContext) -> Effect[Value, Int, Environment]
):
    var controls: PreparedMemory

    def __call__(
        self, var context: AtomReadContext
    ) -> Effect[Value, Int, Environment]:
        try:
            var memory = self.controls.try_clone()
            return Effect[Value, Int, Environment].from_result_once[
                integer_memory
            ](.success(Value(42)), memory)
        except error:
            return .refused(error^, integer_memory)


def derived_observation(
    registry: AtomRegistry, controls: PreparedMemory, mut env: Environment
) raises:
    var retained_registry = registry.try_clone()
    var id = identity(controls, 5)
    var retained_id = id.try_clone()
    var evaluate = Evaluate(controls.try_clone())
    var atom: Atom[Value, Int, Environment]
    try:
        atom = Atom[Value, Int, Environment].new(
            retained_registry^,
            retained_id^,
            8,
            PubSubOverflow.drop_oldest,
            evaluate^,
            controls,
        )
    except error:
        raise Error("expected derived dependency construction")
    var context = AtomReadContext.new_with_memory(
        registry.try_clone(), controls, 1
    )
    var construction = controls.try_clone()
    var dependency_construction = EffectConstruction[
        AtomDependencyError[Int], Environment
    ](construction^, dependency_memory[Int])
    var read = (
        AtomProgram[SharedValue[Value], AtomDependencyError[Int], Environment]
        .read_derived[Value, Int](dependency_construction, atom.try_clone())
        .evaluate(context.try_clone())
    )
    var unavailable = False
    try:
        _ = read._unsafe_run_exit(env).take()
    except reason:
        try:
            var error = reason^.take_expected()
            unavailable = error.kind() == AtomDependencyError[Int].Unavailable
        except other:
            raise Error("expected unavailable initial dependency")
    assert_true(unavailable)
    var observed = context.collected()
    assert_equal(len(observed), 1)
    assert_true(observed.as_span()[0].id.equals(id))


def publication_memory(error: MemoryError) -> PubSubError:
    return PubSubError(PubSubError.memory_refused, error.copy())


def main() raises:
    var controls = PreparedMemory(1024, 32768)
    var registry: AtomRegistry
    try:
        registry = AtomRegistry.new(
            BoundedQueueCapacity(8), PubSubOverflow.drop_oldest, controls
        )
    except error:
        raise Error("expected source registry construction")
    var id = identity(controls, 1)
    var source: AtomRef[Value]
    var retained_registry = registry.try_clone()
    var retained_id = id.try_clone()
    try:
        source = AtomRef[Value].new(
            retained_registry^,
            retained_id^,
            Value(1),
            8,
            PubSubOverflow.drop_oldest,
            controls,
        )
    except error:
        raise Error("expected source construction")
    var env = Environment(controls.try_clone())
    var view = run(source.read[Environment](controls), env)
    assert_equal(view.value().number, 1)
    assert_equal(run(source.revision[Environment](controls), env), UInt64(1))
    var observed = AtomReadContext.new(registry.try_clone(), controls)
    var tracked_construction = EffectConstruction[AtomRefError, Environment](
        controls.try_clone(), memory_error
    )
    var tracked = AtomProgram[
        PayloadView[Value], AtomRefError, Environment
    ].read[Value](tracked_construction, source.try_clone())
    var first = run(tracked.evaluate(observed.try_clone()), env)
    assert_equal(first.value().number, 1)
    var set = source.set[Environment](Value(2), controls)
    _ = run(set, env)
    assert_equal(run(source.revision[Environment](controls), env), UInt64(2))
    assert_equal(view.value().number, 1)
    var later = run(observed.read[Value, Environment](source, controls), env)
    assert_equal(later.value().number, 2)
    var snapshot = observed.collected()
    assert_equal(len(snapshot), 1)
    assert_true(snapshot.as_span()[0].id.equals(id))
    assert_equal(snapshot.as_span()[0].version, UInt64(1))
    var consumed = 0
    try:
        _ = set._unsafe_run_exit(env).take()
    except reason:
        try:
            var error = reason^.take_expected()
            consumed = error.kind()
        except other:
            raise Error("expected source input consumed")
    assert_equal(consumed, AtomRefError.InputConsumed)
    var clone = source.try_clone()
    _ = run(clone.set[Environment](Value(3), controls), env)
    assert_equal(run(source.revision[Environment](controls), env), UInt64(3))
    var capability = EffectConstruction[AtomRefError, Environment](
        controls.try_clone(), memory_error
    )
    var state_source = source.as_source[Environment](capability)
    var from_source = run(state_source.read(), env)
    assert_equal(from_source.value().number, 3)
    var publication = EffectConstruction[PubSubError, Environment](
        controls.try_clone(), publication_memory
    )
    var change_plan = MemoryPlan(1 << 20)
    var change_cleanup = PreparedCleanupConfig[PubSubError].new(
        PreparedCleanupPool[PubSubError].prepare(change_plan, 4, 4),
        controls.try_clone(),
    )
    var change_scope = SharedScope[PubSubError].prepare(controls, 4)
    var change_stream = state_source.changes(publication, change_cleanup)
    var reader: StreamReader[PayloadView[Value], PubSubError, Environment]
    try:
        reader = change_stream.open(change_scope)._unsafe_run_exit(env).take()
    except reason:
        raise Error("expected source change subscription")
    var initial_change: Chunk[PayloadView[Value]]
    try:
        initial_change = reader.pull()._unsafe_run_exit(env).take()
    except reason:
        raise Error("expected source initial change snapshot")
    var initial_value = initial_change.take_next()
    assert_equal(initial_value.take().value().number, 3)
    try:
        _ = (
            change_scope.close[Environment, publication_memory](controls)
            ._unsafe_run_exit(env)
            .take()
        )
    except reason:
        raise Error("expected source change release")
    var prepared = prepared_source(registry, controls)
    _ = run(prepared.set[Environment](Value(11), controls), env)
    var bounded = AtomReadContext.new_with_memory(
        registry.try_clone(), controls, 1
    )
    var held = run(bounded.read[Value, Environment](prepared, controls), env)
    assert_equal(held.value().number, 11)
    assert_equal(len(bounded.collected()), 1)
    derived_observation(registry, controls, env)
    var final = run(source.read[Environment](controls), env)
    assert_equal(final.value().number, 3)
    _ = run(source.dispose[Environment](PubSubShutdown.discard, controls), env)
    assert_equal(view.value().number, 1)
