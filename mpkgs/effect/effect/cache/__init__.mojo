"""R-backed cache ownership and lifecycle."""
from .shared import (
    SharedValue,
    WeakValue,
    PreparedSharedValuePool,
    PreparedSharedValueReservation,
)
from .runtime import Cache, Entry
from .config import CacheConfig, CacheOptions, CacheObservation, CacheLookup
from .policy import CacheCapacity, CachePolicy, CacheTtl, CacheAdmission
from .errors import (
    CacheSelectionError,
    CacheMemoryMapper,
    PreparedCacheRefusals,
    CacheRefusal,
)
from .prepared import CacheKey, PreparedCacheCapacity
from .prepared_outcome import PreparedOutcomeCapacity, PreparedOutcomePool
from .storage import PreparedCacheStorage, PreparedCacheIndex
from .entry import (
    EntryKey,
    IndexEntry as _IndexEntry,
    WeakIndexEntry as _WeakIndexEntry,
)
from .lookup import SelectedCacheEntry
from .observation import CacheCleanup, clone_observed
from .capture import CacheCapture
from .loader_layout import CacheLoaderDemand
from .construction import (
    loader_demand_for,
    borrowed_loader_demand_for,
    prepared_loader_demand_for,
)

comptime IndexEntry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
] = _IndexEntry[Entry[K, A, E]]

comptime WeakIndexEntry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
] = _WeakIndexEntry[Entry[K, A, E]]
