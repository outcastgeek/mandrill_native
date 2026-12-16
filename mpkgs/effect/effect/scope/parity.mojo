"""Scope, Resource, Release, and Fiber parity surfaces over the canonical scope engine."""
from std.sys import size_of, align_of
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, Exit, HasMemory
from ..core.outcome import (
    CleanupRecord,
    FailureReason,
    Outcome,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
    OutcomeStatus,
    FiberStatus,
)
from ..memory.cleanup import PreparedCleanupConfig
from ..memory.layout import MemoryLayout
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryError,
    PreparedMemory,
    SharedSlot,
    Reservation,
    _checked_add,
)
from ..runtime.poll import PendingOperation, RunContext
from .owner import (
    OwnedFiber,
    ResourceValue,
    ScopeOwner,
    _Registration,
    _ScopeWaitRecord,
)
from .prepared import (
    PreparedScopeDemand,
    PreparedScopeLimits,
    PreparedScopePool,
)
from .execution import PreparedScopedExecution
from .resource import ResourceAdmission, ResourceBinding
from .scoped import scoped_with_storage
from .shared import (
    SharedScope,
    ScopeEntryPromise,
    ScopeCloseOperation,
    ScopeClosedWait,
    ScopeCloseStatus,
)


comptime Scope[E: Movable & Deinitable] = SharedScope[E]
comptime PreparedScope[E: Movable & Deinitable] = SharedScope[E]
comptime ScopePermit[E: Movable & Deinitable] = ScopeEntryPromise[E]
comptime PreparedScopePermit[E: Movable & Deinitable] = ScopeEntryPromise[E]
comptime PreparedScopeClose[E: Movable & Deinitable] = ScopeCloseOperation[E]
comptime PreparedCloseWait[E: Movable & Deinitable] = ScopeClosedWait[E]
comptime PreparedResourceValue[T: Movable & Deinitable] = ResourceValue[T]
comptime PreparedGraphResourceValue[T: Movable & Deinitable] = ResourceValue[T]
comptime PreparedResourceBinding = ResourceBinding
comptime Fiber = OwnedFiber


@fieldwise_init
struct PreparedScopeCloseDemand(Copyable, ImplicitlyCopyable, Movable):
    """Exact storage demand for closing a prepared scope."""

    var wait_records: Int
    var cleanup_records: Int
    var storage_bytes: Int

    @staticmethod
    def for_scope[
        E: Movable & Deinitable
    ](waiters: Int, cleanup_records: Int) raises MemoryError -> Self:
        if waiters < 0 or cleanup_records < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var wait_layout = MemoryLayout.of[_ScopeWaitRecord]()
        var cleanup_layout = MemoryLayout.of[CleanupRecord[E]]()
        var wait_bytes = 0
        if waiters > 0:
            wait_bytes = PreparedMemory.storage_bytes(
                waiters,
                wait_layout.size(),
                max(CACHE_LINE_ALIGNMENT, wait_layout.alignment()),
            )
        var cleanup_bytes = 0
        if cleanup_records > 0:
            cleanup_bytes = PreparedMemory.storage_bytes(
                cleanup_records,
                cleanup_layout.size(),
                max(CACHE_LINE_ALIGNMENT, cleanup_layout.alignment()),
            )
        return Self(
            waiters, cleanup_records, _checked_add(wait_bytes, cleanup_bytes)
        )


@fieldwise_init
struct PreparedScopeAdmissionError(Copyable, Movable, Writable):
    """Reason a prepared scope entry or finalizer admission was refused."""

    comptime Closed = 1
    comptime Memory = 2
    comptime TargetMismatch = 3
    var code: Int
    var memory_error: Optional[MemoryError]

    @staticmethod
    def closed() -> Self:
        return Self(Self.Closed, None)

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(Self.Memory, Optional(error.copy()))

    @staticmethod
    def target_mismatch() -> Self:
        return Self(Self.TargetMismatch, None)

    def is_closed(self) -> Bool:
        return self.code == Self.Closed

    def is_memory(self) -> Bool:
        return self.code == Self.Memory

    def is_target_mismatch(self) -> Bool:
        return self.code == Self.TargetMismatch

    def write_to[W: Writer](self, mut writer: W):
        if self.is_closed():
            writer.write("PreparedScopeAdmissionError.Closed")
        elif self.is_memory():
            writer.write("PreparedScopeAdmissionError.Memory")
        else:
            writer.write("PreparedScopeAdmissionError.TargetMismatch")


@fieldwise_init
struct PreparedScopeTargetMismatch(Copyable, Equatable, Movable, Writable):
    """A prepared resource or release targeted a scope other than the bound one.
    """

    var expected_scope: Int
    var actual_scope: Int

    def __eq__(self, other: Self) -> Bool:
        return (
            self.expected_scope == other.expected_scope
            and self.actual_scope == other.actual_scope
        )

    def write_to[W: Writer](self, mut writer: W):
        writer.write("PreparedScopeTargetMismatch")


