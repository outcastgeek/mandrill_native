"""Caller-funded before/client/after phases over the canonical graph cursor."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ...memory.cleanup import PreparedCleanupConfig, PreparedExitMapper
from ...scope.execution import PreparedScopedExecution
from ...scope.child import AdmittedProgram
from ...runtime.poll import PendingOperation, RunContext
from ..client import RpcClient, RpcClientError, HasRpcChannel
from ..definition import RpcCallId
from ..wire import RpcMetadata
from .server import _Before, _After


@fieldwise_init
struct _Client[E: Movable & Deinitable, B: Movable & Deinitable](Movable):
    var value: RpcClientError[Self.E, Self.B]


struct RpcClientMiddlewareError[
    E: Movable & Deinitable, B: Movable & Deinitable, M: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Arms = Variant[
        _Before[Self.M], _Client[Self.E, Self.B], _After[Self.M]
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.M]()

    @staticmethod
    def before(var value: Self.M) -> Self:
        return Self(_Before[Self.M](value^))

    @staticmethod
    def client(var value: RpcClientError[Self.E, Self.B]) -> Self:
        return Self(_Client[Self.E, Self.B](value^))

    @staticmethod
    def after(var value: Self.M) -> Self:
        return Self(_After[Self.M](value^))

    def kind(self) -> Int:
        if self._arm.isa[_Before[Self.M]]():
            return 1
        if self._arm.isa[_Client[Self.E, Self.B]]():
            return 2
        return 3

    def visit[
        A: Movable & Deinitable,
        F: def(Self.M) -> A,
        G: def(RpcClientError[Self.E, Self.B]) -> A,
        H: def(Self.M) -> A,
    ](self, before: F, client: G, after: H) -> A:
        if self._arm.isa[_Before[Self.M]]():
            return before(self._arm[_Before[Self.M]].value)
        if self._arm.isa[_Client[Self.E, Self.B]]():
            return client(self._arm[_Client[Self.E, Self.B]].value)
        return after(self._arm[_After[Self.M]].value)

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


@fieldwise_init
struct RpcClientMiddlewareMemory[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var construction: EffectConstruction[
        RpcClientMiddlewareError[Self.E, Self.B, Self.M], Self.R
    ]
    var cleanup: PreparedCleanupConfig[
        RpcClientMiddlewareError[Self.E, Self.B, Self.M]
    ]
    var client: EffectConstruction[RpcClientError[Self.E, Self.B], Self.R]
    var execution: PreparedScopedExecution[RpcClientError[Self.E, Self.B]]

    @staticmethod
    def try_new(
        construction: EffectConstruction[
            RpcClientMiddlewareError[Self.E, Self.B, Self.M], Self.R
        ],
        cleanup: PreparedCleanupConfig[
            RpcClientMiddlewareError[Self.E, Self.B, Self.M]
        ],
        client: EffectConstruction[RpcClientError[Self.E, Self.B], Self.R],
        execution: PreparedScopedExecution[RpcClientError[Self.E, Self.B]],
    ) raises MemoryError -> Self:
        return Self(
            construction.try_clone(),
            cleanup.try_clone(),
            client.try_clone(),
            execution.try_clone(),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self.try_new(
            self.construction, self.cleanup, self.client, self.execution
        )


@fieldwise_init
struct _Callback[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], var Self.I
    ) thin -> Effect[Self.O, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.I]()
        require_owned_capture[Self.O]()
        require_owned_capture[Self.E]()

    @staticmethod
    def new[
        F: def(var Self.I) -> Effect[Self.O, Self.E, Self.R]
    ](
        storage: EffectConstruction[Self.E, Self.R], var callback: F
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self(
            storage.memory().reserve[F]().initialize(callback^).erase().share(),
            Self._call[F],
        )

    @staticmethod
    def _call[
        F: def(var Self.I) -> Effect[Self.O, Self.E, Self.R]
    ](owner: Pointer[UInt8, MutUnsafeUntrackedOrigin], var input: Self.I) -> Effect[
        Self.O, Self.E, Self.R
    ]:
        return owner.unsafe_bitcast[F]()[](input^)

    def call(self, var input: Self.I) -> Effect[Self.O, Self.E, Self.R]:
        return self.invoke(self.owner._unsafe_data(), input^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)


struct _Input[Q: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var value: Optional[Tuple[Self.Q, RpcCallId, RpcMetadata]]

    def __init__(
        out self,
        var request: Self.Q,
        var call: RpcCallId,
        var metadata: RpcMetadata,
    ):
        self.gate = BlockingSpinLock()
        self.value = Optional[Tuple[Self.Q, RpcCallId, RpcMetadata]](
            (request^, call^, metadata^)
        )


@fieldwise_init
struct _Recipe[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    Backend: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory & HasRpcChannel & Deinitable,
](Movable):
    var middleware: RpcClientMiddleware[
        Self.Q, Self.A, Self.B, Self.E, Self.Backend, Self.M, Self.R
    ]
    var memory: RpcClientMiddlewareMemory[Self.E, Self.Backend, Self.M, Self.R]
    var input: SharedSlot[_Input[Self.Q]]


def _before[
    E: Movable & Deinitable, B: Movable & Deinitable, M: Movable & Deinitable
](var error: M) -> RpcClientMiddlewareError[E, B, M]:
    return .before(error^)


def _client[
    E: Movable & Deinitable, B: Movable & Deinitable, M: Movable & Deinitable
](var error: RpcClientError[E, B]) -> RpcClientMiddlewareError[E, B, M]:
    return .client(error^)


def _after[
    E: Movable & Deinitable, B: Movable & Deinitable, M: Movable & Deinitable
](var error: M) -> RpcClientMiddlewareError[E, B, M]:
    return .after(error^)


@fieldwise_init
struct _BeforeMap[
    E: Movable & Deinitable, B: Movable & Deinitable, M: Movable & Deinitable
](Movable, def(var M) -> RpcClientMiddlewareError[E, B, M]):
    def __call__(
        self, var value: Self.M
    ) -> RpcClientMiddlewareError[Self.E, Self.B, Self.M]:
        return .before(value^)


@fieldwise_init
struct _ClientMap[
    E: Movable & Deinitable, B: Movable & Deinitable, M: Movable & Deinitable
](Movable, def(var RpcClientError[E, B]) -> RpcClientMiddlewareError[E, B, M]):
    def __call__(
        self, var value: RpcClientError[Self.E, Self.B]
    ) -> RpcClientMiddlewareError[Self.E, Self.B, Self.M]:
        return .client(value^)


@fieldwise_init
struct _AfterMap[
    E: Movable & Deinitable, B: Movable & Deinitable, M: Movable & Deinitable
](Movable, def(var M) -> RpcClientMiddlewareError[E, B, M]):
    def __call__(
        self, var value: Self.M
    ) -> RpcClientMiddlewareError[Self.E, Self.B, Self.M]:
        return .after(value^)


@fieldwise_init
struct _Identity[E: Movable & Deinitable](Movable, def(var E) -> E):
    def __call__(self, var value: Self.E) -> Self.E:
        return value^


struct _RawTerminal[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var value: Optional[Exit[Self.A, Self.E]]

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.value = None


def _take_raw[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](cell: SharedSlot[_RawTerminal[A, E]], mut env: R) -> Exit[A, E]:
    var pointer = cell._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            return pointer[].value.take()
    return .failure(
        FailureReason[E].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )
    )


struct _Run[
    Q: Movable & Deinitable,
    Value: Movable & Deinitable,
    B: Movable & Deinitable,
    Domain: Movable & Deinitable,
    Backend: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory & HasRpcChannel & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.B
    comptime Error = RpcClientMiddlewareError[Self.Domain, Self.Backend, Self.M]
    comptime E = FailureReason[Self.Error]
    comptime Recipe = _Recipe[
        Self.Q, Self.Value, Self.B, Self.Domain, Self.Backend, Self.M, Self.R
    ]
    comptime Before = AdmittedProgram[
        Self.Q,
        Self.M,
        Self.Error,
        Self.R,
        _BeforeMap[Self.Domain, Self.Backend, Self.M],
    ]
    comptime Client = AdmittedProgram[
        Self.Value,
        RpcClientError[Self.Domain, Self.Backend],
        Self.Error,
        Self.R,
        _ClientMap[Self.Domain, Self.Backend, Self.M],
    ]
    comptime Raw = AdmittedProgram[
        Self.Value, Self.Error, Self.Error, Self.R, _Identity[Self.Error]
    ]
    comptime After = AdmittedProgram[
        Self.B,
        Self.M,
        Self.Error,
        Self.R,
        _AfterMap[Self.Domain, Self.Backend, Self.M],
    ]
    var recipe: SharedSlot[Self.Recipe]
    var unsafe_env: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var input: Optional[Tuple[Self.Q, RpcCallId, RpcMetadata]]
    var call: Optional[RpcCallId]
    var metadata: Optional[RpcMetadata]
    var before_admission: Optional[Self.Before]
    var client_admission: Optional[Self.Client]
    var after_admission: Optional[Self.After]
    var before: Optional[Self.Before.Operation]
    var client: Optional[Self.Client.Operation]
    var raw: Self.Raw.Operation
    var raw_terminal: SharedSlot[_RawTerminal[Self.Value, Self.Error]]
    var after: Optional[Self.After.Operation]
    var phase: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Recipe]()
        # Each attached operation borrows only this canonical pending node's
        # pinned R, retained through polling and acknowledged loss retirement.

    def __init__(
        out self,
        recipe: SharedSlot[Self.Recipe],
        mut env: Self.R,
        context: RunContext,
    ) raises MemoryError:
        self.recipe = recipe.try_clone()
        self.unsafe_env = Pointer[Self.R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        )
        ref memory = recipe.value().memory
        # Each admission reserves its actual typed terminal and retains the
        # original work/cleanup authorities independently, before input claim.
        self.before_admission = Self.Before.admit(
            memory.construction,
            memory.cleanup,
            _BeforeMap[Self.Domain, Self.Backend, Self.M](),
            context,
            memory.construction.memory(),
        )
        self.client_admission = Self.Client.admit(
            memory.construction,
            memory.cleanup,
            _ClientMap[Self.Domain, Self.Backend, Self.M](),
            context,
            memory.construction.memory(),
        )
        var raw = Self.Raw.admit(
            memory.construction,
            memory.cleanup,
            _Identity[Self.Error](),
            context,
            memory.construction.memory(),
        )
        self.after_admission = Self.After.admit(
            memory.construction,
            memory.cleanup,
            _AfterMap[Self.Domain, Self.Backend, Self.M](),
            context,
            memory.construction.memory(),
        )
        self.raw_terminal = (
            memory.construction.memory()
            .reserve[_RawTerminal[Self.Value, Self.Error]]()
            .initialize(_RawTerminal[Self.Value, Self.Error]())
            .share()
        )
        var source = Effect[
            Self.Value, Self.Error, Self.R
        ].leaf_reason_with_storage[
            SharedSlot[_RawTerminal[Self.Value, Self.Error]],
            _take_raw[Self.Value, Self.Error, Self.R],
        ](
            memory.construction, self.raw_terminal.try_clone()
        )
        source = source^.uninterruptible_with_storage(memory.construction)
        if source._refusal:
            raise source._refusal.value().copy()
        self.raw = raw^._unsafe_attach(source^, env)
        self.input = None
        self.call = None
        self.metadata = None
        self.before = None
        self.client = None
        self.after = None
        self.phase = 0
        var input = recipe.value().input._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=input[].gate)):
            if input[].value:
                self.input = input[].value.take()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.phase == 0 and self.before:
            self.before.value().request_interrupt()
        elif self.phase == 1 and self.client:
            self.client.value().request_interrupt()
        elif self.phase == 2:
            self.raw.request_interrupt()
        elif self.phase == 3 and self.after:
            self.after.value().request_interrupt()

    def _publish_raw(mut self, var result: Exit[Self.Value, Self.Error]):
        var pointer = self.raw_terminal._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            pointer[].value = result^
        self.phase = 2

    def _capacity(
        mut self, error: MemoryError
    ) -> Optional[Exit[Self.B, Self.Error]]:
        self.phase = 4
        return Exit[Self.B, Self.Error].failure(
            Self.E.expected(
                self.recipe.value().memory.construction.capacity_error(error)
            )
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.B, Self.Error]]:
        comptime assert (
            Self.R.Channel.Error == Self.Backend
        ), "middleware backend must match selected channel"
        if self.phase == 4:
            return None
        ref selected = self.recipe.value().memory
        if self.phase == 0:
            if not self.before:
                if not self.input:
                    self._publish_raw(
                        Exit[Self.Value, Self.Error].failure(
                            Self.E.expected(
                                Self.Error.client(
                                    RpcClientError[
                                        Self.Domain, Self.Backend
                                    ].input_consumed()
                                )
                            )
                        )
                    )
                else:
                    var request, call, metadata = self.input.take()
                    self.call = call^
                    self.metadata = metadata^
                    var program = self.recipe.value().middleware.before.call(
                        request^
                    )
                    try:
                        PreparedExitMapper[Self.Error].validate_bound(
                            selected.cleanup, program._unsafe_cleanup_bound
                        )
                    except error:
                        return self._capacity(error)
                    self.before = self.before_admission.take()._unsafe_attach(
                        program^, self.unsafe_env[]
                    )
            if self.phase == 0:
                var outcome = self.before.value().poll(context)
                if not outcome:
                    return None
                var completed = outcome.take()
                var request: Optional[Self.Q] = None
                try:
                    request = Optional[Self.Q](value=completed^.take())
                except reason:
                    self._publish_raw(
                        Exit[Self.Value, Self.Error].failure(reason^)
                    )
                self.before = None
                if self.phase == 0:
                    var program = self.recipe.value().middleware.client.call[
                        Self.R
                    ](
                        selected.client,
                        selected.execution,
                        request.take(),
                        self.call.take(),
                        self.metadata.take(),
                    )
                    try:
                        PreparedExitMapper[Self.Error].validate_bound(
                            selected.cleanup, program._unsafe_cleanup_bound
                        )
                    except error:
                        return self._capacity(error)
                    self.client = self.client_admission.take()._unsafe_attach(
                        program^, self.unsafe_env[]
                    )
                    self.phase = 1
        if self.phase == 1:
            var outcome = self.client.value().poll(context)
            if not outcome:
                return None
            self._publish_raw(outcome.take())
            self.client = None
        if self.phase == 2:
            var outcome = self.raw.poll(context)
            if not outcome:
                return None
            var completed = outcome.take()
            var value: Self.Value
            try:
                value = completed^.take()
            except reason:
                self.phase = 4
                return Exit[Self.B, Self.Error].failure(reason^)
            var program = self.recipe.value().middleware.after.call(value^)
            try:
                PreparedExitMapper[Self.Error].validate_bound(
                    selected.cleanup, program._unsafe_cleanup_bound
                )
            except error:
                return self._capacity(error)
            self.after = self.after_admission.take()._unsafe_attach(
                program^, self.unsafe_env[]
            )
            self.phase = 3
        var outcome = self.after.value().poll(context)
        if not outcome:
            return None
        self.phase = 4
        return outcome.take()

    def settle_driver_loss(mut self) -> Self.E:
        var failure: Optional[Self.E] = None
        if self.phase == 0 and self.before:
            var result = self.before.value().settle_driver_loss_outcome()
            try:
                _ = result^.take()
            except reason:
                failure = reason^
        elif self.phase == 1 and self.client:
            var result = self.client.value().settle_driver_loss_outcome()
            try:
                _ = result^.take()
            except reason:
                failure = reason^
        elif self.phase == 2:
            var result = self.raw.settle_driver_loss_outcome()
            try:
                _ = result^.take()
            except reason:
                failure = reason^
        elif self.phase == 3 and self.after:
            var result = self.after.value().settle_driver_loss_outcome()
            try:
                _ = result^.take()
            except reason:
                failure = reason^
        self.phase = 4
        return failure.take() if failure else self.driver_lost()


def _start[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    Backend: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory & HasRpcChannel & Deinitable,
](
    recipe: SharedSlot[_Recipe[Q, A, B, E, Backend, M, R]],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _Run[Q, A, B, E, Backend, M, R] where (
    R.Channel.Error == Backend
):
    return _Run[Q, A, B, E, Backend, M, R](recipe, env, context)


@fieldwise_init
struct RpcClientMiddleware[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    Backend: Movable & Deinitable,
    M: Movable & Deinitable,
    R: HasMemory & HasRpcChannel & Deinitable,
](Movable):
    var client: RpcClient[Self.Q, Self.A, Self.E, Self.Backend]
    var before: _Callback[Self.Q, Self.Q, Self.M, Self.R]
    var after: _Callback[Self.A, Self.B, Self.M, Self.R]

    @staticmethod
    def new[
        F: def(var Self.Q) -> Effect[Self.Q, Self.M, Self.R],
        G: def(var Self.A) -> Effect[Self.B, Self.M, Self.R],
    ](
        storage: EffectConstruction[Self.M, Self.R],
        var client: RpcClient[Self.Q, Self.A, Self.E, Self.Backend],
        var before: F,
        var after: G,
    ) raises MemoryError -> Self:
        return Self(
            client^,
            _Callback[Self.Q, Self.Q, Self.M, Self.R].new(storage, before^),
            _Callback[Self.A, Self.B, Self.M, Self.R].new(storage, after^),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.client.try_clone(),
            self.before.try_clone(),
            self.after.try_clone(),
        )

    def call_with_storage(
        self,
        memory: RpcClientMiddlewareMemory[Self.E, Self.Backend, Self.M, Self.R],
        var request: Self.Q,
        var call: RpcCallId,
        var metadata: RpcMetadata,
    ) -> Effect[
        Self.B, RpcClientMiddlewareError[Self.E, Self.Backend, Self.M], Self.R
    ] where (Self.R.Channel.Error == Self.Backend):
        comptime Recipe = _Recipe[
            Self.Q, Self.A, Self.B, Self.E, Self.Backend, Self.M, Self.R
        ]
        try:
            var input = (
                memory.construction.memory()
                .reserve[_Input[Self.Q]]()
                .initialize(_Input[Self.Q](request^, call^, metadata^))
                .share()
            )
            var recipe = (
                memory.construction.memory()
                .reserve[Recipe]()
                .initialize(
                    Recipe(self.try_clone(), memory.try_clone(), input^)
                )
                .share()
            )
            var result = Effect[
                Self.B,
                RpcClientMiddlewareError[Self.E, Self.Backend, Self.M],
                Self.R,
            ].pending_reason_with_storage[
                SharedSlot[Recipe],
                _Run[
                    Self.Q, Self.A, Self.B, Self.E, Self.Backend, Self.M, Self.R
                ],
                _start[
                    Self.Q, Self.A, Self.B, Self.E, Self.Backend, Self.M, Self.R
                ],
            ](
                memory.construction, recipe^
            )
            result._unsafe_cleanup_bound = memory.cleanup.retained_entries()
            return result^
        except error:
            return .construction_refused(memory.construction, error^)

    def call(
        self,
        memory: RpcClientMiddlewareMemory[Self.E, Self.Backend, Self.M, Self.R],
        var request: Self.Q,
        var call: RpcCallId,
        var metadata: RpcMetadata,
    ) -> Effect[
        Self.B, RpcClientMiddlewareError[Self.E, Self.Backend, Self.M], Self.R
    ] where (Self.R.Channel.Error == Self.Backend):
        return self.call_with_storage(memory, request^, call^, metadata^)
