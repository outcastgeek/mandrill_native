"""Publish staged request outcomes at canonical native completion."""
from std.atomic import Atomic
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Exit, HasMemory
from ..core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    Interrupted,
)
from ..memory.buffer import PreparedValues
from ..memory.storage import SharedSlot, PreparedMemory, MemoryError
from ..runtime.poll import PendingOperation, RunContext
from ._request_index import _PendingEntry, _PendingIndex, _GroupSettlement
from ._request_roles import RequestResolverError
from ._request_runner import _RequestLoader
from .request_batch import PreparedResolvedBatch, _BatchIdentity


struct _Publisher[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Error = RequestResolverError[Self.E]
    comptime Result = PreparedResolvedBatch[Self.A, Self.E]
    var entries: PreparedValues[SharedSlot[_PendingEntry[Self.A, Self.E]]]
    var identity: Optional[_BatchIdentity[Self.Q, Self.A, Self.E]]
    var index: Optional[_PendingIndex[Self.A, Self.E]]
    var settlement: SharedSlot[_GroupSettlement]
    var assignments: PreparedValues[SharedSlot[_GroupSettlement]]
    var status: Atomic[Int64]
    var raw: Optional[Exit[Self.Result, Self.Error]]
    var raw_loss: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var entries: PreparedValues[SharedSlot[_PendingEntry[Self.A, Self.E]]],
        var identity: _BatchIdentity[Self.Q, Self.A, Self.E],
        index: _PendingIndex[Self.A, Self.E],
        memory: PreparedMemory,
    ) raises MemoryError:
        Self.audit_capture()
        self.index = index.try_clone()
        self.settlement = (
            memory.reserve[_GroupSettlement]()
            .initialize(_GroupSettlement())
            .share()
        )
        self.assignments = PreparedValues[SharedSlot[_GroupSettlement]](
            memory, len(entries)
        )
        for _ in range(len(entries)):
            self.assignments._unsafe_append_reserved(
                self.settlement.try_clone()
            )
        self.entries = entries^
        self.identity = identity^
        self.status = Atomic(Int64(0))
        self.raw = None
        self.raw_loss = False

    def assign(mut self, slot: Int) raises MemoryError:
        for position in range(len(self.entries)):
            ref entry = self.entries.as_span()[position]
            # Every alias was admitted before any pending entry is changed.
            var settled = self.assignments.pop_front()
            entry._unsafe_mut_pointer()[].assign_group(slot, settled^)

    def _publish(mut self, var result: Self.Result):
        # Entry completion precedes native frame retirement, exactly as the
        # source batch task. An Entry's independent settlement flag remains
        # false until its owning native fiber has actually joined.
        for position in range(len(self.entries)):
            ref entry = self.entries.as_span()[position]
            var next = result.pop_front()
            var value: Exit[SharedSlot[Self.A], Self.Error]
            if next:
                value = next.take()
            else:
                value = Exit[SharedSlot[Self.A], Self.Error].failure(
                    FailureReason[Self.Error].expected(Self.Error.uncompleted())
                )
            var duplicate = entry.value().completion.publish_now(value^)
            _ = duplicate^
            _ = self.index.value().forget(entry)
        self.identity = None
        self.entries = PreparedValues[
            SharedSlot[_PendingEntry[Self.A, Self.E]]
        ].empty()
        self.index = None

    def stage(
        mut self, var outcome: Exit[Self.Result, Self.Error]
    ) -> Exit[NoneType, Self.Error]:
        # The provider completion owns publication after its native frame has
        # settled. A provisional body result cannot win against provider loss.
        if self.status.load() == 0 and not self.raw:
            self.raw = outcome^
        return Exit[NoneType, Self.Error].success(None)

    def finish_native(
        mut self, var terminal: Exit[NoneType, Self.Error]
    ) -> Exit[NoneType, Self.Error]:
        if self.status.load() != 0:
            return terminal^
        var native_failure: Optional[FailureReason[Self.Error]] = None
        try:
            _ = terminal^.take()
        except reason:
            native_failure = reason^
        var settled: Exit[NoneType, Self.Error]
        if native_failure:
            # A bare enclosing interruption cannot discard a body failure or
            # its release cleanup that already finished under protection.
            if self.raw and native_failure.value()._arm.isa[Interrupted]():
                if self.raw.value().is_success():
                    # Rust completes request rows before returning batch
                    # success; a later interruption acknowledges those rows.
                    _ = self.complete(self.raw.take())
                    settled = Exit[NoneType, Self.Error].failure(
                        native_failure.take()
                    )
                else:
                    settled = self.complete(self.raw.take())
            elif (
                self.raw_loss and self.raw and not self.raw.value().is_success()
            ):
                settled = self.complete(self.raw.take())
            else:
                self.raw = None
                settled = self.failed(native_failure.take())
        elif self.raw:
            settled = self.complete(self.raw.take())
        else:
            settled = self.failed(
                FailureReason[Self.Error].expected(Self.Error.uncompleted())
            )
        self.settlement._unsafe_mut_pointer()[].ready.store(1)
        return settled^

    def complete(
        mut self, var outcome: Exit[Self.Result, Self.Error]
    ) -> Exit[NoneType, Self.Error]:
        var result: Self.Result
        try:
            result = outcome^.take()
        except reason:
            return self.failed(reason^)
        self._publish(result^)
        self.status.store(1)
        return Exit[NoneType, Self.Error].success(None)

    def failed(
        mut self, var reason: FailureReason[Self.Error]
    ) -> Exit[NoneType, Self.Error]:
        if self.identity:
            var result = self.identity.value().map_failure_for_task(reason^)
            var parts: Tuple[Self.Result, FailureReason[Self.Error]]
            try:
                parts = result^.take()
            except failure:
                self.status.store(2)
                return Exit[NoneType, Self.Error].failure(failure^)
            var values, task_reason = parts^
            self._publish(values^)
            self.status.store(2)
            return Exit[NoneType, Self.Error].failure(task_reason^)
        self.status.store(2)
        return Exit[NoneType, Self.Error].failure(reason^)


