"""A typed client, registered entity and native runner share one volatile store.

The source demonstrates both a successful quote and a typed business rejection.
Compilation does not execute this example.
"""
from max.gpu.host import DeviceContext
from std.sys import size_of
from effect.cluster import (
    ClusterClient,
    ClusterClientError,
    ClusterPoll,
    EntityDispatcher,
    EntityDispatchError,
    MemoryClusterMessageStore,
    PreparedClusterStoreCapacity,
    PreparedClusterStoreError,
    PreparedClusterActivationCapacity,
    HasClusterActivationStore,
    HasClusterMessageStore,
    HasClusterExecutor,
    ClusterRunner,
    ClusterRunnerError,
    ClusterRunOutcome,
    ClusterAddress,
    ClusterOwner,
    ClaimOptions,
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ClusterRequestId,
    ClusterObserverId,
    ActivationId,
    AcceptancePolicy,
)
from effect.cluster.activation import activate as activate_entity
from effect.rpc import (
    RpcOperation,
    RpcHandler,
    OperationId,
    RpcCallId,
    RpcVersion,
    RpcEnvelopePolicy,
)
from effect.encoding.frame import FramePolicy
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.core.encoded import EncodedBytes
from effect.core.computation import Effect, EffectConstruction, Exit
from effect.core.outcome import Outcome, FailureReason
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.schema.scalar import json_i64
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    RegionKey,
)
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXTaskProvider
from effect.runtime.shared_fork import HasTaskEnvironment
from effect.runtime.parallel import PositiveWidth
from effect.time.duration import (
    HasWallClock,
    TestWallClock,
    UtcMillis,
    TimeError,
    Duration,
)
from effect.cluster.types import ClusterError


struct Inventory(KeyDomain):
    comptime TAG = "example-inventory"


struct Controls:
    pass


struct Callbacks:
    pass


struct CleanupFrames:
    pass


struct Names:
    pass


@fieldwise_init
struct Application(
    HasClusterActivationStore,
    HasClusterExecutor,
    HasClusterMessageStore,
    HasMAXTaskProvider,
    HasTaskEnvironment,
    HasWallClock,
):
    comptime task_width = 1
    comptime Store = MemoryClusterMessageStore[4, 1]
    comptime ActivationStore = Self.Store.Base
    comptime Executor = EntityDispatcher[Self]
    comptime WallClockType = TestWallClock
    var frames: PreparedMemory
    var tasks: MAXCPUProvider[1]
    var store: Self.Store
    var dispatcher: Self.Executor
    var clock: Self.WallClockType

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def task_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.tasks

    def cluster_message_store(ref self) -> ref[self] Self.Store:
        return self.store

    def cluster_activation_store(ref self) -> ref[self] Self.ActivationStore:
        return self.store.base

    def cluster_executor(ref self) -> ref[self] Self.Executor:
        return self.dispatcher

    def wall_clock(ref self) -> ref[self] Self.WallClockType:
        return self.clock

    def task_environment(self) raises MemoryError -> Self:
        return Self(
            self.frames.try_clone(),
            self.tasks.try_clone(),
            self.store.try_clone(),
            self.dispatcher.try_clone(),
            self.clock.try_clone(),
        )


comptime ClientError = ClusterClientError[PreparedClusterStoreError]
comptime RunError = ClusterRunnerError[
    PreparedClusterStoreError, EntityDispatchError, TimeError
]


def client_capacity(error: MemoryError) -> ClientError:
    return .from_memory(error)


def runner_capacity(error: MemoryError) -> RunError:
    return .memory(error)


@fieldwise_init
struct Quote(Movable, def(var Int64) -> Effect[Int64, Int64, Application]):
    var controls: PreparedMemory

    def __call__(
        self, var quantity: Int64
    ) -> Effect[Int64, Int64, Application]:
        # The dispatcher invokes this factory only when the accepted request
        # executes. Physical refusal remains a full runtime reason, not a quote.
        var result: Exit[Int64, Int64]
        if quantity <= 0:
            result = .failure(FailureReason[Int64].expected(422))
        else:
            result = .success(quantity * 125)
        try:
            var controls = self.controls.try_clone()
            return Effect[
                Int64, Int64, Application
            ].from_exit_once_unclassified(result^, controls)
        except error:
            return .refused(error^)


