"""Runtime-length ordered traversal using admitted canonical MAX child fibers."""
from std.utils.lock import BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, EffectConstruction, Exit
from ...core.outcome import (
    FailureReason,
    PrimaryOutcome,
    CleanupCustody,
    Finalization,
    Defect,
    LibraryDefect,
    Refusal,
    CleanupRecord,
)
from ...memory.buffer import PreparedValues
from ...memory.storage import (
    MemoryError,
    PreparedMemory,
    SharedSlot,
    Reservation,
)
from ...scope.execution import PreparedScopedExecution
from ...scope.owner import ScopeOwner, retain_cleanup_failure
from ...scope.shared import SharedScope
from ...scope.scoped import scoped_with_storage
from ..poll import PendingOperation, RunContext
from ..parallel import PositiveWidth
from .source import TraversalSource
from .launch import _LaunchAdmission, _TraversalOrder, _CompletionStamp


def _refusal[E: Movable & Deinitable](error: MemoryError) -> FailureReason[E]:
    return FailureReason[E].refused(
        Refusal(error.requested, error.available, 0, error.code)
    )


@fieldwise_init
struct _Capture[S: TraversalSource](Movable, UnsafeAuditedCapture):
    var source: SharedSlot[Self.S]
    var scope: SharedScope[Self.S.E]
    var construction: EffectConstruction[Self.S.E, Self.S.R]
    var width: PositiveWidth

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.A]()
        require_owned_capture[Self.S.E]()
        require_owned_capture[Self.S.R]()
        require_owned_capture[Self.S.Ticket]()


@fieldwise_init
struct _Slot[
    S: TraversalSource, project: def(S.R) thin raises MemoryError -> S.R
](Movable, UnsafeAuditedCapture):
    comptime Admission = _LaunchAdmission[Self.S, Self.project]
    var admission: Optional[Self.Admission]
    var fiber: Optional[Self.Admission.Fiber]
    var ready: Optional[Exit[Optional[Self.S.A], Self.S.E]]
    var stamp: SharedSlot[_CompletionStamp]
    var index: Int
    var framework_failed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.A]()
        require_owned_capture[Self.S.E]()
        require_owned_capture[Self.S.R]()
        require_owned_capture[Self.Admission]()
        require_owned_capture[Self.Admission.Fiber]()


