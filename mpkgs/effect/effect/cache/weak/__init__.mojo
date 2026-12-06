"""Partitioned weak identities and consumer-owned cached values."""
from .partition import CachePartition
from .values import WeakCacheValue
from .storage import PreparedWeakCacheCapacity, PreparedWeakCacheStorage
from .runtime import WeakCache
