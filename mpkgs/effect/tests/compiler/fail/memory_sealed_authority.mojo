from effect import PreparedMemory, SealedPlan, SealedRegion


struct Work:
    pass


def forge_plan(var slab: PreparedMemory) -> SealedPlan:
    # expected-error: no matching function in initialization
    return SealedPlan(slab^)


def forge_region(var slab: PreparedMemory) -> SealedRegion[Work]:
    # expected-error: no matching function in initialization
    return SealedRegion[Work](slab^)


def main() raises:
    _ = forge_plan(PreparedMemory(1, 512))
    _ = forge_region(PreparedMemory(1, 512))
