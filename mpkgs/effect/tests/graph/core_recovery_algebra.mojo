from std.testing import assert_equal
from effect.core.computation import Effect, EffectConstruction, Exit
from effect.memory.storage import PreparedMemory
from graph_reasons import Env, source, refusal
from graph_construction import Policy


def recover(var error: Int, mut env: Env) -> Effect[Int, Int, Env]:
    env.callbacks += 1
    return Effect[Int, Int, Env].succeed[refusal](error + 35, env.storage)


def recover_with(
    offset: Int, var error: Int, mut env: Env
) -> Effect[Int, Int, Env]:
    env.callbacks += 1
    return Effect[Int, Int, Env].succeed[refusal](error + offset, env.storage)


def close_success(unused: NoneType, mut env: Env) -> Exit[Int, Int]:
    env.callbacks += 1
    env.storage.close()
    return Exit[Int, Int].success(42)


def verify_success_passthrough[variant: Int]() raises:
    var storage = PreparedMemory(24, 4096)
    var work: PreparedMemory
    comptime if variant == 2:
        work = storage.try_clone()
    else:
        work = PreparedMemory(32, 4096)
    var env = Env(work^, PreparedMemory(8, 4096), 0)
    var initial = Effect[Int, Int, Env].leaf_reason[
        NoneType, close_success, refusal
    ](None, storage)
    var caught: Effect[Int, Int, Env]
    comptime if variant == 0:
        caught = initial^.catch_all[recover, refusal](storage)
    elif variant == 1:
        caught = initial^.catch_all_with[Int, recover_with, refusal](
            35, storage
        )
    else:
        var selected = EffectConstruction[Int, Env].from_pool(storage, refusal)
        caught = initial^.catch_all_with_storage[Int, recover_with](
            selected, 35
        )
    assert_equal(env.callbacks, 0)
    # The leaf admitted its terminal cell before closing actual work admission.
    # Forwarding that success must not admit a recovery child.
    var result = caught.run(env, Policy())
    assert_equal(result^.take(), 42)
    assert_equal(env.callbacks, 1)
    comptime if variant != 2:
        assert_equal(env.storage.usage().active, 0)
    _ = caught^
    assert_equal(storage.usage().active, 0)


def verify[variant: Int](kind: Int, expected: Int) raises:
    var storage = PreparedMemory(24, 4096)
    var env = Env(PreparedMemory(32, 4096), PreparedMemory(8, 4096), 0)
    var initial = Effect[Int, Int, Env].leaf_reason[Int, source, refusal](
        kind, storage
    )
    var caught: Effect[Int, Int, Env]
    comptime if variant == 0:
        caught = initial^.catch_all[recover, refusal](storage)
    elif variant == 1:
        caught = initial^.catch_all_with[Int, recover_with, refusal](
            35, storage
        )
    else:
        var selected = EffectConstruction[Int, Env].from_pool(storage, refusal)
        caught = initial^.catch_all_with_storage[Int, recover_with](
            selected, 35
        )
    assert_equal(env.callbacks, 0)
    for run in range(2):
        var result = caught.run(env, Policy())
        var observed = 0
        try:
            observed = result^.take()
        except error:
            observed = error
        assert_equal(observed, expected)
        assert_equal(env.callbacks, (run + 1) * (2 if kind == 1 else 1))
        assert_equal(env.storage.usage().active, 0)
    _ = caught^
    assert_equal(storage.usage().active, 0)


@fieldwise_init
struct Pair(Movable):
    var first: Int
    var second: Int


def recover_pair(var error: Int, mut env: Env) -> Effect[Pair, Int, Env]:
    env.callbacks += 1
    return Effect[Pair, Int, Env].succeed_once[refusal](
        Pair(error + 35, error), env.storage
    )


def verify_distinct_payloads() raises:
    var storage = PreparedMemory(24, 4096)
    var env = Env(PreparedMemory(32, 4096), PreparedMemory(8, 4096), 0)
    var initial = Effect[Pair, Int, Env].fail_once[refusal](7, storage)
    var caught = initial^.catch_all[recover_pair, refusal](storage)
    var value = caught.run(env, Policy()).take()
    assert_equal(value.first, 42)
    assert_equal(value.second, 7)
    assert_equal(env.callbacks, 1)
    assert_equal(env.storage.usage().active, 0)


def main() raises:
    verify_distinct_payloads()
    # Existing reason fixture: success, expected, defect, interruption,
    # provider failure, and finalization with expected primary plus 3 cleanups.
    comptime for variant in range(3):
        verify_success_passthrough[variant]()
        verify[variant](0, 42)
        verify[variant](1, 42)
        verify[variant](2, -40)
        verify[variant](3, -20)
        verify[variant](4, -30)
        verify[variant](5, -50)
