"""Selected service operations whose provider failures are mapped at their own typed boundary.

Matches `crates/effect/src/service.rs`:
- `ServiceOperationFactory`: typed factory contract for provider operations.
- `ServiceOperation`: describes receiver Effect, synchronous Result, or pending
  operation; maps only its provider error `P -> E` at the typed boundary.
- `ServiceResource`: describes provider-typed acquisition and disposal; registers
  exactly one finalizer in the selection's owner scope and maps provider errors
  consistently while preserving primary outcomes.
- `ServiceBindable`: uniform typed bind contract for provider operations,
  provider resources, and ordinary application Effects/Resources (which retain
  their original application error channel without double-mapping).
- `ServiceContext`: owns the selected receiver `S`, mapper, and lexical scope
  without copying `S`.
- `ServiceBody`: admits retained mapper storage BEFORE selecting the receiver
  or entering the scoped body.
"""
from std.builtin.rebind import rebind, rebind_var
from .capture import UnsafeAuditedCapture, require_owned_capture
from .computation import Effect, EffectConstruction, HasMemory, Exit
from .outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from ..memory.cleanup import PreparedCleanupConfig
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ..runtime.poll import PendingOperation, RunContext
from ..scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ..scope.child import map_program
from ..scope.execution import PreparedScopedExecution
from ..scope.owner import ResourceValue
from ..scope.resource import (
    ResourceBinding,
    _OwnedEffectAcquire,
    _ReleaseEnvironment,
)
from ..scope.scoped import scoped_with_storage
from ..scope.shared import SharedScope


@fieldwise_init
struct _ErasedProviderMap[P: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, def(var P) -> E
):
    var owner: SharedErasedLease
    var apply: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], var Self.P
    ) thin -> Self.E

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Paired exclusively with an audited SharedSlot[M] at selection time.
        require_owned_capture[Self.P]()
        require_owned_capture[Self.E]()

    def __call__(self, var error: Self.P) -> Self.E:
        return self.apply(self.owner._unsafe_data(), error^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.apply)


def _apply_typed_mapper[
    From: Movable & Deinitable,
    ExpectedFrom: Movable & Deinitable,
    To: Movable & Deinitable,
    ExpectedTo: Movable & Deinitable,
    M: def(var ExpectedFrom) -> ExpectedTo,
](raw: Pointer[UInt8, MutUnsafeUntrackedOrigin], var error: From) -> To:
    comptime assert (
        From == ExpectedFrom and To == ExpectedTo
    ), "provider error mapper roles must match"
    ref mapper = raw.unsafe_bitcast[M]()[]
    return rebind_var[To](mapper(rebind_var[ExpectedFrom](error^)))


def _apply_erased_map[
    P: Movable & Deinitable, E: Movable & Deinitable
](mapper: _ErasedProviderMap[P, E], var error: P,) -> E:
    return mapper(error^)


def _map_provider_error[
    A: Movable & Deinitable,
    P: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    var program: Effect[A, P, R],
    mapper: _ErasedProviderMap[P, E],
    storage: EffectConstruction[E, R],
    cleanup: Optional[PreparedCleanupConfig[E]],
) -> Effect[A, E, R]:
    """Map provider failure P -> E once, preserving defects, interruption, and cleanups.
    """
    try:
        if cleanup:
            var storage_mem = storage.memory().try_clone()
            var retained = program._try_clone_preserving_refusal(storage_mem)
            return map_program[A, P, E, R, _ErasedProviderMap[P, E]](
                retained^,
                storage,
                cleanup.value(),
                mapper.try_clone(),
            )
        return program^.map_error_with_storage[
            _ErasedProviderMap[P, E],
            E,
            _apply_erased_map[P, E],
        ](storage, mapper.try_clone())
    except error:
        return .construction_refused(storage, error^)


# ---------------------------------------------------------------------------
# ServiceOperationFactory & built-in operation adapters
# ---------------------------------------------------------------------------


trait ServiceOperationFactory(Deinitable, Movable):
    """Typed factory contract for selected-service provider operations."""

    comptime Service: Movable & Deinitable
    comptime Value: Movable & Deinitable
    comptime ProviderError: Movable & Deinitable
    comptime Environment: HasMemory & Deinitable

    def select[
        E: Movable & Deinitable
    ](
        deinit self,
        service: Self.Service,
        mapper: _ErasedProviderMap[Self.ProviderError, E],
        cleanup: Optional[PreparedCleanupConfig[E]],
        storage: EffectConstruction[E, Self.Environment],
    ) -> Effect[Self.Value, E, Self.Environment]:
        ...


