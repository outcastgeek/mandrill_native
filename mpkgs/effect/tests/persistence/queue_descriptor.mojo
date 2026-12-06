"""Typed queue offer encodes each value and dispatches the existing provider."""
from std.atomic import Atomic
from std.sys import size_of
from std.testing import assert_equal
from effect.persistence.queue_descriptor import (
    PersistedQueue,
    PersistedQueueError,
    QueueScan,
    QueueRequeue,
    QueueRequeueAttempts,
    _freeze,
)
from effect.persistence.queue_types import (
    PersistedQueueName,
    QueueMessagePolicy,
    QueueOfferOutcome,
    QueueError,
    QueueOwner,
    QueueClaimOptions,
    QueueClaimLimit,
    QueueRetry,
    QueueSettlementAction,
    QueueDeadLetterReason,
)
from effect.persistence.queue_store import (
    HasPersistedQueueStore,
    DurablePersistedQueueStore,
)
from effect.persistence.queue_memory import MemoryPersistedQueueStore
from effect.persistence.queue_capacity import QueueStoreCapacity
from effect.schema.scalar import json_i64
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.json import JsonValue
from effect.encoding.schema_binary.types import BinaryIdentity, BinaryLimits
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    StableKey,
    OwnedKeySegments,
    KeySegment,
)
from effect.memory.storage import PreparedMemory, Region, RegionKey, SharedSlot
from effect.core.capture import UnsafeAuditedCapture
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.time.duration import UtcMillis
from effect.time.schedule import Duration


struct Domain(KeyDomain):
    comptime TAG = "typed-queue"


struct Bytes:
    pass


comptime Store = MemoryPersistedQueueStore[2]


@fieldwise_init
struct Environment(HasMemory, HasPersistedQueueStore):
    comptime QueueStore = MemoryPersistedQueueStore[]
    var memory_owner: PreparedMemory
    var store: Self.QueueStore

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner

    def persisted_queue_store(ref self) -> ref[self] Self.QueueStore:
        return self.store


@fieldwise_init
struct Payload(Movable, UnsafeAuditedCapture, def() -> Int64):
    var calls: SharedSlot[Atomic[Int]]

    @staticmethod
    def audit_capture():
        pass

    def __call__(self) -> Int64:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(1)
        return 7


def run[
    A: Movable & Deinitable
](
    program: Effect[
        A, PersistedQueueError[Environment.QueueStore.Error], Environment
    ],
    mut env: Environment,
) raises -> A:
    try:
        return program._unsafe_run_exit(env).take()
    except reason:
        raise Error("typed persisted queue offer failed")


def fixture(
    memory: PreparedMemory,
) raises -> Tuple[
    PersistedQueue[Int64, Domain], StableKey[Domain], SharedSlot[Atomic[Int]]
]:
    comptime assert not conforms_to(Store, DurablePersistedQueueStore)
    var name: PersistedQueueName
    try:
        name = PersistedQueueName.new("q", memory)
    except failure:
        _ = failure^
        raise Error("queue name")
    var scalar = json_i64(memory)
    var payload_codec = BoxedPureCodec[Int64, JsonValue].from_codec(
        scalar^, memory
    )
    var schema_name: Array[UInt8, 1] = [112]
    var identity: BinaryIdentity
    try:
        identity = BinaryIdentity.new(Span(schema_name).as_imm(), 1, memory)
    except error:
        raise Error("binary identity")
    var limits: BinaryLimits
    try:
        limits = BinaryLimits(4096, 32, 128, 128, 1024)
    except error:
        raise Error("binary limits")
    var policy: QueueMessagePolicy
    try:
        policy = QueueMessagePolicy(3, Duration.from_milliseconds(1000))
    except error:
        raise Error("queue policy")
    var queue = PersistedQueue[Int64, Domain].new(
        name^, payload_codec^, identity^, limits, policy, memory
    )
    var namespace_bytes: Array[UInt8, 1] = [110]
    var namespace = KeyNamespace[Domain](Span(namespace_bytes).as_imm(), memory)
    var id = StableKey[Domain].new(
        namespace, OwnedKeySegments[1]([KeySegment.unsigned(1)]), memory
    )
    var calls = memory.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    return queue^, id^, calls^


