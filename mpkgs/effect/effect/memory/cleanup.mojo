"""Reusable cleanup-outcome cells retaining their bounded typed child records."""
from std.sys import size_of, align_of
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import (
    Outcome,
    PrimaryOutcome,
    Finalization,
    CleanupRecord,
    RuntimeErrorMapTarget,
    FailureReason,
    CleanupFailure,
    CleanupCustody,
    ReadyCleanup,
    Defect,
    LibraryDefect,
    Refusal,
    ProviderFailure,
)
from ..core.cleanup import _overflow
from ..core.outcome import _Success, _CleanupAdmissionState
from std.utils import Variant
from .storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    Region,
    SlotPool,
    BufferLease,
    BorrowedMemory,
    Reservation,
    SlotLease,
    PoolLease,
    MemoryUsage,
    ReturnListenerPool,
    ReturnSubscription,
    _checked_add,
)
from .buffer import PreparedValues
from .layout import MemoryLayout
from .storage import MemoryPlan, Partition, _checked_mul
from ..runtime.wake import _RunWake


struct _CleanupBytes:
    pass


struct _CleanupOwners:
    pass


struct _CleanupListeners:
    pass


@fieldwise_init
struct PreparedCleanupDemand(Copyable, ImplicitlyCopyable, Movable):
    """Exact storage demand for a PreparedCleanupPool."""

    var count: Int
    var retained_entries: Int
    var listeners: Int
    var storage_bytes: Int

    @staticmethod
    def for_error[
        E: Movable & Deinitable
    ](
        count: Int,
        retained_entries: Int,
        listeners: Int = 0,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        var bytes = PreparedCleanupPool[E].storage_bytes_with_return_listeners(
            count, retained_entries, listeners, alignment
        )
        return Self(count, retained_entries, listeners, bytes)


struct PreparedCleanupPool[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Each checkout retains one actual outcome cell until its last record dies.

    Payload and owner regions are separately charged to the caller's plan. The
    final typed record is reserved for an overflow summary by the report policy.
    """

    var _unsafe_buffers: SlotPool[BufferLease]
    var _unsafe_records: Int
    var _unsafe_alignment: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def outcome_bytes(
        retained_entries: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        if retained_entries < 0:
            raise MemoryError(MemoryError.InvalidRange)
        return PreparedMemory.storage_bytes(
            _checked_add(retained_entries, 2),
            size_of[CleanupRecord[Self.E]](),
            alignment,
        )

    @staticmethod
    def storage_bytes(
        count: Int, retained_entries: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        var width = Self.outcome_bytes(retained_entries, alignment)
        return _checked_add(
            PreparedMemory.storage_bytes(count, width, alignment),
            PreparedMemory.storage_bytes(
                count, size_of[BufferLease](), alignment
            ),
        )

    @staticmethod
    def storage_bytes_with_return_listeners(
        count: Int,
        retained_entries: Int,
        listeners: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        var base = Self.storage_bytes(count, retained_entries, alignment)
        if listeners < 0:
            raise MemoryError(MemoryError.InvalidRange)
        if listeners == 0:
            return base
        return _checked_add(
            base, ReturnListenerPool.storage_bytes(listeners, alignment)
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        count: Int,
        retained_entries: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(count, retained_entries, alignment)
        var bytes = plan.partition(
            Partition[_CleanupBytes](
                count,
                Self.outcome_bytes(retained_entries, alignment),
                alignment,
            )
        )
        var owners = plan.partition(
            Partition[_CleanupOwners](count, size_of[BufferLease](), alignment)
        )
        return Self(bytes^, owners^, retained_entries)

    @staticmethod
    def prepare_with_return_listeners(
        plan: MemoryPlan,
        count: Int,
        retained_entries: Int,
        listeners: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes_with_return_listeners(
            count, retained_entries, listeners, alignment
        )
        var pool = Self.prepare(plan, count, retained_entries, alignment)
        if listeners > 0:
            var layout = ReturnListenerPool.layout()
            var region = plan.partition(
                Partition[_CleanupListeners](
                    listeners, layout.size(), alignment
                )
            )
            pool.prepare_return_listeners(ReturnListenerPool.prepare(region^))
        return pool^

    @staticmethod
    def frame_layout() -> MemoryLayout:
        return MemoryLayout.of[PoolLease[BufferLease]]()

    def __init__[
        BytesTag: AnyType, OwnersTag: AnyType
    ](
        out self,
        var bytes: Region[BytesTag],
        var owners: Region[OwnersTag],
        retained_entries: Int,
    ) raises MemoryError:
        Self.audit_capture()
        if retained_entries < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var records = _checked_add(retained_entries, 2)
        var alignment = bytes._memory._unsafe_header[].alignment
        if alignment < align_of[CleanupRecord[Self.E]]():
            raise MemoryError(MemoryError.UnsupportedAlignment)
        var width = Self.outcome_bytes(retained_entries, alignment)
        if bytes._memory.usage().capacity != owners._memory.usage().capacity:
            raise MemoryError(MemoryError.InvalidRange)

        def initialize(
            index: Int,
        ) raises MemoryError {bytes, width, alignment} -> BufferLease:
            return bytes._memory.allocate_bytes(width, alignment)

        self._unsafe_buffers = owners^.prepare_pool[BufferLease](initialize)
        self._unsafe_records = records
        self._unsafe_alignment = alignment

    def __init__(
        out self,
        *,
        var unsafe_buffers: SlotPool[BufferLease],
        records: Int,
        alignment: Int,
    ):
        self._unsafe_buffers = unsafe_buffers^
        self._unsafe_records = records
        self._unsafe_alignment = alignment

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_buffers=self._unsafe_buffers.try_clone(),
            records=self._unsafe_records,
            alignment=self._unsafe_alignment,
        )

    def retained_entries(self) -> Int:
        return self._unsafe_records - 2

    def capacity(self) -> Int:
        return self._unsafe_buffers.usage().capacity

    def reusable_capacity(self) -> Int:
        return self._unsafe_buffers.reusable_capacity()

    def available(self) raises MemoryError -> Int:
        return self._unsafe_buffers.available()

    def usage(self) -> MemoryUsage:
        return self._unsafe_buffers.usage()

    def prepare_return_listeners(
        self, var bank: ReturnListenerPool
    ) raises MemoryError:
        self._unsafe_buffers.prepare_return_listeners(bank^)

    def subscribe_returns(self) raises MemoryError -> ReturnSubscription:
        return self._unsafe_buffers.subscribe_returns()

    def reserve(self) raises MemoryError -> PreparedMemory:
        var lease = self._unsafe_buffers.try_checkout()
        var pointer = Pointer[UInt8, MutUnsafeUntrackedOrigin](
            unsafe_from_address=lease.value().address()
        )
        var borrowed = BorrowedMemory[MutUnsafeUntrackedOrigin](
            pointer,
            len(lease.value()),
            self._unsafe_records,
            size_of[CleanupRecord[Self.E]](),
            self._unsafe_alignment,
        )
        var memory = borrowed^._unsafe_into_memory()
        lease^._unsafe_transfer_to_plan(memory._unsafe_header)
        return memory^

    def reserve(
        self, frames: PreparedMemory
    ) raises MemoryError -> PreparedMemory:
        """Reserve both independent quotas before any application callback.

        The existing typed child-header footer retains the initialized frame;
        that frame owns the checked-out outcome buffer until the final record.
        """
        if frames._unsafe_header[].persistent:
            raise MemoryError(MemoryError.InvalidLayout)
        var frame = frames.reserve[PoolLease[BufferLease]]()
        var lease = self._unsafe_buffers.try_checkout()
        var pointer = Pointer[UInt8, MutUnsafeUntrackedOrigin](
            unsafe_from_address=lease.value().address()
        )
        var borrowed = BorrowedMemory[MutUnsafeUntrackedOrigin](
            pointer,
            len(lease.value()),
            self._unsafe_records,
            size_of[CleanupRecord[Self.E]](),
            self._unsafe_alignment,
        )
        var memory = borrowed^._unsafe_into_memory()
        var owner = frame^.initialize(lease^)
        owner^._unsafe_erase()._unsafe_transfer_initialized_to_plan(
            memory._unsafe_header
        )
        return memory^

    def reserve_accumulator[
        A: Movable & Deinitable
    ](
        self,
        frames: PreparedMemory,
        var primary: Outcome[A, FailureReason[Self.E]],
        controls: PreparedMemory,
    ) raises Tuple[
        MemoryError, Outcome[A, FailureReason[Self.E]]
    ] -> PreparedCleanupAccumulator[
        A, Self.E
    ]:
        """Reserve physical cleanup backing, preserving primary on refusal."""
        var reservation: PreparedCleanupReservation[Self.E]
        try:
            reservation = PreparedCleanupReservation[Self.E].prepare(
                self, controls, frames
            )
        except error:
            raise (error^, primary^)
        return reservation^.into_accumulator(primary^)

    def target(
        self, controls: PreparedMemory
    ) raises MemoryError -> RuntimeErrorMapTarget[Self.E]:
        var destinations = PreparedValues[Reservation[CleanupRecord[Self.E]]](
            controls, self._unsafe_records
        )
        var memory = self.reserve()
        for _ in range(self._unsafe_records):
            destinations._unsafe_append_reserved(
                memory.reserve[CleanupRecord[Self.E]]()
            )
        var result = RuntimeErrorMapTarget[Self.E](controls, 0)
        result._records = destinations^
        return result^

    def target(
        self, controls: PreparedMemory, frames: PreparedMemory
    ) raises MemoryError -> RuntimeErrorMapTarget[Self.E]:
        var destinations = PreparedValues[Reservation[CleanupRecord[Self.E]]](
            controls, self._unsafe_records
        )
        var memory = self.reserve(frames)
        for _ in range(self._unsafe_records):
            destinations._unsafe_append_reserved(
                memory.reserve[CleanupRecord[Self.E]]()
            )
        var result = RuntimeErrorMapTarget[Self.E](controls, 0)
        result._records = destinations^
        return result^

    def close(self):
        self._unsafe_buffers.close()


@fieldwise_init
struct _PreparedCleanupAdmissionData[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var targets: RuntimeErrorMapTarget[Self.E]
    var retained: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def take_parts(deinit self) -> Tuple[RuntimeErrorMapTarget[Self.E], Int]:
        return self.targets^, self.retained


struct _BoundedCleanup[E: Movable & Deinitable](Movable):
    var targets: RuntimeErrorMapTarget[Self.E]
    var retained: Int
    var values: CleanupCustody[Self.E]
    var summary: Optional[ReadyCleanup[Self.E]]
    var count: Int
    var omitted: UInt
    var saturated: Bool

    def __init__(
        out self,
        *,
        var unsafe_targets: RuntimeErrorMapTarget[Self.E],
        retained: Int,
    ):
        """Unsafe: targets holds at least retained+2 matching fresh records."""
        self.targets = unsafe_targets^
        self.retained = retained
        self.values = CleanupCustody[Self.E]()
        self.summary = None
        self.count = 0
        self.omitted = 0
        self.saturated = False

    def __init__(
        out self,
        *,
        var unsafe_values: CleanupCustody[Self.E],
        var unsafe_state: _CleanupAdmissionState[Self.E],
    ):
        """Unsafe: values and state are the unchanged parts of one report."""
        var targets, retained, count, omitted, saturated, has_summary = (
            unsafe_state^.take_parts()
        )
        self.targets = targets^
        self.retained = retained
        self.values = CleanupCustody[Self.E]()
        self.summary = None
        self.count = count
        self.omitted = omitted
        self.saturated = saturated
        var remaining = unsafe_values.count()
        while case .some(var ready) = unsafe_values.pop_ready():
            if remaining == 1 and has_summary:
                self.summary = ready^
            else:
                self.values.append(ready^)
            remaining -= 1

    def push(mut self, var failure: CleanupFailure[Self.E]):
        # The first failure is the inline first field in Rust. Its Mojo cell is
        # explicitly included in the outcome quota alongside tail and summary.
        if self.values.count() == 0:
            self.values.append(
                ReadyCleanup(self.targets._unsafe_take_slot(), failure^)
            )
            return
        var incoming = failure.visit(
            lambda (value: Self.E) -> Optional[LibraryDefect]: None,
            _overflow,
            lambda () -> Optional[LibraryDefect]: None,
            lambda (value: Refusal) -> Optional[LibraryDefect]: None,
            lambda (value: ProviderFailure) -> Optional[LibraryDefect]: None,
        )
        if not incoming and self.count < self.retained:
            self.values.append(
                ReadyCleanup(self.targets._unsafe_take_slot(), failure^)
            )
            self.count += 1
            return
        var additional = UInt(1)
        if incoming:
            additional = incoming.value().omitted
            self.saturated = self.saturated or incoming.value().saturated
        if additional > UInt.max - self.omitted:
            self.omitted = UInt.max
            self.saturated = True
        else:
            self.omitted += additional
        var marker = CleanupFailure[Self.E].defect(
            Defect.library(
                LibraryDefect.cleanup_overflow(self.omitted, self.saturated)
            )
        )
        if self.summary:
            self.summary.value()._unsafe_owner.value()._unsafe_failure = marker^
        else:
            self.summary = ReadyCleanup(
                self.targets._unsafe_take_slot(), marker^
            )
        # Install the summary while retained failures are still owned, before
        # any omitted application payload is destroyed. No metadata gate is held.
        _ = failure^

    def append_reason(mut self, var reason: FailureReason[Self.E]):
        try:
            self.push(reason^.into_cleanup())
        except compound:
            var primary, children = compound^._take_parts()
            if case .some(var failure) = primary^.into_cleanup():
                self.push(failure^)
            while case .some(var failure) = children.pop():
                self.push(failure^)

    def into_parts(
        deinit self,
    ) -> Tuple[CleanupCustody[Self.E], _CleanupAdmissionState[Self.E]]:
        var has_summary = Bool(self.summary)
        if self.summary:
            self.values.append(self.summary.take())
        if self.targets.available() == 0:
            self.targets._records = PreparedValues[
                Reservation[CleanupRecord[Self.E]]
            ].empty()
        return self.values^, _CleanupAdmissionState[Self.E](
            self.targets^,
            self.retained,
            self.count,
            self.omitted,
            self.saturated,
            has_summary,
        )

    def finish(deinit self) -> CleanupCustody[Self.E]:
        var values, state = self^.into_parts()
        values._unsafe_admission = state^
        return values^


struct PreparedCleanupReservation[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """One preadmitted cleanup outcome, consumed by its single publication."""

    var _unsafe_arm: Variant[
        Reservation[CleanupRecord[Self.E]],
        SlotLease[_PreparedCleanupAdmissionData[Self.E]],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def control_layout(retained: Int) raises MemoryError -> MemoryLayout:
        if retained < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var count = _checked_add(retained, 2)
        return MemoryLayout.of[_PreparedCleanupAdmissionData[Self.E]]().maximum(
            MemoryLayout(
                _checked_mul(
                    count, size_of[Reservation[CleanupRecord[Self.E]]]()
                ),
                align_of[Reservation[CleanupRecord[Self.E]]](),
            )
        )

    def __init__(out self, var ordinary: Reservation[CleanupRecord[Self.E]]):
        self._unsafe_arm = Variant[
            Reservation[CleanupRecord[Self.E]],
            SlotLease[_PreparedCleanupAdmissionData[Self.E]],
        ](ordinary^)

    def __init__(
        out self,
        *,
        var unsafe_prepared: SlotLease[_PreparedCleanupAdmissionData[Self.E]],
    ):
        """Unsafe: targets belong to one fresh admitted outcome and policy."""
        self._unsafe_arm = Variant[
            Reservation[CleanupRecord[Self.E]],
            SlotLease[_PreparedCleanupAdmissionData[Self.E]],
        ](unsafe_prepared^)

    @staticmethod
    def prepare(
        pool: PreparedCleanupPool[Self.E], controls: PreparedMemory
    ) raises MemoryError -> Self:
        return Self.prepare(pool, controls, controls)

    @staticmethod
    def prepare(
        pool: PreparedCleanupPool[Self.E],
        controls: PreparedMemory,
        frames: PreparedMemory,
    ) raises MemoryError -> Self:
        var admitted = controls.reserve[_PreparedCleanupAdmissionData[Self.E]]()
        var targets = pool.target(controls, frames)
        return Self(
            unsafe_prepared=admitted
            ^.initialize(
                _PreparedCleanupAdmissionData[Self.E](
                    targets^, pool.retained_entries()
                )
            )
        )

    def append(
        deinit self,
        mut destination: CleanupCustody[Self.E],
        var reason: FailureReason[Self.E],
    ):
        if self._unsafe_arm.isa[Reservation[CleanupRecord[Self.E]]]():
            var reservation = (
                self._unsafe_arm^.unwrap[Reservation[CleanupRecord[Self.E]]]()
            )
            try:
                var failure = reason^.into_cleanup()
                destination.append(ReadyCleanup(reservation^, failure^))
            except compound:
                var primary, children = compound^._take_parts()
                if case .some(var failure) = primary^.into_cleanup():
                    destination.append(ReadyCleanup(reservation^, failure^))
                destination.append_custody(children^)
            return
        var admitted = (
            self._unsafe_arm
            ^.unwrap[SlotLease[_PreparedCleanupAdmissionData[Self.E]]]()
        )
        var data = (
            admitted
            ^._unsafe_erase().unsafe_take[
                _PreparedCleanupAdmissionData[Self.E]
            ]()
        )
        var targets, retained = data^.take_parts()
        var bounded = _BoundedCleanup[Self.E](
            unsafe_targets=targets^, retained=retained
        )
        bounded.append_reason(reason^)
        destination.append_custody(bounded^.finish())

    def is_prepared(self) -> Bool:
        return self._unsafe_arm.isa[
            SlotLease[_PreparedCleanupAdmissionData[Self.E]]
        ]()

    def _take_arm(
        deinit self,
    ) -> Variant[
        Reservation[CleanupRecord[Self.E]],
        SlotLease[_PreparedCleanupAdmissionData[Self.E]],
    ]:
        return self._unsafe_arm^

    def into_accumulator(
        deinit self,
    ) -> PreparedCleanupAccumulator[NoneType, Self.E]:
        return PreparedCleanupAccumulator[NoneType, Self.E](
            self^, Outcome[NoneType, FailureReason[Self.E]].success(None)
        )

    def into_accumulator[
        A: Movable & Deinitable
    ](
        deinit self, var primary: Outcome[A, FailureReason[Self.E]]
    ) -> PreparedCleanupAccumulator[A, Self.E]:
        return PreparedCleanupAccumulator[A, Self.E](self^, primary^)

    def append_reserved_outcome[
        A: Movable & Deinitable
    ](
        deinit self,
        var primary: Outcome[A, FailureReason[Self.E]],
        var cleanup: Outcome[NoneType, FailureReason[Self.E]],
    ) -> Outcome[A, FailureReason[Self.E]]:
        """Join one cleanup with structurally fresh, already admitted custody.
        """
        var accumulation = self^.into_accumulator(primary^)
        var fallback: Optional[Reservation[CleanupRecord[Self.E]]] = None
        try:
            _ = cleanup^.take()
        except reason:
            accumulation._unsafe_append_reason(reason^, fallback)
        return accumulation^.finish()


@fieldwise_init
struct PreparedCleanupConfig[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Independent diagnostic buffers and destruction-frame authority."""

    var pool: PreparedCleanupPool[Self.E]
    var frames: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def new(
        var pool: PreparedCleanupPool[Self.E], var frames: PreparedMemory
    ) -> Self:
        return Self(pool^, frames^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.pool.try_clone(), self.frames.try_clone())

    def retained_entries(self) -> Int:
        return self.pool.retained_entries()

    def validate_frames(self) raises MemoryError:
        var required = self.pool.frame_layout()
        if required.alignment() > self.frames._unsafe_header[].alignment:
            raise MemoryError(
                MemoryError.UnsupportedAlignment,
                required.alignment(),
                self.frames._unsafe_header[].alignment,
            )
        if required.size() > self.frames._unsafe_header[].slot_bytes:
            raise MemoryError(
                MemoryError.ValueTooLarge,
                required.size(),
                self.frames._unsafe_header[].slot_bytes,
            )

    def reserve_failures(
        self, controls: PreparedMemory
    ) raises MemoryError -> PreparedCleanupReservation[Self.E]:
        self.validate_frames()
        return PreparedCleanupReservation[Self.E].prepare(
            self.pool, controls, self.frames
        )

    def reserve[
        A: Movable & Deinitable
    ](
        self,
        var primary: Outcome[A, FailureReason[Self.E]],
        controls: PreparedMemory,
    ) raises Tuple[
        MemoryError, Outcome[A, FailureReason[Self.E]]
    ] -> PreparedCleanupAccumulator[
        A, Self.E
    ]:
        """Return the unchanged primary together with any admission refusal."""
        return self.pool.reserve_accumulator(self.frames, primary^, controls)

    def target(
        self, controls: PreparedMemory
    ) raises MemoryError -> RuntimeErrorMapTarget[Self.E]:
        self.validate_frames()
        return self.pool.target(controls, self.frames)

    def subscribe_returns(
        self,
    ) raises MemoryError -> CleanupReturnWaiter[Self.E]:
        """Admit one listener in each actual pool and retain both authorities.
        """
        var buffers = self.pool.subscribe_returns()
        var frames = self.frames.subscribe_returns()
        return CleanupReturnWaiter[Self.E](
            buffers^, frames^, self.pool.try_clone(), self.frames.try_clone()
        )


@fieldwise_init
struct CleanupReturnWaiter[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """One owning host subscription to both independent cleanup quotas."""

    var buffers: ReturnSubscription
    var frames: ReturnSubscription
    var pool: PreparedCleanupPool[Self.E]
    var frame_pool: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def try_reserve_pair(
        self,
    ) raises MemoryError -> Tuple[PreparedMemory, PreparedMemory]:
        """Return complete buffer/frame pairs; unwind every partial admission.
        """
        var first = self.pool.reserve(self.frame_pool)
        var second = self.pool.reserve(self.frame_pool)
        return first^, second^

    def _detach(self):
        var frames = self.frames.take_waker()
        var buffers = self.buffers.take_waker()
        _ = frames^
        _ = buffers^

    def _pair_available(self) raises MemoryError -> Bool:
        if (
            self.frame_pool.reusable_capacity() < 2
            or self.pool.reusable_capacity() < 2
        ):
            raise MemoryError(MemoryError.NoSlot)
        var frames = self.frame_pool.available()
        var buffers = self.pool.available()
        return frames >= 2 and buffers >= 2

    def _register_pair(self, wake: _RunWake) raises MemoryError -> Bool:
        var frames_epoch = self.frames.reset()
        var buffers_epoch = self.buffers.reset()
        if self._pair_available():
            return True
        var frames_waker = wake.return_waker()
        var buffers_waker = wake.return_waker()
        self.frames.register(frames_waker^, frames_epoch)
        self.buffers.register(buffers_waker^, buffers_epoch)
        return False

    def wait_pair_available(
        mut self, mut wake: _RunWake
    ) -> _CleanupPairAwaitable[Self.E, origin_of(self), origin_of(wake)]:
        """Suspend without holding either quota; return registration is scoped.

        The caller supplies its existing native readiness cell. Epochs bridge
        each capacity check and listener registration without a lost return.
        Memory refusals remain typed across native await through the outcome.
        """
        return _CleanupPairAwaitable(Pointer(to=self), Pointer(to=wake))


@fieldwise_init
struct _CleanupPairAwaitable[
    E: Movable & Deinitable, waiter_origin: MutOrigin, wake_origin: MutOrigin
](Movable):
    var waiter: Pointer[CleanupReturnWaiter[Self.E], Self.waiter_origin]
    var wake: Pointer[_RunWake, Self.wake_origin]

    @inline(.always)
    def __await__(self) -> Outcome[NoneType, MemoryError]:
        # Native suspension is inlined into the caller's existing coroutine.
        # Its origin-bound borrow retains both authorities until scoped detach.
        var registration = _CleanupWaitRegistration(self.waiter)
        while True:
            var ready: Bool
            try:
                ready = registration.waiter[]._register_pair(self.wake[])
            except error:
                return Outcome[NoneType, MemoryError].failure(error^)
            if ready:
                return Outcome[NoneType, MemoryError].success(None)
            _ = self.wake[].__await__()


@fieldwise_init
struct _CleanupWaitRegistration[E: Movable & Deinitable, origin: MutOrigin](
    Movable
):
    var waiter: Pointer[CleanupReturnWaiter[Self.E], Self.origin]

    def __deinit__(deinit self):
        self.waiter[]._detach()


struct PreparedCleanupAccumulator[
    A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    """One outcome-wide quota retained across independent append/poll calls."""

    var _unsafe_primary: PrimaryOutcome[Self.E]
    var _unsafe_success: Optional[_Success[Self.A]]
    var _unsafe_bounded: Optional[_BoundedCleanup[Self.E]]
    var _unsafe_ordinary: CleanupCustody[Self.E]
    var _unsafe_spare: Optional[Reservation[CleanupRecord[Self.E]]]
    var _unsafe_previous: Optional[CleanupCustody[Self.E]]
    var _unsafe_previous_admission: Optional[_CleanupAdmissionState[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var reservation: PreparedCleanupReservation[Self.E],
        var primary: Outcome[Self.A, FailureReason[Self.E]],
    ):
        self._unsafe_primary = PrimaryOutcome[Self.E].succeeded()
        self._unsafe_success = None
        self._unsafe_bounded = None
        self._unsafe_ordinary = CleanupCustody[Self.E]()
        self._unsafe_spare = None
        self._unsafe_previous = None
        self._unsafe_previous_admission = None
        var arm = reservation^._take_arm()
        if arm.isa[Reservation[CleanupRecord[Self.E]]]():
            self._unsafe_spare = (
                arm^.unwrap[Reservation[CleanupRecord[Self.E]]]()
            )
        else:
            var admitted = (
                arm^.unwrap[SlotLease[_PreparedCleanupAdmissionData[Self.E]]]()
            )
            var data = (
                admitted
                ^._unsafe_erase().unsafe_take[
                    _PreparedCleanupAdmissionData[Self.E]
                ]()
            )
            var targets, retained = data^.take_parts()
            self._unsafe_bounded = _BoundedCleanup[Self.E](
                unsafe_targets=targets^, retained=retained
            )
        self._load_primary(primary^)

    def __init__(
        out self,
        *,
        var unsafe_bounded: _BoundedCleanup[Self.E],
        var primary: Outcome[Self.A, FailureReason[Self.E]],
    ):
        self._unsafe_primary = PrimaryOutcome[Self.E].succeeded()
        self._unsafe_success = None
        self._unsafe_bounded = unsafe_bounded^
        self._unsafe_ordinary = CleanupCustody[Self.E]()
        self._unsafe_spare = None
        self._unsafe_previous = None
        self._unsafe_previous_admission = None
        self._load_primary(primary^)

    def __init__(
        out self,
        *,
        var unsafe_bounded: _BoundedCleanup[Self.E],
        var unsafe_primary: PrimaryOutcome[Self.E],
    ):
        self._unsafe_primary = unsafe_primary^
        self._unsafe_success = None
        self._unsafe_bounded = unsafe_bounded^
        self._unsafe_ordinary = CleanupCustody[Self.E]()
        self._unsafe_spare = None
        self._unsafe_previous = None
        self._unsafe_previous_admission = None

    def _load_primary(
        mut self, var primary: Outcome[Self.A, FailureReason[Self.E]]
    ):
        try:
            self._unsafe_success = _Success(primary^.take())
        except reason:
            try:
                self._unsafe_primary = reason^.into_primary()
            except compound:
                var base, children = compound^._take_parts()
                self._unsafe_primary = base^
                if self._unsafe_bounded:
                    if children._unsafe_admission:
                        self._unsafe_previous_admission = (
                            children._unsafe_admission.take()
                        )
                    if case .some(var failure) = children.pop():
                        self._unsafe_bounded.value().push(failure^)
                    self._unsafe_previous = children^
                else:
                    self._unsafe_ordinary = children^

    def _flush_previous(mut self):
        if self._unsafe_previous:
            var previous = self._unsafe_previous.take()
            if self._unsafe_bounded:
                while case .some(var failure) = previous.pop():
                    self._unsafe_bounded.value().push(failure^)
            else:
                self._unsafe_ordinary.append_custody(previous^)
            self._unsafe_previous_admission = None

    @staticmethod
    def rejoin(
        var outcome: Outcome[Self.A, FailureReason[Self.E]],
        var spare: Optional[_CleanupAdmissionState[Self.E]] = None,
    ) raises Tuple[
        Outcome[Self.A, FailureReason[Self.E]],
        Optional[_CleanupAdmissionState[Self.E]],
    ] -> Self:
        """Resume the actual prepared quota, or return both unchanged inputs."""
        if spare:
            if (
                spare.value().count != 0
                or spare.value().has_summary
                or spare.value().omitted != 0
                or spare.value().saturated
                or spare.value().targets.available()
                != spare.value().retained + 2
            ):
                raise (outcome^, spare^)
            var bounded = _BoundedCleanup[Self.E](
                unsafe_values=CleanupCustody[Self.E](),
                unsafe_state=spare.take(),
            )
            return Self(unsafe_bounded=bounded^, primary=outcome^)
        var success: Self.A
        try:
            success = outcome^.take()
        except reason:
            var report: Finalization[Self.E]
            try:
                report = reason^.take_finalization()
            except unchanged:
                raise (
                    Outcome[Self.A, FailureReason[Self.E]].failure(unchanged^),
                    spare^,
                )
            if not report.cleanups._unsafe_admission:
                raise (
                    Outcome[Self.A, FailureReason[Self.E]].failure(
                        FailureReason[Self.E].finalization_failed(report^)
                    ),
                    spare^,
                )
            var primary, values = report^._take_parts()
            var state = values._unsafe_admission.take()
            var bounded = _BoundedCleanup[Self.E](
                unsafe_values=values^, unsafe_state=state^
            )
            return Self(unsafe_bounded=bounded^, unsafe_primary=primary^)
        raise (Outcome[Self.A, FailureReason[Self.E]].success(success^), spare^)

    def is_prepared(self) -> Bool:
        return Bool(self._unsafe_bounded)

    def _push(
        mut self,
        var failure: CleanupFailure[Self.E],
        mut fallback: Optional[Reservation[CleanupRecord[Self.E]]],
    ):
        if self._unsafe_bounded:
            self._unsafe_bounded.value().push(failure^)
        elif fallback:
            self._unsafe_ordinary.append(
                ReadyCleanup(fallback.take(), failure^)
            )
        else:
            self._unsafe_ordinary.append(
                ReadyCleanup(self._unsafe_spare.take(), failure^)
            )
        # Retire a successful A only after its first cleanup failure is installed.
        self._unsafe_success = None

    def append_reason(
        mut self,
        var reason: FailureReason[Self.E],
        var fallback: Optional[Reservation[CleanupRecord[Self.E]]] = None,
    ) -> Optional[FailureReason[Self.E]]:
        """Append with checked preheld ordinary custody, preserving any refusal.
        """
        if not self._unsafe_bounded and not fallback and not self._unsafe_spare:
            var needs_head = reason.visit(
                lambda (value: Self.E) -> Bool: True,
                lambda (value: Refusal) -> Bool: True,
                lambda () -> Bool: True,
                lambda (value: ProviderFailure) -> Bool: True,
                lambda (value: Defect) -> Bool: True,
                lambda (
                    value: Finalization[Self.E]
                ) -> Bool: not value.primary.is_success(),
            )
            if needs_head:
                return reason^
        self._unsafe_append_reason(reason^, fallback)
        return None

    def _unsafe_append_reason(
        mut self,
        var reason: FailureReason[Self.E],
        mut fallback: Optional[Reservation[CleanupRecord[Self.E]]],
    ):
        """Unsafe: a required ordinary head has a live spare/fallback reservation.

        Prepared targets or a fresh reservation establish this without another
        admission. The checked public append validates it before consuming input.
        """
        self._flush_previous()
        try:
            self._push(reason^.into_cleanup(), fallback)
        except compound:
            var primary, children = compound^._take_parts()
            if case .some(var head) = primary^.into_cleanup():
                self._push(head^, fallback)
            if self._unsafe_bounded:
                while case .some(var failure) = children.pop():
                    self._unsafe_bounded.value().push(failure^)
                    self._unsafe_success = None
            else:
                var nonempty = children.count() > 0
                self._unsafe_ordinary.append_custody(children^)
                if nonempty:
                    self._unsafe_success = None

    def append_outcome(
        mut self,
        var cleanup: Outcome[NoneType, FailureReason[Self.E]],
        var fallback: Optional[Reservation[CleanupRecord[Self.E]]] = None,
    ) -> Optional[FailureReason[Self.E]]:
        self._flush_previous()
        try:
            _ = cleanup^.take()
        except reason:
            return self.append_reason(reason^, fallback^)
        return None

    def into_parts(
        deinit self,
    ) -> Tuple[
        Outcome[Self.A, FailureReason[Self.E]],
        Optional[_CleanupAdmissionState[Self.E]],
    ]:
        """Keep the prepared quota in the report, or in its empty spare."""
        self._flush_previous()
        var failures: CleanupCustody[Self.E]
        var spare: Optional[_CleanupAdmissionState[Self.E]] = None
        if self._unsafe_bounded:
            var values, state = self._unsafe_bounded.take().into_parts()
            if values.count():
                values._unsafe_admission = state^
            else:
                spare = state^
            failures = values^
        else:
            failures = self._unsafe_ordinary^
        if failures.count():
            _ = self._unsafe_success^
            return (
                Outcome[Self.A, FailureReason[Self.E]].failure(
                    FailureReason[Self.E].finalization_failed(
                        Finalization[Self.E](
                            primary=self._unsafe_primary^,
                            transferred_cleanups=failures^,
                        )
                    )
                ),
                spare^,
            )
        if self._unsafe_success:
            var success = self._unsafe_success.take()
            return (
                Outcome[Self.A, FailureReason[Self.E]].success(success^.take()),
                spare^,
            )
        var reason = self._unsafe_primary^.into_reason()
        if reason:
            return (
                Outcome[Self.A, FailureReason[Self.E]].failure(reason.take()),
                spare^,
            )
        return (
            Outcome[Self.A, FailureReason[Self.E]].failure(
                FailureReason[Self.E].defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
            spare^,
        )

    def finish(deinit self) -> Outcome[Self.A, FailureReason[Self.E]]:
        var outcome, spare = self^.into_parts()
        _ = spare^
        return outcome^


struct PreparedExitMapper[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """One preadmitted target, preserving eager expected-error callback order.
    """

    var _unsafe_targets: RuntimeErrorMapTarget[Self.E]
    var _unsafe_retained: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var unsafe_targets: RuntimeErrorMapTarget[Self.E],
        retained: Int,
    ):
        """Unsafe: fresh targets has retained+2 actual typed record reservations.
        """
        self._unsafe_targets = unsafe_targets^
        self._unsafe_retained = retained

    @staticmethod
    def cleanup_buffers_per_mapping() -> Int:
        return 1

    @staticmethod
    def validate_bound(
        config: PreparedCleanupConfig[Self.E], source_retained: Int
    ) raises MemoryError:
        if source_retained < 0:
            raise MemoryError(MemoryError.InvalidRange)
        if source_retained > config.retained_entries():
            raise MemoryError(
                MemoryError.ValueTooLarge,
                _checked_mul(
                    source_retained, size_of[CleanupFailure[Self.E]]()
                ),
                _checked_mul(
                    config.retained_entries(), size_of[CleanupFailure[Self.E]]()
                ),
            )

    @staticmethod
    def admit(
        config: PreparedCleanupConfig[Self.E], controls: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(
            unsafe_targets=config.target(controls),
            retained=config.retained_entries(),
        )

    @staticmethod
    def admit_bounded(
        config: PreparedCleanupConfig[Self.E],
        source_retained: Int,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        Self.validate_bound(config, source_retained)
        return Self.admit(config, controls)

    def into_targets(deinit self) -> RuntimeErrorMapTarget[Self.E]:
        return self._unsafe_targets^

    def map[
        A: Movable & Deinitable,
        SourceError: Movable & Deinitable,
        F: def(var SourceError) -> Self.E,
    ](
        deinit self,
        var outcome: Outcome[A, FailureReason[SourceError]],
        mapper: F,
    ) -> Outcome[A, FailureReason[Self.E]]:
        return self^._map_with_limit(outcome^, None, mapper)

    def _map_with_limit[
        A: Movable & Deinitable,
        SourceError: Movable & Deinitable,
        F: def(var SourceError) -> Self.E,
    ](
        deinit self,
        var outcome: Outcome[A, FailureReason[SourceError]],
        retained: Optional[UInt],
        mapper: F,
    ) -> Outcome[A, FailureReason[Self.E]]:
        var reason: FailureReason[SourceError]
        try:
            return Outcome[A, FailureReason[Self.E]].success(outcome^.take())
        except failure:
            reason = failure^
        var details: Finalization[SourceError]
        try:
            var primary = reason^.into_primary()
            var mapped = primary^.map_error_with[Self.E](mapper)
            var result = mapped^.into_reason()
            return Outcome[A, FailureReason[Self.E]].failure(result.take())
        except value:
            details = value^
        var primary, children = details^._take_parts()
        var mapped_primary = primary^.map_error_with[Self.E](mapper)
        var bounded = _BoundedCleanup[Self.E](
            unsafe_targets=self._unsafe_targets^, retained=self._unsafe_retained
        )
        var first = children.pop()
        bounded.push(first.take().map_error_with[Self.E](mapper))
        var retained_count = UInt(0)
        while case .some(var failure) = children.pop():
            var summary = failure.visit(
                lambda (value: SourceError) -> Optional[LibraryDefect]: None,
                _overflow,
                lambda () -> Optional[LibraryDefect]: None,
                lambda (value: Refusal) -> Optional[LibraryDefect]: None,
                lambda (value: ProviderFailure) -> Optional[
                    LibraryDefect
                ]: None,
            )
            if not retained or retained_count < retained.value() or summary:
                bounded.push(failure^.map_error_with[Self.E](mapper))
                if retained and not summary:
                    retained_count += 1
            else:
                bounded.push(
                    CleanupFailure[Self.E].defect(
                        Defect.library(
                            LibraryDefect.cleanup_overflow(UInt(1), False)
                        )
                    )
                )
                _ = failure^
        return Outcome[A, FailureReason[Self.E]].failure(
            FailureReason[Self.E].finalization_failed(
                Finalization[Self.E](
                    primary=mapped_primary^,
                    transferred_cleanups=bounded^.finish(),
                )
            )
        )

    def map_retained[
        A: Movable & Deinitable,
        SourceError: Movable & Deinitable,
        F: def(var SourceError) -> Self.E,
    ](
        deinit self,
        var outcome: Outcome[A, FailureReason[SourceError]],
        mapper: F,
    ) -> Outcome[A, FailureReason[Self.E]]:
        """Only retained expected payloads consume mapper resources/callbacks.
        """
        var retained = UInt(self._unsafe_retained)
        return self^._map_with_limit(outcome^, Optional(retained), mapper)

    def map_retained[
        A: Movable & Deinitable,
        SourceError: Movable & Deinitable,
        F: def(var SourceError) -> Self.E,
    ](
        deinit self,
        var outcome: Outcome[A, FailureReason[SourceError]],
        retained: UInt,
        mapper: F,
    ) -> Outcome[A, FailureReason[Self.E]]:
        """Map at most retained ordinary suffix entries, preserving summaries.

        The unsigned type enforces a nonnegative source-side limit. Destination
        storage remains bounded by the configuration admitted for this mapper.
        """
        return self^._map_with_limit(outcome^, Optional(retained), mapper)
