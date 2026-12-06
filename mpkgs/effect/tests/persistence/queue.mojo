"""Atomic queue claims: ordered delivery, stale fences, retry and retained IDs."""
from effect.persistence.queue_types import (
    PersistedQueueName,
    QueueOwner,
    QueueMessageId,
    QueueMessagePolicy,
    QueueOffer,
    QueueOfferOutcome,
    QueueClaimOptions,
    QueueRetry,
    QueueSettlementAction,
    QueueRecordState,
    QueueError,
)
from effect.persistence.queue_memory import MemoryPersistedQueueStore
from effect.persistence.queue_store import (
    HasPersistedQueueStore,
    QueueRequest,
    QueueResponse,
    queue_call,
)
from effect.core.computation import HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.encoding.bytes import (
    PreparedBytePool,
    ByteBuffer,
    SharedPreparedBytes,
)
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    StableKey,
    KeySegments,
    KeySegmentRef,
)
from effect.memory.storage import PreparedMemory, Region, RegionKey
from effect.time.duration import UtcMillis
from effect.time.schedule import Duration
from std.sys import size_of
from std.testing import assert_equal


struct Payloads:
    pass


struct Domain(KeyDomain):
    comptime TAG = "queue"


comptime Store = MemoryPersistedQueueStore[2]


@fieldwise_init
struct Env(HasMemory, HasPersistedQueueStore):
    comptime QueueStore = Store
    var storage: PreparedMemory
    var store: Self.QueueStore

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def persisted_queue_store(ref self) -> ref[self] Self.QueueStore:
        return self.store


@fieldwise_init
struct Lookup(Movable):
    var queue: PersistedQueueName
    var id: QueueMessageId


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = QueueError

    def refusal(self, var reason: Refusal) -> QueueError:
        return QueueError(
            QueueError.MemoryRefused,
            reason.code,
            reason.requested_bytes,
            reason.available_bytes,
        )

    def interruption(self) -> QueueError:
        return QueueError(100)

    def provider_failure(self, reason: ProviderFailure) -> QueueError:
        return QueueError(101)

    def defect(self, var reason: Defect) -> QueueError:
        return QueueError(102)

    def finalization(self, var reason: Finalization[QueueError]) -> QueueError:
        return QueueError(103)


def inspect(input: Lookup, mut env: Env) -> Outcome[QueueRequest, QueueError]:
    try:
        return Outcome[QueueRequest, QueueError].success(
            QueueRequest.inspect(input.queue.try_clone(), input.id.try_clone())
        )
    except error:
        return Outcome[QueueRequest, QueueError].failure(
            QueueError.memory(error)
        )


def bytes(
    pool: PreparedBytePool, controls: PreparedMemory, byte: UInt8
) raises -> SharedPreparedBytes:
    var cell = pool.checkout()
    cell.append(byte)
    return cell^.share(controls)


def identity(
    namespace: KeyNamespace[Domain],
    key_memory: PreparedMemory,
    pool: PreparedBytePool,
    controls: PreparedMemory,
    value: UInt64,
) raises -> QueueMessageId:
    var parts = KeySegments[ImmStaticOrigin, 1](
        [KeySegmentRef[ImmStaticOrigin].number(value)]
    )
    var key = StableKey[Domain].new(namespace, parts, key_memory)
    return QueueMessageId.from_key(key, pool, controls)


def offer(
    store: Store,
    queue: PersistedQueueName,
    id: QueueMessageId,
    payload: SharedPreparedBytes,
    policy: QueueMessagePolicy,
    at: Int64,
    available: Int64,
) raises -> QueueOfferOutcome:
    return store.offer(
        QueueOffer(
            queue.try_clone(),
            id.try_clone(),
            payload.try_clone(),
            policy,
            UtcMillis(at),
            UtcMillis(available),
        )
    )