def main() raises:
    var memory = PreparedMemory(256, 32768)
    var queue, id, calls = fixture(memory)
    var construction = EffectConstruction[
        PersistedQueueError[Environment.QueueStore.Error], Environment
    ](
        memory.try_clone(),
        PersistedQueueError[Environment.QueueStore.Error].memory,
    )
    var offered = queue.offer[Environment, Payload](
        construction,
        id.try_clone(),
        Payload(calls.try_clone()),
        UtcMillis(0),
        UtcMillis(0),
    )
    var env = Environment(
        memory.try_clone(),
        Environment.QueueStore.new(QueueStoreCapacity.bounded(2), memory),
    )
    assert_equal(calls.value().load(), 0)
    var accepted = run(offered, env)
    assert_equal(accepted.kind(), QueueOfferOutcome.Accepted)
    var duplicate = run(offered, env)
    assert_equal(duplicate.kind(), QueueOfferOutcome.Duplicate)
    assert_equal(calls.value().load(), 2)

    var inspected = run(
        queue.inspect[Environment](construction, id.try_clone()), env
    )
    assert_equal(inspected.value().state.kind(), 1)
    var owner: QueueOwner
    try:
        owner = QueueOwner.new("worker", memory)
    except failure:
        _ = failure^
        raise Error("queue owner")
    definition_contracts(memory, owner)
    var claims = run(
        queue.claim[Environment](
            construction,
            QueueClaimOptions.new(
                owner.try_clone(),
                UtcMillis(1),
                UtcMillis(20),
                QueueClaimLimit(1),
            ),
        ),
        env,
    )
    var first_claim = claims.pop_front()
    var claim = first_claim.take()
    var decoded: type_of(queue).P
    var retained: type_of(claim)
    try:
        var value = queue.decode_claim(claim^, memory)
        retained, decoded = value^.into_parts()
    except failure:
        _ = failure^
        raise Error("typed queue claim decode failed")
    assert_equal(decoded, Int64(7))
    var terminal = run(
        queue.settle[Environment](
            construction,
            retained.token.try_clone(),
            QueueSettlementAction.dead_letter(
                UtcMillis(2),
                QueueDeadLetterReason.administrative(
                    _freeze("review".as_bytes(), memory)
                ),
            ),
        ),
        env,
    )
    assert_equal(terminal.is_applied(), True)
    var dead = run(
        queue.dead_letters[Environment](construction, QueueScan(None, 1)), env
    )
    assert_equal(len(dead), 1)
    assert_equal(
        dead.get(0).state.reason().kind(), QueueDeadLetterReason.Administrative
    )
    var detail = dead.get(0).state.reason().detail()
    assert_equal(detail.value()[0], UInt8(114))
    var requeued = run(
        queue.requeue[Environment](
            construction,
            id.try_clone(),
            QueueRequeue.new(
                UtcMillis(3), UtcMillis(3), QueueRequeueAttempts.reset()
            ),
        ),
        env,
    )
    assert_equal(requeued.is_requeued(), True)
    var reclaimed = run(
        queue.claim[Environment](
            construction,
            QueueClaimOptions.new(
                owner.try_clone(),
                UtcMillis(3),
                UtcMillis(20),
                QueueClaimLimit(1),
            ),
        ),
        env,
    )
    var finished = run(
        queue.settle[Environment](
            construction,
            reclaimed.get(0).token.try_clone(),
            QueueSettlementAction.acknowledge(UtcMillis(4)),
        ),
        env,
    )
    assert_equal(finished.is_applied(), True)
    assert_equal(
        run(queue.cleanup[Environment](construction, UtcMillis(1004)), env), 1
    )


def definition_contracts(memory: PreparedMemory, owner: QueueOwner) raises:
    var rejected = False
    try:
        _ = PersistedQueueName.new(" \t", memory)
    except error:
        try:
            rejected = error^.take_definition().is_empty_name()
        except physical:
            _ = physical^
    assert_equal(rejected, True)
    rejected = False
    try:
        _ = QueueOwner.new("", memory)
    except error:
        try:
            rejected = error^.take_definition().is_empty_owner()
        except physical:
            _ = physical^
    assert_equal(rejected, True)
    rejected = False
    var claimant = owner.try_clone()
    var limit = QueueClaimLimit(1)
    try:
        _ = QueueClaimOptions.new(claimant^, UtcMillis(1), UtcMillis(1), limit)
    except error:
        rejected = error.is_lease_not_after_claim()
    assert_equal(rejected, True)
    rejected = False
    try:
        _ = QueueRetry.new(UtcMillis(2), UtcMillis(1))
    except error:
        rejected = error.is_retry_before_settlement()
    assert_equal(rejected, True)
    _ = QueueRetry.new(UtcMillis(2), UtcMillis(2))
