"""Unary middleware preserves phase failures and the original operation."""
from std.testing import assert_true, assert_equal
from effect.rpc.middleware.server import (
    RpcServerMiddleware,
    RpcServerMiddlewareError,
)
from effect.rpc.typed_handler import RpcHandler
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.definition import OperationId, RpcVersion
from effect.workflow.codec import immutable_bytes
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.scalar import json_i64
from effect.schema.json import JsonValue
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.schema.context import ParseLimits
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError

comptime Errors = RpcServerMiddlewareError[Int64, Int64]


@fieldwise_init
struct Env(HasMemory):
    var frames: PreparedMemory
    var before: Int
    var handler: Int
    var after: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


struct Policy(FailurePolicy):
    comptime E = Errors

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Errors:
        return .before(-1)

    def interruption(self) -> Errors:
        return .before(-2)

    def defect(self, var reason: Defect) -> Errors:
        return .before(-3)

    def provider_failure(self, reason: ProviderFailure) -> Errors:
        return .before(-4)

    def finalization(self, var reason: Finalization[Errors]) -> Errors:
        return .before(-5)


def memory(error: MemoryError) -> Int64:
    return Int64(error.code)


def capacity(error: MemoryError) -> Errors:
    return .before(Int64(error.code))


def before(value: Int64, mut env: Env) -> Outcome[Int64, Int64]:
    env.before += 1
    if value == 1:
        return .failure(1)
    return .success(value)


def handler(value: Int64, mut env: Env) -> Outcome[Int64, Int64]:
    env.handler += 1
    if value == 2:
        return .failure(2)
    return .success(value)


def after(value: Int64, mut env: Env) -> Outcome[Int64, Int64]:
    env.after += 1
    if value == 3:
        return .failure(3)
    return .success(value)


@fieldwise_init
struct Callback[apply: def(Int64, mut Env) thin -> Outcome[Int64, Int64]](
    Movable, def(var Int64) -> Effect[Int64, Int64, Env]
):
    var construction: EffectConstruction[Int64, Env]

    def __call__(self, var value: Int64) -> Effect[Int64, Int64, Env]:
        try:
            var frames = self.construction.memory().try_clone()
            return Effect[Int64, Int64, Env].leaf[Int64, Self.apply, memory](
                value, frames
            )
        except error:
            return .refused(error^, memory)


def before_number(value: Int64) -> Int64:
    return 10 + value


def domain_number(value: Int64) -> Int64:
    return 20 + value


def after_number(value: Int64) -> Int64:
    return 30 + value


@fieldwise_init
struct Decode(Movable, def(JsonValue) -> Outcome[Errors, SchemaIssue]):
    var codec: BoxedPureCodec[Int64, JsonValue]

    def __call__(self, value: JsonValue) -> Outcome[Errors, SchemaIssue]:
        var number: Int64
        try:
            number = self.codec.decode_ref(value)
        except issue:
            return .failure(issue^)
        if number < 10 or number >= 40:
            return .failure(SchemaIssue(SchemaIssueKind.integer_range))
        if number < 20:
            return .success(Errors.before(number - 10))
        if number < 30:
            return .success(Errors.domain(number - 20))
        return .success(Errors.after(number - 30))


@fieldwise_init
struct Encode(Movable, def(Errors) -> Outcome[JsonValue, SchemaIssue]):
    var codec: BoxedPureCodec[Int64, JsonValue]

    def __call__(self, value: Errors) -> Outcome[JsonValue, SchemaIssue]:
        var number = value.visit(before_number, domain_number, after_number)
        if number < 10 or number >= 40:
            return .failure(SchemaIssue(SchemaIssueKind.integer_range))
        try:
            return .success(self.codec.encode_ref(number))
        except issue:
            return .failure(issue^)


