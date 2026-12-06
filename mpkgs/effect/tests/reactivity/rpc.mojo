"""Typed provider adapters preserve acknowledgement and local commit phases.

The provider here is an explicit cold application capability, not an RPC wire
implementation. Its mutable counters are caller-selected R services.
"""
from std.sys import size_of
from std.collections import Array
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    KeySegment,
    OwnedKeySegments,
    StableKey,
)
from std.testing import assert_equal, assert_true
from effect.reactivity.rpc.capability import (
    ReactiveRpcClient,
    ReactiveRpcMiddleware,
    RpcCallMemory,
)
from effect.reactivity.rpc.mutations import (
    RpcMutationAtom,
    RpcMiddlewareMutationAtom,
)
from effect.reactivity.rpc.mutation_memory import (
    RpcMutationMemory,
    RpcMiddlewareMutationMemory,
)
from effect.reactivity.rpc.errors import (
    RpcMutationError,
    RpcMiddlewareMutationError,
)
from effect.reactivity.invalidation import (
    InvalidationRegistry,
    InvalidationMemory,
    InvalidationKeys,
    InvalidationKey,
)
from effect.reactivity.prepared_invalidation import PreparedInvalidationCapacity
from effect.reactivity.invalidation import InvalidationError
from effect.rpc.definition import RpcCallId
from effect.core.encoded import EncodedBytes
from effect.core.computation import Effect, EffectConstruction, HasMemory, Exit
from effect.core.outcome import Outcome, FailureReason
from effect.memory.admission import BoundedExit, BoundedFailureReason
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    Region,
    RegionKey,
)
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.concurrent.queue import BoundedQueueCapacity
from effect.concurrent.pub_sub import PubSubOverflow, PubSubShutdown


@fieldwise_init
struct Value(Movable):
    var number: Int


@fieldwise_init
struct ClientError(Movable):
    var number: Int


@fieldwise_init
struct AfterError(Movable):
    var number: Int


@fieldwise_init
struct Metadata(Movable):
    var number: Int


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory
    var calls: Int
    var afters: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def client_capacity(error: MemoryError) -> ClientError:
    return ClientError(-error.code)


def after_capacity(error: MemoryError) -> AfterError:
    return AfterError(-error.code)


def other_after_capacity(error: MemoryError) -> AfterError:
    return AfterError(10000 + error.code)


def mutation_capacity(error: MemoryError) -> RpcMutationError[ClientError]:
    return .memory(error.copy())


def middleware_capacity(
    error: MemoryError,
) -> RpcMiddlewareMutationError[ClientError, AfterError]:
    return .memory(error.copy())


@fieldwise_init
struct ClientMemory(RpcCallMemory):
    var construction: EffectConstruction[ClientError, Environment]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.construction.try_clone())


@fieldwise_init
struct Request(Movable):
    var value: Value
    var call: RpcCallId
    var metadata: Metadata

    def into_parts(deinit self) -> Tuple[Value, RpcCallId, Metadata]:
        return self.value^, self.call^, self.metadata^


def reply(
    var request: Request, mut env: Environment
) -> BoundedExit[Value, ClientError, 0]:
    env.calls += 1
    var value, call, metadata = request^.into_parts()
    _ = call^
    _ = metadata^
    if value.number < 0:
        return .failure(.expected(ClientError(value.number)))
    return .success(value^)


def transformed(
    var value: Value, mut env: Environment
) -> BoundedExit[Value, AfterError, 0]:
    env.afters += 1
    if value.number == 17:
        return .failure(.expected(AfterError(17)))
    return .success(Value(value.number + 1))


def unknown_after(
    var value: Value, mut env: Environment
) -> Exit[Value, AfterError]:
    return .success(value^)


def consumed_after() -> AfterError:
    return AfterError(-1)


