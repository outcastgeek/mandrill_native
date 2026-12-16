"""Owned raw graph adapter; surrounding scoped provider owns native settlement."""
from std.utils.lock import BlockingSpinLock
from ..runtime.max_cpu import (
    MAXCPUProvider,
    RawEffectFiberOperation,
    fork_effect_owned,
)
from ..scope.owner import ScopeOwner, OwnedFiber
from ..core.outcome import Refusal
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory, Exit, _GraphState
from ..core.outcome import FailureReason, Defect, LibraryDefect
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..runtime.poll import (
    PendingOperation,
    ComposedOperation,
    RunContext,
    _poll_operation,
)
from .request_batch import (
    PreparedRequestBatch,
    PreparedResolvedBatch,
    _BatchIdentity,
)
from .request_mapping import PreparedCompletion
from ._request_roles import RequestResolverError


def _request_context(source: RunContext) raises MemoryError -> RunContext:
    """Own durable execution authorities without a requester cancellation link.
    """
    var result = RunContext()
    result.trace = source.trace.try_clone()
    if case .some(ref frames) = source._work_frames:
        result._work_frames = frames.try_clone()
    if case .some(ref frames) = source._cleanup_frames:
        result._cleanup_frames = frames.try_clone()
    if case .some(ref bank) = source._root_cancellations:
        result._root_cancellations = bank.try_clone()
    if case .some(ref bank) = source._child_cancellations:
        result._child_cancellations = bank.try_clone()
    return result^


struct _PreparedLoader[
    Q: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & Deinitable,
    make: def(var PreparedRequestBatch[Q, Value, Domain], mut R) thin -> Effect[
        PreparedRequestBatch[Q, Value, Domain], Domain, R
    ],
](ComposedOperation, UnsafeAuditedCapture):
    comptime Writer = PreparedRequestBatch[Self.Q, Self.Value, Self.Domain]
    comptime A = PreparedResolvedBatch[Self.Value, Self.Domain]
    comptime Error = RequestResolverError[Self.Domain]
    comptime E = FailureReason[Self.Error]
    comptime Recipe = Effect[Self.Writer, Self.Domain, Self.R]
    var _input: Optional[Self.Writer]
    var _identity: Optional[_BatchIdentity[Self.Q, Self.Value, Self.Domain]]
    var _mapping: Optional[PreparedCompletion[NoneType, Self.Domain]]
    var _recipe: Optional[Self.Recipe]
    var _state: Optional[_GraphState[Self.Writer, Self.Domain, Self.R]]
    var _env: Self.R
    var _context: Optional[RunContext]
    var _interrupted: Bool
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.Domain]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var input: Self.Writer,
        var env: Self.R,
        memory: PreparedMemory,
        cleanup_count: Int,
    ) raises MemoryError:
        Self.audit_capture()
        self._identity = input._identity()
        self._mapping = PreparedCompletion[NoneType, Self.Domain](
            memory, cleanup_count
        )
        self._input = input^
        self._recipe = None
        self._state = None
        self._env = env^
        self._context = None
        self._interrupted = False
        self._done = False

    def __deinit__(deinit self):
        # Pending leaves can borrow the owned recipe and its environment.
        _ = self._state^
        _ = self._recipe^
        _ = self._input^
        _ = self._identity^
        _ = self._mapping^
        _ = self._context^
        _ = self._env^

    def request_interrupt(mut self):
        self._interrupted = True
        if self._state:
            self._state.value()._request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def _retire(mut self):
        self._state = None
        self._recipe = None
        self._input = None
        self._identity = None
        self._mapping = None
        self._context = None
        self._done = True

    def settle_driver_loss(mut self) -> Self.E:
        if self._state and self._recipe:
            var reason = self._state.value()._unsafe_settle_driver_loss(
                self._recipe.value(), self._env, self._context.value()
            )
            if reason and self._mapping:
                var mapper = self._mapping.take()
                var result = mapper^.map_failure(reason.take(), True)
                self._retire()
                return result^
        self._retire()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Error]]:
        if self._done:
            return None
        if self._interrupted:
            context.request_cancel()
        if not self._recipe:
            if context.interrupted():
                self._retire()
                return Exit[Self.A, Self.Error].failure(Self.E.interrupted())
            try:
                self._context = _request_context(context)
            except error:
                self._retire()
                return Exit[Self.A, Self.Error].failure(
                    Self.E.expected(Self.Error.memory(error^))
                )
            self._recipe = Self.make(self._input.take(), self._env)
            self._state = _GraphState[Self.Writer, Self.Domain, Self.R]()
        var pending = self._state.value()._unsafe_poll(
            self._recipe.value(), self._env, context
        )
        if not pending:
            return None
        var outcome = pending.take()
        var terminal: Exit[Self.A, Self.Error]
        try:
            var writer = outcome^.take()
            var identity = self._identity.take()
            terminal = identity^.finish(writer^)
        except reason:
            var mapper = self._mapping.take()
            terminal = Exit[Self.A, Self.Error].failure(
                mapper^.map_failure(reason^, True)
            )
        self._retire()
        return terminal^


