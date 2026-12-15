from runtime import Probe, Item, Source, Policy, on_memory, probe, unwrap
from effect.stream.pull import StreamAdmission
from effect.stream.stream_transform import MappedValue, MapPull, stream_plan
from effect.core.computation import HasMemory, Exit
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.core.outcome import FailureReason, Refusal
from effect.runtime.poll import RunContext
from std.testing import assert_equal


@fieldwise_init
struct Env(HasMemory):
    var working: PreparedMemory
    var payloads: PreparedMemory
    var stage: PreparedMemory
    var probe: SharedSlot[Probe]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.working


@fieldwise_init
struct Mapped(Movable):
    var number: Int
    var probe: SharedSlot[Probe]

    def __deinit__(deinit self):
        _ = self.probe._unsafe_mut_pointer()[].mapped_drops.fetch_add(1)


def source(count: Int, mut env: Env) -> Exit[Source, Int]:
    _ = env.probe._unsafe_mut_pointer()[].factories.fetch_add(1)
    try:
        return Exit[Source, Int].success(
            Source(
                env.probe.try_clone(), env.payloads.try_clone(), 1, count + 1
            )
        )
    except error:
        return Exit[Source, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def select_stage(mut env: Env) -> Exit[PreparedMemory, Int]:
    try:
        return Exit[PreparedMemory, Int].success(env.stage.try_clone())
    except error:
        return Exit[PreparedMemory, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def double(var input: Item) -> Exit[Mapped, Int]:
    _ = input.probe._unsafe_mut_pointer()[].transforms.fetch_add(1)
    try:
        return Exit[Mapped, Int].success(
            Mapped(input.number * 2, input.probe.try_clone())
        )
    except error:
        return Exit[Mapped, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def even(input: Item) -> Exit[Bool, Int]:
    _ = input.probe._unsafe_mut_pointer()[].predicates.fetch_add(1)
    return Exit[Bool, Int].success(input.number % 2 == 0)


def mapped_number(input: Mapped) -> Int:
    return input.number


def number(input: MappedValue[Mapped]) -> Int:
    return input.with_value(mapped_number)


def multiple_four(input: MappedValue[Mapped]) -> Exit[Bool, Int]:
    def inspect(value: Mapped) -> Int:
        _ = value.probe._unsafe_mut_pointer()[].predicates.fetch_add(1)
        return value.number

    return Exit[Bool, Int].success(input.with_value(inspect) % 4 == 0)


def filter_then_map() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(16, 1024),
        PreparedMemory(1, 512),
        PreparedMemory(2, 512),
        seen.try_clone(),
    )
    var construction = PreparedMemory(2, 1024)
    comptime plan = stream_plan[Int, Source, Env, source]().filter[even]().map[
        Mapped, double, select_stage
    ]()
    var recipe = plan.take[2, on_memory](100, construction)
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 0)
    assert_equal(seen._unsafe_mut_pointer()[].transforms.load(), 0)
    var batch = recipe.run(env, Policy()).take()
    assert_equal(batch.with_item(0, number).or_else(-1), 4)
    assert_equal(batch.with_item(1, number).or_else(-1), 8)
    assert_equal(seen._unsafe_mut_pointer()[].pulls.load(), 4)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 4)
    assert_equal(seen._unsafe_mut_pointer()[].predicates.load(), 4)
    assert_equal(seen._unsafe_mut_pointer()[].transforms.load(), 2)
    assert_equal(seen._unsafe_mut_pointer()[].mapped_drops.load(), 0)
    assert_equal(env.stage.usage().active, 2)
    var popped = batch.pop_front()
    var mapped = popped.take()
    var raw = mapped^.into_value()
    assert_equal(env.stage.usage().active, 1)
    _ = batch^
    assert_equal(seen._unsafe_mut_pointer()[].mapped_drops.load(), 1)
    assert_equal(raw.number, 4)
    _ = raw^
    assert_equal(seen._unsafe_mut_pointer()[].mapped_drops.load(), 2)
    assert_equal(env.stage.usage().active, 0)


def map_then_filter() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(16, 1024),
        PreparedMemory(1, 512),
        PreparedMemory(1, 512),
        seen.try_clone(),
    )
    var construction = PreparedMemory(2, 1024)
    comptime plan = stream_plan[Int, Source, Env, source]().map[
        Mapped, double, select_stage
    ]().filter[multiple_four]()
    var recipe = plan.take[1, on_memory](100, construction)
    var batch = recipe.run(env, Policy()).take()
    assert_equal(batch.with_item(0, number).or_else(-1), 4)
    assert_equal(seen._unsafe_mut_pointer()[].transforms.load(), 2)
    assert_equal(seen._unsafe_mut_pointer()[].predicates.load(), 2)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 2)
    assert_equal(seen._unsafe_mut_pointer()[].mapped_drops.load(), 1)
    assert_equal(env.stage.usage().active, 1)
    _ = batch^
    assert_equal(env.stage.usage().active, 0)
    assert_equal(seen._unsafe_mut_pointer()[].mapped_drops.load(), 2)