def main() raises:
    var frames = PreparedMemory(1024, 32768)
    var name = immutable_bytes("middleware".as_bytes(), frames)
    var id: OperationId
    try:
        id = OperationId.from_bytes(name^)
    except:
        raise Error("operation identity")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except:
        raise Error("operation version")
    var scalar = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(frames), frames
    )
    var codec = BoxedPureCodec[Errors, JsonValue].with_ast(
        scalar.ast().try_clone(),
        Decode(scalar.try_clone()),
        Encode(scalar.try_clone()),
        frames,
    )
    var operation = RpcOperation[Int64, Int64, Int64].unary(
        id.try_clone(),
        version,
        scalar.try_clone(),
        scalar.try_clone(),
        scalar.try_clone(),
        ParseLimits(4096, 16, 256, 64, 16),
        frames,
    )
    var selected = EffectConstruction[Int64, Env](frames.try_clone(), memory)
    var inner = RpcHandler[Int64, Int64, Int64, Env].new(
        operation^, Callback[handler](selected.try_clone()), frames
    )
    var construction = EffectConstruction[Errors, Env](
        frames.try_clone(), capacity
    )
    var wrapped = RpcServerMiddleware.wrap(
        inner^,
        codec^,
        Callback[before](selected.try_clone()),
        Callback[after](selected.try_clone()),
        construction,
    )
    assert_true(wrapped.operation().spec().id == id)
    var env = Env(frames.try_clone(), 0, 0, 0)
    for input in range(1, 5):
        var called = wrapped.call(Int64(input))
        var result = called.run(env, Policy())
        if input == 4:
            var value: Int64
            try:
                value = result^.take()
            except:
                raise Error("successful middleware chain")
            assert_equal(value, Int64(4))
        else:
            var failed = False
            try:
                _ = result^.take()
            except error:
                assert_equal(error.kind(), input)
                failed = True
            assert_true(failed)
    assert_equal(env.before, 4)
    assert_equal(env.handler, 3)
    assert_equal(env.after, 2)
    service_case()


from effect.rpc.middleware.service import (
    RpcServiceMiddleware,
    RpcServiceMiddlewareError,
    RpcServiceMiddlewareExecution,
)
from effect.memory.storage import MemoryPlan, SharedSlot
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution

comptime ServiceError = RpcServiceMiddlewareError[Int64, Int64]


struct ServicePolicy(FailurePolicy):
    comptime E = ServiceError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> ServiceError:
        return .acquire(-1)

    def interruption(self) -> ServiceError:
        return .acquire(-2)

    def defect(self, var reason: Defect) -> ServiceError:
        return .acquire(-3)

    def provider_failure(self, reason: ProviderFailure) -> ServiceError:
        return .acquire(-4)

    def finalization(
        self, var reason: Finalization[ServiceError]
    ) -> ServiceError:
        return .acquire(-5)


def service_capacity(error: MemoryError) -> ServiceError:
    return .acquire(Int64(error.code))


def acquire(value: Int64, mut env: Env) -> Outcome[Int64, Int64]:
    env.before += 1
    return .success(10)


@fieldwise_init
struct HandlerEnv(HasMemory):
    var frames: PreparedMemory
    var service: SharedSlot[Int64]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


struct Connect(
    Movable, def(var SharedSlot[Int64], Env) raises MemoryError -> HandlerEnv
):
    def __init__(out self):
        pass

    def __call__(
        self, var service: SharedSlot[Int64], env: Env
    ) raises MemoryError -> HandlerEnv:
        return HandlerEnv(env.memory().try_clone(), service^)


def service_handler(input: Int64, mut env: HandlerEnv) -> Outcome[Int64, Int64]:
    return .success(input + env.service.value())


@fieldwise_init
struct ServiceHandler(
    Movable, def(var Int64) -> Effect[Int64, Int64, HandlerEnv]
):
    var memory: PreparedMemory

    def __call__(self, var input: Int64) -> Effect[Int64, Int64, HandlerEnv]:
        try:
            var frames = self.memory.try_clone()
            return Effect[Int64, Int64, HandlerEnv].leaf[
                Int64, service_handler, memory
            ](input, frames)
        except error:
            return .refused(error^, memory)