struct _PublishingLoader[
    Q: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime Error = RequestResolverError[Self.Domain]
    comptime E = FailureReason[Self.Error]
    var loader: Optional[
        _RequestLoader[Self.Q, Self.Value, Self.Domain, Self.R]
    ]
    var publisher: SharedSlot[_Publisher[Self.Q, Self.Value, Self.Domain]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            _RequestLoader[Self.Q, Self.Value, Self.Domain, Self.R]
        ]()
        require_owned_capture[_Publisher[Self.Q, Self.Value, Self.Domain]]()

    def __init__(
        out self,
        var loader: _RequestLoader[Self.Q, Self.Value, Self.Domain, Self.R],
        var publisher: SharedSlot[_Publisher[Self.Q, Self.Value, Self.Domain]],
    ):
        self.loader = loader^
        self.publisher = publisher^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.loader:
            self.loader.value().request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        if not self.loader:
            return None
        var pending = self.loader.value().poll(context)
        if not pending:
            return None
        var outcome = self.publisher._unsafe_mut_pointer()[].stage(
            pending.take()
        )
        _ = self.publisher
        self.loader = None
        return outcome^

    def settle_driver_loss(mut self) -> Self.E:
        if not self.loader:
            return self.driver_lost()
        var reason = self.loader.value().settle_driver_loss()
        var publisher = self.publisher._unsafe_mut_pointer()
        var result = publisher[].stage(
            Exit[
                PreparedResolvedBatch[Self.Value, Self.Domain], Self.Error
            ].failure(reason^)
        )
        publisher[].raw_loss = True
        _ = self.publisher
        self.loader = None
        try:
            _ = result^.take()
        except failure:
            return failure^
        return self.driver_lost()
