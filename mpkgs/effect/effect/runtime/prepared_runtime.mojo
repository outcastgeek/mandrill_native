"""Prepared runtime construction pools, run plans, drivers, outputs, and reservations."""
from std.sys import size_of, align_of
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, Exit, HasMemory
from ..core.outcome import FailureReason, Outcome, Defect, LibraryDefect
from ..memory.layout import MemoryLayout
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    Reservation,
    SharedSlot,
    SlotLease,
    _checked_add,
    _checked_mul,
)
from ..memory.frames import RunFrames
from .async_run import RunDriver, RunObserver, EffectOperation
from .native_context import FutureContext
from .poll import PendingOperation, RunContext


# ---------------------------------------------------------------------------
# Construction pool & site reservation types
# ---------------------------------------------------------------------------


@fieldwise_init
struct ConstructionShape(Copyable, ImplicitlyCopyable, Movable):
    """Layout and slot count for a prepared construction site."""

    var slots: Int
    var slot_bytes: Int
    var alignment: Int

    def storage_bytes(self) raises MemoryError -> Int:
        return PreparedMemory.storage_bytes(
            self.slots, self.slot_bytes, self.alignment
        )


@fieldwise_init
struct ConstructionSite[T: Movable & Deinitable, key: Int = 0](
    Movable, UnsafeAuditedCapture
):
    """Typed site handle identifying a prepared construction slot."""

    var _slot: SlotLease[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def value(ref self) -> ref[self] Self.T:
        return self._slot.value()

    def into_slot(deinit self) -> SlotLease[Self.T]:
        return self._slot^


@fieldwise_init
struct ConstructionVacancy[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Pre-reserved slot vacancy initialized before exposing a constructed value.
    """

    var _reservation: Reservation[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def initialize[
        key: Int = 0
    ](deinit self, var value: Self.T) -> ConstructionSite[Self.T, key]:
        return ConstructionSite[Self.T, key](
            self._reservation^.initialize(value^)
        )


struct _ConstructionPoolRegion:
    pass


@fieldwise_init
struct PreparedConstructionPool(Movable, UnsafeAuditedCapture):
    """Startup-prepared construction memory backing typed site reservations."""

    var _memory: PreparedMemory
    var _shape: ConstructionShape

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def prepare(
        plan: MemoryPlan, shape: ConstructionShape
    ) raises MemoryError -> Self:
        _ = shape.storage_bytes()
        var region = plan.partition(
            Partition[_ConstructionPoolRegion](
                shape.slots, shape.slot_bytes, shape.alignment
            )
        )
        return Self(region._memory.try_clone(), shape)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._memory.try_clone(), self._shape)

    def reserve[
        T: Movable & Deinitable
    ](self) raises MemoryError -> ConstructionVacancy[T]:
        require_owned_capture[T]()
        return ConstructionVacancy[T](self._memory.reserve[T]())

    def memory(ref self) -> ref[self] PreparedMemory:
        return self._memory

    def shape(self) -> ConstructionShape:
        return self._shape


# ---------------------------------------------------------------------------
# ReservedOnce & Output owner reservations
# ---------------------------------------------------------------------------


@fieldwise_init
struct ReservedOnceReservation[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Physical reservation for a single-use owned payload."""

    var _reservation: Reservation[Optional[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def initialize(deinit self, var value: Self.T) -> ReservedOnce[Self.T]:
        return ReservedOnce[Self.T](
            self._reservation^.initialize(Optional(value^)).share()
        )


@fieldwise_init
struct ReservedOnce[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Single-consumption R-owned value slot."""

    var _slot: SharedSlot[Optional[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    @staticmethod
    def reserve(
        memory: PreparedMemory,
    ) raises MemoryError -> ReservedOnceReservation[Self.T]:
        return ReservedOnceReservation[Self.T](
            memory.reserve[Optional[Self.T]]()
        )

    def take(mut self) -> Optional[Self.T]:
        var ptr = self._slot._unsafe_mut_pointer()
        if ptr[]:
            return ptr[].take()
        return None


@fieldwise_init
struct ReservedOutputOrigins(Copyable, ImplicitlyCopyable, Movable):
    """Count of reserved output origins in a prepared run cohort."""

    var count: Int


@fieldwise_init
struct PreparedUnitCohorts(Copyable, ImplicitlyCopyable, Movable):
    """Unit cohort sizing for prepared contextual future reservations."""

    var cohorts: Int
    var items_per_cohort: Int


@fieldwise_init
struct PreparedContextualFutureLayouts(Copyable, ImplicitlyCopyable, Movable):
    """Pending-frame and completion-frame layouts for contextual prepared futures.
    """

    var pending_frame: MemoryLayout
    var completion_frame: MemoryLayout

    @staticmethod
    def for_types[
        F: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
    ]() -> Self:
        return Self(MemoryLayout.of[F](), MemoryLayout.of[Exit[A, E]]())


@fieldwise_init
struct PreparedContextualFutureReservation[
    A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """Pre-reserved completion cell and work memory for a contextual native future.
    """

    var _output: Reservation[Exit[Self.A, Self.E]]
    var _memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def reserve(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(memory.reserve[Exit[Self.A, Self.E]](), memory.try_clone())

    def finish(
        deinit self, var exit: Exit[Self.A, Self.E]
    ) -> PreparedOutput[Self.A, Self.E]:
        return PreparedOutput[Self.A, Self.E](
            self._output^.initialize(exit^).share()
        )


@fieldwise_init
struct PreparedOutputOwnerView[
    A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """Read-only owner handle observing a settled prepared output cell."""

    var _slot: SharedSlot[Exit[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def value(self) -> ref[self._slot] Exit[Self.A, Self.E]:
        return self._slot.value()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._slot.try_clone())


@fieldwise_init
struct PreparedOutputOwnerReservation[
    A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """Physical reservation for a prepared output owner cell."""

    var _reservation: Reservation[Exit[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def initialize(
        deinit self, var outcome: Exit[Self.A, Self.E]
    ) -> PreparedOutput[Self.A, Self.E]:
        return PreparedOutput[Self.A, Self.E](
            self._reservation^.initialize(outcome^).share()
        )


@fieldwise_init
struct PreparedOutput[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Retained terminal output cell of a prepared run."""

    var _slot: SharedSlot[Exit[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def reserve(
        memory: PreparedMemory,
    ) raises MemoryError -> PreparedOutputOwnerReservation[Self.A, Self.E]:
        return PreparedOutputOwnerReservation[Self.A, Self.E](
            memory.reserve[Exit[Self.A, Self.E]]()
        )

    def view(
        self,
    ) raises MemoryError -> PreparedOutputOwnerView[Self.A, Self.E]:
        return PreparedOutputOwnerView[Self.A, Self.E](self._slot.try_clone())

    def exit(self) -> ref[self._slot] Exit[Self.A, Self.E]:
        return self._slot.value()


# ---------------------------------------------------------------------------
# Prepared Run, Plan, Demand, Driver, Invocation, Native Admission & Leased Run
# ---------------------------------------------------------------------------


@fieldwise_init
struct PreparedRunDemand(Copyable, ImplicitlyCopyable, Movable):
    """Declared storage demand for a prepared run."""

    var work_slots: Int
    var work_slot_bytes: Int
    var cleanup_slots: Int
    var cleanup_slot_bytes: Int

    def storage_bytes(self) raises MemoryError -> Int:
        var w = PreparedMemory.storage_bytes(
            self.work_slots, self.work_slot_bytes, CACHE_LINE_ALIGNMENT
        )
        var c = PreparedMemory.storage_bytes(
            self.cleanup_slots, self.cleanup_slot_bytes, CACHE_LINE_ALIGNMENT
        )
        return _checked_add(w, c)


struct _RunWorkRegion:
    pass


struct _RunCleanupRegion:
    pass


@fieldwise_init
struct PreparedRunPlan(Movable, UnsafeAuditedCapture):
    """Startup-prepared work and cleanup frame authorities for prepared runs."""

    var frames: RunFrames
    var demand: PreparedRunDemand

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def prepare(
        plan: MemoryPlan, demand: PreparedRunDemand
    ) raises MemoryError -> Self:
        _ = demand.storage_bytes()
        var work = plan.partition(
            Partition[_RunWorkRegion](
                demand.work_slots, demand.work_slot_bytes, CACHE_LINE_ALIGNMENT
            )
        )
        var cleanup = plan.partition(
            Partition[_RunCleanupRegion](
                demand.cleanup_slots,
                demand.cleanup_slot_bytes,
                CACHE_LINE_ALIGNMENT,
            )
        )
        return Self(
            RunFrames(work._memory.try_clone(), cleanup._memory.try_clone()),
            demand,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.frames.try_clone(), self.demand)


@fieldwise_init
struct PreparedRunContext(Movable):
    """Prepared execution context carrying RunContext and RunFrames."""

    var context: RunContext
    var frames: RunFrames

    @staticmethod
    def new(frames: RunFrames) raises MemoryError -> Self:
        return Self(RunContext(), frames.try_clone())


comptime PreparedDriver[Op: PendingOperation] = RunDriver[Op]
comptime PreparedOwnedDriver[Op: PendingOperation] = RunDriver[Op]


@fieldwise_init
struct PreparedInvocation[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Pre-admitted Effect invocation paired with its run plan."""

    var effect: Effect[Self.A, Self.E, Self.R]
    var plan: PreparedRunPlan

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()


@fieldwise_init
struct PreparedRun[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Executable prepared run combining Effect, environment, and prepared frames.
    """

    var effect: Effect[Self.A, Self.E, Self.R]
    var plan: PreparedRunPlan

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def into_effect(deinit self) -> Effect[Self.A, Self.E, Self.R]:
        return self.effect^


@fieldwise_init
struct PreparedNativeReservation[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Pre-reserved slot for a native future's state or output."""

    var _reservation: Reservation[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def initialize(deinit self, var value: Self.T) -> SlotLease[Self.T]:
        return self._reservation^.initialize(value^)


@fieldwise_init
struct PreparedNativeAdmission[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Admitted native future slot paired with its invocation context."""

    var slot: SlotLease[Self.T]
    var context: FutureContext

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()


@fieldwise_init
struct PreparedNativeFuture[Op: PendingOperation](
    PendingOperation, UnsafeAuditedCapture
):
    """Prepared pending operation wrapper retaining its own R-backed slot."""

    comptime A = Self.Op.A
    comptime E = Self.Op.E
    var _slot: SlotLease[Self.Op]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Op.A]()
        require_owned_capture[Self.Op.E]()

    @staticmethod
    def admit(
        memory: PreparedMemory, var op: Self.Op
    ) raises MemoryError -> Self:
        return Self(memory.reserve[Self.Op]().initialize(op^))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        return self._slot.value().poll(context)

    def cancelled(self) -> Self.E:
        return self._slot.value().cancelled()

    def request_interrupt(mut self):
        self._slot.value().request_interrupt()

    def driver_lost(self) -> Self.E:
        return self._slot.value().driver_lost()


@fieldwise_init
struct LeasedRunResult[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Terminal result of a leased run retaining its R-backed Exit slot."""

    var _slot: SlotLease[Exit[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def exit(self) -> ref[self._slot] Exit[Self.A, Self.E]:
        return self._slot.value()


@fieldwise_init
struct LeasedRunFuture[Op: PendingOperation](
    PendingOperation, UnsafeAuditedCapture
):
    """Leased run future backed by an explicit SlotLease[Op]."""

    comptime A = Self.Op.A
    comptime E = Self.Op.E
    var _slot: SlotLease[Self.Op]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Op.A]()
        require_owned_capture[Self.Op.E]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        return self._slot.value().poll(context)

    def cancelled(self) -> Self.E:
        return self._slot.value().cancelled()

    def request_interrupt(mut self):
        self._slot.value().request_interrupt()

    def driver_lost(self) -> Self.E:
        return self._slot.value().driver_lost()
