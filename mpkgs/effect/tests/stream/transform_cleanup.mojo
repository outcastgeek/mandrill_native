from std.atomic import Atomic
from runtime import Probe, Item, probe, on_memory
from cancellation import (
    Gate,
    HeldSource,
    YieldSource,
    Env as BaseEnv,
    Policy,
    source as held_source,
)
from effect.stream.stream_transform import stream_plan
from effect.stream.pull import _memory_failure
from effect.core.computation import HasMemory, Exit
from effect.memory.storage import PreparedMemory, SharedSlot
from effect.core.outcome import FailureReason
from effect.runtime.async_run import start_effect, RunDriver, RunObserver
from effect.runtime.poll import PendingOperation
from std.testing import assert_equal


@fieldwise_init
struct Env(HasMemory):
    var base: BaseEnv
    var stage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.base.working


def waiting(mode: Int, mut env: Env) -> Exit[HeldSource, Int]:
    return held_source(0, env.base)


def yielding(mode: Int, mut env: Env) -> Exit[YieldSource, Int]:
    var created = held_source(0, env.base)
    try:
        return Exit[YieldSource, Int].success(
            YieldSource(created^.take(), False)
        )
    except error:
        return Exit[YieldSource, Int].failure(error^)


def select_stage(mut env: Env) -> Exit[PreparedMemory, Int]:
    try:
        return Exit[PreparedMemory, Int].success(env.stage.try_clone())
    except error:
        return Exit[PreparedMemory, Int].failure(_memory_failure[Int](error))


def failed_map(var input: Item) -> Exit[Int, Int]:
    _ = input.probe._unsafe_mut_pointer()[].transforms.fetch_add(1)
    return Exit[Int, Int].failure(FailureReason[Int].expected(7))


def successful_map(var input: Item) -> Exit[Int, Int]:
    _ = input.probe._unsafe_mut_pointer()[].transforms.fetch_add(1)
    return Exit[Int, Int].success(input.number * 2)


def failed_predicate(input: Item) -> Exit[Bool, Int]:
    _ = input.probe._unsafe_mut_pointer()[].predicates.fetch_add(1)
    return Exit[Bool, Int].failure(FailureReason[Int].expected(7))


def reject(input: Item) -> Exit[Bool, Int]:
    _ = input.probe._unsafe_mut_pointer()[].predicates.fetch_add(1)
    return Exit[Bool, Int].success(False)


def drive[
    Op: PendingOperation
](
    var driver: RunDriver[Op],
    var observer: RunObserver[Op.A, Int],
    stage: PreparedMemory,
    payloads: PreparedMemory,
    seen: SharedSlot[Probe],
    gate: SharedSlot[Gate],
    mode: Int,
) raises where (Op.E == Int):
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 0)
    assert_equal(driver.poll(), False)
    assert_equal(stage.usage().active, 1 if mode == 2 else 0)
    assert_equal(payloads.usage().active, 1 if mode == 2 else 0)
    driver.request_cancel()
    assert_equal(driver.poll(), False)
    assert_equal(gate._unsafe_mut_pointer()[].close_started.load(), 1)
    assert_equal(observer.is_ready(), False)
    assert_equal(gate._unsafe_mut_pointer()[].classified.load(), 0)
    assert_equal(stage.usage().active, 0)
    gate._unsafe_mut_pointer()[].close_ready.store(1)
    assert_equal(driver.poll(), True)
    var delivered = observer.poll()
    var terminal = delivered.take()
    var code = 0
    try:
        _ = terminal^.take()
    except error:
        code = error
    assert_equal(code, 709 if mode < 2 else -91)
    assert_equal(payloads.usage().active, 0)
    assert_equal(stage.usage().active, 0)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    assert_equal(gate._unsafe_mut_pointer()[].classified.load(), 1)
    assert_equal(
        seen._unsafe_mut_pointer()[].transforms.load(),
        Int64(1 if mode == 0 else 0),
    )
    assert_equal(
        seen._unsafe_mut_pointer()[].predicates.load(),
        Int64(1 if mode == 1 or mode == 3 else 0),
    )


def exercise[mode: Int]() raises:
    var records = PreparedMemory(2, 512)
    var seen = probe(records)
    var gate = (
        records.reserve[Gate]()
        .initialize(Gate(Atomic[Int64](0), Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    var payloads = PreparedMemory(1, 512)
    var stage = PreparedMemory(1, 512)
    var env = Env(
        BaseEnv(
            PreparedMemory(16, 1024),
            payloads.try_clone(),
            seen.try_clone(),
            gate.try_clone(),
        ),
        stage.try_clone(),
    )
    var construction = PreparedMemory(2, 1024)
    comptime if mode == 0:
        comptime plan = stream_plan[Int, YieldSource, Env, yielding]().map[
            Int, failed_map, select_stage
        ]()
        var recipe = plan.collect[1, on_memory](0, construction)
        var admitted = start_effect(Policy(gate.try_clone()), recipe^, env^)
        var (driver, observer) = admitted^.take()
        drive(driver^, observer^, stage, payloads, seen, gate, mode)
    elif mode == 1:
        comptime plan = stream_plan[Int, YieldSource, Env, yielding]().filter[
            failed_predicate
        ]()
        var recipe = plan.collect[1, on_memory](0, construction)
        var admitted = start_effect(Policy(gate.try_clone()), recipe^, env^)
        var (driver, observer) = admitted^.take()
        drive(driver^, observer^, stage, payloads, seen, gate, mode)
    elif mode == 2:
        comptime plan = stream_plan[Int, HeldSource, Env, waiting]().map[
            Int, successful_map, select_stage
        ]()
        var recipe = plan.collect[1, on_memory](0, construction)
        var admitted = start_effect(Policy(gate.try_clone()), recipe^, env^)
        var (driver, observer) = admitted^.take()
        drive(driver^, observer^, stage, payloads, seen, gate, mode)
    else:
        comptime plan = stream_plan[Int, YieldSource, Env, yielding]().filter[
            reject
        ]()
        var recipe = plan.collect[1, on_memory](0, construction)
        var admitted = start_effect(Policy(gate.try_clone()), recipe^, env^)
        var (driver, observer) = admitted^.take()
        drive(driver^, observer^, stage, payloads, seen, gate, mode)


def main() raises:
    exercise[0]()
    exercise[1]()
    exercise[2]()
    exercise[3]()
    print(
        "Stream transforms: body/predicate errors and cancellation retain"
        " ownership until protected cleanup settles"
    )
