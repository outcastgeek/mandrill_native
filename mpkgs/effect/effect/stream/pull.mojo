"""Lazy bounded pull with admitted payload ownership and source retirement."""
from std.collections import Array
from ..memory.storage import PreparedMemory, MemoryError, Reservation, SlotLease
from ..core.outcome import (
    LibraryDefect,
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    CleanupRecord,
)
from ..core.computation import Effect, HasMemory, Exit
from ..runtime.poll import PendingOperation, RunContext
from ..core.capture import require_owned_capture, UnsafeAuditedCapture

from .protocol import PreparedStreamPull, _require_owned_pull
from .retirement import _StreamShutdown


def _memory_failure[
    E: Movable & Deinitable
](error: MemoryError) -> FailureReason[E]:
    return FailureReason[E].refused(
        Refusal(error.requested, error.available, 0, error.code)
    )


struct StreamAdmission[P: PreparedStreamPull](Movable, UnsafeAuditedCapture):
    """Pre-admitted source/control custody; reserving it invokes no factory."""

    var _source: Reservation[Self.P]
    var _cleanup: Reservation[CleanupRecord[Self.P.Error]]
    var _shutdown: _StreamShutdown[Self.P]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Unsafe owner evidence: checked reservations/leases retain backing.

        Every application type hidden by the source or terminal sum is checked;
        no R borrow is retained by this control record.
        """
        _require_owned_pull[Self.P]()
        require_owned_capture[SlotLease[Self.P]]()
        require_owned_capture[Reservation[CleanupRecord[Self.P.Error]]]()
        require_owned_capture[_StreamShutdown[Self.P]]()

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        _require_owned_pull[Self.P]()
        self._source = memory.reserve[Self.P]()
        self._cleanup = memory.reserve[CleanupRecord[Self.P.Error]]()
        self._shutdown = _StreamShutdown[Self.P].prepare(memory)

    def start[
        I: Movable & Deinitable,
        R: HasMemory,
        factory: def(I, mut R) thin -> Exit[Self.P, Self.P.Error],
    ](deinit self, input: I, mut env: R) -> Exit[
        PreparedStream[Self.P], Self.P.Error
    ]:
        """Invoke the source factory after source, cleanup and driver admission.
        """
        try:
            var created = factory(input, env)
            var source = created^.take()
            return Exit[PreparedStream[Self.P], Self.P.Error].success(
                PreparedStream[Self.P](
                    unsafe_source=self._source^.initialize(source^),
                    unsafe_cleanup=self._cleanup^,
                    unsafe_shutdown=self._shutdown^,
                )
            )
        except error:
            return Exit[PreparedStream[Self.P], Self.P.Error].failure(error^)


struct PreparedStream[P: PreparedStreamPull](Movable, UnsafeAuditedCapture):
    """Own a pinned source with a retirement driver admitted before startup.

    Explicit close polls with the caller's context. Unobserved destruction and
    driver loss activate and join the preadmitted native retirement worker.
    """

    var _shutdown: _StreamShutdown[Self.P]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Unsafe owner evidence: checked reservations/leases retain backing.

        Every application type hidden by the source or terminal sum is checked;
        no R borrow is retained by this control record.
        """
        _require_owned_pull[Self.P]()
        require_owned_capture[SlotLease[Self.P]]()
        require_owned_capture[Reservation[CleanupRecord[Self.P.Error]]]()
        require_owned_capture[_StreamShutdown[Self.P]]()

    def __init__(
        out self,
        *,
        var unsafe_source: SlotLease[Self.P],
        var unsafe_cleanup: Reservation[CleanupRecord[Self.P.Error]],
        var unsafe_shutdown: _StreamShutdown[Self.P],
    ):
        """Unsafe: bind owned source/cleanup to its pre-start admitted driver.

        Prepare unsafe_shutdown before creating the source or accepting work.
        P/Item/Error must satisfy checked ownership; use StreamAdmission for
        safe startup. This ownership handoff performs no fallible admission.
        """
        unsafe_shutdown.bind(unsafe_source^, unsafe_cleanup^)
        self._shutdown = unsafe_shutdown^

    def request_interrupt(mut self):
        self._shutdown._unsafe_state().request_interrupt()

    def _settle_close(mut self) -> Exit[NoneType, Self.P.Error]:
        # Source/output owners remain admitted through the native join.
        return self._shutdown.join()

    def begin_close(mut self, var primary: Exit[NoneType, Self.P.Error]):
        """Record the first terminal reason before protected retirement."""
        self._shutdown._unsafe_state().begin_close(primary^)

    def is_closed(self) -> Bool:
        return self._shutdown._state.value().is_closed()

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.P.Error]]:
        """Preserve the caller's context through protected source retirement."""
        return self._shutdown._unsafe_state().poll_close(context)

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.P.Item], Self.P.Error]]:
        """Pull once; terminal publication waits until the source has retired.
        """
        ref state = self._shutdown._unsafe_state()
        if state._closed:
            return Exit[Optional[Self.P.Item], Self.P.Error].success(None)
        if not state._primary:
            if context.interrupted():
                state.begin_close(
                    Exit[NoneType, Self.P.Error].failure(
                        FailureReason[Self.P.Error].interrupted()
                    )
                )
            else:
                var next_item = state._source.value().value().poll_next(context)
                if not next_item:
                    return None
                try:
                    var item = next_item.take().take()
                    if item and not context.interrupted():
                        return Exit[
                            Optional[Self.P.Item], Self.P.Error
                        ].success(item^)
                    if context.interrupted():
                        state.begin_close(
                            Exit[NoneType, Self.P.Error].failure(
                                FailureReason[Self.P.Error].interrupted()
                            )
                        )
                    else:
                        state.begin_close(
                            Exit[NoneType, Self.P.Error].success(None)
                        )
                except error:
                    # A refused pull leaves source state available for retry.
                    # A consuming sink decides when that failure becomes terminal.
                    return Exit[Optional[Self.P.Item], Self.P.Error].failure(
                        error^
                    )
        var retired = state.poll_close(context)
        if not retired:
            return None
        try:
            _ = retired.take().take()
            return Exit[Optional[Self.P.Item], Self.P.Error].success(None)
        except error:
            return Exit[Optional[Self.P.Item], Self.P.Error].failure(error^)


