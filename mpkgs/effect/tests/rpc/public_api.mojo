"""External-package RPC entrypoint with distinct caller and handler environments."""
from std.testing import assert_true, assert_equal
from std.sys import size_of
from effect import (
    Effect,
    EffectConstruction,
    Outcome,
    HasMemory,
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    Region,
    RegionKey,
    ByteBuffer,
    PreparedBytePool,
    PositiveWeight,
    SemaphoreMemory,
    PreparedCleanupPool,
    PreparedCleanupConfig,
    PreparedScopePool,
    PreparedScopeLimits,
    PreparedScopedExecution,
    RpcOperation,
    OperationId,
    RpcCallId,
    RpcVersion,
    RpcEnvelopePolicy,
    FramePolicy,
    RpcHandler,
    RpcUnaryServer,
    RpcServerError,
    SharedEnvironment,
    InProcessRpcChannel,
    RpcChannel,
    HasRpcChannel,
    RpcClient,
    RpcClientError,
    RpcMetadata,
    RpcEnvelopeKind,
    RpcWireError,
    PreparedRpcCapacity,
    PreparedRpcMemory,
    PreparedRpcClientError,
    RpcStreamSequence,
    RpcStreamItem,
    RpcProduced,
)
from effect.core.encoded import EncodedBytes
from effect.schema import BoxedPureCodec, JsonValue, ParseLimits, json_i64
from effect.memory.frames import RunFrames


@fieldwise_init
struct Inner(HasMemory):
    var memory_owner: PreparedMemory
    var calls: Int64

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner


comptime LocalChannel = InProcessRpcChannel[Int64, Int64, Int64, Inner]


@fieldwise_init
struct Outer(HasMemory, HasRpcChannel):
    comptime Channel = LocalChannel
    var memory_owner: PreparedMemory
    var channel: Self.Channel
    var marker: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner

    def rpc_channel(ref self) -> ref[self] Self.Channel:
        return self.channel


comptime Backend = RpcServerError[Int64]
comptime ClientError = RpcClientError[Int64, Backend]


def client_memory(error: MemoryError) -> ClientError:
    return .wire(RpcWireError.memory(error))


def inner_memory(error: MemoryError) -> Int64:
    return Int64(error.code)


def increment(value: Int64, mut environment: Inner) -> Outcome[Int64, Int64]:
    environment.calls += 1
    return .success(value + environment.calls)


@fieldwise_init
struct Increment(Movable, def(var Int64) -> Effect[Int64, Int64, Inner]):
    var memory_owner: PreparedMemory

    def __call__(self, var request: Int64) -> Effect[Int64, Int64, Inner]:
        var memory: PreparedMemory
        try:
            memory = self.memory_owner.try_clone()
        except error:
            return .refused(error^, inner_memory)
        return .leaf[Int64, increment, inner_memory](request, memory)


struct Names:
    pass


struct Instances:
    pass


def bytes(
    pool: PreparedBytePool, memory: PreparedMemory, text: StringSpan
) raises MemoryError -> EncodedBytes:
    var output = pool.checkout()
    output.extend(text.as_bytes())
    return EncodedBytes(output^.share(memory))


@fieldwise_init
struct Chunk(Movable):
    var value: Int64


@fieldwise_init
struct Terminal(Movable):
    var value: Int64