struct _Traversal[
    S: TraversalSource, project: def(S.R) thin raises MemoryError -> S.R
](PendingOperation, UnsafeAuditedCapture):
    comptime A = PreparedValues[Self.S.A]
    comptime E = FailureReason[Self.S.E]
    comptime Slot = _Slot[Self.S, Self.project]
    var source: SharedSlot[Self.S]
    var scope: SharedScope[Self.S.E]
    var construction: EffectConstruction[Self.S.E, Self.S.R]
    var memory: PreparedMemory
    var environment: Pointer[Self.S.R, MutUnsafeUntrackedOrigin]
    var order: Optional[SharedSlot[_TraversalOrder]]
    var slots: PreparedValues[Self.Slot]
    var values: PreparedValues[Optional[Self.S.A]]
    var output: PreparedValues[Self.S.A]
    var primary: Optional[Self.E]
    var deferred: Optional[Self.E]
    var deferred_framework: Bool
    var cleanup_records: PreparedValues[Reservation[CleanupRecord[Self.S.E]]]
    var cleanups: CleanupCustody[Self.S.E]
    var deferred_cleanups: CleanupCustody[Self.S.E]
    var count: Int
    var next_index: Int
    var started: Bool
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The graph retains the exact R behind environment through retirement.
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.A]()
        require_owned_capture[Self.S.E]()
        require_owned_capture[Self.S.R]()
        require_owned_capture[Self.S.Ticket]()
        require_owned_capture[Self.Slot]()

    def __init__(
        out self,
        var source: SharedSlot[Self.S],
        var scope: SharedScope[Self.S.E],
        var construction: EffectConstruction[Self.S.E, Self.S.R],
        var memory: PreparedMemory,
        environment: Pointer[Self.S.R, MutUnsafeUntrackedOrigin],
        count: Int,
    ):
        self.source = source^
        self.scope = scope^
        self.construction = construction^
        self.memory = memory^
        self.environment = environment
        self.order = None
        self.slots = PreparedValues[Self.Slot]()
        self.values = PreparedValues[Optional[Self.S.A]]()
        self.output = PreparedValues[Self.S.A]()
        self.primary = None
        self.deferred = None
        self.deferred_framework = False
        self.cleanup_records = PreparedValues[
            Reservation[CleanupRecord[Self.S.E]]
        ]()
        self.cleanups = CleanupCustody[Self.S.E]()
        self.deferred_cleanups = CleanupCustody[Self.S.E]()
        self.count = count
        self.next_index = 0
        self.started = False
        self.done = False

    @staticmethod
    def make(
        capture: _Capture[Self.S], mut env: Self.S.R, context: RunContext
    ) raises MemoryError -> Self:
        var count = capture.source.value().count()
        if count < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var result = Self(
            capture.source.try_clone(),
            capture.scope.try_clone(),
            capture.construction.try_clone(),
            context.work_memory(env.memory()).try_clone(),
            Pointer[Self.S.R, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=env))
            ),
            count,
        )
        if count == 0:
            return result^
        var workers = min(count, capture.width.value())
        result.values = PreparedValues[Optional[Self.S.A]](result.memory, count)
        result.output = PreparedValues[Self.S.A](result.memory, count)
        result.slots = PreparedValues[Self.Slot](result.memory, workers)
        # At first stop: at most one native/report and one registration
        # retirement failure per active slot, plus admission and owner loss.
        if workers > (Int.max - 2) // 2:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        var events = 2 * workers + 2
        result.cleanup_records = PreparedValues[
            Reservation[CleanupRecord[Self.S.E]]
        ](result.memory, events)
        for _ in range(events):
            result.cleanup_records._unsafe_append_reserved(
                context.cleanup_memory(env.memory()).reserve[
                    CleanupRecord[Self.S.E]
                ]()
            )
        result.order = (
            result.memory.reserve[_TraversalOrder]()
            .initialize(_TraversalOrder())
            .share()
        )
        for _ in range(count):
            result.values._unsafe_append_reserved(None)
        for _ in range(workers):
            var stamp = (
                result.memory.reserve[_CompletionStamp]()
                .initialize(_CompletionStamp())
                .share()
            )
            result.slots._unsafe_append_reserved(
                Self.Slot(None, None, None, stamp^, 0, False)
            )
        return result^

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def _accept_failure(
        mut self, var reason: Self.E, include_primary: Bool = False
    ):
        if not self.primary:
            self.primary = reason^
        elif include_primary:
            var reserved = self.cleanup_records.pop()
            retain_cleanup_failure(self.cleanups, reason^, reserved.take())
        else:
            # Later ordinary primaries are discarded; cleanup tails remain.
            try:
                _ = reason^.into_primary()
            except compound:
                var discarded, cleanups = compound^._take_parts()
                _ = discarded^
                self.cleanups.append_custody(cleanups^)

    def _record_failure(mut self, var reason: Self.E, framework: Bool = True):
        var earlier_child = False
        if self.order:
            var pointer = self.order.value()._unsafe_mut_pointer()
            with BlockingScopedLock(pointer[].gate):
                earlier_child = pointer[].stopped.load() != 0
                pointer[].stopped.store(1)
        if not self.primary and earlier_child and self._active():
            if not self.deferred:
                self.deferred = reason^
                self.deferred_framework = framework
            elif framework:
                var reserved = self.cleanup_records.pop()
                retain_cleanup_failure(
                    self.deferred_cleanups, reason^, reserved.take()
                )
            else:
                try:
                    _ = reason^.into_primary()
                except compound:
                    var discarded, cleanups = compound^._take_parts()
                    _ = discarded^
                    self.deferred_cleanups.append_custody(cleanups^)
            return
        self._accept_failure(reason^, framework)

    def request_interrupt(mut self):
        if not self.primary and not self.deferred:
            self._record_failure(self.cancelled(), False)
        if self.order:
            var pointer = self.order.value()._unsafe_mut_pointer()
            with BlockingScopedLock(pointer[].gate):
                pointer[].stopped.store(1)
        for index in range(len(self.slots)):
            ref slot = self.slots._unsafe_at(index)
            # Unstarted admissions may already own a native lane. Release them
            # before joining accepted children whose cleanup can need that lane.
            slot.admission = None
            if case .some(ref fiber) = slot.fiber:
                fiber.request_interrupt()

    def _prepare(mut self, index: Int, mut context: RunContext) raises Self.E:
        ref slot = self.slots._unsafe_at(index)
        slot.stamp._unsafe_mut_pointer()[].ordinal.store(-1)
        slot.framework_failed = False
        slot.admission = Self.Slot.Admission.prepare(
            self.environment[],
            self.scope,
            context,
            self.construction,
            self.memory,
            self.source,
            self.order.value(),
            slot.stamp,
        )

    def _start(mut self, index: Int) raises Self.E:
        if (
            Bool(self.primary)
            or Bool(self.deferred)
            or self.next_index == self.count
        ):
            return
        ref slot = self.slots._unsafe_at(index)
        if not slot.admission.value().try_claim():
            return
        var order = self.order.value()._unsafe_mut_pointer()
        # Claim only the index under the publication gate. An input iterator
        # may execute application code while reserving its owned ticket.
        with BlockingScopedLock(order[].gate):
            if order[].stopped.load() != 0:
                return
            slot.index = self.next_index
            self.next_index += 1
        var ticket: Optional[Self.S.Ticket]
        try:
            ticket = self.source.value().reserve(slot.index)
        except error:
            raise _refusal[Self.S.E](error)
        if not ticket:
            raise Self.E.defected(
                Defect.library(LibraryDefect.ParallelResultMissing)
            )
        slot.fiber = slot.admission.take().start(
            self.environment[], ticket.take(), slot.index
        )

    def _poll_children(mut self, mut context: RunContext):
        for index in range(len(self.slots)):
            ref slot = self.slots._unsafe_at(index)
            if slot.fiber and not slot.ready:
                try:
                    slot.ready = slot.fiber.value().poll(context)
                except error:
                    slot.framework_failed = True
                    slot.ready = Exit[Optional[Self.S.A], Self.S.E].failure(
                        self.driver_lost()
                    )
                if slot.ready and slot.stamp.value().ordinal.load() < 0:
                    slot.framework_failed = True
                    var order = self.order.value()._unsafe_mut_pointer()
                    with BlockingScopedLock(order[].gate):
                        if slot.stamp.value().ordinal.load() < 0:
                            slot.stamp._unsafe_mut_pointer()[].ordinal.store(
                                order[].next.fetch_add(1)
                            )

    def _record_ready(mut self):
        while True:
            var selected = -1
            var ordinal = Int64.max
            for index in range(len(self.slots)):
                ref slot = self.slots._unsafe_at(index)
                if slot.fiber:
                    var completed = slot.stamp.value().ordinal.load()
                    if completed >= 0 and completed < ordinal:
                        selected = index
                        ordinal = completed
            if selected < 0:
                return
            ref slot = self.slots._unsafe_at(selected)
            # A stamped completion may still be publishing its native result.
            # Keep later cleanup reports behind that earlier known ordinal.
            if not slot.ready:
                return
            var result = slot.ready.take()
            var framework = (
                slot.framework_failed
                or Self.Slot.Admission.receipt_failed(slot.fiber.value())
            )
            var retired = False
            var retirement_error: Optional[MemoryError] = None
            try:
                var facade = ScopeOwner[Self.S.E]._unsafe_metadata_facade(
                    self.scope._state
                )
                retired = facade._retire_owned_child(slot.fiber.value())
            except error:
                retirement_error = error^
            slot.fiber = None
            try:
                var value = result^.take()
                if not value:
                    self._accept_failure(
                        Self.E.defected(
                            Defect.library(LibraryDefect.ParallelResultMissing)
                        ),
                        True,
                    )
                else:
                    self.values._unsafe_at(slot.index) = value.take()
            except reason:
                self._accept_failure(reason^, framework)
            if Bool(self.primary) and Bool(self.deferred):
                self._accept_failure(
                    self.deferred.take(), self.deferred_framework
                )
                self.cleanups.append_custody(self.deferred_cleanups^)
                self.deferred_cleanups = CleanupCustody[Self.S.E]()
            if retirement_error:
                self._record_failure(
                    _refusal[Self.S.E](retirement_error.take())
                )
            elif not retired:
                # Closing scope owns the record; no replacement may register.
                self._record_failure(self.cancelled(), False)

    def _active(self) -> Bool:
        for index in range(len(self.slots)):
            if self.slots._unsafe_at(index).fiber:
                return True
        return False

    def _finish(mut self) -> Exit[Self.A, Self.S.E]:
        if self.deferred:
            self._accept_failure(self.deferred.take(), self.deferred_framework)
            self.cleanups.append_custody(self.deferred_cleanups^)
            self.deferred_cleanups = CleanupCustody[Self.S.E]()
        self.done = True
        var later = self.cleanups^
        self.cleanups = CleanupCustody[Self.S.E]()
        if self.primary:
            var reason = self.primary.take()
            self.values = PreparedValues[Optional[Self.S.A]]()
            if later.count() != 0:
                var primary: PrimaryOutcome[Self.S.E]
                try:
                    primary = reason^.into_primary()
                except compound:
                    var earlier, cleanups = compound^._take_parts()
                    cleanups.append_custody(later^)
                    return Exit[Self.A, Self.S.E].failure(
                        Self.E.finalization_failed(
                            Finalization(
                                primary=earlier^, transferred_cleanups=cleanups^
                            )
                        )
                    )
                return Exit[Self.A, Self.S.E].failure(
                    Self.E.finalization_failed(
                        Finalization(
                            primary=primary^, transferred_cleanups=later^
                        )
                    )
                )
            return Exit[Self.A, Self.S.E].failure(reason^)
        for index in range(self.count):
            if not self.values._unsafe_at(index):
                return Exit[Self.A, Self.S.E].failure(
                    Self.E.defected(
                        Defect.library(LibraryDefect.ParallelResultMissing)
                    )
                )
            self.output._unsafe_append_reserved(
                self.values._unsafe_at(index).take()
            )
        var output = self.output^
        self.output = PreparedValues[Self.S.A]()
        return Exit[Self.A, Self.S.E].success(output^)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.S.E]]:
        if self.done:
            return None
        if not self.started and context.interrupted():
            self._record_failure(self.cancelled(), False)
        if not self.started and (Bool(self.primary) or Bool(self.deferred)):
            return self._finish()
        if self.count == 0:
            return self._finish()
        if not self.started:
            self.started = True
            try:
                # Every initial worker admits native/scope/result metadata
                # before the first queue reservation or business callback.
                for index in range(len(self.slots)):
                    self._prepare(index, context)
                for index in range(len(self.slots)):
                    self._start(index)
            except reason:
                self._record_failure(reason^)
        if context.interrupted() and not self.primary:
            self._record_failure(self.cancelled(), False)
        if Bool(self.primary) or Bool(self.deferred):
            self.request_interrupt()
        self._poll_children(context)
        self._record_ready()
        if Bool(self.primary) or Bool(self.deferred):
            self.request_interrupt()
        if not self.primary and self.order.value().value().stopped.load() == 0:
            for index in range(len(self.slots)):
                if (
                    not self.slots._unsafe_at(index).fiber
                    and self.next_index < self.count
                ):
                    try:
                        if not self.slots._unsafe_at(index).admission:
                            self._prepare(index, context)
                        self._start(index)
                    except reason:
                        self._record_failure(reason^)
                        self.request_interrupt()
                        break
        if not self._active() and (
            Bool(self.primary)
            or Bool(self.deferred)
            or self.next_index == self.count
        ):
            return self._finish()
        return None

    def settle_driver_loss(mut self) -> Self.E:
        if self.done:
            return self.driver_lost()
        if not self.started:
            # No child has been admitted or submitted. In particular, an empty
            # run owns no later-failure carriers and needs no cleanup ledger.
            self.done = True
            if self.primary:
                return self.primary.take()
            if self.deferred:
                return self.deferred.take()
            return self.driver_lost()
        # Observe already published terminal failures before selecting loss.
        if self.started:
            var context = RunContext()
            self._poll_children(context)
            self._record_ready()
        self._record_failure(self.driver_lost())
        self.request_interrupt()
        for index in range(len(self.slots)):
            ref slot = self.slots._unsafe_at(index)
            if slot.fiber and not slot.ready:
                try:
                    slot.ready = slot.fiber.value().interrupt_and_join()
                except error:
                    slot.framework_failed = True
                    slot.ready = Exit[Optional[Self.S.A], Self.S.E].failure(
                        self.driver_lost()
                    )
                if slot.stamp.value().ordinal.load() < 0:
                    slot.framework_failed = True
                    var order = self.order.value()._unsafe_mut_pointer()
                    with BlockingScopedLock(order[].gate):
                        if slot.stamp.value().ordinal.load() < 0:
                            slot.stamp._unsafe_mut_pointer()[].ordinal.store(
                                order[].next.fetch_add(1)
                            )
        self._record_ready()
        var result = self._finish()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if self.started and not self.done:
            _ = self.settle_driver_loss()


