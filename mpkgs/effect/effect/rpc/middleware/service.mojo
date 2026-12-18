"""Service acquisition and complete handler execution share a lexical scope."""
from std.utils import Variant
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.projection import project_environment_selected
from ...core.outcome import FailureReason, Outcome
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ...scope.execution import PreparedScopedExecution
from ...scope.shared import SharedScope
from ...scope.scoped import scoped_with_storage
from ...scope.child import make_child, map_program


@fieldwise_init
struct _Acquire[E: Movable & Deinitable](Movable):
    var value: Self.E


@fieldwise_init
struct _Handler[H: Movable & Deinitable](Movable):
    var value: Self.H


struct RpcServiceMiddlewareError[
    E: Movable & Deinitable, H: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Arms = Variant[_Acquire[Self.E], _Handler[Self.H]]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.H]()

    @staticmethod
    def acquire(var error: Self.E) -> Self:
        return Self(_Acquire[Self.E](error^))

    @staticmethod
    def handler(var error: Self.H) -> Self:
        return Self(_Handler[Self.H](error^))

    def kind(self) -> Int:
        return 1 if self._arm.isa[_Acquire[Self.E]]() else 2

    def visit[
        A: Movable & Deinitable, F: def(Self.E) -> A, G: def(Self.H) -> A
    ](self, acquire: F, handler: G) -> A:
        if self._arm.isa[_Acquire[Self.E]]():
            return acquire(self._arm[_Acquire[Self.E]].value)
        return handler(self._arm[_Handler[Self.H]].value)

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


@fieldwise_init
struct RpcServiceMiddlewareExecution[
    E: Movable & Deinitable, H: Movable & Deinitable, R: HasMemory
](Movable):
    var storage: EffectConstruction[
        RpcServiceMiddlewareError[Self.E, Self.H], Self.R
    ]
    var execution: PreparedScopedExecution[
        RpcServiceMiddlewareError[Self.E, Self.H]
    ]
    var acquisition_storage: EffectConstruction[Self.E, Self.R]
    var acquisition_execution: PreparedScopedExecution[Self.E]

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.storage.try_clone(),
            self.execution.try_clone(),
            self.acquisition_storage.try_clone(),
            self.acquisition_execution.try_clone(),
        )


def _map_acquire[
    E: Movable & Deinitable, H: Movable & Deinitable
](unused: NoneType, var error: E) -> RpcServiceMiddlewareError[E, H]:
    return .acquire(error^)


def _map_handler[
    E: Movable & Deinitable, H: Movable & Deinitable
](unused: NoneType, var error: H) -> RpcServiceMiddlewareError[E, H]:
    return .handler(error^)


def _input[I: Movable & Deinitable](var input: I) -> I:
    return input^


@fieldwise_init
struct _AcquireMap[E: Movable & Deinitable, H: Movable & Deinitable](
    Movable, def(var E) -> RpcServiceMiddlewareError[E, H]
):
    def __call__(
        self, var error: Self.E
    ) -> RpcServiceMiddlewareError[Self.E, Self.H]:
        return .acquire(error^)


@fieldwise_init
struct _HandlerMap[E: Movable & Deinitable, H: Movable & Deinitable](
    Movable, def(var H) -> RpcServiceMiddlewareError[E, H]
):
    def __call__(
        self, var error: Self.H
    ) -> RpcServiceMiddlewareError[Self.E, Self.H]:
        return .handler(error^)


@fieldwise_init
struct _EffectBody[
    S: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, def(SharedScope[E]) -> Effect[S, E, R]):
    var program: Effect[Self.S, Self.E, Self.R]

    def __call__(
        self, scope: SharedScope[Self.E]
    ) -> Effect[Self.S, Self.E, Self.R]:
        try:
            return self.program.try_clone_shared()
        except error:
            return .refused(error^, self.program._on_memory)


