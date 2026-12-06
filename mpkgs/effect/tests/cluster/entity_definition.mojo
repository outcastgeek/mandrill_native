"""Register cold resources, fence publication, and execute through the live state."""
from std.testing import assert_equal, assert_true
from effect.cluster.entity_definition import (
    EntityActivationExecutor,
    EntityDefinition,
    ClusterDefinition,
    EntityDefinitionError,
    EntityActivationError,
    EntityInfallible,
    ActivatedEntity,
)
from effect.cluster.entity_resource import EntityResourcePlan
from effect.cluster.entity_dispatcher import (
    EntityDispatcher,
    EntityRegistrationError,
    EntityDispatchError,
)
from effect.cluster.activation import HasClusterActivationStore, activate
from effect.cluster.typed import (
    PreparedClusterStore,
    ClusterOwner,
    ClusterAddress,
)
from effect.cluster.identity import (
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ActivationId,
)
from effect.cluster.types import ClusterError, SavedReply
from effect.time.duration import (
    HasWallClock,
    TestWallClock,
    UtcMillis,
    TimeError,
)
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.typed_handler import RpcHandler
from effect.rpc.definition import OperationId, RpcVersion, RpcCallId
from effect.rpc.wire import (
    RpcEnvelopePolicy,
    encode_request,
    decode_envelope,
    _freeze,
)
from effect.encoding.frame import FramePolicy, complete_frames
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.scalar import json_i64
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.core.computation import Effect, EffectConstruction, HasMemory, Exit
from effect.core.outcome import Outcome, PrimaryOutcome
from effect.core.encoded import EncodedBytes
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.scope.shared import SharedScope
from effect.runtime.poll import RunContext


struct App(KeyDomain):
    comptime TAG = "definition"


@fieldwise_init
struct ResourceError(Movable):
    var code: Int


@fieldwise_init
struct Env(HasClusterActivationStore, HasMemory, HasWallClock):
    comptime ActivationStore = PreparedClusterStore[EncodedBytes, 2, 1]
    comptime WallClockType = TestWallClock
    var frames: PreparedMemory
    var store: Self.ActivationStore
    var clock: Self.WallClockType
    var acquired: Int
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def cluster_activation_store(ref self) -> ref[self] Self.ActivationStore:
        return self.store

    def wall_clock(ref self) -> ref[self] Self.WallClockType:
        return self.clock


comptime ActivationError = EntityActivationError[
    ResourceError, ClusterError, TimeError
]
comptime ExecuteError = EntityActivationError[
    EntityInfallible, ClusterError, TimeError
]


def resource_memory(error: MemoryError) -> ResourceError:
    return ResourceError(error.code)


def store_memory(error: MemoryError) -> ClusterError:
    return ClusterError.from_memory(error)


def activation_memory(error: MemoryError) -> ActivationError:
    return .dispatch(EntityDispatchError.memory(error))


def execute_memory(error: MemoryError) -> ExecuteError:
    return .dispatch(EntityDispatchError.memory(error))


def scalar_memory(error: MemoryError) -> Int64:
    return Int64(error.code)


def acquire(none: NoneType, mut env: Env) -> Outcome[Int64, ResourceError]:
    env.acquired += 1
    return .success(10)


@fieldwise_init
struct PlanFactory(
    Movable,
    def(
        SharedScope[ResourceError], ClusterOwner
    ) -> Effect[Int64, ResourceError, Env],
):
    var construction: EffectConstruction[ResourceError, Env]

    def __call__(
        self, scope: SharedScope[ResourceError], owner: ClusterOwner
    ) -> Effect[Int64, ResourceError, Env]:
        try:
            var frames = self.construction.memory().try_clone()
            return Effect[Int64, ResourceError, Env].leaf[
                NoneType, acquire, resource_memory
            ](None, frames)
        except error:
            return .construction_refused(self.construction, error^)


def call(
    input: Tuple[Int64, SharedSlot[Int64]], mut env: Env
) -> Outcome[Int64, Int64]:
    env.calls += 1
    return .success(input[0] + input[1].value())


@fieldwise_init
struct Handler(Movable, def(var Int64) -> Effect[Int64, Int64, Env]):
    var state: SharedSlot[Int64]
    var frames: PreparedMemory

    def __call__(self, var input: Int64) -> Effect[Int64, Int64, Env]:
        try:
            var frames = self.frames.try_clone()
            return Effect[Int64, Int64, Env].leaf[
                Tuple[Int64, SharedSlot[Int64]], call, scalar_memory
            ]((input, self.state.try_clone()), frames)
        except error:
            return .refused(error^, scalar_memory)