@fieldwise_init
struct _EffectOpFactory[
    S: Movable & Deinitable,
    A: Movable & Deinitable,
    P: Movable & Deinitable,
    R: HasMemory & Deinitable,
    O: def(S) -> Effect[A, P, R],
](ServiceOperationFactory, UnsafeAuditedCapture):
    comptime Service = Self.S
    comptime Value = Self.A
    comptime ProviderError = Self.P
    comptime Environment = Self.R
    var operation: Self.O

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.O]()

    def select[
        E: Movable & Deinitable
    ](
        deinit self,
        service: Self.S,
        mapper: _ErasedProviderMap[Self.P, E],
        cleanup: Optional[PreparedCleanupConfig[E]],
        storage: EffectConstruction[E, Self.R],
    ) -> Effect[Self.A, E, Self.R]:
        return _map_provider_error[Self.A, Self.P, E, Self.R](
            self.operation(service),
            mapper,
            storage,
            cleanup,
        )


@fieldwise_init
struct _SyncOpFactory[
    S: Movable & Deinitable,
    A: Movable & Deinitable,
    P: Movable & Deinitable,
    R: HasMemory & Deinitable,
    X: Movable & Deinitable,
    O: def(S) -> Outcome[A, X],
    N: def(var X) -> P,
](ServiceOperationFactory, UnsafeAuditedCapture):
    comptime Service = Self.S
    comptime Value = Self.A
    comptime ProviderError = Self.P
    comptime Environment = Self.R
    var operation: Self.O
    var on_error: Self.N

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.X]()
        require_owned_capture[Self.O]()
        require_owned_capture[Self.N]()

    def select[
        E: Movable & Deinitable
    ](
        deinit self,
        service: Self.S,
        mapper: _ErasedProviderMap[Self.P, E],
        cleanup: Optional[PreparedCleanupConfig[E]],
        storage: EffectConstruction[E, Self.R],
    ) -> Effect[Self.A, E, Self.R]:
        var raw = self.operation(service)
        var outcome: Outcome[Self.A, E]
        try:
            outcome = Outcome[Self.A, E].success(raw^.take())
        except native_err:
            var provider_err = self.on_error(native_err^)
            outcome = Outcome[Self.A, E].failure(mapper(provider_err^))
        return Effect[Self.A, E, Self.R].from_result_once_with_storage(
            storage, outcome^
        )


struct _MappedPendingOp[
    Value: Movable & Deinitable,
    X: Movable & Deinitable,
    P: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    Op: PendingOperation,
    N: def(var X) -> P,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var inner: Self.Op
    var on_error: Self.N
    var mapper: _ErasedProviderMap[Self.P, Self.ErrorType]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.X]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.ErrorType]()
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.N]()

    def __init__(
        out self,
        var inner: Self.Op,
        var on_error: Self.N,
        var mapper: _ErasedProviderMap[Self.P, Self.ErrorType],
    ):
        self.inner = inner^
        self.on_error = on_error^
        self.mapper = mapper^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        comptime assert Self.Op.A == Self.Value and Self.Op.E == Self.X, (
            "native pending operation roles must match"
            " ServiceOperation.try_future"
        )
        var polled = self.inner.poll(context)
        if not polled:
            return None
        var raw = polled.take()
        try:
            var value = rebind_var[Self.Value](raw^.take())
            return Outcome[Self.A, Self.E].success(value^)
        except native_err:
            var typed_err = rebind_var[Self.X](native_err^)
            var provider_err = self.on_error(typed_err^)
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(self.mapper(provider_err^))
            )

    def request_interrupt(mut self):
        self.inner.request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


@fieldwise_init
struct _FutureOpState[
    Value: Movable & Deinitable,
    X: Movable & Deinitable,
    P: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    Op: PendingOperation,
    N: def(var X) -> P,
](Movable, UnsafeAuditedCapture):
    var op: Optional[
        _MappedPendingOp[
            Self.Value, Self.X, Self.P, Self.ErrorType, Self.Op, Self.N
        ]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            _MappedPendingOp[
                Self.Value, Self.X, Self.P, Self.ErrorType, Self.Op, Self.N
            ]
        ]()