@fieldwise_init
struct _Apply[
    S: Movable & Deinitable,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & Deinitable,
    L: HasMemory & Deinitable,
    C: def(var SharedSlot[S], R) raises MemoryError -> L,
    F: def(var I) -> Effect[A, H, L],
](Movable):
    var middleware: RpcServiceMiddleware[Self.S, Self.E, Self.R]
    var input: Effect[Self.I, RpcServiceMiddlewareError[Self.E, Self.H], Self.R]
    var resources: RpcServiceMiddlewareExecution[Self.E, Self.H, Self.R]
    var connect: Self.C
    var handler: Self.F


@fieldwise_init
struct _Connected[S: Movable & Deinitable, C: Movable & Deinitable](Movable):
    var service: SharedSlot[Self.S]
    var config: SharedSlot[Self.C]


@fieldwise_init
struct _BodyScope[
    S: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable):
    var middleware: RpcServiceMiddleware[Self.S, Self.E, Self.R]
    var scope: SharedScope[Self.E]


def _body_evaluate[
    S: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](capture: _BodyScope[S, E, R], var unit: NoneType, mut env: R) -> Effect[
    S, E, R
]:
    return capture.middleware.evaluate(capture.scope)


def _project[
    S: Movable & Deinitable,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & Deinitable,
    L: HasMemory & Deinitable,
    C: def(var SharedSlot[S], R) raises MemoryError -> L,
    F: def(var I) -> Effect[A, H, L],
](
    capture: _Connected[S, _Apply[S, I, A, E, H, R, L, C, F]], env: R
) raises MemoryError -> L:
    return capture.config.value().connect(capture.service.try_clone(), env)


def _invoke[
    S: Movable & Deinitable,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & Deinitable,
    L: HasMemory & Deinitable,
    C: def(var SharedSlot[S], R) raises MemoryError -> L,
    F: def(var I) -> Effect[A, H, L],
](
    capture: _Connected[S, _Apply[S, I, A, E, H, R, L, C, F]],
    var input: I,
    mut env: R,
) -> Effect[A, RpcServiceMiddlewareError[E, H], R]:
    comptime Error = RpcServiceMiddlewareError[E, H]
    comptime Config = _Apply[S, I, A, E, H, R, L, C, F]
    try:
        var handler = capture.config.value().handler(input^)
        var on_memory = handler._on_memory
        var connected = _Connected[S, Config](
            capture.service.try_clone(), capture.config.try_clone()
        )
        var provided = project_environment_selected[
            _Connected[S, Config], R, _project[S, I, A, E, H, R, L, C, F]
        ](
            handler^,
            connected^,
            capture.config.value().resources.storage.memory(),
            on_memory,
        )
        return map_program(
            provided^,
            capture.config.value().resources.storage,
            capture.config.value().resources.execution.cleanup_config(),
            _HandlerMap[E, H](),
        )
    except error:
        return .refused(
            error^, capture.config.value().resources.storage._on_memory
        )


def _acquired[
    S: Movable & Deinitable,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & Deinitable,
    L: HasMemory & Deinitable,
    C: def(var SharedSlot[S], R) raises MemoryError -> L,
    F: def(var I) -> Effect[A, H, L],
](
    config: SharedSlot[_Apply[S, I, A, E, H, R, L, C, F]],
    var service: S,
    mut env: R,
) -> Effect[A, RpcServiceMiddlewareError[E, H], R]:
    comptime Config = _Apply[S, I, A, E, H, R, L, C, F]
    try:
        var held = (
            config.value()
            .resources.storage.memory()
            .reserve[S]()
            .initialize(service^)
            .share()
        )
        var input = config.value().input.try_clone_shared()
        return input^.flat_map_with_storage[
            _Connected[S, Config], A, _invoke[S, I, A, E, H, R, L, C, F]
        ](
            config.value().resources.storage,
            _Connected[S, Config](held^, config.try_clone()),
        )
    except error:
        return .refused(error^, config.value().resources.storage._on_memory)


