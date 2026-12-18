"""Cache-owned queued MAX producers over the existing native child root."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory, _GraphState
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
    CleanupRecord,
)
from ..memory.storage import (
    PreparedMemory,
    SharedSlot,
    SharedErasedLease,
    MemoryError,
    Reservation,
)
from ..memory.layout import MemoryLayout
from ..memory.admission import TaskAdmissionError
from ..runtime.poll import (
    ComposedOperation,
    RunContext,
    _CancellationLink,
    _ContinuationBorrow,
)
from ..runtime.max_cpu import (
    HasMAXTaskProvider,
    _EffectForkResult,
    _EffectForkJob,
)
from ..runtime.parallel import _Batch
from ..pool.native import (
    NativePoolTasks,
    PreparedNativePoolTask,
    NativeTaskObserver,
)
from ..scope.owner import (
    ScopeFinalization,
    _ResourceCell,
    _Child,
    _OwnedCompletion,
    _Finalizer,
    _Registration,
)
from ..concurrent.deferred import _State as _DeferredState
from ..time.schedule import HasClock, Duration
from std.runtime._asyncrt import create_task
from std.builtin._coroutine import _suspend_async
from ..runtime.wake import _schedule_resume
from std.atomic import Atomic
from ..runtime.cancellation import Cancellation
from .notice import NoticeDrainer, NoticeQueue, NoticeTicket
from .loader_layout import CacheLoaderDemand
from .shared import SharedValue
from .entry import EntryKey, IndexEntry, WeakIndexEntry

comptime _Address = Pointer[UInt8, MutUnsafeUntrackedOrigin]


def _parallel_context(
    source: RunContext, cancellation: Cancellation
) raises MemoryError -> RunContext:
    """Retain parallel trace/storage authority with an independent entry token.
    """
    var result = RunContext()
    result.trace = source.trace.try_clone()
    result._external_cancellation = cancellation.try_clone()
    if source._work_frames:
        result._work_frames = source._work_frames.value().try_clone()
    if source._cleanup_frames:
        result._cleanup_frames = source._cleanup_frames.value().try_clone()
    if source._root_cancellations:
        result._root_cancellations = (
            source._root_cancellations.value().try_clone()
        )
    if source._child_cancellations:
        result._child_cancellations = (
            source._child_cancellations.value().try_clone()
        )
    return result^


comptime CacheDriverAdmissionError[
    E: Movable & Deinitable
] = TaskAdmissionError[SharedValue[E]]


__async def _cooperative_load_join[
    poll: def(_Address, mut RunContext) thin -> Bool,
](address: _Address) -> NoneType:
    var context = RunContext()
    while not poll(address, context):
        if context._wake_armed:
            context._wake_armed = False
            _ = context._wake.value().__await__()
        else:
            _suspend_async(_schedule_resume)
    return None


__async def _cooperative_driver_shutdown[
    E: Movable & Deinitable
](
    address: _Address,
    poll: def(
        _Address, mut ScopeFinalization[SharedValue[E]], mut RunContext
    ) thin -> Bool,
    mut report: ScopeFinalization[SharedValue[E]],
) -> NoneType:
    var context = RunContext()
    while not poll(address, report, context):
        if context._wake_armed:
            context._wake_armed = False
            _ = context._wake.value().__await__()
        else:
            _suspend_async(_schedule_resume)
    return None


@fieldwise_init
struct CacheLoadReservation[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var _dispatch: def(_Address, mut RunContext) thin -> Optional[
        FailureReason[SharedValue[Self.E]]
    ]
    var _cancel: def(_Address) thin -> None
    var _poll: def(_Address, mut RunContext) thin -> Bool
    var _join: def(_Address) thin -> None
    var ticket: Optional[NoticeTicket]
    var notice_owner: Optional[SharedErasedLease]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def dispatch(
        mut self, mut context: RunContext
    ) -> Optional[FailureReason[SharedValue[Self.E]]]:
        var result = self._dispatch(self.owner._unsafe_data(), context)
        if not result and self.ticket:
            var ticket = self.ticket.take()
            ticket.bind(self.notice_owner.take(), self._poll)
            ticket^.publish()
        elif result:
            self.ticket = None
            self.notice_owner = None
        _ = self.owner
        return result^

    def cancel(mut self):
        self._cancel(self.owner._unsafe_data())
        _ = self.owner

    def poll(mut self, mut context: RunContext) -> Bool:
        var ready = self._poll(self.owner._unsafe_data(), context)
        _ = self.owner
        return ready

    def join(mut self):
        """Synchronously join accepted work; async drivers must use poll instead.

        The supported native Task.wait boundary may block its calling thread.
        """
        self._join(self.owner._unsafe_data())
        _ = self.owner


@fieldwise_init
struct CacheDriver[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var _now: def(_Address) thin -> Duration
    var _layout: def() thin -> MemoryLayout
    var _cells: def() thin -> Int
    var _reserve: def(
        _Address,
        IndexEntry[Entry[Self.K, Self.A, Self.E]],
        CacheWeakOwner[Self.K, Self.A, Self.E],
        PreparedMemory,
        RunContext,
    ) thin raises CacheDriverAdmissionError[Self.E] -> CacheLoadReservation[
        Self.K, Self.A, Self.E
    ]
    var _shutdown: def(
        _Address, mut ScopeFinalization[SharedValue[Self.E]], mut RunContext
    ) thin -> Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def make[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        Load: def(EntryKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        controls: PreparedMemory, var services: Services, var load: Load
    ) raises MemoryError -> Self:
        require_owned_capture[Services]()
        require_owned_capture[BusinessR]()
        require_owned_capture[Load]()
        comptime Data = _DriverData[
            Self.K, Self.A, Self.E, Services, BusinessR, Load, make_business
        ]
        var slot = controls.reserve[Data]()
        var load_slot = controls.reserve[Load]()
        var drainer = NoticeDrainer(controls)
        var root = NativePoolTasks[Services, SharedValue[Self.E]].prepare(
            services^
        )
        var value = (
            slot
            ^.initialize(
                Data(root^, load_slot^.initialize(load^).share(), drainer^)
            ).share()
        )
        return Self(
            value^.erase(),
            Data.now,
            Data.layout,
            Data.cells_per_load,
            Data.reserve,
            Data.shutdown,
        )

    @staticmethod
    def loader_demand_for[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        Load: def(EntryKey[Self.K]) -> Effect[Self.A, Self.E, BusinessR],
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ]() -> CacheLoaderDemand:
        comptime Data = _DriverData[
            Self.K, Self.A, Self.E, Services, BusinessR, Load, make_business
        ]
        return CacheLoaderDemand(Data.layout(), Data.cells_per_load())

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.owner.try_clone(),
            self._now,
            self._layout,
            self._cells,
            self._reserve,
            self._shutdown,
        )

    def now(self) -> Duration:
        var result = self._now(self.owner._unsafe_data())
        _ = self.owner
        return result

    def loader_layout(self) -> MemoryLayout:
        return self._layout()

    def loader_demand(self) -> CacheLoaderDemand:
        return CacheLoaderDemand(self._layout(), self._cells())

    def reserve(
        self,
        entry: IndexEntry[Entry[Self.K, Self.A, Self.E]],
        owner: CacheWeakOwner[Self.K, Self.A, Self.E],
        controls: PreparedMemory,
        context: RunContext,
    ) raises CacheDriverAdmissionError[Self.E] -> CacheLoadReservation[
        Self.K, Self.A, Self.E
    ]:
        var result = self._reserve(
            self.owner._unsafe_data(), entry, owner, controls, context
        )
        _ = self.owner
        return result^

    def poll_shutdown(
        self,
        mut report: ScopeFinalization[SharedValue[Self.E]],
        mut context: RunContext,
    ) -> Bool:
        var result = self._shutdown(self.owner._unsafe_data(), report, context)
        _ = self.owner
        return result

    def join_shutdown(self, mut report: ScopeFinalization[SharedValue[Self.E]]):
        """Join shutdown from a synchronous owner through the native task boundary.

        Attempts a zero-allocation synchronous poll first; only falls back to a
        local nonraising cooperative task when shutdown remains pending.
        """
        var context = RunContext()
        if not self.poll_shutdown(report, context):
            var task = create_task(
                _cooperative_driver_shutdown[Self.E](
                    self.owner._unsafe_data(), self._shutdown, report
                )
            )
            _ = task.wait()
        _ = self.owner


@fieldwise_init
struct _LoadCapture[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(EntryKey[K]) -> Effect[A, E, R],
](Movable, UnsafeAuditedCapture):
    var load: SharedSlot[Self.Load]
    var key: EntryKey[Self.K]
    var entry: IndexEntry[Entry[Self.K, Self.A, Self.E]]
    var cache: CacheWeakOwner[Self.K, Self.A, Self.E]
    var notice: NoticeQueue
    var context: RunContext

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Load]()
        # Context is built only by _parallel_context: every trace/frame/bank
        # member is owned; no caller wake, cancellation link or step borrow.

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.load.try_clone(),
            self.key.try_clone(),
            self.entry.try_clone(),
            self.cache.try_clone(),
            self.notice.try_clone(),
            _parallel_context(
                self.context, self.context._external_cancellation.value()
            ),
        )


struct _LoadOperation[
    K: Movable & Deinitable,
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(EntryKey[K]) -> Effect[Value, Domain, R],
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[SharedValue[Self.Domain]]
    comptime Capture = _LoadCapture[
        Self.K, Self.Value, Self.Domain, Self.R, Self.Load
    ]
    var capture: Self.Capture
    var recipe: Effect[Self.Value, Self.Domain, Self.R]
    var cursor: _GraphState[Self.Value, Self.Domain, Self.R]
    var environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The enclosing native graph owns R at its pinned address until this
        # pending cursor is settled and destroyed. No environment alias escapes.
        Self.Capture.audit_capture()
        require_owned_capture[Self.R]()

    def __init__(out self, var capture: Self.Capture, mut environment: Self.R):
        self.recipe = capture.load.value()(capture.key)
        self.capture = capture^
        self.cursor = _GraphState[Self.Value, Self.Domain, Self.R]()
        self.environment = Pointer[Self.R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=environment))
        )
        self.done = False

    def __deinit__(deinit self):
        # The cursor borrows its recipe and retained loader context. Retire it
        # before either owner, including on an abandoned native producer.
        _ = self.cursor^
        _ = self.recipe^
        _ = self.capture^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.capture.context.request_cancel()
        self.cursor._request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        if context.interrupted() or self.capture.context.interrupted():
            self.capture.context.request_cancel()
            self.cursor._request_interrupt()
        var frontier = _ContinuationBorrow(self.capture.context, context)
        var outcome = self.cursor._unsafe_poll(
            self.recipe, self.environment[], self.capture.context
        )
        _ = frontier^
        if not outcome:
            return None
        self.done = True
        _produce_entry(self.capture.entry, outcome.take())
        return Outcome[NoneType, Self.E].success(None)

    def settle_driver_loss(mut self) -> Self.E:
        if not self.done:
            var failure = self.cursor._unsafe_settle_driver_loss(
                self.recipe, self.environment[], self.capture.context
            )
            self.done = True
            if failure:
                _produce_entry(
                    self.capture.entry,
                    Outcome[Self.Value, FailureReason[Self.Domain]].failure(
                        failure.take()
                    ),
                )
        return self.driver_lost()

    @staticmethod
    def start(
        capture: Self.Capture, mut environment: Self.R, context: RunContext
    ) raises MemoryError -> Self:
        return Self(capture.try_clone(), environment)


@fieldwise_init
struct _DriverData[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    S: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(EntryKey[K]) -> Effect[A, E, R],
    make: def(S) thin raises MemoryError -> R,
](Movable, UnsafeAuditedCapture):
    comptime Task = PreparedNativePoolTask[
        NoneType, SharedValue[Self.E], Self.S, Self.R, Self.make
    ]
    comptime State = _LoadState[
        Self.K, Self.A, Self.E, Self.S, Self.R, Self.Load, Self.make
    ]
    comptime Operation = _LoadOperation[
        Self.K, Self.A, Self.E, Self.R, Self.Load
    ]
    comptime Capture = _LoadCapture[Self.K, Self.A, Self.E, Self.R, Self.Load]
    var root: NativePoolTasks[Self.S, SharedValue[Self.E]]
    var load: SharedSlot[Self.Load]
    var drainer: NoticeDrainer
    var notice_closed: Atomic[Int64]

    def __init__(
        out self,
        var root: NativePoolTasks[Self.S, SharedValue[Self.E]],
        var load: SharedSlot[Self.Load],
        var drainer: NoticeDrainer,
    ):
        self.root = root^
        self.load = load^
        self.drainer = drainer^
        self.notice_closed = Atomic[Int64](0)

    def __deinit__(deinit self):
        _ = self.root.shutdown()
        if self.notice_closed.load() == 0:
            self.drainer.close()
        _ = self.drainer^
        _ = self.load^
        _ = self.root^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Load]()
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def now(address: _Address) -> Duration:
        return address.unsafe_bitcast[Self]()[].root.now()

    @staticmethod
    def layout() -> MemoryLayout:
        var layout = (
            MemoryLayout.of[Self.State]()
            .maximum(MemoryLayout.of[Self.Capture]())
            .maximum(NoticeDrainer.record_layout())
        )
        layout = layout.maximum(MemoryLayout.of[Self.Task.Op.State]())
        layout = layout.maximum(
            MemoryLayout.of[
                _EffectForkResult[NoneType, SharedValue[Self.E], Self.R]
            ]()
        )
        layout = layout.maximum(
            MemoryLayout.of[_Batch[Self.Task.Op.State.Raw.Job]]()
        )
        layout = layout.maximum(
            MemoryLayout.of[_ResourceCell[_Child[Self.Task.Op]]]()
        )
        layout = layout.maximum(
            MemoryLayout.of[_DeferredState[NoneType, SharedValue[Self.E]]]()
        )
        layout = layout.maximum(
            MemoryLayout.of[_OwnedCompletion[NoneType, SharedValue[Self.E]]]()
        )
        layout = layout.maximum(
            MemoryLayout.of[_Finalizer[_Child[Self.Task.Op], NoneType]]()
        )
        layout = layout.maximum(
            MemoryLayout.of[_Registration[SharedValue[Self.E]]]()
        )
        layout = layout.maximum(MemoryLayout.of[_CancellationLink]())
        layout = layout.maximum(
            MemoryLayout.of[
                Array[_EffectForkJob[NoneType, SharedValue[Self.E], Self.R], 1]
            ]()
        )
        layout = layout.maximum(
            MemoryLayout.of[CleanupRecord[SharedValue[Self.E]]]()
        )
        layout = layout.maximum(
            Effect[
                NoneType, SharedValue[Self.E], Self.R
            ].pending_execution_layout[Self.Operation]()
        )
        return layout.maximum(
            Effect[NoneType, SharedValue[Self.E], Self.R].sync_recipe_layout[
                Self.Capture
            ]()
        )

    # Exact cell count consumed per load from the driver's controls region:
    # - _LoadState reservation, _LoadCapture completion slot, and NoticeTicket
    comptime LOAD_RESERVATION_CELLS = 3
    # - Effect.pending_reason_unclassified capture and effect recipe node
    comptime LOAD_RECIPE_CELLS = 2
    # - Owned child scope Deferred state and completion receipt
    comptime CHILD_SCOPE_DEFERRED_CELLS = 2
    # - Owned child _ResourceCell, _Finalizer, _Registration, and CleanupRecord
    comptime CHILD_SCOPE_FINALIZER_CELLS = 4
    # - Owned child scope cancellation link
    comptime CHILD_SCOPE_CANCELLATION_CELLS = 1
    # - _MAXStartStorage provider submission cells
    comptime PROVIDER_START_CELLS = 3
    # - Forked driver RunContext cancellation link
    comptime DRIVER_CONTEXT_CELLS = 1
    # - _QueuedState slot
    comptime DRIVER_STATE_CELLS = 1
    # - _prepare_effect_start_checked result slot and jobs array
    comptime EFFECT_START_RESULT_JOB_CELLS = 2
    # - _prepare_effect_start_checked output cell and pending operation slot
    comptime EFFECT_START_OUTPUT_PENDING_CELLS = 2

    @staticmethod
    def cells_per_load() -> Int:
        return (
            Self.LOAD_RESERVATION_CELLS
            + Self.LOAD_RECIPE_CELLS
            + Self.CHILD_SCOPE_DEFERRED_CELLS
            + Self.CHILD_SCOPE_FINALIZER_CELLS
            + Self.CHILD_SCOPE_CANCELLATION_CELLS
            + Self.PROVIDER_START_CELLS
            + Self.DRIVER_CONTEXT_CELLS
            + Self.DRIVER_STATE_CELLS
            + Self.EFFECT_START_RESULT_JOB_CELLS
            + Self.EFFECT_START_OUTPUT_PENDING_CELLS
        )

    @staticmethod
    def shutdown(
        address: _Address,
        mut report: ScopeFinalization[SharedValue[Self.E]],
        mut context: RunContext,
    ) -> Bool:
        var data = address.unsafe_bitcast[Self]()
        if not data[].root.poll_shutdown(report, context):
            return False
        var expected = Int64(0)
        if data[].notice_closed.compare_exchange(expected, 1):
            var settled = data[].drainer.poll_close()
            data[].notice_closed.store(Int64(2 if settled else 0))
            if not settled:
                context._wake_armed = False
            return settled
        var settled = data[].notice_closed.load() == 2
        if not settled:
            context._wake_armed = False
        return settled

    @staticmethod
    def reserve(
        address: _Address,
        entry: IndexEntry[Entry[Self.K, Self.A, Self.E]],
        owner: CacheWeakOwner[Self.K, Self.A, Self.E],
        controls: PreparedMemory,
        context: RunContext,
    ) raises CacheDriverAdmissionError[Self.E] -> CacheLoadReservation[
        Self.K, Self.A, Self.E
    ]:
        var data = address.unsafe_bitcast[Self]()
        var slot: Reservation[Self.State]
        var captured: Self.Capture
        var completion: SharedSlot[Self.Capture]
        var completion_owner: SharedSlot[Self.Capture]
        var selected: PreparedMemory
        var root: NativePoolTasks[Self.S, SharedValue[Self.E]]
        var producer: RunContext
        var producer_memory: PreparedMemory
        var ticket: NoticeTicket
        var cancellation: Cancellation
        var retiring_entry: WeakIndexEntry[Entry[Self.K, Self.A, Self.E]]
        var retiring_cache: CacheWeakOwner[Self.K, Self.A, Self.E]
        try:
            slot = controls.reserve[Self.State]()
            captured = Self.Capture(
                data[].load.try_clone(),
                entry.value().key.try_clone(),
                entry.try_clone(),
                owner.try_clone(),
                data[].drainer.queue.try_clone(),
                _parallel_context(context, entry.value().cancellation),
            )
            completion = (
                controls.reserve[Self.Capture]()
                .initialize(captured.try_clone())
                .share()
            )
            completion_owner = completion.try_clone()
            ticket = data[].drainer.queue.reserve(controls)
            cancellation = entry.value().cancellation.try_clone()
            retiring_entry = entry.downgrade()
            retiring_cache = owner.try_clone()
            selected = controls.try_clone()
            root = data[].root.try_clone()
            producer_memory = controls.try_clone()
            producer = _parallel_context(context, entry.value().cancellation)
        except error:
            raise CacheDriverAdmissionError[Self.E].memory(error^)
        var recipe = Effect[
            NoneType, SharedValue[Self.E], Self.R
        ].pending_reason_unclassified[
            Self.Capture, Self.Operation, Self.Operation.start
        ](
            captured^, selected
        )
        if recipe._refusal:
            var error = recipe._refusal.take()
            raise CacheDriverAdmissionError[Self.E].memory(error^)
        var task = data[].root.prepare_launch_checked[
            NoneType, Self.R, Self.make
        ](recipe^, producer, selected_memory=producer_memory^)
        task.on_completion[Self.Capture, Self.State.complete](completion_owner^)
        var state = (
            slot
            ^.initialize(
                Self.State(
                    root^,
                    task^,
                    completion^,
                    cancellation^,
                    retiring_entry^,
                    retiring_cache^,
                )
            ).share()
        )
        var notice_owner: SharedErasedLease
        try:
            notice_owner = state.try_clone().erase()
        except error:
            raise CacheDriverAdmissionError[Self.E].memory(error^)
        return CacheLoadReservation[Self.K, Self.A, Self.E](
            state^.erase(),
            Self.State.dispatch,
            Self.State.cancel,
            Self.State.poll,
            Self.State.join,
            ticket^,
            notice_owner^,
        )


struct _LoadState[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    S: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(EntryKey[K]) -> Effect[A, E, R],
    make: def(S) thin raises MemoryError -> R,
](Movable, UnsafeAuditedCapture):
    comptime Data = _DriverData[
        Self.K, Self.A, Self.E, Self.S, Self.R, Self.Load, Self.make
    ]
    comptime Task = PreparedNativePoolTask[
        NoneType, SharedValue[Self.E], Self.S, Self.R, Self.make
    ]
    var root: NativePoolTasks[Self.S, SharedValue[Self.E]]
    var prepared: Optional[Self.Task]
    var observer: Optional[
        NativeTaskObserver[Self.Task.Op, SharedValue[Self.E]]
    ]
    var completion: Optional[SharedSlot[Self.Data.Capture]]
    var observed: Bool
    var busy: Atomic[Int64]
    var cancellation: Cancellation
    var retiring_entry: Optional[WeakIndexEntry[Entry[Self.K, Self.A, Self.E]]]
    var retiring_cache: Optional[CacheWeakOwner[Self.K, Self.A, Self.E]]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Data.audit_capture()

    def __init__(
        out self,
        var root: NativePoolTasks[Self.S, SharedValue[Self.E]],
        var prepared: Self.Task,
        var completion: SharedSlot[Self.Data.Capture],
        var cancellation: Cancellation,
        var retiring_entry: WeakIndexEntry[Entry[Self.K, Self.A, Self.E]],
        var retiring_cache: CacheWeakOwner[Self.K, Self.A, Self.E],
    ):
        self.root = root^
        self.prepared = prepared^
        self.observer = None
        self.completion = completion^
        self.busy = Atomic[Int64](0)
        self.cancellation = cancellation^
        self.retiring_entry = retiring_entry^
        self.retiring_cache = retiring_cache^
        self.observed = False
        self.done = False

    @staticmethod
    def complete(
        captured: Self.Data.Capture,
        var outcome: Outcome[NoneType, FailureReason[SharedValue[Self.E]]],
    ) -> Outcome[NoneType, FailureReason[SharedValue[Self.E]]]:
        try:
            _ = outcome^.take()
            _complete_produced_entry(captured.entry, captured.cache)
        except reason:
            _complete_shared_failure(captured.entry, captured.cache, reason^)
        captured.notice.notify()
        return Outcome[NoneType, FailureReason[SharedValue[Self.E]]].success(
            None
        )

    @staticmethod
    def dispatch(
        address: _Address, mut context: RunContext
    ) -> Optional[FailureReason[SharedValue[Self.E]]]:
        var state = address.unsafe_bitcast[Self]()
        if state[].done or state[].observer:
            return None
        try:
            state[].observer = state[].prepared.take().commit(state[].root)
        except reason:
            state[].done = True
            state[].completion = None
            return reason^
        _accept_entry(
            state[].completion.value().value().entry,
            state[].completion.value().value().cache,
        )
        # The admitted external notice owns this state after commit. Keep the
        # entry pinned until that notice retires the physical task off-worker.
        return None

    @staticmethod
    def cancel(address: _Address):
        _ = address.unsafe_bitcast[Self]()[].cancellation.request()

    @staticmethod
    def join(address: _Address):
        # CacheLoadReservation retains this exact target through both waits.
        var context = RunContext()
        if not Self._claim_join(address, context):
            var checkout = create_task(
                _cooperative_load_join[Self._claim_join](address)
            )
            _ = checkout.wait()
        var state = address.unsafe_bitcast[Self]()
        if not state[].observer:
            state[].busy.store(0)
            return
        if not state[].done and not state[].observed:
            try:
                # The supported native join remains on the synchronous caller,
                # outside metadata gates and the checkout helper's async loop.
                var ready = state[].observer.value().join()
                if ready:
                    state[].observed = True
                _ = ready^
            except:
                # Scope close can own the single receipt; actual root closure
                # remains the alternative retirement proof in _poll_exclusive.
                pass
        if not Self._poll_exclusive(address, context):
            var retiring = create_task(
                _cooperative_load_join[Self._poll_exclusive](address)
            )
            _ = retiring.wait()
        state[].busy.store(0)

    @staticmethod
    def _claim_join(address: _Address, mut context: RunContext) -> Bool:
        var expected = Int64(0)
        return address.unsafe_bitcast[Self]()[].busy.compare_exchange(
            expected, 1
        )

    @staticmethod
    def poll(address: _Address, mut context: RunContext) -> Bool:
        var state = address.unsafe_bitcast[Self]()
        var expected = Int64(0)
        if not state[].busy.compare_exchange(expected, 1):
            return False
        var result = Self._poll_exclusive(address, context)
        state[].busy.store(0)
        return result

    @staticmethod
    def _poll_exclusive(address: _Address, mut context: RunContext) -> Bool:
        var state = address.unsafe_bitcast[Self]()
        if state[].done:
            return True
        if state[].root.is_closed():
            # Scope close already joined every accepted child and consumed
            # its single-consumer receipt; no second receipt is required.
            state[].observer = None
            state[].completion = None
            state[].done = True
            Self._retire_entry(address)
            return True
        if not state[].observer:
            return False
        if not state[].observed:
            try:
                var observation = RunContext()
                var frontier = _ContinuationBorrow(observation, context)
                var ready = state[].observer.value().poll(observation)
                _ = frontier^
                context._inherit_readiness(observation)
                if not ready:
                    context._acknowledge_continuation()
                    return False
                _ = ready^
                state[].observed = True
            except:
                return False
        if (
            not state[].root.retire(state[].observer.value())
            and not state[].root.is_closed()
        ):
            return False
        state[].observer = None
        state[].completion = None
        state[].done = True
        Self._retire_entry(address)
        return True

    @staticmethod
    def _retire_entry(address: _Address):
        var state = address.unsafe_bitcast[Self]()
        var entry: Optional[IndexEntry[Entry[Self.K, Self.A, Self.E]]] = None
        var cache: Optional[Cache[Self.K, Self.A, Self.E]] = None
        if state[].retiring_entry:
            entry = state[].retiring_entry.take().into_entry()
        if state[].retiring_cache:
            cache = state[].retiring_cache.take().into_cache()
        if entry:
            _retire_entry_terminal(entry.value(), cache)


from .runtime import (
    Cache,
    Entry,
    CacheWeakOwner,
    _retire_entry_terminal,
    _produce_entry,
    _complete_produced_entry,
    _complete_shared_failure,
    _accept_entry,
)
