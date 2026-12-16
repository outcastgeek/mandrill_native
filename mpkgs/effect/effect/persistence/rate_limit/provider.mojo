"""Selected native rate-store operations retain original provider causes."""
from .policy import *
from ...runtime.poll import PendingOperation, RunContext
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    BufferLease,
)
from ...core.outcome import FailureReason, Defect
from ...core.computation import Exit
from ...core.defect import LibraryDefect
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


trait RateLimitStore(Movable):
    comptime Error: Movable & Deinitable
    comptime Acquire: PendingOperation
    comptime Feedback: PendingOperation

    def acquire(
        self,
        var key: SharedSlot[BufferLease],
        policy: RateLimitPolicy,
        now: UtcMillis,
        cost: PositiveRate,
        controls: PreparedMemory,
    ) raises MemoryError -> Self.Acquire:
        ...

    def feedback(
        self,
        var key: SharedSlot[BufferLease],
        policy: AdaptiveWindowPolicy,
        feedback: AdaptiveFeedback,
        controls: PreparedMemory,
    ) raises MemoryError -> Self.Feedback:
        ...


trait HasRateLimitStore:
    comptime Store: RateLimitStore

    def rate_limit_store(ref self) -> ref[self] Self.Store:
        ...


@fieldwise_init
struct _Ready[T: Movable & Deinitable](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.T
    comptime E = FailureReason[MemoryRateLimitError]
    var result: Optional[Exit[Self.T, MemoryRateLimitError]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.T, MemoryRateLimitError]]:
        if self.result:
            return self.result.take()
        return None

    def settle_driver_loss_outcome(
        mut self,
    ) -> Exit[Self.T, MemoryRateLimitError]:
        if self.result:
            return self.result.take()
        return .failure(self.driver_lost())