def _evaluate[
    S: Movable & Deinitable,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & Deinitable,
    L: HasMemory & Deinitable,
    C: def(var SharedSlot[S], R) raises MemoryError -> L,
    F: def(var I) -> Effect[A, H, L],
](
    config: SharedSlot[_Apply[S, I, A, E, H, R, L, C, F]],
    var scope: SharedScope[E],
    mut env: R,
) -> Effect[A, RpcServiceMiddlewareError[E, H], R]:
    comptime Config = _Apply[S, I, A, E, H, R, L, C, F]
    try:
        var input = _BodyScope[S, E, R](
            config.value().middleware.try_clone(), scope^
        )
        var deferred = Effect[NoneType, E, R].from_result_once_with_storage(
            config.value().resources.acquisition_storage,
            Outcome[NoneType, E].success(None),
        )
        var acquire = deferred^.flat_map_with_storage[
            _BodyScope[S, E, R], S, _body_evaluate[S, E, R]
        ](config.value().resources.acquisition_storage, input^)
        var mapped = map_program(
            acquire^,
            config.value().resources.storage,
            config.value().resources.execution.cleanup_config(),
            _AcquireMap[E, H](),
        )
        return mapped^.flat_map_with_storage[
            SharedSlot[Config], A, _acquired[S, I, A, E, H, R, L, C, F]
        ](config.value().resources.storage, config.try_clone())
    except error:
        return .construction_refused(config.value().resources.storage, error^)


def _start[
    S: Movable & Deinitable,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & Deinitable,
    L: HasMemory & Deinitable,
    C: def(var SharedSlot[S], R) raises MemoryError -> L,
    F: def(var I) -> Effect[A, H, L],
](
    config: SharedSlot[_Apply[S, I, A, E, H, R, L, C, F]],
    scope: SharedScope[RpcServiceMiddlewareError[E, H]],
    mut env: R,
) raises FailureReason[RpcServiceMiddlewareError[E, H]] -> Effect[
    A, RpcServiceMiddlewareError[E, H], R
]:
    comptime Error = RpcServiceMiddlewareError[E, H]
    comptime Config = _Apply[S, I, A, E, H, R, L, C, F]
    try:
        var child = make_child(
            config.value().resources.acquisition_storage,
            config.value().resources.storage,
            config.value().resources.acquisition_execution,
            scope,
            config.value().resources.execution.cleanup_config(),
            _AcquireMap[E, H](),
        )
        return child^.flat_map_with_storage[
            SharedSlot[Config], A, _evaluate[S, I, A, E, H, R, L, C, F]
        ](config.value().resources.storage, config.try_clone())
    except error:
        return .refused(error^, config.value().resources.storage._on_memory)


