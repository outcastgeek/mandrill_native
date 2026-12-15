from runtime import Source, Env, Item, Policy, on_memory, probe, source, number
from effect.stream.pull import collect_stream
from effect.memory.storage import PreparedMemory


def borrow(ref item: Item) -> ref[item] Int:
    return item.number


def main() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(16, 1024), PreparedMemory(1, 512), seen.try_clone()
    )
    var construction = PreparedMemory(2, 1024)
    var recipe = collect_stream[Int, Source, Env, 1, source, on_memory](
        1, construction
    )
    var batch = recipe.run(env, Policy()).take()
    var leaked = batch.with_item(0, number)
    print(Bool(leaked))
