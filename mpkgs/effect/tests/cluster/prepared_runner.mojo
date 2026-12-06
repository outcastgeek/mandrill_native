"""Physical delivery concurrency and recovery-token frames precede native work."""
from std.testing import assert_equal, assert_true
from effect.cluster.prepared_runner import (
    PreparedClusterRunnerMemory,
    PreparedClusterClaimToken,
)
from effect.cluster.typed import (
    ClusterAddress,
    ClusterOwner,
    ClaimToken,
    OwnershipGeneration,
)
from effect.cluster.identity import (
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ClusterRequestId,
    ActivationId,
)
from effect.rpc.wire import _freeze
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.time.duration import UtcMillis


struct Domain(KeyDomain):
    comptime TAG = "prepared-runner"


def main() raises:
    actual_delivery()
    var controls = PreparedMemory(128, 65536)
    var total = PreparedClusterRunnerMemory.storage_bytes(
        2
    ) + PreparedMemory.storage_bytes(0, 0)
    var plan = MemoryPlan(total, backing=controls)
    var memory = PreparedClusterRunnerMemory.prepare(plan, 2, 1)
    var name = _freeze("entity".as_bytes(), controls)
    var kind: ClusterEntityType
    try:
        kind = ClusterEntityType.from_bytes(name^)
    except:
        raise Error("entity type")
    var namespace = KeyNamespace[Domain]("runner", controls)
    var key = StableKey[Domain].new(namespace, UInt64(1), controls)
    var other_key = StableKey[Domain].new(namespace, UInt64(2), controls)
    var address = ClusterAddress(
        kind.try_clone(),
        ClusterEntityId.from_stable(key.try_clone()),
        ClusterShardId.from_stable(key.try_clone()),
    )
    var other = ClusterAddress(
        kind^,
        ClusterEntityId.from_stable(other_key^),
        ClusterShardId.from_stable(key.try_clone()),
    )
    var first = memory.reserve(address)
    var refused = False
    try:
        _ = memory.reserve(address)
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    var second = memory.reserve(other)
    refused = False
    try:
        _ = memory.reserve(address)
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    _ = first^
    var reused = memory.reserve(address)
    var generation: OwnershipGeneration
    try:
        generation = OwnershipGeneration(UInt64(1))
    except:
        raise Error("generation")
    var request = ClusterRequestId.from_stable(key.try_clone())
    var token = ClaimToken(
        address.try_clone(),
        request.try_clone(),
        ClusterOwner(
            address.try_clone(), ActivationId.from_stable(key^), generation
        ),
        UInt64(1),
        UInt32(1),
        UtcMillis(100),
    )
    var slot = memory.diagnostics.reserve[ClaimToken]()
    var retained = PreparedClusterClaimToken(slot^.initialize(token^).share())
    var remaining = memory.diagnostics.reserve[ClaimToken]()
    refused = False
    try:
        _ = memory.diagnostics.reserve[ClaimToken]()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_true(retained.token().request.equals(request))
    _ = retained^
    var fresh = memory.diagnostics.reserve[ClaimToken]()
    assert_true(fresh._unsafe_index >= 0)
    assert_true(
        reused.active.value()
        .entries.value()
        .as_span()[reused.index]
        .value()
        .equals(address)
    )
    assert_true(
        second.active.value()
        .entries.value()
        .as_span()[second.index]
        .value()
        .equals(other)
    )
    assert_true(remaining._unsafe_index >= 0)


from effect.cluster.prepared_runner import (
    PreparedClusterExecutor,
    PreparedClusterDelivery,
    PreparedClusterRunRequest,
    PreparedClusterRunnerError,
    run_next_prepared,
)
from effect.cluster.memory_store import (
    MemoryClusterMessageStore,
    PreparedAcceptedRequest,
)
from effect.cluster.memory_store.snapshots import PreparedClusterStoreCapacity
from effect.cluster.activation_table import PreparedClusterActivationCapacity
from effect.cluster.types import ReplyKind, AcceptancePolicy, MessageDisposition
from effect.core.identity import _ErasedIdentity
from effect.core.encoded import EncodedBytes
from effect.core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from effect.core.computation import EffectConstruction
from effect.runtime.poll import PendingOperation, RunContext
from effect.time.schedule import Duration
from effect.memory.storage import HasMemory, SharedSlot


@fieldwise_init
struct Environment(HasMemory):
    var controls: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


@fieldwise_init
struct ExecutionError(Movable):
    var error: MemoryError


