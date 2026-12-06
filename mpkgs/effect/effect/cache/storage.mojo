"""Public prepared cache storage specialized to the canonical entry records."""
from .prepared import (
    PreparedCacheCapacity,
    PreparedCacheStorage as _PreparedCacheStorage,
)
from .runtime import Entry, Diagnostic
from .index import PreparedCacheIndex as _PreparedCacheIndex


comptime PreparedCacheStorage[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
] = _PreparedCacheStorage[K, A, E, Entry[K, A, E], Diagnostic[K, A, E]]

comptime PreparedCacheIndex[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
] = _PreparedCacheIndex[Entry[K, A, E], Diagnostic[K, A, E]]