def execution[
    E: Movable & Deinitable
](
    plan: MemoryPlan, frames: PreparedMemory, cleanup_frames: PreparedMemory
) raises MemoryError -> PreparedScopedExecution[E]:
    var cleanup = PreparedCleanupConfig[E].new(
        PreparedCleanupPool[E].prepare(plan, 8, 16), cleanup_frames.try_clone()
    )
    var scopes = PreparedScopePool[E].prepare(
        plan, 2, PreparedScopeLimits(4, 1), frames
    )
    scopes = scopes^.with_cleanup(cleanup^)
    return PreparedScopedExecution[E].try_new(
        scopes, RunFrames(frames.try_clone(), cleanup_frames.try_clone())
    )


def service_case() raises:
    var frames = PreparedMemory(1024, 32768)
    var cleanup = PreparedMemory(256, 32768)
    var plan = MemoryPlan(8 * 1024 * 1024)
    var source = EffectConstruction[Int64, Env](frames.try_clone(), memory)
    var selected = EffectConstruction[ServiceError, Env](
        frames.try_clone(), service_capacity
    )
    var resources = RpcServiceMiddlewareExecution[Int64, Int64, Env](
        selected.try_clone(),
        execution[ServiceError](plan, frames, cleanup),
        source.try_clone(),
        execution[Int64](plan, frames, cleanup),
    )
    var factory = Callback[acquire](source.try_clone())
    var middleware = RpcServiceMiddleware[Int64, Int64, Env].new(
        factory(0), frames
    )
    var applied = middleware.apply(
        resources, Connect(), ServiceHandler(frames.try_clone()), Int64(7)
    )
    var env = Env(frames.try_clone(), 0, 0, 0)
    var result = applied.run(env, ServicePolicy())
    var value: Int64
    try:
        value = result^.take()
    except:
        raise Error("service acquisition/projection failed")
    assert_equal(value, Int64(17))
    assert_equal(env.before, 1)
    var scalar = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(frames), frames
    )
    var combined = BoxedPureCodec[ServiceError, JsonValue].with_ast(
        scalar.ast().try_clone(),
        ServiceDecode(scalar.try_clone()),
        ServiceEncode(scalar.try_clone()),
        frames,
    )
    var bytes = immutable_bytes("service.handler".as_bytes(), frames)
    var id: OperationId
    try:
        id = OperationId.from_bytes(bytes^)
    except:
        raise Error("service handler identity")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except:
        raise Error("service handler version")
    var operation = RpcOperation[Int64, Int64, Int64].unary(
        id.try_clone(),
        version,
        scalar.try_clone(),
        scalar.try_clone(),
        scalar.try_clone(),
        ParseLimits(4096, 16, 256, 64, 16),
        frames,
    )
    var handler = RpcHandler[Int64, Int64, Int64, HandlerEnv].new(
        operation^, ServiceHandler(frames.try_clone()), frames
    )
    var wrapped = middleware.wrap_handler(
        resources, Connect(), handler^, combined^
    )
    assert_true(wrapped.operation().spec().id == id)
    var called = wrapped.call(8)
    result = called.run(env, ServicePolicy())
    try:
        value = result^.take()
    except:
        raise Error("service wrapped handler")
    assert_equal(value, Int64(18))
    assert_equal(env.before, 2)


@fieldwise_init
struct ServiceDecode(
    Movable, def(JsonValue) -> Outcome[ServiceError, SchemaIssue]
):
    var codec: BoxedPureCodec[Int64, JsonValue]

    def __call__(self, value: JsonValue) -> Outcome[ServiceError, SchemaIssue]:
        var number: Int64
        try:
            number = self.codec.decode_ref(value)
        except issue:
            return .failure(issue^)
        if number < 10 or number >= 30:
            return .failure(SchemaIssue(SchemaIssueKind.integer_range))
        if number < 20:
            return .success(ServiceError.acquire(number - 10))
        return .success(ServiceError.handler(number - 20))


@fieldwise_init
struct ServiceEncode(
    Movable, def(ServiceError) -> Outcome[JsonValue, SchemaIssue]
):
    var codec: BoxedPureCodec[Int64, JsonValue]

    def __call__(self, value: ServiceError) -> Outcome[JsonValue, SchemaIssue]:
        var number = value.visit(before_number, domain_number)
        if number < 10 or number >= 30:
            return .failure(SchemaIssue(SchemaIssueKind.integer_range))
        try:
            return .success(self.codec.encode_ref(number))
        except issue:
            return .failure(issue^)
