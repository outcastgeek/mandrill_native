"""A prepared partition index cannot erase a key's borrowed origin."""
from effect.concurrent.partitioned_semaphore import PreparedPartitionedSemaphore
from effect.concurrent.semaphore import PositiveWeight, SemaphoreMemory
from effect.memory.storage import MemoryPlan, Partition, PreparedMemory


@fieldwise_init
struct BorrowedKey[origin: ImmOrigin](Movable):
    var address: Pointer[Int, Self.origin]


def less[
    origin: ImmOrigin
](left: BorrowedKey[origin], right: BorrowedKey[origin]) -> Bool:
    return left.address[] < right.address[]


struct Instances:
    pass


def main() raises:
    var construction = PreparedMemory(8, 2048)
    var capacity = PositiveWeight(2)
    var plan = MemoryPlan(32768)
    var instances = plan.partition(Partition[Instances](2, 256))
    var backing = PreparedMemory(1, 16384)
    var semaphores = SemaphoreMemory.prepare(
        instances^,
        backing,
        capacity,
        2,
        construction,
    )
    _ = plan^.seal()
    var state = PreparedMemory(1, 1024)
    var index = PreparedMemory(2, 1024)
    var local = 17
    var key = BorrowedKey(Pointer(to=local).as_imm())
    comptime K = type_of(key)
    comptime order = less[origin_of(key.address[])]
    # expected-error: stored capture contains a borrowed reference
    var escaped = PreparedPartitionedSemaphore[K, order].prepare(
        state,
        index,
        semaphores^,
        capacity,
        2,
    )
    _ = escaped^
    _ = key^
