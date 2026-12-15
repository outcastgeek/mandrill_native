"""Checked reference geometry and the Effect adapter's admission counts."""

from ..memory.storage import MemoryError, CACHE_LINE_ALIGNMENT
from .synchronized_ref import SynchronizedRefMemory


@fieldwise_init
struct PreparedSynchronizedRefDemand(ImplicitlyCopyable, Writable):
    """Fixed reference storage excludes payload pointees and invocation records.

    The Effect adapter reserves one CleanupRecord[E] before acquiring a writer
    and retains one RunContext before invoking the update callback. Those
    records use invocation storage, outside region_bytes. Diagnostic demand
    belongs to the child Effect and its existing runtime adapters.
    """

    var region_bytes: Int
    var cleanup_records_per_update: Int
    var retained_contexts_per_update: Int


def synchronized_ref_demand[
    T: Movable & Deinitable
](
    versions: Int,
    waiters: Int,
    alignment: Int = CACHE_LINE_ALIGNMENT,
) raises MemoryError -> PreparedSynchronizedRefDemand:
    """Charge one reference, all retained versions and its actual writer queue.

    The current value occupies one version. Every escaped predecessor keeps
    its version occupied until its last snapshot owner retires.
    """
    return PreparedSynchronizedRefDemand(
        SynchronizedRefMemory[T].storage_bytes(1, versions, waiters, alignment),
        1,
        1,
    )