@fieldwise_init
struct _Recipe[S: TraversalSource](Movable):
    var source: SharedSlot[Self.S]
    var construction: EffectConstruction[Self.S.E, Self.S.R]
    var width: PositiveWidth


def _open[
    S: TraversalSource, project: def(S.R) thin raises MemoryError -> S.R
](
    recipe: _Recipe[S],
    scope: SharedScope[S.E],
    mut env: S.R,
) raises FailureReason[S.E] -> Effect[PreparedValues[S.A], S.E, S.R]:
    comptime Op = _Traversal[S, project]
    try:
        var capture = _Capture[S](
            recipe.source.try_clone(),
            scope.try_clone(),
            recipe.construction.try_clone(),
            recipe.width,
        )
        return Effect[
            PreparedValues[S.A], S.E, S.R
        ].pending_reason_with_storage[_Capture[S], Op, Op.make](
            recipe.construction, capture^
        )
    except error:
        return Effect[PreparedValues[S.A], S.E, S.R].construction_refused(
            recipe.construction, error^
        )


def concurrent[
    S: TraversalSource, project: def(S.R) thin raises MemoryError -> S.R
](
    construction: EffectConstruction[S.E, S.R],
    execution: PreparedScopedExecution[S.E],
    width: PositiveWidth,
    var source: S,
) -> Effect[PreparedValues[S.A], S.E, S.R]:
    """Cold bounded traversal; results follow source order without payload copies.
    """
    require_owned_capture[S]()
    require_owned_capture[S.A]()
    require_owned_capture[S.E]()
    require_owned_capture[S.R]()
    require_owned_capture[S.Ticket]()
    try:
        var owner = (
            construction.memory().reserve[S]().initialize(source^).share()
        )
        var recipe = _Recipe[S](owner^, construction.try_clone(), width)
        return scoped_with_storage[
            _Recipe[S], PreparedValues[S.A], S.E, S.R, _open[S, project]
        ](construction, recipe^, 0, execution.try_clone())
    except error:
        return Effect[PreparedValues[S.A], S.E, S.R].construction_refused(
            construction, error^
        )
