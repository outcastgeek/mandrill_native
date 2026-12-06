"""Selected-R atom identity, graph admission and retained dependency owners."""
from std.collections import Array
from std.testing import assert_equal, assert_true
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    KeySegment,
    OwnedKeySegments,
    StableKey,
)
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.reactivity.registry.identity import AtomId, AtomKind
from effect.reactivity.registry.collections import AtomSet, AtomMap
from effect.reactivity.registry.memory import (
    GraphOwner,
    AtomRegistryMemory,
    AtomRegistryMemoryCapacity,
)
from effect.reactivity.registry.runtime import AtomRegistry
from effect.reactivity.registry.prepared import (
    PreparedAtomRegistry,
    PreparedAtomRegistryCapacity,
    PreparedAtomRegistryError,
)
from effect.reactivity.registry.error import AtomRegistryError
from effect.reactivity.atom_ref.observations import AtomReadContext
from effect.reactivity.prepared_invalidation import (
    PreparedInvalidationRegistry,
    PreparedInvalidationCapacity,
)
from effect.core.computation import HasMemory, Effect
from effect.concurrent.queue import BoundedQueueCapacity
from effect.concurrent.pub_sub import (
    PubSubOverflow,
    PubSubShutdown,
    PreparedSubscription,
)
from effect.reactivity.ordinary_invalidation import InvalidationBatch
from effect.reactivity.invalidation import InvalidationKey, InvalidationKeys
from effect.runtime.poll import RunContext


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


struct Domain(KeyDomain):
    comptime TAG = "registry"


def identity(memory: PreparedMemory, number: UInt64) raises -> AtomId:
    var name: Array[UInt8, 1] = [110]
    var namespace = KeyNamespace[Domain](Span(name).as_imm(), memory)
    return AtomId.from_stable(
        StableKey[Domain].new(
            namespace,
            OwnedKeySegments[1]([KeySegment.unsigned(number)]),
            memory,
        )
    )


def graph_transition(graph: GraphOwner, first: AtomId, second: AtomId) raises:
    var gate = graph.lock()
    var version = gate.value().register(first, AtomKind.source())
    _ = gate.value().register(second, AtomKind.derived())
    var proposed = gate.value().empty_set()
    _ = proposed.insert(first.try_clone())
    gate.value().validate_dependencies(second, proposed)
    gate.value().install_dependencies(second, proposed)
    var affected = gate.value().walk(first, True)
    assert_equal(len(affected), 2)
    gate.value().apply_change(first, version + 2, affected)
    assert_true(
        gate.value().nodes.at_index(gate.value().nodes.find(second)).invalidated
    )


def run_action[
    A: Movable & Deinitable, E: Movable & Deinitable
](program: Effect[A, E, Environment], mut environment: Environment) raises -> A:
    try:
        return program._unsafe_run_exit(environment).take()
    except reason:
        raise Error("expected registry action success")


def expect_batch(
    subscription: PreparedSubscription[InvalidationBatch],
    memory: PreparedMemory,
    revision: UInt64,
    source: InvalidationKey,
    dependent: InvalidationKey,
) raises:
    var take = subscription.take(memory)
    var context = RunContext()
    var completed = take.poll(context)
    assert_true(Bool(completed))
    var event = completed.take().take()
    assert_true(not event.is_lagged())
    var item = event^.take_item()
    assert_true(Bool(item))
    assert_equal(item.value().value().revision, revision)
    assert_equal(item.value().value().keys.size(), 2)
    assert_true(item.value().value().keys.contains(source))
    assert_true(item.value().value().keys.contains(dependent))


