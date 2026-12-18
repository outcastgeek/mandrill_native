"""Scoped coalescing request resolution with admitted move-only ownership."""
from std.atomic import Atomic
from std.runtime._asyncrt import create_task
from std.builtin._coroutine import _suspend_async
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory, Exit
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
    RuntimeErrorMapTarget,
    ProviderFailure,
    Finalization,
)
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    WeakSlot,
    Reservation,
    SharedErasedLease,
    PoolLease,
)
from ..memory.buffer import PreparedValues
from ..memory.admission import TaskAdmissionError
from ..runtime.cancellation import PreparedCancellationBank
from ..runtime.max_cpu import HasMAXTaskProvider, MAXCPUProvider
from ..runtime.poll import PendingOperation, RunContext
from ..runtime.wake import _schedule_resume
from ..scope.owner import ScopeOwner, ResourceValue, PrimaryOutcome
from ..scope.shared import SharedScope, SharedRegistration
from ._request_roles import RequestScope, HasRequestScope, RequestResolverError
from .request import Request, RequestGroup, RequestBatchInput
from .request_batch import (
    PreparedRequestBatch,
    PreparedResolvedBatch,
    _BatchIdentity,
)
from ._request_runner import _Runner, _RequestLoader
from ._request_group import _RequestGroup
from ._request_index import _PendingIndex, _PendingEntry, _RequestAdmission
from ._request_lifetime import (
    _ResolverLifetime,
    _CloseLifetime,
    _prepare_lifetime,
)
from ._request_native import _request_memory
from ._request_observation import _ObservationSource, _clone_entry_outcome


from ._request_capacity import PreparedResolverCapacity
from .request_index import PreparedResolverIndex
from ._request_config import _PreparedConfiguration
from ._request_storage import _PreparedPools