@fieldwise_init
struct After(Movable, def(var Value) -> Effect[Value, AfterError, Environment]):
    var construction: EffectConstruction[AfterError, Environment]

    def __call__(
        self, var value: Value
    ) -> Effect[Value, AfterError, Environment]:
        if value.number == 29:
            return Effect[
                Value, AfterError, Environment
            ].once_reason_with_storage[Value, unknown_after, consumed_after](
                self.construction, value^
            )
        return Effect[
            Value, AfterError, Environment
        ].leaf_once_bounded_with_storage[Value, 0, transformed](
            self.construction, value^
        )


@fieldwise_init
struct Client(ReactiveRpcMiddleware):
    comptime Request = Value
    comptime Response = Value
    comptime ClientError = ClientError
    comptime Environment = Environment
    comptime Metadata = Metadata
    comptime Memory = ClientMemory
    comptime Raw = Value
    comptime AfterError = AfterError
    comptime After = After
    var after: Self.After

    def try_clone(self) raises MemoryError -> Self:
        return Self(Self.After(self.after.construction.try_clone()))

    def call(
        self,
        memory: Self.Memory,
        var request: Value,
        var call: RpcCallId,
        var metadata: Self.Metadata,
    ) -> Effect[Value, Self.ClientError, Self.Environment]:
        var raw = self.call_raw_with_storage(memory, request^, call^, metadata^)
        try:
            var retained = self.after_handler()
            return raw^.flat_map_with_storage[
                After, Value, complete_reply, child_cleanup_bound=0
            ](memory.construction, retained^)
        except error:
            return .construction_refused(memory.construction, error^)

    def call_raw_with_storage(
        self,
        memory: Self.Memory,
        var request: Value,
        var call: RpcCallId,
        var metadata: Self.Metadata,
    ) -> Effect[Value, Self.ClientError, Self.Environment]:
        return Effect[
            Value, Self.ClientError, Self.Environment
        ].leaf_once_bounded_with_storage[Request, 0, reply](
            memory.construction, Request(request^, call^, metadata^)
        )

    def after_handler(self) raises MemoryError -> Self.After:
        return Self.After(self.after.construction.try_clone())


def map_after_to_client(unused: NoneType, var error: AfterError) -> ClientError:
    return ClientError(error.number)


def complete_reply(
    after: After, var value: Value, mut env: Environment
) -> Effect[Value, ClientError, Environment]:
    var result = after(value^)
    var construction: EffectConstruction[ClientError, Environment]
    try:
        construction = EffectConstruction[ClientError, Environment](
            after.construction.memory().try_clone(), client_capacity
        )
    except error:
        return .refused(error^, client_capacity)
    if result._unsafe_cleanup_bound != 0:
        return .construction_refused(
            construction, MemoryError(MemoryError.UnsupportedRunContract)
        )
    return result^.map_error_with_storage[
        NoneType, ClientError, map_after_to_client, 0
    ](construction, None)


struct IdBytes:
    pass


def call_id(pool: PreparedBytePool, memory: PreparedMemory) raises -> RpcCallId:
    var bytes = pool.checkout()
    bytes.extend("call".as_bytes())
    var encoded = EncodedBytes(bytes^.share(memory))
    try:
        return RpcCallId.from_bytes(encoded^)
    except:
        raise Error("invalid fixture call identity")


def value_of[
    E: Movable & Deinitable
](var outcome: Exit[Value, E]) raises -> Int:
    try:
        return outcome^.take().number
    except:
        raise Error("expected successful mutation")


def expected[E: Movable & Deinitable](var reason: FailureReason[E]) raises -> E:
    try:
        return reason^.take_expected()
    except:
        raise Error("expected domain failure")


def client_number(var error: RpcMutationError[ClientError]) raises -> Int:
    try:
        return error^.take_client().number
    except:
        raise Error("expected client failure")


def after_number(
    var error: RpcMiddlewareMutationError[ClientError, AfterError]
) raises -> Int:
    try:
        return error^.take_after().number
    except:
        raise Error("expected committed middleware failure")


struct App(KeyDomain):
    comptime TAG = "rpc-mutation"