@fieldwise_init
struct RpcServiceMiddleware[
    S: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable, UnsafeAuditedCapture):
    var _body: SharedErasedLease
    var _evaluate: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], SharedScope[Self.E]
    ) thin -> Effect[Self.S, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.E]()
        # from_body pairs this exact thunk with its checked owned F allocation.

    @staticmethod
    def new(
        var acquire: Effect[Self.S, Self.E, Self.R],
        mut controls: PreparedMemory,
    ) raises MemoryError -> Self:
        var body = _EffectBody[Self.S, Self.E, Self.R](
            acquire._try_clone_preserving_refusal(controls)
        )
        return Self.from_body(body^, controls)

    @staticmethod
    def from_body[
        F: def(SharedScope[Self.E]) -> Effect[Self.S, Self.E, Self.R]
    ](var factory: F, controls: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self(
            controls.reserve[F]().initialize(factory^).erase().share(),
            Self._body_call[F],
        )

    @staticmethod
    def _body_call[
        F: def(SharedScope[Self.E]) -> Effect[Self.S, Self.E, Self.R]
    ](
        owner: Pointer[UInt8, MutUnsafeUntrackedOrigin], scope: SharedScope[Self.E]
    ) -> Effect[Self.S, Self.E, Self.R]:
        return owner.unsafe_bitcast[F]()[](scope)

    def evaluate(
        self, scope: SharedScope[Self.E]
    ) -> Effect[Self.S, Self.E, Self.R]:
        return self._evaluate(self._body._unsafe_data(), scope)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._body.try_clone(), self._evaluate)

    def apply[
        I: Movable & Deinitable,
        A: Movable & Deinitable,
        H: Movable & Deinitable,
        L: HasMemory & Deinitable,
        C: def(var SharedSlot[Self.S], Self.R) raises MemoryError -> L,
        F: def(var I) -> Effect[A, H, L],
    ](
        self,
        resources: RpcServiceMiddlewareExecution[Self.E, H, Self.R],
        var connect: C,
        var handler: F,
        var input: I,
    ) -> Effect[A, RpcServiceMiddlewareError[Self.E, H], Self.R]:
        comptime Error = RpcServiceMiddlewareError[Self.E, H]
        comptime Config = _Apply[Self.S, I, A, Self.E, H, Self.R, L, C, F]
        try:
            var storage = resources.storage.memory().try_clone()
            var once = Effect[I, Error, Self.R].sync_once_with_storage[
                I, _input[I]
            ](resources.storage, input^)
            var shared_once = once._try_clone_preserving_refusal(storage)
            var config = (
                resources.storage.memory()
                .reserve[Config]()
                .initialize(
                    Config(
                        self.try_clone(),
                        shared_once^,
                        resources.try_clone(),
                        connect^,
                        handler^,
                    )
                )
                .share()
            )
            return scoped_with_storage[
                SharedSlot[Config],
                A,
                Error,
                Self.R,
                _start[Self.S, I, A, Self.E, H, Self.R, L, C, F],
            ](resources.storage, config^, 0, resources.execution.try_clone())
        except error:
            return .refused(error^, resources.storage._on_memory)

    def wrap_handler[
        Q: Movable & Deinitable,
        A: Movable & Deinitable,
        H: Movable & Deinitable,
        L: HasMemory & Deinitable,
        C: def(var SharedSlot[Self.S], Self.R) raises MemoryError -> L,
    ](
        self,
        resources: RpcServiceMiddlewareExecution[Self.E, H, Self.R],
        var connect: C,
        var handler: RpcHandler[Q, A, H, L],
        var error_codec: BoxedPureCodec[
            RpcServiceMiddlewareError[Self.E, H], JsonValue
        ],
    ) raises MemoryError -> RpcHandler[
        Q, A, RpcServiceMiddlewareError[Self.E, H], Self.R
    ]:
        var operation = handler.operation().with_error_codec(error_codec^)
        var connected = (
            resources.storage.memory().reserve[C]().initialize(connect^).share()
        )
        var callback = _WrappedHandler[Self.S, Q, A, Self.E, H, Self.R, L, C](
            self.try_clone(), resources.try_clone(), connected^, handler^
        )
        return RpcHandler[
            Q, A, RpcServiceMiddlewareError[Self.E, H], Self.R
        ].new(operation^, callback^, resources.storage.memory())

    def serve_stream[
        Q: Movable & Deinitable,
        C: Movable & Deinitable,
        T: Movable & Deinitable,
        H: Movable & Deinitable,
        L: HasMemory & Deinitable,
        Session: RpcStreamSession,
        Connect: def(var SharedSlot[Self.S], Self.R) raises MemoryError -> L,
    ](
        self,
        resources: RpcServiceMiddlewareExecution[
            Self.E, RpcStreamServerError[H, Session.Error], Self.R
        ],
        var connect: Connect,
        var handler: RpcStreamHandler[Q, C, T, H, L],
        options: RpcServiceMiddlewareStreamOptions[L, H, Session],
    ) -> Effect[
        NoneType,
        RpcServiceMiddlewareError[
            Self.E, RpcStreamServerError[H, Session.Error]
        ],
        Self.R,
    ]:
        try:
            var server = RpcStreamServer[Q, C, T, H, L].new(
                handler^, options.policy
            )
            var serve = _Serve[Q, C, T, H, L, Session](
                server^,
                options.storage.try_clone(),
                options.execution.try_clone(),
            )
            return self.apply(
                resources, connect^, serve^, options.accepted.try_clone()
            )
        except error:
            return .construction_refused(resources.storage, error^)