struct _OnceFutureOp[
    Value: Movable & Deinitable,
    X: Movable & Deinitable,
    P: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    Op: PendingOperation,
    N: def(var X) -> P,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var inner: Optional[
        _MappedPendingOp[
            Self.Value, Self.X, Self.P, Self.ErrorType, Self.Op, Self.N
        ]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            _MappedPendingOp[
                Self.Value, Self.X, Self.P, Self.ErrorType, Self.Op, Self.N
            ]
        ]()

    def __init__(
        out self,
        var inner: Optional[
            _MappedPendingOp[
                Self.Value, Self.X, Self.P, Self.ErrorType, Self.Op, Self.N
            ]
        ],
    ):
        self.inner = inner^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self.inner:
            return Outcome[Self.A, Self.E].failure(
                Self.E.defected(
                    Defect.library(LibraryDefect.FutureFactoryConsumed)
                )
            )
        return self.inner.value().poll(context)

    def request_interrupt(mut self):
        if self.inner:
            self.inner.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


def _start_once_future[
    A: Movable & Deinitable,
    X: Movable & Deinitable,
    P: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Op: PendingOperation,
    N: def(var X) -> P,
](
    state: SharedSlot[_FutureOpState[A, X, P, E, Op, N]],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _OnceFutureOp[A, X, P, E, Op, N]:
    var ptr = state._unsafe_mut_pointer()
    if ptr[].op:
        return _OnceFutureOp[A, X, P, E, Op, N](ptr[].op.take())
    return _OnceFutureOp[A, X, P, E, Op, N](None)


@fieldwise_init
struct _FutureOpFactory[
    S: Movable & Deinitable,
    A: Movable & Deinitable,
    P: Movable & Deinitable,
    R: HasMemory & Deinitable,
    X: Movable & Deinitable,
    Op: PendingOperation,
    O: def(S) -> Op,
    N: def(var X) -> P,
](ServiceOperationFactory, UnsafeAuditedCapture):
    comptime Service = Self.S
    comptime Value = Self.A
    comptime ProviderError = Self.P
    comptime Environment = Self.R
    var operation: Self.O
    var on_error: Self.N

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.X]()
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.O]()
        require_owned_capture[Self.N]()

    def select[
        E: Movable & Deinitable
    ](
        deinit self,
        service: Self.S,
        mapper: _ErasedProviderMap[Self.P, E],
        cleanup: Optional[PreparedCleanupConfig[E]],
        storage: EffectConstruction[E, Self.R],
    ) -> Effect[Self.A, E, Self.R]:
        comptime assert (
            Self.Op.A == Self.A and Self.Op.E == Self.X
        ), "ServiceOperation.try_future op must match A and X"
        try:
            var op = self.operation(service)
            var wrapped = _MappedPendingOp[
                Self.A, Self.X, Self.P, E, Self.Op, Self.N
            ](
                op^,
                self.on_error^,
                mapper.try_clone(),
            )
            var slot = (
                storage.memory()
                .reserve[
                    _FutureOpState[Self.A, Self.X, Self.P, E, Self.Op, Self.N]
                ]()
                .initialize(
                    _FutureOpState[Self.A, Self.X, Self.P, E, Self.Op, Self.N](
                        wrapped^
                    )
                )
                .share()
            )
            return Effect[Self.A, E, Self.R].pending_reason_with_storage[
                SharedSlot[
                    _FutureOpState[Self.A, Self.X, Self.P, E, Self.Op, Self.N]
                ],
                _OnceFutureOp[Self.A, Self.X, Self.P, E, Self.Op, Self.N],
                _start_once_future[
                    Self.A, Self.X, Self.P, E, Self.R, Self.Op, Self.N
                ],
            ](storage, slot^)
        except error:
            return .construction_refused(storage, error^)


# ---------------------------------------------------------------------------
# ServiceOperation & ServiceResource
# ---------------------------------------------------------------------------


