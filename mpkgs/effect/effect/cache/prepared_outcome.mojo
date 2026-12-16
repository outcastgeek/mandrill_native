"""Physically admitted cache outcome publication and bounded shared errors."""
from std.sys import size_of
from std.utils import Variant
from .shared import (
    SharedValue,
    PreparedSharedValuePool,
    PreparedSharedValueReservation,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    CleanupFailure,
    CleanupRecord,
    CleanupCustody,
    ReadyCleanup,
    Finalization,
    Defect,
    LibraryDefect,
    Interrupted,
    Succeeded,
    Refusal,
    ProviderFailure,
    _Failure,
)
from ..core.cleanup import _overflow
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    PreparedMemory,
    Partition,
    SlotPool,
    PoolLease,
    SlotLease,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ..memory.buffer import PreparedValues
from ..memory.cleanup import (
    PreparedCleanupPool,
    PreparedCleanupConfig,
    PreparedCleanupReservation,
    _PreparedCleanupAdmissionData,
    _BoundedCleanup,
)


struct _OutcomeValues:
    pass


struct _OutcomeErrors:
    pass


struct _OutcomeRows:
    pass


struct _OutcomeRowBytes:
    pass


struct _OutcomeFrames:
    pass


struct _OutcomeControls:
    pass


@fieldwise_init
struct PreparedOutcomeCapacity(Copyable, Movable):
    var active: Int
    var values: Int
    var errors: Int
    var cleanup: Int
    var retained: Int


def outcome_error_width(retained: Int, errors: Int) raises MemoryError -> Int:
    if retained < 0 or errors < 0:
        raise MemoryError(MemoryError.InvalidRange)
    var width = _checked_add(retained, 2)
    if width > errors:
        raise MemoryError(MemoryError.NoSlot)
    return width


def cleanup_storage_bytes[
    E: Movable & Deinitable
](count: Int, retained: Int) raises MemoryError -> Int:
    var frame = PreparedCleanupPool[SharedValue[E]].frame_layout()
    var controls = PreparedCleanupReservation[SharedValue[E]].control_layout(
        retained
    )
    var total = PreparedCleanupPool[SharedValue[E]].storage_bytes(
        count, retained
    )
    total = _checked_add(
        total,
        PreparedMemory.storage_bytes(
            count, frame.size(), max(CACHE_LINE_ALIGNMENT, frame.alignment())
        ),
    )
    return _checked_add(
        total,
        PreparedMemory.storage_bytes(
            _checked_mul(count, 2),
            controls.size(),
            max(CACHE_LINE_ALIGNMENT, controls.alignment()),
        ),
    )


def prepare_cleanup[
    E: Movable & Deinitable
](plan: MemoryPlan, count: Int, retained: Int) raises MemoryError -> Tuple[
    PreparedCleanupConfig[SharedValue[E]], PreparedMemory
]:
    var pool = PreparedCleanupPool[SharedValue[E]].prepare(
        plan, count, retained
    )
    var frame = pool.frame_layout()
    var frames = plan.partition(
        Partition[_OutcomeFrames](
            count, frame.size(), max(CACHE_LINE_ALIGNMENT, frame.alignment())
        )
    )
    var layout = PreparedCleanupReservation[SharedValue[E]].control_layout(
        retained
    )
    var controls = plan.partition(
        Partition[_OutcomeControls](
            _checked_mul(count, 2),
            layout.size(),
            max(CACHE_LINE_ALIGNMENT, layout.alignment()),
        )
    )
    return (
        PreparedCleanupConfig[SharedValue[E]].new(
            pool^, frames^._seal_backing()
        ),
        controls^._seal_backing(),
    )


