"""Enqueue uses the exact typed queue and rejects mismatched workflow identity."""
from queue_descriptor import fixture, Domain, Payload, Store
from effect.workflow.durable_queue import (
    DurableQueue,
    DurableRequiredQueue,
    DurableQueueError,
    DurableQueueWorkerError,
)
from effect.workflow.durable_deferred import DurableDeferred
from effect.workflow.typed import (
    PreparedWorkflowEngine,
    WorkflowHandle,
    register,
    start,
)
from effect.workflow.types import (
    HasWorkflowEngine,
    WorkflowError,
    DurableWorkflowEngine,
)
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowSignalId,
    WorkflowVersion,
    WorkflowDefinitionId,
)
from effect.persistence.queue_types import (
    QueueError,
    QueueOfferOutcome,
    QueueOwner,
    QueueClaimOptions,
    QueueClaim,
    QueueRecord,
    QueueRecordState,
    QueueDeadLetterReason,
)
from effect.persistence.queue_store import (
    HasPersistedQueueStore,
    DurablePersistedQueueStore,
)
from effect.core.computation import HasMemory, EffectConstruction, Effect
from effect.schema.scalar import json_i64
from effect.schema.context import ParseLimits
from effect.core.encoded import EncodedBytes
from effect.core.outcome import Outcome
from effect.workflow.execution import TypedWorkflowDefinition, WorkflowRunError
from effect.workflow.definition import WorkflowDefinition
from effect.workflow.durable import Durable
from effect.workflow.codec import immutable_bytes
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.memory.buffer import PreparedValues
from effect.persistence.queue_descriptor import (
    PersistedQueueError,
    _freeze,
    QueueSettlement,
    QueueScan,
    QueueRequeue,
    QueueRequeueAttempts,
    QueueRequeueOutcome,
)
from effect.data.primary_key import (
    KeyNamespace,
    StableKey,
    OwnedKeySegments,
    KeySegment,
)
from effect.time.duration import UtcMillis
from std.testing import assert_equal, assert_true

comptime Engine = PreparedWorkflowEngine[EncodedBytes, 2, 2, 2]
comptime ErrorType = DurableQueueError[QueueError, WorkflowError]


@fieldwise_init
struct Environment(HasMemory, HasPersistedQueueStore, HasWorkflowEngine):
    comptime QueueStore = Store
    comptime Engine = PreparedWorkflowEngine[EncodedBytes, 2, 2, 2]
    var frames: PreparedMemory
    var store: Store
    var engine: Self.Engine

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def persisted_queue_store(ref self) -> ref[self] Store:
        return self.store

    def workflow_engine(ref self) -> ref[self] Self.Engine:
        return self.engine


def main() raises:
    comptime assert not conforms_to(Store, DurablePersistedQueueStore)
    comptime assert not conforms_to(Engine, DurableWorkflowEngine)
    var memory = PreparedMemory(2048, 65536)
    var queue, id, calls = fixture(memory)
    var run = WorkflowRunId.from_stable(id.try_clone())
    var signal = WorkflowSignalId.from_stable(id.try_clone())
    var version: WorkflowVersion
    try:
        version = WorkflowVersion(UInt32(1))
    except error:
        raise Error("version")
    var deferred = DurableDeferred[Int64].from_codec(
        run^,
        signal^,
        version,
        json_i64(memory),
        ParseLimits(4096, 16, 256, 64, 16),
        memory,
    )
    var durable = DurableQueue[Int64, Domain].new(queue^)
    var selected = EffectConstruction[ErrorType, Environment](
        memory.try_clone(), ErrorType.memory
    )
    var env = Environment(
        memory.try_clone(),
        Store.prepare(memory),
        Engine.prepare(memory, 128, 4096, 8192),
    )
    var program = durable.enqueue[Environment, Int64, Payload](
        selected,
        id.try_clone(),
        Payload(calls.try_clone()),
        deferred,
        UtcMillis(0),
        UtcMillis(0),
    )
    assert_equal(calls.value().load(), 0)
    var result = program._unsafe_run_exit(env)
    var accepted = False
    try:
        accepted = result^.take().kind() == QueueOfferOutcome.Accepted
    except reason:
        _ = reason^
    assert_true(accepted)
    assert_equal(calls.value().load(), 1)
    maintenance(durable, id, selected, env)
    worker(durable, deferred, env)
    var namespace = KeyNamespace[Domain]("other", memory)
    var other = StableKey[Domain].new(
        namespace, OwnedKeySegments[1]([KeySegment.unsigned(9)]), memory
    )
    var mismatch = durable.enqueue[Environment, Int64, Payload](
        selected,
        other^,
        Payload(calls.try_clone()),
        deferred,
        UtcMillis(0),
        UtcMillis(0),
    )
    var rejected = mismatch._unsafe_run_exit(env)
    var mismatched = False
    try:
        _ = rejected^.take()
    except reason:
        try:
            mismatched = reason^.take_expected().is_run_identity_mismatch()
        except structural:
            _ = structural^
    assert_true(mismatched)
    assert_equal(calls.value().load(), 1)


