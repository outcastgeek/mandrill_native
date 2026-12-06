"""Deferred ordered factories and their actual caller-funded evaluator layout."""
from .capability import ReactiveRpcClient
from ...rpc.definition import RpcCallId
from ...core.computation import Effect, EffectConstruction
from ...memory.storage import MemoryError
from ...memory.layout import MemoryLayout


def _factory[
    T: Movable & Deinitable, F: Movable & Deinitable
](factory: F) raises MemoryError -> T:
    comptime if conforms_to(F, def() raises MemoryError -> T):
        return factory()
    else:
        comptime assert conforms_to(F, def() -> T), (
            "RPC factory must return its exact request, call-ID, or metadata"
            " role"
        )
        return factory()


@fieldwise_init
struct _Evaluate[
    C: ReactiveRpcClient,
    Request: Movable & Deinitable,
    Call: Movable & Deinitable,
    Metadata: Movable & Deinitable,
](Movable, def() -> Effect[C.Response, C.ClientError, C.Environment]):
    var client: Self.C
    var memory: Self.C.Memory
    var construction: EffectConstruction[Self.C.ClientError, Self.C.Environment]
    var request: Self.Request
    var call: Self.Call
    var metadata: Self.Metadata

    def __call__(
        self,
    ) -> Effect[Self.C.Response, Self.C.ClientError, Self.C.Environment]:
        # No client call occurs until all three factories succeed, in Rust order.
        try:
            var request = _factory[Self.C.Request](self.request)
            var call = _factory[RpcCallId](self.call)
            var metadata = _factory[Self.C.Metadata](self.metadata)
            return self.client.call(self.memory, request^, call^, metadata^)
        except error:
            return .construction_refused(self.construction, error^)


def rpc_query_evaluator_layout[
    C: ReactiveRpcClient,
    Request: Movable & Deinitable,
    Call: Movable & Deinitable,
    Metadata: Movable & Deinitable,
]() -> MemoryLayout:
    return MemoryLayout.of[_Evaluate[C, Request, Call, Metadata]]()
