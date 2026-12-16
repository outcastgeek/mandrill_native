"""Borrowed cache outcome observation with retained cleanup admission."""
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Finalization,
    CleanupFailure,
    CleanupRecord,
    CleanupCustody,
    ReadyCleanup,
    Defect,
    Refusal,
    Interrupted,
    ProviderFailure,
    _Failure,
    _Success,
    RuntimeErrorMapTarget,
    LibraryDefect,
    _CleanupAdmissionState,
)
from ..memory.storage import (
    MemoryError,
    PreparedMemory,
    Reservation,
    SlotLease,
    _Gate,
    _record,
)
from ..memory.cleanup import (
    PreparedCleanupReservation,
    _BoundedCleanup,
    _PreparedCleanupAdmissionData,
)
from .shared import SharedValue
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.cleanup import _overflow
from ..memory.buffer import PreparedValues

comptime SharedOutcome[
    A: Movable & Deinitable, E: Movable & Deinitable
] = Outcome[SharedValue[A], FailureReason[SharedValue[E]]]


def _clone_shared[
    E: Movable & Deinitable
](value: SharedValue[E]) raises MemoryError -> SharedValue[E]:
    return value.try_clone()


def _clone_primary[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    source: SharedOutcome[A, E],
) raises MemoryError -> Outcome[
    NoneType, FailureReason[SharedValue[E]]
]:
    comptime Result = Outcome[NoneType, FailureReason[SharedValue[E]]]
    comptime Reason = FailureReason[SharedValue[E]]
    if source.is_success():
        return Result.success(None)
    ref reason = source._arm[_Failure[Reason]].error
    if reason._arm.isa[Finalization[SharedValue[E]]]():
        var primary = reason._arm[
            Finalization[SharedValue[E]]
        ].primary.try_clone_with[SharedValue[E]](_clone_shared[E])
        if case .some(var failure) = primary^.into_reason():
            return Result.failure(failure^)
        return Result.success(None)
    if reason._arm.isa[_Failure[SharedValue[E]]]():
        return Result.failure(
            Reason.expected(
                reason._arm[_Failure[SharedValue[E]]].error.try_clone()
            )
        )
    if reason._arm.isa[Defect]():
        return Result.failure(Reason.defected(reason._arm[Defect].try_clone()))
    if reason._arm.isa[Refusal]():
        return Result.failure(Reason.refused(reason._arm[Refusal].try_clone()))
    if reason._arm.isa[Interrupted]():
        return Result.failure(Reason.interrupted())
    return Result.failure(Reason.provider_failed(reason._arm[ProviderFailure]))


def _recycle_observed_cell[
    E: Movable & Deinitable
](var ready: ReadyCleanup[SharedValue[E]]) raises MemoryError -> Reservation[
    CleanupRecord[SharedValue[E]]
]:
    """Recycle a private, detached, never-shared observation destination."""
    var owner = ready^._take_owner()
    var header = owner._unsafe_header
    var index = owner._unsafe_index
    # These cells are initialized directly from this observation's reservations;
    # no shared/weak handle or borrowed payload escapes before publication.
    var gate = _Gate(header)
    var record = _record(header, index)
    if record[].owners != 1 or not record[].initialized or record[].shared:
        # Refuse before mutation, and release the gate before owner retirement.
        _ = gate^
        raise MemoryError(MemoryError.InvalidLayout)
    record[].initialized = False
    _ = gate^
    var value = Pointer(to=owner.value()).unsafe_take_pointee()
    _ = value^
    var empty = owner^._unsafe_erase().into_uninitialized()
    return empty^.into_reservation[CleanupRecord[SharedValue[E]]]()


