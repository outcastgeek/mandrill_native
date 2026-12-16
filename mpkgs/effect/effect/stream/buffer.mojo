"""Bounded concurrent buffering and two-source merging for scoped Streams.

Matches Rust `Stream::buffer` and `Stream::merge`:
- `StreamBufferOptions` validates positive capacity and pull_batch.
- Producer child fibers run inside the opening `SharedScope[E]` via the canonical
  `HasTaskSpawner` / `fork_shared_effect_recipe_with_storage` engine.
- Queued values drain before observing terminal outcomes; failure in either merged
  producer cancels its peer; downstream cancellation interrupts producers and
  retires unread buffered items.
"""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.iteration import iterate_with_storage
from ..core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    Refusal,
)
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..memory.buffer import PreparedValues
from ..runtime.max_cpu import RawEffectFiberOperation
from ..runtime.poll import PendingOperation, RunContext
from ..runtime.shared_fork import (
    HasTaskSpawner,
    fork_shared_effect_recipe_with_storage,
)
from ..runtime.wake import _RunWake
from ..scope.owner import OwnedFiber
from ..scope.shared import SharedScope
from .cold import Chunk, EffectStreamReader, StreamReader, Stream


struct StreamBufferOptions(Equatable, ImplicitlyCopyable, UnsafeAuditedCapture):
    """Explicit element capacity and maximum values returned per pull."""

    var capacity: Int
    var pull_batch: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, capacity: Int, pull_batch: Int) raises MemoryError:
        if capacity <= 0 or pull_batch <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        self.capacity = capacity
        self.pull_batch = pull_batch

    def __eq__(self, other: Self) -> Bool:
        return (
            self.capacity == other.capacity
            and self.pull_batch == other.pull_batch
        )


struct _BufferQueue[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var values: PreparedValues[Self.A]
    var capacity: Int
    var terminal_observed: Bool
    var closed: Bool
    var pull_busy: Bool
    var consumer_wake: Optional[_RunWake]
    var producer_wake_0: Optional[_RunWake]
    var producer_wake_1: Optional[_RunWake]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    def __init__(out self, var values: PreparedValues[Self.A], capacity: Int):
        self.gate = BlockingSpinLock()
        self.values = values^
        self.capacity = capacity
        self.terminal_observed = False
        self.closed = False
        self.pull_busy = False
        self.consumer_wake = None
        self.producer_wake_0 = None
        self.producer_wake_1 = None

    def _take_producer_wakes_locked(
        mut self,
    ) -> Tuple[Optional[_RunWake], Optional[_RunWake]]:
        var w0: Optional[_RunWake] = None
        var w1: Optional[_RunWake] = None
        if self.producer_wake_0:
            w0 = self.producer_wake_0.take()
        if self.producer_wake_1:
            w1 = self.producer_wake_1.take()
        return w0^, w1^


def _notify_opt(var wake: Optional[_RunWake]):
    if case .some(ref w) = wake:
        w.notify()


def _notify_pair(var pair: Tuple[Optional[_RunWake], Optional[_RunWake]]):
    var w0, w1 = pair^
    _notify_opt(w0^)
    _notify_opt(w1^)


# ---------------------------------------------------------------------------
# Producer offer pending operation (suspends natively on _RunWake when full)
# ---------------------------------------------------------------------------


struct _OfferOp[Item: Movable & Deinitable, ErrorType: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.ErrorType]
    var queue: SharedSlot[_BufferQueue[Self.Item]]
    var slot_index: Int
    var item: Optional[Self.Item]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.ErrorType]()

    def __init__(
        out self,
        var queue: SharedSlot[_BufferQueue[Self.Item]],
        slot_index: Int,
        var item: Self.Item,
    ):
        self.queue = queue^
        self.slot_index = slot_index
        self.item = item^
        self.done = False

    def request_interrupt(mut self):
        self.item = None

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        if context.interrupted() or not self.item:
            self.item = None
            self.done = True
            return Outcome[NoneType, Self.E].failure(self.cancelled())
        var ptr = self.queue._unsafe_mut_pointer()
        var consumer: Optional[_RunWake] = None
        var status = 0  # 0=wait, 1=pushed, 2=closed
        var armed = False
        with BlockingScopedLock(ptr[].gate):
            if ptr[].closed or ptr[].terminal_observed:
                status = 2
            elif len(ptr[].values) < ptr[].capacity:
                ptr[].values._unsafe_append_reserved(self.item.take())
                if ptr[].consumer_wake:
                    consumer = ptr[].consumer_wake.take()
                status = 1
            else:
                try:
                    if self.slot_index == 0:
                        context._arm_wake(ptr[].producer_wake_0)
                    else:
                        context._arm_wake(ptr[].producer_wake_1)
                    armed = True
                except:
                    armed = False
        if status == 1:
            self.done = True
            _notify_opt(consumer^)
            return Outcome[NoneType, Self.E].success(None)
        if status == 2:
            self.item = None
            self.done = True
            return Outcome[NoneType, Self.E].failure(self.cancelled())
        if not armed:
            context._wake_armed = False
        return None