struct _Buffer[A: Movable & Deinitable, capacity: Int](
    Movable, UnsafeAuditedCapture
):
    var items: Array[Optional[Self.A], Self.capacity]
    var count: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Unsafe layout evidence: inline optional cells retain exactly A."""
        require_owned_capture[Self.A]()

    def __init__(out self):
        comptime assert (
            Self.capacity >= 0
        ), "stream capacity must be nonnegative"
        self.items = Array[Optional[Self.A], Self.capacity](
            fill_with=lambda (index: Int) -> Optional[Self.A]: None
        )
        self.count = 0


struct StreamBatch[A: Movable & Deinitable, capacity: Int](
    Movable, Sized, UnsafeAuditedCapture
):
    """Affine output backing retaining initialized move-only items after return.
    """

    var _unsafe_owner: SlotLease[_Buffer[Self.A, Self.capacity]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Unsafe owner evidence: the typed lease owns its initialized array."""
        require_owned_capture[Self.A]()
        require_owned_capture[SlotLease[_Buffer[Self.A, Self.capacity]]]()

    def __init__(
        out self, *, var unsafe_owner: SlotLease[_Buffer[Self.A, Self.capacity]]
    ):
        """Unsafe: transfer an initialized buffer with exactly count live items.

        Each A must own its retained dependencies. Checked stream builders
        establish this before admission; this bridge assumes it.
        """
        self._unsafe_owner = unsafe_owner^

    def __len__(self) -> Int:
        return self._unsafe_owner.value().count

    def with_item[
        B: Movable, Inspect: def(Self.A) -> B
    ](self, index: Int, inspect: Inspect) -> Optional[B]:
        """Borrow one item; no reference to the callback input can escape."""
        if index < 0 or index >= len(self):
            return None
        return inspect(self._unsafe_owner.value().items[index].value())

    def pop_front(mut self) -> Optional[Self.A]:
        """Move the first item out; unread items retain this same physical slot.
        """
        if len(self) == 0:
            return None
        var item = self._unsafe_owner.value().items[0].take()
        var count = self._unsafe_owner.value().count
        for index in range(1, count):
            self._unsafe_owner.value().items[index - 1] = (
                self._unsafe_owner.value().items[index].take()
            )
        self._unsafe_owner.value().count -= 1
        return item^


