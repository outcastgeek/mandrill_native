"""Version-checked cache maintenance and owned accepted-work retirement."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.utils import Variant
from std.runtime._asyncrt import create_task
from std.builtin._coroutine import _suspend_async
from ..runtime.wake import _schedule_resume
from ..core.computation import Effect, HasMemory
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Finalization,
    CleanupRecord,
    Defect,
    LibraryDefect,
    _Failure,
    _Success,
)
from ..memory.cleanup import (
    PreparedCleanupAccumulator,
    PreparedCleanupReservation,
)
from ..memory.buffer import PreparedValues
from ..memory.storage import (
    MemoryError,
    PreparedMemory,
    Reservation,
    SharedSlot,
    SharedErasedLease,
    _checked_add,
)
from ..pool.resource import PoolEndStatus
from ..runtime.poll import RunContext, PendingOperation
from .index import CacheList, CacheIndex, CacheRevision, retain_selected
from .entry import EntryKey, IndexEntry
from .shared import SharedValue, CellLease
from .notification import CacheNotification, CacheRegistration
from .driver import CacheLoadReservation
from .prepared_outcome import OutcomeStorage
from ..runtime.cancellation import Cancellation
from ..scope.owner import ScopeFinalization
from .runtime import (
    Cache,
    CacheWeakOwner,
    CacheState,
    CacheShutdown,
    Entry,
    Diagnostic,
    RetirementReservation,
    SharedOutcome,
    _settle_entry,
    _join_entry,
)


from .observation import _clone_shared, _clone_primary
from .lookup import LookupKey
from .prepared import CacheKey
from .policy import CachePolicy
from .capture import CacheCapture


struct InvalidationCallbacks[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """Constructor-paired owned selection and commit callbacks."""

    var owner: SharedErasedLease
    var select: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        Self.K,
        var Optional[SharedValue[Self.A]],
        Bool,
    ) thin -> Bool
    var commit: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> None

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__[
        C: Movable & Deinitable,
        choose: def(
            C, Self.K, var Optional[SharedValue[Self.A]], Bool
        ) thin -> Bool,
        committed: def(C) thin -> None,
    ](out self, var owner: SharedSlot[C]):
        require_owned_capture[C]()
        self.owner = owner^.erase()
        self.select = Self._select[C, choose]
        self.commit = Self._commit[C, committed]

    def __init__(out self, *, clone: Self) raises MemoryError:
        self.owner = clone.owner.try_clone()
        self.select = clone.select
        self.commit = clone.commit

    @staticmethod
    def from_shared[
        C: Movable & Deinitable,
        choose: def(
            C, Self.K, var Optional[SharedValue[Self.A]], Bool
        ) thin -> Bool,
        committed: def(C) thin -> None,
    ](var owner: SharedSlot[C]) -> Self:
        return Self.__init__[C, choose, committed](owner^)

    @staticmethod
    def _select[
        C: Movable & Deinitable,
        choose: def(
            C, Self.K, var Optional[SharedValue[Self.A]], Bool
        ) thin -> Bool,
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        key: Self.K,
        var value: Optional[SharedValue[Self.A]],
        pending: Bool,
    ) -> Bool:
        return choose(pointer.unsafe_bitcast[C]()[], key, value^, pending)

    @staticmethod
    def _commit[
        C: Movable & Deinitable, committed: def(C) thin -> None
    ](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin]):
        committed(pointer.unsafe_bitcast[C]()[])

    def try_clone(self) raises MemoryError -> Self:
        return Self(clone=self)

    def choose(
        self, entry: IndexEntry[Entry[Self.K, Self.A, Self.E]]
    ) raises MemoryError -> Bool:
        var value, pending = _invalidation_input(entry)
        var selected = self.select(
            self.owner._unsafe_data(),
            entry.value().key.value(),
            value^,
            pending,
        )
        _ = self.owner
        return selected

    def on_commit(self):
        self.commit(self.owner._unsafe_data())
        _ = self.owner


def _invalidation_input[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](entry: IndexEntry[Entry[K, A, E]]) raises MemoryError -> Tuple[
    Optional[SharedValue[A]], Bool
]:
    var cell = entry._unsafe_mut_pointer()
    var value: Optional[SharedValue[A]] = None
    var pending: Bool
    with BlockingScopedLock(cell[].gate):
        pending = not Bool(cell[].state.outcome)
        if case .some(ref result) = cell[].state.outcome:
            if result.is_success():
                value = result._arm[_Success[SharedValue[A]]].value.try_clone()
    return value^, pending


struct Retirement[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var outcome: PreparedCleanupAccumulator[NoneType, SharedValue[Self.E]]
    var notification: Optional[CacheRegistration]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var reservation: RetirementReservation[Self.E],
        var primary: Outcome[NoneType, FailureReason[SharedValue[Self.E]]],
    ):
        var cleanup, notification = reservation^.take_parts()
        self.outcome = PreparedCleanupAccumulator[
            NoneType, SharedValue[Self.E]
        ](cleanup^, primary^)
        self.notification = notification^

    def __init__(
        out self,
        var cleanup: PreparedCleanupReservation[SharedValue[Self.E]],
        var notification: Optional[CacheRegistration],
        var primary: Outcome[NoneType, FailureReason[SharedValue[Self.E]]],
    ):
        self.outcome = PreparedCleanupAccumulator[
            NoneType, SharedValue[Self.E]
        ](cleanup^, primary^)
        self.notification = notification^

    @staticmethod
    def with_primary[
        A: Movable & Deinitable
    ](
        var reservation: RetirementReservation[Self.E],
        source: SharedOutcome[A, Self.E],
        controls: PreparedMemory,
    ) -> Tuple[Self, Optional[MemoryError]]:
        var primary: Outcome[NoneType, FailureReason[SharedValue[Self.E]]]
        try:
            primary = _clone_primary(source)
        except error:
            return Self(
                reservation^,
                Outcome[NoneType, FailureReason[SharedValue[Self.E]]].success(
                    None
                ),
            ), Optional(error^)
        var retirement = Self(reservation^, primary^)
        try:
            retirement.append_exit(source, controls)
        except error:
            return retirement^, Optional(error^)
        return retirement^, None

    def release_waiters(mut self):
        var notification: Optional[CacheRegistration] = None
        if self.notification:
            notification = self.notification.take()
        _ = notification^

    def append_exit[
        A: Movable & Deinitable
    ](
        mut self, source: SharedOutcome[A, Self.E], controls: PreparedMemory
    ) raises MemoryError:
        """Append cleanup children only; keep the retired loader primary separate.
        """
        if source.is_success():
            return
        ref reason = source._arm[
            _Failure[FailureReason[SharedValue[Self.E]]]
        ].error
        if not reason._arm.isa[Finalization[SharedValue[Self.E]]]():
            return
        ref details = reason._arm[Finalization[SharedValue[Self.E]]]
        guard case .some(head) = details.cleanups._unsafe_head else:
            return
        var current = Pointer[
            CleanupRecord[SharedValue[Self.E]], origin_of(source)
        ](unsafe_from_address=head.address())
        while True:
            var fallback: Optional[
                Reservation[CleanupRecord[SharedValue[Self.E]]]
            ] = None
            if not self.outcome.is_prepared():
                fallback = controls.reserve[
                    CleanupRecord[SharedValue[Self.E]]
                ]()
            var failure = (
                current[]
                ._unsafe_failure.value()
                .try_clone_with[SharedValue[Self.E]](_clone_shared[Self.E])
            )
            # Prepared targets or the fresh ordinary fallback preadmit this
            # exact child before transferring its cloned payload ownership.
            self.outcome._unsafe_append_reason(failure^.into_reason(), fallback)
            guard case .some(next_owner) = current[]._unsafe_next else:
                break
            current = Pointer[
                CleanupRecord[SharedValue[Self.E]], origin_of(source)
            ](unsafe_from_address=next_owner.address())

    def finish(
        deinit self,
    ) -> Outcome[NoneType, FailureReason[SharedValue[Self.E]]]:
        _ = self.notification^
        return self.outcome^.finish()


@fieldwise_init
struct ShutdownSelection[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable):
    var selected: CacheIndex[Entry[Self.K, Self.A, Self.E]]
    var diagnostics: CacheList[Diagnostic[Self.K, Self.A, Self.E]]
    var retained: CacheIndex[Entry[Self.K, Self.A, Self.E]]
    var cleanup: Optional[RetirementReservation[Self.E]]

    def take_parts(
        deinit self,
    ) -> Tuple[
        CacheIndex[Entry[Self.K, Self.A, Self.E]],
        CacheList[Diagnostic[Self.K, Self.A, Self.E]],
        CacheIndex[Entry[Self.K, Self.A, Self.E]],
        Optional[RetirementReservation[Self.E]],
    ]:
        return self.selected^, self.diagnostics^, self.retained^, self.cleanup^


def _reserve_retirement_fallbacks[
    E: Movable & Deinitable
](
    controls: PreparedMemory, count: Int, *, prepared: Bool
) raises MemoryError -> PreparedValues[
    Reservation[CleanupRecord[SharedValue[E]]]
]:
    var result = PreparedValues[Reservation[CleanupRecord[SharedValue[E]]]]()
    if not prepared and count > 0:
        result = PreparedValues[Reservation[CleanupRecord[SharedValue[E]]]](
            controls, count
        )
        for _ in range(count):
            result._unsafe_append_reserved(
                controls.reserve[CleanupRecord[SharedValue[E]]]()
            )
    return result^


struct RetirementWork[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var selected: CacheIndex[Entry[Self.K, Self.A, Self.E]]
    var earlier: CacheList[Diagnostic[Self.K, Self.A, Self.E]]
    var cleanup: Retirement[Self.E]
    var fallbacks: PreparedValues[
        Reservation[CleanupRecord[SharedValue[Self.E]]]
    ]
    var cancel: Bool
    var ignore_selected_diagnostics: Bool
    var shutdown: Bool
    var started: Bool
    var wake_failure: Optional[MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var selected: CacheIndex[Entry[Self.K, Self.A, Self.E]],
        var earlier: CacheList[Diagnostic[Self.K, Self.A, Self.E]],
        var cleanup: Retirement[Self.E],
        var fallbacks: PreparedValues[
            Reservation[CleanupRecord[SharedValue[Self.E]]]
        ],
        *,
        cancel: Bool,
        ignore_selected_diagnostics: Bool = False,
        shutdown: Bool = False,
    ):
        self.selected = selected^
        self.earlier = earlier^
        self.cleanup = cleanup^
        self.fallbacks = fallbacks^
        self.cancel = cancel
        self.ignore_selected_diagnostics = ignore_selected_diagnostics
        self.shutdown = shutdown
        self.started = False
        self.wake_failure = None

    def _fallback(
        mut self, source: IndexEntry[Entry[Self.K, Self.A, Self.E]]
    ) -> Optional[Reservation[CleanupRecord[SharedValue[Self.E]]]]:
        if self.cleanup.outcome.is_prepared():
            return None
        if not self.shutdown:
            return self.fallbacks.pop()
        var cell = source._unsafe_mut_pointer()
        with BlockingScopedLock(cell[].gate):
            var fallback: Optional[
                Reservation[CleanupRecord[SharedValue[Self.E]]]
            ] = None
            if cell[].retirement_fallback:
                fallback = cell[].retirement_fallback.take()
            return fallback^

    def _append(
        mut self,
        cache: Cache[Self.K, Self.A, Self.E],
        var source: IndexEntry[Entry[Self.K, Self.A, Self.E]],
    ):
        var fallback = self._fallback(source)
        var error: Optional[MemoryError] = None
        var cell = source._unsafe_mut_pointer()
        with BlockingScopedLock(cell[].gate):
            if case .some(ref result) = cell[].state.outcome:
                try:
                    self.cleanup.append_exit(
                        result, cache._unsafe_inner.value().controls
                    )
                except failure:
                    error = failure^
        if case .some(failure) = error:
            self.cleanup.outcome._unsafe_append_reason(
                cache.index_error(failure), fallback
            )

    def poll(
        mut self, cache: Cache[Self.K, Self.A, Self.E], mut context: RunContext
    ) -> Bool:
        if not self.started:
            if self.cancel:
                _cancel_selected(self.selected)
            self.started = True
            while case .some(var diagnostic) = self.earlier.pop_front():
                if not self.ignore_selected_diagnostics or not _selected(
                    self.selected, diagnostic.entry
                ):
                    var source, permit = diagnostic^.take_parts()
                    self._append(cache, source^)
                    _ = permit^
        while len(self.selected):
            var epoch: UInt64 = 0
            if case .some(ref registration) = self.cleanup.notification:
                epoch = registration.reset()
            var cell = self.selected.get(0)._unsafe_mut_pointer()
            var outcome_ready: Bool
            var task: Optional[
                CacheLoadReservation[Self.K, Self.A, Self.E]
            ] = None
            var load_pending: Bool
            with BlockingScopedLock(cell[].gate):
                outcome_ready = Bool(cell[].state.outcome)
                if cell[].load and not cell[].load_checked_out:
                    task = cell[].load.take()
                    cell[].load_checked_out = True
                load_pending = not cell[].load_terminal and (
                    Bool(cell[].load) or cell[].load_checked_out
                )
            if task:
                var terminal = task.value().poll(context)
                with BlockingScopedLock(cell[].gate):
                    if not terminal and not cell[].load_terminal:
                        cell[].load = task.take()
                _ = task^
                with BlockingScopedLock(cell[].gate):
                    cell[].load_checked_out = False
                    outcome_ready = Bool(cell[].state.outcome)
                    load_pending = not cell[].load_terminal and (
                        Bool(cell[].load) or cell[].load_checked_out
                    )
            var finished = outcome_ready and not load_pending
            if finished:
                if case .some(var source) = self.selected.pop_front():
                    if self.cancel:
                        self._append(cache, source^)
                continue
            if not self.wake_failure:
                if case .some(ref registration) = self.cleanup.notification:
                    try:
                        _arm_retirement(registration, epoch, context)
                    except error:
                        self.wake_failure = error^
            return False
        if self.wake_failure:
            var error = self.wake_failure.take()
            var fallback: Optional[
                Reservation[CleanupRecord[SharedValue[Self.E]]]
            ] = None
            # The ordinary initial head remains preheld: all source children
            # and mapped diagnostic refusals use separate admitted cells.
            self.cleanup.outcome._unsafe_append_reason(
                cache.index_error(error), fallback
            )
        return True

    def finish(
        deinit self,
    ) -> Outcome[NoneType, FailureReason[SharedValue[Self.E]]]:
        _ = self.selected^
        _ = self.earlier^
        _ = self.fallbacks^
        return self.cleanup^.finish()


struct InvalidationOperation[
    K: Movable & Deinitable,
    Value: Movable & Deinitable,
    DomainError: Movable & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[SharedValue[Self.DomainError]]
    var cache: Optional[Cache[Self.K, Self.Value, Self.DomainError]]
    var key: Optional[EntryKey[Self.K]]
    var callbacks: Optional[
        InvalidationCallbacks[Self.K, Self.Value, Self.DomainError]
    ]
    var work: Optional[RetirementWork[Self.K, Self.Value, Self.DomainError]]
    var failure: Optional[Self.E]
    var completed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.DomainError]()

    def __init__(
        out self,
        var cache: Optional[Cache[Self.K, Self.Value, Self.DomainError]],
        var key: Optional[EntryKey[Self.K]] = None,
        var failure: Optional[Self.E] = None,
        var callbacks: Optional[
            InvalidationCallbacks[Self.K, Self.Value, Self.DomainError]
        ] = None,
    ):
        self.cache = cache^
        self.key = key^
        self.callbacks = callbacks^
        self.work = None
        self.failure = failure^
        self.completed = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.completed:
            return None
        if self.failure:
            self.completed = True
            return Outcome[NoneType, Self.E].failure(self.failure.take())
        ref cache = self.cache.value()
        if not self.work:
            var revision: CacheRevision
            var selected: CacheIndex[
                Entry[Self.K, Self.Value, Self.DomainError]
            ]
            try:
                revision, selected = cache.snapshot_index(
                    maintenance=True, allow_closed=True
                )
            except reason:
                self.completed = True
                return Outcome[NoneType, Self.E].failure(reason^)
            var inner = cache._unsafe_inner._unsafe_mut_pointer()
            var refusal: Optional[MemoryError] = None

            def choose(
                entry: IndexEntry[Entry[Self.K, Self.Value, Self.DomainError]]
            ) {self, inner, mut refusal} -> Bool:
                if refusal:
                    return True
                if self.callbacks:
                    try:
                        return self.callbacks.value().choose(entry)
                    except error:
                        refusal = error^
                        return True
                if self.key:
                    return inner[].config.equal(
                        entry.value().key.value(), self.key.value().value()
                    )
                try:
                    var value, pending = _invalidation_input(entry)
                    _ = value^
                    _ = pending
                except error:
                    refusal = error^
                return True

            retain_selected(selected, choose)
            if case .some(error) = refusal:
                self.completed = True
                return Outcome[NoneType, Self.E].failure(
                    cache.index_error(error)
                )
            try:
                var discarded = cache.reserve_retired_diagnostics()
                if len(selected) == 0:
                    if not _commit_invalidation(
                        cache, revision, selected, discarded
                    ):
                        return None
                    _ = discarded^
                    if self.callbacks:
                        self.callbacks.value().on_commit()
                    self.completed = True
                    return Outcome[NoneType, Self.E].success(None)
                var cleanup = Retirement[Self.DomainError](
                    cache._reserve_retirement(),
                    Outcome[NoneType, Self.E].success(None),
                )
                var fallbacks = _reserve_retirement_fallbacks[Self.DomainError](
                    inner[].controls,
                    len(selected),
                    prepared=cleanup.outcome.is_prepared(),
                )
                if not _commit_invalidation(
                    cache, revision, selected, discarded
                ):
                    return None
                _ = discarded^
                if self.callbacks:
                    self.callbacks.value().on_commit()
                self.work = RetirementWork[
                    Self.K, Self.Value, Self.DomainError
                ](
                    selected^,
                    CacheList[
                        Diagnostic[Self.K, Self.Value, Self.DomainError]
                    ](),
                    cleanup^,
                    fallbacks^,
                    cancel=True,
                )
            except error:
                self.completed = True
                return Outcome[NoneType, Self.E].failure(
                    cache.index_error(error)
                )
        if not self.work.value().poll(cache, context):
            return None
        self.completed = True
        return self.work.take().finish()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self.completed = True
        if self.failure:
            return self.failure.take()
        if self.work:
            return _settle_retirement_loss(self.work.take(), self.cache.value())
        return self.driver_lost()


__async def _await_joined_retirement[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](mut work: RetirementWork[K, A, E], cache: Cache[K, A, E]) -> NoneType:
    # Native receipts have joined. Yield remaining notice/metadata handoffs
    # while the synchronous caller retains every selected owner through wait.
    var context = RunContext()
    context.mask_depth = 1
    while not work.poll(cache, context):
        _suspend_async(_schedule_resume)
    return None


def _settle_retirement_loss[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](var work: RetirementWork[K, A, E], cache: Cache[K, A, E]) -> FailureReason[
    SharedValue[E]
]:
    for index in range(len(work.selected)):
        _join_entry(work.selected.get(index), cancel=work.cancel)
    var context = RunContext()
    context.mask_depth = 1
    if not work.poll(cache, context):
        var task = create_task(_await_joined_retirement(work, cache))
        _ = task.wait()
    var settled = work^.finish()
    try:
        _ = settled^.take()
    except reason:
        return reason^
    return FailureReason[SharedValue[E]].defected(
        Defect.library(LibraryDefect.RunDriverDropped)
    )


def _replacement_fallback_count[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    cache: Cache[K, A, E],
    revision: CacheRevision,
    selected: CacheIndex[Entry[K, A, E]],
) raises MemoryError -> Optional[Int]:
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    var gate = BlockingScopedLock(inner[].gate)
    if not inner[].state.revision.matches(revision):
        _ = gate^
        _ = cache._unsafe_inner
        return None
    var count = len(selected)
    for index in range(len(inner[].state.diagnostics)):
        if _selected(selected, inner[].state.diagnostics.get(index).entry):
            count = _checked_add(count, 1)
    _ = gate^
    _ = cache._unsafe_inner
    return count


struct ShutdownOperation[
    K: Movable & Deinitable,
    Value: Movable & Deinitable,
    DomainError: Movable & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = PoolEndStatus
    comptime E = FailureReason[SharedValue[Self.DomainError]]
    var cache: Optional[Cache[Self.K, Self.Value, Self.DomainError]]
    var registration: Optional[CacheRegistration]
    var guard_cache: Optional[Cache[Self.K, Self.Value, Self.DomainError]]
    var work: Optional[RetirementWork[Self.K, Self.Value, Self.DomainError]]
    var shutdown_driver: Optional[
        CacheShutdownDriver[Self.K, Self.Value, Self.DomainError]
    ]
    var owner_loss_fallback: Optional[
        Reservation[CleanupRecord[SharedValue[Self.DomainError]]]
    ]
    var root_report: Optional[ScopeFinalization[SharedValue[Self.DomainError]]]
    var failure: Optional[Self.E]
    var started: Bool
    var completed: Bool
    var scope_owned: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.DomainError]()

    def __init__(
        out self,
        var cache: Optional[Cache[Self.K, Self.Value, Self.DomainError]],
        var failure: Optional[Self.E] = None,
        *,
        var registration: Optional[CacheRegistration] = None,
        var guard_cache: Optional[
            Cache[Self.K, Self.Value, Self.DomainError]
        ] = None,
    ):
        self.cache = cache^
        self.registration = registration^
        self.guard_cache = guard_cache^
        self.work = None
        self.shutdown_driver = None
        self.owner_loss_fallback = None
        self.root_report = None
        self.failure = failure^
        self.started = False
        self.completed = False
        self.scope_owned = False

    def __deinit__(deinit self):
        if case .some(ref cache) = self.cache:
            if self.shutdown_driver:
                if not self.shutdown_driver.value().settled:
                    if case .some(ref work) = self.work:
                        for index in range(len(work.selected)):
                            _join_entry(
                                work.selected.get(index), cancel=work.cancel
                            )
                    _drain_native(cache)
            elif self.scope_owned and not _shutdown_status(cache):
                # A consumed scope claim still anchors early-admission refusal
                # and release-driver loss before a canonical guard exists.
                if self.completed:
                    _drain_native(cache)
                else:
                    _abandon(cache)
        _ = self.shutdown_driver^
        _ = self.work^
        _ = self.root_report^
        _ = self.registration^
        _ = self.guard_cache^
        _ = self.owner_loss_fallback^
        _ = self.failure^
        _ = self.cache^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[PoolEndStatus, Self.E]]:
        if self.completed:
            return None
        if self.failure:
            self.completed = True
            return Outcome[PoolEndStatus, Self.E].failure(self.failure.take())
        ref cache = self.cache.value()
        var inner = cache._unsafe_inner._unsafe_mut_pointer()
        if not self.started:
            if case .some(status) = _shutdown_status(cache):
                self.completed = True
                return Outcome[PoolEndStatus, Self.E].success(status)
            try:
                if not self.registration:
                    self.registration = inner[].framed_closed.subscribe()
                var retained: Cache[Self.K, Self.Value, Self.DomainError]
                if self.guard_cache:
                    retained = self.guard_cache.take()
                else:
                    retained = cache.try_clone()
                var ordinary = False
                with BlockingScopedLock(inner[].gate):
                    if (
                        inner[].state.shutdown.code
                        == CacheShutdown[Self.DomainError].Open
                    ):
                        ordinary = (
                            inner[]
                            .state.shutdown_retirement.value()
                            .cleanup._unsafe_arm.isa[
                                Reservation[
                                    CleanupRecord[SharedValue[Self.DomainError]]
                                ]
                            ]()
                        )
                if ordinary:
                    self.owner_loss_fallback = inner[].controls.reserve[
                        CleanupRecord[SharedValue[Self.DomainError]]
                    ]()
                var cancel = not inner[].independent
                if case .some(var selected) = _select_shutdown_entries(
                    cache, cancel
                ):
                    self.shutdown_driver = CacheShutdownDriver[
                        Self.K, Self.Value, Self.DomainError
                    ](retained^, False)
                    self.root_report = ScopeFinalization[
                        SharedValue[Self.DomainError]
                    ](PrimaryOutcome[SharedValue[Self.DomainError]].succeeded())
                    var entries, diagnostics, retained_entries, reservation = (
                        selected^.take_parts()
                    )
                    if cancel:
                        _mark_retained_invalidated(retained_entries)
                    _ = retained_entries^
                    if cancel:
                        _ = inner[].parent.request()
                    var cleanup = Retirement[Self.DomainError](
                        reservation.take(),
                        Outcome[NoneType, Self.E].success(None),
                    )
                    self.work = RetirementWork[
                        Self.K, Self.Value, Self.DomainError
                    ](
                        entries^,
                        diagnostics^,
                        cleanup^,
                        PreparedValues[
                            Reservation[
                                CleanupRecord[SharedValue[Self.DomainError]]
                            ]
                        ](),
                        cancel=cancel,
                        ignore_selected_diagnostics=True,
                        shutdown=True,
                    )
                self.started = True
            except error:
                self.completed = True
                return Outcome[PoolEndStatus, Self.E].failure(
                    cache.index_error(error)
                )
        if self.work:
            if not self.work.value().poll(cache, context):
                return None
            if not inner[].driver.poll_shutdown(
                self.root_report.value(), context
            ):
                return None
            if case .some(var reason) = self.root_report.take().into_reason():
                var fallback: Optional[
                    Reservation[CleanupRecord[SharedValue[Self.DomainError]]]
                ] = None
                self.work.value().cleanup.outcome._unsafe_append_reason(
                    reason^, fallback
                )
            self.work.value().cleanup.release_waiters()
            var owner_loss: Optional[Defect] = None
            with BlockingScopedLock(inner[].gate):
                if inner[].state.owner_loss:
                    owner_loss = inner[].state.owner_loss.take()
            if case .some(var defect) = owner_loss^:
                self.work.value().cleanup.outcome._unsafe_append_reason(
                    Self.E.defected(defect^), self.owner_loss_fallback
                )
            var result = self.work.take().finish()
            with BlockingScopedLock(inner[].gate):
                inner[].state.shutdown.code = CacheShutdown[
                    Self.DomainError
                ].Closed
                inner[].state.shutdown.outcome = result^
            self.shutdown_driver.value().settled = True
            inner[].parent.unlink()
            _notify_shutdown(cache)
        var epoch = self.registration.value().reset()
        if case .some(status) = _shutdown_status(cache):
            self.registration = None
            self.completed = True
            return Outcome[PoolEndStatus, Self.E].success(status)
        try:
            _arm_retirement(self.registration.value(), epoch, context)
        except error:
            self.completed = True
            return Outcome[PoolEndStatus, Self.E].failure(
                cache.index_error(error)
            )
        return None

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        if case .some(ref driver_guard) = self.shutdown_driver:
            if not driver_guard.settled:
                return Self.E.defected(
                    Defect.library(LibraryDefect.CacheShutdownDriverDropped)
                )
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


struct CacheShutdownFinalizer[
    K: Movable & Deinitable,
    Value: Movable & Deinitable,
    DomainError: Movable & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[SharedValue[Self.DomainError]]
    var operation: ShutdownOperation[Self.K, Self.Value, Self.DomainError]

    def __init__(
        out self,
        var operation: ShutdownOperation[Self.K, Self.Value, Self.DomainError],
    ):
        operation.scope_owned = True
        self.operation = operation^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.DomainError]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        guard case .some(var result) = self.operation.poll(context) else:
            return None
        try:
            _ = result^.take()
        except reason:
            return Outcome[NoneType, Self.E].failure(reason^)
        return _shutdown_owned_outcome(self.operation.cache.value())

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return self.operation.driver_lost()


struct SetOperation[
    K: Movable & Deinitable,
    Value: Movable & Deinitable,
    DomainError: Movable & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[SharedValue[Self.DomainError]]
    var cache: Optional[Cache[Self.K, Self.Value, Self.DomainError]]
    var input_key: Optional[Self.K]
    var value: Optional[Self.Value]
    var key: Optional[EntryKey[Self.K]]
    var lease: Optional[CellLease[Entry[Self.K, Self.Value, Self.DomainError]]]
    var storage: Optional[OutcomeStorage[Self.Value, Self.DomainError]]
    var retirement: Optional[RetirementReservation[Self.DomainError]]
    var owner: Optional[CacheWeakOwner[Self.K, Self.Value, Self.DomainError]]
    var work: Optional[RetirementWork[Self.K, Self.Value, Self.DomainError]]
    var failure: Optional[Self.E]
    var completed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.DomainError]()

    def __init__(
        out self,
        var cache: Optional[Cache[Self.K, Self.Value, Self.DomainError]],
        var key: Optional[Self.K],
        var value: Optional[Self.Value],
        var failure: Optional[Self.E] = None,
    ):
        self.cache = cache^
        self.input_key = key^
        self.value = value^
        self.key = None
        self.lease = None
        self.storage = None
        self.retirement = None
        self.owner = None
        self.work = None
        self.failure = failure^
        self.completed = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.completed:
            return None
        if self.failure:
            self.completed = True
            return Outcome[NoneType, Self.E].failure(self.failure.take())
        ref cache = self.cache.value()
        if not self.work:
            var inner = cache._unsafe_inner._unsafe_mut_pointer()
            try:
                if not self.key:
                    self.key = cache._own_replacement_key(self.input_key.take())
                    self.lease = cache._reserve_entry()
                    self.storage = cache._reserve_outcome(success_only=True)
                    self.retirement = cache._reserve_retirement()
                    self.owner = cache.downgrade()
            except error:
                self.completed = True
                return Outcome[NoneType, Self.E].failure(
                    cache.index_error(error)
                )
            var revision: CacheRevision
            var selected: CacheIndex[
                Entry[Self.K, Self.Value, Self.DomainError]
            ]
            try:
                revision, selected = cache.snapshot_index(
                    maintenance=True, allow_closed=False
                )
            except reason:
                self.completed = True
                return Outcome[NoneType, Self.E].failure(reason^)

            def choose(
                entry: IndexEntry[Entry[Self.K, Self.Value, Self.DomainError]]
            ) {self, inner} -> Bool:
                return inner[].config.equal(
                    entry.value().key.value(), self.key.value().value()
                )

            retain_selected(selected, choose)
            try:
                var diagnostics = cache.reserve_retired_diagnostics()
                var count = _replacement_fallback_count(
                    cache, revision, selected
                )
                if not count:
                    return None
                var prepared = (
                    not self.retirement.value().cleanup._unsafe_arm.isa[
                        Reservation[
                            CleanupRecord[SharedValue[Self.DomainError]]
                        ]
                    ]()
                )
                var fallbacks = _reserve_retirement_fallbacks[Self.DomainError](
                    inner[].controls, count.value(), prepared=prepared
                )
                var entry_fallback: Optional[
                    Reservation[CleanupRecord[SharedValue[Self.DomainError]]]
                ] = None
                if not prepared:
                    entry_fallback = inner[].controls.reserve[
                        CleanupRecord[SharedValue[Self.DomainError]]
                    ]()
                var cancellation = cache._entry_cancellation()
                var changed = cache._entry_notification()
                var installed = _publish_replacement(
                    cache,
                    self.key.value(),
                    revision,
                    selected,
                    diagnostics,
                    self.lease,
                    self.storage,
                    cancellation^,
                    changed^,
                    entry_fallback^,
                )
                if not installed:
                    return None
                var entry, settlement = installed.take()
                _settle_entry(
                    entry,
                    self.owner.value(),
                    Outcome[
                        Self.Value, FailureReason[Self.DomainError]
                    ].success(self.value.take()),
                )
                _ = settlement^
                var cell = entry._unsafe_mut_pointer()
                var cleanup: Retirement[Self.DomainError]
                var clone_error: Optional[MemoryError]
                with BlockingScopedLock(cell[].gate):
                    cleanup, clone_error = Retirement[
                        Self.DomainError
                    ].with_primary(
                        self.retirement.take(),
                        cell[].state.outcome.value(),
                        inner[].controls,
                    )
                if case .some(error) = clone_error:
                    var fallback: Optional[
                        Reservation[
                            CleanupRecord[SharedValue[Self.DomainError]]
                        ]
                    ] = None
                    with BlockingScopedLock(cell[].gate):
                        if cell[].retirement_fallback:
                            fallback = cell[].retirement_fallback.take()
                    cleanup.outcome._unsafe_append_reason(
                        cache.index_error(error), fallback
                    )
                self.work = RetirementWork[
                    Self.K, Self.Value, Self.DomainError
                ](selected^, diagnostics^, cleanup^, fallbacks^, cancel=True)
            except error:
                self.completed = True
                return Outcome[NoneType, Self.E].failure(
                    cache.index_error(error)
                )
        if not self.work.value().poll(cache, context):
            return None
        self.completed = True
        return self.work.take().finish()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self.completed = True
        if self.failure:
            return self.failure.take()
        if self.work:
            return _settle_retirement_loss(self.work.take(), self.cache.value())
        return self.driver_lost()


def _selected[
    T: Movable & Deinitable
](entries: CacheIndex[T], candidate: IndexEntry[T]) -> Bool:
    for index in range(len(entries)):
        if entries.get(index).same_entry(candidate):
            return True
    return False


def _take_list[
    T: Movable & Deinitable
](mut values: CacheList[T]) -> CacheList[T]:
    # A locked owner transfers its whole list and immediately installs the
    # nonraising empty value before exposing that owner to another caller.
    var pointer = Pointer(to=values)
    var result = pointer.unsafe_take_pointee()
    pointer.unsafe_write(CacheList[T]())
    return result^


def _take_diagnostics[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    mut diagnostics: CacheList[Diagnostic[K, A, E]],
    selected: CacheIndex[Entry[K, A, E]],
    mut discarded: CacheList[Diagnostic[K, A, E]],
):
    # Matching count was preadmitted before any membership or state mutation.
    var index = 0
    while index < len(diagnostics):
        if _selected(selected, diagnostics.get(index).entry):
            if case .some(var removed) = diagnostics.remove(index):
                discarded.push_reserved(removed^)
        else:
            index += 1


def _commit_invalidation[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    cache: Cache[K, A, E],
    revision: CacheRevision,
    selected: CacheIndex[Entry[K, A, E]],
    mut discarded: CacheList[Diagnostic[K, A, E]],
) raises MemoryError -> Bool:
    """Fence selected identities only while their membership snapshot is current.
    """
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    var gate = BlockingScopedLock(inner[].gate)
    ref state = inner[].state
    if not state.revision.matches(revision):
        return False
    var matching = 0
    for index in range(len(state.diagnostics)):
        matching += Int(_selected(selected, state.diagnostics.get(index).entry))
    discarded.try_reserve_additional(matching)
    for index in range(len(selected)):
        var entry = selected.get(index)._unsafe_mut_pointer()
        with BlockingScopedLock(entry[].gate):
            entry[].state.invalidated = True
            entry[].state.retiring = True
    var index = 0
    while index < len(state.retained):
        if _selected(selected, state.retained.get(index)):
            # The selected snapshot still retains this generation, so releasing
            # its membership alias cannot destroy application state here.
            var retired = state.retained.remove(index)
            _ = retired^
        else:
            index += 1
    _take_diagnostics(state.diagnostics, selected, discarded)
    state.advance_revision()
    _ = gate^
    _ = cache._unsafe_inner
    return True


def _reserve_replacement_index[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    mut state: CacheState[K, A, E],
    selected: CacheIndex[Entry[K, A, E]],
    mut diagnostics: CacheList[Diagnostic[K, A, E]],
    *,
    prepared: Bool,
) raises MemoryError:
    """Admit every replacement membership row before fencing old work."""
    if prepared:
        state.active.try_reserve_additional(1)
    else:
        state.reserve_ordinary_producer()
    var replaces_retained = False
    for index in range(len(state.retained)):
        if _selected(selected, state.retained.get(index)):
            replaces_retained = True
            break
    if not replaces_retained:
        state.retained.try_reserve_additional(1)
    var matching = 0
    for index in range(len(state.diagnostics)):
        matching += Int(_selected(selected, state.diagnostics.get(index).entry))
    diagnostics.try_reserve_additional(matching)


def _publish_replacement[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    cache: Cache[K, A, E],
    key: EntryKey[K],
    revision: CacheRevision,
    selected: CacheIndex[Entry[K, A, E]],
    mut diagnostics: CacheList[Diagnostic[K, A, E]],
    mut lease: Optional[CellLease[Entry[K, A, E]]],
    mut storage: Optional[OutcomeStorage[A, E]],
    var cancellation: Cancellation,
    var changed: CacheNotification,
    var retirement_fallback: Optional[
        Reservation[CleanupRecord[SharedValue[E]]]
    ],
) raises MemoryError -> Optional[
    Tuple[IndexEntry[Entry[K, A, E]], IndexEntry[Entry[K, A, E]]]
]:
    """Publish replacement identity before cancelling or joining older work."""
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    var gate = BlockingScopedLock(inner[].gate)
    ref state = inner[].state
    if not state.revision.matches(revision):
        return None
    _reserve_replacement_index(
        state, selected, diagnostics, prepared=Bool(inner[].prepared_index)
    )
    var entry_key = key.try_clone()
    var value = Entry[K, A, E](
        entry_key^,
        storage.take(),
        changed^,
        cancellation^,
        retirement_fallback=retirement_fallback^,
    )
    value.submission = Entry[K, A, E].Finished
    value.state.observed = True
    var cell = lease.take().publish(value^)
    var entry = IndexEntry[Entry[K, A, E]](owner=cell^.into_owner())
    var retained: IndexEntry[Entry[K, A, E]]
    var active: IndexEntry[Entry[K, A, E]]
    var settlement: IndexEntry[Entry[K, A, E]]
    try:
        retained = entry.try_clone()
        active = entry.try_clone()
        settlement = entry.try_clone()
    except error:
        _ = gate^
        _ = entry^
        raise error^
    for index in range(len(selected)):
        var old = selected.get(index)._unsafe_mut_pointer()
        with BlockingScopedLock(old[].gate):
            old[].state.invalidated = True
            old[].state.retiring = True
    _take_diagnostics(state.diagnostics, selected, diagnostics)
    var index = 0
    while index < len(state.retained):
        if _selected(selected, state.retained.get(index)):
            var removed = state.retained.remove(index)
            _ = removed^
        else:
            index += 1
    state.retained.push_reserved(retained^)
    state.active.push_reserved(active^)
    state.advance_revision()
    _ = gate^
    _ = cache._unsafe_inner
    return Optional((entry^, settlement^))


def _mark_retained_invalidated[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](retained: CacheIndex[Entry[K, A, E]],):
    for index in range(len(retained)):
        var entry = retained.get(index)._unsafe_mut_pointer()
        with BlockingScopedLock(entry[].gate):
            entry[].state.invalidated = True


def _cancel_selected[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](selected: CacheIndex[Entry[K, A, E]],):
    for index in range(len(selected)):
        _ = selected.get(index).value().cancellation.request()


def _arm_retirement(
    registration: CacheRegistration, epoch: UInt64, mut context: RunContext
) raises MemoryError:
    if case .some(ref wake) = context._wake:
        _ = registration.arm(wake, epoch)
        context._wake_armed = True


def _select_shutdown_entries[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](cache: Cache[K, A, E], cancel: Bool,) -> Optional[ShutdownSelection[K, A, E]]:
    """Claim canonical close without releasing accepted producer ownership."""
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    var gate = BlockingScopedLock(inner[].gate)
    ref state = inner[].state
    if state.shutdown.code != CacheShutdown[E].Open:
        return None
    state.closed = True
    state.shutdown.code = CacheShutdown[E].Closing
    state.advance_revision()
    var selected = _take_list(state.shutdown_index)
    while case .some(var entry) = state.active.pop_front():
        selected.push_reserved(entry^)
    for index in range(len(selected)):
        var entry = selected.get(index)._unsafe_mut_pointer()
        with BlockingScopedLock(entry[].gate):
            entry[].state.invalidated = cancel
            entry[].state.retiring = True
    var diagnostics = _take_list(state.diagnostics)
    var retained = _take_list(state.retained)
    var cleanup: Optional[RetirementReservation[E]] = None
    if state.shutdown_retirement:
        cleanup = state.shutdown_retirement.take()
    _ = gate^
    _ = cache._unsafe_inner
    return ShutdownSelection(selected^, diagnostics^, retained^, cleanup^)


def _notify_shutdown[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](cache: Cache[K, A, E]):
    # State publication is complete before any native observer is notified.
    cache._unsafe_inner.value().changed.notify_all()
    cache._unsafe_inner.value().framed_closed.notify_all()


def _abandon[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](cache: Cache[K, A, E]):
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    with BlockingScopedLock(inner[].gate):
        inner[].state.closed = True
        inner[].state.owner_loss = Defect.library(
            LibraryDefect.ScopeOwnerDropped
        )
        inner[].state.advance_revision()
        _mark_retained_invalidated(inner[].state.active)
        _mark_retained_invalidated(inner[].state.retained)
    _ = inner[].parent.request()
    # The external scope claim still owns cache here. Keep that anchor until
    # accepted native children and their offworker notice owners have retired;
    # a completion worker must never become the drainer's last owner.
    _drain_native(cache)
    _ = cache._unsafe_inner
    _notify_shutdown(cache)


def _drain_native[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](cache: Cache[K, A, E]):
    var report = ScopeFinalization[SharedValue[E]](
        PrimaryOutcome[SharedValue[E]].succeeded()
    )
    cache._unsafe_inner.value().driver.join_shutdown(report)
    _ = cache._unsafe_inner


@fieldwise_init
struct CacheShutdownDriver[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var cache: Cache[Self.K, Self.A, Self.E]
    var settled: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __deinit__(deinit self):
        if not self.settled:
            var inner = self.cache._unsafe_inner._unsafe_mut_pointer()
            with BlockingScopedLock(inner[].gate):
                inner[].state.shutdown.code = CacheShutdown[Self.E].Closed
                inner[].state.shutdown.outcome = Outcome[
                    NoneType, FailureReason[SharedValue[Self.E]]
                ].failure(
                    FailureReason[SharedValue[Self.E]].defected(
                        Defect.library(LibraryDefect.CacheShutdownDriverDropped)
                    )
                )
            _ = self.cache._unsafe_inner
            _notify_shutdown(self.cache)
        _ = self.cache^


def _shutdown_status[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](cache: Cache[K, A, E],) -> Optional[PoolEndStatus]:
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    var gate = BlockingScopedLock(inner[].gate)
    if inner[].state.shutdown.code != CacheShutdown[E].Closed:
        return None
    var clean = True
    if case .some(ref result) = inner[].state.shutdown.outcome:
        clean = result.is_success()
    _ = gate^
    _ = cache._unsafe_inner
    return PoolEndStatus(PoolEndStatus.Clean if clean else PoolEndStatus.Failed)


def _shutdown_owned_outcome[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](cache: Cache[K, A, E],) -> Outcome[NoneType, FailureReason[SharedValue[E]]]:
    """Transfer canonical close details once to the designated scope release."""
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    var gate = BlockingScopedLock(inner[].gate)
    if inner[].state.shutdown.code != CacheShutdown[E].Closed:
        return Outcome[NoneType, FailureReason[SharedValue[E]]].failure(
            FailureReason[SharedValue[E]].defected(
                Defect.library(LibraryDefect.CacheShutdownDriverDropped)
            )
        )
    if inner[].state.shutdown.outcome:
        var result = inner[].state.shutdown.outcome.take()
        _ = gate^
        _ = cache._unsafe_inner
        return result^
    _ = gate^
    _ = cache._unsafe_inner
    return Outcome[NoneType, FailureReason[SharedValue[E]]].success(None)


@fieldwise_init
struct _KeyInvalidationCapture[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var cache: CacheCapture[Self.K, Self.A, Self.E]
    var key: LookupKey[Self.K]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _invalidate_factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: _KeyInvalidationCapture[K, A, E], mut env: R, context: RunContext
) raises MemoryError -> InvalidationOperation[K, A, E]:
    var retained: Cache[K, A, E]
    var key: EntryKey[K]
    try:
        retained = capture.cache.retain()
    except reason:
        return InvalidationOperation[K, A, E](None, failure=reason^)
    try:
        key = capture.key.resolve(retained)
    except error:
        return InvalidationOperation[K, A, E](
            None, failure=capture.cache.index_error(error)
        )
    try:
        retained.validate_key(key)
    except reason:
        return InvalidationOperation[K, A, E](None, failure=reason^)
    return InvalidationOperation[K, A, E](retained^, key^)


def invalidate_key[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E],
    var key: LookupKey[K],
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[E], R]:
    try:
        var capture = _KeyInvalidationCapture[K, A, E](
            CacheCapture[K, A, E].new(cache), key^
        )
        var recipe = Effect[
            NoneType, SharedValue[E], R
        ].pending_reason_unclassified[
            _KeyInvalidationCapture[K, A, E],
            InvalidationOperation[K, A, E],
            _invalidate_factory[K, A, E, R],
        ](
            capture^, construction
        )
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[NoneType, SharedValue[E], R].refused(error^)


def invalidate[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E], var key: K, mut construction: PreparedMemory
) -> Effect[NoneType, SharedValue[E], R]:
    var recipe = LookupKey[K].for_cache(cache, key^, maintenance=True)
    return invalidate_key[K, A, E, R](cache, recipe^, construction)


def invalidate_prepared[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E],
    var key: CacheKey[K],
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[E], R]:
    var recipe = LookupKey[K].owned(key^.into_entry_key())
    return invalidate_key[K, A, E, R](cache, recipe^, construction)


def _clear_factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: CacheCapture[K, A, E], mut env: R, context: RunContext
) raises MemoryError -> InvalidationOperation[K, A, E]:
    try:
        return InvalidationOperation[K, A, E](capture.retain())
    except reason:
        return InvalidationOperation[K, A, E](None, failure=reason^)


def clear[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](cache: Cache[K, A, E], mut construction: PreparedMemory) -> Effect[
    NoneType, SharedValue[E], R
]:
    try:
        var recipe = Effect[
            NoneType, SharedValue[E], R
        ].pending_reason_unclassified[
            CacheCapture[K, A, E],
            InvalidationOperation[K, A, E],
            _clear_factory[K, A, E, R],
        ](
            CacheCapture[K, A, E].new(cache), construction
        )
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[NoneType, SharedValue[E], R].refused(error^)


@fieldwise_init
struct _MatchingCapture[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var cache: CacheCapture[Self.K, Self.A, Self.E]
    var callbacks: InvalidationCallbacks[Self.K, Self.A, Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _matching_factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: _MatchingCapture[K, A, E], mut env: R, context: RunContext
) raises MemoryError -> InvalidationOperation[K, A, E]:
    var cache: Cache[K, A, E]
    try:
        cache = capture.cache.retain()
    except reason:
        return InvalidationOperation[K, A, E](None, failure=reason^)
    try:
        return InvalidationOperation[K, A, E](
            cache^, callbacks=capture.callbacks.try_clone()
        )
    except error:
        return InvalidationOperation[K, A, E](
            None, failure=capture.cache.index_error(error)
        )


def invalidate_matching[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E],
    var callbacks: InvalidationCallbacks[K, A, E],
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[E], R]:
    try:
        var capture = _MatchingCapture[K, A, E](
            CacheCapture[K, A, E].new(cache), callbacks^
        )
        var recipe = Effect[
            NoneType, SharedValue[E], R
        ].pending_reason_unclassified[
            _MatchingCapture[K, A, E],
            InvalidationOperation[K, A, E],
            _matching_factory[K, A, E, R],
        ](
            capture^, construction
        )
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[NoneType, SharedValue[E], R].refused(error^)


def invalidate_matching_committed[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E],
    var callbacks: InvalidationCallbacks[K, A, E],
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[E], R]:
    return invalidate_matching[K, A, E, R](cache, callbacks^, construction)


@fieldwise_init
struct _SharedInvalidation[K: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var policy: CachePolicy[Self.K, Self.E]
    var key: SharedSlot[Self.K]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.E]()


def _choose_shared[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    capture: _SharedInvalidation[K, E],
    key: K,
    var value: Optional[SharedValue[A]],
    pending: Bool,
) -> Bool:
    return capture.policy.equal(key, capture.key.value())


def _shared_committed[
    K: Movable & Deinitable, E: Movable & Deinitable
](capture: _SharedInvalidation[K, E]):
    pass


@fieldwise_init
struct _SharedInvalidationCapture[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var cache: CacheCapture[Self.K, Self.A, Self.E]
    var key: SharedSlot[Self.K]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _shared_invalidation_factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: _SharedInvalidationCapture[K, A, E],
    mut env: R,
    context: RunContext,
) raises MemoryError -> InvalidationOperation[K, A, E]:
    var cache: Cache[K, A, E]
    try:
        cache = capture.cache.retain()
    except reason:
        return InvalidationOperation[K, A, E](None, failure=reason^)
    try:
        ref inner = cache._unsafe_inner.value()
        var owner = (
            inner.controls.reserve[_SharedInvalidation[K, E]]()
            .initialize(
                _SharedInvalidation[K, E](
                    inner.config.try_clone(), capture.key.try_clone()
                )
            )
            .share()
        )
        var callbacks = InvalidationCallbacks[K, A, E].from_shared[
            _SharedInvalidation[K, E],
            _choose_shared[K, A, E],
            _shared_committed[K, E],
        ](owner^)
        return InvalidationOperation[K, A, E](cache^, callbacks=callbacks^)
    except error:
        return InvalidationOperation[K, A, E](
            None, failure=capture.cache.index_error(error)
        )


def invalidate_shared[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E],
    var key: SharedSlot[K],
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[E], R]:
    try:
        var capture = _SharedInvalidationCapture[K, A, E](
            CacheCapture[K, A, E].new(cache), key^
        )
        var recipe = Effect[
            NoneType, SharedValue[E], R
        ].pending_reason_unclassified[
            _SharedInvalidationCapture[K, A, E],
            InvalidationOperation[K, A, E],
            _shared_invalidation_factory[K, A, E, R],
        ](
            capture^, construction
        )
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[NoneType, SharedValue[E], R].refused(error^)


@fieldwise_init
struct _SetInput[K: Movable & Deinitable, A: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var gate: BlockingSpinLock
    var pending: Optional[Tuple[Self.K, Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()


@fieldwise_init
struct _SetCapture[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var cache: CacheCapture[Self.K, Self.A, Self.E]
    var input: Variant[SharedSlot[_SetInput[Self.K, Self.A]], MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _set_factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: _SetCapture[K, A, E], mut env: R, context: RunContext
) raises MemoryError -> SetOperation[K, A, E]:
    var cache: Cache[K, A, E]
    try:
        cache = capture.cache.retain()
    except reason:
        return SetOperation[K, A, E](None, None, None, reason^)
    if capture.input.isa[MemoryError]():
        return SetOperation[K, A, E](
            None,
            None,
            None,
            capture.cache.index_error(capture.input[MemoryError].copy()),
        )
    var pending: Optional[Tuple[K, A]] = None
    var input = capture.input[SharedSlot[_SetInput[K, A]]]._unsafe_mut_pointer()
    with BlockingScopedLock(input[].gate):
        if input[].pending:
            pending = input[].pending.take()
    guard case .some(var pair) = pending^ else:
        return SetOperation[K, A, E](
            None,
            None,
            None,
            FailureReason[SharedValue[E]].defected(
                Defect.library(LibraryDefect.CacheClosed)
            ),
        )
    var key, value = pair^
    return SetOperation[K, A, E](cache^, Optional(key^), Optional(value^))


def set[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E],
    var key: K,
    var value: A,
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[E], R]:
    try:
        var retained = CacheCapture[K, A, E].new(cache)
        var input: Variant[SharedSlot[_SetInput[K, A]], MemoryError]
        try:
            var owner = (
                cache._unsafe_inner.value()
                .controls.reserve[_SetInput[K, A]]()
                .initialize(
                    _SetInput[K, A](
                        BlockingSpinLock(), Optional((key^, value^))
                    )
                )
                .share()
            )
            input = Variant[SharedSlot[_SetInput[K, A]], MemoryError](owner^)
        except error:
            # Retention refusal keeps precedence and its original mapper.
            input = Variant[SharedSlot[_SetInput[K, A]], MemoryError](error^)
        var capture = _SetCapture[K, A, E](retained^, input^)
        var recipe = Effect[
            NoneType, SharedValue[E], R
        ].pending_reason_unclassified[
            _SetCapture[K, A, E],
            SetOperation[K, A, E],
            _set_factory[K, A, E, R],
        ](
            capture^, construction
        )
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[NoneType, SharedValue[E], R].refused(error^)


def _shutdown_factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: CacheCapture[K, A, E], mut env: R, context: RunContext
) raises MemoryError -> ShutdownOperation[K, A, E]:
    try:
        return ShutdownOperation[K, A, E](capture.retain())
    except reason:
        return ShutdownOperation[K, A, E](None, reason^)


def shutdown[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](cache: Cache[K, A, E], mut construction: PreparedMemory) -> Effect[
    PoolEndStatus, SharedValue[E], R
]:
    try:
        var recipe = Effect[
            PoolEndStatus, SharedValue[E], R
        ].pending_reason_unclassified[
            CacheCapture[K, A, E],
            ShutdownOperation[K, A, E],
            _shutdown_factory[K, A, E, R],
        ](
            CacheCapture[K, A, E].new(cache), construction
        )
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[PoolEndStatus, SharedValue[E], R].refused(error^)