@fieldwise_init
struct _OfferCell[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var queue: SharedSlot[_BufferQueue[Self.A]]
    var slot_index: Int
    var item: Optional[Self.A]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()


def _start_offer[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    cell: SharedSlot[_OfferCell[A]],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _OfferOp[A, E]:
    var ptr = cell._unsafe_mut_pointer()
    return _OfferOp[A, E](
        ptr[].queue.try_clone(), ptr[].slot_index, ptr[].item.take()
    )


# ---------------------------------------------------------------------------
# Producer loop Effect
# ---------------------------------------------------------------------------


@fieldwise_init
struct _ProducerState[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var reader: StreamReader[Self.A, Self.E, Self.R]
    var queue: SharedSlot[_BufferQueue[Self.A]]
    var construction: EffectConstruction[Self.E, Self.R]
    var slot_index: Int
    var chunk: Optional[Chunk[Self.A]]
    var ended: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _producer_continue[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](state: SharedSlot[_ProducerState[A, E, R]], env: R,) -> Bool:
    return not state.value().ended


def _producer_after_pull[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    state: SharedSlot[_ProducerState[A, E, R]],
    var chunk: Chunk[A],
    mut env: R,
) -> Effect[SharedSlot[_ProducerState[A, E, R]], E, R]:
    var ptr = state._unsafe_mut_pointer()
    ptr[].ended = chunk.is_end()
    ptr[].chunk = chunk^
    if ptr[].ended:
        var qptr = ptr[].queue._unsafe_mut_pointer()
        var consumer: Optional[_RunWake] = None
        with BlockingScopedLock(qptr[].gate):
            if qptr[].consumer_wake:
                consumer = qptr[].consumer_wake.take()
        _notify_opt(consumer^)
    try:
        return Effect[
            SharedSlot[_ProducerState[A, E, R]], E, R
        ].from_result_once_with_storage(
            ptr[].construction,
            .success(state.try_clone()),
        )
    except error:
        return .construction_refused(ptr[].construction, error^)


def _producer_after_offer[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    state: SharedSlot[_ProducerState[A, E, R]],
    var done: NoneType,
    mut env: R,
) -> Effect[SharedSlot[_ProducerState[A, E, R]], E, R]:
    var ptr = state._unsafe_mut_pointer()
    try:
        return Effect[
            SharedSlot[_ProducerState[A, E, R]], E, R
        ].from_result_once_with_storage(
            ptr[].construction,
            .success(state.try_clone()),
        )
    except error:
        return .construction_refused(ptr[].construction, error^)


def _producer_step[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    var state: SharedSlot[_ProducerState[A, E, R]],
    mut env: R,
) -> Effect[
    SharedSlot[_ProducerState[A, E, R]], E, R
]:
    comptime Owner = SharedSlot[_ProducerState[A, E, R]]
    var ptr = state._unsafe_mut_pointer()
    ref construction = ptr[].construction
    if ptr[].chunk:
        var next = ptr[].chunk.value().take_next()
        if next:
            try:
                var cell = (
                    env.memory()
                    .reserve[_OfferCell[A]]()
                    .initialize(
                        _OfferCell[A](
                            ptr[].queue.try_clone(),
                            ptr[].slot_index,
                            next.take(),
                        )
                    )
                    .share()
                )
                var offer = Effect[NoneType, E, R].pending_reason_with_storage[
                    SharedSlot[_OfferCell[A]],
                    _OfferOp[A, E],
                    _start_offer[A, E, R],
                ](construction, cell^)
                return offer^.flat_map_with_storage[
                    Owner, Owner, _producer_after_offer[A, E, R]
                ](
                    construction,
                    state^,
                )
            except error:
                return .construction_refused(construction, error^)
        ptr[].chunk = None
    var pull = ptr[].reader.pull()
    return pull^.flat_map_with_storage[
        Owner, Owner, _producer_after_pull[A, E, R]
    ](construction, state^)


def _producer_finish[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    unused: NoneType,
    var state: SharedSlot[_ProducerState[A, E, R]],
) -> NoneType:
    var qptr = state.value().queue._unsafe_mut_pointer()
    var consumer: Optional[_RunWake] = None
    with BlockingScopedLock(qptr[].gate):
        if qptr[].consumer_wake:
            consumer = qptr[].consumer_wake.take()
    _notify_opt(consumer^)
    return None


def _make_producer_effect[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    var reader: StreamReader[A, E, R],
    queue: SharedSlot[_BufferQueue[A]],
    construction: EffectConstruction[E, R],
    slot_index: Int,
) -> Effect[NoneType, E, R]:
    comptime State = _ProducerState[A, E, R]
    comptime Owner = SharedSlot[State]
    try:
        var state = (
            construction.memory()
            .reserve[State]()
            .initialize(
                State(
                    reader^,
                    queue.try_clone(),
                    construction.try_clone(),
                    slot_index,
                    None,
                    False,
                )
            )
            .share()
        )
        var seed = Effect[Owner, E, R].from_result_once_with_storage(
            construction, .success(state^)
        )
        var looped = iterate_with_storage[
            Owner,
            E,
            R,
            _producer_continue[A, E, R],
            _producer_step[A, E, R],
        ](construction, seed^)
        return looped^.map_with_storage[
            NoneType, NoneType, _producer_finish[A, E, R]
        ](construction, None)
    except error:
        return .construction_refused(construction, error^)


# ---------------------------------------------------------------------------
# Buffered/Merged consumer pull operation
# ---------------------------------------------------------------------------

comptime _ProducerFiber[
    E: Movable & Deinitable, R: HasTaskSpawner & Deinitable
] = OwnedFiber[RawEffectFiberOperation[NoneType, E, R, R.task_width], E]


struct _BufferedReaderState[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](Movable, UnsafeAuditedCapture):
    var queue: SharedSlot[_BufferQueue[Self.A]]
    var left: Optional[_ProducerFiber[Self.E, Self.R]]
    var right: Optional[_ProducerFiber[Self.E, Self.R]]
    var batch: Int
    var memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var queue: SharedSlot[_BufferQueue[Self.A]],
        var left: Optional[_ProducerFiber[Self.E, Self.R]],
        var right: Optional[_ProducerFiber[Self.E, Self.R]],
        batch: Int,
        var memory: PreparedMemory,
    ):
        self.queue = queue^
        self.left = left^
        self.right = right^
        self.batch = batch
        self.memory = memory^

    def cancel_all(mut self):
        if self.left:
            self.left.value().request_interrupt()
        if self.right:
            self.right.value().request_interrupt()
        var qptr = self.queue._unsafe_mut_pointer()
        var wakes: Tuple[Optional[_RunWake], Optional[_RunWake]]
        with BlockingScopedLock(qptr[].gate):
            qptr[].closed = True
            qptr[].terminal_observed = True
            wakes = qptr[]._take_producer_wakes_locked()
            while case .some(var dropped) = qptr[].values.pop():
                _ = dropped^
        _notify_pair(wakes^)


struct _BufferedPullOp[
    Item: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Chunk[Self.Item]
    comptime E = FailureReason[Self.ErrorType]
    var state: SharedSlot[
        _BufferedReaderState[Self.Item, Self.ErrorType, Self.R]
    ]
    var claimed: Bool
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.ErrorType]()

    def __init__(
        out self,
        var state: SharedSlot[
            _BufferedReaderState[Self.Item, Self.ErrorType, Self.R]
        ],
    ):
        self.state = state^
        self.claimed = False
        self.done = False

    def _release_pull(mut self):
        if self.claimed:
            var qptr = self.state.value().queue._unsafe_mut_pointer()
            with BlockingScopedLock(qptr[].gate):
                qptr[].pull_busy = False
            self.claimed = False

    def __deinit__(deinit self):
        self._release_pull()

    def request_interrupt(mut self):
        self.state._unsafe_mut_pointer()[].cancel_all()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def _try_drain(
        mut self,
    ) -> Outcome[Optional[Chunk[Self.Item]], MemoryError]:
        var ptr = self.state._unsafe_mut_pointer()
        var qptr = ptr[].queue._unsafe_mut_pointer()
        var wakes: Tuple[Optional[_RunWake], Optional[_RunWake]] = (None, None)
        var chunk: Optional[Chunk[Self.Item]] = None
        with BlockingScopedLock(qptr[].gate):
            if qptr[].terminal_observed:
                chunk = Chunk[Self.Item].end()
            elif len(qptr[].values) > 0:
                var take_count = min(ptr[].batch, len(qptr[].values))
                if take_count == 1:
                    var one = qptr[].values.pop_front()
                    if one:
                        chunk = Chunk[Self.Item].one(one.take())
                else:
                    try:
                        var out = PreparedValues[Self.Item](
                            ptr[].memory, take_count
                        )
                        for _ in range(take_count):
                            var next = qptr[].values.pop_front()
                            if not next:
                                break
                            out._unsafe_append_reserved(next.take())
                        chunk = Chunk[Self.Item].values(out^)
                    except error:
                        return .failure(error^)
                wakes = qptr[]._take_producer_wakes_locked()
        _notify_pair(wakes^)
        return .success(chunk^)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Chunk[Self.Item], Self.E]]:
        if self.done:
            return None
        if context.interrupted():
            self.state._unsafe_mut_pointer()[].cancel_all()
            self._release_pull()
            self.done = True
            return Outcome[Chunk[Self.Item], Self.E].failure(self.cancelled())
        var ptr = self.state._unsafe_mut_pointer()
        var qptr = ptr[].queue._unsafe_mut_pointer()
        if not self.claimed:
            var acquired = False
            with BlockingScopedLock(qptr[].gate):
                if not qptr[].pull_busy:
                    qptr[].pull_busy = True
                    acquired = True
            if not acquired:
                context._wake_armed = False
                return None
            self.claimed = True
        while True:
            var drained = self._try_drain()
            var chunk: Optional[Chunk[Self.Item]]
            try:
                chunk = drained^.take()
            except error:
                self._release_pull()
                self.done = True
                return Outcome[Chunk[Self.Item], Self.E].failure(
                    Self.E.refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
            if chunk:
                self._release_pull()
                self.done = True
                return Outcome[Chunk[Self.Item], Self.E].success(chunk.take())
            # Buffer empty: poll active producers to observe completion or failure.
            var settled_outcome: Optional[Outcome[NoneType, Self.E]] = None
            var settled_side = -1
            if ptr[].left:
                try:
                    var polled = ptr[].left.value().poll(context)
                    if polled:
                        settled_outcome = polled.take()
                        settled_side = 0
                except:
                    settled_outcome = Outcome[NoneType, Self.E].failure(
                        Self.E.defected(
                            Defect.library(
                                LibraryDefect.StreamProducerSlotMissing
                            )
                        )
                    )
                    settled_side = 0
            if settled_side == -1 and ptr[].right:
                try:
                    var polled = ptr[].right.value().poll(context)
                    if polled:
                        settled_outcome = polled.take()
                        settled_side = 1
                except:
                    settled_outcome = Outcome[NoneType, Self.E].failure(
                        Self.E.defected(
                            Defect.library(
                                LibraryDefect.StreamProducerSlotMissing
                            )
                        )
                    )
                    settled_side = 1
            if settled_side != -1:
                if settled_side == 0:
                    ptr[].left = None
                else:
                    ptr[].right = None
                var result = settled_outcome.take()
                if result.is_success():
                    # Re-check queue and remaining peer before ending.
                    continue
                # Producer failed: cancel peer immediately, drain queued values first if any.
                if ptr[].left:
                    ptr[].left.value().request_interrupt()
                if ptr[].right:
                    ptr[].right.value().request_interrupt()
                var after_fail = self._try_drain()
                try:
                    var pending = after_fail^.take()
                    if pending and not pending.value().is_end():
                        self._release_pull()
                        self.done = True
                        return Outcome[Chunk[Self.Item], Self.E].success(
                            pending.take()
                        )
                except:
                    pass
                var wakes: Tuple[Optional[_RunWake], Optional[_RunWake]]
                with BlockingScopedLock(qptr[].gate):
                    qptr[].terminal_observed = True
                    qptr[].closed = True
                    wakes = qptr[]._take_producer_wakes_locked()
                _notify_pair(wakes^)
                self._release_pull()
                self.done = True
                try:
                    _ = result^.take()
                    return Outcome[Chunk[Self.Item], Self.E].success(
                        Chunk[Self.Item].end()
                    )
                except reason:
                    return Outcome[Chunk[Self.Item], Self.E].failure(reason^)
            if not ptr[].left and not ptr[].right:
                with BlockingScopedLock(qptr[].gate):
                    qptr[].terminal_observed = True
                self._release_pull()
                self.done = True
                return Outcome[Chunk[Self.Item], Self.E].success(
                    Chunk[Self.Item].end()
                )
            # Register consumer wake and re-check for late data under the gate.
            var has_more = False
            var armed = False
            with BlockingScopedLock(qptr[].gate):
                if len(qptr[].values) > 0 or qptr[].terminal_observed:
                    has_more = True
                else:
                    try:
                        context._arm_wake(qptr[].consumer_wake)
                        armed = True
                    except:
                        armed = False
            if has_more:
                continue
            if not armed:
                context._wake_armed = False
            return None


def _start_buffered_pull[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    state: SharedSlot[_BufferedReaderState[A, E, R]],
    mut env: R,
    context: RunContext,
) raises MemoryError -> _BufferedPullOp[A, E, R]:
    return _BufferedPullOp[A, E, R](state.try_clone())


def _close_buffered[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    state: SharedSlot[_BufferedReaderState[A, E, R]],
    mut env: R,
) -> Outcome[
    NoneType, E
]:
    state._unsafe_mut_pointer()[].cancel_all()
    return .success(None)


@fieldwise_init
struct _BufferedStreamReader[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](EffectStreamReader, UnsafeAuditedCapture):
    comptime Item = Self.A
    comptime Error = Self.E
    comptime Environment = Self.R
    var state: SharedSlot[_BufferedReaderState[Self.A, Self.E, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def read(
        self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Effect[Chunk[Self.A], Self.E, Self.R]:
        try:
            return Effect[
                Chunk[Self.A], Self.E, Self.R
            ].pending_reason_with_storage[
                SharedSlot[_BufferedReaderState[Self.A, Self.E, Self.R]],
                _BufferedPullOp[Self.A, Self.E, Self.R],
                _start_buffered_pull[Self.A, Self.E, Self.R],
            ](
                construction, self.state.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Effect[NoneType, Self.E, Self.R]:
        try:
            return Effect[NoneType, Self.E, Self.R]._leaf_with_storage[
                SharedSlot[_BufferedReaderState[Self.A, Self.E, Self.R]],
                _close_buffered[Self.A, Self.E, Self.R],
            ](construction, self.state.try_clone())
        except error:
            return .construction_refused(construction, error^)


# ---------------------------------------------------------------------------
# Child environment projection helper for HasTaskSpawner
# ---------------------------------------------------------------------------


def _child_env[
    E: Movable & Deinitable, R: HasTaskSpawner & Deinitable
](unused: NoneType, parent: R,) raises FailureReason[E] -> R:
    try:
        return parent.task_environment()
    except error:
        raise FailureReason[E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


# ---------------------------------------------------------------------------
# Stream.buffer
# ---------------------------------------------------------------------------


@fieldwise_init
struct _BufferFactory[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](Movable, UnsafeAuditedCapture):
    var upstream: Stream[Self.A, Self.E, Self.R]
    var options: StreamBufferOptions

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _BufferAfterOpen[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](Movable, UnsafeAuditedCapture):
    var scope: SharedScope[Self.E]
    var construction: EffectConstruction[Self.E, Self.R]
    var options: StreamBufferOptions

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _BufferWrapWithConstruction[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](Movable, UnsafeAuditedCapture):
    var queue: SharedSlot[_BufferQueue[Self.A]]
    var batch: Int
    var construction: EffectConstruction[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _buffer_make_reader[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    wrap: _BufferWrapWithConstruction[A, E, R],
    var fiber: _ProducerFiber[E, R],
    mut env: R,
) -> Effect[_BufferedStreamReader[A, E, R], E, R]:
    comptime Reader = _BufferedStreamReader[A, E, R]
    try:
        var memory = env.memory().try_clone()
        var state = (
            memory.reserve[_BufferedReaderState[A, E, R]]()
            .initialize(
                _BufferedReaderState[A, E, R](
                    wrap.queue.try_clone(),
                    fiber^,
                    None,
                    wrap.batch,
                    memory.try_clone(),
                )
            )
            .share()
        )
        return Effect[Reader, E, R].from_result_once_with_storage(
            wrap.construction,
            Outcome[Reader, E].success(Reader(state^)),
        )
    except error:
        fiber.request_interrupt()
        return .construction_refused(wrap.construction, error^)


def _buffer_spawn_producer[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    ctx: _BufferAfterOpen[A, E, R],
    var upstream_reader: StreamReader[A, E, R],
    mut env: R,
) -> Effect[_BufferedStreamReader[A, E, R], E, R]:
    try:
        var values = PreparedValues[A](env.memory(), ctx.options.capacity)
        var queue = (
            env.memory()
            .reserve[_BufferQueue[A]]()
            .initialize(_BufferQueue[A](values^, ctx.options.capacity))
            .share()
        )
        var producer = _make_producer_effect[A, E, R](
            upstream_reader^, queue, ctx.construction, 0
        )
        var forked = fork_shared_effect_recipe_with_storage[
            NoneType,
            NoneType,
            E,
            R,
            R,
            _child_env[E, R],
        ](ctx.construction, None, producer^, ctx.scope)
        var wrap = _BufferWrapWithConstruction[A, E, R](
            queue^,
            ctx.options.pull_batch,
            ctx.construction.try_clone(),
        )
        return forked^.flat_map_with_storage[
            _BufferWrapWithConstruction[A, E, R],
            _BufferedStreamReader[A, E, R],
            _buffer_make_reader[A, E, R],
        ](ctx.construction, wrap^)
    except error:
        return .construction_refused(ctx.construction, error^)


def _open_buffered[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    factory: _BufferFactory[A, E, R],
    var scope: SharedScope[E],
    construction: EffectConstruction[E, R],
) -> Effect[_BufferedStreamReader[A, E, R], E, R]:
    try:
        var fork_scope = scope.try_clone()
        var opened = factory.upstream.open(scope)
        var ctx = _BufferAfterOpen[A, E, R](
            fork_scope^, construction.try_clone(), factory.options
        )
        return opened^.flat_map_with_storage[
            _BufferAfterOpen[A, E, R],
            _BufferedStreamReader[A, E, R],
            _buffer_spawn_producer[A, E, R],
        ](construction, ctx^)
    except error:
        return .construction_refused(construction, error^)


def buffer_stream[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    var upstream: Stream[A, E, R],
    options: StreamBufferOptions,
    construction: EffectConstruction[E, R],
) -> Stream[A, E, R]:
    """Prefetch upstream through a scoped child fiber bounded by options.capacity.
    """
    require_owned_capture[A]()
    require_owned_capture[E]()
    return Stream[A, E, R].from_effect_factory[
        _BufferedStreamReader[A, E, R],
        _BufferFactory[A, E, R],
        _open_buffered[A, E, R],
    ](_BufferFactory[A, E, R](upstream^, options), construction)


# ---------------------------------------------------------------------------
# Stream.merge
# ---------------------------------------------------------------------------


@fieldwise_init
struct _MergeFactory[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](Movable, UnsafeAuditedCapture):
    var left: Stream[Self.A, Self.E, Self.R]
    var right: Stream[Self.A, Self.E, Self.R]
    var options: StreamBufferOptions

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _MergeAfterLeft[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](Movable, UnsafeAuditedCapture):
    var right: Stream[Self.A, Self.E, Self.R]
    var scope: SharedScope[Self.E]
    var construction: EffectConstruction[Self.E, Self.R]
    var options: StreamBufferOptions

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _MergeAfterRight[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](Movable, UnsafeAuditedCapture):
    var left_reader: StreamReader[Self.A, Self.E, Self.R]
    var scope: SharedScope[Self.E]
    var construction: EffectConstruction[Self.E, Self.R]
    var options: StreamBufferOptions

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _MergeAfterLeftFork[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](Movable, UnsafeAuditedCapture):
    var right_reader: StreamReader[Self.A, Self.E, Self.R]
    var queue: SharedSlot[_BufferQueue[Self.A]]
    var scope: SharedScope[Self.E]
    var construction: EffectConstruction[Self.E, Self.R]
    var batch: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _MergeAfterRightFork[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](Movable, UnsafeAuditedCapture):
    var left_fiber: Optional[_ProducerFiber[Self.E, Self.R]]
    var queue: SharedSlot[_BufferQueue[Self.A]]
    var construction: EffectConstruction[Self.E, Self.R]
    var batch: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _merge_make_reader[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    ctx: SharedSlot[_MergeAfterRightFork[A, E, R]],
    var right_fiber: _ProducerFiber[E, R],
    mut env: R,
) -> Effect[_BufferedStreamReader[A, E, R], E, R]:
    comptime Reader = _BufferedStreamReader[A, E, R]
    var ptr = ctx._unsafe_mut_pointer()
    var left_fiber = ptr[].left_fiber.take()
    try:
        var memory = env.memory().try_clone()
        var state = (
            memory.reserve[_BufferedReaderState[A, E, R]]()
            .initialize(
                _BufferedReaderState[A, E, R](
                    ptr[].queue.try_clone(),
                    left_fiber^,
                    right_fiber^,
                    ptr[].batch,
                    memory.try_clone(),
                )
            )
            .share()
        )
        return Effect[Reader, E, R].from_result_once_with_storage(
            ptr[].construction,
            Outcome[Reader, E].success(Reader(state^)),
        )
    except error:
        return .construction_refused(ptr[].construction, error^)


def _merge_fork_right[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    ctx: _MergeAfterLeftFork[A, E, R],
    var left_fiber: _ProducerFiber[E, R],
    mut env: R,
) -> Effect[_BufferedStreamReader[A, E, R], E, R]:
    try:
        var right_producer = _make_producer_effect[A, E, R](
            ctx.right_reader.try_clone(),
            ctx.queue,
            ctx.construction,
            1,
        )
        var forked_right = fork_shared_effect_recipe_with_storage[
            NoneType,
            NoneType,
            E,
            R,
            R,
            _child_env[E, R],
        ](ctx.construction, None, right_producer^, ctx.scope)
        var wrap = (
            env.memory()
            .reserve[_MergeAfterRightFork[A, E, R]]()
            .initialize(
                _MergeAfterRightFork[A, E, R](
                    left_fiber^,
                    ctx.queue.try_clone(),
                    ctx.construction.try_clone(),
                    ctx.batch,
                )
            )
            .share()
        )
        return forked_right^.flat_map_with_storage[
            SharedSlot[_MergeAfterRightFork[A, E, R]],
            _BufferedStreamReader[A, E, R],
            _merge_make_reader[A, E, R],
        ](ctx.construction, wrap^)
    except error:
        left_fiber.request_interrupt()
        return .construction_refused(ctx.construction, error^)


def _merge_spawn_both[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    ctx: _MergeAfterRight[A, E, R],
    var right_reader: StreamReader[A, E, R],
    mut env: R,
) -> Effect[_BufferedStreamReader[A, E, R], E, R]:
    try:
        var values = PreparedValues[A](env.memory(), ctx.options.capacity)
        var queue = (
            env.memory()
            .reserve[_BufferQueue[A]]()
            .initialize(_BufferQueue[A](values^, ctx.options.capacity))
            .share()
        )
        var left_producer = _make_producer_effect[A, E, R](
            ctx.left_reader.try_clone(),
            queue,
            ctx.construction,
            0,
        )
        var forked_left = fork_shared_effect_recipe_with_storage[
            NoneType,
            NoneType,
            E,
            R,
            R,
            _child_env[E, R],
        ](ctx.construction, None, left_producer^, ctx.scope)
        var next_ctx = _MergeAfterLeftFork[A, E, R](
            right_reader^,
            queue^,
            ctx.scope.try_clone(),
            ctx.construction.try_clone(),
            ctx.options.pull_batch,
        )
        return forked_left^.flat_map_with_storage[
            _MergeAfterLeftFork[A, E, R],
            _BufferedStreamReader[A, E, R],
            _merge_fork_right[A, E, R],
        ](ctx.construction, next_ctx^)
    except error:
        return .construction_refused(ctx.construction, error^)


def _merge_open_right[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    ctx: _MergeAfterLeft[A, E, R],
    var left_reader: StreamReader[A, E, R],
    mut env: R,
) -> Effect[_BufferedStreamReader[A, E, R], E, R]:
    try:
        var right_opened = ctx.right.open(ctx.scope)
        var next_ctx = _MergeAfterRight[A, E, R](
            left_reader^,
            ctx.scope.try_clone(),
            ctx.construction.try_clone(),
            ctx.options,
        )
        return right_opened^.flat_map_with_storage[
            _MergeAfterRight[A, E, R],
            _BufferedStreamReader[A, E, R],
            _merge_spawn_both[A, E, R],
        ](ctx.construction, next_ctx^)
    except error:
        return .construction_refused(ctx.construction, error^)


def _open_merged[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    factory: _MergeFactory[A, E, R],
    var scope: SharedScope[E],
    construction: EffectConstruction[E, R],
) -> Effect[_BufferedStreamReader[A, E, R], E, R]:
    try:
        var right_scope = scope.try_clone()
        var left_opened = factory.left.open(scope)
        var ctx = _MergeAfterLeft[A, E, R](
            factory.right.try_clone(),
            right_scope^,
            construction.try_clone(),
            factory.options,
        )
        return left_opened^.flat_map_with_storage[
            _MergeAfterLeft[A, E, R],
            _BufferedStreamReader[A, E, R],
            _merge_open_right[A, E, R],
        ](construction, ctx^)
    except error:
        return .construction_refused(construction, error^)


def merge_streams[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    var left: Stream[A, E, R],
    var right: Stream[A, E, R],
    options: StreamBufferOptions,
    construction: EffectConstruction[E, R],
) -> Stream[A, E, R]:
    """Merge two scoped sources concurrently through one bounded buffer."""
    require_owned_capture[A]()
    require_owned_capture[E]()
    return Stream[A, E, R].from_effect_factory[
        _BufferedStreamReader[A, E, R],
        _MergeFactory[A, E, R],
        _open_merged[A, E, R],
    ](_MergeFactory[A, E, R](left^, right^, options), construction)


# ---------------------------------------------------------------------------
# Methods directly on Stream[A, E, R]
# ---------------------------------------------------------------------------


__extension Stream:
    def buffer[
        Env: HasTaskSpawner & Deinitable = Self.R
    ](
        deinit self,
        options: StreamBufferOptions,
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Self:
        from std.builtin.rebind import rebind, rebind_var

        return rebind_var[Self](
            buffer_stream[Self.A, Self.E, Env](
                rebind_var[Stream[Self.A, Self.E, Env]](self^),
                options,
                rebind[EffectConstruction[Self.E, Env]](construction),
            )
        )

    def merge[
        Env: HasTaskSpawner & Deinitable = Self.R
    ](
        deinit self,
        var other: Self,
        options: StreamBufferOptions,
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Self:
        from std.builtin.rebind import rebind, rebind_var

        return rebind_var[Self](
            merge_streams[Self.A, Self.E, Env](
                rebind_var[Stream[Self.A, Self.E, Env]](self^),
                rebind_var[Stream[Self.A, Self.E, Env]](other^),
                options,
                rebind[EffectConstruction[Self.E, Env]](construction),
            )
        )
