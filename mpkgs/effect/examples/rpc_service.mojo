"""A cold typed RPC call to a retained, stateful in-process service.

Startup partitions one application MemoryPlan. The client and service use
separate environment types; SharedEnvironment owns and serializes the service.
"""
from effect.rpc.client import RpcClient, RpcClientError, HasRpcChannel
from effect.rpc.in_process import InProcessRpcChannel
from effect.rpc.server import RpcUnaryServer, RpcServerError
from effect.rpc.typed_handler import RpcHandler
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.definition import OperationId, RpcCallId, RpcVersion
from effect.rpc.wire import RpcEnvelopePolicy, RpcMetadata, RpcWireError
from effect.encoding.frame import FramePolicy
from effect.encoding.bytes import PreparedBytePool
from effect.encoding.bytes import ByteBuffer
from std.sys import size_of
from effect.core.encoded import EncodedBytes
from effect.core.shared_environment import SharedEnvironment
from effect.core.computation import Effect, EffectConstruction
from effect.core.outcome import Outcome
from effect.schema.scalar import json_i64
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    RegionKey,
)
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.concurrent.semaphore import SemaphoreMemory, PositiveWeight


@fieldwise_init
struct Service(HasMemory):
    var frames: PreparedMemory
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


comptime Channel = InProcessRpcChannel[Int64, Int64, Int64, Service]
comptime ServerError = RpcServerError[Int64]
comptime ClientError = RpcClientError[Int64, ServerError]


@fieldwise_init
struct Application(HasMemory, HasRpcChannel):
    comptime Channel = Channel
    var frames: PreparedMemory
    var channel: Self.Channel

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def rpc_channel(ref self) -> ref[self] Self.Channel:
        return self.channel


def service_capacity(error: MemoryError) -> Int64:
    return -Int64(error.code)


def client_capacity(error: MemoryError) -> ClientError:
    return .wire(RpcWireError.memory(error))


def quote(quantity: Int64, mut service: Service) -> Outcome[Int64, Int64]:
    service.calls += 1
    if quantity <= 0:
        return .failure(422)
    return .success(quantity * 125)


@fieldwise_init
struct Quote(Movable, def(var Int64) -> Effect[Int64, Int64, Service]):
    var controls: PreparedMemory

    def __call__(self, var quantity: Int64) -> Effect[Int64, Int64, Service]:
        try:
            var selected = self.controls.try_clone()
            return .leaf[Int64, quote, service_capacity](quantity, selected)
        except error:
            return .refused(error^, service_capacity)


struct Controls:
    pass


struct CleanupFrames:
    pass


struct Instances:
    pass


struct IdBytes:
    pass


def identifier(
    text: StringSpan, pool: PreparedBytePool, controls: PreparedMemory
) raises MemoryError -> EncodedBytes:
    var bytes = pool.checkout()
    bytes.extend(text.as_bytes())
    return EncodedBytes(bytes^.share(controls))


def main() raises:
    # Explicit startup capacities: 4096 general frames, two semaphore instances,
    # eight identifier buffers, and independent service/client cleanup ledgers.
    var plan = MemoryPlan(320 * 1024 * 1024)
    var region = plan.partition(Partition[Controls](4096, 65536))
    var controls = region.select(RegionKey[Controls]()).try_clone()
    var cleanup_frames = (
        plan.partition(Partition[CleanupFrames](128, 65536))
        .select(RegionKey[CleanupFrames]())
        .try_clone()
    )
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var policy: RpcEnvelopePolicy
    var maximum: PositiveWeight
    var version: RpcVersion
    try:
        policy = RpcEnvelopePolicy(FramePolicy(8192), limits)
    except:
        raise Error("invalid frame policy")
    try:
        maximum = PositiveWeight(1)
    except:
        raise Error("invalid permit count")
    try:
        version = RpcVersion(1)
    except:
        raise Error("invalid version")
    var id_pool = PreparedBytePool(
        plan.partition(Partition[IdBytes](8, size_of[ByteBuffer]())),
        controls,
        controls,
        64,
    )
    var operation_id: OperationId
    var operation_bytes = identifier("inventory.quote", id_pool, controls)
    try:
        operation_id = OperationId.from_bytes(operation_bytes^)
    except:
        raise Error("invalid operation identifier")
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
    var handler = RpcHandler[Int64, Int64, Int64, Service].new(
        operation.try_clone(), Quote(controls.try_clone()), controls
    )
    var server = RpcUnaryServer[Int64, Int64, Int64, Service].new(
        handler^, policy.copy()
    )
    var server_construction = EffectConstruction[ServerError, Service](
        controls.try_clone(), ServerError.memory
    )
    var server_cleanup = PreparedCleanupConfig[ServerError].new(
        PreparedCleanupPool[ServerError].prepare(plan, 16, 16),
        cleanup_frames.try_clone(),
    )
    var environment: SharedEnvironment[Service]
    try:
        environment = SharedEnvironment[Service].new(
            Service(controls.try_clone(), 0), controls
        )
    except:
        raise Error("service startup admission")
    var channel = Channel.new_with_storage(
        server^,
        environment^,
        server_construction,
        server_construction,
        server_cleanup,
    )
    var application = Application(controls.try_clone(), channel^)
    var semaphore_layout = SemaphoreMemory.instance_layout()
    var semaphores: SemaphoreMemory
    var client: RpcClient[Int64, Int64, Int64, ServerError]
    try:
        semaphores = SemaphoreMemory.prepare(
            plan.partition(
                Partition[Instances](
                    2, semaphore_layout.size(), semaphore_layout.alignment()
                )
            ),
            controls,
            maximum,
            4,
            controls,
        )
        client = RpcClient[Int64, Int64, Int64, ServerError].new(
            operation^, policy, maximum, semaphores
        )
    except:
        raise Error("client startup admission")
    var cleanup = PreparedCleanupConfig[ClientError].new(
        PreparedCleanupPool[ClientError].prepare(plan, 16, 16),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[ClientError].prepare(
        plan, 2, PreparedScopeLimits(4, 1), controls
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var execution = PreparedScopedExecution[ClientError].try_new(
        scopes, RunFrames(controls.try_clone(), cleanup_frames.try_clone())
    )
    var construction = EffectConstruction[ClientError, Application](
        controls.try_clone(), client_capacity
    )
    for index in range(2):
        var call: RpcCallId
        var call_bytes = identifier(
            "quote-ok" if index == 0 else "quote-invalid", id_pool, controls
        )
        try:
            call = RpcCallId.from_bytes(call_bytes^)
        except:
            raise Error("invalid call identifier")
        var metadata = RpcMetadata.empty(controls)
        metadata.insert("example", "inventory")
        # Building the recipe does not invoke the service. Evaluation below is
        # the explicit application boundary; compile-only checks never run it.
        var request = client.call[Application](
            construction,
            execution,
            Int64(3) if index == 0 else Int64(0),
            call^,
            metadata^,
        )
        var result = request._unsafe_run_exit(application)
        if index == 0:
            var price: Int64
            try:
                price = result^.take()
            except:
                raise Error("quote failed")
            print("price:", price)
        else:
            var rejected = False
            try:
                _ = result^.take()
            except reason:
                var domain: ClientError
                try:
                    domain = reason^.take_expected()
                except:
                    raise Error("non-domain failure")
                if domain.kind() != ClientError.Domain:
                    raise Error("unexpected client failure")
                rejected = True
                print("rejected quantity:", domain.domain_error())
            if not rejected:
                raise Error("expected invalid quantity")
