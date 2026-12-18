"""Cycle-free cooperative polling contract shared by graph and run ownership."""
from std.atomic import Atomic, Ordering
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, Defect
from ..memory.storage import (
    ErasedLease,
    MemoryError,
    PreparedMemory,
    ReturnWaker,
    SharedErasedLease,
)
from ..memory._step_frames import _PreparedStepFrames
from .wake import _RunWake
from .trace import TraceContext
from .cancellation import (
    Cancellation,
    CancellationForwardRegistration,
    PreparedCancellationBank,
)


trait ContinuationAcknowledgment(Deinitable, Movable):
    """Custody whose retirement acknowledges a native continuation boundary.

    Successor execution retains this role until its next poll boundary or next
    timer registration, or until the enclosing computation becomes terminal.
    Ordinary application outputs do not acquire this retirement behavior.
    """

    pass


@fieldwise_init
struct _CancellationLink(Movable):
    var requested: Atomic[Int64]
    var upstream: Optional[SharedErasedLease]


@inline(.always)
def _cancellation_link(
    lease: SharedErasedLease,
) -> Pointer[_CancellationLink, MutUnsafeUntrackedOrigin]:
    # RunContext only stores links initialized as _CancellationLink. The
    # caller retains the owning chain throughout access.
    return Pointer[_CancellationLink, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(lease._unsafe_data())
    )


def _linked_cancellation(upstream: Optional[SharedErasedLease]) -> Bool:
    if not upstream:
        return False
    var link = _cancellation_link(upstream.value())
    while True:
        if link[].requested.load[ordering=Ordering.acquire]() != 0:
            return True
        if not link[].upstream:
            return False
        link = _cancellation_link(link[].upstream.value())


struct _InheritedCancellation(Movable):
    var upstream: Optional[SharedErasedLease]
    var wake: Optional[_RunWake]
    var external: Optional[Cancellation]
    var token: Optional[Cancellation]

    def __init__(
        out self,
        var upstream: Optional[SharedErasedLease],
        var wake: Optional[_RunWake],
        var external: Optional[Cancellation] = None,
        var token: Optional[Cancellation] = None,
    ):
        self.upstream = upstream^
        self.wake = wake^
        self.external = external^
        self.token = token^

    @inline(.always)
    def requested(self) -> Bool:
        if self.external and self.external.value().is_requested():
            return True
        if self.token and self.token.value().is_requested():
            return True
        if self.wake and self.wake.value().cancellation_requested():
            return True
        if not self.upstream:
            return False
        return _linked_cancellation(self.upstream)


comptime COOPERATIVE_POLL_SLICE: Int = 1024


