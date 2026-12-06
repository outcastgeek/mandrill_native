"""Static phase roles retain the provider's complete client and after errors."""
from .capability import ReactiveRpcClient, ReactiveRpcMiddleware
from .errors import RpcMutationError, RpcMiddlewareMutationError
from ..invalidation import InvalidationError
from ...core.computation import Effect, HasMemory
from ...core.outcome import Outcome
from ...memory.storage import PreparedMemory, MemoryError


def _none(error: MemoryError) -> NoneType:
    return None


@fieldwise_init
struct _NoAfter[A: Movable & Deinitable, R: HasMemory](
    Movable, def(var A) -> Effect[A, NoneType, R]
):
    var memory: PreparedMemory

    @staticmethod
    def _value(var value: Self.A, mut env: Self.R) -> Outcome[Self.A, NoneType]:
        return .success(value^)

    def __call__(self, var value: Self.A) -> Effect[Self.A, NoneType, Self.R]:
        try:
            var selected = self.memory.try_clone()
            return Effect[Self.A, NoneType, Self.R].leaf_once[
                Self.A, Self._value, _none
            ](value^, selected)
        except error:
            return .refused(error^, _none)


trait MutationMode:
    comptime Client: ReactiveRpcClient
    comptime Raw: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime AfterError: Movable & Deinitable
    comptime After: def(var Self.Raw) -> Effect[
        Self.Client.Response, Self.AfterError, Self.Client.Environment
    ]
    comptime has_after: Bool

    @staticmethod
    def memory(var error: MemoryError) -> Self.Error:
        ...

    @staticmethod
    def client(var error: Self.Client.ClientError) -> Self.Error:
        ...

    @staticmethod
    def invalidation(var error: InvalidationError) -> Self.Error:
        ...

    @staticmethod
    def after(var error: Self.AfterError) -> Self.Error:
        ...

    @staticmethod
    def consumed() -> Self.Error:
        ...

    @staticmethod
    def take_memory(var error: Self.Error) raises Self.Error -> MemoryError:
        ...

    @staticmethod
    def after_handler(
        client: Self.Client, memory: PreparedMemory
    ) raises MemoryError -> Self.After:
        ...

    @staticmethod
    def call(
        client: Self.Client,
        memory: Self.Client.Memory,
        var request: Self.Client.Request,
        var call: RpcCallId,
        var metadata: Self.Client.Metadata,
    ) -> Effect[Self.Raw, Self.Client.ClientError, Self.Client.Environment]:
        ...


from ...rpc.definition import RpcCallId


struct PlainMutation[C: ReactiveRpcClient](MutationMode):
    comptime Client = Self.C
    comptime Raw = Self.C.Response
    comptime Error = RpcMutationError[Self.C.ClientError]
    comptime AfterError = NoneType
    comptime After = _NoAfter[Self.C.Response, Self.C.Environment]
    comptime has_after = False

    @staticmethod
    def memory(var error: MemoryError) -> Self.Error:
        return .memory(error^)

    @staticmethod
    def client(var error: Self.C.ClientError) -> Self.Error:
        return .client(error^)

    @staticmethod
    def invalidation(var error: InvalidationError) -> Self.Error:
        return .committed_without_invalidation(error^)

    @staticmethod
    def after(var error: NoneType) -> Self.Error:
        return .memory(MemoryError(MemoryError.InvalidLayout))

    @staticmethod
    def consumed() -> Self.Error:
        return .input_consumed()

    @staticmethod
    def take_memory(var error: Self.Error) raises Self.Error -> MemoryError:
        return error^.take_memory()

    @staticmethod
    def after_handler(
        client: Self.C, memory: PreparedMemory
    ) raises MemoryError -> Self.After:
        return Self.After(memory.try_clone())

    @staticmethod
    def call(
        client: Self.C,
        memory: Self.C.Memory,
        var request: Self.C.Request,
        var call: RpcCallId,
        var metadata: Self.C.Metadata,
    ) -> Effect[Self.Raw, Self.C.ClientError, Self.C.Environment]:
        return client.call(memory, request^, call^, metadata^)


struct MiddlewareMutation[C: ReactiveRpcMiddleware](MutationMode):
    comptime Client = Self.C
    comptime Raw = Self.C.Raw
    comptime Error = RpcMiddlewareMutationError[
        Self.C.ClientError, Self.C.AfterError
    ]
    comptime AfterError = Self.C.AfterError
    comptime After = Self.C.After
    comptime has_after = True

    @staticmethod
    def memory(var error: MemoryError) -> Self.Error:
        return .memory(error^)

    @staticmethod
    def client(var error: Self.C.ClientError) -> Self.Error:
        return .client(error^)

    @staticmethod
    def invalidation(var error: InvalidationError) -> Self.Error:
        return .committed_without_invalidation(error^)

    @staticmethod
    def after(var error: Self.C.AfterError) -> Self.Error:
        return .committed_with_middleware_failure(error^)

    @staticmethod
    def consumed() -> Self.Error:
        return .input_consumed()

    @staticmethod
    def take_memory(var error: Self.Error) raises Self.Error -> MemoryError:
        return error^.take_memory()

    @staticmethod
    def after_handler(
        client: Self.C, memory: PreparedMemory
    ) raises MemoryError -> Self.After:
        return client.after_handler()

    @staticmethod
    def call(
        client: Self.C,
        memory: Self.C.Memory,
        var request: Self.C.Request,
        var call: RpcCallId,
        var metadata: Self.C.Metadata,
    ) -> Effect[Self.Raw, Self.C.ClientError, Self.C.Environment]:
        return client.call_raw_with_storage(memory, request^, call^, metadata^)