@fieldwise_init
struct PreparedOutcomePool[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var values: PreparedSharedValuePool[Self.A]
    var errors: PreparedSharedValuePool[Self.E]
    var error_rows: SlotPool[
        PreparedValues[PreparedSharedValueReservation[Self.E]]
    ]
    var cleanup: PreparedCleanupConfig[SharedValue[Self.E]]
    var controls: PreparedMemory
    var width: Int
    var retained: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def storage_bytes(
        limits: PreparedOutcomeCapacity,
    ) raises MemoryError -> Int:
        var width = outcome_error_width(limits.retained, limits.errors)
        var total = PreparedMemory.storage_bytes(
            limits.values,
            SharedValue[Self.A].layout().size(),
            max(CACHE_LINE_ALIGNMENT, SharedValue[Self.A].layout().alignment()),
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                limits.errors,
                SharedValue[Self.E].layout().size(),
                max(
                    CACHE_LINE_ALIGNMENT,
                    SharedValue[Self.E].layout().alignment(),
                ),
            ),
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                limits.active,
                size_of[
                    PreparedValues[PreparedSharedValueReservation[Self.E]]
                ](),
            ),
        )
        total = _checked_add(
            total,
            _checked_mul(
                limits.active,
                PreparedMemory.storage_bytes(
                    1,
                    _checked_mul(
                        width, size_of[PreparedSharedValueReservation[Self.E]]()
                    ),
                ),
            ),
        )
        return _checked_add(
            total,
            cleanup_storage_bytes[Self.E](limits.cleanup, limits.retained),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan, limits: PreparedOutcomeCapacity
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(limits)
        var width = outcome_error_width(limits.retained, limits.errors)
        var values = plan.partition(
            Partition[_OutcomeValues](
                limits.values,
                SharedValue[Self.A].layout().size(),
                max(
                    CACHE_LINE_ALIGNMENT,
                    SharedValue[Self.A].layout().alignment(),
                ),
            )
        )
        var errors = plan.partition(
            Partition[_OutcomeErrors](
                limits.errors,
                SharedValue[Self.E].layout().size(),
                max(
                    CACHE_LINE_ALIGNMENT,
                    SharedValue[Self.E].layout().alignment(),
                ),
            )
        )
        var rows = plan.partition(
            Partition[_OutcomeRows](
                limits.active,
                size_of[
                    PreparedValues[PreparedSharedValueReservation[Self.E]]
                ](),
            )
        )

        def initialize(
            index: Int,
        ) raises MemoryError {plan, width} -> PreparedValues[
            PreparedSharedValueReservation[Self.E]
        ]:
            var bytes = plan.partition(
                Partition[_OutcomeRowBytes](
                    1,
                    _checked_mul(
                        width, size_of[PreparedSharedValueReservation[Self.E]]()
                    ),
                )
            )
            return PreparedValues[PreparedSharedValueReservation[Self.E]](
                bytes._memory, width
            )

        var row_pool = rows^.prepare_pool[
            PreparedValues[PreparedSharedValueReservation[Self.E]]
        ](initialize)
        var cleanup, controls = prepare_cleanup[Self.E](
            plan, limits.cleanup, limits.retained
        )
        return Self(
            PreparedSharedValuePool[Self.A](values._memory),
            PreparedSharedValuePool[Self.E](errors._memory),
            row_pool^,
            cleanup^,
            controls^,
            width,
            limits.retained,
        )

    def reserve(self) raises MemoryError -> PreparedOutcome[Self.A, Self.E]:
        var value = self.values.reserve()
        var rest = self.cleanup.reserve_failures(self.controls)
        var errors = _OutcomeErrorRow[Self.E](
            Optional(self.error_rows.try_checkout()), None
        )
        for _ in range(self.width):
            errors.append(self.errors.reserve())
        return PreparedOutcome[Self.A, Self.E](
            Optional(value^),
            Optional(errors^),
            Optional(rest^),
            self.retained,
            None,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.values.try_clone(),
            self.errors.try_clone(),
            self.error_rows.try_clone(),
            self.cleanup.try_clone(),
            self.controls.try_clone(),
            self.width,
            self.retained,
        )

    def reserve_success(
        self,
    ) raises MemoryError -> PreparedOutcome[Self.A, Self.E]:
        var value = self.values.reserve()
        var rest = self.cleanup.reserve_failures(self.controls)
        return PreparedOutcome[Self.A, Self.E](
            Optional(value^), None, Optional(rest^), self.retained, None
        )


@fieldwise_init
struct _OutcomeErrorRow[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var row: Optional[
        PoolLease[PreparedValues[PreparedSharedValueReservation[Self.E]]]
    ]
    var direct: Optional[PreparedValues[PreparedSharedValueReservation[Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def append(mut self, var slot: PreparedSharedValueReservation[Self.E]):
        if self.row:
            self.row.value().value()._unsafe_append_reserved(slot^)
        else:
            self.direct.value()._unsafe_append_reserved(slot^)

    def pop(mut self) -> Optional[PreparedSharedValueReservation[Self.E]]:
        if self.row:
            return self.row.value().value().pop_front()
        return self.direct.value().pop_front()

    def __deinit__(deinit self):
        if self.row:
            while case .some(var unused) = self.row.value().value().pop():
                _ = unused^
        _ = self.row^
        _ = self.direct^


@fieldwise_init
struct PreparedOutcome[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var value: Optional[PreparedSharedValueReservation[Self.A]]
    var errors: Optional[_OutcomeErrorRow[Self.E]]
    var rest: Optional[PreparedCleanupReservation[SharedValue[Self.E]]]
    var retained: Int
    var ordinary: Optional[PreparedMemory]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def _share_error(
        mut self, var payload: Self.E
    ) -> Outcome[SharedValue[Self.E], Defect]:
        if self.errors:
            if case .some(var slot) = self.errors.value().pop():
                return Outcome[SharedValue[Self.E], Defect].success(
                    slot^.publish(payload^)
                )
        if self.ordinary:
            try:
                var slot = PreparedSharedValueReservation[Self.E](
                    self.ordinary.value()
                )
                return Outcome[SharedValue[Self.E], Defect].success(
                    slot^.publish(payload^)
                )
            except error:
                _ = payload^
                return Outcome[SharedValue[Self.E], Defect].failure(
                    Defect.from_memory(error)
                )
        _ = payload^
        return Outcome[SharedValue[Self.E], Defect].failure(
            Defect.from_memory(MemoryError(MemoryError.UnsupportedRunContract))
        )

    def _primary(
        mut self, var primary: PrimaryOutcome[Self.E]
    ) -> PrimaryOutcome[SharedValue[Self.E]]:
        var arm = primary^._take_arm()
        if arm.isa[Succeeded]():
            return PrimaryOutcome[SharedValue[Self.E]].succeeded()
        if arm.isa[_Failure[Self.E]]():
            var failed = arm^.unwrap[_Failure[Self.E]]()
            try:
                return PrimaryOutcome[SharedValue[Self.E]].failed(
                    self._share_error(failed^.take()).take()
                )
            except defect:
                return PrimaryOutcome[SharedValue[Self.E]].defected(defect^)
        if arm.isa[Defect]():
            return PrimaryOutcome[SharedValue[Self.E]].defected(
                arm^.unwrap[Defect]()
            )
        if arm.isa[Interrupted]():
            return PrimaryOutcome[SharedValue[Self.E]].interrupted()
        if arm.isa[Refusal]():
            return PrimaryOutcome[SharedValue[Self.E]].refused(
                arm^.unwrap[Refusal]()
            )
        return PrimaryOutcome[SharedValue[Self.E]].provider_failed(
            arm^.unwrap[ProviderFailure]()
        )

    def _failure(
        mut self, var failure: CleanupFailure[Self.E]
    ) -> CleanupFailure[SharedValue[Self.E]]:
        var arm = failure^._take_arm()
        if arm.isa[_Failure[Self.E]]():
            var failed = arm^.unwrap[_Failure[Self.E]]()
            try:
                return CleanupFailure[SharedValue[Self.E]].failure(
                    self._share_error(failed^.take()).take()
                )
            except defect:
                return CleanupFailure[SharedValue[Self.E]].defect(defect^)
        if arm.isa[Defect]():
            return CleanupFailure[SharedValue[Self.E]].defect(
                arm^.unwrap[Defect]()
            )
        if arm.isa[Interrupted]():
            return CleanupFailure[SharedValue[Self.E]].interrupted()
        if arm.isa[Refusal]():
            return CleanupFailure[SharedValue[Self.E]].refused(
                arm^.unwrap[Refusal]()
            )
        return CleanupFailure[SharedValue[Self.E]].provider_failed(
            arm^.unwrap[ProviderFailure]()
        )

    def publish(
        deinit self,
        var outcome: Outcome[Self.A, FailureReason[Self.E]],
        var ttl_failure: Optional[Defect] = None,
    ) -> Outcome[SharedValue[Self.A], FailureReason[SharedValue[Self.E]]]:
        var mapped: Optional[
            Outcome[SharedValue[Self.A], FailureReason[SharedValue[Self.E]]]
        ] = None
        var reason: Optional[FailureReason[Self.E]] = None
        try:
            var payload = outcome^.take()
            if self.value:
                mapped = Outcome[
                    SharedValue[Self.A], FailureReason[SharedValue[Self.E]]
                ].success(self.value.take().publish(payload^))
            else:
                var slot: Optional[
                    PreparedSharedValueReservation[Self.A]
                ] = None
                try:
                    slot = PreparedSharedValueReservation[Self.A](
                        self.ordinary.value()
                    )
                except error:
                    mapped = Outcome[
                        SharedValue[Self.A], FailureReason[SharedValue[Self.E]]
                    ].failure(
                        FailureReason[SharedValue[Self.E]].defected(
                            Defect.from_memory(error)
                        )
                    )
                if slot:
                    mapped = Outcome[
                        SharedValue[Self.A], FailureReason[SharedValue[Self.E]]
                    ].success(slot.take().publish(payload^))
        except failure:
            reason = failure^
        if reason:
            var finalized: Optional[Finalization[Self.E]] = None
            try:
                var primary = reason.take().into_primary()
                var target = self._primary(primary^).into_reason()
                mapped = Outcome[
                    SharedValue[Self.A], FailureReason[SharedValue[Self.E]]
                ].failure(target.take())
            except details:
                finalized = details^
            if finalized:
                var primary, children = finalized.take()._take_parts()
                var target_primary = self._primary(primary^)
                if not self.rest:
                    var mapped_children = CleanupCustody[SharedValue[Self.E]]()
                    while case .some(var failure) = children.pop():
                        var reservation: PreparedCleanupReservation[
                            SharedValue[Self.E]
                        ]
                        try:
                            reservation = PreparedCleanupReservation[
                                SharedValue[Self.E]
                            ](
                                self.ordinary.value().reserve[
                                    CleanupRecord[SharedValue[Self.E]]
                                ]()
                            )
                        except error:
                            return Outcome[
                                SharedValue[Self.A],
                                FailureReason[SharedValue[Self.E]],
                            ].failure(
                                FailureReason[SharedValue[Self.E]].defected(
                                    Defect.from_memory(error)
                                )
                            )
                        reservation^.append(
                            mapped_children,
                            self._failure(failure^).into_reason(),
                        )
                    return Outcome[
                        SharedValue[Self.A], FailureReason[SharedValue[Self.E]]
                    ].failure(
                        FailureReason[SharedValue[Self.E]].finalization_failed(
                            Finalization[SharedValue[Self.E]](
                                primary=target_primary^,
                                transferred_cleanups=mapped_children^,
                            )
                        )
                    )
                var arm = self.rest.take()._take_arm()
                var admission = (
                    arm
                    ^.unwrap[
                        SlotLease[
                            _PreparedCleanupAdmissionData[SharedValue[Self.E]]
                        ]
                    ]()
                )
                var data = (
                    admission
                    ^._unsafe_erase().unsafe_take[
                        _PreparedCleanupAdmissionData[SharedValue[Self.E]]
                    ]()
                )
                var targets, retained = data^.take_parts()
                var bounded = _BoundedCleanup[SharedValue[Self.E]](
                    unsafe_targets=targets^, retained=retained
                )
                var first = children.pop()
                bounded.push(self._failure(first.take()))
                var count = 0
                while case .some(var failure) = children.pop():
                    var summary = failure.visit(
                        lambda (value: Self.E) -> Optional[LibraryDefect]: None,
                        _overflow,
                        lambda () -> Optional[LibraryDefect]: None,
                        lambda (value: Refusal) -> Optional[
                            LibraryDefect
                        ]: None,
                        lambda (value: ProviderFailure) -> Optional[
                            LibraryDefect
                        ]: None,
                    )
                    if summary or count < self.retained:
                        bounded.push(self._failure(failure^))
                        count += Int(not summary)
                    else:
                        bounded.push(
                            CleanupFailure[SharedValue[Self.E]].defect(
                                Defect.library(
                                    LibraryDefect.cleanup_overflow(1, False)
                                )
                            )
                        )
                        _ = failure^
                return Outcome[
                    SharedValue[Self.A], FailureReason[SharedValue[Self.E]]
                ].failure(
                    FailureReason[SharedValue[Self.E]].finalization_failed(
                        Finalization[SharedValue[Self.E]](
                            primary=target_primary^,
                            transferred_cleanups=bounded^.finish(),
                        )
                    )
                )
        if ttl_failure:
            if not self.rest:
                try:
                    self.rest = PreparedCleanupReservation[SharedValue[Self.E]](
                        self.ordinary.value().reserve[
                            CleanupRecord[SharedValue[Self.E]]
                        ]()
                    )
                except error:
                    return Outcome[
                        SharedValue[Self.A], FailureReason[SharedValue[Self.E]]
                    ].failure(
                        FailureReason[SharedValue[Self.E]].defected(
                            Defect.from_memory(error)
                        )
                    )
            var accumulator = self.rest.take().into_accumulator(mapped.take())
            _ = accumulator.append_reason(
                FailureReason[SharedValue[Self.E]].defected(ttl_failure.take())
            )
            return accumulator^.finish()
        return mapped.take()


struct OutcomeStorage[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[PreparedOutcome[Self.A, Self.E], PreparedMemory]

    def __init__(
        out self,
        *,
        var unsafe_arm: Variant[
            PreparedOutcome[Self.A, Self.E], PreparedMemory
        ],
    ):
        self._arm = unsafe_arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def from_prepared(var admitted: PreparedOutcome[Self.A, Self.E]) -> Self:
        return Self(
            unsafe_arm=Variant[PreparedOutcome[Self.A, Self.E], PreparedMemory](
                admitted^
            )
        )

    @staticmethod
    def reserve_ordinary(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(
            unsafe_arm=Variant[PreparedOutcome[Self.A, Self.E], PreparedMemory](
                memory.try_clone()
            )
        )

    @staticmethod
    def reserve_regional(
        frames: PreparedMemory,
        cleanup: Optional[PreparedCleanupConfig[SharedValue[Self.E]]],
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        var value = PreparedSharedValueReservation[Self.A](frames)
        var width = 1
        var retained = 0
        var rest: Optional[
            PreparedCleanupReservation[SharedValue[Self.E]]
        ] = None
        var fallback: Optional[PreparedMemory] = None
        if cleanup:
            retained = cleanup.value().retained_entries()
            width = outcome_error_width(retained, Int.max)
            rest = cleanup.value().reserve_failures(controls)
        else:
            fallback = frames.try_clone()
        var errors = _OutcomeErrorRow[Self.E](
            None,
            Optional(
                PreparedValues[PreparedSharedValueReservation[Self.E]](
                    controls, width
                )
            ),
        )
        for _ in range(width):
            errors.append(PreparedSharedValueReservation[Self.E](frames))
        return Self.from_prepared(
            PreparedOutcome[Self.A, Self.E](
                Optional(value^), Optional(errors^), rest^, retained, fallback^
            )
        )

    def publish(
        deinit self,
        var outcome: Outcome[Self.A, FailureReason[Self.E]],
        var ttl_failure: Optional[Defect] = None,
    ) -> Outcome[SharedValue[Self.A], FailureReason[SharedValue[Self.E]]]:
        if self._arm.isa[PreparedOutcome[Self.A, Self.E]]():
            return self._arm^.unwrap[PreparedOutcome[Self.A, Self.E]]().publish(
                outcome^, ttl_failure^
            )
        var publisher = PreparedOutcome[Self.A, Self.E](
            None,
            None,
            None,
            Int.max,
            Optional(self._arm^.unwrap[PreparedMemory]()),
        )
        return publisher^.publish(outcome^, ttl_failure^)
