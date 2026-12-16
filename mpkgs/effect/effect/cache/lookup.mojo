"""Cold cache lookup recipes and independent ownership of shared observations."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory
from ..core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    CleanupRecord,
    Finalization,
    _Success,
)
from ..memory.storage import (
    PreparedMemory,
    SharedSlot,
    PoolLease,
    Reservation,
    MemoryError,
)
from ..memory.cleanup import PreparedCleanupReservation
from ..runtime.poll import PendingOperation, RunContext
from .runtime import (
    Cache,
    CacheWeakOwner,
    Entry,
    Diagnostic,
    SharedOutcome,
    _refuse_entry,
    _join_entry,
    _retire_entry_terminal,
)
from .lifecycle import Retirement
from .driver import CacheLoadReservation
from .entry import EntryKey, IndexEntry
from .shared import SharedValue, CellLease, PreparedSharedValueReservation
from .prepared import CacheKey
from .index import CacheIndex, CacheRevision
from .config import CacheLookup, CacheObservation
from .notification import CacheRegistration
from .observation import clone_observed
from .capture import CacheCapture


@fieldwise_init
struct _KeyRecipe[K: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var pending: Optional[Self.K]
    var admitted: Optional[EntryKey[Self.K]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()


@fieldwise_init
struct LookupKey[K: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _arm: Variant[
        SharedSlot[_KeyRecipe[Self.K]], EntryKey[Self.K], MemoryError
    ]
    var maintenance: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    @staticmethod
    def pending(
        memory: PreparedMemory, var key: Self.K, *, maintenance: Bool = False
    ) -> Self:
        try:
            var slot = memory.reserve[_KeyRecipe[Self.K]]()
            return Self(
                Variant[
                    SharedSlot[_KeyRecipe[Self.K]],
                    EntryKey[Self.K],
                    MemoryError,
                ](
                    slot
                    ^.initialize(
                        _KeyRecipe[Self.K](BlockingSpinLock(), key^, None)
                    ).share()
                ),
                maintenance,
            )
        except error:
            return Self(
                Variant[
                    SharedSlot[_KeyRecipe[Self.K]],
                    EntryKey[Self.K],
                    MemoryError,
                ](error^),
                maintenance,
            )

    @staticmethod
    def owned(var key: EntryKey[Self.K]) -> Self:
        return Self(
            Variant[
                SharedSlot[_KeyRecipe[Self.K]], EntryKey[Self.K], MemoryError
            ](key^),
            False,
        )

    @staticmethod
    def for_cache[
        A: Movable & Deinitable, E: Movable & Deinitable
    ](
        cache: Cache[Self.K, A, E],
        var key: Self.K,
        *,
        maintenance: Bool = False,
    ) -> Self:
        var inner = cache._unsafe_inner._unsafe_mut_pointer()
        if inner[].storage:
            return Self.pending(inner[].controls, key^, maintenance=maintenance)
        try:
            return Self.owned(EntryKey[Self.K].prepare(inner[].controls, key^))
        except error:
            return Self(
                Variant[
                    SharedSlot[_KeyRecipe[Self.K]],
                    EntryKey[Self.K],
                    MemoryError,
                ](error^),
                maintenance,
            )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[MemoryError]():
            return Self(
                Variant[
                    SharedSlot[_KeyRecipe[Self.K]],
                    EntryKey[Self.K],
                    MemoryError,
                ](self._arm[MemoryError].copy()),
                self.maintenance,
            )
        if self._arm.isa[EntryKey[Self.K]]():
            return Self.owned(self._arm[EntryKey[Self.K]].try_clone())
        return Self(
            Variant[
                SharedSlot[_KeyRecipe[Self.K]], EntryKey[Self.K], MemoryError
            ](self._arm[SharedSlot[_KeyRecipe[Self.K]]].try_clone()),
            self.maintenance,
        )

    def is_pending(self) -> Bool:
        return self._arm.isa[SharedSlot[_KeyRecipe[Self.K]]]()

    def resolve[
        A: Movable & Deinitable, E: Movable & Deinitable
    ](self, cache: Cache[Self.K, A, E]) raises MemoryError -> EntryKey[Self.K]:
        var inner = cache._unsafe_inner._unsafe_mut_pointer()
        if self._arm.isa[MemoryError]():
            raise self._arm[MemoryError].copy()
        if self._arm.isa[EntryKey[Self.K]]():
            return self._arm[EntryKey[Self.K]].try_clone()
        var recipe = self._arm[
            SharedSlot[_KeyRecipe[Self.K]]
        ]._unsafe_mut_pointer()
        with BlockingScopedLock(recipe[].gate):
            if not recipe[].admitted:
                if inner[].storage:
                    var slot: CellLease[Self.K]
                    if self.maintenance:
                        slot = (
                            inner[]
                            .storage.value()
                            .payloads.reserve_maintenance_key()
                        )
                    else:
                        slot = inner[].storage.value().payloads.reserve_key()
                    var origin = (
                        inner[].storage.value().payloads.origin.try_clone()
                    )
                    var key = CacheKey[Self.K](
                        slot^.publish(recipe[].pending.take()), origin^
                    )
                    recipe[].admitted = key^.into_entry_key()
                else:
                    var slot = inner[].controls.reserve[Self.K]()
                    recipe[].admitted = EntryKey[Self.K](
                        owner=slot^.initialize(recipe[].pending.take()).share()
                    )
            return recipe[].admitted.value().try_clone()


@fieldwise_init
struct ObservationReservation[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var observer: Optional[PoolLease[NoneType]]
    var cleanup: Optional[PreparedCleanupReservation[SharedValue[Self.E]]]
    var notification: Optional[CacheRegistration]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()


@fieldwise_init
struct SelectedCacheEntry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var entry: IndexEntry[Entry[Self.K, Self.A, Self.E]]
    var observation: CacheObservation
    var reservation: ObservationReservation[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _reserve_observation[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    cache: Cache[K, A, E], pending: Bool, compound: Bool
) raises MemoryError -> ObservationReservation[E]:
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    var observer: Optional[PoolLease[NoneType]] = None
    var cleanup: Optional[PreparedCleanupReservation[SharedValue[E]]] = None
    var notification: Optional[CacheRegistration] = None
    if pending and inner[].prepared_index:
        observer = inner[].prepared_index.value().reserve_observer()
    if pending or compound:
        if inner[].storage:
            cleanup = inner[].storage.value().payloads.reserve_cleanup()
        elif inner[].outcome_cleanup:
            cleanup = (
                inner[]
                .outcome_cleanup.value()
                .reserve_failures(inner[].controls)
            )
        else:
            cleanup = PreparedCleanupReservation[SharedValue[E]](
                inner[].controls.reserve[CleanupRecord[SharedValue[E]]]()
            )
    if pending:
        notification = inner[].changed.subscribe()
    return ObservationReservation[E](observer^, cleanup^, notification^)


def _active_refusal[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](cache: Cache[K, A, E]) -> FailureReason[SharedValue[E]]:
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    if inner[].refusals:
        return FailureReason[SharedValue[E]].expected(
            inner[].refusals.value().active()
        )
    if inner[].options.admission.maximum():
        var slot: PreparedSharedValueReservation[E]
        try:
            slot = PreparedSharedValueReservation[E](inner[].controls)
        except error:
            return cache.index_error(error)
        var error: E
        try:
            error = inner[].options.admission.capacity_error()
        except defect:
            return FailureReason[SharedValue[E]].defected(defect^)
        return FailureReason[SharedValue[E]].expected(slot^.publish(error^))
    return FailureReason[SharedValue[E]].defected(
        Defect.library(LibraryDefect.MissingInterpreterOutcome)
    )


def _select_once[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    cache: Cache[K, A, E], key: EntryKey[K], mut context: RunContext
) raises FailureReason[SharedValue[E]] -> Optional[SelectedCacheEntry[K, A, E]]:
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    cache.validate_key(key)
    var revision, fresh = cache.snapshot_index()
    var found: Optional[IndexEntry[Entry[K, A, E]]] = None
    var now = inner[].driver.now()
    try:
        var index = 0
        while index < len(fresh):
            var cell = fresh.get(index)._unsafe_mut_pointer()
            var usable: Bool
            with BlockingScopedLock(cell[].gate):
                usable = not cell[].state.invalidated and (
                    not cell[].state.expires
                    or now < cell[].state.expires.value()
                )
            if not usable:
                var retired = fresh.remove(index)
                _ = retired^
                continue
            if not found and inner[].config.equal(
                cell[].key.value(), key.value()
            ):
                found = fresh.get(index).try_clone()
            index += 1
    except error:
        raise cache.index_error(error)
    var closed: Bool
    var stale: Bool
    var full = False
    try:
        with BlockingScopedLock(inner[].gate):
            closed = inner[].state.closed
            stale = not inner[].state.revision.matches(revision)
            if not closed and not stale and not found:
                var maximum = inner[].active_limit
                if not maximum:
                    maximum = inner[].options.admission.maximum()
                full = (
                    Bool(maximum)
                    and UInt(len(inner[].state.active)) >= maximum.value()
                )
                if not full:
                    fresh.try_reserve_additional(1)
                    if inner[].prepared_index:
                        inner[].state.active.try_reserve_additional(1)
                    else:
                        inner[].state.reserve_ordinary_producer()
    except error:
        raise cache.index_error(error)
    if closed:
        raise cache.closed_error()
    if stale:
        return None
    if full:
        raise _active_refusal(cache)
    var pending = True
    var compound = False
    if found:
        var cell = found.value()._unsafe_mut_pointer()
        with BlockingScopedLock(cell[].gate):
            pending = not Bool(cell[].state.outcome)
            if cell[].state.outcome:
                compound = (
                    cell[]
                    .state.outcome.value()
                    .visit(
                        lambda (value: SharedValue[A]) -> Bool: False,
                        lambda (
                            reason: FailureReason[SharedValue[E]]
                        ) -> Bool: reason._arm.isa[
                            Finalization[SharedValue[E]]
                        ](),
                    )
                )
    var reservation: ObservationReservation[E]
    var entry: IndexEntry[Entry[K, A, E]]
    var active: Optional[IndexEntry[Entry[K, A, E]]] = None
    var retained: IndexEntry[Entry[K, A, E]]
    var backup: Optional[IndexEntry[Entry[K, A, E]]] = None
    var loaded = not Bool(found)
    try:
        reservation = _reserve_observation(cache, pending, compound)
        if found:
            entry = found.take()
        else:
            var diagnostic: Optional[PoolLease[NoneType]] = None
            if inner[].prepared_index and not inner[].independent:
                diagnostic = inner[].prepared_index.value().reserve_diagnostic()
            var outcome = cache._reserve_outcome(context)
            var lease = cache._reserve_entry(context)
            var changed = cache._entry_notification()
            var cancellation = cache._entry_cancellation()
            var fallback = inner[].controls.reserve[
                CleanupRecord[SharedValue[E]]
            ]()
            entry = IndexEntry[Entry[K, A, E]].publish(
                lease^,
                Entry[K, A, E](
                    key.try_clone(),
                    outcome^,
                    changed^,
                    cancellation^,
                    diagnostic^,
                    fallback^,
                ),
            )
            active = entry.try_clone()
            backup = entry.try_clone()
        retained = entry.try_clone()
    except error:
        raise cache.index_error(error)
    var weak: Optional[CacheWeakOwner[K, A, E]] = None
    var loader: Optional[CacheLoadReservation[K, A, E]] = None
    if loaded:
        try:
            weak = cache.downgrade()
        except error:
            raise cache.index_error(error)
        try:
            if inner[].storage:
                loader = inner[].driver.reserve(
                    entry,
                    weak.value(),
                    inner[].storage.value().payloads.loader,
                    context,
                )
            elif context._work_frames:
                loader = inner[].driver.reserve(
                    entry, weak.value(), context._work_frames.value(), context
                )
            else:
                loader = inner[].driver.reserve(
                    entry, weak.value(), inner[].controls, context
                )
        except admission:
            var arm = admission^.into_parts()
            if arm.isa[MemoryError]():
                raise cache.index_error(arm^.unwrap[MemoryError]())
            raise arm^.unwrap[FailureReason[SharedValue[E]]]()
    var old: Optional[CacheIndex[Entry[K, A, E]]] = None
    var classification = CacheObservation(CacheObservation.Loaded)
    with BlockingScopedLock(inner[].gate):
        closed = inner[].state.closed
        stale = not inner[].state.revision.matches(revision)
        if not closed and not stale:
            if loaded:
                inner[].state.active.push_reserved(active.take())
                var cell = entry._unsafe_mut_pointer()
                with BlockingScopedLock(cell[].gate):
                    cell[].load = loader.take()
                    cell[].diagnostic_backup = backup.take()
            else:
                var index = 0
                while index < len(fresh):
                    if fresh.get(index).same_entry(entry):
                        var removed = fresh.remove(index)
                        _ = removed^
                    else:
                        index += 1
                var cell = entry._unsafe_mut_pointer()
                with BlockingScopedLock(cell[].gate):
                    classification = CacheObservation(
                        CacheObservation.Retained if cell[].state.outcome else CacheObservation.Shared
                    )
            fresh.push_reserved(retained^)
            old = _take_list(inner[].state.retained)
            inner[].state.retained = fresh^
            inner[].state.advance_revision()
    if closed:
        raise cache.closed_error()
    if stale:
        return None
    _ = old^
    if loaded:
        var cell = entry._unsafe_mut_pointer()
        var task: Optional[CacheLoadReservation[K, A, E]]
        with BlockingScopedLock(cell[].gate):
            task = cell[].load.take()
            cell[].load_checked_out = True
        var refused = task.value().dispatch(context)
        with BlockingScopedLock(cell[].gate):
            cell[].load_checked_out = False
            if not cell[].load_terminal:
                cell[].load = task.take()
        _ = task^
        if refused:
            _refuse_entry(entry, weak.value(), refused.take())
            var owner = weak.take().into_cache()
            _retire_entry_terminal(entry, owner)
    return SelectedCacheEntry[K, A, E](entry^, classification, reservation^)


def select_entry[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    cache: Cache[K, A, E], key: EntryKey[K], mut context: RunContext
) raises FailureReason[SharedValue[E]] -> Optional[SelectedCacheEntry[K, A, E]]:
    """Attempt the existing versioned selection using an admitted key."""
    if context.interrupted():
        return None
    return _select_once(cache, key, context)


def select_existing[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    cache: Cache[K, A, E], var entry: IndexEntry[Entry[K, A, E]]
) raises FailureReason[SharedValue[E]] -> SelectedCacheEntry[K, A, E]:
    """Observe this exact retained generation without another key lookup."""
    var cell = entry._unsafe_mut_pointer()
    var pending: Bool
    var compound = False
    with BlockingScopedLock(cell[].gate):
        pending = not Bool(cell[].state.outcome)
        if cell[].state.outcome:
            compound = (
                cell[]
                .state.outcome.value()
                .visit(
                    lambda (value: SharedValue[A]) -> Bool: False,
                    lambda (
                        reason: FailureReason[SharedValue[E]]
                    ) -> Bool: reason._arm.isa[Finalization[SharedValue[E]]](),
                )
            )
    try:
        var reservation = _reserve_observation(cache, pending, compound)
        return SelectedCacheEntry[K, A, E](
            entry^,
            CacheObservation(
                CacheObservation.Shared if pending else CacheObservation.Retained
            ),
            reservation^,
        )
    except error:
        raise cache.index_error(error)


def observe_selected[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    var cache: Cache[K, A, E], var selected: SelectedCacheEntry[K, A, E]
) -> GetOperation[K, A, E, SharedValue[A], _shared[A]]:
    return GetOperation[K, A, E, SharedValue[A], _shared[A]](
        cache=cache^, selected=selected^
    )


def _take_list[
    T: Movable & Deinitable
](mut values: CacheIndex[T]) -> CacheIndex[T]:
    # SAFETY: the exclusive list borrow is reinitialized before returning its
    # moved ownership; no payload is destroyed during the empty replacement.
    var pointer = Pointer(to=values)
    var result = pointer.unsafe_take_pointee()
    pointer.unsafe_write(CacheIndex[T]())
    return result^


def _shared[
    A: Movable & Deinitable
](var value: SharedValue[A], observation: CacheObservation) -> SharedValue[A]:
    return value^


def _observed[
    A: Movable & Deinitable
](var value: SharedValue[A], observation: CacheObservation) -> CacheLookup[A]:
    return CacheLookup[A](value^, observation)


def _acknowledge[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](cache: Cache[K, A, E], entry: IndexEntry[Entry[K, A, E]]):
    var cell = entry._unsafe_mut_pointer()
    with BlockingScopedLock(cell[].gate):
        cell[].state.observed = True
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    var discarded: Optional[Diagnostic[K, A, E]] = None
    with BlockingScopedLock(inner[].gate):
        for index in range(len(inner[].state.diagnostics)):
            if inner[].state.diagnostics.get(index).entry.same_entry(entry):
                discarded = inner[].state.diagnostics.remove(index)
                inner[].state.advance_revision()
                break
    _ = discarded^


@fieldwise_init
struct _GetCapture[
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


struct GetOperation[
    K: Movable & Deinitable,
    Value: Movable & Deinitable,
    Error: Movable & Deinitable,
    Result: Movable & Deinitable,
    project: def(var SharedValue[Value], CacheObservation) thin -> Result,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.Result
    comptime E = FailureReason[SharedValue[Self.Error]]
    var cache: Optional[Cache[Self.K, Self.Value, Self.Error]]
    var key: Optional[LookupKey[Self.K]]
    var resolved: Optional[EntryKey[Self.K]]
    var selected: Optional[SelectedCacheEntry[Self.K, Self.Value, Self.Error]]
    var observed: Optional[SharedOutcome[Self.Value, Self.Error]]
    var result: Optional[Outcome[Self.A, Self.E]]
    var done: Bool
    var interrupted: Bool
    var forwarded: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.Error]()
        require_owned_capture[Self.Result]()

    def __init__(
        out self,
        var cache: Cache[Self.K, Self.Value, Self.Error],
        var key: LookupKey[Self.K],
    ):
        self.cache = cache^
        self.key = key^
        self.resolved = None
        self.selected = None
        self.observed = None
        self.result = None
        self.done = False
        self.interrupted = False
        self.forwarded = False

    def __init__(out self, *, var refused: Self.E):
        self.cache = None
        self.key = None
        self.resolved = None
        self.selected = None
        self.observed = None
        self.result = Outcome[Self.A, Self.E].failure(refused^)
        self.done = False
        self.interrupted = False
        self.forwarded = False

    def __init__(
        out self,
        *,
        var cache: Cache[Self.K, Self.Value, Self.Error],
        var selected: SelectedCacheEntry[Self.K, Self.Value, Self.Error],
    ):
        self.cache = cache^
        self.key = None
        self.resolved = None
        self.selected = selected^
        self.observed = None
        self.result = None
        self.done = False
        self.interrupted = False
        self.forwarded = False

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def __deinit__(deinit self):
        if (
            not self.done
            and self.selected
            and self.cache
            and self.cache.value()._unsafe_inner.value().independent
        ):
            _join_entry(self.selected.value().entry)

    def settle_driver_loss(mut self) -> Self.E:
        self.done = True
        if (
            not self.selected
            or not self.cache
            or not self.cache.value()._unsafe_inner.value().independent
        ):
            return self.driver_lost()
        ref cache = self.cache.value()
        ref selected = self.selected.value()
        _join_entry(selected.entry)
        if not selected.reservation.cleanup:
            return self.driver_lost()
        var notification: Optional[CacheRegistration] = None
        if selected.reservation.notification:
            notification = selected.reservation.notification.take()
        var retirement = Retirement[Self.Error](
            selected.reservation.cleanup.take(),
            notification^,
            Outcome[NoneType, Self.E].failure(self.driver_lost()),
        )
        var error: Optional[MemoryError] = None
        var cell = selected.entry._unsafe_mut_pointer()
        with BlockingScopedLock(cell[].gate):
            if cell[].state.outcome:
                try:
                    retirement.append_exit(
                        cell[].state.outcome.value(),
                        cache._unsafe_inner.value().controls,
                    )
                except failure:
                    error = failure^
        if error:
            var fallback: Optional[
                Reservation[CleanupRecord[SharedValue[Self.Error]]]
            ] = None
            with BlockingScopedLock(cell[].gate):
                if cell[].retirement_fallback:
                    fallback = cell[].retirement_fallback.take()
            retirement.outcome._unsafe_append_reason(
                cache.index_error(error.take()), fallback
            )
        try:
            _ = retirement^.finish().take()
        except reason:
            return reason^
        return self.driver_lost()

    def request_interrupt(mut self):
        self.interrupted = True
        if (
            self.selected
            and self.cache
            and self.cache.value()._unsafe_inner.value().independent
        ):
            _ = self.selected.value().entry.value().cancellation.request()
            self.forwarded = True

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        var independent = (
            self.cache and self.cache.value()._unsafe_inner.value().independent
        )
        var cancelled = self.interrupted or context.interrupted()
        if cancelled and (not self.selected or not independent):
            self.done = True
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        if self.result:
            self.done = True
            return self.result.take()
        ref cache = self.cache.value()
        var inner = cache._unsafe_inner._unsafe_mut_pointer()
        if (
            not self.resolved
            and not self.selected
            and self.key.value().is_pending()
            and cache.is_closed()
        ):
            self.done = True
            return Outcome[Self.A, Self.E].failure(cache.closed_error())
        try:
            cache._retire_completed(context)
            if not self.resolved and not self.selected:
                self.resolved = self.key.value().resolve(cache)
        except error:
            self.done = True
            return Outcome[Self.A, Self.E].failure(cache.index_error(error))
        if not self.selected:
            try:
                self.selected = _select_once(
                    cache, self.resolved.value(), context
                )
            except reason:
                self.done = True
                return Outcome[Self.A, Self.E].failure(reason^)
            if not self.selected:
                if context._wake:
                    context._wake.value().notify()
                    context._wake_armed = True
                return None
        ref selected = self.selected.value()
        var cell = selected.entry._unsafe_mut_pointer()
        if cancelled and independent and not self.forwarded:
            _ = cell[].cancellation.request()
            self.forwarded = True
        var epoch = UInt64(0)
        if selected.reservation.notification:
            epoch = selected.reservation.notification.value().reset()
        var ready: Optional[SharedOutcome[Self.Value, Self.Error]] = None
        if self.observed:
            ready = self.observed.take()
        else:
            try:
                with BlockingScopedLock(cell[].gate):
                    if cell[].state.outcome:
                        ready = clone_observed(
                            cell[].state.outcome.value(),
                            cell[].state.invalidated,
                            selected.reservation.cleanup,
                            inner[].controls,
                        )
            except error:
                self.done = True
                return Outcome[Self.A, Self.E].failure(cache.index_error(error))
        if ready:
            if ready.value().visit(
                lambda (value: SharedValue[Self.Value]) -> Bool: False,
                lambda (reason: Self.E) -> Bool: reason._arm.isa[
                    Finalization[SharedValue[Self.Error]]
                ](),
            ):
                _acknowledge(cache, selected.entry)
            var maximum = inner[].config.capacity.maximum()
            var no_retention = Bool(maximum) and maximum.value() == 0
            if independent or Bool(inner[].storage) or no_retention:
                try:
                    cache._retire_completed(context)
                except error:
                    self.done = True
                    return Outcome[Self.A, Self.E].failure(
                        cache.index_error(error)
                    )
                var task: Optional[
                    CacheLoadReservation[Self.K, Self.Value, Self.Error]
                ] = None
                with BlockingScopedLock(cell[].gate):
                    if cell[].load and not cell[].load_checked_out:
                        task = cell[].load.take()
                        cell[].load_checked_out = True
                if task:
                    var terminal = task.value().poll(context)
                    with BlockingScopedLock(cell[].gate):
                        if not terminal and not cell[].load_terminal:
                            cell[].load = task.take()
                    _ = task^
                    with BlockingScopedLock(cell[].gate):
                        cell[].load_checked_out = False
                var pending: Bool
                with BlockingScopedLock(cell[].gate):
                    pending = Bool(cell[].load) or cell[].load_checked_out
                if pending:
                    self.observed = ready.take()
                    if context._wake:
                        context._wake.value().notify()
                        context._wake_armed = True
                    return None
            self.done = True
            try:
                var value = Self.project(
                    ready.take().take(), selected.observation
                )
                # Cancellation checks above remain live while observing. The
                # computed terminal value passes through without a second
                # cancellation publication, matching the raw future handoff.
                context._preserve_terminal_success = True
                return Outcome[Self.A, Self.E].success(value^)
            except reason:
                return Outcome[Self.A, Self.E].failure(reason^)
        if selected.reservation.notification and context._wake:
            try:
                _ = selected.reservation.notification.value().arm(
                    context._wake.value(), epoch
                )
                context._wake_armed = True
            except error:
                self.done = True
                return Outcome[Self.A, Self.E].failure(cache.index_error(error))
        return None


def _get_factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
    project: def(var SharedValue[A], CacheObservation) thin -> B,
](
    capture: _GetCapture[K, A, E], mut env: R, context: RunContext
) raises MemoryError -> GetOperation[K, A, E, B, project]:
    var cache: Cache[K, A, E]
    try:
        cache = capture.cache.retain()
    except reason:
        return GetOperation[K, A, E, B, project](refused=reason^)
    try:
        return GetOperation[K, A, E, B, project](
            cache^, capture.key.try_clone()
        )
    except error:
        return GetOperation[K, A, E, B, project](
            refused=capture.cache.index_error(error)
        )


def get_key[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
    project: def(var SharedValue[A], CacheObservation) thin -> B,
](
    cache: Cache[K, A, E],
    var key: LookupKey[K],
    mut construction: PreparedMemory,
) -> Effect[B, SharedValue[E], R]:
    try:
        var capture = _GetCapture[K, A, E](
            CacheCapture[K, A, E].new(cache), key^
        )
        return Effect[B, SharedValue[E], R].pending_reason_unclassified[
            _GetCapture[K, A, E],
            GetOperation[K, A, E, B, project],
            _get_factory[K, A, E, B, R, project],
        ](capture^, construction)
    except error:
        return Effect[B, SharedValue[E], R].refused(error^)


def get[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E], var key: K, mut construction: PreparedMemory
) -> Effect[SharedValue[A], SharedValue[E], R]:
    var recipe = LookupKey[K].for_cache(cache, key^)
    return get_key[K, A, E, SharedValue[A], R, _shared[A]](
        cache, recipe^, construction
    )


def get_observed[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E], var key: K, mut construction: PreparedMemory
) -> Effect[CacheLookup[A], SharedValue[E], R]:
    var recipe = LookupKey[K].for_cache(cache, key^)
    return get_key[K, A, E, CacheLookup[A], R, _observed[A]](
        cache, recipe^, construction
    )


struct TryGetOperation[
    K: Movable & Deinitable,
    Value: Movable & Deinitable,
    Error: Movable & Deinitable,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Optional[SharedValue[Self.Value]]
    comptime E = FailureReason[SharedValue[Self.Error]]
    var cache: Optional[Cache[Self.K, Self.Value, Self.Error]]
    var key: Optional[LookupKey[Self.K]]
    var resolved: Optional[EntryKey[Self.K]]
    var refusal: Optional[Self.E]
    var done: Bool
    var interrupted: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.Error]()

    def __init__(
        out self,
        var cache: Cache[Self.K, Self.Value, Self.Error],
        var key: LookupKey[Self.K],
    ):
        self.cache = cache^
        self.key = key^
        self.resolved = None
        self.refusal = None
        self.done = False
        self.interrupted = False

    def __init__(out self, *, var refused: Self.E):
        self.cache = None
        self.key = None
        self.resolved = None
        self.refusal = refused^
        self.done = False
        self.interrupted = False

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.interrupted = True

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.interrupted or context.interrupted():
            self.done = True
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        if self.refusal:
            self.done = True
            return Outcome[Self.A, Self.E].failure(self.refusal.take())
        ref cache = self.cache.value()
        var inner = cache._unsafe_inner._unsafe_mut_pointer()
        if (
            not self.resolved
            and self.key.value().is_pending()
            and cache.is_closed()
        ):
            self.done = True
            return Outcome[Self.A, Self.E].failure(cache.closed_error())
        try:
            if not self.resolved:
                self.resolved = self.key.value().resolve(cache)
        except error:
            self.done = True
            return Outcome[Self.A, Self.E].failure(cache.index_error(error))
        var entries: CacheIndex[Entry[Self.K, Self.Value, Self.Error]]
        var revision: CacheRevision
        try:
            cache.validate_key(self.resolved.value())
            revision, entries = cache.snapshot_index()
        except reason:
            self.done = True
            return Outcome[Self.A, Self.E].failure(reason^)
        var now = inner[].driver.now()
        var value: Optional[SharedValue[Self.Value]] = None
        try:
            for index in range(len(entries)):
                var cell = entries.get(index)._unsafe_mut_pointer()
                if inner[].config.equal(
                    cell[].key.value(), self.resolved.value().value()
                ):
                    with BlockingScopedLock(cell[].gate):
                        if (
                            not cell[].state.invalidated
                            and (
                                not cell[].state.expires
                                or now < cell[].state.expires.value()
                            )
                            and cell[].state.outcome
                            and cell[].state.outcome.value().is_success()
                        ):
                            ref outcome = cell[].state.outcome.value()
                            value = outcome._arm[
                                _Success[SharedValue[Self.Value]]
                            ].value.try_clone()
                    break
        except error:
            self.done = True
            return Outcome[Self.A, Self.E].failure(cache.index_error(error))
        var current: Bool
        with BlockingScopedLock(inner[].gate):
            current = inner[].state.revision.matches(revision)
        if not current:
            if context._wake:
                context._wake.value().notify()
                context._wake_armed = True
            return None
        self.done = True
        context._preserve_terminal_success = True
        return Outcome[Self.A, Self.E].success(value^)


def _try_factory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: _GetCapture[K, A, E], mut env: R, context: RunContext
) raises MemoryError -> TryGetOperation[K, A, E]:
    var cache: Cache[K, A, E]
    try:
        cache = capture.cache.retain()
    except reason:
        return TryGetOperation[K, A, E](refused=reason^)
    try:
        return TryGetOperation[K, A, E](cache^, capture.key.try_clone())
    except error:
        return TryGetOperation[K, A, E](
            refused=capture.cache.index_error(error)
        )


def try_get_key[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E],
    var key: LookupKey[K],
    mut construction: PreparedMemory,
) -> Effect[Optional[SharedValue[A]], SharedValue[E], R]:
    try:
        var capture = _GetCapture[K, A, E](
            CacheCapture[K, A, E].new(cache), key^
        )
        return Effect[
            Optional[SharedValue[A]], SharedValue[E], R
        ].pending_reason_unclassified[
            _GetCapture[K, A, E],
            TryGetOperation[K, A, E],
            _try_factory[K, A, E, R],
        ](
            capture^, construction
        )
    except error:
        return Effect[Optional[SharedValue[A]], SharedValue[E], R].refused(
            error^
        )


def try_get[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E], var key: K, mut construction: PreparedMemory
) -> Effect[Optional[SharedValue[A]], SharedValue[E], R]:
    var recipe = LookupKey[K].for_cache(cache, key^)
    return try_get_key[K, A, E, R](cache, recipe^, construction)


def get_prepared[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E],
    var key: CacheKey[K],
    mut construction: PreparedMemory,
) -> Effect[SharedValue[A], SharedValue[E], R]:
    var recipe = LookupKey[K].owned(key^.into_entry_key())
    return get_key[K, A, E, SharedValue[A], R, _shared[A]](
        cache, recipe^, construction
    )


def try_get_prepared[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, A, E],
    var key: CacheKey[K],
    mut construction: PreparedMemory,
) -> Effect[Optional[SharedValue[A]], SharedValue[E], R]:
    var recipe = LookupKey[K].owned(key^.into_entry_key())
    return try_get_key[K, A, E, R](cache, recipe^, construction)