def identifier(
    text: StringSpan, pool: PreparedBytePool, controls: PreparedMemory
) raises MemoryError -> EncodedBytes:
    var buffer = pool.checkout()
    buffer.extend(text.as_bytes())
    return EncodedBytes(buffer^.share(controls))


def main() raises:
    # All startup owners come from this one explicitly partitioned plan.
    var plan = MemoryPlan(384 * 1024 * 1024)
    var controls = (
        plan.partition(Partition[Controls](4096, 65536))
        .select(RegionKey[Controls]())
        .try_clone()
    )
    var callbacks = (
        plan.partition(Partition[Callbacks](512, 65536))
        .select(RegionKey[Callbacks]())
        .try_clone()
    )
    var cleanup_frames = (
        plan.partition(Partition[CleanupFrames](512, 65536))
        .select(RegionKey[CleanupFrames]())
        .try_clone()
    )
    var names = PreparedBytePool(
        plan.partition(Partition[Names](8, size_of[ByteBuffer]())),
        controls,
        controls,
        64,
    )
    var namespace: type_of(KeyNamespace[Inventory]("inventory", controls))
    try:
        namespace = KeyNamespace[Inventory]("inventory", controls)
    except:
        raise Error("identity namespace")
    var entity_key: type_of(
        StableKey[Inventory].new(namespace, UInt64(0), controls)
    )
    try:
        entity_key = StableKey[Inventory].new(namespace, UInt64(0), controls)
    except:
        raise Error("entity identity")
    var entity_type: ClusterEntityType
    var operation_id: OperationId
    var version: RpcVersion
    var entity_bytes = identifier("inventory", names, controls)
    var operation_bytes = identifier("inventory.quote", names, controls)
    try:
        entity_type = ClusterEntityType.from_bytes(entity_bytes^)
    except:
        raise Error("entity type")
    try:
        operation_id = OperationId.from_bytes(operation_bytes^)
    except:
        raise Error("operation identity")
    try:
        version = RpcVersion(1)
    except:
        raise Error("version")
    var address = ClusterAddress(
        entity_type.try_clone(),
        ClusterEntityId.from_stable(entity_key.try_clone()),
        ClusterShardId.from_stable(entity_key.try_clone()),
    )
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var policy: RpcEnvelopePolicy
    try:
        policy = RpcEnvelopePolicy(FramePolicy(8192), limits)
    except:
        raise Error("wire policy")
    var scalar = json_i64(controls)
    var operation = RpcOperation[Int64, Int64, Int64].unary(
        operation_id^,
        version,
        BoxedPureCodec[Int64, JsonValue].from_codec(
            scalar.try_clone(), controls
        ),
        BoxedPureCodec[Int64, JsonValue].from_codec(
            scalar.try_clone(), controls
        ),
        BoxedPureCodec[Int64, JsonValue].from_codec(
            scalar.try_clone(), controls
        ),
        limits,
        controls,
    )
    var handler = RpcHandler[Int64, Int64, Int64, Application].new(
        operation.try_clone(), Quote(controls.try_clone()), controls
    )
    var dispatch_construction = EffectConstruction[
        EntityDispatchError, Application
    ](controls.try_clone(), EntityDispatchError.memory)
    var registration = EntityDispatcher[Application].from_handler(
        policy, entity_type, handler, dispatch_construction
    )
    var dispatcher: EntityDispatcher[Application]
    try:
        dispatcher = registration^.take()
    except:
        raise Error("entity registration")
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var capacity = PreparedClusterStoreCapacity(
        PreparedClusterActivationCapacity(UInt(1), UInt(512)),
        4,
        4,
        4,
        512,
        256,
        16,
        8192,
        4,
        4,
    )
    var store = Application.Store.prepare(plan, controls, capacity)
    var app = Application(
        controls.try_clone(),
        MAXCPUProvider[1](contexts^, controls),
        store^,
        dispatcher^,
        TestWallClock(controls, UtcMillis(2)),
    )
    var activation_construction = EffectConstruction[ClusterError, Application](
        controls.try_clone(), ClusterError.from_memory
    )
    var activated = activate_entity[Application](
        activation_construction,
        address.try_clone(),
        ActivationId.from_stable(entity_key^),
        UtcMillis(0),
        UtcMillis(100),
    )._unsafe_run_exit(app)
    var owner: ClusterOwner
    try:
        owner = activated^.take().take_lease().take_owner()
    except:
        raise Error("activation")
    var runner_construction = EffectConstruction[RunError, Application](
        controls.try_clone(), runner_capacity
    )
    var cleanup = PreparedCleanupConfig[RunError].new(
        PreparedCleanupPool[RunError].prepare(plan, 16, 16),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[RunError].prepare(
        plan, 2, PreparedScopeLimits(4, 1), callbacks
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var execution = PreparedScopedExecution[RunError].try_new(
        scopes, RunFrames(controls.try_clone(), cleanup_frames.try_clone())
    )
    var client = ClusterClient[
        Int64, Int64, Int64, PreparedClusterStoreError
    ].new(operation^, policy.copy())
    var construction = EffectConstruction[ClientError, Application](
        controls.try_clone(), client_capacity
    )
    var acceptance: AcceptancePolicy
    try:
        acceptance = AcceptancePolicy(
            Duration.from_milliseconds(100),
            Duration.from_milliseconds(100),
            UInt32(3),
            AcceptancePolicy.Reject,
        )
    except:
        raise Error("acceptance policy")
    var width: PositiveWidth
    try:
        width = PositiveWidth(1)
    except:
        raise Error("runner width")
    for index in range(2):
        var key: type_of(
            StableKey[Inventory].new(namespace, UInt64(index + 1), controls)
        )
        try:
            key = StableKey[Inventory].new(
                namespace, UInt64(index + 1), controls
            )
        except:
            raise Error("request identity")
        var request = ClusterRequestId.from_stable(key.try_clone())
        var observer = ClusterObserverId.from_stable(key^)
        var call: RpcCallId
        var call_bytes = identifier(
            "quote-ok" if index == 0 else "quote-invalid", names, controls
        )
        try:
            call = RpcCallId.from_bytes(call_bytes^)
        except:
            raise Error("call identity")
        # Both values use the same submit, native runner and typed poll sites.
        var submitted = client.submit[Application](
            construction,
            address.try_clone(),
            request.try_clone(),
            Int64(3) if index == 0 else Int64(0),
            call.try_clone(),
            UtcMillis(0),
            acceptance,
        )._unsafe_run_exit(app)
        try:
            _ = submitted^.take()
        except:
            raise Error("acceptance")
        var run = ClusterRunner.run_once[Application](
            runner_construction,
            execution,
            ClaimOptions(owner.try_clone(), UtcMillis(1), UtcMillis(50), 1),
            width,
        )
        var settled = run._unsafe_run_exit(app)
        var outcomes: type_of(settled^.take())
        try:
            outcomes = settled^.take()
        except:
            raise Error("runner")
        if len(outcomes) != 1:
            raise Error("expected one completed claim")
        var completion = outcomes.pop_front()
        try:
            _ = completion.take().take()
        except:
            raise Error("claim settlement")
        var polled = client.poll[Application](
            construction, address.try_clone(), request^, observer^, call^
        )._unsafe_run_exit(app)
        var observed: ClusterPoll[Int64, Int64]
        try:
            observed = polled^.take()
        except:
            raise Error("poll")
        var business: Outcome[Int64, Int64]
        try:
            business = observed^.take_completed()
        except:
            raise Error("reply still pending")
        try:
            print("quote:", business^.take())
        except rejection:
            print("quantity rejected:", rejection)