def ordered_registry_actions() raises:
    # This isolated registry leaves the existing graph/admission assertions alone.
    var controls = PreparedMemory(1024, 32768)
    var environment = Environment(controls.try_clone())
    var registry = AtomRegistry.new(
        BoundedQueueCapacity(8), PubSubOverflow.drop_oldest, controls
    )
    var source = identity(controls, 101)
    var dependent = identity(controls, 102)
    var source_owner = registry.register_owned(source, AtomKind.source())
    _ = registry.register_owned(dependent, AtomKind.derived())
    var dependencies: Array[AtomId, 1] = [source.try_clone()]
    registry.replace_dependencies(dependent, Span(dependencies).as_imm())
    var source_key = source.invalidation_key()
    var dependent_key = dependent.invalidation_key()
    var key_rows: Array[InvalidationKey, 2] = [
        source_key.try_clone(),
        dependent_key.try_clone(),
    ]
    var selected = InvalidationKeys.prepare(
        Span(key_rows).as_imm(),
        controls,
        2,
        max(len(source_key.as_bytes()), len(dependent_key.as_bytes())),
    )
    var invalidations = registry.invalidations()
    var subscription = run_action(
        invalidations.subscribe[Environment](), environment
    )
    assert_true(not invalidations.revision_now(selected))

    var initial_generation = registry.begin_evaluation(dependent)
    var changes = registry.commit_source(source, source_owner)
    var notification = registry.notify[Environment](changes^)
    assert_true(not invalidations.revision_now(selected))
    _ = run_action(notification, environment)
    assert_equal(invalidations.revision_now(selected).value(), UInt64(1))
    assert_true(not registry.is_current(dependent, initial_generation))
    expect_batch(subscription, controls, 1, source_key, dependent_key)

    var generation = registry.begin_evaluation(dependent)
    var before = registry.dependency_version(source, source_owner)
    var changing = registry.changed[Environment](source.try_clone())
    assert_equal(registry.dependency_version(source, source_owner), before)
    assert_true(registry.is_current(dependent, generation))
    _ = run_action(changing, environment)
    assert_true(registry.dependency_version(source, source_owner) > before)
    assert_true(not registry.is_current(dependent, generation))
    assert_equal(invalidations.revision_now(selected).value(), UInt64(2))
    expect_batch(subscription, controls, 2, source_key, dependent_key)

    var removal_generation = registry.begin_evaluation(dependent)
    var removing = registry.remove[Environment](source.try_clone())
    assert_true(registry.dependencies_of(dependent).contains(source))
    assert_true(run_action(removing, environment))
    assert_true(not registry.is_current(dependent, removal_generation))
    assert_equal(len(registry.dependencies_of(dependent)), 0)
    assert_equal(invalidations.revision_now(selected).value(), UInt64(3))
    expect_batch(subscription, controls, 3, source_key, dependent_key)
    assert_true(
        not run_action(
            registry.remove[Environment](source.try_clone()), environment
        )
    )
    assert_equal(invalidations.revision_now(selected).value(), UInt64(3))
    _ = subscription.close_now()


