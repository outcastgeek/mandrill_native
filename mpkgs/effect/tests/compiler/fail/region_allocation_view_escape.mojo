"""A capability's lifetime cannot substitute for its local allocation owner."""
from effect.memory.storage import PreparedMemory, MemoryError
from effect import RegionAllocator


def escaped_view(
    memory: PreparedMemory,
) raises MemoryError -> Span[mut=False, UInt8, origin_of(memory)]:
    var allocator = RegionAllocator(memory)
    var allocation = allocator.allocate_bytes(13, 8)
    # expected-error: identical(origin_of(memory), origin_of(allocation["bytes"]))
    return allocation.as_span()


def main():
    pass