struct CollectOperation[P: PreparedStreamPull, capacity: Int, take_only: Bool](
    PendingOperation, UnsafeAuditedCapture
):
    """One bounded pull per poll; publication follows close and payload retirement.
    """

    comptime A = StreamBatch[Self.P.Item, Self.capacity]
    comptime E = FailureReason[Self.P.Error]
    var _stream: Optional[PreparedStream[Self.P]]
    var _output: Optional[SlotLease[_Buffer[Self.P.Item, Self.capacity]]]
    var _initial: Optional[Self.E]
    var _early: Bool
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Unsafe control layout: source closes before its retained output drops.
        """
        _require_owned_pull[Self.P]()
        require_owned_capture[PreparedStream[Self.P]]()
        require_owned_capture[StreamBatch[Self.P.Item, Self.capacity]]()
        require_owned_capture[FailureReason[Self.P.Error]]()

    def __init__(
        out self,
        var stream: PreparedStream[Self.P],
        var output: SlotLease[_Buffer[Self.P.Item, Self.capacity]],
    ):
        self._stream = stream^
        self._output = output^
        self._initial = None
        self._early = False
        self._done = False

    def __init__(out self, var failure: Self.E):
        self._stream = None
        self._output = None
        self._initial = failure^
        self._early = False
        self._done = False

    def __init__(
        out self, var empty: SlotLease[_Buffer[Self.P.Item, Self.capacity]]
    ):
        self._stream = None
        self._output = empty^
        self._initial = None
        self._early = True
        self._done = False

    def __deinit__(deinit self):
        # Settle source-owned work before retiring retained output payloads.
        if self._stream:
            var retiring = self._stream.take()
            _ = retiring^
        if self._output:
            _ = self._output.take()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if case .some(ref stream) = self._stream:
            stream.request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        var lost = self.driver_lost()
        if case .some(ref stream) = self._stream:
            stream.request_interrupt()
            stream.begin_close(Exit[NoneType, Self.P.Error].failure(lost^))
            var settled = stream._settle_close()
            self._done = True
            self._stream = None
            self._output = None
            try:
                _ = settled^.take()
            except reason:
                return reason^
            return self.driver_lost()
        return lost^

    def _success(mut self) -> Optional[Outcome[Self.A, Self.E]]:
        self._done = True
        self._stream = None
        return Outcome[Self.A, Self.E].success(
            Self.A(unsafe_owner=self._output.take())
        )

    def _failure(
        mut self, var reason: Self.E
    ) -> Optional[Outcome[Self.A, Self.E]]:
        self._done = True
        self._stream = None
        self._output = None
        return Outcome[Self.A, Self.E].failure(reason^)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._done:
            return None
        if self._initial:
            return self._failure(self._initial.take())
        if not self._stream:
            if context.interrupted():
                return self._failure(self.cancelled())
            return self._success()
        if self._early:
            var retired = self._stream.value().poll_close(context)
            if not retired:
                return None
            try:
                _ = retired.take().take()
                return self._success()
            except error:
                return self._failure(error^)
        var next_item = self._stream.value().poll_next(context)
        if not next_item:
            return None
        try:
            var item = next_item.take().take()
            if not item:
                return self._success()
            if self._output.value().value().count == Self.capacity:
                self._output = None
                self._stream.value().begin_close(
                    Exit[NoneType, Self.P.Error].failure(
                        Self.E.defected(
                            Defect.library(
                                LibraryDefect.StreamCollectionLimitExceeded
                            )
                        )
                    )
                )
                self._early = True
                return None
            var index = self._output.value().value().count
            self._output.value().value().items[index] = item.take()
            self._output.value().value().count += 1
            comptime if Self.take_only:
                if self._output.value().value().count == Self.capacity:
                    self._stream.value().begin_close(
                        Exit[NoneType, Self.P.Error].success(None)
                    )
                    self._early = True
            return None
        except error:
            if self._stream.value().is_closed():
                return self._failure(error^)
            self._output = None
            self._stream.value().begin_close(
                Exit[NoneType, Self.P.Error].failure(error^)
            )
            self._early = True
            return None


def _collect_factory[
    I: Movable & Deinitable,
    P: PreparedStreamPull,
    R: HasMemory,
    capacity: Int,
    take_only: Bool,
    factory: def(I, mut R) thin -> Exit[P, P.Error],
](input: I, mut env: R) -> CollectOperation[P, capacity, take_only]:
    comptime Op = CollectOperation[P, capacity, take_only]
    var output: Reservation[_Buffer[P.Item, capacity]]
    try:
        output = env.memory().reserve[_Buffer[P.Item, capacity]]()
    except error:
        return Op(_memory_failure[P.Error](error))
    comptime if take_only and capacity == 0:
        return Op(output^.initialize(_Buffer[P.Item, capacity]()))
    var source: StreamAdmission[P]
    try:
        source = StreamAdmission[P](env.memory())
    except error:
        return Op(_memory_failure[P.Error](error))
    var stream = source^.start[I, R, factory](input, env)
    try:
        var owner = stream^.take()
        return Op(owner^, output^.initialize(_Buffer[P.Item, capacity]()))
    except error:
        return Op(error^)


def collect_stream[
    I: Movable & Deinitable,
    P: PreparedStreamPull,
    R: HasMemory,
    capacity: Int,
    factory: def(I, mut R) thin -> Exit[P, P.Error],
    on_memory: def(MemoryError) thin -> P.Error,
](var input: I, mut construction: PreparedMemory) -> Effect[
    StreamBatch[P.Item, capacity], P.Error, R
]:
    """Collect lazily into one bounded lease; overflow is an unclassified defect.
    """
    require_owned_capture[I]()
    _require_owned_pull[P]()
    comptime assert capacity >= 0, "stream capacity must be nonnegative"
    return Effect[StreamBatch[P.Item, capacity], P.Error, R].pending_reason[
        I,
        CollectOperation[P, capacity, False],
        _collect_factory[I, P, R, capacity, False, factory],
        on_memory,
    ](input^, construction)


def take_stream[
    I: Movable & Deinitable,
    P: PreparedStreamPull,
    R: HasMemory,
    capacity: Int,
    factory: def(I, mut R) thin -> Exit[P, P.Error],
    on_memory: def(MemoryError) thin -> P.Error,
](var input: I, mut construction: PreparedMemory) -> Effect[
    StreamBatch[P.Item, capacity], P.Error, R
]:
    """Stop after capacity items, await close and never pull an extra item."""
    require_owned_capture[I]()
    _require_owned_pull[P]()
    comptime assert capacity >= 0, "stream capacity must be nonnegative"
    return Effect[StreamBatch[P.Item, capacity], P.Error, R].pending_reason[
        I,
        CollectOperation[P, capacity, True],
        _collect_factory[I, P, R, capacity, True, factory],
        on_memory,
    ](input^, construction)