@fieldwise_init
struct Register(
    Movable,
    def(
        var SharedSlot[Int64], RpcEnvelopePolicy
    ) raises MemoryError -> Outcome[
        EntityDispatcher[Env], EntityRegistrationError
    ],
):
    var kind: ClusterEntityType
    var operation: RpcOperation[Int64, Int64, Int64]
    var construction: EffectConstruction[EntityDispatchError, Env]

    def __call__(
        self, var state: SharedSlot[Int64], policy: RpcEnvelopePolicy
    ) raises MemoryError -> Outcome[
        EntityDispatcher[Env], EntityRegistrationError
    ]:
        var dispatcher = EntityDispatcher[Env].new(policy, self.construction)
        var handler = RpcHandler[Int64, Int64, Int64, Env].new(
            self.operation.try_clone(),
            Handler(state^, self.construction.memory().try_clone()),
            self.construction.memory(),
        )
        var registered = dispatcher.register(self.kind, handler)
        try:
            _ = registered^.take()
        except error:
            return .failure(error^)
        return .success(dispatcher^)


def main() raises:
    var frames = PreparedMemory(2048, 65536)
    var namespace = KeyNamespace[App]("entity", frames)
    var key = StableKey[App].new(namespace, UInt64(1), frames)
    var bytes = _freeze("account".as_bytes(), frames)
    var kind: ClusterEntityType
    try:
        kind = ClusterEntityType.from_bytes(bytes^)
    except:
        raise Error("entity type")
    var address = ClusterAddress(
        kind.try_clone(),
        ClusterEntityId.from_stable(key.try_clone()),
        ClusterShardId.from_stable(key.try_clone()),
    )
    var token = ActivationId.from_stable(key^)
    var clock = TestWallClock(frames, UtcMillis(11))
    var env = Env(
        frames.try_clone(),
        Env.ActivationStore.prepare(frames, 4096, 4096),
        clock^,
        0,
        0,
    )
    var store = EffectConstruction[ClusterError, Env](
        frames.try_clone(), store_memory
    )
    var claimed = activate[Env](
        store, address.try_clone(), token^, UtcMillis(10), UtcMillis(20)
    )._unsafe_run_exit(env)
    var owner: ClusterOwner
    try:
        var outcome = claimed^.take()
        owner = outcome^.take_lease().take_owner()
    except:
        raise Error("activation lease")
    bytes = _freeze("account.add".as_bytes(), frames)
    var id: OperationId
    try:
        id = OperationId.from_bytes(bytes^)
    except:
        raise Error("operation")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except:
        raise Error("version")
    var frame: FramePolicy
    try:
        frame = FramePolicy(8192)
    except:
        raise Error("frame")
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var policy = RpcEnvelopePolicy(frame^, limits)
    var scalar = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(frames), frames
    )
    var operation = RpcOperation[Int64, Int64, Int64].unary(
        id^,
        version,
        scalar.try_clone(),
        scalar.try_clone(),
        scalar.try_clone(),
        limits,
        frames,
    )
    var selected = EffectConstruction[ResourceError, Env](
        frames.try_clone(), resource_memory
    )
    var plan = EntityResourcePlan[Int64, ResourceError, Env].new(
        PlanFactory(selected.try_clone()), selected
    )
    var dispatcher = EffectConstruction[EntityDispatchError, Env](
        frames.try_clone(), EntityDispatchError.memory
    )
    var definition = EntityDefinition[Int64, ResourceError, Env].new(
        kind.try_clone(),
        plan^,
        Register(
            kind.try_clone(), operation.try_clone(), dispatcher.try_clone()
        ),
        frames,
    )
    var catalog = ClusterDefinition[ResourceError, Env](policy, frames)
    var registered = catalog.register(definition^)
    assert_true(registered.is_success())
    assert_equal(env.acquired, 0)
    var finished = catalog^.finish()
    var ready: ClusterDefinition[ResourceError, Env]
    try:
        ready = finished^.take()
    except:
        raise Error("catalog finish")
    var scope = SharedScope[ResourceError].prepare(frames, 4)
    var construction = EffectConstruction[ActivationError, Env](
        frames.try_clone(), activation_memory
    )
    var active_program = ready.activate[Env](construction, scope, owner)
    assert_equal(env.acquired, 0)
    var activated = active_program._unsafe_run_exit(env)
    var active: ActivatedEntity[Env]
    try:
        active = activated^.take()
    except:
        raise Error("definition activation")
    assert_equal(env.acquired, 1)
    bytes = _freeze("call".as_bytes(), frames)
    var call_id: RpcCallId
    try:
        call_id = RpcCallId.from_bytes(bytes^)
    except:
        raise Error("call identity")
    var payload = scalar.encode_unconfigured(Int64(5))
    var request: EncodedBytes
    try:
        request = encode_request(
            operation.spec(), call_id, payload, policy, frames
        )
    except:
        raise Error("request")
    var executing = EffectConstruction[ExecuteError, Env](
        frames.try_clone(), execute_memory
    )
    var result = active.execute[Env](
        executing, address.try_clone(), request.try_clone()
    )._unsafe_run_exit(env)
    var reply: SavedReply[EncodedBytes]
    try:
        reply = result^.take()
    except:
        raise Error("active dispatch")
    var decoded = complete_frames(reply.payload.as_span(), policy.frame)
    var response: type_of(decode_envelope(decoded.payload, policy, frames))
    try:
        response = decode_envelope(decoded.payload, policy, frames)
    except:
        raise Error("reply envelope")
    assert_equal(scalar.decode_unconfigured(response.payload), Int64(15))
    assert_equal(env.calls, 1)
    env.clock.set(UtcMillis(20))
    var stale = active.execute[Env](
        executing, address^, request^
    )._unsafe_run_exit(env)
    var refused = False
    try:
        _ = stale^.take()
    except reason:
        try:
            refused = reason^.take_expected().kind() == 4
        except:
            raise Error("stale owner expected")
    assert_true(refused)
    assert_equal(env.calls, 1)
    scope.begin_close(PrimaryOutcome[ResourceError].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass
    owned_resource_case()


from std.atomic import Atomic
from entity_resource_open import (
    Inner,
    Live,
    Stats,
    Get,
    Put,
    Now,
    capacity as live_capacity,
)
from effect.cluster.entity_resource import EntityResource, EntityResourceError
from effect.cluster.executor import ClusterExecutor
from std.builtin.rebind import rebind_var
from effect.core.shared_environment import SharedEnvironment
from effect.scope.owner import ResourceValue
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.memory.storage import MemoryPlan

comptime PlanError = EntityResourceError[Int64, ClusterError]
comptime OwnedActivationError = EntityActivationError[
    PlanError, ClusterError, TimeError
]


@fieldwise_init
struct Host(HasClusterActivationStore, HasMemory, HasWallClock):
    comptime ActivationStore = Inner.ActivationStore
    comptime WallClockType = TestWallClock
    var frames: PreparedMemory
    var store: Self.ActivationStore
    var clock: Self.WallClockType

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def cluster_activation_store(ref self) -> ref[self] Self.ActivationStore:
        return self.store

    def wall_clock(ref self) -> ref[self] Self.WallClockType:
        return self.clock


def plan_capacity(error: MemoryError) -> PlanError:
    return .resource(Int64(error.code))


def owned_capacity(error: MemoryError) -> OwnedActivationError:
    return .dispatch(EntityDispatchError.memory(error))


@fieldwise_init
struct OwnedPlan(
    Movable,
    def(
        SharedScope[PlanError], ClusterOwner
    ) -> Effect[ResourceValue[Live], PlanError, Host],
):
    var resource: EntityResource[Live, Int64, Inner]
    var environment: SharedEnvironment[Inner]
    var source: EffectConstruction[Int64, Inner]
    var target: EffectConstruction[PlanError, Host]
    var cleanup: PreparedCleanupConfig[PlanError]

    def __call__(
        self, scope: SharedScope[PlanError], owner: ClusterOwner
    ) -> Effect[ResourceValue[Live], PlanError, Host]:
        try:
            return self.resource.open[Inner, Host, Now](
                self.target,
                self.cleanup,
                scope,
                owner,
                self.environment,
                Now(self.source.try_clone(), UtcMillis(11)),
            )
        except error:
            return .construction_refused(self.target, error^)


def live_value(live: Live) -> Bool:
    return live.stats.value().alive


def live_call(
    capture: Tuple[
        Int64, SharedSlot[ResourceValue[Live]], SharedSlot[Atomic[Int]]
    ],
    mut env: Inner,
) -> Exit[Int64, Int64]:
    var alive = capture[1].value().with_value(live_value)
    if not alive or not alive.value():
        return .failure(
            .defected(Defect.library(LibraryDefect.ResourceScopeEnded))
        )
    _ = capture[2]._unsafe_mut_pointer()[].fetch_add(1)
    return .success(capture[0] + 10)


from effect.core.outcome import Defect, LibraryDefect


@fieldwise_init
struct OwnedHandler(Movable, def(var Int64) -> Effect[Int64, Int64, Host]):
    var state: SharedSlot[ResourceValue[Live]]
    var environment: SharedEnvironment[Inner]
    var calls: SharedSlot[Atomic[Int]]
    var source: EffectConstruction[Int64, Inner]
    var target: EffectConstruction[Int64, Host]

    def __call__(self, var input: Int64) -> Effect[Int64, Int64, Host]:
        try:
            var capture = (
                input,
                self.state.try_clone(),
                self.calls.try_clone(),
            )
            var program = Effect[Int64, Int64, Inner].leaf_reason_with_storage[
                type_of(capture), live_call
            ](self.source, capture^)
            return self.environment.provide(program^, self.target)
        except error:
            return .construction_refused(self.target, error^)


@fieldwise_init
struct OwnedRegister(
    Movable,
    def(
        var SharedSlot[ResourceValue[Live]], RpcEnvelopePolicy
    ) raises MemoryError -> Outcome[
        EntityDispatcher[Host], EntityRegistrationError
    ],
):
    var kind: ClusterEntityType
    var operation: RpcOperation[Int64, Int64, Int64]
    var environment: SharedEnvironment[Inner]
    var calls: SharedSlot[Atomic[Int]]
    var source: EffectConstruction[Int64, Inner]
    var target: EffectConstruction[Int64, Host]
    var dispatch: EffectConstruction[EntityDispatchError, Host]

    def __call__(
        self,
        var state: SharedSlot[ResourceValue[Live]],
        policy: RpcEnvelopePolicy,
    ) raises MemoryError -> Outcome[
        EntityDispatcher[Host], EntityRegistrationError
    ]:
        var dispatcher = EntityDispatcher[Host].new(policy, self.dispatch)
        var callback = OwnedHandler(
            state^,
            self.environment.try_clone(),
            self.calls.try_clone(),
            self.source.try_clone(),
            self.target.try_clone(),
        )
        var handler = RpcHandler[Int64, Int64, Int64, Host].new(
            self.operation.try_clone(), callback^, self.dispatch.memory()
        )
        var registered = dispatcher.register(self.kind, handler)
        try:
            _ = registered^.take()
        except error:
            return .failure(error^)
        return .success(dispatcher^)


def owned_resource_case() raises:
    var frames = PreparedMemory(4096, 65536)
    var cleanup_frames = PreparedMemory(256, 65536)
    var metadata = MemoryPlan(16 * 1024 * 1024)
    var namespace = KeyNamespace[App]("live", frames)
    var key = StableKey[App].new(namespace, UInt64(2), frames)
    var bytes = _freeze("live.account".as_bytes(), frames)
    var kind: ClusterEntityType
    try:
        kind = ClusterEntityType.from_bytes(bytes^)
    except:
        raise Error("live entity type")
    var address = ClusterAddress(
        kind.try_clone(),
        ClusterEntityId.from_stable(key.try_clone()),
        ClusterShardId.from_stable(key.try_clone()),
    )
    var token = ActivationId.from_stable(key^)
    var inner = Inner(
        frames.try_clone(), Inner.ActivationStore.prepare(frames, 4096, 4096)
    )
    var selected = EffectConstruction[ClusterError, Inner](
        frames.try_clone(), store_memory
    )
    var claimed = activate[Inner](
        selected, address.try_clone(), token^, UtcMillis(10), UtcMillis(20)
    )._unsafe_run_exit(inner)
    var owner: ClusterOwner
    try:
        var outcome = claimed^.take()
        owner = outcome^.take_lease().take_owner()
    except:
        raise Error("live activation lease")
    var store = inner.store.try_clone()
    var environment: SharedEnvironment[Inner]
    try:
        environment = SharedEnvironment[Inner].new(inner^, frames)
    except:
        raise Error("live owned environment")
    var host = Host(
        frames.try_clone(), store^, TestWallClock(frames, UtcMillis(11))
    )
    var stats = frames.reserve[Stats]().initialize(Stats(False, 0, 0)).share()
    var calls = frames.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    var source = EffectConstruction[Int64, Inner](
        frames.try_clone(), live_capacity
    )
    var resource = EntityResource[Live, Int64, Inner].new(
        Get(source.try_clone(), stats.try_clone()),
        Put(source.try_clone()),
        source,
    )
    var target = EffectConstruction[PlanError, Host](
        frames.try_clone(), plan_capacity
    )
    var cleanup = PreparedCleanupConfig[PlanError].new(
        PreparedCleanupPool[PlanError].prepare(metadata, 16, 16),
        cleanup_frames.try_clone(),
    )
    var plan = EntityResourcePlan[ResourceValue[Live], PlanError, Host].new(
        OwnedPlan(
            resource^,
            environment.try_clone(),
            source.try_clone(),
            target.try_clone(),
            cleanup^,
        ),
        target,
    )
    var id: OperationId
    bytes = _freeze("live.add".as_bytes(), frames)
    try:
        id = OperationId.from_bytes(bytes^)
    except:
        raise Error("live operation")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except:
        raise Error("live version")
    var frame: FramePolicy
    try:
        frame = FramePolicy(8192)
    except:
        raise Error("live frame")
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var policy = RpcEnvelopePolicy(frame^, limits)
    var scalar = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(frames), frames
    )
    var operation = RpcOperation[Int64, Int64, Int64].unary(
        id^,
        version,
        scalar.try_clone(),
        scalar.try_clone(),
        scalar.try_clone(),
        limits,
        frames,
    )
    var business = EffectConstruction[Int64, Host](
        frames.try_clone(), scalar_memory
    )
    var dispatch = EffectConstruction[EntityDispatchError, Host](
        frames.try_clone(), EntityDispatchError.memory
    )
    var definition = EntityDefinition[ResourceValue[Live], PlanError, Host].new(
        kind.try_clone(),
        plan^,
        OwnedRegister(
            kind.try_clone(),
            operation.try_clone(),
            environment.try_clone(),
            calls.try_clone(),
            source.try_clone(),
            business^,
            dispatch^,
        ),
        frames,
    )
    var catalog = ClusterDefinition[PlanError, Host](policy, frames)
    var registered = catalog.register(definition^)
    assert_true(registered.is_success())
    assert_equal(stats.value().acquired, 0)
    var finished = catalog^.finish()
    var ready: ClusterDefinition[PlanError, Host]
    try:
        ready = finished^.take()
    except:
        raise Error("live catalog")
    var scope = SharedScope[PlanError].prepare(frames, 4)
    var construction = EffectConstruction[OwnedActivationError, Host](
        frames.try_clone(), owned_capacity
    )
    var activating = ready.activate[Host](
        construction, scope, owner
    )._unsafe_run_exit(host)
    var active: ActivatedEntity[Host]
    try:
        active = activating^.take()
    except:
        raise Error("live definition activation")
    assert_equal(stats.value().acquired, 1)
    assert_equal(stats.value().released, 0)
    assert_true(stats.value().alive)
    bytes = _freeze("live.call".as_bytes(), frames)
    var call_id: RpcCallId
    try:
        call_id = RpcCallId.from_bytes(bytes^)
    except:
        raise Error("live call")
    var payload = scalar.encode_unconfigured(Int64(5))
    var request: EncodedBytes
    try:
        request = encode_request(
            operation.spec(), call_id, payload, policy, frames
        )
    except:
        raise Error("live request")
    var executing = EffectConstruction[ExecuteError, Host](
        frames.try_clone(), execute_memory
    )
    var executor = active.executor[Host](executing)
    var result = execute_live(executor, address^, request^)._unsafe_run_exit(
        host
    )
    var reply: SavedReply[EncodedBytes]
    try:
        reply = result^.take()
    except:
        raise Error("owned resource handler")
    var framed = complete_frames(reply.payload.as_span(), policy.frame)
    var decoded: type_of(decode_envelope(framed.payload, policy, frames))
    try:
        decoded = decode_envelope(framed.payload, policy, frames)
    except:
        raise Error("owned handler reply")
    assert_equal(scalar.decode_unconfigured(decoded.payload), Int64(15))
    assert_equal(calls.value().load(), 1)
    assert_equal(stats.value().released, 0)
    scope.begin_close(PrimaryOutcome[PlanError].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass
    assert_equal(stats.value().released, 1)
    assert_true(not stats.value().alive)


def execute_live[
    X: ClusterExecutor
](
    executor: X, var address: ClusterAddress, var request: EncodedBytes
) -> Effect[SavedReply[EncodedBytes], ExecuteError, Host]:
    comptime assert (
        X.Environment == Host
        and X.Bytes == EncodedBytes
        and X.Error == ExecuteError
    ), (
        "activation executor preserves the original typed environment and"
        " failure channels"
    )
    return rebind_var[Effect[SavedReply[EncodedBytes], ExecuteError, Host]](
        executor.execute(address^, rebind_var[X.Bytes](request^))
    )