@fieldwise_init
struct ServiceOperation[
    S: Movable & Deinitable,
    A: Movable & Deinitable,
    P: Movable & Deinitable,
    R: HasMemory & Deinitable,
    O: ServiceOperationFactory,
](Movable, UnsafeAuditedCapture):
    """Provider operation bound once inside a selected service body."""

    var _factory: Self.O

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.O.Service == Self.S
            and Self.O.Value == Self.A
            and Self.O.ProviderError == Self.P
            and Self.O.Environment == Self.R
        ), "ServiceOperation factory roles must match"
        require_owned_capture[Self.S]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.O]()

    @staticmethod
    def new[
        Op: def(Self.S) -> Effect[Self.A, Self.P, Self.R]
    ](
        var operation: Op,
    ) -> ServiceOperation[
        Self.S,
        Self.A,
        Self.P,
        Self.R,
        _EffectOpFactory[Self.S, Self.A, Self.P, Self.R, Op],
    ]:
        return ServiceOperation[
            Self.S,
            Self.A,
            Self.P,
            Self.R,
            _EffectOpFactory[Self.S, Self.A, Self.P, Self.R, Op],
        ](_EffectOpFactory[Self.S, Self.A, Self.P, Self.R, Op](operation^))

    @staticmethod
    def try_sync[
        X: Movable & Deinitable,
        Op: def(Self.S) -> Outcome[Self.A, X],
        OnErr: def(var X) -> Self.P,
    ](
        var operation: Op,
        var on_error: OnErr,
    ) -> ServiceOperation[
        Self.S,
        Self.A,
        Self.P,
        Self.R,
        _SyncOpFactory[Self.S, Self.A, Self.P, Self.R, X, Op, OnErr],
    ]:
        return ServiceOperation[
            Self.S,
            Self.A,
            Self.P,
            Self.R,
            _SyncOpFactory[Self.S, Self.A, Self.P, Self.R, X, Op, OnErr],
        ](
            _SyncOpFactory[Self.S, Self.A, Self.P, Self.R, X, Op, OnErr](
                operation^, on_error^
            )
        )

    @staticmethod
    def try_future[
        X: Movable & Deinitable,
        Pend: PendingOperation,
        Op: def(Self.S) -> Pend,
        OnErr: def(var X) -> Self.P,
    ](
        var operation: Op,
        var on_error: OnErr,
    ) -> ServiceOperation[
        Self.S,
        Self.A,
        Self.P,
        Self.R,
        _FutureOpFactory[Self.S, Self.A, Self.P, Self.R, X, Pend, Op, OnErr],
    ]:
        return ServiceOperation[
            Self.S,
            Self.A,
            Self.P,
            Self.R,
            _FutureOpFactory[
                Self.S, Self.A, Self.P, Self.R, X, Pend, Op, OnErr
            ],
        ](
            _FutureOpFactory[
                Self.S, Self.A, Self.P, Self.R, X, Pend, Op, OnErr
            ](operation^, on_error^)
        )

    def select[
        E: Movable & Deinitable, M: def(var Self.P) -> E
    ](
        deinit self,
        service: Self.S,
        mapper: SharedSlot[M],
        cleanup: Optional[PreparedCleanupConfig[E]],
        storage: EffectConstruction[E, Self.R],
    ) -> Effect[Self.A, E, Self.R]:
        comptime assert (
            Self.O.Service == Self.S
            and Self.O.Value == Self.A
            and Self.O.ProviderError == Self.P
            and Self.O.Environment == Self.R
        ), "ServiceOperation factory roles must match"
        try:
            var erased = _ErasedProviderMap[Self.O.ProviderError, E](
                mapper.try_clone().erase(),
                _apply_typed_mapper[Self.O.ProviderError, Self.P, E, E, M],
            )
            var selected = self._factory^.select[E](
                rebind[Self.O.Service](service),
                erased,
                cleanup,
                rebind[EffectConstruction[E, Self.O.Environment]](storage),
            )
            return rebind_var[Effect[Self.A, E, Self.R]](selected^)
        except error:
            return .construction_refused(storage, error^)


