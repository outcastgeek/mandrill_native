"""Concrete transformed collect/fold/take consumers of source retirement."""
import runtime
from std.atomic import Atomic
from std.testing import assert_equal
from runtime import Source, Item, Probe, probe, source, on_memory, number
from cancellation import Gate, Policy
from effect.core.computation import HasMemory, Exit
from effect.core.outcome import FailureReason, LibraryDefect
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.runtime.async_run import start_effect
from effect.runtime.poll import RunContext
from effect.stream.pull import PreparedStreamPull, _memory_failure
from effect.stream.stream_transform import stream_plan


@fieldwise_init
struct ClosingSource(PreparedStreamPull):
    comptime Item = Item
    comptime Error = Int
    var upstream: Source
    var gate: SharedSlot[Gate]
    var fail_close: Bool

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Int]]:
        return self.upstream.poll_next(context)

    def request_interrupt(mut self):
        self.upstream.request_interrupt()

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Int]]:
        self.gate._unsafe_mut_pointer()[].close_started.store(1)
        if self.gate._unsafe_mut_pointer()[].close_ready.load() == 0:
            return None
        var closed = self.upstream.poll_close(context)
        if self.fail_close:
            return Exit[NoneType, Int].failure(FailureReason[Int].expected(9))
        return closed^


@fieldwise_init
struct Env(HasMemory):
    var base: runtime.Env
    var gate: SharedSlot[Gate]
    var stage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.base.working


def closing(count: Int, mut env: Env) -> Exit[ClosingSource, Int]:
    var gate: SharedSlot[Gate]
    try:
        gate = env.gate.try_clone()
    except error:
        return Exit[ClosingSource, Int].failure(_memory_failure[Int](error))
    var created = source(count, env.base)
    try:
        return Exit[ClosingSource, Int].success(
            ClosingSource(created^.take(), gate^, count > 1)
        )
    except error:
        return Exit[ClosingSource, Int].failure(error^)


def stage_memory(mut env: Env) -> Exit[PreparedMemory, Int]:
    try:
        return Exit[PreparedMemory, Int].success(env.stage.try_clone())
    except error:
        return Exit[PreparedMemory, Int].failure(_memory_failure[Int](error))


def double(var item: Item) -> Exit[Int, Int]:
    _ = item.probe._unsafe_mut_pointer()[].transforms.fetch_add(1)
    return Exit[Int, Int].success(item.number * 2)


def accept(item: Item) -> Exit[Bool, Int]:
    _ = item.probe._unsafe_mut_pointer()[].predicates.fetch_add(1)
    return Exit[Bool, Int].success(True)


@fieldwise_init
struct State(Movable):
    var seen: SharedSlot[Probe]

    def __deinit__(deinit self):
        var source_retired = (
            self.seen._unsafe_mut_pointer()[].sources.load() == 1
        )
        _ = self.seen._unsafe_mut_pointer()[].mapped_drops.fetch_add(
            Int64(1 if source_retired else 100)
        )


def initial(mut env: Env) -> Exit[State, Int]:
    try:
        return Exit[State, Int].success(State(env.base.probe.try_clone()))
    except error:
        return Exit[State, Int].failure(_memory_failure[Int](error))


def fail_step(mut state: State, var item: Item) -> Exit[Bool, Int]:
    return Exit[Bool, Int].failure(FailureReason[Int].expected(7))


def new_gate(records: PreparedMemory) raises MemoryError -> SharedSlot[Gate]:
    return (
        records.reserve[Gate]()
        .initialize(Gate(Atomic[Int64](0), Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )


def collect_failure[stage_capacity: Int]() raises:
    var records = PreparedMemory(2, 512)
    var seen = probe(records)
    var gate = new_gate(records)
    var working = PreparedMemory(24, 2048)
    var payloads = PreparedMemory(2, 512)
    var stage = PreparedMemory(stage_capacity, 512)
    var env = Env(
        runtime.Env(
            working.try_clone(), payloads.try_clone(), seen.try_clone()
        ),
        gate.try_clone(),
        stage.try_clone(),
    )
    var construction = PreparedMemory(2, 2048)
    comptime plan = stream_plan[Int, ClosingSource, Env, closing]().map[
        Int, double, stage_memory
    ]()
    var recipe = plan.collect[1, on_memory](2, construction)
    var admitted = start_effect(Policy(gate.try_clone()), recipe^, env^)
    var (driver, observer) = admitted^.take()
    assert_equal(driver.poll(), False)
    assert_equal(stage.usage().active, 1)
    assert_equal(driver.poll(), False)
    assert_equal(driver.poll(), False)
    assert_equal(observer.is_ready(), False)
    assert_equal(gate._unsafe_mut_pointer()[].close_started.load(), 1)
    assert_equal(gate._unsafe_mut_pointer()[].classified.load(), 0)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 0)
    assert_equal(seen._unsafe_mut_pointer()[].closes.load(), 0)
    assert_equal(stage.usage().active, 0)
    assert_equal(payloads.usage().active, 0)
    assert_equal(
        seen._unsafe_mut_pointer()[].pulls.load(), Int64(stage_capacity)
    )
    assert_equal(
        seen._unsafe_mut_pointer()[].drops.load(), Int64(stage_capacity)
    )
    gate._unsafe_mut_pointer()[].close_ready.store(1)
    assert_equal(driver.poll(), True)
    var delivered = observer.poll()
    var terminal = delivered.take()
    var code = 0
    try:
        _ = terminal^.take()
    except error:
        code = error
    comptime if stage_capacity == 1:
        assert_equal(code, -MemoryError.NoSlot * 100 + 9)
    else:
        assert_equal(
            code, -LibraryDefect.StreamCollectionLimitExceeded.code() * 100 + 9
        )
    assert_equal(gate._unsafe_mut_pointer()[].classified.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].closes.load(), 1)
    assert_equal(working.usage().active, 0)
    assert_equal(stage.usage().active, 0)