def _restore_observation[
    E: Movable & Deinitable
](
    var bounded: _BoundedCleanup[SharedValue[E]],
    var admitted: SlotLease[_PreparedCleanupAdmissionData[SharedValue[E]]],
    mut cleanup: Optional[PreparedCleanupReservation[SharedValue[E]]],
) raises MemoryError:
    while case .some(var ready) = bounded.values.pop_ready():
        bounded.targets._records._unsafe_append_reserved(
            _recycle_observed_cell[E](ready^)
        )
    if bounded.summary:
        var ready = bounded.summary.take()
        bounded.targets._records._unsafe_append_reserved(
            _recycle_observed_cell[E](ready^)
        )
    var destination = Pointer(to=admitted.value().targets)
    var source = Pointer(to=bounded.targets)
    var targets = source.unsafe_take_pointee()
    source.unsafe_write(destination.unsafe_take_pointee())
    destination.unsafe_write(targets^)
    cleanup = PreparedCleanupReservation[SharedValue[E]](
        unsafe_prepared=admitted^
    )


def clone_observed[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    outcome: SharedOutcome[A, E],
    invalidated: Bool,
    mut cleanup: Optional[PreparedCleanupReservation[SharedValue[E]]],
    controls: PreparedMemory,
) raises MemoryError -> SharedOutcome[A, E]:
    """Clone shared owners, preserving the original and retry cleanup on refusal.

    Invalidation replaces the primary with interruption while preserving all
    cleanup children. Only selected prepared cleanup uses a finite suffix quota.
    """
    comptime Reason = FailureReason[SharedValue[E]]
    if outcome.is_success():
        if invalidated:
            return SharedOutcome[A, E].failure(Reason.interrupted())
        return SharedOutcome[A, E].success(
            outcome._arm[_Success[SharedValue[A]]].value.try_clone()
        )
    ref reason = outcome._arm[_Failure[Reason]].error
    if not reason._arm.isa[Finalization[SharedValue[E]]]():
        if invalidated:
            return SharedOutcome[A, E].failure(Reason.interrupted())
        var target = RuntimeErrorMapTarget[SharedValue[E]](controls, 0)
        return SharedOutcome[A, E].failure(
            reason.try_clone_target_with[RuntimeErrorMapTarget[SharedValue[E]]](
                _clone_shared[E], target
            )
        )
    ref details = reason._arm[Finalization[SharedValue[E]]]
    var primary: PrimaryOutcome[SharedValue[E]]
    if invalidated:
        primary = PrimaryOutcome[SharedValue[E]].interrupted()
    else:
        primary = details.primary.try_clone_with[SharedValue[E]](
            _clone_shared[E]
        )
    # The source report is nonempty. Clone its first child before touching the
    # caller's reusable rest carrier, matching the source ownership boundary.
    var current = Pointer[CleanupRecord[SharedValue[E]], origin_of(outcome)](
        unsafe_from_address=details.cleanups._unsafe_head.value().address()
    )
    var first = (
        current[]
        ._unsafe_failure.value()
        .try_clone_with[SharedValue[E]](_clone_shared[E])
    )
    var bounded: Optional[_BoundedCleanup[SharedValue[E]]] = None
    var admitted: Optional[
        SlotLease[_PreparedCleanupAdmissionData[SharedValue[E]]]
    ] = None
    var ordinary = CleanupCustody[SharedValue[E]]()
    var original_slot = False
    var slot: Reservation[CleanupRecord[SharedValue[E]]]
    if cleanup:
        var arm = cleanup.take()._take_arm()
        if arm.isa[SlotLease[_PreparedCleanupAdmissionData[SharedValue[E]]]]():
            admitted = (
                arm
                ^.unwrap[
                    SlotLease[_PreparedCleanupAdmissionData[SharedValue[E]]]
                ]()
            )
            var empty = RuntimeErrorMapTarget[SharedValue[E]](controls, 0)
            var pointer = Pointer(to=admitted.value().value().targets)
            var targets = pointer.unsafe_take_pointee()
            pointer.unsafe_write(empty^)
            bounded = _BoundedCleanup[SharedValue[E]](
                unsafe_targets=targets^,
                retained=admitted.value().value().retained,
            )
            bounded.value().push(first^)
        else:
            slot = arm^.unwrap[Reservation[CleanupRecord[SharedValue[E]]]]()
            original_slot = True
            ordinary.append(ReadyCleanup[SharedValue[E]](slot^, first^))
    else:
        slot = controls.reserve[CleanupRecord[SharedValue[E]]]()
        ordinary.append(ReadyCleanup[SharedValue[E]](slot^, first^))
    try:
        while case .some(next) = current[]._unsafe_next:
            current = Pointer[
                CleanupRecord[SharedValue[E]], origin_of(outcome)
            ](unsafe_from_address=next.address())
            var failure = (
                current[]
                ._unsafe_failure.value()
                .try_clone_with[SharedValue[E]](_clone_shared[E])
            )
            if bounded:
                bounded.value().push(failure^)
            else:
                var destination = controls.reserve[
                    CleanupRecord[SharedValue[E]]
                ]()
                ordinary.append(
                    ReadyCleanup[SharedValue[E]](destination^, failure^)
                )
    except error:
        if bounded:
            _restore_observation[E](bounded.take(), admitted.take(), cleanup)
        elif original_slot:
            var first_ready = ordinary.pop_ready()
            cleanup = PreparedCleanupReservation[SharedValue[E]](
                _recycle_observed_cell[E](first_ready.take())
            )
        raise error^
    var children: CleanupCustody[SharedValue[E]]
    if bounded:
        children = bounded.take().finish()
    else:
        children = ordinary^
    return SharedOutcome[A, E].failure(
        Reason.finalization_failed(
            Finalization[SharedValue[E]](
                primary=primary^, transferred_cleanups=children^
            )
        )
    )