@fieldwise_init
struct _ServiceResourceRelease[
    T: Movable & Deinitable,
    P: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    D: def(var T) -> Effect[NoneType, P, R],
](Movable, UnsafeAuditedCapture):
    var release: Self.D
    var mapper: _ErasedProviderMap[Self.P, Self.E]
    var storage: EffectConstruction[Self.E, Self.R]
    var cleanup: Optional[PreparedCleanupConfig[Self.E]]
    var env_slot: SharedSlot[_ReleaseEnvironment[NoneType, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.D]()


def _run_service_resource_release[
    T: Movable & Deinitable,
    P: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    D: def(var T) -> Effect[NoneType, P, R],
](
    capture: _ServiceResourceRelease[T, P, E, R, D],
    var value: T,
    primary: PrimaryOutcome[E],
) raises FailureReason[E] -> _OwnedEffectAcquire[NoneType, NoneType, E, R]:
    var program = _map_provider_error[NoneType, P, E, R](
        capture.release(value^),
        capture.mapper,
        capture.storage,
        capture.cleanup,
    )
    try:
        return _OwnedEffectAcquire[NoneType, NoneType, E, R](
            program^, capture.env_slot.try_clone()
        )
    except error:
        raise FailureReason[E].expected(capture.storage._on_memory(error))


@fieldwise_init
struct ServiceResource[
    S: Movable & Deinitable,
    T: Movable & Deinitable,
    P: Movable & Deinitable,
    R: HasMemory & Deinitable,
    O: def(S) -> Effect[T, P, R],
    D: def(var T) -> Effect[NoneType, P, R],
](Movable, UnsafeAuditedCapture):
    """Selected resource with provider-typed acquisition and disposal."""

    var acquire: Self.O
    var release: Self.D

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.O]()
        require_owned_capture[Self.D]()

    @staticmethod
    def new(var acquire: Self.O, var release: Self.D) -> Self:
        return Self(acquire^, release^)

    def selected[
        E: Movable & Deinitable, M: def(var Self.P) -> E
    ](
        deinit self,
        service: Self.S,
        mapper: SharedSlot[M],
        scope: SharedScope[E],
        storage: EffectConstruction[E, Self.R],
        cleanup: Optional[PreparedCleanupConfig[E]],
        var release_env: Self.R,
    ) -> Effect[ResourceValue[Self.T], E, Self.R]:
        """Map acquisition and release consistently and register one finalizer in scope.
        """
        try:
            var erased = _ErasedProviderMap[Self.P, E](
                mapper.try_clone().erase(),
                _apply_typed_mapper[Self.P, Self.P, E, E, M],
            )
            var acquired_effect = _map_provider_error[
                Self.T, Self.P, E, Self.R
            ](
                self.acquire(service),
                erased,
                storage,
                cleanup,
            )
            var release_cleanup: Optional[PreparedCleanupConfig[E]] = None
            var scope_cleanup: Optional[PreparedCleanupConfig[E]] = None
            if cleanup:
                release_cleanup = cleanup.value().try_clone()
                scope_cleanup = cleanup.value().try_clone()
            var env_holder = (
                storage.memory().reserve[NoneType]().initialize(None).share()
            )
            var env_slot = (
                storage.memory()
                .reserve[_ReleaseEnvironment[NoneType, Self.R]]()
                .initialize(
                    _ReleaseEnvironment[NoneType, Self.R](
                        env_holder^, release_env^
                    )
                )
                .share()
            )
            var rel_capture = (
                storage.memory()
                .reserve[
                    _ServiceResourceRelease[Self.T, Self.P, E, Self.R, Self.D]
                ]()
                .initialize(
                    _ServiceResourceRelease[Self.T, Self.P, E, Self.R, Self.D](
                        self.release^,
                        erased^,
                        storage.try_clone(),
                        release_cleanup^,
                        env_slot^,
                    )
                )
                .share()
            )
            return _acquire_effect_in_scope_shared_with_storage[
                _ServiceResourceRelease[Self.T, Self.P, E, Self.R, Self.D],
                Self.T,
                E,
                Self.R,
                _OwnedEffectAcquire[NoneType, NoneType, E, Self.R],
                _run_service_resource_release[
                    Self.T, Self.P, E, Self.R, Self.D
                ],
            ](storage, acquired_effect^, rel_capture, scope, scope_cleanup^)
        except error:
            return .construction_refused(storage, error^)


# ---------------------------------------------------------------------------
# ServiceBindable trait & ServiceContext
# ---------------------------------------------------------------------------


trait ServiceBindable(Deinitable, Movable):
    """Typed selected-service bind contract: maps only provider operations."""

    comptime Service: Movable & Deinitable
    comptime ProviderError: Movable & Deinitable
    comptime AppError: Movable & Deinitable
    comptime Environment: HasMemory & Deinitable
    comptime Value: Movable & Deinitable

    def selected(
        deinit self,
        service: Self.Service,
        mapper: _ErasedProviderMap[Self.ProviderError, Self.AppError],
        scope: SharedScope[Self.AppError],
        storage: EffectConstruction[Self.AppError, Self.Environment],
        cleanup: Optional[PreparedCleanupConfig[Self.AppError]],
    ) -> Effect[Self.Value, Self.AppError, Self.Environment]:
        ...


@fieldwise_init
struct ApplicationEffect[
    S: Movable & Deinitable,
    A: Movable & Deinitable,
    P: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](ServiceBindable, UnsafeAuditedCapture):
    """Wrap an ordinary Effect[A, E, R] so its application error is never provider-mapped.
    """

    comptime Service = Self.S
    comptime ProviderError = Self.P
    comptime AppError = Self.E
    comptime Environment = Self.R
    comptime Value = Self.A
    var program: Effect[Self.A, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.E]()

    def selected(
        deinit self,
        service: Self.S,
        mapper: _ErasedProviderMap[Self.P, Self.E],
        scope: SharedScope[Self.E],
        storage: EffectConstruction[Self.E, Self.R],
        cleanup: Optional[PreparedCleanupConfig[Self.E]],
    ) -> Effect[Self.A, Self.E, Self.R]:
        return self.program^