comptime HandlerError = WorkflowRunError[WorkflowError, QueueError]


def handler_capacity(error: MemoryError) -> HandlerError:
    return .engine(WorkflowError.from_memory(error))


def preserve_handler(var error: HandlerError) -> HandlerError:
    return error^


def workflow_body(
    construction: EffectConstruction[QueueError, Environment], var value: Int64
) -> Durable[Outcome[Int64, Int64], QueueError, Environment]:
    return Durable[
        Outcome[Int64, Int64], QueueError, Environment
    ].from_result_once(
        construction,
        Outcome[Outcome[Int64, Int64], QueueError].success(
            Outcome[Int64, Int64].success(value + 1)
        ),
    )


comptime Executable = TypedWorkflowDefinition[
    Int64,
    Int64,
    Int64,
    QueueError,
    Environment,
    EffectConstruction[QueueError, Environment],
    workflow_body,
]


@fieldwise_init
struct Handler(
    Movable, def(var Int64) -> Effect[Int64, HandlerError, Environment]
):
    var executable: SharedSlot[Executable]
    var run: WorkflowRunId
    var memory: PreparedMemory

    def __call__(
        self, var value: Int64
    ) -> Effect[Int64, HandlerError, Environment]:
        var construction: EffectConstruction[HandlerError, Environment]
        var run: WorkflowRunId
        try:
            construction = EffectConstruction[HandlerError, Environment](
                self.memory.try_clone(), handler_capacity
            )
            run = self.run.try_clone()
        except error:
            return .refused(error^, handler_capacity)
        var executed = self.executable.value().run_mapped[
            HandlerError, preserve_handler
        ](run^, value, construction)
        try:
            return executed^.flat_map_with_storage[
                EffectConstruction[HandlerError, Environment],
                Int64,
                unwrap_completed,
            ](construction, construction.try_clone())
        except error:
            return .construction_refused(construction, error^)


def unwrap_completed(
    construction: EffectConstruction[HandlerError, Environment],
    var result: Executable.Result,
    mut env: Environment,
) -> Effect[Int64, HandlerError, Environment]:
    var outcome: Outcome[Int64, Int64]
    try:
        outcome = result^.take_completed()
    except suspended:
        return .fail_with_storage[NoneType, rejected_handler](
            construction, None
        )
    var value: Int64
    try:
        value = outcome^.take()
    except domain:
        return .fail_with_storage[NoneType, rejected_handler](
            construction, None
        )
    return .sync_with_storage[Int64, identity](construction, value)


def rejected_handler(unused: NoneType) -> HandlerError:
    return .body(QueueError(QueueError.InconsistentState))


def identity(value: Int64) -> Int64:
    return value