# This adapter reuses the ordinary owned Effect fork. It adds no executor:
# MAX owns the callback, stock AsyncRT drives its graph, and ScopeOwner retains
# the child through actual provider/native settlement before publication.


@fieldwise_init
struct _LoaderEnvironment(HasMemory):
    var _memory: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self._memory


struct _LoaderCell[Op: PendingOperation](Movable, UnsafeAuditedCapture):
    var _operation: Optional[Self.Op]
    var _lock: BlockingSpinLock

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Op]()

    def __init__(out self, var operation: Self.Op):
        self._operation = operation^
        self._lock = BlockingSpinLock()

    def take(mut self) -> Optional[Self.Op]:
        var marker = 0
        var key = Int(Pointer(to=marker)) | 1
        self._lock.lock(key)
        var result = self._operation^
        self._operation = None
        _ = self._lock.unlock(key)
        return result^


struct _TakeLoader[
    Q: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & Deinitable,
    make: def(var PreparedRequestBatch[Q, Value, Domain], mut R) thin -> Effect[
        PreparedRequestBatch[Q, Value, Domain], Domain, R
    ],
](ComposedOperation, UnsafeAuditedCapture):
    comptime Loader = _PreparedLoader[
        Self.Q, Self.Value, Self.Domain, Self.R, Self.make
    ]
    comptime A = PreparedResolvedBatch[Self.Value, Self.Domain]
    comptime Error = RequestResolverError[Self.Domain]
    comptime E = FailureReason[Self.Error]
    var _loader: Optional[Self.Loader]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Loader]()

    def __init__(out self, var loader: Optional[Self.Loader]):
        self._loader = loader^

    @staticmethod
    def take(
        capture: SharedSlot[_LoaderCell[Self.Loader]],
        mut env: _LoaderEnvironment,
    ) -> Self:
        var result = capture._unsafe_mut_pointer()[].take()
        _ = capture
        return Self(result^)

    def request_interrupt(mut self):
        if self._loader:
            self._loader.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        if self._loader:
            return self._loader.value().settle_driver_loss()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Error]]:
        if not self._loader:
            return Exit[Self.A, Self.Error].failure(
                Self.E.expected(Self.Error.input_consumed())
            )
        return _poll_operation(self._loader.value(), context)


def _loader_memory[
    E: Movable & Deinitable
](error: MemoryError) -> RequestResolverError[E]:
    return RequestResolverError[E].memory(error.copy())


def _fork_prepared_loader[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    make: def(var PreparedRequestBatch[Q, A, E], mut R) thin -> Effect[
        PreparedRequestBatch[Q, A, E], E, R
    ],
    width: Int,
](
    var loader: _PreparedLoader[Q, A, E, R, make],
    memory: PreparedMemory,
    mut provider: MAXCPUProvider[width],
    mut scope: ScopeOwner[RequestResolverError[E]],
    mut context: RunContext,
) raises FailureReason[RequestResolverError[E]] -> OwnedFiber[
    RawEffectFiberOperation[
        PreparedResolvedBatch[A, E],
        RequestResolverError[E],
        _LoaderEnvironment,
        width,
    ],
    RequestResolverError[E],
]:
    comptime Op = _TakeLoader[Q, A, E, R, make]
    comptime Error = RequestResolverError[E]
    var capture: SharedSlot[_LoaderCell[Op.Loader]]
    var environment: _LoaderEnvironment
    var construction: PreparedMemory
    try:
        capture = (
            memory.reserve[_LoaderCell[Op.Loader]]()
            .initialize(_LoaderCell(loader^))
            .share()
        )
        environment = _LoaderEnvironment(memory.try_clone())
        construction = memory.try_clone()
    except error:
        raise FailureReason[Error].refused(
            Refusal(error.requested, error.available, 1, error.code)
        )
    var recipe = Effect[Op.A, Error, _LoaderEnvironment].pending_reason[
        SharedSlot[_LoaderCell[Op.Loader]], Op, Op.take, _loader_memory[E]
    ](capture^, construction)
    return fork_effect_owned[Op.A, Error, _LoaderEnvironment, width](
        recipe^, environment^, provider, scope, context
    )
