"""Typed RPC client boundaries used by reactive descriptions.

These are provider roles, not a wire protocol or a simulated RPC client. A
canonical RPC client or application adapter supplies its actual call operations,
complete client error type, metadata and preadmitted execution authorities.
"""
from ...core.computation import Effect
from ...memory.storage import HasMemory, MemoryError
from ...rpc.definition import RpcCallId


trait RpcCallMemory(Deinitable, Movable):
    def try_clone(self) raises MemoryError -> Self:
        ...


trait ReactiveRpcClient(Deinitable, Movable):
    """The returned cold effect owns the provider's complete typed call contract.
    """

    comptime Request: Movable & Deinitable
    comptime Response: Movable & Deinitable
    comptime ClientError: Movable & Deinitable
    comptime Environment: HasMemory
    comptime Metadata: Movable & Deinitable
    comptime Memory: RpcCallMemory

    def try_clone(self) raises MemoryError -> Self:
        ...

    def call(
        self,
        memory: Self.Memory,
        var request: Self.Request,
        var call: RpcCallId,
        var metadata: Self.Metadata,
    ) -> Effect[Self.Response, Self.ClientError, Self.Environment]:
        ...


trait ReactiveRpcMiddleware(ReactiveRpcClient):
    """`call` performs before/raw/after; `call_raw_with_storage` performs
    before/raw only. Its successful Raw is the typed acknowledgement boundary.
    `after_handler` retains an inert handler; calling that handler is deferred
    until local invalidation succeeds. Memory owns the provider's actual
    execution/scoping/channel authorities, without replacing them here.
    """

    comptime Raw: Movable & Deinitable
    comptime AfterError: Movable & Deinitable
    comptime After: def(var Self.Raw) -> Effect[
        Self.Response, Self.AfterError, Self.Environment
    ]

    def call_raw_with_storage(
        self,
        memory: Self.Memory,
        var request: Self.Request,
        var call: RpcCallId,
        var metadata: Self.Metadata,
    ) -> Effect[Self.Raw, Self.ClientError, Self.Environment]:
        ...

    def after_handler(self) raises MemoryError -> Self.After:
        ...
