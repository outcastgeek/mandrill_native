"""Compile-fail test: segment caps exceeding whole-program root budget must fail."""

from asgi import MemoryBudgetBlueprint


struct _RustSeg:
    pass


struct _DriverSeg:
    pass


struct _PayloadSeg:
    pass


struct _CleanupSeg:
    pass


struct _ComputeSeg:
    pass


struct _AppSeg:
    pass


def main():
    # Invalid: 128 + 128 + 128 + 64 + 64 + 64 = 576 MB > 512 MB root!
    _ = MemoryBudgetBlueprint[
        512 * 1024 * 1024,
        64,
        _RustSeg,
        128 * 1024 * 1024,
        _DriverSeg,
        128 * 1024 * 1024,
        _PayloadSeg,
        128 * 1024 * 1024,
        _CleanupSeg,
        64 * 1024 * 1024,
        _ComputeSeg,
        64 * 1024 * 1024,
        _AppSeg,
        64 * 1024 * 1024,
    ]()