struct ServiceContext[
    S: Movable & Deinitable,
    P: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var P) -> E,
](Movable, UnsafeAuditedCapture):
    """Typed context of one service selection; borrows its owned receiver S."""

    var _service: Self.S
    var _mapper: SharedSlot[Self.M]
    var _scope: SharedScope[Self.E]
    var _construction: EffectConstruction[Self.E, Self.R]
    var _cleanup: Optional[PreparedCleanupConfig[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.M]()

    def __init__(
        out self,
        var service: Self.S,
        var mapper: SharedSlot[Self.M],
        var scope: SharedScope[Self.E],
        var construction: EffectConstruction[Self.E, Self.R],
        var cleanup: Optional[PreparedCleanupConfig[Self.E]] = None,
    ):
        self._service = service^
        self._mapper = mapper^
        self._scope = scope^
        self._construction = construction^
        self._cleanup = cleanup^

    def service(ref self) -> ref[self] Self.S:
        """Borrow the owned service receiver without hidden copies."""
        return self._service

    def scope(ref self) -> ref[self] SharedScope[Self.E]:
        return self._scope

    def construction(ref self) -> ref[self] EffectConstruction[Self.E, Self.R]:
        return self._construction

    def cooperate(self, context: RunContext) -> Bool:
        """Observe cooperative cancellation at a body boundary."""
        return not context.interrupted()

    def bind_effect[
        A: Movable & Deinitable
    ](
        self,
        var program: Effect[A, Self.E, Self.R],
    ) -> Effect[
        A, Self.E, Self.R
    ]:
        """Bind an ordinary application Effect without applying the provider mapper.
        """
        return program^

    def bind_operation[
        A: Movable & Deinitable, O: ServiceOperationFactory
    ](
        self,
        var operation: ServiceOperation[Self.S, A, Self.P, Self.R, O],
    ) -> Effect[A, Self.E, Self.R]:
        """Bind a provider ServiceOperation, mapping only P -> E."""
        try:
            var cleanup: Optional[PreparedCleanupConfig[Self.E]] = None
            if self._cleanup:
                cleanup = self._cleanup.value().try_clone()
            return operation^.select[Self.E, Self.M](
                self._service,
                self._mapper,
                cleanup,
                self._construction,
            )
        except error:
            return .construction_refused(self._construction, error^)

    def bind_resource[
        T: Movable & Deinitable,
        O: def(Self.S) -> Effect[T, Self.P, Self.R],
        D: def(var T) -> Effect[NoneType, Self.P, Self.R],
    ](
        self,
        var resource: ServiceResource[Self.S, T, Self.P, Self.R, O, D],
        var release_env: Self.R,
    ) -> Effect[ResourceValue[T], Self.E, Self.R]:
        """Bind a provider ServiceResource into this selection's owner scope."""
        try:
            var cleanup: Optional[PreparedCleanupConfig[Self.E]] = None
            if self._cleanup:
                cleanup = self._cleanup.value().try_clone()
            return resource^.selected[Self.E, Self.M](
                self._service,
                self._mapper,
                self._scope,
                self._construction,
                cleanup,
                release_env^,
            )
        except error:
            return .construction_refused(self._construction, error^)

    def bind_application_resource[
        C: Movable & Deinitable,
        T: Movable & Deinitable,
        RelOp: PendingOperation,
        rel_fn: def(C, var T, PrimaryOutcome[Self.E]) thin raises FailureReason[
            Self.E
        ] -> RelOp,
    ](
        self,
        binding: ResourceBinding[C, T, Self.E, Self.R, RelOp, rel_fn],
    ) -> Effect[ResourceValue[T], Self.E, Self.R]:
        """Register an existing application ResourceBinding in this scope without remapping.
        """
        return binding.acquire_scoped_with_storage(
            self._construction, self._scope
        )

    def bind[
        B: ServiceBindable
    ](
        self,
        var bindable: B,
    ) -> Effect[B.Value, Self.E, Self.R] where (
        B.Service == Self.S
        and B.ProviderError == Self.P
        and B.AppError == Self.E
        and B.Environment == Self.R
    ):
        """Bind any ServiceBindable through its typed adapter."""
        try:
            var cleanup: Optional[PreparedCleanupConfig[Self.E]] = None
            if self._cleanup:
                cleanup = self._cleanup.value().try_clone()
            var erased = _ErasedProviderMap[B.ProviderError, B.AppError](
                self._mapper.try_clone().erase(),
                _apply_typed_mapper[
                    B.ProviderError, Self.P, B.AppError, Self.E, Self.M
                ],
            )
            var eff = bindable^.selected(
                rebind[B.Service](self._service),
                erased,
                rebind[SharedScope[B.AppError]](self._scope),
                rebind[EffectConstruction[B.AppError, B.Environment]](
                    self._construction
                ),
                rebind_var[Optional[PreparedCleanupConfig[B.AppError]]](
                    cleanup^
                ),
            )
            return rebind_var[Effect[B.Value, Self.E, Self.R]](eff^)
        except error:
            return .construction_refused(self._construction, error^)


# ---------------------------------------------------------------------------
# ServiceBody: pre-admitted mapper selection & scoped body execution
# ---------------------------------------------------------------------------


@fieldwise_init
struct _SelectCapture[
    S: Movable & Deinitable,
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var P) -> E,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var mapper: SharedSlot[Self.M]
    var construction: EffectConstruction[Self.E, Self.R]
    var execution: PreparedScopedExecution[Self.E]
    var capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.M]()
        require_owned_capture[Self.C]()


