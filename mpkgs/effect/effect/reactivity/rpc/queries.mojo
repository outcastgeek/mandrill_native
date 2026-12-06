"""RPC query factories stay inert through dependency/evaluator admission."""
from std.builtin.rebind import rebind_var
from .capability import ReactiveRpcClient, ReactiveRpcMiddleware
from .memory import RpcQueryMemory
from .evaluator import _Evaluate, rpc_query_evaluator_layout
from ...core.computation import EffectConstruction
from ..query.runtime import ReactiveQuery
from ..query.memory import ReactiveQueryMemory
from ..query.errors import ReactiveQueryError
from ..async_result import AsyncResult
from ...stream.cold import Stream
from ..invalidation import InvalidationRegistry, InvalidationKey
from ...rpc.definition import RpcCallId
from ...core.computation import Effect, HasMemory
from ...memory.storage import MemoryError


@fieldwise_init
struct RpcQueryAtom[C: ReactiveRpcClient](Movable):
    var _query: ReactiveQuery[
        Self.C.Response, Self.C.ClientError, Self.C.Environment
    ]

    @staticmethod
    def new[
        Request: Movable & Deinitable,
        Call: Movable & Deinitable,
        Metadata: Movable & Deinitable,
    ](
        var registry: InvalidationRegistry,
        dependencies: Span[mut=False, InvalidationKey, _],
        var client: Self.C,
        var request: Request,
        var call: Call,
        var metadata: Metadata,
        memory: RpcQueryMemory[Self.C],
    ) raises ReactiveQueryError -> Self:
        var retained: Self.C.Memory
        var construction: EffectConstruction[
            Self.C.ClientError, Self.C.Environment
        ]
        try:
            retained = memory.client.try_clone()
            construction = memory.construction.try_clone()
        except error:
            raise ReactiveQueryError.memory(error^)
        var evaluate = _Evaluate[Self.C, Request, Call, Metadata](
            client^, retained^, construction^, request^, call^, metadata^
        )
        return Self(
            ReactiveQuery[
                Self.C.Response, Self.C.ClientError, Self.C.Environment
            ].new(registry^, dependencies, evaluate^, memory.query)
        )

    @staticmethod
    def new_with_memory[
        Request: Movable & Deinitable,
        Call: Movable & Deinitable,
        Metadata: Movable & Deinitable,
    ](
        var registry: InvalidationRegistry,
        dependencies: Span[mut=False, InvalidationKey, _],
        var client: Self.C,
        var request: Request,
        var call: Call,
        var metadata: Metadata,
        memory: RpcQueryMemory[Self.C],
    ) raises ReactiveQueryError -> Self:
        return Self.new(
            registry^, dependencies, client^, request^, call^, metadata^, memory
        )

    def query(
        ref self,
    ) -> ref[self] ReactiveQuery[
        Self.C.Response, Self.C.ClientError, Self.C.Environment
    ]:
        return self._query

    def stream(
        self,
    ) -> Stream[
        AsyncResult[Self.C.Response, Self.C.ClientError],
        ReactiveQueryError,
        Self.C.Environment,
    ]:
        return self._query.stream()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._query.try_clone())


@fieldwise_init
struct RpcMiddlewareQueryRequest[
    Request: Movable & Deinitable,
    Call: Movable & Deinitable,
    Metadata: Movable & Deinitable,
](Movable):
    var request: Self.Request
    var call: Self.Call
    var metadata: Self.Metadata

    def into_parts(
        deinit self,
    ) -> Tuple[Self.Request, Self.Call, Self.Metadata]:
        return self.request^, self.call^, self.metadata^


@fieldwise_init
struct RpcMiddlewareQueryAtom[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable):
    var _query: ReactiveQuery[Self.A, Self.E, Self.R]

    @staticmethod
    def from_call[
        F: def() -> Effect[Self.A, Self.E, Self.R]
    ](
        var registry: InvalidationRegistry,
        dependencies: Span[mut=False, InvalidationKey, _],
        var call: F,
        memory: ReactiveQueryMemory[Self.A, Self.E],
    ) raises ReactiveQueryError -> Self:
        return Self(
            ReactiveQuery[Self.A, Self.E, Self.R].new(
                registry^, dependencies, call^, memory
            )
        )

    @staticmethod
    def new[
        C: ReactiveRpcMiddleware,
        Request: Movable & Deinitable,
        Call: Movable & Deinitable,
        Metadata: Movable & Deinitable,
    ](
        var registry: InvalidationRegistry,
        dependencies: Span[mut=False, InvalidationKey, _],
        var client: C,
        var request: RpcMiddlewareQueryRequest[Request, Call, Metadata],
        query_memory: ReactiveQueryMemory[Self.A, Self.E],
        memory: C.Memory,
        construction: EffectConstruction[C.ClientError, C.Environment],
    ) raises ReactiveQueryError -> Self:
        comptime assert (
            C.Response == Self.A
            and C.ClientError == Self.E
            and C.Environment == Self.R
        ), "middleware query roles must agree exactly"
        var retained: C.Memory
        var retained_construction: EffectConstruction[
            C.ClientError, C.Environment
        ]
        try:
            retained = memory.try_clone()
            retained_construction = construction.try_clone()
        except error:
            raise ReactiveQueryError.memory(error^)
        var request_factory, call_factory, metadata_factory = (
            request^.into_parts()
        )
        var evaluate = _Evaluate[C, Request, Call, Metadata](
            client^,
            retained^,
            retained_construction^,
            request_factory^,
            call_factory^,
            metadata_factory^,
        )
        var retained_query: ReactiveQueryMemory[Self.A, Self.E]
        try:
            retained_query = query_memory.try_clone()
        except error:
            raise ReactiveQueryError.memory(error^)
        var selected = rebind_var[
            ReactiveQueryMemory[C.Response, C.ClientError]
        ](retained_query^)
        var query = ReactiveQuery[C.Response, C.ClientError, C.Environment].new(
            registry^, dependencies, evaluate^, selected
        )
        return Self(rebind_var[ReactiveQuery[Self.A, Self.E, Self.R]](query^))

    def query(ref self) -> ref[self] ReactiveQuery[Self.A, Self.E, Self.R]:
        return self._query

    def stream(
        self,
    ) -> Stream[AsyncResult[Self.A, Self.E], ReactiveQueryError, Self.R]:
        return self._query.stream()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._query.try_clone())
