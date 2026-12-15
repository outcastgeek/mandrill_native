from transform import Env, source, even
from runtime import Source, Item, Policy, on_memory, probe, number
from effect.stream.stream_transform import stream_plan
from effect.core.computation import Exit
from effect.memory.storage import PreparedMemory


def consuming(var input: Item) -> Exit[Bool, Int]:
    return Exit[Bool, Int].success(True)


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
    # expected-error: parameter 'predicate' has 'def(Source.Item) thin -> Exit[Bool, Source.Error]' type
    comptime plan = stream_plan[Int, Source, Env, source]().filter[consuming]()
    var recipe = plan.take[1, on_memory](3, construction)
    var batch = recipe.run(env, Policy()).take()
    print(batch.with_item(0, number).or_else(-1))