def affected_key(memory: PreparedMemory) raises -> InvalidationKey:
    var text: Array[UInt8, 2] = [110, 115]
    var namespace = KeyNamespace[App](Span(text).as_imm(), memory)
    var segments = OwnedKeySegments[1]([KeySegment.unsigned(UInt64(1))])
    return InvalidationKey.from_stable(
        StableKey[App].new(namespace, segments, memory)
    )


def invalidation_code(var error: RpcMutationError[ClientError]) raises -> Int:
    try:
        return error^.take_invalidation().code()
    except:
        raise Error("expected committed invalidation failure")


def mutations() raises:
    var memory = PreparedMemory(2048, 65536)
    var plan = MemoryPlan(32 * 1024 * 1024)
    var buffers = PreparedBytePool(
        Region[IdBytes](RegionKey[IdBytes](), 16, size_of[ByteBuffer]()),
        PreparedMemory(16, 128),
        memory,
        128,
    )
    var registry_memory = InvalidationMemory(
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        PreparedInvalidationCapacity(16, 8, 128),
        BoundedQueueCapacity(8),
        PubSubOverflow.drop_newest,
    )
    var registry = InvalidationRegistry.new_with_memory(registry_memory)
    var keys = Span[mut=False, InvalidationKey, ImmStaticOrigin]()
    var affected = InvalidationKeys.prepare(keys, memory, 8, 128)
    var client_memory = ClientMemory(
        EffectConstruction[ClientError, Environment](
            memory.try_clone(), client_capacity
        )
    )
    var after_construction = EffectConstruction[AfterError, Environment](
        memory.try_clone(), after_capacity
    )
    var client = Client(After(after_construction.try_clone()))
    var cleanup = PreparedCleanupConfig[RpcMutationError[ClientError]].new(
        PreparedCleanupPool[RpcMutationError[ClientError]].prepare(plan, 8, 4),
        memory.try_clone(),
    )
    var construction = EffectConstruction[
        RpcMutationError[ClientError], Environment
    ](memory.try_clone(), mutation_capacity)
    var selected = RpcMutationMemory[Client].try_new(
        construction, cleanup, client_memory
    )
    var atom = RpcMutationAtom[Client].new_with_memory(
        client.try_clone(), registry.try_clone(), affected.try_clone()
    )
    var env = Environment(memory.try_clone(), 0, 0)
    var program = atom.execute(
        selected, Value(11), call_id(buffers, memory), Metadata(1)
    )
    assert_equal(env.calls, 0)
    assert_equal(value_of(program._unsafe_run_exit(env)), 12)
    assert_equal(env.calls, 1)
    var middleware_cleanup = PreparedCleanupConfig[
        RpcMiddlewareMutationError[ClientError, AfterError]
    ].new(
        PreparedCleanupPool[
            RpcMiddlewareMutationError[ClientError, AfterError]
        ].prepare(plan, 8, 4),
        memory.try_clone(),
    )
    var middleware_construction = EffectConstruction[
        RpcMiddlewareMutationError[ClientError, AfterError], Environment
    ](memory.try_clone(), middleware_capacity)
    var chosen: def(MemoryError) thin -> AfterError = after_capacity
    if env.calls > 0:
        chosen = other_after_capacity
    var after_policy = EffectConstruction[AfterError, Environment](
        memory.try_clone(), chosen
    )
    var middleware_memory = RpcMiddlewareMutationMemory[Client].try_new(
        middleware_construction, middleware_cleanup, client_memory, after_policy
    )
    var middleware = RpcMiddlewareMutationAtom[Client].new_with_memory(
        client.try_clone(), registry.try_clone(), affected.try_clone()
    )
    var transformed = middleware.execute(
        middleware_memory, Value(13), call_id(buffers, memory), Metadata(2)
    )
    assert_equal(value_of(transformed._unsafe_run_exit(env)), 14)
    assert_equal(env.afters, 2)
    var failed_client = atom.execute(
        selected, Value(-9), call_id(buffers, memory), Metadata(7)
    )
    var client_kind = -1
    try:
        _ = failed_client._unsafe_run_exit(env).take()
    except reason:
        var error = expected(reason^)
        client_kind = error.kind()
        assert_equal(client_number(error^), -9)
    assert_equal(client_kind, 1)
    assert_equal(env.afters, 2)
    var failed_after = middleware.execute(
        middleware_memory, Value(17), call_id(buffers, memory), Metadata(8)
    )
    var after_kind = -1
    try:
        _ = failed_after._unsafe_run_exit(env).take()
    except reason:
        var error = expected(reason^)
        after_kind = error.kind()
        assert_equal(after_number(error^), 17)
    assert_equal(after_kind, 2)
    var late = middleware.execute(
        middleware_memory, Value(29), call_id(buffers, memory), Metadata(11)
    )
    var late_number = -1
    try:
        _ = late._unsafe_run_exit(env).take()
    except reason:
        late_number = after_number(expected(reason^))
    assert_equal(late_number, 10000 + MemoryError.UnsupportedRunContract)
    var used = middleware.execute(
        middleware_memory, Value(19), call_id(buffers, memory), Metadata(9)
    )
    var alias = used.try_clone_shared()
    assert_equal(value_of(used._unsafe_run_exit(env)), 20)
    var consumed = -1
    try:
        _ = alias._unsafe_run_exit(env).take()
    except reason:
        consumed = expected(reason^).kind()
    assert_equal(consumed, 4)
    # A real closed registry rejects publication after a successful typed reply.
    var one: Array[InvalidationKey, 1] = [affected_key(memory)]
    var nonempty = InvalidationKeys.prepare(Span(one).as_imm(), memory, 8, 128)
    var committed = RpcMutationAtom[Client].new_with_memory(
        client^, registry.try_clone(), nonempty^
    )
    _ = registry.shutdown_now(PubSubShutdown.discard)
    var before_calls = env.calls
    var rejected = committed.execute(
        selected, Value(23), call_id(buffers, memory), Metadata(10)
    )
    var committed_kind = -1
    try:
        _ = rejected._unsafe_run_exit(env).take()
    except reason:
        var error = expected(reason^)
        committed_kind = error.kind()
        assert_equal(invalidation_code(error^), InvalidationError.PubSub)
    assert_equal(env.calls, before_calls + 1)
    assert_equal(committed_kind, 2)