def fold_failure() raises:
    var records = PreparedMemory(2, 512)
    var seen = probe(records)
    var gate = new_gate(records)
    var working = PreparedMemory(24, 2048)
    var payloads = PreparedMemory(1, 512)
    var env = Env(
        runtime.Env(
            working.try_clone(), payloads.try_clone(), seen.try_clone()
        ),
        gate.try_clone(),
        PreparedMemory(1, 512),
    )
    var construction = PreparedMemory(2, 2048)
    comptime plan = stream_plan[Int, ClosingSource, Env, closing]().filter[
        accept
    ]()
    var recipe = plan.fold[State, initial, fail_step, on_memory](
        2, construction
    )
    var admitted = start_effect(Policy(gate.try_clone()), recipe^, env^)
    var (driver, observer) = admitted^.take()
    assert_equal(driver.poll(), False)
    assert_equal(driver.poll(), False)
    assert_equal(observer.is_ready(), False)
    assert_equal(gate._unsafe_mut_pointer()[].close_started.load(), 1)
    assert_equal(gate._unsafe_mut_pointer()[].classified.load(), 0)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 0)
    assert_equal(seen._unsafe_mut_pointer()[].mapped_drops.load(), 0)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 1)
    assert_equal(payloads.usage().active, 0)
    gate._unsafe_mut_pointer()[].close_ready.store(1)
    assert_equal(driver.poll(), True)
    var delivered = observer.poll()
    var terminal = delivered.take()
    var code = 0
    try:
        _ = terminal^.take()
    except error:
        code = error
    assert_equal(code, 709)
    assert_equal(seen._unsafe_mut_pointer()[].predicates.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].mapped_drops.load(), 1)
    assert_equal(gate._unsafe_mut_pointer()[].classified.load(), 1)
    assert_equal(working.usage().active, 0)


def early_take() raises:
    var records = PreparedMemory(2, 512)
    var seen = probe(records)
    var gate = new_gate(records)
    var working = PreparedMemory(24, 2048)
    var payloads = PreparedMemory(1, 512)
    var env = Env(
        runtime.Env(
            working.try_clone(), payloads.try_clone(), seen.try_clone()
        ),
        gate.try_clone(),
        PreparedMemory(1, 512),
    )
    var construction = PreparedMemory(2, 2048)
    comptime plan = stream_plan[Int, ClosingSource, Env, closing]().filter[
        accept
    ]()
    var recipe = plan.take[1, on_memory](1, construction)
    var admitted = start_effect(Policy(gate.try_clone()), recipe^, env^)
    var (driver, observer) = admitted^.take()
    assert_equal(driver.poll(), False)
    assert_equal(driver.poll(), False)
    assert_equal(observer.is_ready(), False)
    assert_equal(gate._unsafe_mut_pointer()[].close_started.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 0)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 0)
    assert_equal(payloads.usage().active, 1)
    gate._unsafe_mut_pointer()[].close_ready.store(1)
    assert_equal(driver.poll(), True)
    var delivered = observer.poll()
    var terminal = delivered.take()
    var batch = terminal^.take()
    assert_equal(batch.with_item(0, number).or_else(-1), 1)
    assert_equal(seen._unsafe_mut_pointer()[].pulls.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].closes.load(), 1)
    assert_equal(payloads.usage().active, 1)
    _ = batch^
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 1)
    assert_equal(payloads.usage().active, 0)
    assert_equal(working.usage().active, 0)


def main() raises:
    collect_failure[1]()
    collect_failure[2]()
    fold_failure()
    early_take()
