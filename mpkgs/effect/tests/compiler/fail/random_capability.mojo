from effect.memory.storage import MemoryError, PreparedMemory
from effect.core.computation import HasMemory
from effect.time.random import random_sample


@fieldwise_init
struct MemoryOnly(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def on_memory(error: MemoryError) -> Int:
    return error.code


def main() raises:
    var storage = PreparedMemory(2, 512)
    # expected-error: parameter 'R' has 'HasRandom' type, but value has type 'AnyStruct[MemoryOnly]'
    _ = random_sample[MemoryOnly, Int, on_memory](storage)