struct CacheCleanup[E: Movable & Deinitable](
    Movable, Sized, UnsafeAuditedCapture
):
    """Owned cache cleanup tail, with a separately charged Mojo output head."""

    var _controls: PreparedMemory
    var _targets: Optional[RuntimeErrorMapTarget[SharedValue[Self.E]]]
    var _head: Optional[Reservation[CleanupRecord[SharedValue[Self.E]]]]
    var _admitted: Optional[
        SlotLease[_PreparedCleanupAdmissionData[SharedValue[Self.E]]]
    ]
    var _retained: Optional[Int]
    var _count: Int
    var _omitted: UInt
    var _saturated: Bool
    var _values: CleanupCustody[SharedValue[Self.E]]
    var _summary: Optional[ReadyCleanup[SharedValue[Self.E]]]
    var _spares: Optional[SlotLease[CleanupRecord[SharedValue[Self.E]]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self, controls: PreparedMemory) raises MemoryError:
        self._controls = controls.try_clone()
        self._targets = None
        self._head = None
        self._admitted = None
        self._retained = None
        self._count = 0
        self._omitted = 0
        self._saturated = False
        self._values = CleanupCustody[SharedValue[Self.E]]()
        self._summary = None
        self._spares = None

    @staticmethod
    def ordinary(controls: PreparedMemory) raises MemoryError -> Self:
        return Self(controls)

    @staticmethod
    def prepared(
        var reservation: PreparedCleanupReservation[SharedValue[Self.E]],
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        var result = Self(controls)
        var arm = reservation^._take_arm()
        if arm.isa[Reservation[CleanupRecord[SharedValue[Self.E]]]]():
            result._head = (
                arm^.unwrap[Reservation[CleanupRecord[SharedValue[Self.E]]]]()
            )
            return result^
        result._admitted = (
            arm
            ^.unwrap[
                SlotLease[_PreparedCleanupAdmissionData[SharedValue[Self.E]]]
            ]()
        )
        var empty = RuntimeErrorMapTarget[SharedValue[Self.E]](controls, 0)
        var pointer = Pointer(to=result._admitted.value().value().targets)
        result._targets = pointer.unsafe_take_pointee()
        pointer.unsafe_write(empty^)
        result._retained = result._admitted.value().value().retained
        result._head = result._targets.value()._unsafe_take_slot()
        return result^

    def _release_spares(mut self):
        while self._spares:
            var owner = self._spares.take()
            if owner.value()._unsafe_next:
                self._spares = owner.value()._unsafe_next.take()
            _ = owner^

    def __deinit__(deinit self):
        self._release_spares()

    def __len__(self) -> Int:
        return self._values.count() + Int(Bool(self._summary))

    def is_empty(self) -> Bool:
        return len(self) == 0

    def visit[
        F: def(CleanupFailure[SharedValue[Self.E]]) -> None
    ](self, inspect: F):
        self._values.visit(inspect)
        if self._summary:
            inspect(
                self._summary.value()
                ._unsafe_owner.value()
                ._unsafe_failure.value()
            )

    def _ready(
        mut self, var failure: CleanupFailure[SharedValue[Self.E]]
    ) raises MemoryError -> ReadyCleanup[SharedValue[Self.E]]:
        if self._spares:
            var owner = self._spares.take()
            if owner.value()._unsafe_next:
                self._spares = owner.value()._unsafe_next.take()
            owner.value()._unsafe_failure = failure^
            return ReadyCleanup[SharedValue[Self.E]](initialized_owner=owner^)
        if self._targets:
            return ReadyCleanup[SharedValue[Self.E]](
                self._targets.value()._unsafe_take_slot(), failure^
            )
        return ReadyCleanup[SharedValue[Self.E]](
            self._controls.reserve[CleanupRecord[SharedValue[Self.E]]](),
            failure^,
        )

    def push(
        mut self, var failure: CleanupFailure[SharedValue[Self.E]]
    ) raises MemoryError:
        if not self._retained:
            self._values.append(self._ready(failure^))
            return
        var incoming = failure.visit(
            lambda (value: SharedValue[Self.E]) -> Optional[
                LibraryDefect
            ]: None,
            _overflow,
            lambda () -> Optional[LibraryDefect]: None,
            lambda (value: Refusal) -> Optional[LibraryDefect]: None,
            lambda (value: ProviderFailure) -> Optional[LibraryDefect]: None,
        )
        if not incoming and self._count < self._retained.value():
            self._values.append(self._ready(failure^))
            self._count += 1
            return
        var increment = UInt(1)
        if incoming:
            increment = incoming.value().omitted
            self._saturated = self._saturated or incoming.value().saturated
        if increment > UInt.max - self._omitted:
            self._omitted = UInt.max
            self._saturated = True
        else:
            self._omitted += increment
        var marker = CleanupFailure[SharedValue[Self.E]].defect(
            Defect.library(
                LibraryDefect.cleanup_overflow(self._omitted, self._saturated)
            )
        )
        if self._summary:
            self._summary.value()._unsafe_owner.value()._unsafe_failure = (
                marker^
            )
        else:
            self._summary = self._ready(marker^)
        _ = failure^

    def _clear_ready(
        mut self, var ready: ReadyCleanup[SharedValue[Self.E]]
    ) raises MemoryError:
        if self._targets:
            self._targets.value()._records._unsafe_append_reserved(
                _recycle_observed_cell[Self.E](ready^)
            )
            return
        var owner = ready^._take_owner()
        var failure = owner.value()._unsafe_failure.take()
        if self._spares:
            owner.value()._unsafe_next = self._spares.take()
        self._spares = owner^
        _ = failure^

    def clear(mut self) raises MemoryError:
        while case .some(var ready) = self._values.pop_ready():
            self._clear_ready(ready^)
        if self._summary:
            self._clear_ready(self._summary.take())
        self._count = 0
        self._omitted = 0
        self._saturated = False

    def _ensure_head(mut self) raises MemoryError:
        if not self._head:
            self._head = self._controls.reserve[
                CleanupRecord[SharedValue[Self.E]]
            ]()

    def _finish(
        deinit self,
        var primary: PrimaryOutcome[SharedValue[Self.E]],
        var first: CleanupFailure[SharedValue[Self.E]],
    ) -> Finalization[SharedValue[Self.E]]:
        self._release_spares()
        var values = CleanupCustody[SharedValue[Self.E]]()
        values.append(
            ReadyCleanup[SharedValue[Self.E]](self._head.take(), first^)
        )
        values.append_custody(self._values^)
        var has_summary = Bool(self._summary)
        if self._summary:
            values.append(self._summary.take())
        if self._targets:
            var targets = self._targets.take()
            if targets.available() == 0:
                targets._records = PreparedValues[
                    Reservation[CleanupRecord[SharedValue[Self.E]]]
                ].empty()
            values._unsafe_admission = _CleanupAdmissionState[
                SharedValue[Self.E]
            ](
                targets^,
                self._retained.value(),
                self._count,
                self._omitted,
                self._saturated,
                has_summary,
            )
        return Finalization[SharedValue[Self.E]](
            primary=primary^, transferred_cleanups=values^
        )


def clone_observed[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    outcome: SharedOutcome[A, E],
    invalidated: Bool,
    mut cleanup: Optional[CacheCleanup[E]],
    controls: PreparedMemory,
) raises MemoryError -> SharedOutcome[A, E]:
    """Observe using an owned, possibly nonempty cleanup tail.

    Existing tail entries precede the observed suffix. A suffix refusal clears
    the entire tail and restores its same admission for the caller's retry.
    """
    comptime Reason = FailureReason[SharedValue[E]]
    if outcome.is_success():
        if invalidated:
            return SharedOutcome[A, E].failure(Reason.interrupted())
        return SharedOutcome[A, E].success(
            outcome._arm[_Success[SharedValue[A]]].value.try_clone()
        )
    ref reason = outcome._arm[_Failure[Reason]].error
    if not reason._arm.isa[Finalization[SharedValue[E]]]():
        if invalidated:
            return SharedOutcome[A, E].failure(Reason.interrupted())
        var target = RuntimeErrorMapTarget[SharedValue[E]](controls, 0)
        return SharedOutcome[A, E].failure(
            reason.try_clone_target_with[RuntimeErrorMapTarget[SharedValue[E]]](
                _clone_shared[E], target
            )
        )
    ref details = reason._arm[Finalization[SharedValue[E]]]
    var primary: PrimaryOutcome[SharedValue[E]]
    if invalidated:
        primary = PrimaryOutcome[SharedValue[E]].interrupted()
    else:
        primary = details.primary.try_clone_with[SharedValue[E]](
            _clone_shared[E]
        )
    var current = Pointer[CleanupRecord[SharedValue[E]], origin_of(outcome)](
        unsafe_from_address=details.cleanups._unsafe_head.value().address()
    )
    var first = (
        current[]
        ._unsafe_failure.value()
        .try_clone_with[SharedValue[E]](_clone_shared[E])
    )
    # Head admission cannot consume or clear an existing tail on refusal.
    if cleanup:
        cleanup.value()._ensure_head()
    else:
        cleanup = CacheCleanup[E].ordinary(controls)
        cleanup.value()._ensure_head()
    var rest = cleanup.take()
    try:
        while case .some(next) = current[]._unsafe_next:
            current = Pointer[
                CleanupRecord[SharedValue[E]], origin_of(outcome)
            ](unsafe_from_address=next.address())
            rest.push(
                current[]
                ._unsafe_failure.value()
                .try_clone_with[SharedValue[E]](_clone_shared[E])
            )
    except error:
        rest.clear()
        cleanup = rest^
        raise error^
    return SharedOutcome[A, E].failure(
        Reason.finalization_failed(rest^._finish(primary^, first^))
    )