@fieldwise_init
struct ClockError(Movable):
    var code: Int


@fieldwise_init
struct NativeReply(PendingOperation):
    comptime A = Tuple[PreparedClusterDelivery, ReplyKind]
    comptime E = FailureReason[ExecutionError]
    var delivery: Optional[PreparedClusterDelivery]
    var reply: EncodedBytes

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self.delivery:
            return None
        var delivery = self.delivery.take()
        if context.interrupted():
            return Outcome[Self.A, Self.E].failure(.interrupted())
        try:
            delivery.append_reply(self.reply.as_span())
        except error:
            return Outcome[Self.A, Self.E].failure(
                .expected(ExecutionError(error^))
            )
        return Outcome[Self.A, Self.E].success((delivery^, ReplyKind.Success))

    def request_interrupt(mut self):
        pass

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


@fieldwise_init
struct Executor(PreparedClusterExecutor):
    comptime Reservation = EncodedBytes
    comptime Error = ExecutionError
    comptime Operation = NativeReply
    var reply: EncodedBytes

    def try_reserve(
        self, owner: ClusterOwner, reply_capacity: Int
    ) raises MemoryError -> EncodedBytes:
        if len(self.reply.as_span()) > reply_capacity:
            raise MemoryError(
                MemoryError.NoSlot, len(self.reply.as_span()), reply_capacity
            )
        return self.reply.try_clone()

    def execute(
        self,
        var reservation: EncodedBytes,
        var delivery: PreparedClusterDelivery,
    ) -> NativeReply:
        return NativeReply(
            Optional[PreparedClusterDelivery](value=delivery^), reservation^
        )


def runner_memory(
    error: MemoryError,
) -> PreparedClusterRunnerError[ExecutionError, ClockError]:
    return .memory(error)


def completed(var now: UtcMillis) -> Outcome[UtcMillis, ClockError]:
    return .success(now)


def actual_delivery() raises:
    comptime Store = MemoryClusterMessageStore[_ErasedIdentity, 2, 1, 2, 1]
    var controls = PreparedMemory(512, 65536)
    var plan = MemoryPlan(4 * 1024 * 1024)
    var capacity = PreparedClusterStoreCapacity(
        PreparedClusterActivationCapacity(1, 128),
        2,
        2,
        1,
        256,
        128,
        8,
        128,
        2,
        2,
    )
    var store = Store.prepare(plan, controls, capacity)
    var memory = PreparedClusterRunnerMemory.prepare(plan, 2, 1)
    var namespace = KeyNamespace[Domain]("actual", controls)
    var key = StableKey[Domain].new(namespace, UInt64(1), controls)
    var kind: ClusterEntityType
    var name = _freeze("actual".as_bytes(), controls)
    try:
        kind = ClusterEntityType.from_bytes(name^)
    except:
        raise Error("kind")
    var address = ClusterAddress(
        kind^,
        ClusterEntityId.from_stable(key.try_clone()),
        ClusterShardId.from_stable(key.try_clone()),
    )
    var request = ClusterRequestId.from_stable(key.try_clone())
    var activation = ActivationId.from_stable(key^)
    var raw_address = address.try_clone()._erase()
    var raw_request = _ErasedIdentity.from_stable[
        ClusterRequestId.RoleType, 24
    ](request.try_clone())
    var payload = store.reserve_prepared_payload()
    payload.extend("request".as_bytes())
    var policy: AcceptancePolicy
    try:
        policy = AcceptancePolicy(
            Duration.from_milliseconds(10),
            Duration.from_milliseconds(100),
            3,
            AcceptancePolicy.Reject,
        )
    except:
        raise Error("policy")
    var accepted = PreparedAcceptedRequest(
        raw_address.try_clone(), raw_request.try_clone(), None, 0, policy
    )
    try:
        _ = store.accept_prepared_now(accepted, payload^)
    except:
        raise Error("accept")
    var raw_activation = _ErasedIdentity.from_stable[ActivationId.RoleType, 26](
        activation^
    )
    var activated: type_of(
        store.base.activate_now(raw_address, raw_activation, 0, 30)
    )
    try:
        activated = store.base.activate_now(raw_address, raw_activation, 0, 30)
    except:
        raise Error("activate")
    var owner: ClusterOwner
    var raw_owner = activated.lease.owner.try_clone()
    try:
        owner = ClusterOwner._from_raw(raw_owner^)
    except:
        raise Error("owner")
    var native_owner = owner.try_clone()
    var response = store.reserve_prepared_payload()
    response.extend("reply".as_bytes())
    var executor = (
        controls.reserve[Executor]()
        .initialize(Executor(response^.into_encoded()))
        .share()
    )
    var construction = EffectConstruction[
        PreparedClusterRunnerError[ExecutionError, ClockError], Environment
    ](controls.try_clone(), runner_memory)
    var effect = ClusterRunner.run_next_prepared[
        Executor, ClockError, UtcMillis, Environment, 2, 1, 2, 1
    ](
        construction,
        store,
        memory,
        executor,
        PreparedClusterRunRequest(owner^, UtcMillis(1), UtcMillis(20)),
        UtcMillis(2),
        completed,
    )
    var env = Environment(controls.try_clone())
    var result = effect._unsafe_run_exit(env)
    var value: type_of(result^.take())
    try:
        value = result^.take()
    except:
        raise Error("runner")
    assert_true(value.__bool__())
    assert_true(value.value().request.equals(request))
    assert_true(value.value().completion.is_completed())
    var scope = SharedScope[RunnerError].prepare(controls, 2)
    var native = Effect[
        Optional[ClusterRunOutcome], RunnerError, Environment
    ].from_exit_future_with_context_with_storage(
        construction,
        NativeRunner(
            store.try_clone(),
            memory.try_clone(),
            executor.try_clone(),
            native_owner^,
            scope^,
        ),
    )
    var native_result = native._unsafe_run_exit(env)
    var empty: Optional[ClusterRunOutcome]
    try:
        empty = native_result^.take()
    except:
        raise Error("native runner")
    assert_true(not empty)
    assert_equal(
        store.base._state.value().messages[0].value().disposition,
        MessageDisposition.Completed,
    )