def handler_fixture(
    deferred: DurableDeferred[Int64], mut env: Environment
) raises -> Handler:
    var memory = env.memory().try_clone()
    var definition_id: WorkflowDefinitionId
    var name = immutable_bytes("queued-handler".as_bytes(), memory)
    try:
        definition_id = WorkflowDefinitionId.from_bytes(name^)
    except error:
        raise Error("definition id")
    var definition = WorkflowDefinition[Int64, Int64, Int64].from_codecs(
        definition_id.try_clone(),
        deferred.version,
        json_i64(memory),
        json_i64(memory),
        json_i64(memory),
        immutable_bytes("queue-handler-v1".as_bytes(), memory),
        ParseLimits(4096, 16, 256, 64, 16),
        memory,
    )
    var registration = register[Environment, WorkflowError.from_memory](
        definition.registration(), memory
    )
    try:
        _ = registration._unsafe_run_exit(env).take()
    except error:
        raise Error("register queue run")
    var handle = WorkflowHandle(
        deferred.run.try_clone(), definition_id^, deferred.version
    )
    var encoded: EncodedBytes
    try:
        encoded = definition.encode_input_bytes(Int64(0))
    except error:
        raise Error("encode initial queue run")
    var started = start[Environment, WorkflowError.from_memory](
        handle^, encoded^, memory
    )
    try:
        _ = started._unsafe_run_exit(env).take()
    except error:
        raise Error("start deferred run")
    var namespace = KeyNamespace[Domain]("handler-runs", memory)
    var run = WorkflowRunId.from_stable(
        StableKey[Domain].new(namespace, UInt64(2), memory)
    )
    var executable = Executable.new(
        definition^,
        EffectConstruction[QueueError, Environment](
            memory.try_clone(), QueueError.memory
        ),
        memory,
    )
    var owner = memory.reserve[Executable]().initialize(executable^).share()
    return Handler(owner^, run^, memory^)


def worker(
    durable: DurableQueue[Int64, Domain],
    deferred: DurableDeferred[Int64],
    mut env: Environment,
) raises:
    var memory = env.memory().try_clone()
    var selected = EffectConstruction[ErrorType, Environment](
        memory.try_clone(), ErrorType.memory
    )
    var handler = handler_fixture(deferred, env)
    var owner_bytes: Array[UInt8, 1] = [119]
    var owner: QueueOwner
    try:
        owner = QueueOwner(_freeze(Span(owner_bytes).as_imm(), memory))
    except error:
        raise Error("owner")
    var options: QueueClaimOptions
    try:
        options = QueueClaimOptions(owner^, UtcMillis(0), UtcMillis(100), 1)
    except error:
        raise Error("claim options")
    var program = durable.claim[Environment](selected, options^)
    var claims: PreparedValues[QueueClaim]
    try:
        claims = program._unsafe_run_exit(env).take()
    except reason:
        raise Error("claim")
    var first = claims.pop_front()
    assert_true(Bool(first))
    var token = first.value().token.try_clone()
    comptime WorkerError = DurableQueueWorkerError[
        QueueError, WorkflowError, HandlerError
    ]
    var construction = EffectConstruction[WorkerError, Environment](
        memory.try_clone(), WorkerError.memory
    )
    var handled = durable.handle_claim[
        Environment, Int64, HandlerError, Handler
    ](construction, first.take(), deferred, handler^, UtcMillis(1))
    var result = handled._unsafe_run_exit(env)
    var settlement: QueueSettlement
    try:
        settlement = result^.take()
    except reason:
        raise Error("worker")
    assert_true(settlement.is_applied())
    # Reusing a settled fence still inspects the result before reporting stale ownership.
    var acknowledged = durable.acknowledge_recorded[Environment, Int64](
        selected, token^, deferred, UtcMillis(2)
    )
    var replay = acknowledged._unsafe_run_exit(env)
    var stale = False
    try:
        _ = replay^.take()
    except reason:
        try:
            stale = reason^.take_expected().is_stale_claim()
        except structural:
            raise Error("acknowledge recorded structure")
    assert_true(stale)


