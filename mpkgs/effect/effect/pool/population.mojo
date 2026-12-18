"""Whole-call population admission over the existing native task provider."""
from std.atomic import Atomic
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, Exit, HasMemory
from ..core.outcome import (
    FailureReason,
    Defect,
    LibraryDefect,
    CleanupRecord,
)
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
    PhysicalPoolLease as PhysicalLease,
    _Gate,
    _record,
    _checked_add,
)
from ..memory.buffer import PreparedValues
from ..memory.cleanup import (
    PreparedCleanupReservation,
    PreparedCleanupAccumulator,
)
from ..runtime.poll import PendingOperation, RunContext
from .lifecycle import (
    _Entry,
    _Address,
    _Lifecycle,
    _PopulationTarget,
    _AdmittedDisposal,
)
from .resource import (
    Pool,
    _PoolState,
    _PopulationRegistry,
    _pool_memory_reason,
)


@fieldwise_init
struct _Job[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var identity: Int
    var next: Optional[SharedSlot[Self]]
    var result: Optional[Exit[NoneType, Self.E]]
    var cleanup: Optional[PreparedCleanupReservation[Self.E]]
    var publishing: Bool
    var committed: Atomic[Int64]
    var done: Atomic[Int64]
    var gate: BlockingSpinLock

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Intrusive links own this same audited node; recursion adds no borrow.
        require_owned_capture[Self.E]()


struct _Target[T: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var state: SharedSlot[_PoolState[Self.T, Self.E]]
    var resource: Optional[PhysicalLease[_Entry[Self.T, Self.E]]]
    var disposal: Optional[_AdmittedDisposal[Self.T, Self.E]]
    var job: SharedSlot[_Job[Self.E]]
    var value: Optional[Self.T]
    var accepted: Bool
    var retiring: Bool

    def __init__(
        out self,
        var state: SharedSlot[_PoolState[Self.T, Self.E]],
        var resource: PhysicalLease[_Entry[Self.T, Self.E]],
        var disposal: _AdmittedDisposal[Self.T, Self.E],
        var job: SharedSlot[_Job[Self.E]],
    ):
        self.state = state^
        self.resource = resource^
        self.disposal = disposal^
        self.job = job^
        self.value = None
        self.accepted = False
        self.retiring = False

    @staticmethod
    def _poll(
        address: _Address,
        mut result: Optional[Exit[Self.T, Self.E]],
        mut context: RunContext,
    ) -> Optional[Exit[NoneType, Self.E]]:
        var target = address.unsafe_bitcast[Self]()
        var state = target[].state._unsafe_mut_pointer()
        if not target[].accepted:
            if not result:
                return None
            var failure: Optional[FailureReason[Self.E]] = None
            try:
                target[].value = result.take().take()
            except reason:
                failure = reason^
            target[].accepted = True
            var now = target[].disposal.value().now()
            state[].lock.lock()
            state[].creating -= 1
            if target[].value:
                state[].populated += 1
                var keep = (
                    not state[].closing
                    and state[].populated + state[].creating <= state[].limit
                )
                if keep:
                    var resource = target[].resource.take()
                    var entry = Pointer[
                        _Entry[Self.T, Self.E], MutUnsafeUntrackedOrigin
                    ](unsafe_from_address=resource.address())
                    entry[].value = target[].value.take()
                    entry[].idle_since = now
                    # The entry retains the independently callable disposer.
                    entry[].independent_disposal = target[].disposal.take()
                    var index = resource._lease._unsafe_index
                    state[].idle_owners.value()._unsafe_at(index) = (
                        resource^.share()
                    )
                    state[].append_idle(index)
                else:
                    target[].retiring = True
            state[].lock.unlock()
            if failure:
                return Exit[NoneType, Self.E].failure(failure.take())
            if not target[].retiring:
                return Exit[NoneType, Self.E].success(None)
        if target[].retiring:
            var disposed = (
                target[].disposal.value().poll(target[].value, context)
            )
            if not disposed:
                return None
            target[].retiring = False
            state[].lock.lock()
            state[].populated -= 1
            state[].lock.unlock()
            return disposed^
        return Exit[NoneType, Self.E].success(None)

    def __deinit__(deinit self):
        _ = self.disposal^
        _ = self.resource^
        _ = self.value^
        _ = self.job^
        _ = self.state^


@fieldwise_init
struct _Registry[T: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var state: SharedSlot[_PoolState[Self.T, Self.E]]
    var lifecycle: Pointer[_Lifecycle[Self.T, Self.E], MutUnsafeUntrackedOrigin]
    var head: Optional[SharedSlot[_Job[Self.E]]]
    var tail: Optional[Pointer[_Job[Self.E], MutUnsafeUntrackedOrigin]]
    var count: Int
    var gate: BlockingSpinLock

    def append(mut self, var owner: SharedSlot[_Job[Self.E]]):
        # Caller owns this registry's gate; no callback or allocation here.
        var pointer = owner._unsafe_mut_pointer()
        if case .some(tail) = self.tail:
            tail[].next = owner^
        else:
            self.head = owner^
        self.tail = pointer
        self.count += 1

    @staticmethod
    def _poll(address: _Address, mut context: RunContext) -> Bool:
        var registry = address.unsafe_bitcast[Self]()
        var count: Int
        with BlockingScopedLock(registry[].gate):
            count = registry[].count
        for _ in range(count):
            var selected: Optional[SharedSlot[_Job[Self.E]]] = None
            with BlockingScopedLock(registry[].gate):
                if registry[].head:
                    selected = registry[].head.take()
                if selected:
                    var job = selected.value()._unsafe_mut_pointer()
                    if job[].next:
                        registry[].head = job[].next.take()
                    registry[].count -= 1
                    if registry[].count == 0:
                        registry[].tail = None
            if not selected:
                break
            var owner = selected.take()
            var job = owner._unsafe_mut_pointer()
            if job[].done.load() == 0:
                var ready = (
                    registry[]
                    .lifecycle[]
                    .poll_population(job[].identity, context)
                )
                if ready:
                    var result = ready.take()
                    # Normalize the complete worker outcome with its one selected
                    # quota, outside all application metadata gates.
                    if job[].cleanup and job[].cleanup.value().is_prepared():
                        var normalizer = (
                            job[].cleanup.take().into_accumulator(result^)
                        )
                        result = normalizer^.finish()
                    with BlockingScopedLock(job[].gate):
                        job[].result = result^
                        job[].done.store(1)
            var keep = job[].done.load() == 0
            if not keep:
                var state = registry[].state._unsafe_mut_pointer()
                state[].lock.lock()
                var closing = state[].closing
                state[].lock.unlock()
                var completion: Optional[Exit[NoneType, Self.E]] = None
                var admission: Optional[
                    PreparedCleanupReservation[Self.E]
                ] = None
                with BlockingScopedLock(job[].gate):
                    if job[].result:
                        if job[].result.value().is_success():
                            completion = job[].result.take()
                            if job[].cleanup:
                                admission = job[].cleanup.take()
                        elif closing:
                            job[].publishing = True
                            completion = job[].result.take()
                            if job[].cleanup:
                                admission = job[].cleanup.take()
                        else:
                            keep = True
                if completion:
                    var reason: Optional[FailureReason[Self.E]] = None
                    try:
                        _ = completion.take().take()
                    except error:
                        reason = error^
                    if reason:
                        var accepted = state[].try_append_shutdown_failure(
                            reason, admission
                        )
                        with BlockingScopedLock(job[].gate):
                            if not accepted:
                                job[].result = Exit[NoneType, Self.E].failure(
                                    reason.take()
                                )
                                job[].cleanup = admission^
                                keep = True
                            job[].publishing = False
                # Unused admission and any omitted application payload retire
                # here, after both Root and Job gates have been released.
            if keep:
                with BlockingScopedLock(registry[].gate):
                    registry[].append(owner^)
        with BlockingScopedLock(registry[].gate):
            return registry[].count == 0


@fieldwise_init
struct _Prepared[T: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var job: SharedSlot[_Job[Self.E]]
    var registry_owner: Optional[SharedSlot[_Job[Self.E]]]
    var observer: Optional[SharedSlot[_Job[Self.E]]]
    var prepared: Bool
    var committed: Bool


struct EnsureSizeOperation[
    T: Movable & Deinitable, DomainError: Movable & Deinitable
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Self.DomainError]
    comptime Job = _Job[Self.DomainError]
    comptime Registry = _Registry[Self.T, Self.DomainError]
    var pool: Optional[Pool[Self.T, Self.DomainError]]
    var target: Int
    var observations: Optional[PreparedValues[SharedSlot[Self.Job]]]
    var prepared: Optional[PreparedValues[_Prepared[Self.T, Self.DomainError]]]
    var retired: Optional[PreparedValues[SharedSlot[Self.Job]]]
    var registry: Optional[_PopulationRegistry[Self.DomainError]]
    var previous_registry: Optional[_PopulationRegistry[Self.DomainError]]
    var new_registry: Bool
    var context: Optional[RunContext]
    var call: Optional[Reservation[NoneType]]
    var cleanup: Optional[PreparedCleanupReservation[Self.DomainError]]
    var interrupted_cleanup: Optional[
        PreparedCleanupReservation[Self.DomainError]
    ]
    var failure: Optional[Self.E]
    var accumulated: Optional[
        PreparedCleanupAccumulator[NoneType, Self.DomainError]
    ]
    var phase: Int
    var index: Int
    var completed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.DomainError]()

    def __init__(
        out self,
        var pool: Optional[Pool[Self.T, Self.DomainError]],
        target: Int,
        var failure: Optional[Self.E] = None,
    ):
        self.pool = pool^
        self.target = target
        self.observations = None
        self.prepared = None
        self.retired = None
        self.registry = None
        self.previous_registry = None
        self.new_registry = False
        self.context = None
        self.call = None
        self.cleanup = None
        self.interrupted_cleanup = None
        self.failure = failure^
        self.accumulated = None
        self.phase = 0
        self.index = 0
        self.completed = False

    def rollback(mut self):
        if self.prepared and self.pool:
            var state = self.pool.value()._unsafe_state._unsafe_mut_pointer()
            for index in range(len(self.prepared.value())):
                ref row = self.prepared.value()._unsafe_at(index)
                if row.prepared and not row.committed:
                    state[].lifecycle.value()[].abort_population(
                        row.job.value().identity
                    )
                    row.prepared = False
        self.prepared = None
        self.observations = None
        self.retired = None
        self.registry = None
        self.context = None
        self.call = None

    def prepare(mut self, mut context: RunContext) raises Self.E -> Bool:
        var state = self.pool.value()._unsafe_state._unsafe_mut_pointer()
        if self.target < 0:
            raise state[].context_failure(MemoryError(MemoryError.InvalidRange))
        state[].lock.lock()
        if state[].closing:
            state[].lock.unlock()
            raise Self.E.defected(Defect.library(LibraryDefect.PoolClosed))
        if state[].population_polling:
            state[].lock.unlock()
            return False
        if self.target > state[].limit:
            var limit = state[].limit
            state[].lock.unlock()
            raise state[].context_failure(
                MemoryError(MemoryError.CapacityExceeded, self.target, limit)
            )
        var needed = max(0, self.target - state[].populated - state[].creating)
        if needed == 0 and (state[].on_error or not state[].lifecycle):
            var empty = not Bool(state[].population)
            if case .some(owner) = state[].population:
                var registry = owner.owner._unsafe_data().unsafe_bitcast[
                    Self.Registry
                ]()
                with BlockingScopedLock(registry[].gate):
                    empty = registry[].count == 0
            if empty:
                state[].lock.unlock()
                self.phase = 2
                self.completed = True
                return True
        var controls: PreparedMemory
        var calls: PreparedMemory
        var rows: PreparedMemory
        var jobs: PreparedMemory
        var existing = 0
        try:
            controls = state[].controls.value().try_clone()
            calls = controls.try_clone()
            rows = state[].controls.value().try_clone()
            jobs = state[].controls.value().try_clone()
            if case .some(memory) = state[].population_calls_memory:
                calls = memory.try_clone()
            if case .some(memory) = state[].population_rows_memory:
                rows = memory.try_clone()
            if case .some(memory) = state[].population_controls_memory:
                jobs = memory.try_clone()
            if state[].population:
                self.registry = state[].population.value().try_clone()
                var registry = (
                    self.registry.value()
                    .owner._unsafe_data()
                    .unsafe_bitcast[Self.Registry]()
                )
                with BlockingScopedLock(registry[].gate):
                    existing = registry[].count
        except error:
            state[].lock.unlock()
            raise state[].context_failure(error)
        var lifecycle = state[].lifecycle
        state[].lock.unlock()
        if self.target < 0:
            raise state[].context_failure(MemoryError(MemoryError.InvalidRange))
        try:
            if needed > Int.max - existing:
                raise MemoryError(MemoryError.ArithmeticOverflow)
            self.call = calls.reserve[NoneType]()
            self.observations = PreparedValues[SharedSlot[Self.Job]](
                rows, existing + needed
            )
            self.prepared = PreparedValues[_Prepared[Self.T, Self.DomainError]](
                rows, needed
            )
            self.retired = PreparedValues[SharedSlot[Self.Job]](
                rows, existing + needed
            )
            self.cleanup = state[].reserve_cleanup()
            self.interrupted_cleanup = state[].reserve_cleanup()
            var independent = context._cleanup_context()
            independent.mask_depth = 0
            independent._wake = None
            self.context = independent^
            if not self.registry:
                var selected = controls.reserve[Self.Registry]()
                var registry = selected^.initialize(
                    Self.Registry(
                        self.pool.value()._unsafe_state.try_clone(),
                        lifecycle.value(),
                        None,
                        None,
                        0,
                        BlockingSpinLock(),
                    )
                )
                self.registry = _PopulationRegistry[Self.DomainError](
                    registry^._unsafe_erase().share(), Self.Registry._poll, None
                )
                self.new_registry = True
        except error:
            raise state[].context_failure(error)
        for _ in range(needed):
            var resource: PhysicalLease[_Entry[Self.T, Self.DomainError]]
            state[].lock.lock()
            try:
                var selected = -1
                if not state[].dynamic_resources:
                    var header = state[]._unsafe_inventory_header()
                    var gate = _Gate(header)
                    for index in range(header[].capacity):
                        if _record(header, index)[].owners == 0:
                            selected = index
                            break
                    _ = gate^
                    if selected < 0:
                        raise MemoryError(MemoryError.NoSlot)
                resource = state[]._checkout_new(selected)
            except error:
                state[].lock.unlock()
                raise state[].context_failure(error)
            state[].lock.unlock()
            var disposer = lifecycle.value()[].admit_independent_disposal(
                context
            )
            var disposal = disposer^.take()
            var owner: SharedSlot[Self.Job]
            var target: _PopulationTarget[Self.T, Self.DomainError]
            var row: _Prepared[Self.T, Self.DomainError]
            try:
                var slot = jobs.reserve[Self.Job]()
                var cleanup = state[].reserve_cleanup()
                owner = (
                    slot
                    ^.initialize(
                        Self.Job(
                            0,
                            None,
                            None,
                            cleanup^,
                            False,
                            Atomic(Int64(0)),
                            Atomic(Int64(0)),
                            BlockingSpinLock(),
                        )
                    ).share()
                )
                owner._unsafe_mut_pointer()[].identity = Int(
                    owner._unsafe_mut_pointer()
                )
                var target_slot = controls.reserve[
                    _Target[Self.T, Self.DomainError]
                ]()
                var capture = target_slot^.initialize(
                    _Target[Self.T, Self.DomainError](
                        self.pool.value()._unsafe_state.try_clone(),
                        resource^,
                        disposal^,
                        owner.try_clone(),
                    )
                )
                target = _PopulationTarget[Self.T, Self.DomainError](
                    capture^._unsafe_erase(),
                    _Target[Self.T, Self.DomainError]._poll,
                )
                row = _Prepared[Self.T, Self.DomainError](
                    owner^, None, None, False, False
                )
                row.registry_owner = row.job.try_clone()
                row.observer = row.job.try_clone()
            except error:
                raise state[].context_failure(error)
            var prepared = lifecycle.value()[].prepare_population(
                row.job.value().identity, target^, self.context.value()
            )
            _ = prepared^.take()
            row.prepared = True
            self.prepared.value()._unsafe_append_reserved(row^)
        self.phase = 1
        return True

    def commit(mut self, mut context: RunContext) raises Self.E -> Bool:
        var state = self.pool.value()._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        if state[].closing or context.interrupted():
            var closed = state[].closing
            state[].lock.unlock()
            if closed:
                raise Self.E.defected(Defect.library(LibraryDefect.PoolClosed))
            raise Self.E.interrupted()
        if state[].population_polling:
            state[].lock.unlock()
            return False
        if self.target > state[].limit:
            var limit = state[].limit
            state[].lock.unlock()
            raise state[].context_failure(
                MemoryError(MemoryError.CapacityExceeded, self.target, limit)
            )
        var needed = max(
            0,
            self.target - state[].populated - state[].creating,
        )
        var registry = (
            self.registry.value()
            .owner._unsafe_data()
            .unsafe_bitcast[Self.Registry]()
        )
        if state[].population:
            if (
                state[].population.value().owner._unsafe_data()
                != self.registry.value().owner._unsafe_data()
            ):
                # A completed registry can be replaced while service preflight runs.
                self.previous_registry = self.registry.take()
                try:
                    self.registry = state[].population.value().try_clone()
                except error:
                    state[].lock.unlock()
                    raise state[].context_failure(error)
                registry = (
                    self.registry.value()
                    .owner._unsafe_data()
                    .unsafe_bitcast[Self.Registry]()
                )
        var reg_marker = 0
        var reg_key = Int(Pointer(to=reg_marker)) | 1
        registry[].gate.lock(reg_key)
        var registered = registry[].count
        var available = self.observations.value().capacity()
        var requested: Int
        try:
            requested = _checked_add(registered, needed)
        except error:
            _ = registry[].gate.unlock(reg_key)
            state[].lock.unlock()
            raise state[].context_failure(error)
        if needed > len(self.prepared.value()):
            var held = len(self.prepared.value())
            _ = registry[].gate.unlock(reg_key)
            state[].lock.unlock()
            raise state[].context_failure(
                MemoryError(MemoryError.NoSlot, needed, held)
            )
        if requested > available:
            _ = registry[].gate.unlock(reg_key)
            state[].lock.unlock()
            raise state[].context_failure(
                MemoryError(MemoryError.NoSlot, requested, available)
            )
        try:
            var cursor: Optional[Pointer[Self.Job, MutUnsafeUntrackedOrigin]] = None
            if case .some(owner) = registry[].head:
                self.observations.value()._unsafe_append_reserved(
                    owner.try_clone()
                )
                cursor = owner._unsafe_mut_pointer()
            while case .some(pointer) = cursor:
                if case .some(owner) = pointer[].next:
                    self.observations.value()._unsafe_append_reserved(
                        owner.try_clone()
                    )
                    cursor = owner._unsafe_mut_pointer()
                else:
                    cursor = None
            # Existing and new observation owners are all accepted before any
            # counter/registry mutation or native submission.
            for index in range(needed):
                ref row = self.prepared.value()._unsafe_at(index)
                self.observations.value()._unsafe_append_reserved(
                    row.observer.take()
                )
            if not state[].population:
                state[].population = self.registry.value().try_clone()
        except error:
            _ = registry[].gate.unlock(reg_key)
            state[].lock.unlock()
            raise state[].context_failure(error)
        state[].creating += needed
        for index in range(needed):
            ref row = self.prepared.value()._unsafe_at(index)
            row.job._unsafe_mut_pointer()[].committed.store(1)
            row.committed = True
            registry[].append(row.registry_owner.take())
        _ = registry[].gate.unlock(reg_key)
        state[].lock.unlock()
        self.phase = 2
        # Refunded prefix surplus and all dispatch callbacks run outside gates.
        for index in range(len(self.prepared.value())):
            ref row = self.prepared.value()._unsafe_at(index)
            if row.committed:
                var dispatched = (
                    state[]
                    .lifecycle.value()[]
                    .commit_population(
                        row.job.value().identity, self.context.value()
                    )
                )
                try:
                    _ = dispatched^.take()
                except reason:
                    state[].lifecycle.value()[].reject_population(
                        row.job.value().identity, reason^
                    )
            elif row.prepared:
                state[].lifecycle.value()[].abort_population(
                    row.job.value().identity
                )
                row.prepared = False
        self.phase = 2
        return True

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.DomainError]]:
        if self.completed:
            return None
        if self.failure:
            self.completed = True
            return Exit[NoneType, Self.DomainError].failure(self.failure.take())
        try:
            if self.phase == 0 and not self.prepare(context):
                return None
            if self.completed:
                return Exit[NoneType, Self.DomainError].success(None)
            if self.phase == 1 and not self.commit(context):
                return None
        except reason:
            self.rollback()
            self.completed = True
            return Exit[NoneType, Self.DomainError].failure(reason^)
        var state = self.pool.value()._unsafe_state._unsafe_mut_pointer()
        _ = state[].poll_population(context)
        while len(self.observations.value()):
            if context.interrupted():
                self.completed = True
                if self.accumulated:
                    return self.finish_primary(Self.E.interrupted())
                return Exit[NoneType, Self.DomainError].failure(
                    Self.E.interrupted()
                )
            ref owner = self.observations.value()._unsafe_at(0)
            var job = owner._unsafe_mut_pointer()
            if job[].done.load() == 0:
                return None
            var ready: Optional[Exit[NoneType, Self.DomainError]] = None
            var spare: Optional[
                PreparedCleanupReservation[Self.DomainError]
            ] = None
            with BlockingScopedLock(job[].gate):
                if job[].publishing:
                    return None
                if job[].result:
                    ready = job[].result.take()
                    if ready.value().is_failure() and job[].cleanup:
                        spare = job[].cleanup.take()
            if ready and ready.value().is_failure():
                if self.accumulated:
                    var fallback: Optional[
                        Reservation[CleanupRecord[Self.DomainError]]
                    ] = None
                    if spare and not spare.value().is_prepared():
                        var arm = spare.take()._take_arm()
                        fallback = (
                            arm
                            ^.unwrap[
                                Reservation[CleanupRecord[Self.DomainError]]
                            ]()
                        )
                    var returned = self.accumulated.value().append_outcome(
                        ready.take(), fallback^
                    )
                    if returned:
                        # An ordinary append without its preheld head leaves
                        # the complete source unchanged; never discard it.
                        with BlockingScopedLock(job[].gate):
                            job[].result = Exit[
                                NoneType, Self.DomainError
                            ].failure(returned.take())
                        return None
                else:
                    self.accumulated = self.cleanup.take().into_accumulator(
                        ready.take()
                    )
            var observed = self.observations.value().pop_front()
            self.retired.value()._unsafe_append_reserved(observed.take())
            self.index += 1
        self.completed = True
        if self.accumulated:
            return self.accumulated.take().finish()
        return Exit[NoneType, Self.DomainError].success(None)

    def request_interrupt(mut self):
        pass  # Only this observer is interrupted; accepted population is owned.

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def finish_primary(
        mut self, var primary: Self.E
    ) -> Exit[NoneType, Self.DomainError]:
        var body = Exit[NoneType, Self.DomainError].failure(primary^)
        if self.accumulated:
            return self.interrupted_cleanup.take().append_reserved_outcome(
                body^, self.accumulated.take().finish()
            )
        return body^

    def settle_driver_loss(mut self) -> Self.E:
        if self.phase < 2:
            self.rollback()
        if not self.accumulated:
            return self.driver_lost()
        var result = self.finish_primary(self.driver_lost())
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()

    def __deinit__(deinit self):
        if self.phase < 2:
            self.rollback()
        _ = self.observations^
        _ = self.prepared^
        _ = self.retired^
        _ = self.registry^
        _ = self.previous_registry^
        _ = self.context^
        _ = self.pool^


@fieldwise_init
struct _Capture[T: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var pool: Pool[Self.T, Self.E]
    var target: Int


def _make[
    T: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Capture[T, E], mut env: R) -> EnsureSizeOperation[T, E]:
    try:
        return EnsureSizeOperation[T, E](
            capture.pool.try_clone(), capture.target
        )
    except error:
        return EnsureSizeOperation[T, E](
            None, capture.target, _pool_memory_reason[E](error)
        )


def ensure_size[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](pool: Pool[T, E], target: Int, mut construction: PreparedMemory) -> Effect[
    NoneType, E, R
]:
    try:
        return Effect[NoneType, E, R].pending_reason[
            _Capture[T, E], EnsureSizeOperation[T, E], _make[T, E, R], on_memory
        ](_Capture[T, E](pool.try_clone(), target), construction)
    except error:
        return Effect[NoneType, E, R].refused(error^, on_memory)
