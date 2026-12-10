"""Compile-fail test: aliased dedicated segment tags must fail MemoryBudgetBlueprint."""

from asgi import MemoryBudgetBlueprint


struct _RustSeg:
    pass


struct _SharedBadSeg:
    pass


struct _CleanupSeg:
    pass


struct _ComputeSeg:
    pass


struct _AppSeg:
    pass


def main():
    # Invalid: DriverTag and PayloadTag use the same `_SharedBadSeg` type!
    _ = MemoryBudgetBlueprint[
        512 * 1024 * 1024,
        64,
        _RustSeg,
        128 * 1024 * 1024,
        _SharedBadSeg,
        64 * 1024 * 1024,
        _SharedBadSeg,
        128 * 1024 * 1024,
        _CleanupSeg,
        32 * 1024 * 1024,
        _ComputeSeg,
        64 * 1024 * 1024,
        _AppSeg,
        64 * 1024 * 1024,
    ]()
