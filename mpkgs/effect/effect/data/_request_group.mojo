"""A native group publishes independently; observers require its real join."""
from std.atomic import Atomic
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory, Exit
from ..core.outcome import FailureReason, Outcome, Defect, LibraryDefect
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot, PoolLease
from ..memory.buffer import PreparedValues
from ..memory.admission import TaskAdmissionError
from ..runtime.max_cpu import HasMAXTaskProvider, MAXCPUProvider
from ..runtime.poll import RunContext
from ..runtime.cancellation import PreparedCancellationBank
from ..scope.owner import ScopeOwner, OwnedFiber
from ..concurrent.deferred import DeferredError
from ._request_loader import _LoaderEnvironment
from ._request_runner import _RequestLoader
from ._request_native import _prepare_request_recipe
from ._request_publish import _Publisher, _PublishingLoader
from ._request_index import _PendingEntry, _PendingIndex
from ._request_roles import RequestResolverError
from .request_batch import _BatchIdentity
from ._request_fork import (
    _PreparedRequestFork,
    _RequestForkOperation,
    _prepare_request_fork_checked,
)


struct _RequestGroup[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime Error = RequestResolverError[Self.E]
    var publisher: SharedSlot[_Publisher[Self.Q, Self.A, Self.E]]
    var recipe: Optional[Effect[NoneType, Self.Error, _LoaderEnvironment]]
    var prepared: Optional[_PreparedRequestFork[Self.Error, Self.R.task_width]]
    var queued: Optional[
        OwnedFiber[
            _RequestForkOperation[Self.Error, Self.R.task_width], Self.Error
        ]
    ]
    var busy: Atomic[Int64]
    var started: Atomic[Int64]
    var done: Atomic[Int64]
    var slot: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            _PublishingLoader[Self.Q, Self.A, Self.E, Self.R]
        ]()

    def __init__(
        out self,
        var entries: PreparedValues[SharedSlot[_PendingEntry[Self.A, Self.E]]],
        var identity: _BatchIdentity[Self.Q, Self.A, Self.E],
        var loader: _RequestLoader[Self.Q, Self.A, Self.E, Self.R],
        index: _PendingIndex[Self.A, Self.E],
        memory: PreparedMemory,
    ) raises MemoryError:
        Self.audit_capture()
        var record = memory.reserve[_Publisher[Self.Q, Self.A, Self.E]]()
        self.publisher = (
            record
            ^.initialize(_Publisher(entries^, identity^, index, memory)).share()
        )
        var operation = _PublishingLoader(loader^, self.publisher.try_clone())
        self.recipe = _prepare_request_recipe[
            _PublishingLoader[Self.Q, Self.A, Self.E, Self.R], Self.E
        ](operation^, memory)
        self.prepared = None
        self.queued = None
        self.busy = Atomic(Int64(0))
        self.started = Atomic(Int64(0))
        self.done = Atomic(Int64(0))
        self.slot = -1

    def assign(mut self, slot: Int) raises MemoryError:
        self.publisher._unsafe_mut_pointer()[].assign(slot)
        _ = self.publisher
        self.slot = slot

    @staticmethod
    def _complete_native(
        capture: SharedSlot[_Publisher[Self.Q, Self.A, Self.E]],
        var terminal: Exit[NoneType, Self.Error],
    ) -> Exit[NoneType, Self.Error]:
        var result = capture._unsafe_mut_pointer()[].finish_native(terminal^)
        _ = capture
        return result^

    def prepare(
        mut self,
        memory: PreparedMemory,
        mut provider: MAXCPUProvider[Self.R.task_width],
        mut scope: ScopeOwner[Self.Error],
        mut context: RunContext,
        var cancellation_storage: Optional[PoolLease[PreparedCancellationBank]],
    ) raises TaskAdmissionError[Self.Error]:
        var completion: SharedSlot[
            SharedSlot[_Publisher[Self.Q, Self.A, Self.E]]
        ]
        try:
            var owner = memory.reserve[
                SharedSlot[_Publisher[Self.Q, Self.A, Self.E]]
            ]()
            completion = owner^.initialize(self.publisher.try_clone()).share()
        except error:
            raise TaskAdmissionError[Self.Error].memory(error^)
        var prepared = _prepare_request_fork_checked[
            Self.Error, Self.R.task_width
        ](
            self.recipe.take(),
            memory,
            provider,
            scope,
            context,
            cancellation_storage^,
        )
        prepared.on_completion[
            SharedSlot[_Publisher[Self.Q, Self.A, Self.E]],
            Self._complete_native,
        ](completion^)
        self.prepared = prepared^

    def start(
        mut self, mut scope: ScopeOwner[Self.Error]
    ) -> Outcome[NoneType, FailureReason[Self.Error]]:
        var expected = Int64(0)
        if not self.started.compare_exchange(expected, 2):
            return Outcome[NoneType, FailureReason[Self.Error]].failure(
                FailureReason[Self.Error].expected(Self.Error.closed())
            )
        if not self.prepared:
            self.started.store(3)
            return Outcome[NoneType, FailureReason[Self.Error]].failure(
                FailureReason[Self.Error].expected(Self.Error.uncompleted())
            )
        try:
            var prepared = self.prepared.take()
            self.queued = prepared^.commit(scope)
        except reason:
            self.started.store(3)
            return Outcome[NoneType, FailureReason[Self.Error]].failure(reason^)
        self.started.store(1)
        return Outcome[NoneType, FailureReason[Self.Error]].success(None)

    def withdraw_unstarted(
        mut self, var reason: FailureReason[Self.Error]
    ) -> Bool:
        var unlocked = Int64(0)
        if not self.busy.compare_exchange(unlocked, 1):
            return False
        var expected = Int64(0)
        if not self.started.compare_exchange(expected, 3):
            self.busy.store(0)
            return False
        self.reject(reason^)
        self.busy.store(0)
        return True

    def reject(mut self, var reason: FailureReason[Self.Error]):
        # Unsubmitted groups own no native work. Submitted groups reach this
        # only after the surrounding native/scope join has acknowledged them.
        var result = self.publisher._unsafe_mut_pointer()[].finish_native(
            Exit[NoneType, Self.Error].failure(reason^)
        )
        _ = result^
        _ = self.publisher
        self.prepared = None
        self.recipe = None
        self.done.store(1)

    def can_reap(self) -> Bool:
        return self.publisher.value().status.load() != 0 or (
            self.started.load() != 1 and self.done.load() != 0
        )

    def poll(mut self, mut context: RunContext, closing: Bool) -> Bool:
        if self.done.load() != 0:
            return True
        if self.started.load() != 1:
            return False
        var expected = Int64(0)
        if not self.busy.compare_exchange(expected, 1):
            return False
        var pending: Optional[Exit[NoneType, Self.Error]]
        try:
            pending = self.queued.value().poll(context)
        except error:
            var reason: FailureReason[Self.Error]
            if closing and error.code == DeferredError.Consumed:
                reason = FailureReason[Self.Error].expected(Self.Error.closed())
            else:
                reason = FailureReason[Self.Error].defected(
                    Defect.library(
                        LibraryDefect.FiberOutcomeConsumed, code=error.code
                    )
                )
            self.reject(reason^)
            self.busy.store(0)
            return True
        if not pending:
            self.busy.store(0)
            return False
        var outcome = self.publisher._unsafe_mut_pointer()[].finish_native(
            pending.take()
        )
        _ = outcome^
        _ = self.publisher
        self.done.store(1)
        self.busy.store(0)
        return True

    def retire(mut self, mut scope: ScopeOwner[Self.Error]) -> Bool:
        var expected = Int64(0)
        if not self.busy.compare_exchange(expected, 1):
            return False
        if self.done.load() == 0:
            self.busy.store(0)
            return False
        if self.queued:
            _ = scope._retire_owned_child(self.queued.value())
            self.queued = None
        self.busy.store(0)
        return True

    def finish_closed(mut self) -> Bool:
        # Caller has joined the entire private child scope first. Serialize
        # with an observer that may be completing its last native join.
        var expected = Int64(0)
        if not self.busy.compare_exchange(expected, 1):
            return False
        # A failed synchronous launch owns publication until its caller records
        # the returned reason. Leave that exact primary/custody untouched.
        var started = self.started.load()
        if (started == 2 or started == 3) and self.done.load() == 0:
            self.busy.store(0)
            return False
        if self.done.load() == 0:
            if started == 0:
                self.started.store(3)
            self.reject(FailureReason[Self.Error].expected(Self.Error.closed()))
        self.queued = None
        self.busy.store(0)
        return True