def maintenance(
    queue: DurableQueue[Int64, Domain],
    id: StableKey[Domain],
    construction: EffectConstruction[ErrorType, Environment],
    mut env: Environment,
) raises:
    var checking = queue.inspect[Environment](construction, id.try_clone())
    var record: Optional[QueueRecord]
    try:
        record = checking._unsafe_run_exit(env).take()
    except:
        raise Error("inspect ready")
    assert_true(Bool(record))
    assert_equal(record.value().state.kind(), QueueRecordState.Ready)
    var owner: QueueOwner
    try:
        owner = QueueOwner(_freeze("maintenance".as_bytes(), env.memory()))
    except:
        raise Error("maintenance owner")
    var options: QueueClaimOptions
    try:
        options = QueueClaimOptions(owner^, UtcMillis(0), UtcMillis(100), 1)
    except:
        raise Error("maintenance options")
    var claiming = queue.claim[Environment](construction, options^)
    var claims: PreparedValues[QueueClaim]
    try:
        claims = claiming._unsafe_run_exit(env).take()
    except:
        raise Error("maintenance claim")
    var selected = claims.pop_front()
    var claim = selected.take()
    var dead = queue.dead_letter[Environment](
        construction,
        claim.token.try_clone(),
        UtcMillis(0),
        QueueDeadLetterReason.administrative(
            _freeze("administrative".as_bytes(), env.memory())
        ),
    )
    try:
        _ = dead._unsafe_run_exit(env).take()
    except:
        raise Error("dead letter")
    var scan: QueueScan
    try:
        scan = QueueScan(None, 1)
    except:
        raise Error("scan")
    var scanning = queue.dead_letters[Environment](construction, scan)
    var letters: PreparedValues[QueueRecord]
    try:
        letters = scanning._unsafe_run_exit(env).take()
    except:
        raise Error("dead letter scan")
    assert_equal(len(letters), 1)
    var request: QueueRequeue
    try:
        request = QueueRequeue(
            UtcMillis(0), UtcMillis(0), QueueRequeueAttempts.preserve()
        )
    except:
        raise Error("requeue request")
    var requeuing = queue.requeue[Environment](
        construction, id.try_clone(), request
    )
    var decision: QueueRequeueOutcome
    try:
        decision = requeuing._unsafe_run_exit(env).take()
    except:
        raise Error("requeue")
    assert_true(decision.is_requeued())
    var consumed = False
    try:
        _ = requeuing._unsafe_run_exit(env).take()
    except reason:
        var expected: ErrorType
        try:
            expected = reason^.take_expected()
        except:
            raise Error("requeue consumed structure")
        var queue_error: PersistedQueueError[QueueError]
        try:
            queue_error = expected^.take_queue()
        except:
            raise Error("requeue consumed error")
        consumed = queue_error.is_input_consumed()
    assert_true(consumed)
    try:
        letters = scanning._unsafe_run_exit(env).take()
    except:
        raise Error("repeat dead letter scan")
    assert_equal(len(letters), 0)
    try:
        record = checking._unsafe_run_exit(env).take()
    except:
        raise Error("repeat inspect")
    assert_true(Bool(record))
    assert_equal(record.value().state.kind(), QueueRecordState.Ready)


# This is only a generic provider contract. The local Store/Engine above do not
# satisfy these marker traits and are never presented as physically durable.
def required_methods[
    S: DurablePersistedQueueStore,
    W: DurableWorkflowEngine,
    R: HasMemory & HasPersistedQueueStore & HasWorkflowEngine,
](
    var queue: DurableQueue[Int64, Domain],
    var id: StableKey[Domain],
    scan: QueueScan,
    request: QueueRequeue,
    construction: EffectConstruction[
        DurableQueueError[R.QueueStore.Error, R.Engine.Error], R
    ],
) raises MemoryError -> Tuple[
    Effect[
        Optional[QueueRecord],
        DurableQueueError[R.QueueStore.Error, R.Engine.Error],
        R,
    ],
    Effect[
        PreparedValues[QueueRecord],
        DurableQueueError[R.QueueStore.Error, R.Engine.Error],
        R,
    ],
    Effect[
        QueueRequeueOutcome,
        DurableQueueError[R.QueueStore.Error, R.Engine.Error],
        R,
    ],
] where (
    R.QueueStore == S and R.Engine == W
):
    var strict = queue^.require_physical_durability[R]()
    return (
        strict.inspect(construction, id.try_clone()),
        strict.dead_letters(construction, scan),
        strict.requeue(construction, id^, request),
    )
