"""Owned invocation context and cancellation for one serial prepared source."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Exit
from ...core.outcome import FailureReason, Refusal, CleanupRecord
from ...memory.storage import PreparedMemory, MemoryError, Reservation
from ...memory._step_frames import _PreparedStepFrames
from ...runtime.poll import RunContext
from ...runtime.trace import TraceContext
from ...runtime.native_context import (
    FutureContext,
    FutureCancellation,
    FutureCancellationForwarding,
)
from ...scope.owner import finish_cleanup
from .protocol import PreparedBatchPull, PreparedChunk


struct ContextualPreparedBatches[P: PreparedBatchPull](
    PreparedBatchPull, UnsafeAuditedCapture
):
    """Observe selected cancellation without replacing the caller's driver wake.
    """

    comptime Item = Self.P.Item
    comptime Error = Self.P.Error
    var _source: Optional[Self.P]
    var _cancellation: Optional[FutureCancellation]
    var _trace: TraceContext
    var _work: Optional[PreparedMemory]
    var _cleanup_memory: Optional[PreparedMemory]
    var _forwarding: Optional[FutureCancellationForwarding]
    var _cleanup: Optional[Reservation[CleanupRecord[Self.Error]]]
    var _primary: Optional[Exit[NoneType, Self.Error]]
    var _requested: Bool
    var _interrupt_delivered: Bool
    var _stopping: Bool
    var _closed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.Error]()
        require_owned_capture[FutureCancellation]()
        require_owned_capture[FutureCancellationForwarding]()
        require_owned_capture[TraceContext]()
        require_owned_capture[PreparedMemory]()
        require_owned_capture[Reservation[CleanupRecord[Self.Error]]]()
        require_owned_capture[Exit[NoneType, Self.Error]]()

    def __init__(
        out self,
        var source: Self.P,
        var cancellation: FutureCancellation,
        var trace: TraceContext,
        var work: PreparedMemory,
        var cleanup_memory: PreparedMemory,
        var cleanup: Reservation[CleanupRecord[Self.Error]],
    ):
        Self.audit_capture()
        self._source = source^
        self._cancellation = cancellation^
        self._trace = trace^
        self._work = work^
        self._cleanup_memory = cleanup_memory^
        self._forwarding = None
        self._cleanup = cleanup^
        self._primary = None
        self._requested = False
        self._interrupt_delivered = False
        self._stopping = False
        self._closed = False

    @staticmethod
    def prepare(
        var source: Self.P, var context: FutureContext
    ) raises MemoryError -> Self:
        Self.audit_capture()
        var cleanup = context.cleanup.reserve[CleanupRecord[Self.Error]]()
        var cancellation, trace, work, cleanup_memory = context^.into_parts()
        return Self(
            source^, cancellation^, trace^, work^, cleanup_memory^, cleanup^
        )

    def __deinit__(deinit self):
        # The source owns accepted work; retain invocation capabilities while
        # its own destruction retires that work on abandonment.
        _ = self._source^
        _ = self._forwarding^
        _ = self._cancellation^

    def request_interrupt(mut self):
        self._requested = True
        self._interrupt_source()

    def _interrupt_source(mut self):
        if not self._interrupt_delivered:
            self._interrupt_delivered = True
            if case .some(ref source) = self._source:
                source.request_interrupt()

    def _cancelled(self) -> Bool:
        return self._requested or (
            self._cancellation and self._cancellation.value().is_ready()
        )

    def _requested_now(self) -> Bool:
        return self._requested or (
            self._cancellation and self._cancellation.value().is_requested()
        )

    def _bind_wake(mut self, context: RunContext) raises MemoryError:
        if case .some(ref wake) = context._wake:
            if case .some(ref forwarding) = self._forwarding:
                if forwarding.same_target(wake):
                    return
            var forwarding = self._cancellation.value().forward_to(
                wake, self._work.value()
            )
            self._forwarding = forwarding^
        else:
            self._forwarding = None

    def _select(
        mut self, mut context: RunContext
    ) -> Tuple[
        Optional[PreparedMemory],
        Optional[PreparedMemory],
        TraceContext,
        Optional[Pointer[_PreparedStepFrames, MutUnsafeUntrackedOrigin]],
    ]:
        var work = context._work_frames^
        var cleanup = context._cleanup_frames^
        var trace = context.trace^
        var steps = context._unsafe_step_frames^
        context._unsafe_step_frames = None
        context._work_frames = self._work^
        self._work = None
        context._cleanup_frames = self._cleanup_memory^
        self._cleanup_memory = None
        context.trace = self._trace^
        self._trace = TraceContext()
        return (work^, cleanup^, trace^, steps^)

    def _restore(
        mut self,
        mut context: RunContext,
        var saved: Tuple[
            Optional[PreparedMemory],
            Optional[PreparedMemory],
            TraceContext,
            Optional[Pointer[_PreparedStepFrames, MutUnsafeUntrackedOrigin]],
        ],
    ):
        var work, cleanup, trace, steps = saved^
        self._work = context._work_frames^
        context._work_frames = work^
        self._cleanup_memory = context._cleanup_frames^
        context._cleanup_frames = cleanup^
        self._trace = context.trace^
        context.trace = trace^
        context._unsafe_step_frames = steps^

    def _stop(mut self, var reason: FailureReason[Self.Error]):
        self._stopping = True
        self._primary = Exit[NoneType, Self.Error].failure(reason^)
        self._interrupt_source()

    def _drive_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        var selected = self._select(context)
        var depth = context.mask_depth
        context.mask_depth += 1
        var closed = self._source.value().poll_close(context)
        context.mask_depth = depth
        self._restore(context, selected^)
        if not closed:
            return None
        var result = finish_cleanup(
            self._primary.take(), closed.take(), self._cleanup.take()
        )
        self._source = None
        self._forwarding = None
        self._cancellation = None
        self._work = None
        self._cleanup_memory = None
        self._trace = TraceContext()
        self._closed = True
        return result^

    def _interrupted_pull(
        mut self, mut context: RunContext
    ) -> Optional[Exit[PreparedChunk[Self.Item], Self.Error]]:
        var closed = self._drive_close(context)
        if not closed:
            return None
        try:
            _ = closed.take().take()
        except reason:
            return Exit[PreparedChunk[Self.Item], Self.Error].failure(reason^)
        return Exit[PreparedChunk[Self.Item], Self.Error].failure(
            FailureReason[Self.Error].interrupted()
        )

    def poll_chunk(
        mut self, mut context: RunContext
    ) -> Optional[Exit[PreparedChunk[Self.Item], Self.Error]]:
        comptime Result = Exit[PreparedChunk[Self.Item], Self.Error]
        if self._closed:
            if self._stopping:
                return Result.failure(FailureReason[Self.Error].interrupted())
            return Result.success(PreparedChunk[Self.Item].end())
        if self._stopping:
            return self._interrupted_pull(context)
        if self._primary:
            return None
        if self._cancelled():
            self._stop(FailureReason[Self.Error].interrupted())
            return self._interrupted_pull(context)
        try:
            self._bind_wake(context)
        except error:
            return Result.failure(
                FailureReason[Self.Error].refused(Refusal.from_memory(error))
            )
        var selected = self._select(context)
        var pulled = self._source.value().poll_chunk(context)
        self._restore(context, selected^)
        if self._cancellation.value().needs_cooperative_polling():
            context._wake_armed = False
        if not pulled:
            if self._cancelled():
                self._stop(FailureReason[Self.Error].interrupted())
                return self._interrupted_pull(context)
            return None
        try:
            var chunk = pulled.take().take()
            if not self._requested_now():
                return Result.success(chunk^)
            _ = chunk^
            self._stop(FailureReason[Self.Error].interrupted())
        except reason:
            if not reason._primary_is_interrupted():
                return Result.failure(reason^)
            self._stop(reason^)
        return self._interrupted_pull(context)

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        if self._closed:
            return Exit[NoneType, Self.Error].success(None)
        if not self._primary:
            self._primary = Exit[NoneType, Self.Error].success(None)
            self._interrupt_source()
        return self._drive_close(context)


def with_prepared_context[
    P: PreparedBatchPull
](
    var source: P,
    var context: FutureContext,
) raises MemoryError -> ContextualPreparedBatches[P]:
    return ContextualPreparedBatches[P].prepare(source^, context^)
