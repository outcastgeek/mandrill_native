"""Retained caller-owned query, mapping and RPC execution authorities."""
from .capability import ReactiveRpcClient
from ..query.memory import ReactiveQueryMemory
from ...memory.storage import MemoryError
from ...core.computation import EffectConstruction
from ...memory.layout import MemoryLayout
from .evaluator import rpc_query_evaluator_layout


@fieldwise_init
struct RpcQueryMemory[C: ReactiveRpcClient](Movable):
    var query: ReactiveQueryMemory[Self.C.Response, Self.C.ClientError]
    var client: Self.C.Memory
    var construction: EffectConstruction[Self.C.ClientError, Self.C.Environment]

    @staticmethod
    def try_new(
        query: ReactiveQueryMemory[Self.C.Response, Self.C.ClientError],
        client: Self.C.Memory,
        construction: EffectConstruction[
            Self.C.ClientError, Self.C.Environment
        ],
    ) raises MemoryError -> Self:
        return Self(
            query.try_clone(), client.try_clone(), construction.try_clone()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.query.try_clone(),
            self.client.try_clone(),
            self.construction.try_clone(),
        )

    @staticmethod
    def evaluator_layout[
        Request: Movable & Deinitable,
        Call: Movable & Deinitable,
        Metadata: Movable & Deinitable,
    ]() -> MemoryLayout:
        return rpc_query_evaluator_layout[Self.C, Request, Call, Metadata]()
