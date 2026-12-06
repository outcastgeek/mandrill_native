"""Ordinary message operations share the prepared store's one fenced authority.

Activation is exposed through ``store.base`` so its declared ClusterError
channel remains distinct from the message capability's Store | Memory channel.
"""
from .prepared import MemoryClusterMessageStore, _PayloadSource
from std.utils.lock import BlockingScopedLock
from ..types import ReplyKind
from .payload import (
    PreparedClusterStoreError,
    PreparedClusterPayloadReservation,
)
from ..types import (
    ClusterMessageStore,
    ClusterError,
    AcceptedRequest,
    ClusterAddress,
    ClusterOwner,
    ActivationOutcome,
    PreparedClusterClaims,
    ClaimToken,
    StoreCompletion,
    SavedChunk,
    ChunkSequence,
    StoreMutation,
    StoreObservation,
    MessageAcceptance,
    ClaimOptions,
    PreparedClusterClaim,
    ClusterHistory,
)
from ...core.encoded import EncodedBytes
from ...memory.storage import MemoryError, Reservation
from .claims import PreparedClusterClaims as _PreparedClaims
from .payload import PreparedClusterObservation as _PreparedObservation


def from_legacy(error: ClusterError) -> PreparedClusterStoreError:
    """Project original physical facts; never infer them from a status code."""
    var physical = error.memory_failure()
    if physical:
        return PreparedClusterStoreError.memory(physical.take())
    return PreparedClusterStoreError.store(error)
