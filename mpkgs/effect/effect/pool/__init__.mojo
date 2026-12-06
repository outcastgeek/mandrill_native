"""Scoped resource pooling."""

from .resource import (
    HasPoolScope,
    Pool,
    PoolEndStatus,
    PoolLease,
    ReleaseOperation,
    ShutdownOperation,
    acquire,
    release,
    shutdown,
)