from ..typed_handler import RpcHandler
from ...schema.codec_parts.boxed import BoxedPureCodec
from ...schema.json import JsonValue
from ..streaming.types import RpcStreamSession
from ..streaming.handler import RpcStreamHandler
from ..streaming.server import RpcStreamServer, RpcStreamServerError
from .stream_options import RpcProtocolGroup, RpcServiceMiddlewareStreamOptions


@fieldwise_init
struct _Serve[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    H: Movable & Deinitable,
    L: HasMemory & Deinitable,
    S: RpcStreamSession,
](
    Movable,
    def(
        var SharedSlot[S],
    ) -> Effect[NoneType, RpcStreamServerError[H, S.Error], L],
):
    var server: RpcStreamServer[Self.Q, Self.C, Self.T, Self.H, Self.L]
    var storage: EffectConstruction[
        RpcStreamServerError[Self.H, Self.S.Error], Self.L
    ]
    var execution: PreparedScopedExecution[
        RpcStreamServerError[Self.H, Self.S.Error]
    ]

    def __call__(
        self, var accepted: SharedSlot[Self.S]
    ) -> Effect[NoneType, RpcStreamServerError[Self.H, Self.S.Error], Self.L]:
        return self.server.serve[Self.S](self.storage, self.execution, accepted)


@fieldwise_init
struct _Connect[
    S: Movable & Deinitable,
    R: HasMemory,
    L: HasMemory,
    C: def(var SharedSlot[S], R) raises MemoryError -> L,
](Movable, def(var SharedSlot[S], R) raises MemoryError -> L):
    var callback: SharedSlot[Self.C]

    def __call__(
        self, var service: SharedSlot[Self.S], env: Self.R
    ) raises MemoryError -> Self.L:
        return self.callback.value()(service^, env)


@fieldwise_init
struct _Call[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    H: Movable & Deinitable,
    L: HasMemory,
](Movable, def(var Q) -> Effect[A, H, L]):
    var handler: RpcHandler[Self.Q, Self.A, Self.H, Self.L]

    def __call__(self, var request: Self.Q) -> Effect[Self.A, Self.H, Self.L]:
        return self.handler.call(request^)


@fieldwise_init
struct _WrappedHandler[
    S: Movable & Deinitable,
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & Deinitable,
    L: HasMemory & Deinitable,
    C: def(var SharedSlot[S], R) raises MemoryError -> L,
](Movable, def(var Q) -> Effect[A, RpcServiceMiddlewareError[E, H], R]):
    var middleware: RpcServiceMiddleware[Self.S, Self.E, Self.R]
    var resources: RpcServiceMiddlewareExecution[Self.E, Self.H, Self.R]
    var connect: SharedSlot[Self.C]
    var handler: RpcHandler[Self.Q, Self.A, Self.H, Self.L]

    def __call__(
        self, var request: Self.Q
    ) -> Effect[Self.A, RpcServiceMiddlewareError[Self.E, Self.H], Self.R]:
        try:
            return self.middleware.apply(
                self.resources,
                _Connect[Self.S, Self.R, Self.L, Self.C](
                    self.connect.try_clone()
                ),
                _Call[Self.Q, Self.A, Self.H, Self.L](self.handler.try_clone()),
                request^,
            )
        except error:
            return .construction_refused(self.resources.storage, error^)