def _enter_selected[
    S: Movable & Deinitable,
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var P) -> E,
    C: Movable & Deinitable,
    body: def(
        C,
        var S,
        SharedSlot[M],
        EffectConstruction[E, R],
        PreparedScopedExecution[E],
    ) thin -> Effect[A, E, R],
](
    ctx: _SelectCapture[S, P, A, E, R, M, C], var service: S, mut env: R
) -> Effect[A, E, R]:
    try:
        return body(
            ctx.capture.value(),
            service^,
            ctx.mapper.try_clone(),
            ctx.construction.try_clone(),
            ctx.execution.try_clone(),
        )
    except error:
        return .construction_refused(ctx.construction, error^)


@fieldwise_init
struct _BodyRunInput[
    S: Movable & Deinitable,
    P: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var P) -> E,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var service: Optional[Self.S]
    var mapper: SharedSlot[Self.M]
    var construction: EffectConstruction[Self.E, Self.R]
    var cleanup: Optional[PreparedCleanupConfig[Self.E]]
    var capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.M]()
        require_owned_capture[Self.C]()


def _run_service_body[
    S: Movable & Deinitable,
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    M: def(var P) -> E,
    C: Movable & Deinitable,
    factory: def(C, var ServiceContext[S, P, E, R, M], mut R) thin -> Effect[
        A, E, R
    ],
](
    input: SharedSlot[_BodyRunInput[S, P, E, R, M, C]],
    scope: SharedScope[E],
    mut env: R,
) raises FailureReason[E] -> Effect[A, E, R]:
    var ptr = input._unsafe_mut_pointer()
    if not ptr[].service:
        return .die_with_storage(
            ptr[].construction, Defect.library(LibraryDefect.WorkflowConsumed)
        )
    try:
        var cleanup: Optional[PreparedCleanupConfig[E]] = None
        if ptr[].cleanup:
            cleanup = ptr[].cleanup.value().try_clone()
        var ctx = ServiceContext[S, P, E, R, M](
            ptr[].service.take(),
            ptr[].mapper.try_clone(),
            scope.try_clone(),
            ptr[].construction.try_clone(),
            cleanup^,
        )
        return factory(ptr[].capture.value(), ctx^, env)
    except error:
        return .construction_refused(ptr[].construction, error^)


