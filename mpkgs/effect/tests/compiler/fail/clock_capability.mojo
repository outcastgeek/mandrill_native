from effect.time.clock import clock_now
from effect.core.computation import HasMemory
from effect.memory.storage import MemoryError, PreparedMemory


@fieldwise_init
struct MemoryOnly(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def memory_error(error: MemoryError) -> Int:
    return error.code


def main() raises:
    var storage = PreparedMemory(2, 512)
    # expected-error: parameter 'R' has 'HasMemory & HasClock' type, but value has type 'AnyStruct[MemoryOnly]'
    _ = clock_now[MemoryOnly, Int, memory_error](storage)
