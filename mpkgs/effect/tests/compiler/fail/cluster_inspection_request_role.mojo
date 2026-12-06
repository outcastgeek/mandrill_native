"""Inspection cannot accept an observer identity in the request role."""
from effect.cluster import (
    MemoryClusterMessageStore,
    ClusterAddress,
    ClusterObserverId,
)
from effect.cluster.inspection import inspect_message
from effect.cluster.memory_store.payload import PreparedClusterStoreError
from effect.core.computation import EffectConstruction, HasMemory
from effect.memory.storage import PreparedMemory


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def wrong(
    store: MemoryClusterMessageStore[2, 1],
    construction: EffectConstruction[PreparedClusterStoreError, Environment],
    var address: ClusterAddress,
    var observer: ClusterObserverId,
):
    # expected-error: cannot be converted from 'ClusterObserverId' to 'ClusterRequestId'
    _ = inspect_message(store, construction, address^, observer^)


def main():
    pass