def refusal() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(16, 1024),
        PreparedMemory(1, 512),
        PreparedMemory(1, 512),
        seen.try_clone(),
    )
    var construction = PreparedMemory(2, 1024)
    comptime plan = stream_plan[Int, Source, Env, source]().map[
        Mapped, double, select_stage
    ]()
    var recipe = plan.take[1, on_memory](3, construction)
    var held = env.stage.reserve[Int]().initialize(7)
    var failed = recipe.run(env, Policy())
    assert_equal(failed.is_failure(), True)
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 0)
    assert_equal(seen._unsafe_mut_pointer()[].pulls.load(), 0)
    assert_equal(seen._unsafe_mut_pointer()[].transforms.load(), 0)
    _ = held^
    var batch = recipe.run(env, Policy()).take()
    assert_equal(batch.with_item(0, number).or_else(-1), 2)
    var retained_refusal = recipe.run(env, Policy())
    assert_equal(retained_refusal.is_failure(), True)
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].transforms.load(), 1)
    assert_equal(batch.with_item(0, number).or_else(-1), 2)
    _ = batch^
    assert_equal(env.stage.usage().active, 0)
    var recovered = recipe.run(env, Policy()).take()
    assert_equal(recovered.with_item(0, number).or_else(-1), 2)
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 2)
    _ = recovered^
    assert_equal(env.stage.usage().active, 0)


def initial(mut env: Env) -> Exit[Int, Int]:
    return Exit[Int, Int].success(0)


def sum_mapped(
    mut total: Int, var value: MappedValue[Mapped]
) -> Exit[Bool, Int]:
    var owned = value^.into_value()
    total += owned.number
    return Exit[Bool, Int].success(True)


def fold_reuse() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(16, 1024),
        PreparedMemory(1, 512),
        PreparedMemory(1, 512),
        seen.try_clone(),
    )
    var construction = PreparedMemory(2, 1024)
    comptime plan = stream_plan[Int, Source, Env, source]().map[
        Mapped, double, select_stage
    ]()
    var recipe = plan.fold[Int, initial, sum_mapped, on_memory](
        100, construction
    )
    var result = recipe.run(env, Policy()).take()
    var total = result^.into_value()
    assert_equal(total, 10100)
    assert_equal(seen._unsafe_mut_pointer()[].transforms.load(), 100)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 100)
    assert_equal(seen._unsafe_mut_pointer()[].mapped_drops.load(), 100)
    assert_equal(env.payloads.usage().active, 0)
    assert_equal(env.stage.usage().active, 0)
    assert_equal(env.stage.usage().capacity, 1)


def direct_refusal() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(8, 1024),
        PreparedMemory(1, 512),
        PreparedMemory(1, 512),
        seen.try_clone(),
    )
    comptime Pull = MapPull[Source, Mapped, double]
    var admission = StreamAdmission[Pull](env.working)
    var opened = admission^.start[
        Int, Env, Pull.make[Int, Env, source, select_stage]
    ](2, env)
    var stream = unwrap(opened^)
    var context = RunContext()
    var first_poll = stream.poll_next(context)
    var first = unwrap(first_poll.take())
    var blocked = stream.poll_next(context)
    var refused = blocked.take()
    assert_equal(refused.is_failure(), True)
    assert_equal(seen._unsafe_mut_pointer()[].pulls.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].transforms.load(), 1)
    _ = first^
    var second_poll = stream.poll_next(context)
    var second = unwrap(second_poll.take())
    assert_equal(number(second.value()), 4)
    assert_equal(seen._unsafe_mut_pointer()[].pulls.load(), 2)
    assert_equal(seen._unsafe_mut_pointer()[].transforms.load(), 2)
    _ = stream^
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    assert_equal(number(second.value()), 4)
    _ = second^
    assert_equal(env.stage.usage().active, 0)


def never(input: Item) -> Exit[Bool, Int]:
    _ = input.probe._unsafe_mut_pointer()[].predicates.fetch_add(1)
    return Exit[Bool, Int].success(False)


def finite_collection() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(16, 1024),
        PreparedMemory(1, 512),
        PreparedMemory(4, 512),
        seen.try_clone(),
    )
    var construction = PreparedMemory(4, 1024)
    comptime mapped = stream_plan[Int, Source, Env, source]().map[
        Mapped, double, select_stage
    ]()
    var recipe = mapped.collect[3, on_memory](3, construction)
    var batch = recipe.run(env, Policy()).take()
    assert_equal(len(batch), 3)
    assert_equal(batch.with_item(2, number).or_else(-1), 6)
    assert_equal(env.stage.usage().active, 3)
    assert_equal(seen._unsafe_mut_pointer()[].transforms.load(), 3)
    assert_equal(seen._unsafe_mut_pointer()[].pulls.load(), 4)
    _ = batch^
    assert_equal(env.stage.usage().active, 0)
    assert_equal(seen._unsafe_mut_pointer()[].mapped_drops.load(), 3)
    comptime filtered = stream_plan[Int, Source, Env, source]().filter[never]()
    var removing = filtered.collect[0, on_memory](3, construction)
    var empty = removing.run(env, Policy()).take()
    assert_equal(len(empty), 0)
    assert_equal(seen._unsafe_mut_pointer()[].predicates.load(), 3)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 6)
    assert_equal(env.payloads.usage().active, 0)


def main() raises:
    filter_then_map()
    map_then_filter()
    refusal()
    direct_refusal()
    fold_reuse()
    finite_collection()
    print(
        "Stream transforms: cold composition, removed/transformed move-only"
        " ownership, real stage refusal/retry"
    )