struct RunContext(Movable):
    """Per-invocation cooperative interruption, preserved across polls."""

    var cancellation_requested: Bool
    var mask_depth: Int
    var poll_slice: Int
    var _preserve_terminal_success: Bool
    var _storage_mismatch: Bool
    var polls: Int
    var trace: TraceContext
    var _upstream: Optional[SharedErasedLease]
    var _published: Optional[SharedErasedLease]
    var _wake: Optional[_RunWake]
    var _external_cancellation: Optional[Cancellation]
    var _cancellation: Optional[Cancellation]
    var _root_cancellations: Optional[PreparedCancellationBank]
    var _child_cancellations: Optional[PreparedCancellationBank]
    var _cancellation_forward: Optional[CancellationForwardRegistration]
    var _captured_external_forward: Optional[CancellationForwardRegistration]
    var _wake_armed: Bool
    var _owns_wake_cancellation: Bool
    var _observes_wake_cancellation: Bool
    var _work_frames: Optional[PreparedMemory]
    var _cleanup_frames: Optional[PreparedMemory]
    var _unsafe_step_frames: Optional[
        Pointer[_PreparedStepFrames, MutUnsafeUntrackedOrigin]
    ]
    # Borrowed only during an interpreter poll. Captured/native contexts start
    # with 0 (unset); the graph owning their next poll installs the address of
    # its live Optional[ErasedLease] frontier and restores it on poll exit.
    var _unsafe_continuation_frontier: Int
    var _native_suspension: Bool

    def __init__(out self, *, poll_slice: Int = COOPERATIVE_POLL_SLICE):
        self.cancellation_requested = False
        self.mask_depth = 0
        self.poll_slice = poll_slice
        self._preserve_terminal_success = False
        self._storage_mismatch = False
        self.polls = 0
        self.trace = TraceContext()
        self._upstream = None
        self._published = None
        self._wake = None
        self._external_cancellation = None
        self._cancellation = None
        self._root_cancellations = None
        self._child_cancellations = None
        self._cancellation_forward = None
        self._captured_external_forward = None
        self._wake_armed = False
        self._owns_wake_cancellation = True
        self._observes_wake_cancellation = True
        self._work_frames = None
        self._cleanup_frames = None
        self._unsafe_step_frames = None
        self._unsafe_continuation_frontier = 0
        self._native_suspension = False

    @inline(.always)
    def _hold_continuation(
        self, var acknowledgment: ErasedLease
    ) raises MemoryError:
        """Transfer an already admitted clock tick to the current graph frontier.
        """
        if self._unsafe_continuation_frontier == 0:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        Pointer[Optional[ErasedLease], MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._unsafe_continuation_frontier
        )[] = (acknowledgment^)

    @inline(.always)
    def _acknowledge_continuation(mut self):
        self._native_suspension = True
        if self._unsafe_continuation_frontier != 0:
            Pointer[Optional[ErasedLease], MutUnsafeUntrackedOrigin](
                unsafe_from_address=self._unsafe_continuation_frontier
            )[] = None

    def work_memory(
        self, fallback: PreparedMemory
    ) raises MemoryError -> PreparedMemory:
        if case .some(ref selected) = self._work_frames:
            return selected.try_clone()
        return fallback.try_clone()

    def cleanup_memory(
        self, fallback: PreparedMemory
    ) raises MemoryError -> PreparedMemory:
        if case .some(ref selected) = self._cleanup_frames:
            return selected.try_clone()
        return fallback.try_clone()

    def try_capture(
        mut self, memory: PreparedMemory
    ) raises MemoryError -> Self:
        """Retain execution identity and authorities beyond this poll, without R.

        The temporary step-frame borrow stays confined to its original poll.
        New root identity is published only after checked admission succeeds.
        """
        var captured = Self(poll_slice=self.poll_slice)
        captured.cancellation_requested = self.cancellation_requested
        captured.mask_depth = self.mask_depth
        captured._preserve_terminal_success = self._preserve_terminal_success
        captured._storage_mismatch = self._storage_mismatch
        captured.polls = self.polls
        captured._wake_armed = self._wake_armed
        captured._owns_wake_cancellation = self._owns_wake_cancellation
        captured._observes_wake_cancellation = self._observes_wake_cancellation
        captured.trace = self.trace.try_clone()
        if self._upstream:
            captured._upstream = self._upstream.value().try_clone()
        if self._published:
            captured._published = self._published.value().try_clone()
        if self._work_frames:
            captured._work_frames = self._work_frames.value().try_clone()
        if self._cleanup_frames:
            captured._cleanup_frames = self._cleanup_frames.value().try_clone()
        if self._root_cancellations:
            captured._root_cancellations = (
                self._root_cancellations.value().try_clone()
            )
        if self._child_cancellations:
            captured._child_cancellations = (
                self._child_cancellations.value().try_clone()
            )
        if self._wake:
            captured._wake = self._wake.value().try_clone()
        if self._external_cancellation:
            captured._external_cancellation = (
                self._external_cancellation.value().try_clone()
            )
            if self._captured_external_forward:
                captured._captured_external_forward = (
                    self._captured_external_forward.value().try_clone()
                )
            elif captured._wake:
                captured._captured_external_forward = (
                    captured._external_cancellation.value().forward_to(
                        captured._wake.value(), memory
                    )
                )
        var token: Optional[Cancellation] = None
        var forwarding: Optional[CancellationForwardRegistration] = None
        if self._cancellation:
            captured._cancellation = self._cancellation.value().try_clone()
            if self._cancellation_forward:
                captured._cancellation_forward = (
                    self._cancellation_forward.value().try_clone()
                )
            elif captured._wake:
                captured._cancellation_forward = (
                    captured._cancellation.value().forward_to(
                        captured._wake.value(), memory
                    )
                )
        else:
            if self._root_cancellations:
                token = self._root_cancellations.value().reserve_detached()
            else:
                token = Cancellation.prepare(memory)
            if self.cancellation_requested:
                _ = token.value().request()
            captured._cancellation = token.value().try_clone()
            if self._wake:
                forwarding = token.value().forward_to(
                    self._wake.value(), memory
                )
                captured._cancellation_forward = forwarding.value().try_clone()
        if token:
            self._cancellation = token.take()
        if forwarding:
            self._cancellation_forward = forwarding.take()
        return captured^

    def _enable_cancellation(
        mut self, memory: PreparedMemory
    ) raises MemoryError:
        var token: Optional[Cancellation] = None
        var forwarding: Optional[CancellationForwardRegistration] = None
        if not self._cancellation:
            token = Cancellation.prepare(memory)
            if self.cancellation_requested:
                _ = token.value().request()
        if self._wake and not self._cancellation_forward:
            if token:
                forwarding = token.value().forward_to(
                    self._wake.value(), memory
                )
            else:
                forwarding = self._cancellation.value().forward_to(
                    self._wake.value(), memory
                )
        if token:
            self._cancellation = token.take()
        if forwarding:
            self._cancellation_forward = forwarding.take()

    def _cleanup_context(self) raises MemoryError -> Self:
        """Protect cleanup while retaining this run's readiness and trace."""
        var child = Self(poll_slice=self.poll_slice)
        child.mask_depth = 1
        child.trace = self.trace.try_clone()
        child._owns_wake_cancellation = False
        child._observes_wake_cancellation = False
        if self._root_cancellations:
            child._root_cancellations = (
                self._root_cancellations.value().try_clone()
            )
        if self._child_cancellations:
            child._child_cancellations = (
                self._child_cancellations.value().try_clone()
            )
        if case .some(ref wake) = self._wake:
            child._wake = wake.try_clone()
        if case .some(ref selected) = self._cleanup_frames:
            child._work_frames = selected.try_clone()
            child._cleanup_frames = selected.try_clone()
        elif case .some(ref work) = self._work_frames:
            child._work_frames = work.try_clone()
        return child^

    def _arm_wake(
        mut self, mut listener: Optional[_RunWake]
    ) raises MemoryError:
        if not self._wake:
            return
        ref wake = self._wake.value()
        if not listener or not listener.value().same_channel(wake):
            listener = wake.try_clone()
        self._wake_armed = True

    def arm_return_waker(mut self) raises MemoryError -> Optional[ReturnWaker]:
        """Arm readiness and return a checked ReturnWaker aliasing this driver's wake channel.
        """
        if not self._wake:
            return None
        self._wake_armed = True
        return self._wake.value().return_waker()

    @inline(.always)
    def _inherit_readiness(mut self, child: Self):
        if child._wake_armed and child._wake and self._wake:
            if self._wake.value().same_channel(child._wake.value()):
                self._wake_armed = True

    @inline(.always)
    def interrupted(self) -> Bool:
        if self.mask_depth != 0:
            return False
        if self.cancellation_requested:
            return True
        if (
            self._external_cancellation
            and self._external_cancellation.value().is_requested()
        ):
            return True
        if self._cancellation and self._cancellation.value().is_requested():
            return True
        if (
            self._observes_wake_cancellation
            and self._wake
            and self._wake.value().cancellation_requested()
        ):
            return True
        if not self._upstream:
            return False
        return _linked_cancellation(self._upstream)

    def _retain_inherited_cancellation(
        self,
    ) raises MemoryError -> _InheritedCancellation:
        var upstream: Optional[SharedErasedLease] = None
        var wake: Optional[_RunWake] = None
        var external: Optional[Cancellation] = None
        var token: Optional[Cancellation] = None
        if self._upstream:
            upstream = self._upstream.value().try_clone()
        if self._observes_wake_cancellation and self._wake:
            wake = self._wake.value().try_clone()
        if self.mask_depth == 0 and self._external_cancellation:
            external = self._external_cancellation.value().try_clone()
        if self.mask_depth == 0 and self._cancellation:
            token = self._cancellation.value().try_clone()
        return _InheritedCancellation(upstream^, wake^, external^, token^)

    def request_cancel(mut self):
        self.cancellation_requested = True
        if self._cancellation:
            _ = self._cancellation.value().request()
        if self._published:
            _cancellation_link(self._published.value())[].requested.store[
                ordering=Ordering.release
            ](1)
        if self._owns_wake_cancellation and self._wake:
            _ = self._wake.value().request_cancel()

    def _fork(mut self, memory: PreparedMemory) raises MemoryError -> Self:
        var child = Self(poll_slice=self.poll_slice)
        if case .some(ref selected) = self._work_frames:
            child._work_frames = selected.try_clone()
        if case .some(ref selected) = self._cleanup_frames:
            child._cleanup_frames = selected.try_clone()
        # Clone before mutating the parent link, including protected forks.
        child.trace = self.trace.try_clone()
        if self._root_cancellations:
            child._root_cancellations = (
                self._root_cancellations.value().try_clone()
            )
        if self._child_cancellations:
            child._child_cancellations = (
                self._child_cancellations.value().try_clone()
            )
        if self._cancellation or self._root_cancellations:
            if self.mask_depth != 0 or not self._cancellation:
                if self._root_cancellations:
                    child._cancellation = (
                        self._root_cancellations.value().reserve_detached()
                    )
                else:
                    child._cancellation = Cancellation.prepare(memory)
            elif self._child_cancellations:
                child._cancellation = (
                    self._child_cancellations.value().reserve_linked(
                        self._cancellation.value()
                    )
                )
            else:
                child._cancellation = self._cancellation.value().try_child(
                    memory
                )
        if self.mask_depth == 0 and self._external_cancellation:
            child._external_cancellation = (
                self._external_cancellation.value().try_clone()
            )
        if case .some(ref wake) = self._wake:
            child._wake = wake.try_clone()
            child._owns_wake_cancellation = False
            if child._cancellation:
                child._cancellation_forward = (
                    child._cancellation.value().forward_to(wake, memory)
                )
        if self.mask_depth != 0:
            # Protected work has independent cancellation. Keep the driver's
            # readiness channel so its parent can still await child progress.
            child._observes_wake_cancellation = False
            return child^
        child._observes_wake_cancellation = self._observes_wake_cancellation
        if self._published:
            ref published = self._published.value()
            child._upstream = published.try_clone()
        else:
            var upstream: Optional[SharedErasedLease] = None
            if self._upstream:
                ref ancestor = self._upstream.value()
                upstream = ancestor.try_clone()
            var published, child_upstream = memory._reserve_shared_pair[
                _CancellationLink
            ](
                _CancellationLink(
                    Atomic(Int64(self.cancellation_requested)), upstream^
                )
            )
            child._upstream = child_upstream^.erase()
            self._published = published^.erase()
        return child^