from std.builtin._coroutine import Coroutine
from effect.runtime.graph_future.factory import GraphFutureFactory
from effect.runtime.graph_future.context import GraphFutureContext
from effect.runtime.native_context import FutureContext
from effect.scope.shared import SharedScope
from effect.core.computation import Exit, Effect
from effect.cluster.runner import ClusterRunner, ClusterRunOutcome
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture

comptime RunnerError = PreparedClusterRunnerError[ExecutionError, ClockError]
comptime RunnerStore = MemoryClusterMessageStore[_ErasedIdentity, 2, 1, 2, 1]


@fieldwise_init
struct NativeRunner(GraphFutureFactory, UnsafeAuditedCapture):
    comptime Value = Exit[Optional[ClusterRunOutcome], RunnerError]
    comptime Environment = Environment
    comptime GraphError = RunnerError
    comptime GraphInvocation = GraphFutureContext[RunnerError, Environment]
    var store: RunnerStore
    var memory: PreparedClusterRunnerMemory
    var executor: SharedSlot[Executor]
    var owner: ClusterOwner
    var scope: SharedScope[RunnerError]

    @staticmethod
    def audit_capture():
        require_owned_capture[RunnerStore]()
        require_owned_capture[PreparedClusterRunnerMemory]()
        require_owned_capture[Executor]()
        require_owned_capture[ClusterOwner]()
        require_owned_capture[SharedScope[RunnerError]]()

    def graph_scope(self) raises MemoryError -> SharedScope[RunnerError]:
        return self.scope.try_clone()

    def prepare_graph(
        self, graph: Self.GraphInvocation
    ) raises MemoryError -> Self.GraphInvocation:
        return graph.try_clone()

    def make(
        ref self, ref env: Environment, mut native: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, env, native)._mlir_origin
    ]:
        raise MemoryError(MemoryError.UnsupportedRunContract)

    def make_graph(
        ref self, ref graph: Self.GraphInvocation, mut native: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, graph, native)._mlir_origin
    ]:
        return invoke_runner(self, graph, native)


__async def invoke_runner(
    ref factory: NativeRunner,
    ref graph: NativeRunner.GraphInvocation,
    mut native: FutureContext,
) -> NativeRunner.Value:
    var owner: ClusterOwner
    try:
        owner = factory.owner.try_clone()
    except error:
        return .failure(.expected(RunnerError.memory(error)))
    var bound = ClusterRunner.run_next_prepared_in[
        Executor, ClockError, UtcMillis, Environment, 2, 1, 2, 1
    ](
        graph,
        factory.store,
        factory.memory,
        factory.executor,
        PreparedClusterRunRequest(owner^, UtcMillis(3), UtcMillis(20)),
        UtcMillis(4),
        completed,
    )
    __await bound
    return bound.take_exit()
