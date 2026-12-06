"""Runtime-bounded/unbounded ordinary storage through its native provider."""
from std.testing import assert_equal, assert_true
from std.utils import Variant
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.persistence.store import (
    HasKeyValueStore,
    store_request_with_storage,
    store_compare_exchange_with_storage,
)
from effect.persistence.memory_store.ordinary import (
    MemoryKeyValueStore,
    MemoryStoreOperation,
)
from effect.persistence.types import (
    StoreCapacity,
    MemoryStoreError,
    StoreRequest,
    StoreResponse,
    StoreRead,
    StoredValue,
    CompareExchangeRequest,
    StoreRevision,
)
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
)
from effect.memory.buffer import PreparedValues
from effect.encoding.bytes import (
    PreparedBytePool,
    ByteBuffer,
    SharedPreparedBytes,
)
from effect.runtime.poll import RunContext
from effect.core.outcome import FailureReason
from effect.time.duration import UtcMillis
from std.sys import size_of


struct Payloads:
    pass


@fieldwise_init
struct Environment(HasKeyValueStore, HasMemory):
    comptime Store = MemoryKeyValueStore
    var backing: PreparedMemory
    var store: MemoryKeyValueStore

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing

    def key_value_store(ref self) -> ref[self] MemoryKeyValueStore:
        return self.store


@fieldwise_init
struct ApplicationError(Movable):
    var source: Variant[MemoryStoreError, MemoryError]


def backend(var error: MemoryStoreError) -> ApplicationError:
    return ApplicationError(error^)


def capacity(error: MemoryError) -> ApplicationError:
    return ApplicationError(error.copy())


def evaluate(
    var program: Effect[
        StoreResponse[MemoryStoreError], ApplicationError, Environment
    ],
    mut env: Environment,
) raises -> StoreResponse[MemoryStoreError]:
    var exit = program._unsafe_run_exit(env)
    try:
        return exit^.take()
    except:
        raise Error("cold store operation failed")


def evaluate_again(
    program: Effect[
        StoreResponse[MemoryStoreError], ApplicationError, Environment
    ],
    mut env: Environment,
) raises -> StoreResponse[MemoryStoreError]:
    var exit = program._unsafe_run_exit(env)
    try:
        return exit^.take()
    except:
        raise Error("reusable store operation failed")


def bytes(
    pool: PreparedBytePool, memory: PreparedMemory, value: UInt8
) raises -> SharedPreparedBytes:
    var cell = pool.checkout()
    cell.append(value)
    return cell^.share(memory)


def run(
    var operation: MemoryStoreOperation,
) raises -> StoreResponse[MemoryStoreError]:
    var context = RunContext()
    var ready = operation.poll(context)
    var outcome = ready.take()
    try:
        return outcome^.take()
    except:
        raise Error("store operation failed")


def call(
    store: MemoryKeyValueStore, var request: StoreRequest
) raises -> StoreResponse[MemoryStoreError]:
    return run(store.start(request^))


def conditional(
    store: MemoryKeyValueStore, var request: CompareExchangeRequest
) raises -> StoreResponse[MemoryStoreError]:
    return run(store.start_compare_exchange(request^))


def failure(var operation: MemoryStoreOperation) raises -> MemoryStoreError:
    var context = RunContext()
    var ready = operation.poll(context)
    var outcome = ready.take()
    var error: Optional[FailureReason[MemoryStoreError]] = None
    try:
        _ = outcome^.take()
    except reason:
        error = reason^
    if not error:
        raise Error("expected provider failure")
    var reason = error.take()
    try:
        return reason^.take_expected()
    except:
        raise Error("expected domain failure")