struct ServiceBody:
    """Service-body admission and scoped execution constructors."""

    @staticmethod
    def select[
        S: Movable & Deinitable,
        P: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        M: def(var P) -> E,
        C: Movable & Deinitable,
        body: def(
            C,
            var S,
            SharedSlot[M],
            EffectConstruction[E, R],
            PreparedScopedExecution[E],
        ) thin -> Effect[A, E, R],
    ](
        storage: EffectConstruction[E, R],
        execution: PreparedScopedExecution[E],
        var selected: Effect[S, E, R],
        var mapper: M,
        var capture: C,
    ) -> Effect[A, E, R]:
        """Admit the retained mapper BEFORE selecting the receiver or entering the body.
        """
        require_owned_capture[S]()
        require_owned_capture[P]()
        require_owned_capture[A]()
        require_owned_capture[E]()
        require_owned_capture[M]()
        require_owned_capture[C]()
        try:
            var mapper_slot = (
                storage.memory().reserve[M]().initialize(mapper^).share()
            )
            var capture_slot = (
                storage.memory().reserve[C]().initialize(capture^).share()
            )
            var ctx = _SelectCapture[S, P, A, E, R, M, C](
                mapper_slot^,
                storage.try_clone(),
                execution.try_clone(),
                capture_slot^,
            )
            return selected^.flat_map_with_storage[
                _SelectCapture[S, P, A, E, R, M, C],
                A,
                _enter_selected[S, P, A, E, R, M, C, body],
            ](storage, ctx^)
        except error:
            return .construction_refused(storage, error^)

    @staticmethod
    def from_body[
        S: Movable & Deinitable,
        P: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        M: def(var P) -> E,
        C: Movable & Deinitable,
        factory: def(
            C, var ServiceContext[S, P, E, R, M], mut R
        ) thin -> Effect[A, E, R],
    ](
        storage: EffectConstruction[E, R],
        execution: PreparedScopedExecution[E],
        var service: S,
        mapper: SharedSlot[M],
        var capture: C,
        var cleanup: Optional[PreparedCleanupConfig[E]] = None,
    ) -> Effect[A, E, R]:
        """Execute an owned selection in a scoped ServiceContext."""
        require_owned_capture[S]()
        require_owned_capture[P]()
        require_owned_capture[A]()
        require_owned_capture[E]()
        require_owned_capture[M]()
        require_owned_capture[C]()
        try:
            var selected_cleanup: Optional[PreparedCleanupConfig[E]] = cleanup^
            if not selected_cleanup:
                try:
                    selected_cleanup = execution.cleanup_config().try_clone()
                except:
                    selected_cleanup = None
            var capture_slot = (
                storage.memory().reserve[C]().initialize(capture^).share()
            )
            var input = (
                storage.memory()
                .reserve[_BodyRunInput[S, P, E, R, M, C]]()
                .initialize(
                    _BodyRunInput[S, P, E, R, M, C](
                        service^,
                        mapper.try_clone(),
                        storage.try_clone(),
                        selected_cleanup^,
                        capture_slot^,
                    )
                )
                .share()
            )
            return scoped_with_storage[
                SharedSlot[_BodyRunInput[S, P, E, R, M, C]],
                A,
                E,
                R,
                _run_service_body[S, P, A, E, R, M, C, factory],
            ](storage, input^, 0, execution.try_clone())
        except error:
            return .construction_refused(storage, error^)


def service_operation[
    S: Movable & Deinitable,
    A: Movable & Deinitable,
    P: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Op: def(S) -> Effect[A, P, R],
](var operation: Op) -> ServiceOperation[
    S, A, P, R, _EffectOpFactory[S, A, P, R, Op]
]:
    """Construct a provider ServiceOperation backed by an Effect factory."""
    return ServiceOperation[S, A, P, R, _EffectOpFactory[S, A, P, R, Op]](
        _EffectOpFactory[S, A, P, R, Op](operation^)
    )


def service_operation_try_sync[
    S: Movable & Deinitable,
    A: Movable & Deinitable,
    P: Movable & Deinitable,
    R: HasMemory & Deinitable,
    X: Movable & Deinitable,
    Op: def(S) -> Outcome[A, X],
    OnErr: def(var X) -> P,
](var operation: Op, var on_error: OnErr) -> ServiceOperation[
    S, A, P, R, _SyncOpFactory[S, A, P, R, X, Op, OnErr]
]:
    """Construct a synchronous provider ServiceOperation mapping native failure X -> P.
    """
    return ServiceOperation[
        S, A, P, R, _SyncOpFactory[S, A, P, R, X, Op, OnErr]
    ](_SyncOpFactory[S, A, P, R, X, Op, OnErr](operation^, on_error^))


def service_operation_try_future[
    S: Movable & Deinitable,
    A: Movable & Deinitable,
    P: Movable & Deinitable,
    R: HasMemory & Deinitable,
    X: Movable & Deinitable,
    Pend: PendingOperation,
    Op: def(S) -> Pend,
    OnErr: def(var X) -> P,
](var operation: Op, var on_error: OnErr) -> ServiceOperation[
    S, A, P, R, _FutureOpFactory[S, A, P, R, X, Pend, Op, OnErr]
]:
    """Construct a future-backed provider ServiceOperation mapping native failure X -> P.
    """
    return ServiceOperation[
        S, A, P, R, _FutureOpFactory[S, A, P, R, X, Pend, Op, OnErr]
    ](_FutureOpFactory[S, A, P, R, X, Pend, Op, OnErr](operation^, on_error^))