struct _ContinuationBorrow(Movable):
    """Reborrow one invocation's frontier during a synchronous child poll."""

    var _context: Pointer[RunContext, MutUnsafeUntrackedOrigin]
    var _previous: Int
    var _parent: Pointer[RunContext, MutUnsafeUntrackedOrigin]
    var _previous_suspension: Bool

    def __init__(out self, mut child: RunContext, mut parent: RunContext):
        # Confined to the child poll's lexical call. Never retain this guard
        # in a task, callback, context snapshot or operation state.
        self._context = Pointer[RunContext, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=child))
        )
        self._previous = child._unsafe_continuation_frontier
        self._parent = Pointer[RunContext, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=parent))
        )
        self._previous_suspension = child._native_suspension
        child._native_suspension = False
        child._unsafe_continuation_frontier = (
            parent._unsafe_continuation_frontier
        )

    def __deinit__(deinit self):
        self._parent[]._native_suspension = (
            self._parent[]._native_suspension
            or self._context[]._native_suspension
        )
        self._context[]._native_suspension = (
            self._previous_suspension or self._context[]._native_suspension
        )
        self._context[]._unsafe_continuation_frontier = self._previous


trait PendingOperation(Deinitable, Movable):
    """A lazy factory and its pending state; None means accepted work remains.

    The first poll may start work. Later polls must settle accepted work and
    cleanup before returning an outcome, including after interruption.
    """

    comptime A: Movable & Deinitable
    comptime E: Movable & Deinitable

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        ...

    def cancelled(self) -> Self.E:
        ...

    @inline(.always)
    def request_interrupt(mut self):
        """Signal independently running work before its next settlement poll."""
        pass

    def driver_lost(self) -> Self.E:
        ...

    @inline(.always)
    def settle_driver_loss(mut self) -> Self.E:
        """Synchronously settle accepted ownership before returning loss E.

        The default delegates classification to driver_lost. Operations owning
        accepted workers override this to cancel/join and retain cleanup reasons.
        This method cannot suspend and does not provide asynchronous destruction.
        """
        return self.driver_lost()

    @inline(.always)
    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        """Preserve a joined terminal acquisition when a provider overrides it.
        """
        return Outcome[Self.A, Self.E].failure(self.settle_driver_loss())