def main() raises:
    var memory = PreparedMemory(512, 65536)
    var plan = MemoryPlan(1024 * 1024, backing=memory)
    var pool = PreparedBytePool(
        plan.partition(Partition[Payloads](16, size_of[ByteBuffer]())),
        memory,
        memory,
        16,
    )
    var key = bytes(pool, memory, 1)
    var other = bytes(pool, memory, 2)
    var third = bytes(pool, memory, 3)
    var value = bytes(pool, memory, 11)
    var next = bytes(pool, memory, 12)
    var store = MemoryKeyValueStore.new(StoreCapacity.bounded(1), memory)
    var env = Environment(memory.try_clone(), store.try_clone())
    var construction = EffectConstruction[ApplicationError, Environment](
        memory.try_clone(), capacity
    )
    var cold = store_request_with_storage[
        ApplicationError, Environment, backend
    ](
        construction,
        StoreRequest.put(key.try_clone(), StoredValue(value.try_clone(), None)),
    )
    var before = call(store, StoreRequest.get(key.try_clone(), UtcMillis(0)))
    assert_true(before.read.value().is_missing())
    var first = evaluate(cold^, env)
    assert_equal(first.revision.value().value(), UInt64(1))
    var old = call(store, StoreRequest.get(key.try_clone(), UtcMillis(0)))
    assert_equal(
        old.read.value().entry.value().value.bytes.as_span()[0], UInt8(11)
    )
    var rejected = failure(
        store.start(
            StoreRequest.put(
                other.try_clone(), StoredValue(value.try_clone(), None)
            )
        )
    )
    assert_true(rejected.is_capacity_exceeded())
    var conflict = conditional(
        store,
        CompareExchangeRequest(
            key.try_clone(), None, StoredValue(next.try_clone(), None)
        ),
    )
    assert_equal(conflict.conditional.value().written, False)
    assert_equal(
        conflict.conditional.value().revision.value().value(), UInt64(1)
    )
    var replacement = conditional(
        store,
        CompareExchangeRequest(
            key.try_clone(),
            first.revision,
            StoredValue(next.try_clone(), UtcMillis(50)),
        ),
    )
    assert_true(replacement.conditional.value().written)
    var found = call(store, StoreRequest.get(key.try_clone(), UtcMillis(49)))
    assert_true(found.read.value().is_found())
    var expired = call(store, StoreRequest.get(key.try_clone(), UtcMillis(50)))
    assert_true(expired.read.value().is_expired())
    # Expiry is a read classification; it does not silently reclaim capacity.
    var still_full = failure(
        store.start(
            StoreRequest.put(
                other.try_clone(), StoredValue(value.try_clone(), None)
            )
        )
    )
    assert_true(still_full.is_capacity_exceeded())
    var keys = PreparedValues[SharedPreparedBytes](memory, 3)
    keys.append(other.try_clone())
    keys.append(key.try_clone())
    keys.append(key.try_clone())
    var batch = evaluate(
        store_request_with_storage[ApplicationError, Environment, backend](
            construction,
            StoreRequest.get_many(keys^, UtcMillis(50), memory.try_clone()),
        ),
        env,
    )
    assert_equal(len(batch.batch.value()), 3)
    assert_true(batch.batch.value().as_span()[0].result.is_success())
    assert_true(batch.batch.value().as_span()[1].result.is_success())
    var cleaned = call(store, StoreRequest.cleanup_expired(UtcMillis(50)))
    assert_equal(cleaned.count, 1)
    assert_equal(
        old.read.value().entry.value().value.bytes.as_span()[0], UInt8(11)
    )
    var deletion = evaluate(
        store_compare_exchange_with_storage[
            ApplicationError, Environment, backend
        ](construction, CompareExchangeRequest(other.try_clone(), None, None)),
        env,
    )
    assert_true(deletion.conditional.value().written)
    assert_equal(
        deletion.conditional.value().revision.value().value(), UInt64(3)
    )
    var written = call(
        store,
        StoreRequest.put(
            other.try_clone(), StoredValue(value.try_clone(), None)
        ),
    )
    assert_equal(written.revision.value().value(), UInt64(4))
    var removed = call(store, StoreRequest.remove(other.try_clone()))
    assert_equal(removed.removed.value().revision.value(), UInt64(4))
    var missing = call(store, StoreRequest.remove(other.try_clone()))
    assert_equal(Bool(missing.removed), False)
    # The same read recipe observes later state rather than consuming its key.
    var reading = store_request_with_storage[
        ApplicationError, Environment, backend
    ](construction, StoreRequest.get(key.try_clone(), UtcMillis(0)))
    var empty_again = evaluate_again(reading, env)
    assert_true(empty_again.read.value().is_missing())
    _ = call(
        store,
        StoreRequest.put(key.try_clone(), StoredValue(value.try_clone(), None)),
    )
    var changed_again = evaluate_again(reading, env)
    assert_true(changed_again.read.value().is_found())
    assert_equal(
        changed_again.read.value().entry.value().revision.value(), UInt64(5)
    )
    var removing = store_request_with_storage[
        ApplicationError, Environment, backend
    ](construction, StoreRequest.remove(key.try_clone()))
    var remove_once = evaluate_again(removing, env)
    var remove_twice = evaluate_again(removing, env)
    assert_true(Bool(remove_once.removed))
    assert_equal(Bool(remove_twice.removed), False)
    _ = call(
        store,
        StoreRequest.put(
            key.try_clone(), StoredValue(value.try_clone(), UtcMillis(50))
        ),
    )
    var cleaning = store_request_with_storage[
        ApplicationError, Environment, backend
    ](construction, StoreRequest.cleanup_expired(UtcMillis(50)))
    var clean_once = evaluate_again(cleaning, env)
    var clean_twice = evaluate_again(cleaning, env)
    assert_equal(clean_once.count, 1)
    assert_equal(clean_twice.count, 0)
    var ordinary = MemoryKeyValueStore.new(StoreCapacity.unbounded(), memory)
    _ = call(
        ordinary, StoreRequest.put(key^, StoredValue(value.try_clone(), None))
    )
    _ = call(
        ordinary, StoreRequest.put(other^, StoredValue(value.try_clone(), None))
    )
    _ = call(ordinary, StoreRequest.put(third^, StoredValue(value^, None)))
    var retained = ordinary.try_clone()
    _ = retained^