@fieldwise_init
struct TargetMismatch[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Scope target mismatch preserving the original unconsumed resource/value.
    """

    var details: PreparedScopeTargetMismatch
    var value: Self.T

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def into_value(deinit self) -> Self.T:
        return self.value^


@fieldwise_init
struct Release[E: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """A cold release recipe bound to a scope finalizer."""

    var _effect: Effect[NoneType, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    @staticmethod
    def from_effect(var effect: Effect[NoneType, Self.E, Self.R]) -> Self:
        return Self(effect^)

    def into_effect(deinit self) -> Effect[NoneType, Self.E, Self.R]:
        return self._effect^


@fieldwise_init
struct PreparedRelease[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Pre-admitted release entry associated with a PreparedScope."""

    var _permit: ScopeEntryPromise[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def into_permit(deinit self) -> ScopeEntryPromise[Self.E]:
        return self._permit^


@fieldwise_init
struct PreparedReleasePlan[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Declared release storage budget for a prepared scope finalizer."""

    var registration_layout: MemoryLayout
    var cleanup_records: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def for_registration(cleanup_records: Int = 1) raises MemoryError -> Self:
        if cleanup_records < 0:
            raise MemoryError(MemoryError.InvalidRange, cleanup_records, 0)
        return Self(MemoryLayout.of[_Registration[Self.E]](), cleanup_records)

    @staticmethod
    def for_layout(
        release_layout: MemoryLayout, cleanup_records: Int = 1
    ) raises MemoryError -> Self:
        if cleanup_records < 0:
            raise MemoryError(MemoryError.InvalidRange, cleanup_records, 0)
        if (
            release_layout.size() < 0
            or release_layout.alignment() <= 0
            or release_layout.alignment() & (release_layout.alignment() - 1)
            != 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        return Self(
            MemoryLayout.of[_Registration[Self.E]]().maximum(release_layout),
            cleanup_records,
        )


@fieldwise_init
struct PreparedCheckpoint[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Scope close checkpoint retaining a handle to an active PreparedScope."""

    var _scope: SharedScope[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def is_open(self) -> Bool:
        return self._scope.is_open()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._scope.try_clone())


@fieldwise_init
struct PreparedResourceDemand(Copyable, ImplicitlyCopyable, Movable):
    """Layout demand for acquiring and releasing a prepared scoped resource."""

    var value_bytes: Int
    var release_bytes: Int
    var scope_entries: Int

    @staticmethod
    def for_type[
        T: Movable & Deinitable
    ](release_layout: MemoryLayout) raises MemoryError -> Self:
        if (
            release_layout.size() < 0
            or release_layout.alignment() <= 0
            or release_layout.alignment() & (release_layout.alignment() - 1)
            != 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        return Self(size_of[T](), release_layout.size(), 1)


@fieldwise_init
struct PreparedResourcePlan[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Pre-computed resource acquisition and release plan."""

    var demand: PreparedResourceDemand
    var release_plan: PreparedReleasePlan[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    @staticmethod
    def for_type(
        release_layout: MemoryLayout, cleanup_records: Int = 1
    ) raises MemoryError -> Self:
        return Self(
            PreparedResourceDemand.for_type[Self.T](release_layout),
            PreparedReleasePlan[Self.E].for_layout(
                release_layout, cleanup_records
            ),
        )


@fieldwise_init
struct PreparedFutureResourcePlan[
    T: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """Pre-computed plan for a future-backed scoped resource."""

    var demand: PreparedResourceDemand
    var release_plan: PreparedReleasePlan[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    @staticmethod
    def for_type(
        release_layout: MemoryLayout, cleanup_records: Int = 1
    ) raises MemoryError -> Self:
        return Self(
            PreparedResourceDemand.for_type[Self.T](release_layout),
            PreparedReleasePlan[Self.E].for_layout(
                release_layout, cleanup_records
            ),
        )


@fieldwise_init
struct PreparedFutureResourceBinding[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    RelOp: PendingOperation,
    rel_fn: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> RelOp,
](Movable, UnsafeAuditedCapture):
    """Future-backed scoped resource binding preserving pre-admitted release custody.
    """

    var binding: ResourceBinding[
        Self.C, Self.T, Self.E, Self.R, Self.RelOp, Self.rel_fn
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def into_binding(
        deinit self,
    ) -> ResourceBinding[
        Self.C, Self.T, Self.E, Self.R, Self.RelOp, Self.rel_fn
    ]:
        return self.binding^


@fieldwise_init
struct AdmittedScopedAcquisition[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Scoped acquisition effect whose release custody is admitted before acquisition runs.
    """

    var _effect: Effect[ResourceValue[Self.T], Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def into_effect(
        deinit self,
    ) -> Effect[ResourceValue[Self.T], Self.E, Self.R]:
        return self._effect^


struct ScopedBody:
    """Scoped body authoring entrypoint backed by PreparedScopedExecution."""

    @staticmethod
    def run[
        C: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        body: def(C, SharedScope[E], mut R) thin -> Effect[A, E, R],
    ](
        construction: EffectConstruction[E, R],
        execution: PreparedScopedExecution[E],
        var capture: C,
    ) -> Effect[A, E, R]:
        require_owned_capture[C]()
        require_owned_capture[A]()
        require_owned_capture[E]()
        try:
            return scoped_with_storage[C, A, E, R, body](
                construction, capture^, 0, execution.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)