def main() raises:
    comptime assert Inner != Outer
    comptime assert conforms_to(LocalChannel, RpcChannel)
    comptime assert not conforms_to(Chunk, Copyable)
    comptime assert not conforms_to(Terminal, Copyable)
    var memory = PreparedMemory(2048, 65536)
    var region = Region[Names](RegionKey[Names](), 8, size_of[ByteBuffer]())
    var names = PreparedBytePool(region^, memory, memory, 128)
    var id: OperationId
    var name = bytes(names, memory, "public.echo")
    try:
        id = OperationId.from_bytes(name^)
    except error:
        raise Error("operation identity")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except error:
        raise Error("version")
    var frame: FramePolicy
    try:
        frame = FramePolicy(4096)
    except error:
        raise Error("frame policy")
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var policy = RpcEnvelopePolicy(frame^, limits)
    var scalar = json_i64(memory)
    var operation = RpcOperation[Int64, Int64, Int64].unary(
        id^,
        version,
        BoxedPureCodec[Int64, JsonValue].from_codec(scalar.try_clone(), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(scalar.try_clone(), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(scalar.try_clone(), memory),
        limits,
        memory,
    )
    var handler = RpcHandler[Int64, Int64, Int64, Inner].new(
        operation.try_clone(), Increment(memory.try_clone()), memory
    )
    var shared: SharedEnvironment[Inner]
    var inner = Inner(memory.try_clone(), 0)
    try:
        shared = SharedEnvironment[Inner].new(inner^, memory)
    except error:
        raise Error("shared handler environment")
    var server = RpcUnaryServer[Int64, Int64, Int64, Inner].new(
        handler^, policy.copy()
    )
    var channel = LocalChannel.new(server^, shared^)
    var outer = Outer(memory.try_clone(), channel^, 27)
    var maximum: PositiveWeight
    try:
        maximum = PositiveWeight(1)
    except error:
        raise Error("admission weight")
    var semaphore_plan = MemoryPlan(
        SemaphoreMemory.storage_bytes(1, 2)
        + PreparedMemory.storage_bytes(0, 0),
        backing=memory,
    )
    var layout = SemaphoreMemory.instance_layout()
    var instances = semaphore_plan.partition(
        Partition[Instances](1, layout.size(), layout.alignment())
    )
    var semaphores: SemaphoreMemory
    try:
        semaphores = SemaphoreMemory.prepare(
            instances^, memory, maximum, 2, memory
        )
    except error:
        raise Error("admission storage")
    var client: RpcClient[Int64, Int64, Int64, Backend]
    try:
        client = RpcClient[Int64, Int64, Int64, Backend].new(
            operation^, policy, maximum, semaphores
        )
    except error:
        raise Error("client")
    var plan = MemoryPlan(8 * 1024 * 1024)
    var cleanup_frames = PreparedMemory(256, 65536)
    var cleanup = PreparedCleanupConfig[ClientError].new(
        PreparedCleanupPool[ClientError].prepare(plan, 16, 16),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[ClientError].prepare(
        plan, 2, PreparedScopeLimits(4, 1), memory
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var execution = PreparedScopedExecution[ClientError].try_new(
        scopes, RunFrames(memory.try_clone(), cleanup_frames.try_clone())
    )
    var construction = EffectConstruction[ClientError, Outer](
        memory.try_clone(), client_memory
    )
    var call_names: Array[StaticString, 2] = ["first", "second"]
    for index in range(2):
        var encoded = bytes(names, memory, call_names[index])
        var call: RpcCallId
        try:
            call = RpcCallId.from_bytes(encoded^)
        except error:
            raise Error("call identity")
        var program = client.call[Outer](
            construction, execution, Int64(4), call^, RpcMetadata.empty(memory)
        )
        var result = program._unsafe_run_exit(outer)
        var value: Int64
        try:
            value = result^.take()
        except error:
            raise Error("public client/channel execution")
        assert_equal(value, Int64(5 + index))
    assert_equal(outer.marker, 27)
    # These public sum types keep admission, stream chunks and terminals distinct.
    var prepared = PreparedRpcClientError[Int64, Backend].memory(
        MemoryError(MemoryError.NoSlot)
    )
    assert_true(prepared.is_memory())
    var capacity = PreparedRpcCapacity(1, 128, 128)
    var exchange_plan = MemoryPlan(
        capacity.storage_bytes() + PreparedMemory.storage_bytes(0, 0),
        backing=memory,
    )
    var exchanges = PreparedRpcMemory.prepare(exchange_plan, capacity)
    var encoded = bytes(names, memory, "owned-exchange")
    var call: RpcCallId
    try:
        call = RpcCallId.from_bytes(encoded^)
    except error:
        raise Error("prepared call")
    var exchange = exchanges.try_admit(call^)
    assert_true(exchanges.matches_exchange(exchange.id(), exchange))
    var sequence: RpcStreamSequence
    try:
        sequence = RpcStreamSequence(1)
    except error:
        raise Error("sequence")
    var item = RpcStreamItem[Chunk, Terminal].chunk(sequence, Chunk(1))
    assert_true(item.is_chunk())
    var produced = RpcProduced[Chunk, Terminal].terminal(Terminal(2))
    assert_true(produced.is_terminal())
    assert_true(RpcEnvelopeKind.success().is_success())