struct _ResolverState[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime Error = RequestResolverError[Self.E]
    comptime Group = _RequestGroup[Self.Q, Self.A, Self.E, Self.R]
    var runner: _Runner[Self.Q, Self.A, Self.E, Self.R]
    var parent: SharedScope[Self.Error]
    var lifetime: ResourceValue[_ResolverLifetime[Self.Error]]
    var memory: PreparedMemory
    var group_memory: PreparedMemory
    var index: _PendingIndex[Self.A, Self.E]
    var groups: PreparedValues[Optional[SharedSlot[Self.Group]]]
    var gate: BlockingSpinLock
    var staging: Bool
    var closed: Bool
    var invocations: Int
    var capacity: PreparedResolverCapacity
    var cleanup_count: Int
    var retain: def(Self.R) thin raises MemoryError -> Self.R
    var configuration: Optional[_PreparedConfiguration[Self.Q, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Runner[Self.Q, Self.A, Self.E, Self.R]]()

    def __init__(
        out self,
        var runner: _Runner[Self.Q, Self.A, Self.E, Self.R],
        var parent: SharedScope[Self.Error],
        var lifetime: ResourceValue[_ResolverLifetime[Self.Error]],
        memory: PreparedMemory,
        token: RequestScope,
        capacity: PreparedResolverCapacity,
        cleanup_count: Int,
        retain: def(Self.R) thin raises MemoryError -> Self.R,
        var configuration: Optional[
            _PreparedConfiguration[Self.Q, Self.A, Self.E]
        ] = None,
    ) raises MemoryError:
        Self.audit_capture()
        capacity.validate()
        if runner.prepared and (
            not configuration
            or not configuration.value().index._storage.value().pools
        ):
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        self.runner = runner^
        self.parent = parent^
        self.lifetime = lifetime^
        var binding: Optional[SharedErasedLease] = None
        if configuration:
            self.memory = (
                configuration.value().index._storage.value().control.try_clone()
            )
            if configuration.value().index._storage.value().pools:
                self.group_memory = self.memory.try_clone()
            else:
                self.group_memory = memory.try_clone()
            binding = configuration.value().index._claim()
        else:
            self.memory = memory.try_clone()
            self.group_memory = memory.try_clone()
        self.index = _PendingIndex[Self.A, Self.E](
            self.memory, token, capacity.pending, binding^
        )
        self.groups = PreparedValues[Optional[SharedSlot[Self.Group]]](
            self.memory, capacity.pending + capacity.invocations
        )
        for _ in range(capacity.pending + capacity.invocations):
            self.groups.append(None)
        self.gate = BlockingSpinLock()
        self.staging = False
        self.closed = False
        self.invocations = 0
        self.capacity = capacity.copy()
        self.cleanup_count = cleanup_count
        self.retain = retain
        self.configuration = configuration^

    def capacity_error(self, var error: MemoryError) -> Self.Error:
        if self.configuration:
            return self.configuration.value().capacity_error(error^)
        return Self.Error.memory(error^)

    def reap(
        mut self, slot: Int, mut context: RunContext, only_success: Bool
    ) raises MemoryError:
        var group: Optional[SharedSlot[Self.Group]] = None
        with BlockingScopedLock(self.gate):
            if self.groups.as_span()[slot]:
                group = self.groups.as_span()[slot].value().try_clone()
        if not group:
            return
        if only_success and not group.value().value().can_reap():
            return
        if not group.value()._unsafe_mut_pointer()[].poll(context, self.closed):
            return

        def access(
            inner: _ResolverLifetime[Self.Error],
        ) {group} -> Optional[Bool]:
            def retire(mut scope: ScopeOwner[Self.Error]) {group} -> Bool:
                return group.value()._unsafe_mut_pointer()[].retire(scope)

            return inner.with_scope(retire)

        var pinned = self.lifetime.with_value(access)
        if not pinned:
            return
        var checked = pinned.take()
        if not checked or not checked.take():
            return
        var retired: Optional[SharedSlot[Self.Group]] = None
        with BlockingScopedLock(self.gate):
            ref item = self.groups.mutable_span()[slot]
            if (
                item
                and item.value()._unsafe_mut_pointer()
                == group.value()._unsafe_mut_pointer()
            ):
                retired = item.take()
        _ = retired^

    def close_cleanup(mut self) -> Bool:
        with BlockingScopedLock(self.gate):
            self.closed = True
            if self.staging:
                return False
        self.index.close()
        for position in range(len(self.groups)):
            var retired: Optional[SharedSlot[Self.Group]] = None
            with BlockingScopedLock(self.gate):
                ref item = self.groups.mutable_span()[position]
                if item:
                    retired = item.take()
            if retired:
                if not retired.value()._unsafe_mut_pointer()[].finish_closed():
                    with BlockingScopedLock(self.gate):
                        self.groups.mutable_span()[position] = retired.take()
                    return False
                _ = retired^
        return True


struct _ReleaseResolver[
    Q: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime Error = RequestResolverError[Self.Domain]
    comptime A = NoneType
    comptime E = FailureReason[Self.Error]
    comptime State = _ResolverState[Self.Q, Self.Value, Self.Domain, Self.R]
    var scope: _CloseLifetime[Self.Error]
    var weak: Optional[WeakSlot[Self.State]]
    var root: Optional[SharedSlot[Self.State]]
    var failure: Optional[Self.E]
    var joined: Bool
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.State]()

    def __init__(
        out self,
        var scope: Optional[ScopeOwner[Self.Error]],
        var weak: Optional[WeakSlot[Self.State]],
    ):
        self.scope = _CloseLifetime[Self.Error](unsafe_scope=scope^)
        self.weak = weak^
        self.root = None
        self.failure = None
        self.joined = False
        self.done = False

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.ScopeCloseDriverDropped)
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        if self.done:
            return None
        if not self.joined:
            var pending = self.scope.poll(context)
            if not pending:
                return None
            var terminal = pending.take()
            try:
                _ = terminal^.take()
            except reason:
                self.failure = reason^
            self.joined = True
            if self.weak:
                var weak = self.weak.take()
                self.root = weak^.into_shared()
        if self.root:
            if not self.root.value()._unsafe_mut_pointer()[].close_cleanup():
                return None
            self.root = None
        self.done = True
        if self.failure:
            return Exit[NoneType, Self.Error].failure(self.failure.take())
        return Exit[NoneType, Self.Error].success(None)

    def settle_driver_loss(mut self) -> Self.E:
        if not self.joined:
            self.failure = self.scope.settle_driver_loss()
            self.joined = True
            if self.weak:
                var weak = self.weak.take()
                self.root = weak^.into_shared()
        if self.root:
            if not self.root.value()._unsafe_mut_pointer()[].close_cleanup():
                # The private child scope has acknowledged all native work.
                # Yield only remaining staging/observer metadata handoffs;
                # this lexical owner stays alive until the native join returns.
                var task = create_task(
                    _finish_resolver_cleanup(self.root.value())
                )
                _ = task.wait()
            self.root = None
        self.done = True
        if self.failure:
            return self.failure.take()
        return self.driver_lost()


__async def _finish_resolver_cleanup[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](root: SharedSlot[_ResolverState[Q, A, E, R]]) -> NoneType:
    while not root._unsafe_mut_pointer()[].close_cleanup():
        _suspend_async(_schedule_resume)
    _ = root
    return None


struct _ReleaseCapture[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    var scope: Optional[ScopeOwner[RequestResolverError[Self.E]]]
    var weak: Optional[WeakSlot[_ResolverState[Self.Q, Self.A, Self.E, Self.R]]]
    var gate: BlockingSpinLock

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ResolverState[Self.Q, Self.A, Self.E, Self.R]]()

    def __init__(
        out self,
        var scope: ScopeOwner[RequestResolverError[Self.E]],
        var weak: WeakSlot[_ResolverState[Self.Q, Self.A, Self.E, Self.R]],
    ):
        self.scope = scope^
        self.weak = weak^
        self.gate = BlockingSpinLock()

    def take(mut self) -> _ReleaseResolver[Self.Q, Self.A, Self.E, Self.R]:
        with BlockingScopedLock(self.gate):
            var scope: Optional[ScopeOwner[RequestResolverError[Self.E]]] = None
            var weak: Optional[
                WeakSlot[_ResolverState[Self.Q, Self.A, Self.E, Self.R]]
            ] = None
            if self.scope:
                scope = self.scope.take()
            if self.weak:
                weak = self.weak.take()
            return _ReleaseResolver[Self.Q, Self.A, Self.E, Self.R](
                scope^, weak^
            )


def _release_resolver[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](
    capture: SharedSlot[_ReleaseCapture[Q, A, E, R]],
    primary: PrimaryOutcome[RequestResolverError[E]],
) -> _ReleaseResolver[Q, A, E, R]:
    var operation = capture._unsafe_mut_pointer()[].take()
    _ = capture
    return operation^


@fieldwise_init
struct _MakeCapture[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    var runner: _Runner[Self.Q, Self.A, Self.E, Self.R]
    var scope: SharedScope[RequestResolverError[Self.E]]
    var retain: def(Self.R) thin raises MemoryError -> Self.R
    var capacity: Optional[PreparedResolverCapacity]
    var cleanup_count: Int
    var configuration: Optional[_PreparedConfiguration[Self.Q, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Runner[Self.Q, Self.A, Self.E, Self.R]]()


struct _MakeResolver[
    Q: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = RequestResolver[Self.Q, Self.Value, Self.Domain, Self.R]
    comptime Error = RequestResolverError[Self.Domain]
    comptime E = FailureReason[Self.Error]
    comptime State = _ResolverState[Self.Q, Self.Value, Self.Domain, Self.R]
    comptime Capture = _ReleaseCapture[Self.Q, Self.Value, Self.Domain, Self.R]
    comptime Close = _ReleaseResolver[Self.Q, Self.Value, Self.Domain, Self.R]
    comptime Registration = SharedRegistration[
        SharedSlot[Self.Capture],
        Self.Close,
        Self.Error,
        _release_resolver[Self.Q, Self.Value, Self.Domain, Self.R],
    ]
    var registration: Optional[Self.Registration]
    var root: Optional[SharedSlot[Self.State]]
    var initial: Optional[Self.E]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.State]()

    def __init__(
        out self,
        capture: _MakeCapture[Self.Q, Self.Value, Self.Domain, Self.R],
        mut env: Self.R,
    ):
        self.registration = None
        self.root = None
        self.initial = None
        self.done = False
        var memory: PreparedMemory
        var runner: _Runner[Self.Q, Self.Value, Self.Domain, Self.R]
        var scope: SharedScope[Self.Error]
        try:
            memory = env.memory().try_clone()
            runner = capture.runner.try_clone()
            scope = capture.scope.try_clone()
        except error:
            self.initial = Self._memory(capture, error^)
            return
        var local = ScopeOwner[Self.Error](suspending_releases=True)
        var lifetime: ResourceValue[_ResolverLifetime[Self.Error]]
        try:
            local._promote_metadata(memory)
        except error:
            self.initial = Self._memory(capture, error^)
            return
        try:
            lifetime = _prepare_lifetime(local, memory)
        except reason:
            if (
                reason._arm.isa[Refusal]()
                and not reason._arm[Refusal]._unsafe_source
            ):
                ref refusal = reason._arm[Refusal]
                self.initial = Self._memory(
                    capture,
                    MemoryError(
                        refusal.code,
                        refusal.requested_bytes,
                        refusal.available_bytes,
                    ),
                )
            else:
                self.initial = reason^
            return
        try:
            var capacity: PreparedResolverCapacity
            if capture.capacity:
                capacity = capture.capacity.value().copy()
            else:
                var count = memory.usage().capacity
                capacity = PreparedResolverCapacity(
                    count,
                    count,
                    count,
                    Int.max,
                    Int.max,
                    count,
                    count,
                    0,
                    count,
                )
            var record = memory.reserve[Self.State]()
            var configuration: Optional[
                _PreparedConfiguration[Self.Q, Self.Value, Self.Domain]
            ] = None
            if capture.configuration:
                configuration = capture.configuration.value().try_clone()
            var root = (
                record
                ^.initialize(
                    Self.State(
                        runner^,
                        scope^,
                        lifetime^,
                        memory,
                        env.request_scope(),
                        capacity,
                        capture.cleanup_count,
                        capture.retain,
                        configuration^,
                    )
                ).share()
            )
            var weak = root.downgrade()
            var release = (
                memory.reserve[Self.Capture]()
                .initialize(Self.Capture(local^, weak^))
                .share()
            )
            self.registration = capture.scope.register_release[
                SharedSlot[Self.Capture],
                Self.Close,
                _release_resolver[Self.Q, Self.Value, Self.Domain, Self.R],
            ](memory, release^)
            self.root = root^
        except error:
            self.initial = Self._memory(capture, error^)

    @staticmethod
    def _memory(
        capture: _MakeCapture[Self.Q, Self.Value, Self.Domain, Self.R],
        var error: MemoryError,
    ) -> Self.E:
        if capture.configuration:
            return Self.E.expected(
                capture.configuration.value().capacity_error(error^)
            )
        return Self.E.expected(Self.Error.memory(error^))

    @staticmethod
    def make(
        capture: _MakeCapture[Self.Q, Self.Value, Self.Domain, Self.R],
        mut env: Self.R,
    ) -> Self:
        return Self(capture, env)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Error]]:
        if self.done:
            return None
        if self.initial:
            self.done = True
            return Exit[Self.A, Self.Error].failure(self.initial.take())
        var depth = context.mask_depth
        context.mask_depth = max(1, depth)
        var registered = self.registration.value().poll(context)
        context.mask_depth = depth
        if not registered:
            return None
        self.done = True
        var completed = registered.take()
        try:
            _ = completed^.take()
        except reason:
            self.root = None
            return Exit[Self.A, Self.Error].failure(reason^)
        return Exit[Self.A, Self.Error].success(
            Self.A(unsafe_root=self.root.take())
        )

    def settle_driver_loss(mut self) -> Self.E:
        if self.registration:
            return self.registration.value().settle_driver_loss()
        return self.driver_lost()


struct RequestResolver[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Reusable scoped loader identity; each invocation consumes its own input.
    """

    comptime Error = RequestResolverError[Self.E]
    var _root: SharedSlot[_ResolverState[Self.Q, Self.A, Self.E, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ResolverState[Self.Q, Self.A, Self.E, Self.R]]()

    def __init__(
        out self,
        *,
        var unsafe_root: SharedSlot[
            _ResolverState[Self.Q, Self.A, Self.E, Self.R]
        ],
    ):
        self._root = unsafe_root^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_root=self._root.try_clone())

    @staticmethod
    def make[
        C: Movable & Deinitable,
        run: def(
            C, RequestGroup, var PreparedValues[Self.Q], mut Self.R
        ) thin -> Effect[PreparedValues[Exit[Self.A, Self.E]], Self.E, Self.R],
        retain: def(Self.R) thin raises MemoryError -> Self.R,
    ](
        scope: SharedScope[Self.Error],
        var capture: C,
        mut construction: PreparedMemory,
    ) -> Effect[Self, Self.Error, Self.R]:
        comptime Capture = _MakeCapture[Self.Q, Self.A, Self.E, Self.R]
        comptime Op = _MakeResolver[Self.Q, Self.A, Self.E, Self.R]
        try:
            var runner = _Runner[Self.Q, Self.A, Self.E, Self.R].from_ordinary[
                C, run
            ](capture^, construction)
            var retained = scope.try_clone()
            return Effect[Self, Self.Error, Self.R].pending_reason[
                Capture, Op, Op.make, _request_memory[Self.E]
            ](Capture(runner^, retained^, retain, None, -1, None), construction)
        except error:
            return Effect[Self, Self.Error, Self.R].refused(
                error^, _request_memory[Self.E]
            )

    @staticmethod
    def _thin_capacity[
        on_capacity: def(MemoryError) thin -> Self.Error
    ](unused: NoneType, var error: MemoryError) -> Self.Error:
        return on_capacity(error)

    @staticmethod
    def make_with_prepared_index[
        C: Movable & Deinitable,
        run: def(
            C, RequestGroup, var PreparedValues[Self.Q], mut Self.R
        ) thin -> Effect[PreparedValues[Exit[Self.A, Self.E]], Self.E, Self.R],
        retain: def(Self.R) thin raises MemoryError -> Self.R,
        on_capacity: def(MemoryError) thin -> Self.Error,
    ](
        scope: SharedScope[Self.Error],
        index: PreparedResolverIndex[Self.Q, Self.A, Self.E],
        var capture: C,
        mut construction: PreparedMemory,
    ) -> Effect[Self, Self.Error, Self.R]:
        return Self.make_with_prepared_index[
            C, run, retain, NoneType, Self._thin_capacity[on_capacity]
        ](scope, index, capture^, None, construction)

    @staticmethod
    def make_with_prepared_index[
        C: Movable & Deinitable,
        run: def(
            C, RequestGroup, var PreparedValues[Self.Q], mut Self.R
        ) thin -> Effect[PreparedValues[Exit[Self.A, Self.E]], Self.E, Self.R],
        retain: def(Self.R) thin raises MemoryError -> Self.R,
        Mapping: Movable & Deinitable,
        on_capacity: def(Mapping, var MemoryError) thin -> Self.Error,
    ](
        scope: SharedScope[Self.Error],
        index: PreparedResolverIndex[Self.Q, Self.A, Self.E],
        var capture: C,
        var mapping: Mapping,
        mut construction: PreparedMemory,
    ) -> Effect[Self, Self.Error, Self.R]:
        try:
            var runner = _Runner[Self.Q, Self.A, Self.E, Self.R].from_ordinary[
                C, run
            ](capture^, construction)
            var configuration = _PreparedConfiguration[
                Self.Q, Self.A, Self.E
            ].make[Mapping, on_capacity](index, mapping^, construction)
            return Self._configured(
                scope, runner^, configuration^, retain, construction
            )
        except error:
            return Effect[Self, Self.Error, Self.R].refused(
                error^, _request_memory[Self.E]
            )

    @staticmethod
    def make_with_prepared_batches[
        C: Movable & Deinitable,
        run: def(
            C,
            RequestGroup,
            var PreparedRequestBatch[Self.Q, Self.A, Self.E],
            mut Self.R,
        ) thin -> Effect[
            PreparedRequestBatch[Self.Q, Self.A, Self.E], Self.E, Self.R
        ],
        retain: def(Self.R) thin raises MemoryError -> Self.R,
        on_capacity: def(MemoryError) thin -> Self.Error,
    ](
        scope: SharedScope[Self.Error],
        index: PreparedResolverIndex[Self.Q, Self.A, Self.E],
        var capture: C,
        mut construction: PreparedMemory,
    ) -> Effect[Self, Self.Error, Self.R]:
        return Self.make_with_prepared_batches[
            C, run, retain, NoneType, Self._thin_capacity[on_capacity]
        ](scope, index, capture^, None, construction)

    @staticmethod
    def make_with_prepared_batches[
        C: Movable & Deinitable,
        run: def(
            C,
            RequestGroup,
            var PreparedRequestBatch[Self.Q, Self.A, Self.E],
            mut Self.R,
        ) thin -> Effect[
            PreparedRequestBatch[Self.Q, Self.A, Self.E], Self.E, Self.R
        ],
        retain: def(Self.R) thin raises MemoryError -> Self.R,
        Mapping: Movable & Deinitable,
        on_capacity: def(Mapping, var MemoryError) thin -> Self.Error,
    ](
        scope: SharedScope[Self.Error],
        index: PreparedResolverIndex[Self.Q, Self.A, Self.E],
        var capture: C,
        var mapping: Mapping,
        mut construction: PreparedMemory,
    ) -> Effect[Self, Self.Error, Self.R]:
        try:
            var runner = _Runner[Self.Q, Self.A, Self.E, Self.R].from_prepared[
                C, run
            ](capture^, construction)
            var configuration = _PreparedConfiguration[
                Self.Q, Self.A, Self.E
            ].make[Mapping, on_capacity](index, mapping^, construction)
            return Self._configured(
                scope, runner^, configuration^, retain, construction
            )
        except error:
            return Effect[Self, Self.Error, Self.R].refused(
                error^, _request_memory[Self.E]
            )

    @staticmethod
    def _configured(
        scope: SharedScope[Self.Error],
        var runner: _Runner[Self.Q, Self.A, Self.E, Self.R],
        var configuration: _PreparedConfiguration[Self.Q, Self.A, Self.E],
        retain: def(Self.R) thin raises MemoryError -> Self.R,
        mut construction: PreparedMemory,
    ) -> Effect[Self, Self.Error, Self.R]:
        comptime Capture = _MakeCapture[Self.Q, Self.A, Self.E, Self.R]
        comptime Op = _MakeResolver[Self.Q, Self.A, Self.E, Self.R]
        try:
            var selected = configuration.index.capacity()
            var retained = scope.try_clone()
            return Effect[Self, Self.Error, Self.R].pending_reason[
                Capture, Op, Op.make, _request_memory[Self.E]
            ](
                Capture(
                    runner^, retained^, retain, selected^, -1, configuration^
                ),
                construction,
            )
        except error:
            return Effect[Self, Self.Error, Self.R].refused(
                error^, _request_memory[Self.E]
            )

    def resolve_many_prepared(
        self,
        var requests: PreparedValues[Request[Self.Q, Self.A, Self.E]],
        mut construction: PreparedMemory,
    ) -> Effect[PreparedResolvedBatch[Self.A, Self.E], Self.Error, Self.R]:
        comptime Capture = _QueryCapture[Self.Q, Self.A, Self.E, Self.R]
        comptime Op = _ResolveMany[Self.Q, Self.A, Self.E, Self.R]
        comptime Result = Effect[
            PreparedResolvedBatch[Self.A, Self.E], Self.Error, Self.R
        ]
        try:
            var input = (
                construction.reserve[_QueryInput[Self.Q, Self.A, Self.E]]()
                .initialize(_QueryInput(requests^))
                .share()
            )
            return Result.pending_reason_fallible[
                Capture, Op, Op.make, _request_memory[Self.E]
            ](Capture(self._root.try_clone(), input^, True), construction)
        except error:
            return Result.refused(error^, _request_memory[Self.E])

    def resolve_many_prepared(
        self,
        var requests: RequestBatchInput[Self.Q, Self.A, Self.E],
        mut construction: PreparedMemory,
    ) -> Effect[PreparedResolvedBatch[Self.A, Self.E], Self.Error, Self.R]:
        return self.resolve_many_prepared(requests^.into_values(), construction)

    def resolve_many(
        self,
        var requests: PreparedValues[Request[Self.Q, Self.A, Self.E]],
        mut construction: PreparedMemory,
    ) -> Effect[PreparedResolvedBatch[Self.A, Self.E], Self.Error, Self.R]:
        comptime Capture = _QueryCapture[Self.Q, Self.A, Self.E, Self.R]
        comptime Op = _ResolveMany[Self.Q, Self.A, Self.E, Self.R]
        comptime Result = Effect[
            PreparedResolvedBatch[Self.A, Self.E], Self.Error, Self.R
        ]
        try:
            var input = (
                construction.reserve[_QueryInput[Self.Q, Self.A, Self.E]]()
                .initialize(_QueryInput(requests^))
                .share()
            )
            return Result.pending_reason_fallible[
                Capture, Op, Op.make, _request_memory[Self.E]
            ](Capture(self._root.try_clone(), input^, False), construction)
        except error:
            return Result.refused(error^, _request_memory[Self.E])

    def resolve_many(
        self,
        var requests: RequestBatchInput[Self.Q, Self.A, Self.E],
        mut construction: PreparedMemory,
    ) -> Effect[PreparedResolvedBatch[Self.A, Self.E], Self.Error, Self.R]:
        return self.resolve_many(requests^.into_values(), construction)

    def resolve(
        self,
        var request: Request[Self.Q, Self.A, Self.E],
        mut construction: PreparedMemory,
    ) -> Effect[SharedSlot[Self.A], Self.Error, Self.R]:
        comptime Capture = _QueryCapture[Self.Q, Self.A, Self.E, Self.R]
        comptime Op = _ResolveOne[Self.Q, Self.A, Self.E, Self.R]
        comptime Result = Effect[SharedSlot[Self.A], Self.Error, Self.R]
        try:
            var requests = PreparedValues[Request[Self.Q, Self.A, Self.E]](
                construction, 1
            )
            requests.append(request^)
            var input = (
                construction.reserve[_QueryInput[Self.Q, Self.A, Self.E]]()
                .initialize(_QueryInput(requests^))
                .share()
            )
            return Result.pending_reason_fallible[
                Capture, Op, Op.make, _request_memory[Self.E]
            ](Capture(self._root.try_clone(), input^, False), construction)
        except error:
            return Result.refused(error^, _request_memory[Self.E])


struct _QueryInput[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var value: Optional[PreparedValues[Request[Self.Q, Self.A, Self.E]]]
    var gate: BlockingSpinLock

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Request[Self.Q, Self.A, Self.E]]()

    def __init__(
        out self, var value: PreparedValues[Request[Self.Q, Self.A, Self.E]]
    ):
        self.value = value^
        self.gate = BlockingSpinLock()

    def take(
        mut self,
    ) -> Optional[PreparedValues[Request[Self.Q, Self.A, Self.E]]]:
        with BlockingScopedLock(self.gate):
            if self.value:
                return self.value.take()
            return None


@fieldwise_init
struct _QueryCapture[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    var root: SharedSlot[_ResolverState[Self.Q, Self.A, Self.E, Self.R]]
    var input: SharedSlot[_QueryInput[Self.Q, Self.A, Self.E]]
    var prepared_output: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ResolverState[Self.Q, Self.A, Self.E, Self.R]]()
        require_owned_capture[_QueryInput[Self.Q, Self.A, Self.E]]()


struct _ResolveMany[
    Q: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime Error = RequestResolverError[Self.Domain]
    comptime A = PreparedResolvedBatch[Self.Value, Self.Domain]
    comptime E = FailureReason[Self.Error]
    comptime Root = _ResolverState[Self.Q, Self.Value, Self.Domain, Self.R]
    comptime Entry = SharedSlot[_PendingEntry[Self.Value, Self.Domain]]
    comptime Group = _RequestGroup[Self.Q, Self.Value, Self.Domain, Self.R]
    comptime Source = _ObservationSource[Self.Value, Self.Domain]
    var root: SharedSlot[Self.Root]
    var input: Optional[
        PreparedValues[Request[Self.Q, Self.Value, Self.Domain]]
    ]
    var prepared_output: Bool
    var environment: Optional[Self.R]
    var entries: PreparedValues[Optional[Self.Entry]]
    var payloads: PreparedValues[Optional[Self.Q]]
    var fresh: PreparedValues[Bool]
    var sources: PreparedValues[Optional[Reservation[Self.Source]]]
    var targets: PreparedValues[Optional[RuntimeErrorMapTarget[Self.Error]]]
    var groups: PreparedValues[SharedSlot[Self.Group]]
    var identities: PreparedValues[
        _BatchIdentity[Self.Q, Self.Value, Self.Domain]
    ]
    var slots: PreparedValues[Int]
    var output: Optional[
        PreparedValues[Exit[SharedSlot[Self.Value], Self.Error]]
    ]
    var initial: Optional[Self.E]
    var staged: Bool
    var claimed: Bool
    var counted: Bool
    var launched: Int
    var prepared_groups: Int
    var observed: Int
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Root]()

    def __init__(
        out self,
        capture: _QueryCapture[Self.Q, Self.Value, Self.Domain, Self.R],
        mut env: Self.R,
    ) raises MemoryError:
        # Consume input before environment validation, including a failed run.
        self.input = capture.input._unsafe_mut_pointer()[].take()
        self.prepared_output = capture.prepared_output
        _ = capture.input
        self.root = capture.root.try_clone()
        self.environment = None
        self.entries = PreparedValues[Optional[Self.Entry]].empty()
        self.payloads = PreparedValues[Optional[Self.Q]].empty()
        self.fresh = PreparedValues[Bool].empty()
        self.sources = PreparedValues[
            Optional[Reservation[Self.Source]]
        ].empty()
        self.targets = PreparedValues[
            Optional[RuntimeErrorMapTarget[Self.Error]]
        ].empty()
        self.groups = PreparedValues[SharedSlot[Self.Group]].empty()
        self.identities = PreparedValues[
            _BatchIdentity[Self.Q, Self.Value, Self.Domain]
        ].empty()
        self.slots = PreparedValues[Int].empty()
        self.output = None
        self.initial = None
        self.staged = False
        self.claimed = False
        self.counted = False
        self.launched = 0
        self.prepared_groups = 0
        self.observed = 0
        self.done = False
        if not self.input:
            self.initial = Self.E.expected(Self.Error.input_consumed())
            return
        if not self.root.value().index.matches_scope(env.request_scope()):
            self.initial = Self.E.expected(Self.Error.wrong_environment())
            return
        try:
            self.environment = self.root.value().retain(env)
        except error:
            self.initial = Self.E.expected(
                self.root.value().capacity_error(error^)
            )

    @staticmethod
    def make(
        capture: _QueryCapture[Self.Q, Self.Value, Self.Domain, Self.R],
        mut env: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        return Self(capture, env)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def _unclaim(mut self):
        if self.claimed:
            var state = self.root._unsafe_mut_pointer()
            with BlockingScopedLock(state[].gate):
                state[].staging = False
            self.claimed = False

    def _withdraw(mut self, closed: Bool = False):
        for position in range(self.launched, len(self.groups)):
            var reason = Self.E.expected(
                Self.Error.closed()
            ) if closed else Self.E.interrupted()
            _ = (
                self.groups.as_span()[position]
                ._unsafe_mut_pointer()[]
                .withdraw_unstarted(reason^)
            )
        # Entries not assigned a group (including partial admission failure).
        for position in range(len(self.entries)):
            ref entry = self.entries.as_span()[position]
            if (
                entry
                and self.fresh.as_span()[position]
                and entry.value().value().group_index.load() < 0
            ):
                var reason = Self.E.expected(
                    Self.Error.closed()
                ) if closed else Self.E.interrupted()
                _ = (
                    entry.value()
                    .value()
                    .completion.publish_now(
                        Exit[SharedSlot[Self.Value], Self.Error].failure(
                            reason^
                        )
                    )
                )
                _ = self.root.value().index.forget(entry.value())
        self._unclaim()

    def __deinit__(deinit self):
        self._withdraw()
        if self.counted:
            var state = self.root._unsafe_mut_pointer()
            with BlockingScopedLock(state[].gate):
                state[].invocations -= 1
        _ = self.identities^
        _ = self.payloads^
        _ = self.input^
        _ = self.environment^
        _ = self.entries^
        _ = self.sources^
        _ = self.targets^
        _ = self.groups^
        _ = self.slots^
        _ = self.fresh^
        _ = self.output^
        _ = self.initial^
        _ = self.root^

    def _stage(mut self) -> Bool:
        var state = self.root._unsafe_mut_pointer()
        var count = len(self.input.value())
        try:
            with BlockingScopedLock(state[].gate):
                if state[].closed:
                    self.initial = Self.E.expected(Self.Error.closed())
                    return False
            if self.prepared_output and (
                not state[].configuration
                or not state[]
                .configuration.value()
                .index._storage.value()
                .pools
            ):
                raise MemoryError(MemoryError.MissingRuntimeStorage)
            if count == 0:
                self.output = PreparedValues[
                    Exit[SharedSlot[Self.Value], Self.Error]
                ].empty()
                self.staged = True
                return True
            var invocation_refusal: Optional[MemoryError] = None
            with BlockingScopedLock(state[].gate):
                if state[].closed:
                    self.initial = Self.E.expected(Self.Error.closed())
                    return False
                if state[].staging:
                    return False
                if (
                    not self.counted
                    and state[].invocations >= state[].capacity.invocations
                ):
                    invocation_refusal = MemoryError(
                        MemoryError.NoSlot,
                        state[].invocations + 1,
                        state[].capacity.invocations,
                    )
                else:
                    if not self.counted:
                        state[].invocations += 1
                        self.counted = True
                    state[].staging = True
                    self.claimed = True
            if invocation_refusal:
                raise invocation_refusal.take()
            # All vector destinations and per-observer diagnostics precede
            # registry insertion and any loader callback.
            var pools: Optional[_PreparedPools[Self.Value, Self.Domain]] = None
            if state[].configuration:
                ref stored = (
                    state[].configuration.value().index._storage.value().pools
                )
                if stored:
                    pools = stored.value().try_clone()
                if count > state[].capacity.requests_per_batch:
                    raise MemoryError(
                        MemoryError.ValueTooLarge,
                        count,
                        state[].capacity.requests_per_batch,
                    )
            if len(self.entries) == 0:
                var scratch = state[].memory.try_clone()
                var results = state[].memory.try_clone()
                if pools:
                    scratch = pools.value().scratch.try_clone()
                    if self.prepared_output:
                        results = pools.value().results.try_clone()
                self.entries = PreparedValues[Optional[Self.Entry]](
                    scratch, count
                )
                self.payloads = PreparedValues[Optional[Self.Q]](scratch, count)
                self.fresh = PreparedValues[Bool](scratch, count)
                self.sources = PreparedValues[
                    Optional[Reservation[Self.Source]]
                ](scratch, count)
                self.targets = PreparedValues[
                    Optional[RuntimeErrorMapTarget[Self.Error]]
                ](scratch, count)
                self.groups = PreparedValues[SharedSlot[Self.Group]](
                    scratch, count
                )
                self.identities = PreparedValues[
                    _BatchIdentity[Self.Q, Self.Value, Self.Domain]
                ](scratch, count)
                self.slots = PreparedValues[Int](scratch, count)
                self.output = PreparedValues[
                    Exit[SharedSlot[Self.Value], Self.Error]
                ](results, count)
                for _ in range(count):
                    self.entries.append(None)
                    self.payloads.append(None)
                    self.fresh.append(False)
                    self.sources.append(state[].memory.reserve[Self.Source]())
                    var target: Optional[
                        RuntimeErrorMapTarget[Self.Error]
                    ] = None
                    if pools:
                        target = pools.value().target(state[].memory)
                    self.targets.append(target^)
            var position = 0
            while len(self.input.value()):
                var request = self.input.value().pop_front()
                var key, group, payload = request.take().into_parts()
                self.payloads.mutable_span()[position] = payload^
                if state[].configuration:
                    if len(key.as_bytes()) > state[].capacity.key_bytes:
                        raise MemoryError(
                            MemoryError.ValueTooLarge,
                            len(key.as_bytes()),
                            state[].capacity.key_bytes,
                        )
                    if len(group.as_bytes()) > state[].capacity.group_bytes:
                        raise MemoryError(
                            MemoryError.ValueTooLarge,
                            len(group.as_bytes()),
                            state[].capacity.group_bytes,
                        )
                var admitted: _RequestAdmission[
                    NoneType, Self.Value, Self.Domain
                ]
                try:
                    admitted = state[].index.admit_identity(
                        key, group, self.environment.value().request_scope()
                    )
                except error:
                    if error.kind == Self.Error.Memory:
                        var facts = error.memory_error()
                        if facts:
                            self.initial = Self.E.expected(
                                state[].capacity_error(facts.take())
                            )
                        else:
                            self.initial = Self.E.expected(error^)
                    else:
                        self.initial = Self.E.expected(error^)
                    return False
                var entry, ignored, fresh = admitted^.into_parts()
                _ = ignored^
                self.fresh.mutable_span()[position] = fresh
                self.entries.mutable_span()[position] = entry^
                position += 1
            for first in range(count):
                if not self.fresh.as_span()[first]:
                    continue
                var already = False
                for earlier in range(first):
                    if self.fresh.as_span()[earlier] and self.entries.as_span()[
                        earlier
                    ].value().value().group.equals(
                        self.entries.as_span()[first].value().value().group
                    ):
                        already = True
                        break
                if already:
                    continue
                var size = 0
                for item in range(first, count):
                    if self.fresh.as_span()[item] and self.entries.as_span()[
                        item
                    ].value().value().group.equals(
                        self.entries.as_span()[first].value().value().group
                    ):
                        size += 1
                if size > state[].capacity.requests_per_batch:
                    raise MemoryError(
                        MemoryError.NoSlot,
                        size,
                        state[].capacity.requests_per_batch,
                    )
                var selected = PreparedValues[Self.Entry](state[].memory, size)
                for item in range(first, count):
                    if self.fresh.as_span()[item] and self.entries.as_span()[
                        item
                    ].value().value().group.equals(
                        self.entries.as_span()[first].value().value().group
                    ):
                        selected.append(
                            self.entries.as_span()[item].value().try_clone()
                        )
                var writer = PreparedRequestBatch[
                    Self.Q, Self.Value, Self.Domain
                ](state[].memory, size, state[].cleanup_count, pools)
                var identity = writer._identity()
                var capacity_capture: Optional[SharedErasedLease] = None
                var capacity_map: Optional[
                    def(
                        Pointer[UInt8, MutUnsafeUntrackedOrigin], var MemoryError
                    ) thin -> Self.Error
                ] = None
                if state[].configuration:
                    capacity_capture = (
                        state[].configuration.value().capture.try_clone()
                    )
                    capacity_map = state[].configuration.value().map_error
                var loader = _RequestLoader[
                    Self.Q, Self.Value, Self.Domain, Self.R
                ](
                    state[].runner.try_clone(),
                    self.entries.as_span()[first]
                    .value()
                    .value()
                    .group.try_clone(),
                    writer^,
                    state[].retain(self.environment.value()),
                    state[].memory,
                    state[].cleanup_count,
                    capacity_capture^,
                    capacity_map,
                )
                var record = state[].group_memory.reserve[Self.Group]()
                var group = (
                    record
                    ^.initialize(
                        Self.Group(
                            selected^,
                            identity.try_clone(),
                            loader^,
                            state[].index,
                            state[].group_memory,
                        )
                    ).share()
                )
                var slot = -1
                for candidate in range(len(state[].groups)):
                    if not state[].groups.as_span()[candidate]:
                        slot = candidate
                        break
                if slot < 0:
                    raise MemoryError(MemoryError.NoSlot)
                var retained = group.try_clone()
                self.groups.append(group^)
                self.identities.append(identity^)
                self.slots.append(first)
                self.groups.as_span()[
                    len(self.groups) - 1
                ]._unsafe_mut_pointer()[].assign(slot)
                state[].groups.mutable_span()[slot] = retained^
            # Each Q moves into its admitted typed writer before native task
            # preparation. No loader runs until every group is prepared.
            for group_index in range(len(self.groups)):
                var first = self.slots.as_span()[group_index]
                var row = 0
                for item in range(first, count):
                    if self.fresh.as_span()[item] and self.entries.as_span()[
                        item
                    ].value().value().group.equals(
                        self.entries.as_span()[first].value().value().group
                    ):
                        self.identities.mutable_span()[
                            group_index
                        ]._unsafe_install_admitted(
                            row, self.payloads.mutable_span()[item].take()
                        )
                        row += 1
            self.staged = True
            return True
        except error:
            self.initial = Self.E.expected(state[].capacity_error(error^))
            return False

    def _prepare_group(
        self, group: SharedSlot[Self.Group], mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        var state = self.root._unsafe_mut_pointer()
        var provider = Pointer[
            MAXCPUProvider[Self.R.task_width], MutUnsafeUntrackedOrigin
        ](
            unsafe_from_address=Int(
                Pointer(to=self.environment.value().task_provider())
            )
        )

        def access(
            lifetime: _ResolverLifetime[Self.Error],
        ) {provider, group, state, mut context} -> Optional[
            Outcome[NoneType, Self.E]
        ]:
            def prepare(
                mut scope: ScopeOwner[Self.Error],
            ) {provider, group, state, mut context} -> Outcome[
                NoneType, Self.E
            ]:
                var bank: Optional[PoolLease[PreparedCancellationBank]] = None
                try:
                    if state[].configuration:
                        ref cancellation = (
                            state[]
                            .configuration.value()
                            .index._storage.value()
                            .cancellations
                        )
                        if cancellation:
                            bank = cancellation.value().try_checkout()
                except error:
                    return Outcome[NoneType, Self.E].failure(
                        Self.E.expected(state[].capacity_error(error^))
                    )
                try:
                    group._unsafe_mut_pointer()[].prepare(
                        state[].group_memory, provider[], scope, context, bank^
                    )
                except admission:
                    var arm = admission^.into_parts()
                    if arm.isa[MemoryError]():
                        return Outcome[NoneType, Self.E].failure(
                            Self.E.expected(
                                state[].capacity_error(
                                    arm^.unwrap[MemoryError]()
                                )
                            )
                        )
                    return Outcome[NoneType, Self.E].failure(
                        arm^.unwrap[Self.E]()
                    )
                return Outcome[NoneType, Self.E].success(None)

            return lifetime.with_scope(prepare)

        var result = self.root.value().lifetime.with_value(access)
        _ = self.environment
        if result:
            return result.take()
        return Outcome[NoneType, Self.E].failure(
            Self.E.expected(Self.Error.closed())
        )

    def _launch(
        self, group: SharedSlot[Self.Group]
    ) -> Optional[Outcome[NoneType, Self.E]]:
        def access(
            lifetime: _ResolverLifetime[Self.Error],
        ) {group} -> Optional[Outcome[NoneType, Self.E]]:
            def start(
                mut scope: ScopeOwner[Self.Error],
            ) {group} -> Outcome[NoneType, Self.E]:
                return group._unsafe_mut_pointer()[].start(scope)

            return lifetime.with_scope(start)

        var access_result = self.root.value().lifetime.with_value(access)
        if access_result:
            return access_result.take()
        return Outcome[NoneType, Self.E].failure(
            Self.E.expected(Self.Error.closed())
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Error]]:
        if self.done:
            return None
        if self.initial:
            self.done = True
            return Exit[Self.A, Self.Error].failure(self.initial.take())
        if not self.staged:
            if context.interrupted():
                self.done = True
                return Exit[Self.A, Self.Error].failure(Self.E.interrupted())
            try:
                var state = self.root._unsafe_mut_pointer()
                for slot in range(len(state[].groups)):
                    state[].reap(slot, context, True)
            except error:
                self.done = True
                return Exit[Self.A, Self.Error].failure(
                    Self.E.expected(self.root.value().capacity_error(error^))
                )
            if not self._stage():
                if self.initial:
                    self._withdraw()
                    self.done = True
                    return Exit[Self.A, Self.Error].failure(self.initial.take())
                return None
        if self.claimed:
            # Staging protects one synchronous registry installation only.
            # Never leave the claim owned by a future that returned Pending.
            self._unclaim()
        var closed: Bool
        var state = self.root._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            closed = state[].closed
        if closed and self.launched < len(self.groups):
            self._withdraw(closed=True)
            self.prepared_groups = len(self.groups)
            self.launched = len(self.groups)
        if self.prepared_groups < len(self.groups):
            if context.interrupted():
                self._withdraw()
                self.launched = len(self.groups)
                self.prepared_groups = len(self.groups)
            else:
                var prepared = self._prepare_group(
                    self.groups.as_span()[self.prepared_groups], context
                )
                if not prepared:
                    return None
                try:
                    _ = prepared.take().take()
                except reason:
                    self._withdraw()
                    self.done = True
                    return Exit[Self.A, Self.Error].failure(reason^)
                self.prepared_groups += 1
                return None
        if self.launched < len(self.groups):
            if context.interrupted():
                self._withdraw()
                self.launched = len(self.groups)
            else:
                ref group = self.groups.as_span()[self.launched]
                var result = self._launch(group)
                if not result:
                    return None
                self.launched += 1
                try:
                    var selected = result.take()
                    _ = selected^.take()
                except reason:
                    group._unsafe_mut_pointer()[].reject(reason^)
                return None
        if self.observed < len(self.entries):
            ref entry = self.entries.as_span()[self.observed].value()
            if context.interrupted():
                try:
                    self.output.value().append(
                        Exit[SharedSlot[Self.Value], Self.Error].failure(
                            Self.E.interrupted()
                        )
                    )
                except error:
                    self.done = True
                    return Exit[Self.A, Self.Error].failure(
                        Self.E.expected(
                            self.root.value().capacity_error(error^)
                        )
                    )
                self.observed += 1
                return None
            var needs_fiber = True
            if entry.value().completion._is_published():
                ref canonical = (
                    entry.value()
                    .completion._unsafe_state.value()
                    .outcome.value()
                )
                needs_fiber = canonical.visit(
                    lambda (value: SharedSlot[Self.Value]) -> Bool: False,
                    lambda (reason: Self.E) -> Bool: reason.visit(
                        lambda (error: Self.Error) -> Bool: error.kind
                        != Self.Error.RequestFailed,
                        lambda (refusal: Refusal) -> Bool: True,
                        lambda () -> Bool: True,
                        lambda (provider: ProviderFailure) -> Bool: True,
                        lambda (defect: Defect) -> Bool: True,
                        lambda (
                            details: Finalization[Self.Error]
                        ) -> Bool: True,
                    ),
                )
            if needs_fiber and not entry.value().settled():
                var slot = Int(entry.value().group_index.load())
                if slot >= 0:
                    var group: Optional[SharedSlot[Self.Group]] = None
                    var state = self.root._unsafe_mut_pointer()
                    with BlockingScopedLock(state[].gate):
                        try:
                            if state[].groups.as_span()[slot]:
                                group = (
                                    state[]
                                    .groups.as_span()[slot]
                                    .value()
                                    .try_clone()
                                )
                        except error:
                            self.done = True
                            return Exit[Self.A, Self.Error].failure(
                                Self.E.expected(
                                    self.root.value().capacity_error(error^)
                                )
                            )
                    if group:
                        try:
                            state[].reap(slot, context, False)
                        except error:
                            self.done = True
                            return Exit[Self.A, Self.Error].failure(
                                Self.E.expected(
                                    self.root.value().capacity_error(error^)
                                )
                            )
                return None
            if not entry.value().completion._is_published():
                return None
            var target: Optional[RuntimeErrorMapTarget[Self.Error]] = None
            if self.targets.mutable_span()[self.observed]:
                target = self.targets.mutable_span()[self.observed].take()
            var observed = _clone_entry_outcome(
                self.entries.mutable_span()[self.observed].take(),
                self.root.value().memory,
                self.sources.mutable_span()[self.observed].take(),
                target^,
            )
            try:
                self.output.value().append(observed^)
            except error:
                self.done = True
                return Exit[Self.A, Self.Error].failure(
                    Self.E.expected(self.root.value().capacity_error(error^))
                )
            self.observed += 1
            return None
        self.done = True
        # resolve_many encodes cancellation independently in unobserved rows;
        # preserve this completed collection through the graph's checkpoint.
        context._preserve_terminal_success = True
        return Exit[Self.A, Self.Error].success(Self.A(self.output.take()))

    def settle_driver_loss(mut self) -> Self.E:
        self._withdraw()
        return self.driver_lost()


struct _ResolveOne[
    Q: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & HasRequestScope & HasMAXTaskProvider & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = SharedSlot[Self.Value]
    comptime Error = RequestResolverError[Self.Domain]
    comptime E = FailureReason[Self.Error]
    var inner: _ResolveMany[Self.Q, Self.Value, Self.Domain, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            _ResolveMany[Self.Q, Self.Value, Self.Domain, Self.R]
        ]()

    def __init__(
        out self,
        var inner: _ResolveMany[Self.Q, Self.Value, Self.Domain, Self.R],
    ):
        self.inner = inner^

    @staticmethod
    def make(
        capture: _QueryCapture[Self.Q, Self.Value, Self.Domain, Self.R],
        mut env: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        return Self(
            _ResolveMany[Self.Q, Self.Value, Self.Domain, Self.R](capture, env)
        )

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return self.inner.driver_lost()

    def settle_driver_loss(mut self) -> Self.E:
        return self.inner.settle_driver_loss()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Error]]:
        var pending = self.inner.poll(context)
        if not pending:
            return None
        var terminal = pending.take()
        try:
            var results = terminal^.take()
            if len(results):
                return results.pop_front()
            return Exit[Self.A, Self.Error].failure(
                Self.E.expected(Self.Error.uncompleted())
            )
        except reason:
            return Exit[Self.A, Self.Error].failure(reason^)
