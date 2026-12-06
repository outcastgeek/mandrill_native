"""Named and inline typed entity declarations acquire only at activation."""
from std.testing import assert_equal
from effect.cluster.dsl import (
    entity,
    cluster,
    entity_resource_factory,
    singleton,
)
from effect.cluster.entity_dispatcher import EntityDispatchError
from effect.cluster.entity_definition import ClusterDefinition, ActivatedEntity
from effect.cluster.typed import ClusterAddress, ClusterOwner
from effect.cluster.identity import (
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ActivationId,
)
from effect.cluster.activation import activate
from effect.cluster.types import ClusterError
from effect.core.computation import Effect, EffectConstruction
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.data.primary_key import KeyNamespace, StableKey
from effect.rpc.definition import OperationId, RpcVersion
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.wire import RpcEnvelopePolicy, _freeze
from effect.encoding.frame import FramePolicy
from effect.schema.scalar import json_i64
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.scope.shared import SharedScope
from effect.core.outcome import PrimaryOutcome
from effect.runtime.poll import RunContext
from effect.time.duration import TestWallClock, UtcMillis
from entity_definition import (
    App,
    Env,
    ResourceError,
    PlanFactory,
    Handler,
    resource_memory,
    store_memory,
    activation_memory,
    ActivationError,
)
from singleton import (
    Environment as SingletonEnv,
    Body as SingletonBody,
    BodyError,
    ErrorType as SingletonError,
    capacity as singleton_capacity,
    body_capacity,
)


@fieldwise_init
struct Named(
    Movable, def(var SharedSlot[Int64], var Int64) -> Effect[Int64, Int64, Env]
):
    var frames: PreparedMemory

    def __call__(
        self, var state: SharedSlot[Int64], var request: Int64
    ) -> Effect[Int64, Int64, Env]:
        try:
            return Handler(state^, self.frames.try_clone())(request)
        except error:
            return .refused(error^, scalar_memory)


def scalar_memory(error: MemoryError) -> Int64:
    return Int64(error.code)


def operation(
    name: StringSpan, frames: PreparedMemory
) raises -> RpcOperation[Int64, Int64, Int64]:
    var bytes = _freeze(name.as_bytes(), frames)
    var id: OperationId
    try:
        id = OperationId.from_bytes(bytes^)
    except:
        raise Error("operation identity")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except:
        raise Error("version")
    var scalar: BoxedPureCodec[Int64, JsonValue]
    try:
        scalar = BoxedPureCodec[Int64, JsonValue].from_codec(
            json_i64(frames), frames
        )
    except:
        raise Error("codec")
    return RpcOperation[Int64, Int64, Int64].unary(
        id^,
        version,
        scalar.try_clone(),
        scalar.try_clone(),
        scalar.try_clone(),
        ParseLimits(4096, 16, 256, 64, 16),
        frames,
    )


def main() raises:
    var frames = PreparedMemory(2048, 65536)
    var namespace = KeyNamespace[App]("entity", frames)
    var key = StableKey[App].new(namespace, UInt64(1), frames)
    var bytes = _freeze("account".as_bytes(), frames)
    var kind: ClusterEntityType
    try:
        kind = ClusterEntityType.from_bytes(bytes^)
    except:
        raise Error("entity identity")
    var address = ClusterAddress(
        kind.try_clone(),
        ClusterEntityId.from_stable(key.try_clone()),
        ClusterShardId.from_stable(key.try_clone()),
    )
    var clock = TestWallClock(frames, UtcMillis(11))
    var env = Env(
        frames.try_clone(),
        Env.ActivationStore.prepare(frames, 4096, 4096),
        clock^,
        0,
        0,
    )
    var storage = EffectConstruction[ClusterError, Env](
        frames.try_clone(), store_memory
    )
    var acquired = activate[Env](
        storage,
        address^,
        ActivationId.from_stable(key^),
        UtcMillis(10),
        UtcMillis(20),
    )._unsafe_run_exit(env)
    var owner: ClusterOwner
    try:
        owner = acquired^.take().take_lease().take_owner()
    except:
        raise Error("owner")
    var resource_storage = EffectConstruction[ResourceError, Env](
        frames.try_clone(), resource_memory
    )
    var plan = entity_resource_factory(
        resource_storage, PlanFactory(resource_storage.try_clone())
    )
    var dispatch = EffectConstruction[EntityDispatchError, Env](
        frames.try_clone(), EntityDispatchError.memory
    )
    var handler_storage = EffectConstruction[Int64, Env](
        frames.try_clone(), scalar_memory
    )
    var declared = entity(kind^, plan^, dispatch)
    var named = declared^.handler(
        operation("account.named", frames),
        Named(frames.try_clone()),
        handler_storage,
    )
    var inline_frames = frames.try_clone()

    def inline(
        var state: SharedSlot[Int64], var request: Int64
    ) {var inline_frames^} -> Effect[Int64, Int64, Env]:
        try:
            return Handler(state^, inline_frames.try_clone())(request)
        except error:
            return .refused(error^, scalar_memory)

    var all_handlers = named^.handler(
        operation("account.inline", frames), inline^, handler_storage
    )
    var definition = all_handlers^.finish()
    var frame: FramePolicy
    try:
        frame = FramePolicy(8192)
    except:
        raise Error("frame policy")
    var policy = RpcEnvelopePolicy(frame^, ParseLimits(4096, 16, 256, 64, 16))
    var registrations = cluster[ResourceError, Env](policy, frames)
    var registered = registrations^.entity(definition^)
    var catalog: ClusterDefinition[ResourceError, Env]
    try:
        catalog = registered^.take().finish().take()
    except:
        raise Error("cluster declaration")
    assert_equal(env.acquired, 0)
    var scope = SharedScope[ResourceError].prepare(frames, 4)
    var selected = EffectConstruction[ActivationError, Env](
        frames.try_clone(), activation_memory
    )
    var program = catalog.activate[Env](selected, scope, owner)
    var result = program._unsafe_run_exit(env)
    var active: ActivatedEntity[Env]
    try:
        active = result^.take()
    except:
        raise Error("activate definition")
    assert_equal(env.acquired, 1)
    scope.begin_close(PrimaryOutcome[ResourceError].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass
    var singleton_env = SingletonEnv(
        frames.try_clone(),
        SingletonEnv.ActivationStore.prepare(frames, 4096, 4096),
        TestWallClock(frames, UtcMillis(10)),
    )
    var selected_singleton = singleton(owner.address.try_clone())
    var singleton_storage = EffectConstruction[SingletonError, SingletonEnv](
        frames.try_clone(), singleton_capacity
    )
    var body_storage = EffectConstruction[BodyError, SingletonEnv](
        frames.try_clone(), body_capacity
    )
    var singleton_program = singleton[
        Int, BodyError, SingletonEnv, SingletonBody
    ](
        selected_singleton,
        owner.activation.try_clone(),
        UtcMillis(20),
        SingletonBody(body_storage^),
        singleton_storage,
    )
    var singleton_outcome = singleton_program._unsafe_run_exit(singleton_env)
    var singleton_ok = False
    try:
        singleton_ok = singleton_outcome^.take().is_ran()
    except:
        raise Error("singleton DSL")
    assert_equal(singleton_ok, True)