def main() raises:
    var backing = PreparedMemory(16, 256)
    var controls = PreparedMemory(40, 8192)
    var slots = Region[Payloads](
        RegionKey[Payloads](), 16, size_of[ByteBuffer]()
    )
    var pool = PreparedBytePool(slots^, backing, controls, 128)
    var key_memory = PreparedMemory(8, 256)
    var name: Array[UInt8, 1] = [110]
    var namespace = KeyNamespace[Domain](Span(name).as_imm(), key_memory)
    var queue = PersistedQueueName(bytes(pool, controls, 113))
    var owner = QueueOwner(bytes(pool, controls, 97))
    var first = identity(namespace, key_memory, pool, controls, 1)
    var second = identity(namespace, key_memory, pool, controls, 2)
    var third = identity(namespace, key_memory, pool, controls, 3)
    var first_payload = bytes(pool, controls, 11)
    var second_payload = bytes(pool, controls, 12)
    var conflict_payload = bytes(pool, controls, 13)
    var policy = QueueMessagePolicy(2, Duration.from_milliseconds(10))
    var store = Store.prepare(controls)
    var output = PreparedMemory(4, 8192)
    assert_equal(
        offer(store, queue, first, first_payload, policy, 0, 20)
        .sequence()
        .value(),
        UInt64(1),
    )
    assert_equal(
        offer(store, queue, second, second_payload, policy, 0, 10)
        .sequence()
        .value(),
        UInt64(2),
    )
    var full = 0
    var refused_offer = QueueOffer(
        queue.try_clone(),
        third.try_clone(),
        first_payload.try_clone(),
        policy,
        UtcMillis(0),
        UtcMillis(0),
    )
    try:
        _ = store.offer(refused_offer^)
    except error:
        full = error.code
    assert_equal(full, QueueError.CapacityExceeded)
    var claims = store.claim(
        queue,
        QueueClaimOptions(owner.try_clone(), UtcMillis(25), UtcMillis(35), 1),
        output,
    )
    assert_equal(len(claims), 1)
    assert_equal(claims.get(0).payload.as_span()[0], UInt8(12))
    var old_token = claims.get(0).token.try_clone()
    _ = claims^
    assert_equal(
        offer(store, queue, second, second_payload, policy, 26, 26).kind(),
        QueueOfferOutcome.Duplicate,
    )
    assert_equal(
        offer(store, queue, second, conflict_payload, policy, 26, 26).kind(),
        QueueOfferOutcome.ConflictingId,
    )
    # Expired owner cannot settle, even before another worker replaces it.
    assert_equal(
        store.settle(
            old_token, QueueSettlementAction.acknowledge(UtcMillis(35))
        ),
        Store.StaleClaim,
    )
    var again = store.claim(
        queue,
        QueueClaimOptions(owner.try_clone(), UtcMillis(35), UtcMillis(45), 1),
        output,
    )
    assert_equal(again.get(0).attempt, UInt32(2))
    assert_equal(
        store.settle(
            old_token, QueueSettlementAction.acknowledge(UtcMillis(36))
        ),
        Store.StaleClaim,
    )
    _ = old_token^
    _ = again^
    # Exhausted expired claim becomes a dead letter; next ready item proceeds.
    var next = store.claim(
        queue,
        QueueClaimOptions(owner.try_clone(), UtcMillis(45), UtcMillis(55), 1),
        output,
    )
    assert_equal(next.get(0).payload.as_span()[0], UInt8(11))
    var token = next.get(0).token.try_clone()
    _ = next^
    var dead = store.dead_letters(queue, 0, 2, output)
    assert_equal(len(dead.records), 1)
    assert_equal(dead.records.get(0).state.kind(), QueueRecordState.DeadLetter)
    _ = dead^
    assert_equal(
        store.requeue(
            queue, second, UtcMillis(46), UtcMillis(70), reset_attempts=False
        ),
        Store.AttemptsExhausted,
    )
    assert_equal(
        store.requeue(
            queue, second, UtcMillis(46), UtcMillis(70), reset_attempts=True
        ),
        Store.Applied,
    )
    assert_equal(
        store.settle(
            token,
            QueueSettlementAction.retry(
                QueueRetry(UtcMillis(46), UtcMillis(50))
            ),
        ),
        Store.Applied,
    )
    _ = token^
    var early = store.claim(
        queue,
        QueueClaimOptions(owner.try_clone(), UtcMillis(49), UtcMillis(59), 2),
        output,
    )
    assert_equal(len(early), 0)
    _ = early^
    var last = store.claim(
        queue,
        QueueClaimOptions(owner.try_clone(), UtcMillis(50), UtcMillis(60), 1),
        output,
    )
    assert_equal(last.get(0).attempt, UInt32(2))
    assert_equal(
        store.settle(
            last.get(0).token, QueueSettlementAction.acknowledge(UtcMillis(51))
        ),
        Store.Applied,
    )
    _ = last^
    assert_equal(store.cleanup(queue, UtcMillis(60)), 0)
    assert_equal(
        offer(store, queue, first, first_payload, policy, 60, 60).kind(),
        QueueOfferOutcome.Duplicate,
    )
    assert_equal(store.cleanup(queue, UtcMillis(61)), 1)
    assert_equal(
        offer(store, queue, first, first_payload, policy, 62, 62)
        .sequence()
        .value(),
        UInt64(3),
    )
    var both = store.claim(
        queue,
        QueueClaimOptions(owner.try_clone(), UtcMillis(70), UtcMillis(80), 2),
        output,
    )
    assert_equal(len(both), 2)
    assert_equal(both.get(0).payload.as_span()[0], UInt8(11))
    assert_equal(both.get(1).payload.as_span()[0], UInt8(12))
    _ = both^
    assert_equal(output.usage().active, 0)
    var construction = PreparedMemory(4, 8192)
    var env = Env(PreparedMemory(8, 8192), store.try_clone())
    var program = queue_call[Lookup, Env, inspect, QueueError.memory](
        Lookup(queue.try_clone(), first.try_clone()), construction
    )
    var response = program.run(env, Policy())
    var snapshot: QueueResponse
    try:
        snapshot = response^.take()
    except:
        raise Error("R-selected queue inspection failed")
    assert_equal(snapshot.record.value().state.kind(), QueueRecordState.Claimed)
    assert_equal(snapshot.record.value().payload.as_span()[0], UInt8(11))
    _ = env^
    _ = program^
    _ = snapshot^
    assert_equal(construction.usage().active, 0)
    _ = store^
    _ = first^
    _ = second^
    _ = third^
    _ = owner^
    _ = queue^
    _ = first_payload^
    _ = second_payload^
    _ = conflict_payload^
    _ = namespace^
    assert_equal(key_memory.usage().active, 0)
    pool.close()
    _ = pool^
    assert_equal(backing.usage().active, 0)
    assert_equal(controls.usage().active, 0)
