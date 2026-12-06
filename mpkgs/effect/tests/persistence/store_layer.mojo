"""The ordinary store layer builds fresh stores using the actual input R."""
from std.testing import assert_true, assert_equal
from effect.persistence.memory_store.ordinary import MemoryKeyValueStore
from effect.persistence.types import (
    StoreCapacity,
    StoreRequest,
    StoreResponse,
    MemoryStoreError,
    StoredValue,
)
from effect.persistence.keys import copy_store_bytes
from effect.scope.owner import ScopeOwner
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.computation import HasMemory
from effect.runtime.poll import RunContext
from effect.time.duration import UtcMillis


@fieldwise_init
struct Application(HasMemory):
    var controls: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


def memory_error(error: MemoryError) -> MemoryError:
    return error.copy()


def execute(
    store: MemoryKeyValueStore, var request: StoreRequest
) raises -> StoreResponse[MemoryStoreError]:
    var operation = store.start(request^)
    var context = RunContext()
    var ready = operation.poll(context)
    var result = ready.take()
    try:
        return result^.take()
    except:
        raise Error("native store failed")


def main() raises:
    var memory = PreparedMemory(128, 65536)
    var application = Application(memory.try_clone())
    var scope = ScopeOwner[MemoryError]()
    var layer = MemoryKeyValueStore.layer[
        MemoryError, Application, memory_error
    ](StoreCapacity.bounded(1), memory)
    var first_exit = layer.build(scope, application)
    var first: MemoryKeyValueStore
    try:
        first = first_exit^.take()
    except:
        raise Error("first store build")
    var second_exit = layer.build(scope, application)
    var second: MemoryKeyValueStore
    try:
        second = second_exit^.take()
    except:
        raise Error("second store build")
    var key = copy_store_bytes("key".as_bytes(), memory)
    var value = copy_store_bytes("value".as_bytes(), memory)
    var written = execute(
        first, StoreRequest.put(key.try_clone(), StoredValue(value^, None))
    )
    assert_equal(written.revision.value().value(), UInt64(1))
    var missing = execute(second, StoreRequest.get(key^, UtcMillis(0)))
    assert_true(missing.read.value().is_missing())
