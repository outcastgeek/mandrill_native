from effect.workflow.durable_queue import DurableQueue, DurableRequiredQueue
from effect.workflow.typed import PreparedWorkflowEngine
from effect.workflow.types import HasWorkflowEngine
from effect.persistence.queue_memory import MemoryPersistedQueueStore
from effect.persistence.queue_store import HasPersistedQueueStore
from effect.core.encoded import EncodedBytes
from effect.memory.storage import PreparedMemory, HasMemory
from effect.data.primary_key import KeyDomain


struct Domain(KeyDomain):
    comptime TAG = "strict-queue"


@fieldwise_init
struct Environment(HasMemory, HasPersistedQueueStore, HasWorkflowEngine):
    comptime QueueStore = MemoryPersistedQueueStore[1]
    comptime Engine = PreparedWorkflowEngine[EncodedBytes, 1, 1, 1]
    var frames: PreparedMemory
    var store: Self.QueueStore
    var engine: Self.Engine

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def persisted_queue_store(ref self) -> ref[self] Self.QueueStore:
        return self.store

    def workflow_engine(ref self) -> ref[self] Self.Engine:
        return self.engine


@export
def reject(var queue: DurableQueue[Int64, Domain]):
    # expected-error: durable queue store required
    _ = queue^.require_physical_durability[Environment]()


def main():
    pass
