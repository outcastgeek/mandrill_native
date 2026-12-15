from transform import Env, Mapped, source, select_stage, double, mapped_number
from runtime import Source, Policy, on_memory, probe
from effect.stream.stream_transform import stream_plan
from effect.memory.storage import PreparedMemory


def borrow(ref value: Mapped) -> ref[value] Int:
    return value.number


def main() raises:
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
    var recipe = plan.take[1, on_memory](1, construction)
    var batch = recipe.run(env, Policy()).take()
    var first = batch.pop_front()
    var mapped = first.take()
    var leaked = mapped.with_value(mapped_number)
    print(leaked)