def main() raises:
    ordered_registry_actions()
    var memory = PreparedMemory(64, 4096)
    var first = identity(memory, 1)
    var second = identity(memory, 2)
    var set = AtomSet(memory)
    assert_true(set.insert(second.try_clone()))
    assert_true(set.insert(first.try_clone()))
    assert_true(not set.insert(first.try_clone()))
    assert_equal(len(set), 2)
    assert_true(set.at(0).equals(first))
    var copy = set.try_clone()
    assert_true(copy.remove(first))
    assert_equal(len(set), 2)
    var map = AtomMap[UInt64](memory)
    _ = map.insert(second.try_clone(), 2)
    _ = map.insert(first.try_clone(), 1)
    assert_equal(map.at_index(0), UInt64(1))
    var previous = map.insert(first.try_clone(), 3)
    assert_equal(previous.value(), UInt64(1))
    assert_equal(map.remove(first).value(), UInt64(3))
    assert_true(AtomKind.derived().is_derived())
    var graph = GraphOwner.ordinary(memory)
    graph_transition(graph, first, second)
    var plan = MemoryPlan(4 * 1024 * 1024)
    var capacity = AtomRegistryMemoryCapacity(1, 4, 4, 16)
    var prepared = AtomRegistryMemory.prepare(plan, capacity, memory)
    var owner = prepared.checkout()
    var alias = owner.try_clone()
    var refused = False
    try:
        _ = prepared.checkout()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    _ = owner^
    _ = alias^
    var reused = prepared.checkout()
    var gate = reused.lock()
    assert_equal(len(gate.value().nodes), 0)
    var registry = AtomRegistry.new(
        BoundedQueueCapacity(2), PubSubOverflow.drop_oldest, memory
    )
    var owner1 = registry.register_owned(first, AtomKind.source())
    _ = registry.register_owned(second, AtomKind.derived())
    var generation = registry.begin_evaluation(second)
    var deps: Array[AtomId, 1] = [first.try_clone()]
    registry.replace_dependencies(second, Span(deps).as_imm())
    var snapshot = registry.dependencies_of(second)
    assert_true(snapshot.contains(first))
    var changed = registry.commit_source(first, owner1)
    assert_true(not registry.is_current(second, generation))
    var notification = registry.notify[Environment](changed^)
    var changing = registry.changed[Environment](first.try_clone())
    var removing = registry.remove[Environment](first.try_clone())
    var disposing = registry.dispose[Environment](PubSubShutdown.discard)
    _ = notification^
    _ = changing^
    _ = removing^
    _ = disposing^
    var context = AtomReadContext.new(registry.try_clone(), memory)
    context.remember(first, registry.dependency_version(first, owner1))
    var observed = context.collected()
    var successful = registry.begin_evaluation(second)
    var committed, changes = registry.commit_evaluation(
        second, successful, Optional(observed^)
    )
    assert_true(committed)
    _ = changes^
    var invalidations = PreparedInvalidationRegistry.prepare(
        memory,
        memory,
        memory,
        memory,
        memory,
        memory,
        memory,
        memory,
        PreparedInvalidationCapacity(8, 8, 256),
        BoundedQueueCapacity(2),
    )
    var bounded = PreparedAtomRegistry.prepare(
        plan, PreparedAtomRegistryCapacity(4, 8, 4, 2, 2, 2, 256), invalidations
    )
    var source = bounded.register(first, AtomKind.source())
    var derived = bounded.register(second, AtomKind.derived())
    bounded.replace_dependencies(derived, Span(deps).as_imm())
    var tracked = bounded.dependencies_of(derived)
    assert_equal(len(tracked), 1)
    _ = tracked^
    var evaluating = bounded.begin_evaluation(derived)
    bounded.observe(evaluating, source)
    assert_true(bounded.is_current(evaluating))
    assert_true(bounded.commit_evaluation(evaluating^))
    bounded.changed(source)
    assert_true(bounded.remove(derived))
    var replacement = bounded.register(second, AtomKind.derived())
    var stale = False
    try:
        bounded.changed(derived)
    except error:
        var reason = error^.take_registry()
        stale = (
            Bool(reason)
            and reason.value().kind() == AtomRegistryError.StaleOwner
        )
    assert_true(stale)
    var third = identity(memory, 3)
    var untracked = bounded.register(third, AtomKind.derived())
    var raced = bounded.begin_evaluation(untracked)
    bounded.observe(raced, source)
    bounded.changed(source)
    assert_true(not bounded.commit_evaluation(raced^))
    var installed = bounded.dependencies_of(untracked)
    assert_equal(len(installed), 1)
    _ = installed^
    var failed = bounded.begin_evaluation(untracked)
    assert_true(bounded.commit_evaluation_without_dependencies(failed^))
    var saved = bounded.dependencies_of(untracked)
    var second_saved = bounded.dependencies_of(replacement)
    var no_snapshot = False
    try:
        _ = bounded.dependencies_of(source)
    except error:
        var reason = error^.take_memory()
        no_snapshot = Bool(reason) and reason.value().code == MemoryError.NoSlot
    assert_true(no_snapshot)
    _ = saved^
    var reusable_snapshot = bounded.dependencies_of(source)
    assert_equal(len(reusable_snapshot), 0)
    _ = reusable_snapshot^
    _ = second_saved^
    assert_true(bounded.dispose(PubSubShutdown.discard))
