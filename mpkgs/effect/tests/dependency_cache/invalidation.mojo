"""Public dependency invalidation retains unknown work and selects known identities."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, _GraphState
from effect.core.outcome import Outcome, FailureReason
from effect.cache.shared import SharedValue
from effect.cache.entry import EntryKey
from effect.cache.dependency.policy import (
    DependencyEqual,
    PreparedDependencyPolicy,
)
from effect.cache.dependency.values import DependencyValue
from effect.cache.dependency.prepared_values import (
    PreparedDependencyValue,
    PreparedDependencyPool,
    PreparedDependencyWriter,
)
from effect.cache.dependency.prepared import PreparedDependencyCache
from effect.cache.dependency.prepared_storage import (
    PreparedDependencyPayloadIndex,
)
from effect.cache.config import CacheConfig, CacheOptions
from effect.cache.policy import (
    CachePolicy,
    CacheCapacity,
    CacheAdmission,
    CacheTtl,
)
from effect.memory.storage import MemoryPlan, SharedSlot
from effect.runtime.poll import RunContext
from support import (
    Domain,
    Payload,
    Environment,
    Services,
    Business,
    Written,
    run,
    success,
    expected,
    make_environment,
    close_scope,
    payload_number,
    retain_services,
    make_business,
    load_writer,
    equal,
    keep,
)
from ordinary import (
    new_cache,
    unknown_dependencies_are_fenced,
    failures_and_dependency_width,
    interrupted,
)


@fieldwise_init
struct EqualityProbe[V: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var value: SharedValue[Self.V]
    var calls: SharedSlot[Atomic[Int64]]

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.V]()


def ordinary_count(value: DependencyValue[Payload, Int]) -> Int:
    return len(value.dependencies.value())


def prepared_count(value: PreparedDependencyValue[Payload, Int]) -> Int:
    return len(value.dependencies)


def ordinary_equal(
    probe: EqualityProbe[DependencyValue[Payload, Int]], left: Int, right: Int
) -> Bool:
    # Reenter the exact canonical payload gate from the equality callback.
    # This would block if invalidation still held that gate during equality.
    _ = probe.value.with_value(ordinary_count)
    _ = probe.calls._unsafe_mut_pointer()[].fetch_add(1)
    return left == right


def prepared_equal(
    probe: EqualityProbe[PreparedDependencyValue[Payload, Int]],
    left: Int,
    right: Int,
) -> Bool:
    _ = probe.value.with_value(prepared_count)
    _ = probe.calls._unsafe_mut_pointer()[].fetch_add(1)
    return left == right


def ordinary_reentrant_selection() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment)
    var original = success(
        run(cache.get[Environment](1, construction), environment)
    )
    var raw = success(
        run(cache.cache.get[Environment](1, construction), environment)
    )
    var calls = (
        environment.frames.reserve[Atomic[Int64]]()
        .initialize(Atomic[Int64](0))
        .share()
    )
    cache.equal = DependencyEqual[Int].captured[
        EqualityProbe[DependencyValue[Payload, Int]], ordinary_equal
    ](EqualityProbe(raw.try_clone(), calls.try_clone()), environment.frames)
    var loads = environment.stats.value().factories.load()
    _ = success(
        run(
            cache.invalidate_dependency[Environment](999, construction),
            environment,
        )
    )
    var retained = success(
        run(cache.get[Environment](1, construction), environment)
    )
    assert_true(original.same_value(retained))
    assert_equal(environment.stats.value().factories.load(), loads)
    assert_true(calls.value().load() > 0)
    _ = success(
        run(
            cache.invalidate_dependency[Environment](10, construction),
            environment,
        )
    )
    assert_true(
        not success(
            run(cache.try_get[Environment](1, construction), environment)
        )
    )
    assert_equal(raw.with_value(ordinary_count), 1)
    assert_equal(original.with_value(payload_number), 10)
    assert_true(not close_scope(environment).has_failures())


def retain_failure(error: Domain) -> Bool:
    return error.with_load(keep).or_else(False)


def active_capacity() -> Domain:
    return Domain.active_capacity(1)


def prepared_cache(
    mut environment: Environment, plan: MemoryPlan
) raises -> PreparedDependencyCache[Int, Int, Payload, Int]:
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def loader(
        var key: EntryKey[Int], var writer: PreparedDependencyWriter[Int]
    ) {var recipes^, var stats^} -> Effect[Written, Int, Business]:
        return load_writer(key.value(), writer^, recipes, stats)

    var index = PreparedDependencyPayloadIndex[Int, Int, Payload, Int].prepare(
        plan, 2, 1, 4, 4, 8
    )
    var pool = PreparedDependencyPool[Int].prepare(plan, 4, 2)
    var config = CacheConfig[Int, Domain](
        CachePolicy[Int, Domain].functions(
            CacheCapacity.bounded(2), equal, retain_failure
        ),
        None,
    )
    var options = CacheOptions[PreparedDependencyValue[Payload, Int], Domain](
        CacheTtl[PreparedDependencyValue[Payload, Int], Domain].fixed(),
        CacheAdmission[Domain].bounded(1, active_capacity),
    )
    var policy = PreparedDependencyPolicy[Int, Int, Payload, Int](
        config^, options^, DependencyEqual[Int].functions(equal)
    )
    return success(
        run(
            PreparedDependencyCache[Int, Int, Payload, Int].make[
                Services,
                Business,
                Environment,
                type_of(loader),
                retain_services,
                make_business,
            ](policy^, index^, pool^, loader^, construction),
            environment,
        )
    )


def prepared_selection_and_unknowns() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = prepared_cache(environment, plan)
    var first = success(
        run(cache.get[Environment](1, construction), environment)
    )
    var second = success(
        run(cache.get[Environment](2, construction), environment)
    )
    var calls = (
        environment.frames.reserve[Atomic[Int64]]()
        .initialize(Atomic[Int64](0))
        .share()
    )
    cache.equal = DependencyEqual[Int].captured[
        EqualityProbe[PreparedDependencyValue[Payload, Int]], prepared_equal
    ](EqualityProbe(first.try_clone(), calls.try_clone()), environment.frames)
    var loads = environment.stats.value().factories.load()
    _ = success(
        run(
            cache.invalidate_dependency[Environment](999, construction),
            environment,
        )
    )
    var retained = success(
        run(cache.get[Environment](1, construction), environment)
    )
    assert_true(first.same_value(retained))
    assert_equal(environment.stats.value().factories.load(), loads)
    assert_true(calls.value().load() > 0)
    _ = success(
        run(
            cache.invalidate_dependency[Environment](10, construction),
            environment,
        )
    )
    assert_true(
        not success(
            run(cache.try_get[Environment](1, construction), environment)
        )
    )
    var untouched = success(
        run(cache.get[Environment](2, construction), environment)
    )
    assert_true(second.same_value(untouched))
    var failed = cache.get[Environment](-7, construction)
    _ = expected(run(failed, environment))
    var before_failure = environment.stats.value().factories.load()
    _ = success(
        run(
            cache.invalidate_dependency[Environment](999, construction),
            environment,
        )
    )
    _ = expected(run(failed, environment))
    assert_equal(environment.stats.value().factories.load(), before_failure + 1)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var recipe = cache.get[Environment](6, construction)
    var observer = _GraphState[
        SharedValue[PreparedDependencyValue[Payload, Int]],
        SharedValue[Domain],
        Environment,
    ]()
    var context = RunContext()
    var before_pending = environment.stats.value().loads.load()
    while environment.stats.value().loads.load() == before_pending:
        assert_true(not observer._unsafe_poll(recipe, environment, context))
    _ = success(
        run(
            cache.invalidate_dependency[Environment](999, construction),
            environment,
        )
    )
    var terminal: Optional[
        Outcome[
            SharedValue[PreparedDependencyValue[Payload, Int]],
            FailureReason[SharedValue[Domain]],
        ]
    ] = None
    while not terminal:
        terminal = observer._unsafe_poll(recipe, environment, context)
    assert_true(interrupted(terminal.take()))
    assert_true(environment.stats.value().interrupts.load() > 0)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    _ = success(run(recipe, environment))
    assert_equal(first.with_value(prepared_count), 1)
    assert_true(not close_scope(environment).has_failures())


def main() raises:
    ordinary_reentrant_selection()
    unknown_dependencies_are_fenced()
    failures_and_dependency_width()
    prepared_selection_and_unknowns()