trait ComposedOperation(PendingOperation):
    """A graph evaluator whose quantum yield is not a native suspension.

    Poll nested operations with _poll_operation so actual native waits publish
    their boundary. A composition alone cannot acknowledge clock custody.
    """

    pass


@inline(.always)
def _poll_operation[
    Op: PendingOperation
](mut operation: Op, mut context: RunContext) -> Optional[Outcome[Op.A, Op.E]]:
    var result = operation.poll(context)
    comptime if not conforms_to(Op, ComposedOperation):
        if not result:
            context._acknowledge_continuation()
    return result^


trait _BlockingJoinableOperation(PendingOperation):
    """Provider work that can use its native wait after a pending poll."""

    def _wait_for_completion(mut self):
        ...


trait PollScope(Movable):
    """Native instrumentation guard dropped before a poll returns or callback ends.
    """

    pass


trait PollInstrumentation(Movable):
    """Native context selected through the application's environment for an Effect.
    """

    comptime Guard: PollScope

    def enter_scope(self, trace: TraceContext) raises Defect -> Self.Guard:
        ...


trait PreparedPollHook(Deinitable, Movable):
    """Zero-allocation prepared poll instrumentation hook."""

    def on_poll_enter(self, trace: TraceContext):
        ...

    def on_poll_exit(self, trace: TraceContext):
        ...


@fieldwise_init
struct PreparedPollInstrumentation[Hook: PreparedPollHook](
    Movable, UnsafeAuditedCapture
):
    """Prepared poll instrumentation retaining an audited hook."""

    var _hook: Self.Hook

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Hook]()

    @inline(.always)
    def enter(self, trace: TraceContext):
        self._hook.on_poll_enter(trace)

    @inline(.always)
    def exit(self, trace: TraceContext):
        self._hook.on_poll_exit(trace)
