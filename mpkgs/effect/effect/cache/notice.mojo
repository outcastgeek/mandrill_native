"""Scope-owned native retirement of cache producer completion notices."""
from std.builtin._coroutine import _suspend_async
from std.runtime._asyncrt import RaisingTask, create_raising_task
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.atomic import Atomic
from ..core.capture import UnsafeAuditedCapture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ..memory.layout import MemoryLayout
from ..runtime.poll import RunContext
from ..runtime.wake import _RunWake, _schedule_resume

comptime _Address = Pointer[UInt8, MutUnsafeUntrackedOrigin]
comptime _NoticePoll = def(_Address, mut RunContext) thin -> Bool


def _unbound_poll(address: _Address, mut context: RunContext) -> Bool:
    return False


struct _NoticeRecord(Movable, UnsafeAuditedCapture):
    var owner: Optional[SharedErasedLease]
    var poll: _NoticePoll
    var next: Optional[SharedSlot[Self]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self.owner = None
        self.poll = _unbound_poll
        self.next = None


struct _NoticeState(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var wake: _RunWake
    var head: Optional[SharedSlot[_NoticeRecord]]
    var tail: Optional[Pointer[_NoticeRecord, MutUnsafeUntrackedOrigin]]
    var closing: Bool
    var pending: Int
    var settled: Atomic[Int64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Queue links own admitted records. The native drainer borrows this
        # stable cell until its separate external task owner joins it.
        pass

    def __init__(out self, var wake: _RunWake):
        self.gate = BlockingSpinLock()
        self.wake = wake^
        self.head = None
        self.tail = None
        self.closing = False
        self.pending = 0
        self.settled = Atomic[Int64](0)


@fieldwise_init
struct NoticeQueue(Movable, UnsafeAuditedCapture):
    var _owner: SharedSlot[_NoticeState]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def notify(self):
        self._owner.value().wake.notify()
        _ = self._owner

    def reserve(
        self, memory: PreparedMemory
    ) raises MemoryError -> NoticeTicket:
        """Admit an empty completion record before accepting producer work."""
        var state = self._owner._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            if state[].closing:
                raise MemoryError(MemoryError.Closed)
        var queue = self.try_clone()
        var record = (
            memory.reserve[_NoticeRecord]().initialize(_NoticeRecord()).share()
        )
        with BlockingScopedLock(state[].gate):
            if state[].closing:
                raise MemoryError(MemoryError.Closed)
            if state[].pending == Int.max:
                raise MemoryError(MemoryError.ArithmeticOverflow)
            state[].pending += 1
        return NoticeTicket(queue^, record^)


struct NoticeTicket(Movable, UnsafeAuditedCapture):
    var queue: NoticeQueue
    var record: Optional[SharedSlot[_NoticeRecord]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, var queue: NoticeQueue, var record: SharedSlot[_NoticeRecord]
    ):
        self.queue = queue^
        self.record = record^

    def __deinit__(deinit self):
        # A cold reservation may be abandoned or rejected before commit.
        # Resolve its handoff before destroying the record outside the gate.
        var state = self.queue._owner._unsafe_mut_pointer()
        if self.record:
            with BlockingScopedLock(state[].gate):
                state[].pending -= 1
            state[].wake.notify()
        _ = self.record^
        _ = self.queue^

    def bind(mut self, var owner: SharedErasedLease, poll: _NoticePoll):
        """Bind a preheld receipt immediately after successful task commit."""
        var state = self.queue._owner._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            var record = self.record.value()._unsafe_mut_pointer()
            record[].owner = owner^
            record[].poll = poll
        state[].wake.notify()
        _ = self.record
        _ = self.queue

    def publish(deinit self):
        """Transfer completion to the external drainer, without retaining."""
        var state = self.queue._owner._unsafe_mut_pointer()
        var record = self.record.take()
        var pointer = record._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            state[].pending -= 1
            if state[].tail:
                state[].tail.value()[].next = record^
            else:
                state[].head = record^
            state[].tail = pointer
        state[].wake.notify()
        _ = self.record^
        _ = self.queue^


struct NoticeDrainer(Movable, UnsafeAuditedCapture):
    comptime Task = RaisingTask[NoneType, MutUnsafeUntrackedOrigin._mlir_origin]
    var queue: NoticeQueue
    var task: Optional[Self.Task]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The native frame contains a nonowning pointer into queue. This owner
        # always stops/joins before releasing that queue; producers never own
        # NoticeDrainer or its native task, only counted NoticeQueue aliases.
        pass

    @staticmethod
    def state_layout() -> MemoryLayout:
        return MemoryLayout.of[_NoticeState]()

    @staticmethod
    def record_layout() -> MemoryLayout:
        return MemoryLayout.of[_NoticeRecord]()

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(memory)

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        var state = memory.reserve[_NoticeState]()
        var wake = _RunWake.prepare(memory)
        self.queue = NoticeQueue(state^.initialize(_NoticeState(wake^)).share())
        self.task = create_raising_task(
            _drain_notices(self.queue._owner._unsafe_mut_pointer())
        )

    def poll_close(self) -> Bool:
        """Request queue closure without joining a native task in a poll.

        The last publication acknowledges Effect data settlement. This owner
        still keeps the native frame until close/destruction joins it.
        """
        var state = self.queue._owner._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            state[].closing = True
        state[].wake.notify()
        var done = state[].settled.load() != 0
        _ = self.queue
        return done

    def close(mut self):
        """Join externally after root drain and all reserved ticket handoffs."""
        if not self.task:
            return
        var state = self.queue._owner._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            state[].closing = True
        state[].wake.notify()
        var task = self.task.take()
        try:
            _ = task^.wait()
        except:
            # The drainer has no throwing operation; wait still consumes and
            # joins the stock native frame before queue storage can retire.
            pass
        _ = self.queue

    def __deinit__(deinit self):
        self.close()
        self.task^.deinit_assert_empty()
        _ = self.queue^


__async def _drain_notices(
    state: Pointer[_NoticeState, MutUnsafeUntrackedOrigin]
) raises -> NoneType:
    while True:
        var record: Optional[SharedSlot[_NoticeRecord]] = None
        var closing: Bool
        with BlockingScopedLock(state[].gate):
            closing = state[].closing and state[].pending == 0
            if state[].head:
                record = state[].head.take()
                if record.value().value().next:
                    state[].head = (
                        record.value()._unsafe_mut_pointer()[].next.take()
                    )
                if not state[].head:
                    state[].tail = None
        if not record:
            if closing:
                # All ticket handoffs and callbacks have retired. This is the
                # final Effect-owned state access; the task owner separately
                # joins the native coroutine before reclaiming queue storage.
                state[].settled.store(1)
                return None
            _ = state[].wake.__await__()
            continue
        var owner: Optional[SharedErasedLease] = None
        var poll: _NoticePoll = _unbound_poll
        with BlockingScopedLock(state[].gate):
            var cell = record.value()._unsafe_mut_pointer()
            if cell[].owner:
                owner = cell[].owner.take()
                poll = cell[].poll
        # This coroutine is a different upstream task. The driver's callback
        # polls actual completion before joining the native child or retiring
        # its scope registration; a completion notice merely signals retry.
        var context = RunContext()
        var done = False
        if owner:
            done = poll(owner.value()._unsafe_data(), context)
        if not done:
            # Accepted receipts can be queued before terminal publication.
            # Rotate unfinished work so one long producer never strands a
            # completed orphan behind it. The existing native queue supplies
            # the next retry; no child coroutine is joined on its own worker.
            var pointer = record.value()._unsafe_mut_pointer()
            with BlockingScopedLock(state[].gate):
                if owner:
                    pointer[].owner = owner.take()
                if state[].tail:
                    state[].tail.value()[].next = record.take()
                else:
                    state[].head = record.take()
                state[].tail = pointer
            _suspend_async(_schedule_resume)
            continue
        _ = owner^
        _ = record^
