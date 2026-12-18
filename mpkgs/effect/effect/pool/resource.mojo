"""Scoped prepared-resource pooling over the existing physical SlotPool.

Pool[T,E] is the resource facade. Preparing values is separate from its lazy
Effect operations. The lazy lifecycle owns creation, validation, disposal and
FIFO acquisition/idle links in R-funded controls. Every lease publication first
admits scope cleanup and shared ownership before business work begins.
"""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from std.utils import Variant
from ..core.lock import OwnedSpinLock
from ..memory.storage import (
    MemoryError,
    Reservation,
    PreparedMemory,
    Region,
    SlotPool,
    SharedSlot,
    SharedErasedLease,
    SlotLease,
    WeakSlot,
    PhysicalPoolLease as PhysicalLease,
    _Gate,
    _record,
    _data,
    _HeaderPointer,
)
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
    PrimaryOutcome,
    CleanupRecord,
    CleanupCustody,
    ReadyCleanup,
    Finalization,
)
from ..memory.cleanup import (
    PreparedCleanupReservation,
    PreparedCleanupConfig,
    PreparedCleanupAccumulator,
)
from ..memory.buffer import PreparedValues
from ..concurrent.semaphore import SemaphoreError
from ..memory.admission import BoundedExit, BoundedFailureReason
from ..runtime.poll import PendingOperation, RunContext
from ..core.computation import Effect, HasMemory
from ..scope.owner import HasScope
from ..time.schedule import Duration
from .lifecycle import _Lifecycle, _Entry, _prepare_lifecycle
from ..runtime.service_driver import _ServiceDriver


def _retain_disposal_failure[
    E: Movable & Deinitable
](
    mut custody: CleanupCustody[E],
    var reason: FailureReason[E],
    mut reservation: Optional[PreparedCleanupReservation[E]],
):
    var admitted = reservation.take()
    admitted^.append(custody, reason^)


struct PoolCapacity(ImplicitlyCopyable, Movable):
    """Logical resource bound; unbounded still obeys actual R allocation refusal.
    """

    var bound: Optional[Int]

    def __init__(out self, *, bound: Optional[Int] = None):
        self.bound = bound

    @staticmethod
    def bounded(size: Int) raises MemoryError -> Self:
        if size <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        return Self(bound=size)

    @staticmethod
    def unbounded() -> Self:
        return Self()


struct PoolEndStatus(ImplicitlyCopyable, Movable):
    """Settlement of the prepared resource ownership, with nonraising destruction.
    """

    var code: Int
    comptime Clean = 0
    comptime Failed = 1
    comptime Pending = 2

    def __init__(out self, code: Int = 0):
        self.code = code

    def is_clean(self) -> Bool:
        return self.code == Self.Clean

    def is_pending(self) -> Bool:
        return self.code == Self.Pending