def main() raises:
    mutations()
    queries()


@fieldwise_init
struct RequestFactory(Movable, def() -> Value):
    var number: Int

    def __call__(self) -> Value:
        return Value(self.number)


@fieldwise_init
struct MetadataFactory(Movable, def() -> Metadata):
    var number: Int

    def __call__(self) -> Metadata:
        return Metadata(self.number)


@fieldwise_init
struct CallFactory(Movable, def() raises MemoryError -> RpcCallId):
    var call: RpcCallId

    def __call__(self) raises MemoryError -> RpcCallId:
        return self.call.try_clone()


@fieldwise_init
struct RefusedRequest(Movable, def() raises MemoryError -> Value):
    def __call__(self) raises MemoryError -> Value:
        raise MemoryError(MemoryError.BackingAllocationFailed)


def queries() raises:
    from effect.reactivity.rpc.queries import (
        RpcQueryAtom,
        RpcMiddlewareQueryAtom,
        RpcMiddlewareQueryRequest,
    )
    from effect.reactivity.rpc.memory import RpcQueryMemory
    from effect.reactivity.rpc.evaluator import _Evaluate
    from effect.reactivity.query import (
        ReactiveQueryMemory,
        ReactiveQueryMemoryCapacity,
        ReactiveQueryError,
    )
    from effect.memory.frames import RunFrames
    from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
    from effect.scope.execution import PreparedScopedExecution

    var memory = PreparedMemory(2048, 65536)
    var plan = MemoryPlan(64 * 1024 * 1024)
    var buffers = PreparedBytePool(
        Region[IdBytes](RegionKey[IdBytes](), 16, size_of[ByteBuffer]()),
        PreparedMemory(16, 128),
        memory,
        128,
    )
    var cleanup = PreparedCleanupConfig[ReactiveQueryError].new(
        PreparedCleanupPool[ReactiveQueryError].prepare(plan, 16, 4),
        PreparedMemory(
            32, PreparedCleanupPool[ReactiveQueryError].frame_layout().size()
        ),
    )
    var scopes = PreparedScopePool[ReactiveQueryError].prepare(
        plan, 4, PreparedScopeLimits(8, 0), memory
    )
    scopes = scopes^.with_cleanup(cleanup.try_clone())
    var execution = PreparedScopedExecution[ReactiveQueryError].try_new(
        scopes,
        RunFrames(PreparedMemory(512, 32768), PreparedMemory(512, 32768)),
    )
    var layout = RpcQueryMemory[Client].evaluator_layout[
        RequestFactory, CallFactory, MetadataFactory
    ]()
    var query_memory = ReactiveQueryMemory[Value, ClientError].prepare(
        plan,
        ReactiveQueryMemoryCapacity(4, 4, 4, 8, 16, 8, 2, layout),
        memory,
        cleanup,
        execution,
    )
    var construction = EffectConstruction[ClientError, Environment](
        memory.try_clone(), client_capacity
    )
    var client_memory = ClientMemory(construction.try_clone())
    var selected = RpcQueryMemory[Client].try_new(
        query_memory, client_memory, construction
    )
    var client = Client(
        After(
            EffectConstruction[AfterError, Environment](
                memory.try_clone(), after_capacity
            )
        )
    )
    var registry = InvalidationRegistry.new(
        BoundedQueueCapacity(4), PubSubOverflow.drop_newest, memory
    )
    var keys = Span[mut=False, InvalidationKey, ImmStaticOrigin]()
    var query = RpcQueryAtom[Client].new(
        registry.try_clone(),
        keys,
        client.try_clone(),
        RequestFactory(20),
        CallFactory(call_id(buffers, memory)),
        MetadataFactory(3),
        selected,
    )
    var cloned = query.try_clone()
    var stream = cloned.stream()
    var scope_owner = execution.scopes.checkout(application=memory)
    var scope = scope_owner.handle()
    var opening = stream.open(scope)
    _ = opening^
    var middleware = RpcMiddlewareQueryAtom[
        Value, ClientError, Environment
    ].new(
        registry.try_clone(),
        keys,
        client.try_clone(),
        RpcMiddlewareQueryRequest[RequestFactory, CallFactory, MetadataFactory](
            RequestFactory(21),
            CallFactory(call_id(buffers, memory)),
            MetadataFactory(4),
        ),
        query_memory,
        client_memory,
        construction,
    )
    var middleware_stream = middleware.stream()
    _ = middleware_stream^
    var deferred = _Evaluate[
        Client, RequestFactory, CallFactory, MetadataFactory
    ](
        client.try_clone(),
        client_memory.try_clone(),
        construction.try_clone(),
        RequestFactory(22),
        CallFactory(call_id(buffers, memory)),
        MetadataFactory(5),
    )
    var from_call = RpcMiddlewareQueryAtom[
        Value, ClientError, Environment
    ].from_call(registry^, keys, deferred^, query_memory)
    _ = from_call^
    var env = Environment(memory.try_clone(), 0, 0)
    var refused = _Evaluate[
        Client, RefusedRequest, CallFactory, MetadataFactory
    ](
        client^,
        client_memory.try_clone(),
        construction.try_clone(),
        RefusedRequest(),
        CallFactory(call_id(buffers, memory)),
        MetadataFactory(6),
    )
    var failure = refused()._unsafe_run_exit(env)
    assert_true(not failure.is_success())
    assert_equal(env.calls, 0)