@fieldwise_init
struct _PopulationRegistry[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Paired metadata-only population custody, independently shared by observers.
    """

    var owner: SharedErasedLease
    var poll_fn: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], mut RunContext
    ) thin -> Bool
    var interrupt_fn: Optional[
        def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> None
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.poll_fn, self.interrupt_fn)

    def poll(
        mut self, mut context: RunContext, *, closing: Bool = False
    ) -> Bool:
        if closing:
            if case .some(interrupt) = self.interrupt_fn:
                interrupt(self.owner._unsafe_data())
        var done = self.poll_fn(self.owner._unsafe_data(), context)
        _ = self.owner
        return done


struct _PoolState[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var resources: Optional[SlotPool[Self.T]]
    var lazy_resources: Optional[SlotPool[_Entry[Self.T, Self.E]]]
    var dynamic_resources: Optional[PreparedMemory]
    var lifecycle: Optional[
        Pointer[_Lifecycle[Self.T, Self.E], MutUnsafeUntrackedOrigin]
    ]
    var controls: Optional[PreparedMemory]
    var lease_controls_memory: Optional[PreparedMemory]
    var waiters_memory: Optional[PreparedMemory]
    var lease_observers_memory: Optional[PreparedMemory]
    var population_calls_memory: Optional[PreparedMemory]
    var population_controls_memory: Optional[PreparedMemory]
    var population_rows_memory: Optional[PreparedMemory]
    var cleanup_config: Optional[PreparedCleanupConfig[Self.E]]
    var shutdown_cleanup_config: Optional[PreparedCleanupConfig[Self.E]]
    var shutdown_accumulator: Optional[
        PreparedCleanupAccumulator[NoneType, Self.E]
    ]
    var cleanup_busy: Bool
    var shutdown_pending: Optional[FailureReason[Self.E]]
    var native_pending: Optional[FailureReason[Self.E]]
    var limit: Int
    var prepared: Bool
    var on_error: Optional[def(SemaphoreError) thin -> Self.E]
    var observer_limit: Int
    var shutdown_observers: Int
    var unbounded: Bool
    var populated: Int
    var creating: Int
    var wait_head: Optional[SharedSlot[_LeaseState[Self.T, Self.E]]]
    var wait_tail: Optional[
        Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin]
    ]
    var wait_count: Int
    var idle_head: Int
    var idle_tail: Int
    var idle_owners: Optional[
        PreparedValues[Optional[SharedSlot[_Entry[Self.T, Self.E]]]]
    ]
    var checked_out: Int
    var registry: Optional[SharedSlot[_LeaseState[Self.T, Self.E]]]
    var registry_count: Int
    var population: Optional[_PopulationRegistry[Self.E]]
    var population_polling: Bool
    var registry_tail: Optional[
        Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin]
    ]
    var lock: OwnedSpinLock
    var closing: Bool
    var idle_settled: Bool
    var shutdown_index: Int
    var shutdown_disposing: Bool
    var shutdown_polling: Bool
    var shutdown_value: Optional[Self.T]
    var shutdown_resource: Optional[PhysicalLease[_Entry[Self.T, Self.E]]]
    var shutdown_failures: CleanupCustody[Self.E]
    var failed: Bool
    var scope_abandoned: Bool
    var scope_loss_pending: Bool
    var shutdown_skipped: Bool
    var idle_ttl: Optional[Duration]
    var native_done: Bool
    var native_finishing: Bool
    var finish_cleanup: Optional[PreparedCleanupReservation[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def __init__(out self, var resources: SlotPool[Self.T]):
        self.limit = resources.usage().capacity
        self.prepared = True
        self.on_error = None
        self.observer_limit = -1
        self.shutdown_observers = 0
        self.unbounded = False
        self.populated = self.limit
        self.creating = 0
        self.wait_head = None
        self.wait_tail = None
        self.wait_count = 0
        self.idle_head = -1
        self.idle_tail = -1
        self.idle_owners = None
        self.checked_out = 0
        self.registry = None
        self.registry_count = 0
        self.lease_controls_memory = None
        self.waiters_memory = None
        self.lease_observers_memory = None
        self.population_calls_memory = None
        self.population_controls_memory = None
        self.population_rows_memory = None
        self.cleanup_config = None
        self.shutdown_cleanup_config = None
        self.shutdown_accumulator = None
        self.cleanup_busy = False
        self.shutdown_pending = None
        self.native_pending = None
        self.population = None
        self.population_polling = False
        self.registry_tail = None
        self.resources = resources^
        self.lazy_resources = None
        self.dynamic_resources = None
        self.lifecycle = None
        self.controls = None
        self.lock = OwnedSpinLock()
        self.closing = False
        self.idle_settled = False
        self.shutdown_index = 0
        self.shutdown_disposing = False
        self.shutdown_polling = False
        self.shutdown_value = None
        self.shutdown_resource = None
        self.shutdown_failures = CleanupCustody[Self.E]()
        self.failed = False
        self.scope_abandoned = False
        self.scope_loss_pending = False
        self.shutdown_skipped = False
        self.idle_ttl = None
        self.native_done = True
        self.native_finishing = False
        self.finish_cleanup = None

    def __init__(
        out self,
        *,
        var lazy_resources: Optional[SlotPool[_Entry[Self.T, Self.E]]],
        lifecycle: Pointer[_Lifecycle[Self.T, Self.E], MutUnsafeUntrackedOrigin],
        var controls: PreparedMemory,
        var finish_cleanup: PreparedCleanupReservation[Self.E],
        var idle_owners: PreparedValues[
            Optional[SharedSlot[_Entry[Self.T, Self.E]]]
        ],
        idle_ttl: Optional[Duration] = None,
        var dynamic_resources: Optional[PreparedMemory] = None,
    ):
        self.limit = 0
        if case .some(resources) = lazy_resources:
            self.limit = resources.usage().capacity
        if case .some(memory) = dynamic_resources:
            self.limit = memory.usage().capacity
        self.prepared = True
        self.on_error = None
        self.observer_limit = -1
        self.shutdown_observers = 0
        self.unbounded = False
        self.populated = 0
        self.creating = 0
        self.wait_head = None
        self.wait_tail = None
        self.wait_count = 0
        self.idle_head = -1
        self.idle_tail = -1
        self.idle_owners = idle_owners^
        self.checked_out = 0
        self.registry = None
        self.registry_count = 0
        self.lease_controls_memory = None
        self.waiters_memory = None
        self.lease_observers_memory = None
        self.population_calls_memory = None
        self.population_controls_memory = None
        self.population_rows_memory = None
        self.cleanup_config = None
        self.shutdown_cleanup_config = None
        self.shutdown_accumulator = None
        self.cleanup_busy = False
        self.shutdown_pending = None
        self.native_pending = None
        self.population = None
        self.population_polling = False
        self.registry_tail = None
        self.resources = None
        self.lazy_resources = lazy_resources^
        self.dynamic_resources = dynamic_resources^
        self.lifecycle = lifecycle
        self.controls = controls^
        self.lock = OwnedSpinLock()
        self.closing = False
        self.idle_settled = False
        self.shutdown_index = 0
        self.shutdown_disposing = False
        self.shutdown_polling = False
        self.shutdown_value = None
        self.shutdown_resource = None
        self.shutdown_failures = CleanupCustody[Self.E]()
        self.failed = False
        self.scope_abandoned = False
        self.scope_loss_pending = False
        self.shutdown_skipped = False
        self.idle_ttl = idle_ttl
        self.native_done = False
        self.native_finishing = False
        self.finish_cleanup = finish_cleanup^

    def reserve_cleanup(
        self,
    ) raises MemoryError -> PreparedCleanupReservation[Self.E]:
        if case .some(config) = self.cleanup_config:
            return config.reserve_failures(self.controls.value())
        return PreparedCleanupReservation[Self.E](
            self.controls.value().reserve[CleanupRecord[Self.E]]()
        )

    def try_append_shutdown_failure(
        mut self,
        mut reason: Optional[FailureReason[Self.E]],
        mut admission: Optional[PreparedCleanupReservation[Self.E]],
    ) -> Bool:
        # Loan the accumulator, never its lock, across projection and E drops.
        self.lock.lock()
        if self.cleanup_busy:
            self.lock.unlock()
            return False
        if not self.shutdown_accumulator and not admission:
            self.lock.unlock()
            return False
        self.cleanup_busy = True
        var bounded: Optional[
            PreparedCleanupAccumulator[NoneType, Self.E]
        ] = None
        if self.shutdown_accumulator:
            bounded = self.shutdown_accumulator.take()
        var ordinary = self.shutdown_failures^
        self.shutdown_failures = CleanupCustody[Self.E]()
        self.lock.unlock()
        if bounded:
            reason = bounded.value().append_reason(reason.take())
        else:
            var reserved = admission.take()
            reserved^.append(ordinary, reason.take())
        self.lock.lock()
        self.shutdown_failures = ordinary^
        if bounded:
            self.shutdown_accumulator = bounded.take()
        self.cleanup_busy = False
        self.failed = True
        self.lock.unlock()
        return not reason

    def context_failure(self, error: MemoryError) -> FailureReason[Self.E]:
        if error.code == MemoryError.Closed:
            return FailureReason[Self.E].defected(
                Defect.library(LibraryDefect.PoolClosed)
            )
        if case .some(map_error) = self.on_error:
            return FailureReason[Self.E].expected(
                map_error(
                    SemaphoreError(SemaphoreError.memory_refused, error.copy())
                )
            )
        return _pool_memory_reason[Self.E](error)

    def admission_failure(
        self, var reason: FailureReason[Self.E]
    ) -> FailureReason[Self.E]:
        # Only callers at known physical-admission boundaries use this role.
        # User lifecycle terminal reasons never pass through this conversion.
        if self.on_error and reason._arm.isa[Refusal]():
            var arm = reason^._take_arm()
            var refusal = arm^.unwrap[Refusal]()
            return self.context_failure(
                MemoryError(
                    refusal.code,
                    refusal.requested_bytes,
                    refusal.available_bytes,
                )
            )
        return reason^

    def bounded_context_failure(
        self, error: MemoryError
    ) -> BoundedFailureReason[Self.E, 0]:
        if error.code == MemoryError.Closed:
            return BoundedFailureReason[Self.E, 0].defected(
                Defect.library(LibraryDefect.PoolClosed)
            )
        if case .some(map_error) = self.on_error:
            return BoundedFailureReason[Self.E, 0].expected(
                map_error(
                    SemaphoreError(SemaphoreError.memory_refused, error.copy())
                )
            )
        return _refusal[Self.E](error)

    def _unsafe_inventory_header(self) -> _HeaderPointer:
        # Caller has established lifecycle != None; exactly one inventory exists.
        if case .some(memory) = self.dynamic_resources:
            return memory._unsafe_header
        return self.lazy_resources.value()._unsafe_memory._unsafe_header

    def _checkout_new(
        mut self, index: Int
    ) raises MemoryError -> PhysicalLease[_Entry[Self.T, Self.E]]:
        if case .some(memory) = self.dynamic_resources:
            var reservation = memory.reserve[_Entry[Self.T, Self.E]]()
            var selected = reservation._unsafe_index
            if case .some(ref owners) = self.idle_owners:
                if selected >= len(owners):
                    owners.reserve_capacity(self.controls.value(), selected + 1)
                    while len(owners) <= selected:
                        owners._unsafe_append_reserved(None)
            var cleanup = self.reserve_cleanup()
            var recovery = self.reserve_cleanup()
            return PhysicalLease[_Entry[Self.T, Self.E]](
                reservation
                ^.initialize(_Entry[Self.T, Self.E](cleanup^, recovery^))
            )
        var result = self.lazy_resources.value()._unsafe_checkout_index(index)
        var entry = Pointer[_Entry[Self.T, Self.E], MutUnsafeUntrackedOrigin](
            unsafe_from_address=result.address()
        )
        if not self.cleanup_config and (
            not entry[].cleanup or not entry[].recovery_cleanup
        ):
            var cleanup = self.reserve_cleanup()
            var recovery = self.reserve_cleanup()
            entry[].cleanup = cleanup^
            entry[].recovery_cleanup = recovery^
        return result^

    def enqueue(mut self, var owner: SharedSlot[_LeaseState[Self.T, Self.E]]):
        # Caller holds the pool metadata gate. Links own every queued control.
        var pointer = owner._unsafe_mut_pointer()
        pointer[].waiting = True
        if case .some(tail) = self.wait_tail:
            tail[].next_waiter = owner^
        else:
            self.wait_head = owner^
        self.wait_tail = pointer
        self.wait_count += 1

    def remove_waiter(
        mut self, identity: Int
    ) -> Optional[SharedSlot[_LeaseState[Self.T, Self.E]]]:
        # Caller holds the pool gate; the owning chain keeps raw links alive.
        var previous: Optional[
            Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin]
        ] = None
        var cursor: Optional[
            Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin]
        ] = None
        if case .some(head) = self.wait_head:
            cursor = head._unsafe_mut_pointer()
        while case .some(pointer) = cursor:
            if Int(pointer) == identity:
                var removed: SharedSlot[_LeaseState[Self.T, Self.E]]
                if case .some(before) = previous:
                    removed = before[].next_waiter.take()
                    if pointer[].next_waiter:
                        before[].next_waiter = pointer[].next_waiter.take()
                else:
                    removed = self.wait_head.take()
                    if pointer[].next_waiter:
                        self.wait_head = pointer[].next_waiter.take()
                if case .some(tail) = self.wait_tail:
                    if tail == pointer:
                        self.wait_tail = previous
                pointer[].waiting = False
                if pointer[].waiter:
                    var returned_waiter = pointer[].waiter.take()
                    _ = returned_waiter^
                self.wait_count -= 1
                return removed^
            var next_cursor: Optional[
                Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin]
            ] = None
            if case .some(next_owner) = pointer[].next_waiter:
                next_cursor = next_owner._unsafe_mut_pointer()
            previous = pointer
            cursor = next_cursor
        return None

    def append_idle(mut self, index: Int):
        # Caller owns the pool gate. The physical inventory owns every entry;
        # links contain indexes only and never create another storage owner.
        var header = self._unsafe_inventory_header()
        var entry = _data(header, index).unsafe_bitcast[
            _Entry[Self.T, Self.E]
        ]()
        entry[].next_idle = -1
        if self.idle_tail == -1:
            self.idle_head = index
        else:
            _data(header, self.idle_tail).unsafe_bitcast[
                _Entry[Self.T, Self.E]
            ]()[].next_idle = index
        self.idle_tail = index

    def remove_idle(mut self, index: Int):
        # Caller owns the pool gate and removes the selected FIFO head.
        var header = self._unsafe_inventory_header()
        var previous = -1
        var cursor = self.idle_head
        while cursor != -1:
            var entry = _data(header, cursor).unsafe_bitcast[
                _Entry[Self.T, Self.E]
            ]()
            var next_index = entry[].next_idle
            if cursor == index:
                if previous == -1:
                    self.idle_head = next_index
                else:
                    _data(header, previous).unsafe_bitcast[
                        _Entry[Self.T, Self.E]
                    ]()[].next_idle = next_index
                if self.idle_tail == index:
                    self.idle_tail = previous
                entry[].next_idle = -1
                return
            previous = cursor
            cursor = next_index

    def register_control(
        mut self, var owner: SharedSlot[_LeaseState[Self.T, Self.E]]
    ):
        # The pool gate protects this pre-admitted ownership chain.
        var pointer = owner._unsafe_mut_pointer()
        if case .some(tail) = self.registry_tail:
            tail[].next_registered = owner^
        else:
            self.registry = owner^
        self.registry_tail = pointer
        pointer[].registered = True
        self.registry_count += 1

    def remove_control(
        mut self, identity: Int
    ) -> Optional[SharedSlot[_LeaseState[Self.T, Self.E]]]:
        var previous: Optional[
            Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin]
        ] = None
        var cursor: Optional[
            Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin]
        ] = None
        if case .some(head) = self.registry:
            cursor = head._unsafe_mut_pointer()
        while case .some(pointer) = cursor:
            if Int(pointer) == identity:
                var removed: SharedSlot[_LeaseState[Self.T, Self.E]]
                if case .some(before) = previous:
                    removed = before[].next_registered.take()
                    if pointer[].next_registered:
                        before[].next_registered = (
                            pointer[].next_registered.take()
                        )
                else:
                    removed = self.registry.take()
                    if pointer[].next_registered:
                        self.registry = pointer[].next_registered.take()
                if case .some(tail) = self.registry_tail:
                    if tail == pointer:
                        self.registry_tail = previous
                pointer[].registered = False
                self.registry_count -= 1
                return removed^
            var next_cursor: Optional[
                Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin]
            ] = None
            if case .some(next_owner) = pointer[].next_registered:
                next_cursor = next_owner._unsafe_mut_pointer()
            previous = pointer
            cursor = next_cursor
        return None

    def poll_returns(mut self, mut context: RunContext):
        self.lock.lock()
        var remaining = self.registry_count
        self.lock.unlock()
        for _ in range(remaining):
            var selected: Optional[
                SharedSlot[_LeaseState[Self.T, Self.E]]
            ] = None
            self.lock.lock()
            var cursor: Optional[
                Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin]
            ] = None
            if case .some(head) = self.registry:
                cursor = head._unsafe_mut_pointer()
            while case .some(pointer) = cursor:
                pointer[].lock.lock()
                var ending = pointer[].ending and not pointer[].returning
                pointer[].lock.unlock()
                if ending:
                    selected = self.remove_control(Int(pointer))
                    break
                var next_cursor: Optional[
                    Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin]
                ] = None
                if case .some(next_owner) = pointer[].next_registered:
                    next_cursor = next_owner._unsafe_mut_pointer()
                cursor = next_cursor
            self.lock.unlock()
            if not selected:
                return
            var held = selected^
            var pointer: Pointer[
                _LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin
            ]
            if case .some(owner) = held:
                pointer = owner._unsafe_mut_pointer()
            else:
                return
            var completed = pointer[].try_end(context)
            var report: Optional[FailureReason[Self.E]] = None
            var admission: Optional[PreparedCleanupReservation[Self.E]] = None
            var reporting = False
            pointer[].lock.lock()
            if completed and pointer[].abandoned and pointer[].failure:
                report = pointer[].failure.take()
                if pointer[].recovery_cleanup:
                    admission = pointer[].recovery_cleanup.take()
                pointer[].returning = True
                reporting = True
            pointer[].lock.unlock()
            if report:
                _ = self.try_append_shutdown_failure(report, admission)
            self.lock.lock()
            pointer[].lock.lock()
            if report:
                pointer[].failure = report.take()
                if admission:
                    pointer[].recovery_cleanup = admission.take()
            if reporting:
                pointer[].returning = False
            var retain = (
                Bool(pointer[].resource)
                or Bool(pointer[].lazy_resource)
                or pointer[].returning
                or Bool(pointer[].failure)
            )
            if retain:
                self.register_control(held.take())
            pointer[].lock.unlock()
            self.lock.unlock()
            _ = held^

    def poll_population(mut self, mut context: RunContext) -> Bool:
        # Move the existing owner rather than admitting another retain during
        # shutdown. Concurrent pollers see the checked-out registry as pending.
        self.lock.lock()
        if self.population_polling:
            self.lock.unlock()
            return False
        if not self.population:
            self.lock.unlock()
            return True
        self.population_polling = True
        var selected = self.population.take()
        var closing = self.closing
        self.lock.unlock()
        var done = selected.poll(context, closing=closing)
        self.lock.lock()
        self.population_polling = False
        if not done:
            self.population = selected^
            self.lock.unlock()
            return False
        self.lock.unlock()
        _ = selected^
        return True

    def admit_waiter(
        mut self,
        control: Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin],
        owner: SharedSlot[_LeaseState[Self.T, Self.E]],
    ) raises MemoryError:
        if case .some(selected) = self.waiters_memory:
            var admitted = selected.reserve[
                WeakSlot[_LeaseState[Self.T, Self.E]]
            ]().initialize(owner.downgrade())
            self.lock.lock()
            if control[].waiting:
                control[].waiter = admitted^
                self.lock.unlock()
                return
            self.lock.unlock()
            _ = admitted^

    def try_assign(
        mut self,
        control: Pointer[_LeaseState[Self.T, Self.E], MutUnsafeUntrackedOrigin],
    ) raises MemoryError -> Bool:
        self.lock.lock()
        if self.closing:
            self.lock.unlock()
            raise MemoryError(MemoryError.Closed)
        if case .some(head) = self.wait_head:
            if head._unsafe_mut_pointer() != control:
                self.lock.unlock()
                return False
        else:
            self.lock.unlock()
            return False
        control[].lock.lock()
        if control[].ending:
            control[].lock.unlock()
            self.lock.unlock()
            raise MemoryError(MemoryError.Closed)
        var chosen = -1
        var empty = -1
        var header = self._unsafe_inventory_header()
        var gate = _Gate(header)
        if header[].closed:
            _ = gate^
            control[].lock.unlock()
            self.lock.unlock()
            raise MemoryError(MemoryError.Closed)
        if self.checked_out < self.limit:
            if self.idle_head != -1:
                if _record(header, self.idle_head)[].owners == 1:
                    chosen = self.idle_head
            elif not self.dynamic_resources:
                for index in range(header[].capacity):
                    if _record(header, index)[].owners == 0:
                        if (
                            not _data(header, index)
                            .unsafe_bitcast[_Entry[Self.T, Self.E]]()[]
                            .value
                        ):
                            empty = index
                            break
        _ = gate^
        var new_resource = (
            chosen == -1
            and self.idle_head == -1
            and self.checked_out < self.limit
            and self.populated + self.creating < self.limit
        )
        if new_resource:
            if self.dynamic_resources:
                chosen = -2
            else:
                chosen = empty
        if chosen == -1:
            control[].lock.unlock()
            self.lock.unlock()
            if new_resource and not self.prepared:
                raise MemoryError(MemoryError.NoSlot)
            return False
        var authority: Optional[
            SlotLease[WeakSlot[_LeaseState[Self.T, Self.E]]]
        ] = None
        var cleanup: Optional[PreparedCleanupReservation[Self.E]] = None
        var recovery: Optional[PreparedCleanupReservation[Self.E]] = None
        try:
            if case .some(selected) = self.lease_controls_memory:
                var admitted = selected.reserve[
                    WeakSlot[_LeaseState[Self.T, Self.E]]
                ]()
                var weak = self.wait_head.value().downgrade()
                authority = admitted^.initialize(weak^)
            if self.cleanup_config:
                cleanup = self.reserve_cleanup()
                recovery = self.reserve_cleanup()
        except error:
            control[].lock.unlock()
            self.lock.unlock()
            raise error^
        if new_resource:
            try:
                control[].lazy_resource = self._checkout_new(chosen)
            except error:
                control[].lock.unlock()
                self.lock.unlock()
                raise error^
            self.creating += 1
            control[].creating = True
        else:
            if case .some(ref owners) = self.idle_owners:
                var shared = owners._unsafe_at(chosen).take()
                var unique, retained = shared^.try_into_unique()
                if retained:
                    owners._unsafe_at(chosen) = retained.take()
                    control[].lock.unlock()
                    self.lock.unlock()
                    return False
                control[].lazy_resource = PhysicalLease[_Entry[Self.T, Self.E]](
                    unique.take()
                )
            self.remove_idle(chosen)
        if authority:
            control[].authority = authority.take()
        if cleanup:
            control[].cleanup = cleanup.take()
            control[].recovery_cleanup = recovery.take()
        self.checked_out += 1
        var custody = self.remove_waiter(Int(control))
        self.register_control(custody.take())
        control[].lock.unlock()
        self.lock.unlock()
        return True

    def begin_shutdown(mut self):
        self.lock.lock()
        var canonical = not self.closing
        self.closing = True
        self.lock.unlock()
        if canonical:
            if case .some(ref lifecycle) = self.lifecycle:
                lifecycle[].request_interrupt_all()
            if case .some(resources) = self.resources:
                resources.close()
            self.lock.lock()
            self.idle_settled = not self.lifecycle
            self.lock.unlock()

    def abandon_scope(mut self):
        self.lock.lock()
        if not self.scope_abandoned:
            self.scope_abandoned = True
            self.scope_loss_pending = True
            self.failed = True
        self.lock.unlock()
        self.begin_shutdown()

    def settled(mut self, *, include_native: Bool = True) -> Bool:
        self.lock.lock()
        var idle_done = (
            self.idle_settled
            and not self.cleanup_busy
            and not self.population
            and not self.population_polling
            and (self.native_done or not include_native)
        )
        self.lock.unlock()
        return idle_done and self.active() == 0

    def poll_shutdown(mut self, mut context: RunContext) -> Bool:
        if not self.poll_idle(context, close=True):
            return False
        self.lock.lock()
        if self.native_done:
            self.lock.unlock()
            return True
        if self.native_finishing:
            self.lock.unlock()
            return False
        self.native_finishing = True
        self.lock.unlock()
        var result: Optional[Outcome[NoneType, FailureReason[Self.E]]] = None
        if self.native_pending:
            result = Outcome[NoneType, FailureReason[Self.E]].failure(
                self.native_pending.take()
            )
        elif case .some(ref lifecycle) = self.lifecycle:
            context.mask_depth += 1
            result = lifecycle[].poll_finish(context)
            context.mask_depth -= 1
        if not result:
            self.lock.lock()
            self.native_finishing = False
            self.lock.unlock()
            return False
        try:
            _ = result.take().take()
        except reason:
            var pending: Optional[FailureReason[Self.E]] = reason^
            var admission: Optional[PreparedCleanupReservation[Self.E]] = None
            self.lock.lock()
            if self.finish_cleanup:
                admission = self.finish_cleanup.take()
            self.lock.unlock()
            var accepted = self.try_append_shutdown_failure(pending, admission)
            self.lock.lock()
            self.native_pending = pending^
            if admission:
                self.finish_cleanup = admission.take()
            if not accepted:
                self.native_finishing = False
                self.lock.unlock()
                return False
            self.lock.unlock()
        self.lock.lock()
        self.native_finishing = False
        self.native_done = True
        self.lock.unlock()
        return True

    def poll_idle(mut self, mut context: RunContext, *, close: Bool) -> Bool:
        if close:
            self.begin_shutdown()
        self.poll_returns(context)
        _ = self.poll_population(context)
        self.lock.lock()
        if self.shutdown_polling:
            self.lock.unlock()
            return False
        self.shutdown_polling = True
        var closing = self.closing
        var done = self.idle_settled if closing else (
            self.populated <= self.limit and not self.shutdown_disposing
        )
        self.lock.unlock()
        if not done:
            if self.lifecycle:
                var header = self._unsafe_inventory_header()
                while self.shutdown_index < header[].capacity:
                    self.lock.lock()
                    closing = self.closing
                    var sufficient = self.populated <= self.limit
                    self.lock.unlock()
                    if (
                        not closing
                        and sufficient
                        and not self.shutdown_disposing
                    ):
                        break
                    var index = self.shutdown_index
                    var record = _record(header, index)
                    var entry = _data(header, index).unsafe_bitcast[
                        _Entry[Self.T, Self.E]
                    ]()
                    if not self.shutdown_disposing:
                        self.lock.lock()
                        var selected = False
                        if case .some(ref owners) = self.idle_owners:
                            if index < len(owners) and owners._unsafe_at(index):
                                var shared = owners._unsafe_at(index).take()
                                var unique, retained = shared^.try_into_unique()
                                if retained:
                                    owners._unsafe_at(index) = retained.take()
                                    self.shutdown_skipped = True
                                else:
                                    self.shutdown_resource = PhysicalLease[
                                        _Entry[Self.T, Self.E]
                                    ](unique.take())
                                    self.remove_idle(index)
                                    selected = True
                        if not selected and not self.dynamic_resources:
                            var gate = _Gate(header)
                            if record[].owners > 0:
                                self.shutdown_skipped = True
                            _ = gate^
                        self.lock.unlock()
                        if not selected:
                            self.shutdown_index += 1
                            continue
                        self.shutdown_value = entry[].value.take()
                        self.shutdown_disposing = True
                    var result: Optional[
                        Outcome[NoneType, FailureReason[Self.E]]
                    ] = None
                    if self.shutdown_pending:
                        result = Outcome[
                            NoneType, FailureReason[Self.E]
                        ].failure(self.shutdown_pending.take())
                    elif case .some(ref lifecycle) = self.lifecycle:
                        context.mask_depth += 1
                        if case .some(ref frame) = entry[].independent_disposal:
                            result = frame.poll(self.shutdown_value, context)
                        elif case .some(ref frame) = entry[].disposal:
                            result = lifecycle[].poll_admitted_disposal(
                                frame, self.shutdown_value, context
                            )
                        else:
                            result = Outcome[
                                NoneType, FailureReason[Self.E]
                            ].failure(
                                FailureReason[Self.E].refused(
                                    Refusal(
                                        0,
                                        0,
                                        0,
                                        MemoryError.UnsupportedRunContract,
                                    )
                                )
                            )
                        context.mask_depth -= 1
                    if not result:
                        self.lock.lock()
                        self.shutdown_polling = False
                        self.lock.unlock()
                        return False
                    try:
                        _ = result.take().take()
                    except failure:
                        var pending: Optional[FailureReason[Self.E]] = failure^
                        if not self.try_append_shutdown_failure(
                            pending, entry[].cleanup
                        ):
                            self.shutdown_pending = pending.take()
                            self.lock.lock()
                            self.shutdown_polling = False
                            self.lock.unlock()
                            return False
                    if entry[].independent_disposal:
                        var independent = entry[].independent_disposal.take()
                        _ = independent^
                    if entry[].disposal:
                        var finished = entry[].disposal.take()
                        _ = finished^
                    _ = self.shutdown_resource^
                    self.shutdown_resource = None
                    _ = self.shutdown_value^
                    self.shutdown_value = None
                    self.shutdown_disposing = False
                    self.lock.lock()
                    self.populated -= 1
                    self.lock.unlock()
                    self.shutdown_index += 1
                self.lock.lock()
                closing = self.closing
                self.lock.unlock()
                if closing and (self.shutdown_skipped or self.active() != 0):
                    self.lock.lock()
                    self.shutdown_index = 0
                    self.shutdown_skipped = False
                    self.shutdown_polling = False
                    self.lock.unlock()
                    return False
                if closing:
                    if case .some(pool) = self.lazy_resources:
                        pool.close()
                self.lock.lock()
                if closing:
                    self.idle_settled = True
                else:
                    self.shutdown_index = 0
                self.lock.unlock()
        self.lock.lock()
        self.shutdown_polling = False
        closing = self.closing
        var sufficient = self.populated <= self.limit
        self.lock.unlock()
        return self.settled(include_native=False) if closing else sufficient

    def take_shutdown_reason(mut self) -> Optional[FailureReason[Self.E]]:
        var prepared: Optional[
            PreparedCleanupAccumulator[NoneType, Self.E]
        ] = None
        self.lock.lock()
        if self.shutdown_accumulator and not self.cleanup_busy:
            prepared = self.shutdown_accumulator.take()
        self.lock.unlock()
        if prepared:
            try:
                _ = prepared.take().finish().take()
            except reason:
                # This accumulator was seeded with success and only appends
                # cleanup reasons: every failure therefore owns Finalization.
                var arm = reason^._take_arm()
                var report = arm^.unwrap[Finalization[Self.E]]()
                var primary, children = report^._take_parts()
                _ = primary^
                self.lock.lock()
                self.shutdown_failures.append_custody(children^)
                self.lock.unlock()
        self.lock.lock()
        if self.shutdown_failures.count() == 0:
            var lost = self.scope_loss_pending
            self.scope_loss_pending = False
            self.lock.unlock()
            if lost:
                return FailureReason[Self.E].defected(
                    Defect.library(LibraryDefect.PoolShutdownDriverDropped)
                )
            return None
        var failures = self.shutdown_failures^
        self.shutdown_failures = CleanupCustody[Self.E]()
        var lost = self.scope_loss_pending
        self.scope_loss_pending = False
        self.lock.unlock()
        var primary = (
            PrimaryOutcome[Self.E]
            .defected(
                Defect.library(LibraryDefect.PoolShutdownDriverDropped)
            ) if lost else PrimaryOutcome[Self.E]
            .succeeded()
        )
        return FailureReason[Self.E].finalization_failed(
            Finalization[Self.E](
                primary=primary^, transferred_cleanups=failures^
            )
        )

    def active(mut self) -> Int:
        if case .some(resources) = self.resources:
            return resources.usage().active
        self.lock.lock()
        var result = self.checked_out
        self.lock.unlock()
        return result

    def __deinit__(deinit self):
        if case .some(resources) = self.resources:
            resources.close()


def _poll_pool_services[
    T: Movable & Deinitable, E: Movable & Deinitable
](owner: SharedSlot[_PoolState[T, E]], mut context: RunContext,) -> Bool:
    var done = owner._unsafe_mut_pointer()[].poll_shutdown(context)
    _ = owner
    return done


struct _PoolServices[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Host-side lifecycle authority with a prepublished native drain owner.

    Metadata and its intrusive registry never own this service cell. The driver
    retains metadata and a prepared wake, and parks until final service release.
    Its join keeps the stable lifecycle pointer valid through accepted cleanup.
    """

    comptime Driver = _ServiceDriver[
        _PoolState[Self.T, Self.E], _poll_pool_services[Self.T, Self.E]
    ]
    var lifecycle: _Lifecycle[Self.T, Self.E]
    var state: Optional[SharedSlot[_PoolState[Self.T, Self.E]]]
    var driver: Optional[Self.Driver]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def __init__(out self, var lifecycle: _Lifecycle[Self.T, Self.E]):
        self.lifecycle = lifecycle^
        self.state = None
        self.driver = None

    def __deinit__(deinit self):
        if case .some(owner) = self.state:
            owner._unsafe_mut_pointer()[].begin_shutdown()
        if self.driver:
            self.driver.take().finish()
        if case .some(owner) = self.state:
            var state = owner._unsafe_mut_pointer()
            state[].lock.lock()
            state[].lifecycle = None
            state[].lock.unlock()
        # Retained metadata no longer points at the lifecycle after joined cleanup.
        _ = self.lifecycle^
        _ = self.state^


struct _LeaseState[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var lock: OwnedSpinLock
    var resource: Optional[PhysicalLease[Self.T]]
    var lazy_resource: Optional[PhysicalLease[_Entry[Self.T, Self.E]]]
    var dispose_value: Optional[Self.T]
    var disposing: Bool
    var failure: Optional[FailureReason[Self.E]]
    var failed: Bool
    var creating: Bool
    var waiting: Bool
    var waiter: Optional[SlotLease[WeakSlot[Self]]]
    var authority: Optional[SlotLease[WeakSlot[Self]]]
    var next_waiter: Optional[SharedSlot[Self]]
    var registered: Bool
    var next_registered: Optional[SharedSlot[Self]]
    var cleanup: Optional[PreparedCleanupReservation[Self.E]]
    var recovery_cleanup: Optional[PreparedCleanupReservation[Self.E]]
    var abandoned: Bool
    var acquire_phase: Int
    var owner: SharedSlot[_PoolState[Self.T, Self.E]]
    var returning: Bool
    var ending: Bool
    var discarding: Bool
    var readers: Int
    var observers: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def __init__(out self, var owner: SharedSlot[_PoolState[Self.T, Self.E]]):
        self.lock = OwnedSpinLock()
        self.resource = None
        self.lazy_resource = None
        self.dispose_value = None
        self.disposing = False
        self.failure = None
        self.failed = False
        self.creating = False
        self.waiting = False
        self.waiter = None
        self.authority = None
        self.next_waiter = None
        self.registered = False
        self.next_registered = None
        self.cleanup = None
        self.recovery_cleanup = None
        self.abandoned = False
        self.acquire_phase = 0
        self.owner = owner^
        self.returning = False
        self.ending = False
        self.discarding = False
        self.readers = 0
        self.observers = 0

    def try_end(mut self) -> Bool:
        var context = RunContext()
        return self.try_end(context)

    def try_end(
        mut self, mut context: RunContext, *, discard: Bool = False
    ) -> Bool:
        self.lock.lock()
        if not self.ending:
            self.discarding = discard
        self.ending = True
        if self.returning or self.readers != 0:
            self.lock.unlock()
            return False
        var returned: Optional[PhysicalLease[Self.T]] = None
        if self.resource:
            returned = self.resource.take()
        var lazy = Bool(self.lazy_resource)
        var canonical = Bool(returned) or lazy
        self.returning = canonical
        self.lock.unlock()
        var root = self.owner._unsafe_mut_pointer()
        root[].lock.lock()
        if self.waiting:
            var removed = root[].remove_waiter(Int(Pointer(to=self)))
            root[].lock.unlock()
            _ = removed^
        else:
            root[].lock.unlock()
        if lazy:
            if case .some(resource) = self.lazy_resource:
                var entry = Pointer[_Entry[Self.T, Self.E], MutUnsafeUntrackedOrigin](
                    unsafe_from_address=resource.address()
                )
                if not self.recovery_cleanup and entry[].recovery_cleanup:
                    self.recovery_cleanup = entry[].recovery_cleanup.take()
            root[].lock.lock()
            var closing = (
                root[].closing
                or root[].populated > root[].limit
                or self.discarding
            )
            if self.creating and self.acquire_phase != 1:
                root[].creating -= 1
                self.creating = False
            root[].lock.unlock()
            if closing or self.disposing:
                var entry: Pointer[_Entry[Self.T, Self.E], MutUnsafeUntrackedOrigin]
                if case .some(resource) = self.lazy_resource:
                    entry = Pointer[_Entry[Self.T, Self.E], MutUnsafeUntrackedOrigin](
                        unsafe_from_address=resource.address()
                    )
                else:
                    return False
                if self.acquire_phase == 1:
                    var created: Optional[
                        Outcome[Self.T, FailureReason[Self.E]]
                    ] = None
                    if case .some(ref lifecycle) = root[].lifecycle:
                        var saved = context._preserve_terminal_success
                        context._preserve_terminal_success = True
                        created = lifecycle[].poll_create(
                            Int(Pointer(to=self)), context
                        )
                        context._preserve_terminal_success = saved
                    if not created:
                        self.lock.lock()
                        self.returning = False
                        self.lock.unlock()
                        return False
                    try:
                        entry[].value = created.take().take()
                        root[].lock.lock()
                        root[].populated += 1
                        root[].lock.unlock()
                    except reason:
                        self.failure = reason^
                        self.failed = True
                    root[].lock.lock()
                    root[].creating -= 1
                    root[].failed = root[].failed or self.failed
                    root[].lock.unlock()
                    self.creating = False
                    self.acquire_phase = 0
                if self.acquire_phase == 2:
                    var value: Pointer[Self.T, ImmUnsafeUntrackedOrigin]
                    if case .some(resource) = entry[].value:
                        value = Pointer[Self.T, ImmUnsafeUntrackedOrigin](
                            unsafe_from_address=Int(Pointer(to=resource))
                        )
                    else:
                        return False
                    var checked: Optional[
                        Outcome[Bool, FailureReason[Self.E]]
                    ] = None
                    if case .some(ref lifecycle) = root[].lifecycle:
                        lifecycle[].request_interrupt(Int(Pointer(to=self)))
                        checked = lifecycle[].poll_validate(
                            Int(Pointer(to=self)), value, context
                        )
                    if not checked:
                        self.lock.lock()
                        self.returning = False
                        self.lock.unlock()
                        return False
                    try:
                        _ = checked.take().take()
                    except reason:
                        self.failure = reason^
                        self.failed = True
                    self.acquire_phase = 0
                if not self.disposing:
                    if entry[].value:
                        self.dispose_value = entry[].value.take()
                        if entry[].cleanup:
                            self.cleanup = entry[].cleanup.take()
                        if entry[].recovery_cleanup:
                            self.recovery_cleanup = (
                                entry[].recovery_cleanup.take()
                            )
                    self.disposing = Bool(self.dispose_value)
                if self.disposing:
                    var result: Optional[
                        Outcome[NoneType, FailureReason[Self.E]]
                    ] = None
                    if case .some(ref lifecycle) = root[].lifecycle:
                        context.mask_depth += 1
                        if case .some(ref frame) = entry[].independent_disposal:
                            result = frame.poll(self.dispose_value, context)
                        elif case .some(ref frame) = entry[].disposal:
                            result = lifecycle[].poll_admitted_disposal(
                                frame, self.dispose_value, context
                            )
                        else:
                            result = Outcome[
                                NoneType, FailureReason[Self.E]
                            ].failure(
                                FailureReason[Self.E].refused(
                                    Refusal(
                                        0,
                                        0,
                                        0,
                                        MemoryError.UnsupportedRunContract,
                                    )
                                )
                            )
                        context.mask_depth -= 1
                    if not result:
                        self.lock.lock()
                        self.returning = False
                        self.lock.unlock()
                        return False
                    try:
                        _ = result.take().take()
                    except failure:
                        if self.failure:
                            self.failure = _combine_disposal(
                                self.failure.take(), failure^, self.cleanup
                            )
                        else:
                            self.failure = failure^
                        self.failed = True
                        root[].lock.lock()
                        root[].failed = True
                        root[].lock.unlock()
                    if entry[].independent_disposal:
                        var independent = entry[].independent_disposal.take()
                        _ = independent^
                    if entry[].disposal:
                        var finished = entry[].disposal.take()
                        _ = finished^
                    self.disposing = False
                    _ = self.dispose_value^
                    self.dispose_value = None
                    root[].lock.lock()
                    root[].populated -= 1
                    root[].lock.unlock()
            if case .some(resource) = self.lazy_resource:
                var entry = Pointer[_Entry[Self.T, Self.E], MutUnsafeUntrackedOrigin](
                    unsafe_from_address=resource.address()
                )
                if not entry[].value:
                    if entry[].disposal:
                        var unused = entry[].disposal.take()
                        _ = unused^
                    if entry[].independent_disposal:
                        var unused_independent = (
                            entry[].independent_disposal.take()
                        )
                        _ = unused_independent^
                    if entry[].cleanup:
                        var unused_cleanup = entry[].cleanup.take()
                        _ = unused_cleanup^
                    if entry[].recovery_cleanup:
                        var unused_recovery = entry[].recovery_cleanup.take()
                        _ = unused_recovery^
            var returned_at = Duration()
            if case .some(lifecycle) = root[].lifecycle:
                returned_at = lifecycle[].now()
            root[].lock.lock()
            if not root[].closing:
                if case .some(resource) = self.lazy_resource:
                    if resource.value().value:
                        var entry = Pointer[
                            _Entry[Self.T, Self.E], MutUnsafeUntrackedOrigin
                        ](unsafe_from_address=resource.address())
                        entry[].idle_since = returned_at
                        if self.recovery_cleanup and not root[].cleanup_config:
                            entry[].recovery_cleanup = (
                                self.recovery_cleanup.take()
                            )
                        var index = resource._lease._unsafe_index
                        root[].append_idle(index)
                        var returned = self.lazy_resource.take()
                        if case .some(ref owners) = root[].idle_owners:
                            owners._unsafe_at(index) = returned^.share()
            root[].checked_out -= 1
            root[].lock.unlock()
            _ = self.lazy_resource^
            self.lazy_resource = None
        if self.discarding and returned:
            var resource = returned.take()
            resource^.retire()
            root[].lock.lock()
            root[].populated -= 1
            root[].lock.unlock()
        _ = returned^
        self.lock.lock()
        self.returning = False
        var has_failure = Bool(self.failure)
        self.lock.unlock()
        if not has_failure:
            if root[].cleanup_config:
                self.cleanup = None
                self.recovery_cleanup = None
            root[].lock.lock()
            var owner = root[].remove_control(Int(Pointer(to=self)))
            root[].lock.unlock()
            _ = owner^
        return True

    def end_read(mut self):
        self.lock.lock()
        self.readers -= 1
        var finish = self.readers == 0 and self.ending
        self.lock.unlock()
        if finish:
            _ = self.try_end()

    def end(mut self) -> PoolEndStatus:
        # A synchronous caller may itself hold a read pin. Never wait for that
        # callback to return; the last pin owns deferred physical settlement.
        if self.try_end():
            return PoolEndStatus(
                PoolEndStatus.Failed if self.failed else PoolEndStatus.Clean
            )
        return PoolEndStatus(PoolEndStatus.Pending)


@fieldwise_init
struct _ObservationIdentity[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var owner: Variant[
        WeakSlot[_LeaseState[Self.T, Self.E]],
        WeakSlot[_PoolState[Self.T, Self.E]],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    @staticmethod
    def lease(var owner: WeakSlot[_LeaseState[Self.T, Self.E]]) -> Self:
        return Self(
            Variant[
                WeakSlot[_LeaseState[Self.T, Self.E]],
                WeakSlot[_PoolState[Self.T, Self.E]],
            ](owner^)
        )

    @staticmethod
    def shutdown(var owner: WeakSlot[_PoolState[Self.T, Self.E]]) -> Self:
        return Self(
            Variant[
                WeakSlot[_LeaseState[Self.T, Self.E]],
                WeakSlot[_PoolState[Self.T, Self.E]],
            ](owner^)
        )


@fieldwise_init
struct _LeaseObserver[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var owner: SharedSlot[_LeaseState[Self.T, Self.E]]
    var token: SlotLease[_ObservationIdentity[Self.T, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def __deinit__(deinit self):
        var state = self.owner._unsafe_mut_pointer()
        state[].lock.lock()
        state[].observers -= 1
        state[].lock.unlock()
        _ = self.token^
        _ = self.owner^


@fieldwise_init
struct _ShutdownObserver[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var owner: SharedSlot[_PoolState[Self.T, Self.E]]
    var token: SlotLease[_ObservationIdentity[Self.T, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def __deinit__(deinit self):
        var state = self.owner._unsafe_mut_pointer()
        state[].lock.lock()
        state[].shutdown_observers -= 1
        state[].lock.unlock()
        _ = self.token^
        _ = self.owner^


struct PoolLease[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Resource checkout; release invalidates aliases and settles its lifecycle.

    PhysicalPoolLease[T] separately owns the reusable initialized backing cell.
    """

    var _unsafe_state: SharedSlot[_LeaseState[Self.T, Self.E]]
    var _unsafe_services: Optional[SharedSlot[_PoolServices[Self.T, Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_LeaseState[Self.T, Self.E]],
        var unsafe_services: Optional[
            SharedSlot[_PoolServices[Self.T, Self.E]]
        ] = None,
    ):
        """Unsafe: transfer one published lease-control owner with exact T/E."""
        self._unsafe_state = unsafe_state^
        self._unsafe_services = unsafe_services^

    def try_clone(self) raises MemoryError -> Self:
        var services: Optional[SharedSlot[_PoolServices[Self.T, Self.E]]] = None
        if case .some(owner) = self._unsafe_services:
            services = owner.try_clone()
        return Self(
            unsafe_state=self._unsafe_state.try_clone(),
            unsafe_services=services^,
        )

    def _admit_observer(
        self,
    ) raises MemoryError -> Optional[_LeaseObserver[Self.T, Self.E]]:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var root = state[].owner._unsafe_mut_pointer()
        if case .some(memory) = root[].lease_observers_memory:
            var token = memory.reserve[
                _ObservationIdentity[Self.T, Self.E]
            ]().initialize(
                _ObservationIdentity[Self.T, Self.E].lease(
                    self._unsafe_state.downgrade()
                )
            )
            var owner = self._unsafe_state.try_clone()
            state[].lock.lock()
            if state[].observers >= root[].observer_limit:
                state[].lock.unlock()
                raise MemoryError(MemoryError.NoSlot)
            state[].observers += 1
            state[].lock.unlock()
            return _LeaseObserver[Self.T, Self.E](owner^, token^)
        _ = self._unsafe_services
        return None

    def is_open(self) -> Bool:
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        var opened = (
            Bool(state[].resource) or Bool(state[].lazy_resource)
        ) and not state[].ending
        state[].lock.unlock()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return opened

    def with_value[
        B: Movable & Deinitable, Inspect: def(Self.T) -> B
    ](self, inspect: Inspect) -> Optional[B]:
        """Pin a read outside the metadata gate; None after release begins.

        Reentrant release invalidates aliases and returns Pending. This callback
        keeps T alive until it returns; its last pin settles deferred release.
        Its result cannot borrow the temporary argument.
        """
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        if state[].ending or (
            not state[].resource and not state[].lazy_resource
        ):
            state[].lock.unlock()
            _ = self._unsafe_state
            _ = self._unsafe_services
            return None
        var pointer: Pointer[Self.T, ImmUnsafeUntrackedOrigin]
        if case .some(resource) = state[].resource:
            pointer = Pointer[Self.T, ImmUnsafeUntrackedOrigin](
                unsafe_from_address=resource.address()
            )
        elif case .some(resource) = state[].lazy_resource:
            if case .some(value) = resource.value().value:
                pointer = Pointer[Self.T, ImmUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=value))
                )
            else:
                state[].lock.unlock()
                _ = self._unsafe_state
                _ = self._unsafe_services
                return None
        else:
            state[].lock.unlock()
            _ = self._unsafe_state
            _ = self._unsafe_services
            return None
        state[].readers += 1
        state[].lock.unlock()
        var value = inspect(pointer[])
        state[].end_read()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return value^

    def with_checked_value[
        B: Movable & Deinitable, Inspect: def(Self.T) raises Defect -> B
    ](self, inspect: Inspect) raises Defect -> B:
        """Checked inspection preserving typed callback defects and pin cleanup.
        """
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        var pointer: Optional[Pointer[Self.T, ImmUnsafeUntrackedOrigin]] = None
        if not state[].ending:
            if case .some(resource) = state[].resource:
                pointer = Pointer[Self.T, ImmUnsafeUntrackedOrigin](
                    unsafe_from_address=resource.address()
                )
            elif case .some(resource) = state[].lazy_resource:
                if case .some(value) = resource.value().value:
                    pointer = Pointer[Self.T, ImmUnsafeUntrackedOrigin](
                        unsafe_from_address=Int(Pointer(to=value))
                    )
        if not pointer:
            state[].lock.unlock()
            _ = self._unsafe_state
            _ = self._unsafe_services
            raise Defect.library(LibraryDefect.PoolLeaseEnded)
        state[].readers += 1
        state[].lock.unlock()
        var result: B
        try:
            result = inspect(pointer.value()[])
        except defect:
            state[].end_read()
            _ = self._unsafe_state
            _ = self._unsafe_services
            raise defect^
        state[].end_read()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return result^

    def release_operation(
        self,
    ) raises MemoryError -> ReleaseOperation[Self.T, Self.E]:
        return ReleaseOperation[Self.T, Self.E](self.try_clone())

    def discard_operation(
        self,
    ) raises MemoryError -> ReleaseOperation[Self.T, Self.E]:
        return ReleaseOperation[Self.T, Self.E](self.try_clone(), discard=True)

    def _try_release(
        self, mut context: RunContext, *, discard: Bool = False
    ) -> Bool:
        var complete = self._unsafe_state._unsafe_mut_pointer()[].try_end(
            context, discard=discard
        )
        _ = self._unsafe_state
        _ = self._unsafe_services
        return complete

    def release(self) -> PoolEndStatus:
        """Invalidate aliases and return Clean only after physical settlement.

        Pending means a read callback or another return still owns settlement.
        The last read pin finishes a deferred return without blocking reentry.
        """
        var result = self._unsafe_state._unsafe_mut_pointer()[].end()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return result^


struct Pool[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Prepared resource owner backed exclusively by application-selected memory.

    Eager preparation and lazy lifecycle installation share the same physical
    inventory and scoped leases. Native background population and idle TTL are
    integrated separately from these ownership operations.
    """

    var _unsafe_state: SharedSlot[_PoolState[Self.T, Self.E]]
    var _unsafe_services: Optional[SharedSlot[_PoolServices[Self.T, Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_PoolState[Self.T, Self.E]],
        var unsafe_services: Optional[
            SharedSlot[_PoolServices[Self.T, Self.E]]
        ] = None,
    ):
        """Unsafe: transfer one initialized pool-control owner with matching T/E.
        """
        self._unsafe_state = unsafe_state^
        self._unsafe_services = unsafe_services^

    @staticmethod
    def prepare[
        Tag: AnyType, F: def(Int) raises MemoryError -> Self.T
    ](
        var region: Region[Tag], controls: PreparedMemory, factory: F
    ) raises MemoryError -> Self:
        """Admit control before initializing caller-budgeted resource cells."""
        var record = controls.reserve[_PoolState[Self.T, Self.E]]()
        var resources = region^.prepare_pool[Self.T](factory)
        return Self(
            unsafe_state=record
            ^.initialize(_PoolState[Self.T, Self.E](resources^)).share()
        )

    @staticmethod
    def _prepare_lazy[
        LifeR: HasMemory & Deinitable,
        Validate: def(Self.T) -> Effect[Bool, Self.E, LifeR],
        Dispose: def(var Self.T) -> Effect[NoneType, Self.E, LifeR],
    ](
        var resources: SlotPool[_Entry[Self.T, Self.E]],
        controls: PreparedMemory,
        var environment: LifeR,
        var create: SharedSlot[Effect[Self.T, Self.E, LifeR]],
        var validate: Validate,
        var dispose: Dispose,
    ) raises MemoryError -> Self:
        var lifecycle = _prepare_lifecycle(
            controls, environment^, create^, validate^, dispose^
        )
        return Self._prepare_lazy_policy(resources^, controls, lifecycle^)

    @staticmethod
    def _prepare_lazy_policy(
        var resources: SlotPool[_Entry[Self.T, Self.E]],
        controls: PreparedMemory,
        var lifecycle: _Lifecycle[Self.T, Self.E],
        idle_ttl: Optional[Duration] = None,
        *,
        var shutdown_cleanup: Optional[
            PreparedCleanupReservation[Self.E]
        ] = None,
    ) raises MemoryError -> Self:
        var service_record = controls.reserve[_PoolServices[Self.T, Self.E]]()
        var services = (
            service_record
            ^.initialize(_PoolServices[Self.T, Self.E](lifecycle^)).share()
        )
        var record = controls.reserve[_PoolState[Self.T, Self.E]]()
        var finish_cleanup: PreparedCleanupReservation[Self.E]
        if shutdown_cleanup:
            finish_cleanup = shutdown_cleanup.take()
        else:
            finish_cleanup = PreparedCleanupReservation[Self.E](
                controls.reserve[CleanupRecord[Self.E]]()
            )
        var selected = controls.try_clone()
        var idle_owners = PreparedValues[
            Optional[SharedSlot[_Entry[Self.T, Self.E]]]
        ](controls, resources.usage().capacity)
        for _ in range(resources.usage().capacity):
            idle_owners._unsafe_append_reserved(None)
        var state = (
            record
            ^.initialize(
                _PoolState[Self.T, Self.E](
                    lazy_resources=resources^,
                    lifecycle=Pointer(
                        to=services._unsafe_mut_pointer()[].lifecycle
                    ),
                    controls=selected^,
                    finish_cleanup=finish_cleanup^,
                    idle_owners=idle_owners^,
                    idle_ttl=idle_ttl,
                )
            ).share()
        )
        # Complete fallible ownership admission before starting the parked driver.
        var retained_state = state.try_clone()
        var driver = _PoolServices[Self.T, Self.E].Driver.prepare(
            controls, state.try_clone()
        )
        services._unsafe_mut_pointer()[].state = retained_state^
        services._unsafe_mut_pointer()[].driver = driver^
        return Self(unsafe_state=state^, unsafe_services=services^)

    @staticmethod
    def _prepare_dynamic_policy(
        resource_memory: PreparedMemory,
        controls: PreparedMemory,
        var lifecycle: _Lifecycle[Self.T, Self.E],
        idle_ttl: Optional[Duration] = None,
    ) raises MemoryError -> Self:
        resource_memory._validate_slot_layout[_Entry[Self.T, Self.E]]()
        var gate = _Gate(resource_memory._unsafe_header)
        var persistent = resource_memory._unsafe_header[].persistent
        var closed = resource_memory._unsafe_header[].closed
        _ = gate^
        if persistent:
            raise MemoryError(MemoryError.InvalidLayout)
        if closed:
            raise MemoryError(MemoryError.Closed)
        var service_record = controls.reserve[_PoolServices[Self.T, Self.E]]()
        var services = (
            service_record
            ^.initialize(_PoolServices[Self.T, Self.E](lifecycle^)).share()
        )
        var slot = controls.reserve[_PoolState[Self.T, Self.E]]()
        var finish = PreparedCleanupReservation[Self.E](
            controls.reserve[CleanupRecord[Self.E]]()
        )
        var memory = resource_memory.try_clone()
        var selected = controls.try_clone()
        var owners = PreparedValues[
            Optional[SharedSlot[_Entry[Self.T, Self.E]]]
        ]()
        var state = (
            slot
            ^.initialize(
                _PoolState[Self.T, Self.E](
                    lazy_resources=None,
                    dynamic_resources=memory^,
                    lifecycle=Pointer(
                        to=services._unsafe_mut_pointer()[].lifecycle
                    ),
                    controls=selected^,
                    finish_cleanup=finish^,
                    idle_owners=owners^,
                    idle_ttl=idle_ttl,
                )
            ).share()
        )
        # Complete fallible ownership admission before starting the parked driver.
        var retained_state = state.try_clone()
        var driver = _PoolServices[Self.T, Self.E].Driver.prepare(
            controls, state.try_clone()
        )
        services._unsafe_mut_pointer()[].state = retained_state^
        services._unsafe_mut_pointer()[].driver = driver^
        var result = Self(unsafe_state=state^, unsafe_services=services^)
        result._unsafe_state._unsafe_mut_pointer()[].prepared = False
        return result^

    def try_clone(self) raises MemoryError -> Self:
        var services: Optional[SharedSlot[_PoolServices[Self.T, Self.E]]] = None
        if case .some(owner) = self._unsafe_services:
            services = owner.try_clone()
        return Self(
            unsafe_state=self._unsafe_state.try_clone(),
            unsafe_services=services^,
        )

    def is_closed(self) -> Bool:
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        var closing = state[].closing
        if case .some(resources) = state[].resources:
            closing = closing or resources.usage().closed
        if case .some(resources) = state[].lazy_resources:
            closing = closing or resources.usage().closed
        if case .some(memory) = state[].dynamic_resources:
            closing = closing or memory.usage().closed
        state[].lock.unlock()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return closing

    def active(self) -> Int:
        var result = self._unsafe_state._unsafe_mut_pointer()[].active()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return result

    def _unsafe_admit_pair(
        self,
        controls: PreparedMemory,
    ) raises MemoryError -> Tuple[
        PoolLease[Self.T, Self.E], PoolLease[Self.T, Self.E]
    ]:
        var record = controls.reserve[_LeaseState[Self.T, Self.E]]()
        var first_services: Optional[
            SharedSlot[_PoolServices[Self.T, Self.E]]
        ] = None
        var second_services: Optional[
            SharedSlot[_PoolServices[Self.T, Self.E]]
        ] = None
        if case .some(services) = self._unsafe_services:
            first_services = services.try_clone()
            second_services = services.try_clone()
        var owner = self._unsafe_state.try_clone()
        var state = (
            record^.initialize(_LeaseState[Self.T, Self.E](owner^)).share()
        )
        var published = state.try_clone()
        var root = self._unsafe_state._unsafe_mut_pointer()
        var pointer = state._unsafe_mut_pointer()
        if root[].lifecycle:
            # Queue/recovery custody is admitted before joining the queue or
            # acquiring a physical resource. It requires no later allocation.
            var custody = state.try_clone()
            root[].lock.lock()
            if root[].closing:
                root[].lock.unlock()
                raise MemoryError(MemoryError.Closed)
            root[].enqueue(custody^)
            root[].lock.unlock()
            try:
                if not root[].try_assign(pointer):
                    root[].admit_waiter(pointer, state)
            except error:
                root[].lock.lock()
                var removed = root[].remove_waiter(Int(pointer))
                root[].lock.unlock()
                _ = removed^
                raise error^
        else:
            root[].lock.lock()
            try:
                if root[].closing:
                    raise MemoryError(MemoryError.Closed)
                if case .some(resources) = root[].resources:
                    pointer[].resource = resources.try_checkout()
            except error:
                root[].lock.unlock()
                raise error^
            root[].lock.unlock()
        return PoolLease[Self.T, Self.E](
            unsafe_state=state^, unsafe_services=first_services^
        ), PoolLease[Self.T, Self.E](
            unsafe_state=published^, unsafe_services=second_services^
        )

    def waiting(self) -> Int:
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        var count = state[].wait_count
        state[].lock.unlock()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return count

    def _idle_count(self) -> Int:
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        var count = 0
        if case .some(resources) = state[].resources:
            var header = resources._unsafe_memory._unsafe_header
            var gate = _Gate(header)
            for index in range(header[].capacity):
                if (
                    _record(header, index)[].owners == 0
                    and _record(header, index)[].initialized
                ):
                    count += 1
            _ = gate^
        if state[].lifecycle:
            var header = state[]._unsafe_inventory_header()
            var index = state[].idle_head
            while index != -1:
                count += 1
                index = (
                    _data(header, index)
                    .unsafe_bitcast[_Entry[Self.T, Self.E]]()[]
                    .next_idle
                )
        state[].lock.unlock()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return count

    def capacity(self) -> Int:
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        var result = state[].limit
        state[].lock.unlock()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return result

    def size(self) -> Int:
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        var result = state[].populated
        state[].lock.unlock()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return result

    def capacity_policy(self) -> PoolCapacity:
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        var result = (
            PoolCapacity.unbounded() if state[].unbounded else PoolCapacity(
                bound=state[].limit
            )
        )
        state[].lock.unlock()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return result

    def _configure_capacity(
        self, capacity: Int, *, unbounded: Bool = False
    ) raises MemoryError:
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        if state[].closing:
            state[].lock.unlock()
            raise MemoryError(MemoryError.Closed)
        if (capacity < 1 and not unbounded) or not state[].lifecycle:
            state[].lock.unlock()
            raise MemoryError(MemoryError.InvalidLayout)
        var ceiling = 0
        if case .some(resources) = state[].lazy_resources:
            ceiling = resources.usage().capacity
        if state[].prepared and (unbounded or capacity > ceiling):
            state[].lock.unlock()
            raise MemoryError(MemoryError.CapacityExceeded, capacity, ceiling)
        state[].limit = Int.max if unbounded else capacity
        state[].unbounded = unbounded
        state[].lock.unlock()
        _ = self._unsafe_state
        _ = self._unsafe_services

    def begin_shutdown(self):
        """Close admission. shutdown_operation owns observation until settlement.
        """
        self._unsafe_state._unsafe_mut_pointer()[].begin_shutdown()
        _ = self._unsafe_state
        _ = self._unsafe_services

    def shutdown_settled(self) -> Bool:
        var settled = self._unsafe_state._unsafe_mut_pointer()[].settled()
        _ = self._unsafe_state
        _ = self._unsafe_services
        return settled

    def _admit_shutdown_observer(
        self,
    ) raises MemoryError -> Optional[_ShutdownObserver[Self.T, Self.E]]:
        var state = self._unsafe_state._unsafe_mut_pointer()
        if case .some(memory) = state[].lease_observers_memory:
            var token = memory.reserve[
                _ObservationIdentity[Self.T, Self.E]
            ]().initialize(
                _ObservationIdentity[Self.T, Self.E].shutdown(
                    self._unsafe_state.downgrade()
                )
            )
            var owner = self._unsafe_state.try_clone()
            state[].lock.lock()
            if state[].shutdown_observers >= state[].observer_limit:
                state[].lock.unlock()
                raise MemoryError(MemoryError.NoSlot)
            state[].shutdown_observers += 1
            state[].lock.unlock()
            return _ShutdownObserver[Self.T, Self.E](owner^, token^)
        _ = self._unsafe_services
        return None

    def shutdown_operation(
        self,
    ) raises MemoryError -> ShutdownOperation[Self.T, Self.E]:
        return ShutdownOperation[Self.T, Self.E](self.try_clone())


trait HasPoolScope(HasMemory, HasScope):
    """R selects both execution storage and the scope owning a pool claim."""

    pass


def _pool_memory_reason[
    E: Movable & Deinitable
](error: MemoryError) -> FailureReason[E]:
    if error.code == MemoryError.Closed:
        return FailureReason[E].defected(
            Defect.library(LibraryDefect.PoolClosed)
        )
    return FailureReason[E].refused(
        Refusal(error.requested, error.available, 0, error.code)
    )


def _refusal[
    E: Movable & Deinitable
](error: MemoryError) -> BoundedFailureReason[E, 0]:
    return BoundedFailureReason[E, 0].refused(
        Refusal(error.requested, error.available, 0, error.code)
    )


@fieldwise_init
struct _ScopedClaim[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var lease: PoolLease[Self.T, Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def into_lease(deinit self) -> PoolLease[Self.T, Self.E]:
        return self.lease^

    def __deinit__(deinit self):
        # Scope abandonment still invalidates published aliases. Destruction is
        # nonraising for prepared values, so it needs no asynchronous fallback.
        var status = self.lease.release()
        if not status.is_clean():
            var state = self.lease._unsafe_state._unsafe_mut_pointer()
            state[].lock.lock()
            state[].abandoned = True
            state[].lock.unlock()
            state[].owner._unsafe_mut_pointer()[].abandon_scope()
        _ = self.lease


def _release[
    T: Movable & Deinitable, E: Movable & Deinitable
](var claim: _ScopedClaim[T, E]) raises FailureReason[E]:
    var status = claim.lease.release()
    if not status.is_clean():
        raise FailureReason[E].defected(
            Defect.library(LibraryDefect.PoolReleaseDriverDropped)
        )


struct _LeaseFinalizer[
    T: Movable & Deinitable, DomainError: Movable & Deinitable
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Self.DomainError]
    var lease: PoolLease[Self.T, Self.DomainError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.DomainError]()

    def __init__(out self, var lease: PoolLease[Self.T, Self.DomainError]):
        self.lease = lease^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if not self.lease._try_release(context):
            return None
        var state = self.lease._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        var failure: Optional[Self.E] = None
        if state[].failure:
            failure = state[].failure.take()
        state[].lock.unlock()
        if failure:
            var root = state[].owner._unsafe_mut_pointer()
            root[].lock.lock()
            var retained = root[].remove_control(Int(state))
            root[].lock.unlock()
            _ = retained^
            return Outcome[NoneType, Self.E].failure(failure.take())
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.PoolReleaseDriverDropped)
        )

    def settle_driver_loss(mut self) -> Self.E:
        var state = self.lease._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        state[].abandoned = True
        state[].lock.unlock()
        state[].owner._unsafe_mut_pointer()[].abandon_scope()
        return self.driver_lost()


def _lease_finalizer[
    T: Movable & Deinitable, E: Movable & Deinitable
](
    var claim: _ScopedClaim[T, E],
    primary: PrimaryOutcome[E],
) -> _LeaseFinalizer[T, E]:
    return _LeaseFinalizer[T, E](claim^.into_lease())


def _combine_disposal[
    E: Movable & Deinitable
](
    var primary: FailureReason[E],
    var cleanup: FailureReason[E],
    mut reservation: Optional[PreparedCleanupReservation[E]],
) -> FailureReason[E]:
    var base: PrimaryOutcome[E]
    var children = CleanupCustody[E]()
    try:
        base = primary^.into_primary()
    except compound:
        base, children = compound^._take_parts()
    _retain_disposal_failure(children, cleanup^, reservation)
    return FailureReason[E].finalization_failed(
        Finalization[E](primary=base^, transferred_cleanups=children^)
    )


struct _Acquisition[T: Movable & Deinitable, DomainError: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = PoolLease[Self.T, Self.DomainError]
    comptime E = FailureReason[Self.DomainError]
    var lease: Optional[Self.A]
    var failure: Optional[Self.E]
    var dispose_value: Optional[Self.T]
    var phase: Int
    var completed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.DomainError]()

    def __init__(out self, var lease: Self.A):
        self.lease = lease^
        self.failure = None
        self.dispose_value = None
        self.phase = 0
        self.completed = False

    def __init__(out self, *, var refused: Self.E):
        self.lease = None
        self.failure = refused^
        self.dispose_value = None
        self.phase = 4
        self.completed = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.completed:
            return None
        if not self.lease:
            self.completed = True
            return Outcome[Self.A, Self.E].failure(self.failure.take())
        var control: Pointer[
            _LeaseState[Self.T, Self.DomainError], MutUnsafeUntrackedOrigin
        ]
        if case .some(lease) = self.lease:
            control = lease._unsafe_state._unsafe_mut_pointer()
        else:
            return None
        var root = control[].owner._unsafe_mut_pointer()
        var identity = Int(control)
        if not root[].lifecycle:
            if context.interrupted():
                if case .some(lease) = self.lease:
                    _ = lease.release()
                self.completed = True
                return Outcome[Self.A, Self.E].failure(Self.E.interrupted())
            self.completed = True
            return Outcome[Self.A, Self.E].success(self.lease.take())
        if not control[].lazy_resource:
            if context.interrupted():
                self.failure = Self.E.interrupted()
            else:
                try:
                    if not root[].try_assign(control):
                        return None
                except error:
                    self.failure = root[].context_failure(error)
            if self.failure:
                if case .some(lease) = self.lease:
                    if not lease._try_release(context):
                        return None
                self.completed = True
                return Outcome[Self.A, Self.E].failure(self.failure.take())
        var entry: Pointer[_Entry[Self.T, Self.DomainError], MutUnsafeUntrackedOrigin]
        if case .some(resource) = control[].lazy_resource:
            entry = Pointer[
                _Entry[Self.T, Self.DomainError], MutUnsafeUntrackedOrigin
            ](unsafe_from_address=resource.address())
        else:
            return None
        while True:
            if self.phase == 0:
                if context.interrupted():
                    self.failure = Self.E.interrupted()
                    self.phase = 4
                else:
                    self.phase = 2 if entry[].value else 1
                    if self.phase == 2:
                        if case .some(ttl) = root[].idle_ttl:
                            if case .some(lifecycle) = root[].lifecycle:
                                var now = lifecycle[].now()
                                if not (now < entry[].idle_since):
                                    try:
                                        var elapsed = now.checked_sub(
                                            entry[].idle_since
                                        )
                                        if not (elapsed < ttl):
                                            self.phase = 3
                                    except _:
                                        pass
            if self.phase == 1:
                root[].lock.lock()
                if not control[].creating:
                    if root[].populated + root[].creating >= root[].limit:
                        root[].lock.unlock()
                        if context.interrupted():
                            self.failure = Self.E.interrupted()
                            self.phase = 4
                            continue
                        return None
                    root[].creating += 1
                    control[].creating = True
                root[].lock.unlock()
                if not entry[].cleanup and not root[].cleanup_config:
                    try:
                        if case .some(memory) = root[].controls:
                            entry[].cleanup = PreparedCleanupReservation[
                                Self.DomainError
                            ](memory.reserve[CleanupRecord[Self.DomainError]]())
                    except error:
                        self.failure = root[].context_failure(error)
                        self.phase = 4
                        continue
                if not entry[].recovery_cleanup and not root[].cleanup_config:
                    try:
                        if case .some(memory) = root[].controls:
                            entry[].recovery_cleanup = (
                                PreparedCleanupReservation[Self.DomainError](
                                    memory.reserve[
                                        CleanupRecord[Self.DomainError]
                                    ]()
                                )
                            )
                    except error:
                        self.failure = root[].context_failure(error)
                        self.phase = 4
                        continue
                if not entry[].disposal and not entry[].independent_disposal:
                    if case .some(ref lifecycle) = root[].lifecycle:
                        var admitted = lifecycle[].admit_disposal(context)
                        try:
                            entry[].disposal = admitted^.take()
                        except reason:
                            self.failure = reason^
                            self.phase = 4
                            continue
                var result: Optional[Outcome[Self.T, Self.E]] = None
                if case .some(ref lifecycle) = root[].lifecycle:
                    # Preserve an actual terminal T while leaving the user's
                    # creation cancellation checkpoints active.
                    var saved = context._preserve_terminal_success
                    context._preserve_terminal_success = True
                    if context.interrupted():
                        lifecycle[].request_interrupt(identity)
                    result = lifecycle[].poll_create(identity, context)
                    context._preserve_terminal_success = saved
                if not result:
                    return None
                try:
                    entry[].value = result.take().take()
                    root[].lock.lock()
                    root[].creating -= 1
                    root[].populated += 1
                    control[].creating = False
                    root[].lock.unlock()
                    self.phase = 5
                except failure:
                    self.failure = failure^
                    self.phase = 4
            if self.phase == 2:
                var pointer: Pointer[Self.T, ImmUnsafeUntrackedOrigin]
                if case .some(value) = entry[].value:
                    pointer = Pointer[Self.T, ImmUnsafeUntrackedOrigin](
                        unsafe_from_address=Int(Pointer(to=value))
                    )
                else:
                    self.phase = 1
                    continue
                var result: Optional[Outcome[Bool, Self.E]] = None
                if case .some(ref lifecycle) = root[].lifecycle:
                    if context.interrupted():
                        lifecycle[].request_interrupt(identity)
                    result = lifecycle[].poll_validate(
                        identity, pointer, context
                    )
                if not result:
                    return None
                try:
                    self.phase = 5 if result.take().take() else 3
                except failure:
                    self.failure = failure^
                    self.phase = 3
            if self.phase == 3:
                if entry[].value:
                    self.dispose_value = entry[].value.take()
                var result: Optional[Outcome[NoneType, Self.E]] = None
                if case .some(ref lifecycle) = root[].lifecycle:
                    context.mask_depth += 1
                    if case .some(ref frame) = entry[].independent_disposal:
                        result = frame.poll(self.dispose_value, context)
                    elif case .some(ref frame) = entry[].disposal:
                        result = lifecycle[].poll_admitted_disposal(
                            frame, self.dispose_value, context
                        )
                    else:
                        result = Outcome[NoneType, Self.E].failure(
                            Self.E.refused(
                                Refusal(
                                    0, 0, 0, MemoryError.UnsupportedRunContract
                                )
                            )
                        )
                    context.mask_depth -= 1
                if not result:
                    return None
                try:
                    _ = result.take().take()
                except failure:
                    if self.failure:
                        if control[].cleanup:
                            self.failure = _combine_disposal(
                                self.failure.take(), failure^, control[].cleanup
                            )
                        else:
                            self.failure = _combine_disposal(
                                self.failure.take(), failure^, entry[].cleanup
                            )
                    else:
                        self.failure = failure^
                if entry[].independent_disposal:
                    var independent = entry[].independent_disposal.take()
                    _ = independent^
                if entry[].disposal:
                    var finished = entry[].disposal.take()
                    _ = finished^
                _ = self.dispose_value^
                self.dispose_value = None
                root[].lock.lock()
                root[].populated -= 1
                root[].lock.unlock()
                if self.failure:
                    self.phase = 4
                    continue
                root[].lock.lock()
                if root[].closing:
                    root[].lock.unlock()
                    self.failure = Self.E.defected(
                        Defect.library(LibraryDefect.PoolClosed)
                    )
                    self.phase = 4
                    continue
                var returned = control[].lazy_resource.take()
                root[].checked_out -= 1
                if control[].authority:
                    var old_authority = control[].authority.take()
                    _ = old_authority^
                control[].cleanup = None
                control[].recovery_cleanup = None
                var custody = root[].remove_control(identity)
                root[].enqueue(custody.take())
                root[].lock.unlock()
                _ = returned^
                self.phase = 0
                try:
                    if not root[].try_assign(control):
                        if case .some(lease) = self.lease:
                            root[].admit_waiter(control, lease._unsafe_state)
                except error:
                    self.failure = root[].context_failure(error)
                    self.phase = 4
                    continue
                return None
            if self.phase == 4:
                if case .some(lease) = self.lease:
                    if not lease._try_release(context):
                        return None
                self.completed = True
                return Outcome[Self.A, Self.E].failure(self.failure.take())
            if self.phase == 5:
                root[].lock.lock()
                var closing = root[].closing
                root[].lock.unlock()
                if context.interrupted() or closing:
                    self.failure = Self.E.interrupted() if context.interrupted() else Self.E.defected(
                        Defect.library(LibraryDefect.PoolClosed)
                    )
                    self.phase = 3
                    continue
                if root[].cleanup_config:
                    control[].recovery_cleanup = None
                self.completed = True
                return Outcome[Self.A, Self.E].success(self.lease.take())

    def request_interrupt(mut self):
        if case .some(lease) = self.lease:
            var state = lease._unsafe_state._unsafe_mut_pointer()
            ref owner = state[].owner._unsafe_mut_pointer()[]
            if case .some(ref lifecycle) = owner.lifecycle:
                lifecycle[].request_interrupt(Int(state))

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.PoolResourceDropped)
        )

    def settle_driver_loss(mut self) -> Self.E:
        self.completed = True
        if case .some(lease) = self.lease:
            var state = lease._unsafe_state._unsafe_mut_pointer()
            var root = state[].owner._unsafe_mut_pointer()
            var command = 0
            if case .some(lifecycle) = root[].lifecycle:
                command = lifecycle[].active_command(Int(state))
            state[].lock.lock()
            state[].abandoned = True
            state[].ending = True
            state[].acquire_phase = command
            if self.failure:
                state[].failure = self.failure.take()
                state[].failed = True
            if command == 3:
                state[].disposing = True
                if self.dispose_value:
                    state[].dispose_value = self.dispose_value.take()
                if case .some(resource) = state[].lazy_resource:
                    var entry = Pointer[
                        _Entry[Self.T, Self.DomainError], MutUnsafeUntrackedOrigin
                    ](unsafe_from_address=resource.address())
                    if entry[].cleanup:
                        state[].cleanup = entry[].cleanup.take()
                    if entry[].recovery_cleanup:
                        state[].recovery_cleanup = (
                            entry[].recovery_cleanup.take()
                        )
            state[].lock.unlock()
            root[].abandon_scope()
        return self.driver_lost()

    def __deinit__(deinit self):
        if not self.completed and self.lease:
            _ = self.settle_driver_loss()


def _acquire_factory[
    T: Movable & Deinitable, R: HasPoolScope
](pool: Pool[T, R.E], mut env: R,) -> _Acquisition[T, R.E]:
    var publication: Optional[PoolLease[T, R.E]] = None
    var controls: PreparedMemory
    try:
        controls = env.memory().try_clone()
    except error:
        return _Acquisition[T, R.E](refused=_pool_memory_reason[R.E](error))

    def checkout() raises FailureReason[
        R.E
    ] {pool, controls, mut publication} -> _ScopedClaim[T, R.E]:
        try:
            var scoped, published = pool._unsafe_admit_pair(controls)
            publication = published^
            return _ScopedClaim[T, R.E](scoped^)
        except error:
            raise pool._unsafe_state.value().context_failure(error)

    try:
        if pool._unsafe_state.value().lifecycle:
            _ = env.scope().acquire_pending[
                _ScopedClaim[T, R.E],
                type_of(checkout),
                _LeaseFinalizer[T, R.E],
                _lease_finalizer[T, R.E],
            ](controls, checkout)
        else:
            _ = env.scope().acquire_reason[_ScopedClaim[T, R.E]](
                controls, checkout, _release[T, R.E]
            )
    except reason:
        return _Acquisition[T, R.E](
            refused=pool._unsafe_state.value().admission_failure(reason^)
        )
    return _Acquisition[T, R.E](publication.take())


def acquire[
    T: Movable & Deinitable,
    R: HasPoolScope,
    on_memory: def(MemoryError) thin -> R.E,
](pool: Pool[T, R.E], mut construction: PreparedMemory) -> Effect[
    PoolLease[T, R.E], R.E, R
]:
    """Admit scoped cleanup before lazy creation or idle validation starts."""
    try:
        var captured = pool.try_clone()
        return Effect[PoolLease[T, R.E], R.E, R].pending_reason[
            Pool[T, R.E],
            _Acquisition[T, R.E],
            _acquire_factory[T, R],
            on_memory,
        ](captured^, construction)
    except error:
        return Effect[PoolLease[T, R.E], R.E, R].refused(error^, on_memory)


struct ShutdownOperation[
    T: Movable & Deinitable, DomainError: Movable & Deinitable
](PendingOperation, UnsafeAuditedCapture):
    """Close once, then settle only after every physical checkout has returned.

    Cancellation after first poll does not abandon accepted shutdown. Drivers
    may retire this observer; closed admission and resource owners still ensure
    each outstanding return disposes its value. Pre-start masking is not supplied
    by this operation; the Effect graph's mask role remains a separate contract.
    """

    comptime A = PoolEndStatus
    comptime E = BoundedFailureReason[Self.DomainError, 0]
    var pool: Optional[Pool[Self.T, Self.DomainError]]
    var refusal: Optional[MemoryError]
    var started: Bool
    var completed: Bool
    var observer: Optional[_ShutdownObserver[Self.T, Self.DomainError]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()
        require_owned_capture[Self.DomainError]()

    def __init__(out self, var pool: Pool[Self.T, Self.DomainError]):
        self.pool = pool^
        self.refusal = None
        self.started = False
        self.completed = False
        self.observer = None

    def __init__(out self, *, var refused: MemoryError):
        self.pool = None
        self.refusal = refused^
        self.started = False
        self.completed = False
        self.observer = None

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.completed:
            return None
        if self.refusal:
            self.completed = True
            var error = self.refusal.take()
            return Outcome[Self.A, Self.E].failure(
                BoundedFailureReason[Self.DomainError, 0].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        guard case .some(pool) = self.pool else:
            return None
        if not self.started:
            pool.begin_shutdown()
            self.started = True
        var state = pool._unsafe_state._unsafe_mut_pointer()
        if state[].poll_shutdown(context):
            self.completed = True
            self.observer = None
            return Outcome[Self.A, Self.E].success(
                PoolEndStatus(
                    PoolEndStatus.Failed if state[].failed else PoolEndStatus.Clean
                )
            )
        if not self.observer:
            try:
                self.observer = pool._admit_shutdown_observer()
            except error:
                self.completed = True
                return Outcome[Self.A, Self.E].failure(
                    state[].bounded_context_failure(error)
                )
        return None

    def cancelled(self) -> Self.E:
        return BoundedFailureReason[Self.DomainError, 0].interrupted()

    def driver_lost(self) -> Self.E:
        return BoundedFailureReason[Self.DomainError, 0].defected(
            Defect.library(LibraryDefect.PoolShutdownDriverDropped)
        )


def _shutdown_factory[
    T: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](pool: Pool[T, E], mut env: R) -> ShutdownOperation[T, E]:
    try:
        return pool.shutdown_operation()
    except error:
        return ShutdownOperation[T, E](refused=error^)


def shutdown[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](pool: Pool[T, E], mut construction: PreparedMemory) -> Effect[
    PoolEndStatus, E, R
]:
    """Lazy canonical shutdown, pending until all existing claims retire.

    Accepted shutdown remains owned across cancellation. Pre-start masking and
    cancellation of its terminal success follow the current graph mask contract.
    """
    try:
        var captured = pool.try_clone()
        var recipe = Effect[PoolEndStatus, E, R].pending_bounded[
            Pool[T, E],
            ShutdownOperation[T, E],
            0,
            _shutdown_factory[T, E, R],
            on_memory,
        ](captured^, construction)
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[PoolEndStatus, E, R].refused(error^, on_memory)


struct ReleaseOperation[
    T: Movable & Deinitable, DomainError: Movable & Deinitable
](PendingOperation, UnsafeAuditedCapture):
    """Observe one canonical return without blocking on another return driver.
    """

    comptime A = PoolEndStatus
    comptime E = BoundedFailureReason[Self.DomainError, 0]
    var lease: Optional[PoolLease[Self.T, Self.DomainError]]
    var refusal: Optional[MemoryError]
    var completed: Bool
    var discard: Bool
    var observer: Optional[_LeaseObserver[Self.T, Self.DomainError]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()
        require_owned_capture[Self.DomainError]()

    def __init__(
        out self,
        var lease: PoolLease[Self.T, Self.DomainError],
        *,
        discard: Bool = False,
    ):
        self.lease = lease^
        self.refusal = None
        self.completed = False
        self.observer = None
        self.discard = discard

    def __init__(out self, *, var refused: MemoryError):
        self.lease = None
        self.refusal = refused^
        self.completed = False
        self.observer = None
        self.discard = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.completed:
            return None
        if self.refusal:
            self.completed = True
            return Outcome[Self.A, Self.E].failure(
                _refusal[Self.DomainError](self.refusal.take())
            )
        if case .some(lease) = self.lease:
            if lease._try_release(context, discard=self.discard):
                self.completed = True
                self.observer = None
                var failed = lease._unsafe_state.value().failed
                return Outcome[Self.A, Self.E].success(
                    PoolEndStatus(
                        PoolEndStatus.Failed if failed else PoolEndStatus.Clean
                    )
                )
            if not self.observer:
                try:
                    self.observer = lease._admit_observer()
                except error:
                    self.completed = True
                    return Outcome[Self.A, Self.E].failure(
                        lease._unsafe_state.value()
                        .owner.value()
                        .bounded_context_failure(error)
                    )
        return None

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.PoolReleaseDriverDropped)
        )


def _release_factory[
    T: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](lease: PoolLease[T, E], mut env: R) -> ReleaseOperation[T, E]:
    try:
        return lease.release_operation()
    except error:
        return ReleaseOperation[T, E](refused=error^)


def release[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](lease: PoolLease[T, E], mut construction: PreparedMemory) -> Effect[
    PoolEndStatus, E, R
]:
    """Lazy protected release joining the scope's canonical return state."""
    try:
        var captured = lease.try_clone()
        var recipe = Effect[PoolEndStatus, E, R].pending_bounded[
            PoolLease[T, E],
            ReleaseOperation[T, E],
            0,
            _release_factory[T, E, R],
            on_memory,
        ](captured^, construction)
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[PoolEndStatus, E, R].refused(error^, on_memory)


@fieldwise_init
struct _PoolClaim[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var pool: Pool[Self.T, Self.E]

    def into_pool(deinit self) -> Pool[Self.T, Self.E]:
        return self.pool^

    def __deinit__(deinit self):
        self.pool._unsafe_state._unsafe_mut_pointer()[].abandon_scope()
        _ = self.pool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()


struct _ShutdownFinalizer[
    T: Movable & Deinitable, DomainError: Movable & Deinitable
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Self.DomainError]
    var pool: Pool[Self.T, Self.DomainError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.DomainError]()

    def __init__(out self, var pool: Pool[Self.T, Self.DomainError]):
        self.pool = pool^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        var state = self.pool._unsafe_state._unsafe_mut_pointer()
        if not state[].poll_shutdown(context):
            return None
        if case .some(var reason) = state[].take_shutdown_reason():
            return Outcome[NoneType, Self.E].failure(reason^)
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.PoolShutdownDriverDropped)
        )

    def settle_driver_loss(mut self) -> Self.E:
        self.pool._unsafe_state._unsafe_mut_pointer()[].abandon_scope()
        _ = self.pool
        return self.driver_lost()


def _shutdown_finalizer[
    T: Movable & Deinitable, E: Movable & Deinitable
](
    var claim: _PoolClaim[T, E],
    primary: PrimaryOutcome[E],
) -> _ShutdownFinalizer[T, E]:
    return _ShutdownFinalizer[T, E](claim^.into_pool())


@fieldwise_init
struct _MakeCapture[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    LifeR: HasMemory & Deinitable,
    Tag: AnyType,
    Validate: def(T) -> Effect[Bool, E, LifeR],
    Dispose: def(var T) -> Effect[NoneType, E, LifeR],
](Movable, UnsafeAuditedCapture):
    var resources: Optional[SlotPool[_Entry[Self.T, Self.E]]]
    var controls: PreparedMemory
    var environment: Optional[Self.LifeR]
    var create: Optional[SharedSlot[Effect[Self.T, Self.E, Self.LifeR]]]
    var validate: Optional[Self.Validate]
    var dispose: Optional[Self.Dispose]

    def construct(mut self) raises MemoryError -> Pool[Self.T, Self.E]:
        var resources = self.resources.take()
        var environment = self.environment.take()
        var create = self.create.take()
        var validate = self.validate.take()
        var dispose = self.dispose.take()
        var result = Pool[Self.T, Self.E]._prepare_lazy(
            resources^,
            self.controls,
            environment^,
            create^,
            validate^,
            dispose^,
        )
        return result^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Inventory owns physical preparation authority; Tag is only its key.
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.LifeR]()
        require_owned_capture[Self.Validate]()
        require_owned_capture[Self.Dispose]()


def _make_apply[
    T: Movable & Deinitable,
    LifeR: HasMemory & Deinitable,
    RunR: HasPoolScope,
    Tag: AnyType,
    Validate: def(T) -> Effect[Bool, RunR.E, LifeR],
    Dispose: def(var T) -> Effect[NoneType, RunR.E, LifeR],
](
    var capture: _MakeCapture[T, RunR.E, LifeR, Tag, Validate, Dispose],
    mut env: RunR,
) -> Outcome[Pool[T, RunR.E], FailureReason[RunR.E]]:
    var registration_memory: PreparedMemory
    try:
        registration_memory = capture.controls.try_clone()
    except error:
        return Outcome[Pool[T, RunR.E], FailureReason[RunR.E]].failure(
            FailureReason[RunR.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )
    var pool: Pool[T, RunR.E]
    try:
        pool = capture.construct()
    except error:
        return Outcome[Pool[T, RunR.E], FailureReason[RunR.E]].failure(
            FailureReason[RunR.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )

    return _install_pool[T, RunR](pool^, registration_memory, env)


def _install_pool[
    T: Movable & Deinitable, RunR: HasPoolScope
](
    var pool: Pool[T, RunR.E],
    registration_memory: PreparedMemory,
    mut env: RunR,
) -> Outcome[Pool[T, RunR.E], FailureReason[RunR.E]]:
    def construct() raises FailureReason[
        RunR.E
    ] {pool} -> _PoolClaim[T, RunR.E]:
        try:
            return _PoolClaim[T, RunR.E](pool.try_clone())
        except error:
            raise pool._unsafe_state.value().context_failure(error)

    try:
        _ = env.scope().acquire_pending[
            _PoolClaim[T, RunR.E],
            type_of(construct),
            _ShutdownFinalizer[T, RunR.E],
            _shutdown_finalizer[T, RunR.E],
        ](registration_memory, construct)
    except reason:
        return Outcome[Pool[T, RunR.E], FailureReason[RunR.E]].failure(
            pool._unsafe_state.value().admission_failure(reason^)
        )
    return Outcome[Pool[T, RunR.E], FailureReason[RunR.E]].success(pool^)


@fieldwise_init
struct _ReadyPoolCapture[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var pool: Optional[Pool[Self.T, Self.E]]
    var registration_memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()


def _install_ready_pool[
    T: Movable & Deinitable, RunR: HasPoolScope
](
    var capture: _ReadyPoolCapture[T, RunR.E],
    mut env: RunR,
) -> Outcome[
    Pool[T, RunR.E], FailureReason[RunR.E]
]:
    var pool = capture.pool.take()
    return _install_pool[T, RunR](pool^, capture.registration_memory, env)


def _pool_installation[
    T: Movable & Deinitable,
    RunR: HasPoolScope,
    on_memory: def(MemoryError) thin -> RunR.E,
](
    var pool: Pool[T, RunR.E],
    controls: PreparedMemory,
    mut construction: PreparedMemory,
) -> Effect[Pool[T, RunR.E], RunR.E, RunR]:
    """Install an already admitted empty inventory before any business work."""
    try:
        var captured = _ReadyPoolCapture[T, RunR.E](pool^, controls.try_clone())
        return Effect[Pool[T, RunR.E], RunR.E, RunR]._unsafe_leaf_once_reason[
            _ReadyPoolCapture[T, RunR.E],
            _install_ready_pool[T, RunR],
            on_memory,
        ](captured^, construction)
    except error:
        return Effect[Pool[T, RunR.E], RunR.E, RunR].refused(error^, on_memory)


def make[
    T: Movable & Deinitable,
    LifeR: HasMemory & Deinitable,
    RunR: HasPoolScope,
    Tag: AnyType,
    Validate: def(T) -> Effect[Bool, RunR.E, LifeR],
    Dispose: def(var T) -> Effect[NoneType, RunR.E, LifeR],
    on_memory: def(MemoryError) thin -> RunR.E,
](
    var region: Region[Tag],
    controls: PreparedMemory,
    var environment: LifeR,
    var create: Effect[T, RunR.E, LifeR],
    var validate: Validate,
    var dispose: Dispose,
    mut construction: PreparedMemory,
) -> Effect[Pool[T, RunR.E], RunR.E, RunR]:
    """Cold owning pool installation with an explicitly owned lifecycle R.

    The selected scope must support suspending releases. All inventory, policy,
    environment and disposal diagnostics are admitted before publication. Business
    creation starts at acquisition, and idle values are validated before reuse.
    """
    comptime Capture = _MakeCapture[T, RunR.E, LifeR, Tag, Validate, Dispose]
    Capture.audit_capture()
    Effect[Pool[T, RunR.E], RunR.E, RunR].audit_capture()
    var selected: PreparedMemory
    try:
        selected = controls.try_clone()
    except error:
        return Effect[Pool[T, RunR.E], RunR.E, RunR].refused(error^, on_memory)
    var resources: SlotPool[_Entry[T, RunR.E]]
    var recipe_owner: SharedSlot[Effect[T, RunR.E, LifeR]]

    def empty(index: Int) raises MemoryError {controls} -> _Entry[T, RunR.E]:
        var cleanup = controls.reserve[CleanupRecord[RunR.E]]()
        var recovery = controls.reserve[CleanupRecord[RunR.E]]()
        return _Entry[T, RunR.E](cleanup^, recovery^)

    try:
        var recipe_slot = controls.reserve[Effect[T, RunR.E, LifeR]]()
        recipe_owner = recipe_slot^.initialize(create^).share()
        resources = region^.prepare_pool[_Entry[T, RunR.E]](empty)
    except error:
        return Effect[Pool[T, RunR.E], RunR.E, RunR].refused(error^, on_memory)
    var capture = Capture(
        resources^, selected^, environment^, recipe_owner^, validate^, dispose^
    )
    return Effect[Pool[T, RunR.E], RunR.E, RunR]._unsafe_leaf_once_reason[
        Capture, _make_apply[T, LifeR, RunR, Tag, Validate, Dispose], on_memory
    ](capture^, construction)


@fieldwise_init
struct _CapacityCapture[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var pool: Pool[Self.T, Self.E]
    var target: Int
    var unbounded: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()


struct CapacityOperation[
    T: Movable & Deinitable, DomainError: Movable & Deinitable
](PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[Self.DomainError]
    var pool: Optional[Pool[Self.T, Self.DomainError]]
    var target: Int
    var unbounded: Bool
    var started: Bool
    var failure: Optional[Self.E]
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
        *,
        unbounded: Bool = False,
    ):
        self.pool = pool^
        self.target = target
        self.unbounded = unbounded
        self.started = False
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
        guard case .some(pool) = self.pool else:
            return None
        if not self.started:
            try:
                pool._configure_capacity(self.target, unbounded=self.unbounded)
            except error:
                self.completed = True
                return Outcome[NoneType, Self.E].failure(
                    pool._unsafe_state.value().context_failure(error)
                )
            self.started = True
        self.completed = True
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _capacity_factory[
    T: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _CapacityCapture[T, E], mut env: R,) -> CapacityOperation[T, E]:
    try:
        return CapacityOperation[T, E](
            capture.pool.try_clone(),
            capture.target,
            unbounded=capture.unbounded,
        )
    except error:
        return CapacityOperation[T, E](
            None,
            capture.target,
            FailureReason[E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            ),
        )


def set_capacity[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](
    pool: Pool[T, E], capacity: PoolCapacity, mut construction: PreparedMemory
) -> Effect[NoneType, E, R]:
    try:
        var capture = _CapacityCapture[T, E](
            pool.try_clone(),
            capacity.bound.or_else(0),
            not Bool(capacity.bound),
        )
        return Effect[NoneType, E, R].pending_reason[
            _CapacityCapture[T, E],
            CapacityOperation[T, E],
            _capacity_factory[T, E, R],
            on_memory,
        ](capture^, construction)
    except error:
        return Effect[NoneType, E, R].refused(error^, on_memory)


def set_capacity[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](pool: Pool[T, E], capacity: Int, mut construction: PreparedMemory) -> Effect[
    NoneType, E, R
]:
    """Change the configured resource bound without growing prepared backing."""
    try:
        var capture = _CapacityCapture[T, E](pool.try_clone(), capacity, False)
        return Effect[NoneType, E, R].pending_reason[
            _CapacityCapture[T, E],
            CapacityOperation[T, E],
            _capacity_factory[T, E, R],
            on_memory,
        ](capture^, construction)
    except error:
        return Effect[NoneType, E, R].refused(error^, on_memory)


def _discard_factory[
    T: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](lease: PoolLease[T, E], mut env: R,) -> ReleaseOperation[T, E]:
    try:
        return lease.discard_operation()
    except error:
        return ReleaseOperation[T, E](refused=error^)


def discard[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](lease: PoolLease[T, E], mut construction: PreparedMemory) -> Effect[
    PoolEndStatus, E, R
]:
    """End one claim and dispose its resource; lazy pools recreate on demand."""
    try:
        var captured = lease.try_clone()
        var recipe = Effect[PoolEndStatus, E, R].pending_bounded[
            PoolLease[T, E],
            ReleaseOperation[T, E],
            0,
            _discard_factory[T, E, R],
            on_memory,
        ](captured^, construction)
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[PoolEndStatus, E, R].refused(error^, on_memory)
