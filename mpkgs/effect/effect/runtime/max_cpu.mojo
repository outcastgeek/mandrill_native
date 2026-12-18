"""CPU task scheduling delegated to caller-selected MAX runtime contexts.

Job and provider control records are admitted by PreparedMemory. The public
MAX API manages the native pool and stacks. An executable-installed route
can pre-admit callback closure and coroutine storage from the same plan.
"""
from max.gpu.host import DeviceContext, DeviceAttribute
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from std.atomic import Atomic
from std.runtime import parallelism_level
from std.runtime._asyncrt import RaisingTask, create_raising_task
from std.builtin._coroutine import _suspend_async
from ..memory.storage import (
    BufferLease,
    PreparedMemory,
    MemoryError,
    SlotLease,
    SharedSlot,
    Reservation,
)
from ..memory.layout import MemoryLayout
from ..core.computation import (
    Effect,
    HasMemory,
    Exit,
    _GraphState,
    _cancel_success,
)
from ..core.outcome import (
    LibraryDefect,
    Outcome,
    ErrorDomain,
    FailurePolicy,
    ProviderFailure,
    Defect,
    Refusal,
    FailureReason,
    PrimaryOutcome,
    CleanupFailure,
    CleanupRecord,
    CleanupCustody,
    ReadyCleanup,
    Finalization,
    classify,
)
from .poll import (
    PendingOperation,
    _poll_operation,
    RunContext,
    _BlockingJoinableOperation,
    _InheritedCancellation,
)
from .wake import _schedule_resume
from .trace import TraceContext
from .cancellation import Cancellation, PreparedCancellationBank
from .max_settlement import CPUCallbackCompletion
from ..scope.owner import ScopeOwner, ScopedFiber, OwnedFiber, HasScope
from .parallel import (
    DriverJob,
    CancellationView,
    ParallelJob,
    TaskStatus,
    ParallelReport,
    PositiveWidth,
    _Batch,
    _JobCancellation,
    _run_job_batch,
    _ParallelCapture,
)


@fieldwise_init
struct CPUSynchronizationFailure(Copyable, Equatable, Writable):
    """Allocation-free report identifying the selected stream that failed."""

    var lane: Int

    def __eq__(self, other: Self) -> Bool:
        return self.lane == other.lane


@fieldwise_init
struct _NativeCallbackStorage(Movable):
    var closure: BufferLease
    var frame: BufferLease
    var install: def(var BufferLease, var BufferLease) thin -> None
    var finish_install: def(Bool) thin -> None
    var driver: Optional[BufferLease]
    var install_driver: Optional[def(var BufferLease) thin -> None]
    var submission_accepted: Optional[def() thin -> Bool]

    def transfer(
        deinit self,
    ) -> Tuple[def(Bool) thin -> None, Optional[def() thin -> Bool],]:
        if case .some(var storage) = self.driver^:
            self.install_driver.value()(storage^)
        self.install(self.closure^, self.frame^)
        return self.finish_install, self.submission_accepted


@fieldwise_init
struct _NativeCallbackRoute(Movable):
    var memory: PreparedMemory
    var closure_bytes: Int
    var frame_bytes: Int
    var alignment: Int
    var install: def(var BufferLease, var BufferLease) thin -> None
    var finish_install: def(Bool) thin -> None
    var driver_bytes: Int
    var install_driver: Optional[def(var BufferLease) thin -> None]
    var submission_accepted: Optional[def() thin -> Bool]

    def reserve(self) raises MemoryError -> _NativeCallbackStorage:
        var closure = self.memory.allocate_bytes(
            self.closure_bytes, self.alignment
        )
        var frame = self.memory.allocate_bytes(self.frame_bytes, self.alignment)
        var driver: Optional[BufferLease] = None
        if self.driver_bytes != 0:
            driver = self.memory.allocate_bytes(
                self.driver_bytes, self.alignment
            )
        return _NativeCallbackStorage(
            closure^,
            frame^,
            self.install,
            self.finish_install,
            driver^,
            self.install_driver,
            self.submission_accepted,
        )


@fieldwise_init
struct _MAXStartStorage[J: ParallelJob, E: Movable & Deinitable, width: Int](
    Movable, UnsafeAuditedCapture
):
    var batch: Reservation[_Batch[Self.J]]
    var provider_cleanup: Reservation[CleanupRecord[Self.E]]
    var synchronization_cleanup: Reservation[CleanupRecord[Self.E]]
    var completion: CPUCallbackCompletion
    var callbacks: Array[Optional[_NativeCallbackStorage], Self.width]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.J]()
        require_owned_capture[Self.E]()
        require_owned_capture[CleanupRecord[Self.E]]()
        require_owned_capture[BufferLease]()
        require_owned_capture[CPUCallbackCompletion]()
        # The batch is still uninitialized reservation storage. MAX installs
        # its job pointer only after taking the stable owning jobs lease.
        # Callback storage owns byte leases; its installer functions are thin.

    def unpack(
        deinit self,
    ) -> Tuple[
        Reservation[_Batch[Self.J]],
        Reservation[CleanupRecord[Self.E]],
        Reservation[CleanupRecord[Self.E]],
        CPUCallbackCompletion,
        Array[Optional[_NativeCallbackStorage], Self.width],
    ]:
        return (
            self.batch^,
            self.provider_cleanup^,
            self.synchronization_cleanup^,
            self.completion^,
            self.callbacks^,
        )


@fieldwise_init
struct _MAXProviderControl[width: Int](Movable):
    var lanes: Array[Atomic[Int64], Self.width]
    var closed: Atomic[Int64]
    var budget: Atomic[Int64]
    var submitted: Atomic[Int64]

    def take_submission(mut self) -> Bool:
        if self.closed.load() != 0:
            return False
        var remaining = self.budget.load()
        while remaining >= 0:
            if remaining == 0:
                return False
            if self.budget.compare_exchange(remaining, remaining - 1):
                return True
        return True

    def restore_submission(mut self):
        if self.budget.load() >= 0:
            _ = self.budget.fetch_add(1)


struct MAXCPUProvider[width: Int](Movable, UnsafeAuditedCapture):
    """Own selected CPU contexts and admit disjoint lanes to concurrent groups.

    Supply distinct contexts for independently progressing lanes. Copying a
    DeviceContext retains the same stream, so copies are not independent lanes.
    Construct CPU contexts with the raising DeviceContext.CPU(api="cpu") API;
    DeviceContext.cpu() catches construction failure and aborts upstream.
    """

    var _contexts: Array[DeviceContext.CPU, Self.width]
    var _gate: SharedSlot[_MAXProviderControl[Self.width]]
    var _available_workers: Int
    var _native_callback_route: Optional[_NativeCallbackRoute]

    @staticmethod
    def control_layout() -> MemoryLayout:
        """Exact selected-R control-cell geometry; querying allocates nothing.
        """
        comptime assert Self.width > 0, "provider width must be positive"
        return MemoryLayout.of[_MAXProviderControl[Self.width]]()

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: checked MAX contexts own refcounted native handles. Raw
        # upstream context construction is already an explicit unsafe boundary.
        # This adapter retains every handle through callback-data settlement.
        require_owned_capture[SharedSlot[_MAXProviderControl[Self.width]]]()
        require_owned_capture[PreparedMemory]()

    def __init__(
        out self,
        var contexts: Array[DeviceContext.CPU, Self.width],
        memory: PreparedMemory,
        submission_budget: Int = -1,
    ) raises MemoryError:
        comptime assert Self.width > 0, "parallel width must be positive"
        var reserved = memory.reserve[_MAXProviderControl[Self.width]]()
        var lanes = Array[Atomic[Int64], Self.width](
            fill_with=lambda (index: Int) -> Atomic[Int64]: Atomic(Int64(0))
        )
        self._gate = (
            reserved
            ^.initialize(
                _MAXProviderControl[Self.width](
                    lanes^,
                    Atomic(Int64(0)),
                    Atomic(Int64(submission_budget)),
                    Atomic(Int64(0)),
                )
            ).share()
        )
        self._contexts = contexts^
        self._available_workers = max(parallelism_level() - 1, 0)
        self._native_callback_route = None
        for i in range(Self.width):
            try:
                var available = (
                    self._contexts[i]
                    .device()
                    .get_attribute(DeviceAttribute.PARALLELISM_LEVEL)
                )
                self._available_workers = min(
                    self._available_workers, max(available - 1, 0)
                )
            except:
                # A failed selected-context query cannot establish admission.
                self._available_workers = 0
            for j in range(i):
                if self._contexts[i] == self._contexts[j]:
                    # Copies of one stream cannot supply independent lanes.
                    self._available_workers = 0

    def unsafe_use_native_callback_route(
        mut self,
        memory: PreparedMemory,
        closure_bytes: Int,
        frame_bytes: Int,
        alignment: Int,
        install: def(var BufferLease, var BufferLease) thin -> None,
        finish_install: def(Bool) thin -> None,
        *,
        driver_bytes: Int = 0,
        install_driver: Optional[def(var BufferLease) thin -> None] = None,
        submission_accepted: Optional[def() thin -> Bool] = None,
    ) raises MemoryError:
        """Use an executable-installed route for MAX closure and frame storage.

        Unsafe: verify both layouts and the synchronous allocation sequence
        of the linked MAX API. The installer takes the two leases before
        enqueue. The finish callback receives the acceptance result and must
        settle custody of rejected or unclaimed leases according to the linked
        runtime's submission contract. It retains provenance for worker frees.
        A verified driver submission allocation can use an additional lease.
        Its installer runs before the callback installer and retains provenance
        until the native driver releases the allocation, possibly at context
        destruction.

        When an executable route reports native rejection without constructing
        a Mojo Error, it must supply `submission_accepted`. It returns true
        only if the native driver took the job. Effect checks it before
        invoking `finish_install` or counting accepted work.
        """
        if self.is_busy():
            raise MemoryError(MemoryError.Busy)
        if (
            closure_bytes <= 0
            or frame_bytes <= 0
            or driver_bytes < 0
            or Bool(install_driver) != (driver_bytes != 0)
            or not self._gate._shares_allocation(memory)
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        self._native_callback_route = _NativeCallbackRoute(
            memory.try_clone(),
            closure_bytes,
            frame_bytes,
            alignment,
            install,
            finish_install,
            driver_bytes,
            install_driver,
            submission_accepted,
        )

    def __init__(
        out self,
        *,
        var unsafe_contexts: Array[DeviceContext.CPU, Self.width],
        var unsafe_control: SharedSlot[_MAXProviderControl[Self.width]],
        available_workers: Int,
        var unsafe_native_route: Optional[_NativeCallbackRoute],
    ):
        """Unsafe: contexts/control must retain one verified provider selection.
        """
        self._contexts = unsafe_contexts^
        self._gate = unsafe_control^
        self._available_workers = available_workers
        self._native_callback_route = unsafe_native_route^

    def try_clone(self) raises MemoryError -> Self:
        """Retain this selected service, sharing its admission and close state.
        """
        var route: Optional[_NativeCallbackRoute] = None
        if case .some(ref source) = self._native_callback_route:
            route = _NativeCallbackRoute(
                source.memory.try_clone(),
                source.closure_bytes,
                source.frame_bytes,
                source.alignment,
                source.install,
                source.finish_install,
                source.driver_bytes,
                source.install_driver,
                source.submission_accepted,
            )
        var control = self._gate.try_clone()
        return Self(
            unsafe_contexts=self._contexts.copy(),
            unsafe_control=control^,
            available_workers=self._available_workers,
            unsafe_native_route=route^,
        )

    def close(mut self):
        self._gate._unsafe_mut_pointer()[].closed.store(1)

    def is_closed(self) -> Bool:
        return self._gate._unsafe_mut_pointer()[].closed.load() != 0

    def is_busy(self) -> Bool:
        # SAFETY: the shared owner retains an Atomic; all access is atomic.
        for i in range(Self.width):
            if self._gate._unsafe_mut_pointer()[].lanes[i].load() != 0:
                return True
        return False

    def has_capacity(self, selected: Int = Self.width) -> Bool:
        """Check configured lanes allowing a caller slot; not a pool reservation.
        """
        var available = 0
        for i in range(Self.width):
            available += Int(
                self._gate._unsafe_mut_pointer()[].lanes[i].load() == 0
            )
        return (
            selected > 0
            and selected <= Self.width
            and selected <= self._available_workers
            and selected <= available
        )

    def synchronize(self) raises CPUSynchronizationFailure:
        """Wait for selected MAX streams; domain outcomes stay in their slots.
        """
        for i in range(Self.width):
            try:
                self._contexts[i].synchronize()
            except:
                raise CPUSynchronizationFailure(i)

    def submitted(self) -> Int:
        return Int(self._gate._unsafe_mut_pointer()[].submitted.load())


trait HasMAXCPUProvider(Movable):
    comptime cpu_width: Int

    def cpu_provider(ref self) -> ref[self] MAXCPUProvider[Self.cpu_width]:
        ...


@fieldwise_init
struct _MAXAdmission[J: ParallelJob, E: Movable & Deinitable, count: Int](
    Movable
):
    var jobs: SlotLease[Array[Self.J, Self.count]]
    var batch: SlotLease[_Batch[Self.J]]
    var provider_cleanup: Reservation[CleanupRecord[Self.E]]
    var synchronization_cleanup: Reservation[CleanupRecord[Self.E]]

    def unpack(
        deinit self,
    ) -> Tuple[
        SlotLease[Array[Self.J, Self.count]],
        SlotLease[_Batch[Self.J]],
        Reservation[CleanupRecord[Self.E]],
        Reservation[CleanupRecord[Self.E]],
    ]:
        return (
            self.jobs^,
            self.batch^,
            self.provider_cleanup^,
            self.synchronization_cleanup^,
        )


def empty_cleanup[
    J: ParallelJob, E: Movable & Deinitable, count: Int
](
    mut jobs: SlotLease[Array[J, count]], report: ParallelReport
) -> CleanupCustody[E]:
    """Explicit zero-demand cleanup role for jobs without cleanup failures."""
    return CleanupCustody[E]()


struct MAXParallelOperation[
    J: ParallelJob,
    Value: Movable & Deinitable,
    P: ErrorDomain & Deinitable,
    count: Int,
    width: Int,
    finish: def(var SlotLease[Array[J, count]], ParallelReport) thin -> Outcome[
        Value, P.E
    ],
    cleanup: def(
        mut SlotLease[Array[J, count]], ParallelReport
    ) thin -> CleanupCustody[P.E],
    store_policy: Bool = True,
](UnsafeAuditedCapture, _BlockingJoinableOperation):
    """Admitted MAX callbacks retaining unclassified reasons through settlement.
    """

    comptime A = Self.Value
    comptime E = FailureReason[Self.P.E]
    comptime PolicyStorage = Self.P if Self.store_policy else NoneType
    var _admission: Optional[_MAXAdmission[Self.J, Self.P.E, Self.count]]
    var _contexts: Optional[Array[DeviceContext.CPU, Self.width]]
    var _gate: Optional[SharedSlot[_MAXProviderControl[Self.width]]]
    var _claimed: Int
    var _lanes: Array[Int, Self.width]
    var _accepted: Int
    # Callback-data settlement; native frame retirement remains MAX-owned.
    var _joined: Bool
    var _synchronization_failed: Bool
    var _done: Bool
    var _status: TaskStatus
    var _policy: Self.PolicyStorage
    var _initial: Optional[Outcome[Self.A, Self.E]]
    var _race: Bool
    var _selected: Int
    var _started: Bool
    var _requested_interrupt: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: only internal batch pointers/context handles are opaque here;
        # retained admitted owners outlive callbacks and typed custody transfer.
        # Actual application jobs, policy, output and errors remain recursive.
        require_owned_capture[Self.J]()
        require_owned_capture[Self.PolicyStorage]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.P.E]()

    def __init__(
        out self,
        var policy: Self.P,
        race: Bool = False,
        selected_width: Optional[PositiveWidth] = None,
    ) where Self.store_policy and conforms_to(Self.P, FailurePolicy):
        self = Self(
            policy_storage=policy^, race=race, selected_width=selected_width
        )

    def __init__(
        out self,
        *,
        var policy_storage: Self.PolicyStorage,
        race: Bool,
        selected_width: Optional[PositiveWidth],
    ):
        comptime if Self.store_policy:
            comptime assert conforms_to(
                Self.P, FailurePolicy
            ), "stored classification requires a FailurePolicy"
        comptime assert (
            Self.count >= 0 and Self.width > 0
        ), "invalid parallel layout"
        comptime assert (
            Self.count <= Int.max - Self.width
        ), "parallel index overflow"
        self._admission = None
        self._contexts = None
        self._gate = None
        self._claimed = 0
        self._lanes = Array[Int, Self.width](fill=-1)
        self._accepted = 0
        self._joined = False
        self._synchronization_failed = False
        self._done = False
        self._status = .success
        self._policy = policy_storage^
        self._initial = None
        self._race = race
        self._started = False
        self._requested_interrupt = False
        self._selected = Self.width
        if case .some(selected) = selected_width:
            self._selected = selected.value()
        if self._selected <= Self.width:
            self._selected = min(self._selected, Self.count)

    def _release_gate(mut self):
        if self._claimed != 0:
            if case .some(ref gate) = self._gate:
                # SAFETY: shared ownership retains an exclusively atomic cell.
                for i in range(self._claimed):
                    gate._unsafe_mut_pointer()[].lanes[self._lanes[i]].store(0)
            self._claimed = 0

    def _settle_callbacks(mut self):
        if self._joined:
            return
        if case .some(ref admitted) = self._admission:
            # The completion chain joins the callback's final Effect-data access.
            # Native closure/frame reclamation remains owned by MAX's runtime.
            admitted.batch.value().completion.wait()
        if case .some(ref contexts) = self._contexts:
            for i in range(self._accepted):
                try:
                    contexts[self._lanes[i]].synchronize()
                except:
                    self._synchronization_failed = True
        if case .some(ref admitted) = self._admission:
            ref finished = admitted.batch.value().finished
            # The callback barrier has joined all application data accesses.
            # Missing application completion is now a typed terminal failure.
            if (
                finished.load() < Int64(self._accepted)
                and self._status == TaskStatus.success
            ):
                self._status = .worker_lost
        self._joined = True

    def _wait_for_completion(mut self):
        self._settle_callbacks()

    def __deinit__(deinit self):
        if not self._joined and self._accepted != 0:
            if case .some(ref admitted) = self._admission:
                admitted.batch.value().cancellation.flag.store(1)
            self._settle_callbacks()
        self._release_gate()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def request_interrupt(mut self):
        self._requested_interrupt = True
        if case .some(ref admitted) = self._admission:
            admitted.batch.value().cancellation.flag.store(1)

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def classify(
        self, var outcome: Outcome[Self.A, Self.E]
    ) -> Outcome[Self.A, Self.P.E] where Self.store_policy and conforms_to(
        Self.P, FailurePolicy
    ):
        """Classify once at an explicit low-level consumer boundary."""
        try:
            return Outcome[Self.A, Self.P.E].success(outcome^.take())
        except reason:
            return Outcome[Self.A, Self.P.E].failure(
                classify[Self.P](reason^, self._policy)
            )

    def _base_reason(self, lost: Bool, interrupted: Bool) -> Self.E:
        if lost:
            return self.driver_lost()
        if self._status != TaskStatus.success:
            return Self.E.provider_failed(ProviderFailure(1, self._status.code))
        if interrupted:
            return Self.E.interrupted()
        return Self.E.provider_failed(
            ProviderFailure(1, TaskStatus.synchronization_failed.code)
        )

    def _primary(
        self, lost: Bool, interrupted: Bool
    ) -> PrimaryOutcome[Self.P.E]:
        if lost:
            return PrimaryOutcome[Self.P.E].defected(
                Defect.library(LibraryDefect.RunDriverDropped)
            )
        if self._status != TaskStatus.success:
            return PrimaryOutcome[Self.P.E].provider_failed(
                ProviderFailure(1, self._status.code)
            )
        if interrupted:
            return PrimaryOutcome[Self.P.E].interrupted()
        return PrimaryOutcome[Self.P.E].provider_failed(
            ProviderFailure(1, TaskStatus.synchronization_failed.code)
        )

    @staticmethod
    def _collect(
        var jobs: SlotLease[Array[Self.J, Self.count]],
        report: ParallelReport,
    ) -> Outcome[Self.A, Self.E]:
        var collected = Self.finish(jobs^, report)
        try:
            return Outcome[Self.A, Self.E].success(collected^.take())
        except error:
            return Outcome[Self.A, Self.E].failure(Self.E.expected(error^))

    def _terminal(
        mut self, lost: Bool, interrupted: Bool
    ) -> Outcome[Self.A, Self.E]:
        var needs_primary = (
            lost
            or interrupted
            or self._status != TaskStatus.success
            or self._synchronization_failed
        )
        var admitted = self._admission.take()
        var (jobs, batch_owner, provider_cleanup, synchronization_cleanup) = (
            admitted^.unpack()
        )
        ref batch = batch_owner.value()
        var report = ParallelReport(.success, -1, self._accepted, 0)
        if self._race:
            report.winner = Int(batch.winner.load())
            report.status = TaskStatus(Int(batch.winner_status.load()))
            report.cleanup_failures = Int(batch.failed.load())
        elif batch.failed.load() != 0:
            report.status = .job_failed
        self._done = True
        self._release_gate()
        if not needs_primary:
            if not self._race:
                return Self._collect(jobs^, report)
            var race_cleanup = Self.cleanup(jobs, report)
            var winner = Self.finish(jobs^, report)
            if race_cleanup.count() == 0:
                try:
                    return Outcome[Self.A, Self.E].success(winner^.take())
                except error:
                    return Outcome[Self.A, Self.E].failure(
                        Self.E.expected(error^)
                    )
            var primary = PrimaryOutcome[Self.P.E].succeeded()
            try:
                _ = winner^.take()
            except error:
                primary = PrimaryOutcome[Self.P.E].failed(error^)
            return Outcome[Self.A, Self.E].failure(
                Self.E.finalization_failed(
                    Finalization(
                        primary=primary^, transferred_cleanups=race_cleanup^
                    )
                )
            )
        var custody = Self.cleanup(jobs, report)
        if lost and self._status != TaskStatus.success:
            custody.append(
                ReadyCleanup(
                    provider_cleanup^,
                    CleanupFailure[Self.P.E].provider_failed(
                        ProviderFailure(1, self._status.code)
                    ),
                )
            )
        if self._synchronization_failed and (
            lost or interrupted or self._status != TaskStatus.success
        ):
            custody.append(
                ReadyCleanup(
                    synchronization_cleanup^,
                    CleanupFailure[Self.P.E].provider_failed(
                        ProviderFailure(
                            1, TaskStatus.synchronization_failed.code
                        )
                    ),
                )
            )
        if custody.count() != 0:
            return Outcome[Self.A, Self.E].failure(
                Self.E.finalization_failed(
                    Finalization(
                        primary=self._primary(lost, interrupted),
                        transferred_cleanups=custody^,
                    )
                )
            )
        return Outcome[Self.A, Self.E].failure(
            self._base_reason(lost, interrupted)
        )

    def settle_driver_loss(mut self) -> Self.E:
        """Settle accepted callbacks and retain typed cleanup before publication.
        """
        if self._done or not self._admission:
            return self.driver_lost()
        if case .some(ref admitted) = self._admission:
            admitted.batch.value().cancellation.flag.store(1)
        self._settle_callbacks()
        var outcome = self._terminal(True, False)
        try:
            _ = outcome^.take()
            return self.driver_lost()
        except reason:
            return reason^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._done:
            return None
        if self._initial:
            self._done = True
            var initial = _cancel_success(self._initial.take(), context)
            if self._requested_interrupt:
                try:
                    _ = initial^.take()
                    return Outcome[Self.A, Self.E].failure(self.cancelled())
                except reason:
                    return Outcome[Self.A, Self.E].failure(reason^)
            return initial^
        guard case .some(ref admitted) = self._admission else:
            return None
        var interrupted = self._requested_interrupt or context.interrupted()
        if interrupted:
            admitted.batch.value().cancellation.flag.store(1)
        if not self._joined and admitted.batch.value().finished.load() < Int64(
            self._accepted
        ):
            return None
        self._settle_callbacks()
        return self._terminal(False, interrupted)

    def start(
        mut self,
        mut provider: MAXCPUProvider[Self.width],
        var jobs: SlotLease[Array[Self.J, Self.count]],
        memory: PreparedMemory,
    ) raises MemoryError:
        if not memory._shares_header_allocation(jobs._unsafe_header):
            raise MemoryError(MemoryError.InvalidLayout)
        var storage = self._prepare_start(provider, memory)
        if not self._initial:
            self._start_admitted(provider, jobs^, storage^)

    def _prepare_start(
        mut self,
        provider: MAXCPUProvider[Self.width],
        memory: PreparedMemory,
        *,
        queued: Bool = False,
    ) raises MemoryError -> Optional[
        _MAXStartStorage[Self.J, Self.P.E, Self.width]
    ]:
        Self.audit_capture()
        if self._started:
            raise MemoryError(MemoryError.InvalidLayout)
        if self._selected == 0:
            self._started = True
            return None
        if (
            provider.is_closed()
            or (not queued and not provider.has_capacity(self._selected))
            or self._selected > Self.width
            or self._selected > provider._available_workers
        ):
            self._started = True
            var status = (
                TaskStatus.closed if provider.is_closed() else TaskStatus.rejected
            )
            self._initial = Outcome[Self.A, Self.E].failure(
                Self.E.provider_failed(ProviderFailure(1, status.code))
            )
            return None
        if not provider._gate._shares_allocation(memory):
            raise MemoryError(MemoryError.InvalidLayout)
        self._started = True
        var native_storage = Array[
            Optional[_NativeCallbackStorage], Self.width
        ](
            fill_with=lambda (index: Int) -> Optional[
                _NativeCallbackStorage
            ]: None
        )
        if case .some(ref route) = provider._native_callback_route:
            # Reserve every prospective submission before invoking the
            # first installer or letting any MAX callback enter.
            var prospective = self._selected
            var budget = provider._gate._unsafe_mut_pointer()[].budget.load()
            if not queued and budget >= 0:
                prospective = min(prospective, Int(budget))
            for i in range(prospective):
                native_storage[i] = route.reserve()
        var completion = CPUCallbackCompletion()
        var reserved = memory.reserve[_Batch[Self.J]]()
        var provider_cleanup = memory.reserve[CleanupRecord[Self.P.E]]()
        var synchronization_cleanup = memory.reserve[CleanupRecord[Self.P.E]]()
        self._gate = provider._gate.try_clone()
        self._contexts = provider._contexts.copy()
        if queued:
            return _MAXStartStorage(
                reserved^,
                provider_cleanup^,
                synchronization_cleanup^,
                completion^,
                native_storage^,
            )
        if not self._try_claim_queued_lanes():
            if not self._initial:
                self._initial = Outcome[Self.A, Self.E].failure(
                    Self.E.provider_failed(
                        ProviderFailure(1, TaskStatus.rejected.code)
                    )
                )
            return None
        return _MAXStartStorage(
            reserved^,
            provider_cleanup^,
            synchronization_cleanup^,
            completion^,
            native_storage^,
        )

    def _prepare_queued_start(
        mut self,
        provider: MAXCPUProvider[Self.width],
        memory: PreparedMemory,
    ) raises MemoryError -> Optional[
        _MAXStartStorage[Self.J, Self.P.E, Self.width]
    ]:
        """Reserve complete submission custody without consuming execution lanes.
        """
        return self._prepare_start(provider, memory, queued=True)

    def _try_claim_queued_lanes(mut self) -> Bool:
        """A busy lane leaves prepared custody intact for a later native poll.
        """
        if self._claimed == self._selected:
            return True
        guard case .some(ref gate) = self._gate else:
            return False
        if gate._unsafe_mut_pointer()[].closed.load() != 0:
            self._initial = Outcome[Self.A, Self.E].failure(
                Self.E.provider_failed(
                    ProviderFailure(1, TaskStatus.closed.code)
                )
            )
            return False
        for lane in range(Self.width):
            if self._claimed == self._selected:
                break
            var expected = Int64(0)
            if (
                gate._unsafe_mut_pointer()[]
                .lanes[lane]
                .compare_exchange(expected, 1)
            ):
                self._lanes[self._claimed] = lane
                self._claimed += 1
        if self._claimed != self._selected:
            self._release_gate()
            return False
        return True

    def _start_admitted(
        mut self,
        mut provider: MAXCPUProvider[Self.width],
        var jobs: SlotLease[Array[Self.J, Self.count]],
        var storage: Optional[_MAXStartStorage[Self.J, Self.P.E, Self.width]],
        var inherited: Optional[_InheritedCancellation] = None,
    ):
        if (
            not self._gate
            or self._gate.value()._unsafe_mut_pointer()
            != provider._gate._unsafe_mut_pointer()
        ):
            if self._selected != 0:
                self._initial = Outcome[Self.A, Self.E].failure(
                    Self.E.provider_failed(
                        ProviderFailure(1, TaskStatus.rejected.code)
                    )
                )
                return
        self._start_queued_admitted(jobs^, storage^, inherited^)

    def _start_queued_admitted(
        mut self,
        var jobs: SlotLease[Array[Self.J, Self.count]],
        var storage: Optional[_MAXStartStorage[Self.J, Self.P.E, Self.width]],
        var inherited: Optional[_InheritedCancellation] = None,
    ):
        if not storage:
            if self._race:
                self._initial = Outcome[Self.A, Self.E].failure(
                    Self.E.provider_failed(
                        ProviderFailure(1, TaskStatus.rejected.code)
                    )
                )
            else:
                self._initial = Self._collect(
                    jobs^, ParallelReport(.success, -1, 0, 0)
                )
            return
        var admitted = storage.take()
        var (
            reserved,
            provider_cleanup,
            synchronization_cleanup,
            completion,
            native_storage,
        ) = (
            admitted^.unpack()
        )
        # SAFETY: typed job and batch owners remain admitted through the callback barrier.
        var pointer = Pointer[Self.J, MutUnsafeUntrackedOrigin](
            unsafe_from_address=jobs.address()
        )
        var batch_owner = reserved^.initialize(
            _Batch[Self.J](
                pointer,
                Self.count,
                Atomic(Int64(0)),
                _JobCancellation(Atomic(Int64(0)), inherited^),
                Atomic(Int64(0)),
                Atomic(Int64(-1)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                self._race,
                completion^,
            )
        )
        var batch = Pointer[_Batch[Self.J], MutUnsafeUntrackedOrigin](
            unsafe_from_address=batch_owner.address()
        )
        self._admission = _MAXAdmission(
            jobs^, batch_owner^, provider_cleanup^, synchronization_cleanup^
        )
        if self._race and Self.count == 0:
            self._status = .rejected
            batch[].completion.finish_submissions()
            return
        guard case .some(ref gate) = self._gate else:
            self._status = .rejected
            batch[].completion.finish_submissions()
            return
        if gate._unsafe_mut_pointer()[].closed.load() != 0:
            self._status = .closed
            batch[].completion.finish_submissions()
            return
        if self._claimed != self._selected:
            self._status = .rejected
            batch[].completion.finish_submissions()
            return
        for i in range(self._selected):
            if not gate._unsafe_mut_pointer()[].take_submission():
                self._status = .rejected
                batch[].cancellation.flag.store(1)
                break

            def run() {var batch}:
                _run_job_batch(batch)

            var finish_install: Optional[def(Bool) thin -> None] = None
            var submission_accepted: Optional[def() thin -> Bool] = None
            if native_storage[i]:
                var callback = native_storage[i].take()
                var finish, status = callback^.transfer()
                finish_install = finish
                submission_accepted = status
            batch[].completion.add_callback()
            var accepted = True
            try:
                self._contexts.value()[self._lanes[i]].enqueue_cpu_function(run)
            except:
                accepted = False
            if accepted:
                if case .some(check) = submission_accepted:
                    accepted = check()
            if case .some(finish) = finish_install:
                finish(accepted)
            if not accepted:
                batch[].completion.complete_callback()
                gate._unsafe_mut_pointer()[].restore_submission()
                self._status = .rejected
                batch[].cancellation.flag.store(1)
                break
            self._accepted += 1
            _ = gate._unsafe_mut_pointer()[].submitted.fetch_add(1)
        batch[].completion.finish_submissions()


struct _Factory[
    C: Movable & Deinitable,
    J: ParallelJob,
    Value: Movable & Deinitable,
    P: FailurePolicy & Deinitable,
    R: HasMemory,
    width: Int,
    select_provider: def(ref env: R) thin -> ref [env]MAXCPUProvider[width],
    count: Int,
    make_jobs: def(C, mut R) thin -> Outcome[SlotLease[Array[J, count]], P.E],
    finish: def(var SlotLease[Array[J, count]], ParallelReport) thin -> Outcome[
        Value, P.E
    ],
    cleanup: def(
        mut SlotLease[Array[J, count]], ParallelReport
    ) thin -> CleanupCustody[P.E],
    race: Bool,
]:
    comptime Op = MAXParallelOperation[
        Self.J,
        Self.Value,
        Self.P,
        Self.count,
        Self.width,
        Self.finish,
        Self.cleanup,
        False,
    ]

    @staticmethod
    def apply(
        capture: _ParallelCapture[Self.C, Self.P],
        mut env: Self.R,
        context: RunContext,
    ) -> Self.Op:
        var inherited: Optional[_InheritedCancellation] = None
        if context.mask_depth == 0 and Self.count > 0:
            try:
                inherited = context._retain_inherited_cancellation()
            except error:
                var refused = Self.Op(
                    policy_storage=None,
                    race=Self.race,
                    selected_width=capture.selected_width,
                )
                refused._initial = Outcome[Self.Value, Self.Op.E].failure(
                    Self.Op.E.refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
                return refused^
        return Self.apply_input(
            capture.input, env, capture.selected_width, inherited^
        )

    @staticmethod
    def apply_input(
        input: Self.C,
        mut env: Self.R,
        selected_width: Optional[PositiveWidth],
        var inherited: Optional[_InheritedCancellation] = None,
    ) -> Self.Op:
        # The enclosing Effect runner classifies the unmodified reason using
        # its own policy after this operation has settled.
        var operation = Self.Op(
            policy_storage=None, race=Self.race, selected_width=selected_width
        )
        var storage: Optional[_MAXStartStorage[Self.J, Self.P.E, Self.width]]
        try:
            storage = operation._prepare_start(
                Self.select_provider(env), env.memory()
            )
        except error:
            operation._initial = Outcome[Self.Value, Self.Op.E].failure(
                Self.Op.E.refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
            return operation^
        if operation._initial:
            return operation^
        var prepared = Self.make_jobs(input, env)
        var jobs: SlotLease[Array[Self.J, Self.count]]
        try:
            jobs = prepared^.take()
        except error:
            operation._initial = Outcome[Self.Value, Self.Op.E].failure(
                Self.Op.E.expected(error^)
            )
            return operation^
        ref memory = env.memory()
        if (
            storage
            and not memory._shares_header_allocation(
                storage.value().batch._unsafe_header
            )
        ) or not memory._shares_header_allocation(jobs._unsafe_header):
            operation._initial = Outcome[Self.Value, Self.Op.E].failure(
                Self.Op.E.refused(Refusal(0, 0, 0, MemoryError.InvalidLayout))
            )
            return operation^
        operation._start_admitted(
            Self.select_provider(env), jobs^, storage^, inherited^
        )
        return operation^


def _provider_pending_effect[
    C: Movable & Deinitable,
    J: ParallelJob,
    A: Movable & Deinitable,
    P: FailurePolicy & Deinitable,
    R: HasMemory,
    width: Int,
    select_provider: def(ref env: R) thin -> ref [env]MAXCPUProvider[width],
    count: Int,
    make_jobs: def(C, mut R) thin -> Outcome[SlotLease[Array[J, count]], P.E],
    finish: def(var SlotLease[Array[J, count]], ParallelReport) thin -> Outcome[
        A, P.E
    ],
    cleanup: def(
        mut SlotLease[Array[J, count]], ParallelReport
    ) thin -> CleanupCustody[P.E],
    on_memory: def(MemoryError) thin -> P.E,
    race: Bool = False,
](
    var input: C,
    var policy: P,
    mut construction: PreparedMemory,
    selected_width: Optional[PositiveWidth],
) -> Effect[A, P.E, R]:
    comptime assert count >= 0, "job count must be nonnegative"
    comptime assert width > 0, "parallel width must be positive"
    comptime Adapter = _Factory[
        C,
        J,
        A,
        P,
        R,
        width,
        select_provider,
        count,
        make_jobs,
        finish,
        cleanup,
        race,
    ]
    require_owned_capture[_ParallelCapture[C, P]]()
    require_owned_capture[Adapter.Op]()
    return Effect[A, P.E, R]._unsafe_pending_reason_context[
        _ParallelCapture[C, P], Adapter.Op, Adapter.apply, on_memory
    ](_ParallelCapture[C, P](input^, selected_width), construction)


def _cpu_provider[
    R: HasMAXCPUProvider
](ref env: R) -> ref[env] MAXCPUProvider[R.cpu_width]:
    return env.cpu_provider()


def parallel_pending_effect[
    C: Movable & Deinitable,
    J: ParallelJob,
    A: Movable & Deinitable,
    P: FailurePolicy & Deinitable,
    R: HasMemory & HasMAXCPUProvider,
    count: Int,
    make_jobs: def(C, mut R) thin -> Outcome[SlotLease[Array[J, count]], P.E],
    finish: def(var SlotLease[Array[J, count]], ParallelReport) thin -> Outcome[
        A, P.E
    ],
    cleanup: def(
        mut SlotLease[Array[J, count]], ParallelReport
    ) thin -> CleanupCustody[P.E],
    on_memory: def(MemoryError) thin -> P.E,
    race: Bool = False,
](
    var input: C,
    var policy: P,
    mut construction: PreparedMemory,
    *,
    selected_width: Optional[PositiveWidth] = None,
) -> Effect[A, P.E, R]:
    """Cold CPU work with independent lanes and typed settlement.

    R supplies CPU contexts and job storage. Batch, cleanup and any configured
    native callback storage are reserved before the job factory.
    """
    return _provider_pending_effect[
        C,
        J,
        A,
        P,
        R,
        R.cpu_width,
        _cpu_provider[R],
        count,
        make_jobs,
        finish,
        cleanup,
        on_memory,
        race,
    ](input^, policy^, construction, selected_width)


def race_pending_effect[
    C: Movable & Deinitable,
    J: ParallelJob,
    A: Movable & Deinitable,
    P: FailurePolicy & Deinitable,
    R: HasMemory & HasMAXCPUProvider,
    count: Int,
    make_jobs: def(C, mut R) thin -> Outcome[SlotLease[Array[J, count]], P.E],
    finish: def(var SlotLease[Array[J, count]], ParallelReport) thin -> Outcome[
        A, P.E
    ],
    cleanup: def(
        mut SlotLease[Array[J, count]], ParallelReport
    ) thin -> CleanupCustody[P.E],
    on_memory: def(MemoryError) thin -> P.E,
](
    var input: C,
    var policy: P,
    mut construction: PreparedMemory,
    *,
    selected_width: Optional[PositiveWidth] = None,
) -> Effect[A, P.E, R]:
    """First terminal winner, including failure; settle losers before delivery.

    finish receives winner index/status plus losing failure count and the
    owned typed job outputs, so it can preserve actual cleanup error payloads.
    """
    comptime assert count > 0, "race requires at least one contender"
    return parallel_pending_effect[
        C, J, A, P, R, count, make_jobs, finish, cleanup, on_memory, True
    ](input^, policy^, construction, selected_width=selected_width)


struct MAXScopedFiber[Op: PendingOperation, origin: MutOrigin](Movable):
    """Origin-tied control for an admitted pending child; observation follows join.
    """

    var _operation: Pointer[Self.Op, Self.origin]
    var _context: RunContext
    var _outcome: Optional[Outcome[Self.Op.A, Self.Op.E]]

    def __init__(out self, operation: Pointer[Self.Op, Self.origin]):
        self._operation = operation
        self._context = RunContext()
        self._outcome = None

    def poll(mut self) -> Bool:
        if not self._outcome:
            self._outcome = _poll_operation(self._operation[], self._context)
        return Bool(self._outcome)

    def request_interrupt(mut self):
        if not self._outcome and not self._context.cancellation_requested:
            self._context.request_cancel()
            self._operation[].request_interrupt()

    def join(mut self):
        if self.poll():
            return
        # A reused MAX CPU runtime may require the waiting main thread to
        # donate execution. This lexical join is blocking; enter MAX's await
        # path after poll has propagated interruption to the accepted batch.
        comptime if conforms_to(Self.Op, _BlockingJoinableOperation):
            self._operation[]._wait_for_completion()
        if self.poll():
            return
        var task = create_raising_task(_join_scoped_fiber(self))
        try:
            _ = task^.wait()
        except:
            self.request_interrupt()
            if not self._outcome:
                self._outcome = self._operation[].settle_driver_loss_outcome()

    def interrupt(mut self):
        self.request_interrupt()
        self.join()


__async def _join_scoped_fiber[
    Op: PendingOperation, origin: MutOrigin
](mut fiber: MAXScopedFiber[Op, origin],) raises:
    # join consumes this native task before releasing its lexical borrow.
    # A pending poll yields through the existing native runtime.
    while not fiber.poll():
        _suspend_async(_schedule_resume)


def fork_scoped[
    J: ParallelJob,
    A: Movable & Deinitable,
    P: FailurePolicy & Deinitable,
    finish: def(var SlotLease[Array[J, 1]], ParallelReport) thin -> Outcome[
        A, P.E
    ],
    cleanup: def(
        mut SlotLease[Array[J, 1]], ParallelReport
    ) thin -> CleanupCustody[P.E],
    F: def(
        mut MAXScopedFiber[
            MAXParallelOperation[J, A, P, 1, 1, finish, cleanup], _
        ]
    ) -> None,
](
    mut provider: MAXCPUProvider[1],
    var job: SlotLease[Array[J, 1]],
    memory: PreparedMemory,
    var policy: P,
    var body: F,
) -> Outcome[A, P.E]:
    """Start one MAX child and lend lexical control; return only after settlement.

    Admit the stable operation before submitting. Body cannot raise or return
    the borrowed fiber. If it does not join, request interruption and join.
    """
    comptime Op = MAXParallelOperation[J, A, P, 1, 1, finish, cleanup]
    try:
        var reserved = memory.reserve[Op]()
        var operation = reserved^.initialize(Op(policy^))
        try:
            operation.value().start(provider, job^, memory)
        except error:
            return Outcome[A, P.E].failure(
                operation.value()._policy.refusal(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        var accepted = operation.value()._accepted != 0
        var fiber = MAXScopedFiber(Pointer(to=operation.value()))
        if not accepted:
            fiber.join()
        else:
            body(fiber)
            if not fiber._outcome:
                fiber.interrupt()
        return operation.value().classify(fiber._outcome.take())
    except error:
        return Outcome[A, P.E].failure(
            policy.refusal(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


trait HasMAXTaskProvider(Movable):
    """Distinct R witness for task work; no implicit CPU-role substitution."""

    comptime task_width: Int

    def task_provider(ref self) -> ref[self] MAXCPUProvider[Self.task_width]:
        ...


trait HasMAXBlockingProvider(Movable):
    """Distinct R witness for blocking work selected by the application."""

    comptime blocking_width: Int

    def blocking_provider(
        ref self,
    ) -> ref[self] MAXCPUProvider[Self.blocking_width]:
        ...


def _task_provider[
    R: HasMAXTaskProvider
](ref env: R) -> ref[env] MAXCPUProvider[R.task_width]:
    return env.task_provider()


def _blocking_provider[
    R: HasMAXBlockingProvider
](ref env: R,) -> ref[env] MAXCPUProvider[R.blocking_width]:
    return env.blocking_provider()


def fork_task[
    C: Movable & Deinitable,
    J: ParallelJob,
    A: Movable & Deinitable,
    P: FailurePolicy & Deinitable,
    R: HasMemory & HasMAXTaskProvider,
    make_job: def(C, mut R) thin -> Outcome[SlotLease[Array[J, 1]], P.E],
    finish: def(var SlotLease[Array[J, 1]], ParallelReport) thin -> Outcome[
        A, P.E
    ],
    cleanup: def(
        mut SlotLease[Array[J, 1]], ParallelReport
    ) thin -> CleanupCustody[P.E],
](
    input: C, mut env: R, mut scope: ScopeOwner[P.E], mut context: RunContext
) raises FailureReason[P.E] -> ScopedFiber[
    MAXParallelOperation[J, A, P, 1, R.task_width, finish, cleanup, False],
    origin_of(scope),
]:
    """Schedule a single child on R's task provider and hold it in the scope."""
    comptime Adapter = _Factory[
        C,
        J,
        A,
        P,
        R,
        R.task_width,
        _task_provider[R],
        1,
        make_job,
        finish,
        cleanup,
        False,
    ]
    var memory: PreparedMemory
    try:
        memory = env.memory().try_clone()
    except error:
        raise FailureReason[P.E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )

    def start(
        mut child: RunContext,
    ) raises FailureReason[P.E] {input, mut env} -> Adapter.Op:
        var inherited: _InheritedCancellation
        try:
            inherited = child._retain_inherited_cancellation()
        except error:
            raise FailureReason[P.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var operation = Adapter.apply_input(input, env, None, inherited^)
        if operation._accepted == 0:
            # A width-one launch with no acceptance can settle immediately.
            var rejection = RunContext()
            var observed = _poll_operation(operation, rejection)
            if observed:
                _ = observed.take().take()
            raise FailureReason[P.E].provider_failed(
                ProviderFailure(1, TaskStatus.rejected.code)
            )
        return operation^

    return scope._fork_with_context(memory, context, start)


struct _EffectRaceWitness(Movable, UnsafeAuditedCapture):
    var selected: Atomic[Int64]
    var left_lost: Atomic[Int64]
    var right_lost: Atomic[Int64]
    var left_protected: Atomic[Int64]
    var right_protected: Atomic[Int64]

    def __init__(out self):
        self.selected = Atomic(Int64(-1))
        self.left_lost = Atomic(Int64(0))
        self.right_lost = Atomic(Int64(0))
        self.left_protected = Atomic(Int64(0))
        self.right_protected = Atomic(Int64(0))

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def mark(mut self, index: Int):
        var expected = Int64(-1)
        _ = self.selected.compare_exchange(expected, Int64(index))

    def mark_lost(mut self, index: Int):
        if index == 0:
            self.left_lost.store(1)
        else:
            self.right_lost.store(1)

    def protect(mut self, index: Int):
        if index == 0:
            self.left_protected.store(1)
        else:
            self.right_protected.store(1)


struct _EffectExecutionContext(Movable, UnsafeAuditedCapture):
    """Owned execution capabilities, independent of a driver's poll borrows."""

    var work: Optional[PreparedMemory]
    var cleanup: Optional[PreparedMemory]
    var trace: TraceContext
    var roots: Optional[PreparedCancellationBank]
    var children: Optional[PreparedCancellationBank]
    var cancellation: Optional[Cancellation]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[TraceContext]()
        require_owned_capture[PreparedCancellationBank]()
        require_owned_capture[Cancellation]()

    def __init__(out self, context: RunContext) raises MemoryError:
        self.work = None
        self.cleanup = None
        self.trace = context.trace.try_clone()
        self.roots = None
        self.children = None
        self.cancellation = None
        if case .some(ref selected) = context._work_frames:
            self.work = selected.try_clone()
        if case .some(ref selected) = context._cleanup_frames:
            self.cleanup = selected.try_clone()
        if case .some(ref bank) = context._root_cancellations:
            self.roots = bank.try_clone()
        if case .some(ref bank) = context._child_cancellations:
            self.children = bank.try_clone()
        if case .some(ref token) = context._cancellation:
            self.cancellation = token.try_clone()

    def into_context(deinit self) -> RunContext:
        # Rebuild driver-local state. Wake waiters, forwarding registrations and
        # the temporary step-frame pointer belong to the preparing driver.
        var context = RunContext()
        context._work_frames = self.work^
        context._cleanup_frames = self.cleanup^
        context.trace = self.trace^
        context._root_cancellations = self.roots^
        context._child_cancellations = self.children^
        context._cancellation = self.cancellation^
        return context^


@fieldwise_init
struct _EffectForkResult[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable, UnsafeAuditedCapture):
    comptime Task = RaisingTask[NoneType, MutUnsafeUntrackedOrigin._mlir_origin]
    var recipe: Effect[Self.A, Self.E, Self.R]
    var environment: Self.R
    var state: Optional[_GraphState[Self.A, Self.E, Self.R]]
    var outcome: Optional[Exit[Self.A, Self.E]]
    var task: Optional[Self.Task]
    var launched: Atomic[Int64]
    var completed: Atomic[Int64]
    var cancellation: Atomic[Int64]
    var inherited: Optional[_InheritedCancellation]
    var execution: Optional[_EffectExecutionContext]
    var race_witness: Optional[SharedSlot[_EffectRaceWitness]]
    var race_index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Native task borrows only this stable owned record. All application
        # data is recursively checked; destructor waits before retiring it.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[_EffectExecutionContext]()

    def join_task(mut self):
        if self.task:
            var task = self.task.take()
            try:
                _ = task^.wait()
            except:
                if self.race_witness:
                    self.race_witness.value()._unsafe_mut_pointer()[].mark_lost(
                        self.race_index
                    )
                self.outcome = Exit[Self.A, Self.E].failure(
                    FailureReason[Self.E].defected(
                        Defect.library(LibraryDefect.NativeChildFailed)
                    )
                )
            if self.race_witness:
                self.race_witness.value()._unsafe_mut_pointer()[].mark(
                    self.race_index
                )
            self.completed.store(1)

    def launch_task(mut self):
        # The wrapper and MAX job retain this same admitted record until the
        # linear task is joined; the pointer never addresses a stack local.
        var pointer = Pointer[Self, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        self.task^.deinit_assert_empty()
        self.task = create_raising_task(_drive_effect_child(pointer))
        self.launched.store(1)

    def __deinit__(deinit self):
        self.cancellation.store(1)
        self.join_task()
        self.task^.deinit_assert_empty()
        _ = self.state^


@fieldwise_init
struct _EffectForkJob[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](ParallelJob, UnsafeAuditedCapture):
    var result: SharedSlot[_EffectForkResult[Self.A, Self.E, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_EffectForkResult[Self.A, Self.E, Self.R]]()

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        var pointer = self.result._unsafe_mut_pointer()
        if cancellation.is_requested():
            pointer[].cancellation.store(1)
        # Launch, retaining the linear task in the stable record; do not block
        # the MAX worker while the Effect waits for another queued producer.
        pointer[].launch_task()
        return .success


__async def _drive_effect_child[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    pointer: Pointer[_EffectForkResult[A, E, R], MutUnsafeUntrackedOrigin],
) raises -> NoneType:
    var context = pointer[].execution.take().into_context()
    while True:
        if pointer[].cancellation.load() != 0 or (
            pointer[].inherited and pointer[].inherited.value().requested()
        ):
            context.request_cancel()
            if case .some(ref state) = pointer[].state:
                state._request_interrupt()
        if case .some(ref state) = pointer[].state:
            var ready = state._unsafe_poll(
                pointer[].recipe, pointer[].environment, context
            )
            if ready:
                pointer[].outcome = ready.take()
                if pointer[].race_witness:
                    if context._preserve_terminal_success:
                        pointer[].race_witness.value()._unsafe_mut_pointer()[].protect(
                            pointer[].race_index
                        )
                    pointer[].race_witness.value()._unsafe_mut_pointer()[].mark(
                        pointer[].race_index
                    )
                pointer[].completed.store(1)
                return None
        _suspend_async(_schedule_resume)


def _finish_effect_job[
    J: ParallelJob, E: Movable & Deinitable
](var jobs: SlotLease[Array[J, 1]], report: ParallelReport) -> Outcome[
    NoneType, E
]:
    return Outcome[NoneType, E].success(None)


struct EffectFiberOperation[
    Value: Movable & Deinitable,
    R: HasMemory & Deinitable,
    P: ErrorDomain & Deinitable,
    width: Int,
](PendingOperation, UnsafeAuditedCapture, _BlockingJoinableOperation):
    """Own a MAX-scheduled Effect child while preserving its unclassified Exit.
    """

    comptime A = Self.Value
    comptime E = FailureReason[Self.P.E]
    comptime Job = _EffectForkJob[Self.A, Self.P.E, Self.R]
    comptime Worker = MAXParallelOperation[
        Self.Job,
        NoneType,
        Self.P,
        1,
        Self.width,
        _finish_effect_job[Self.Job, Self.P.E],
        empty_cleanup[Self.Job, Self.P.E, 1],
        False,
    ]
    var _worker: Self.Worker
    var _result: SharedSlot[_EffectForkResult[Self.A, Self.P.E, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.P.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var worker: Self.Worker,
        var result: SharedSlot[_EffectForkResult[Self.A, Self.P.E, Self.R]],
    ):
        self._worker = worker^
        self._result = result^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return self._worker.driver_lost()

    def request_interrupt(mut self):
        self._result._unsafe_mut_pointer()[].cancellation.store(1)
        self._worker.request_interrupt()

    def _wait_for_completion(mut self):
        self._worker._wait_for_completion()
        # MAX only launches the owned native child. Once that callback has
        # actually joined, another child may use its physical execution lane.
        # Retain the typed worker receipt/status until final child settlement
        # so driver loss still has its original cleanup reservation.
        self._worker._release_gate()
        self._result._unsafe_mut_pointer()[].join_task()

    def _retire_launch_lanes(mut self):
        if self._worker._joined:
            self._worker._release_gate()
            return
        if case .some(ref admitted) = self._worker._admission:
            if admitted.batch.value().finished.load() >= Int64(
                self._worker._accepted
            ):
                self._worker._settle_callbacks()
                self._worker._release_gate()

    def _with_child_cleanup(mut self, var primary: Self.E) -> Self.E:
        var custody = CleanupCustody[Self.P.E]()
        if self._result._unsafe_mut_pointer()[].outcome:
            var child = self._result._unsafe_mut_pointer()[].outcome.take()
            try:
                _ = child^.take()
            except reason:
                if primary.is_interrupted():
                    return reason^
                try:
                    _ = reason^.into_primary()
                except compound:
                    var child_primary, cleanups = compound^._take_parts()
                    _ = child_primary^
                    custody.append_custody(cleanups^)
        if custody.count() == 0:
            return primary^
        var main: PrimaryOutcome[Self.P.E]
        try:
            main = primary^.into_primary()
        except compound:
            var earlier_primary, earlier = compound^._take_parts()
            earlier.append_custody(custody^)
            return Self.E.finalization_failed(
                Finalization(
                    primary=earlier_primary^, transferred_cleanups=earlier^
                )
            )
        return Self.E.finalization_failed(
            Finalization(primary=main^, transferred_cleanups=custody^)
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        var result = self._result._unsafe_mut_pointer()
        if context.interrupted():
            self.request_interrupt()
        self._retire_launch_lanes()
        if result[].completed.load() == 0:
            if result[].launched.load() != 0:
                return None
            if case .some(ref admitted) = self._worker._admission:
                if admitted.batch.value().finished.load() < Int64(
                    self._worker._accepted
                ):
                    return None
        var ready = _poll_operation(self._worker, context)
        if not ready:
            return None
        result[].join_task()
        var completed = ready.take()
        try:
            _ = completed^.take()
        except reason:
            if result[].race_witness:
                if not reason.is_interrupted():
                    result[].race_witness.value()._unsafe_mut_pointer()[].mark_lost(
                        result[].race_index
                    )
                result[].race_witness.value()._unsafe_mut_pointer()[].mark(
                    result[].race_index
                )
            return Outcome[Self.A, Self.E].failure(
                self._with_child_cleanup(reason^)
            )
        if self._result._unsafe_mut_pointer()[].outcome:
            return self._result._unsafe_mut_pointer()[].outcome.take()
        return Outcome[Self.A, Self.E].failure(
            Self.E.defected(Defect.library(LibraryDefect.ChildResultMissing))
        )

    def settle_driver_loss(mut self) -> Self.E:
        var result = self._result._unsafe_mut_pointer()
        if result[].race_witness:
            result[].race_witness.value()._unsafe_mut_pointer()[].mark_lost(
                result[].race_index
            )
        self.request_interrupt()
        self._wait_for_completion()
        return self._with_child_cleanup(self._worker.settle_driver_loss())


@fieldwise_init
struct _EffectStartStorage[
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    P: ErrorDomain & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Physical child admission retained independently of its launch time."""

    var result: Reservation[_EffectForkResult[Self.A, Self.P.E, Self.R]]
    var jobs: Reservation[Array[_EffectForkJob[Self.A, Self.P.E, Self.R], 1]]
    var memory: PreparedMemory
    var inherited: _InheritedCancellation
    var runner_inherited: _InheritedCancellation
    var execution: _EffectExecutionContext

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.P.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[_EffectExecutionContext]()

    def unpack(
        deinit self,
    ) -> Tuple[
        Reservation[_EffectForkResult[Self.A, Self.P.E, Self.R]],
        Reservation[Array[_EffectForkJob[Self.A, Self.P.E, Self.R], 1]],
        PreparedMemory,
        _InheritedCancellation,
        _InheritedCancellation,
        _EffectExecutionContext,
    ]:
        return (
            self.result^,
            self.jobs^,
            self.memory^,
            self.inherited^,
            self.runner_inherited^,
            self.execution^,
        )


def _prepare_effect_start[
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    P: ErrorDomain & Deinitable,
](memory: PreparedMemory, mut child: RunContext) raises FailureReason[
    P.E
] -> _EffectStartStorage[A, R, P]:
    """Admit child records before constructing R or submitting native work."""
    try:
        return _prepare_effect_start_checked[A, R, P](memory, child)
    except error:
        raise FailureReason[P.E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


def _prepare_effect_start_checked[
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    P: ErrorDomain & Deinitable,
](
    memory: PreparedMemory, mut child: RunContext
) raises MemoryError -> _EffectStartStorage[A, R, P]:
    var result = memory.reserve[_EffectForkResult[A, P.E, R]]()
    var jobs = memory.reserve[Array[_EffectForkJob[A, P.E, R], 1]]()
    var retained = memory.try_clone()
    var inherited = child._retain_inherited_cancellation()
    var runner_inherited = child._retain_inherited_cancellation()
    var execution = _EffectExecutionContext(child)
    return _EffectStartStorage[A, R, P](
        result^, jobs^, retained^, inherited^, runner_inherited^, execution^
    )


def _initialize_effect_start[
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    P: ErrorDomain & Deinitable,
](
    var recipe: Effect[A, P.E, R],
    var environment: R,
    var prepared: _EffectStartStorage[A, R, P],
    var race_witness: Optional[SharedSlot[_EffectRaceWitness]] = None,
    race_index: Int = -1,
) raises FailureReason[P.E] -> Tuple[
    SharedSlot[_EffectForkResult[A, P.E, R]],
    SlotLease[Array[_EffectForkJob[A, P.E, R], 1]],
    _InheritedCancellation,
]:
    if not prepared.memory._shares_allocation(environment.memory()):
        raise FailureReason[P.E].refused(
            Refusal(0, 0, 0, MemoryError.InvalidLayout)
        )
    var result_slot, jobs_slot, memory, inherited, runner_inherited, execution = (
        prepared^.unpack()
    )
    try:
        var result = (
            result_slot
            ^.initialize(
                _EffectForkResult[A, P.E, R](
                    recipe^,
                    environment^,
                    _GraphState[A, P.E, R](memory^),
                    None,
                    None,
                    Atomic(Int64(0)),
                    Atomic(Int64(0)),
                    Atomic(Int64(0)),
                    runner_inherited^,
                    execution^,
                    race_witness^,
                    race_index,
                )
            ).share()
        )
        var writer = result.try_clone()
        var array: Array[_EffectForkJob[A, P.E, R], 1] = [
            _EffectForkJob[A, P.E, R](writer^)
        ]
        var jobs = jobs_slot^.initialize(array^)
        return result^, jobs^, inherited^
    except error:
        raise FailureReason[P.E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


def _complete_effect_start[
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    P: ErrorDomain & Deinitable,
    width: Int,
](
    var recipe: Effect[A, P.E, R],
    var child_environment: R,
    var worker: EffectFiberOperation[A, R, P, width].Worker,
    var storage: Optional[
        _MAXStartStorage[EffectFiberOperation[A, R, P, width].Job, P.E, width]
    ],
    mut provider: MAXCPUProvider[width],
    memory: PreparedMemory,
    mut child: RunContext,
    var prepared: Optional[_EffectStartStorage[A, R, P]] = None,
) raises FailureReason[P.E] -> EffectFiberOperation[A, R, P, width]:
    comptime Op = EffectFiberOperation[A, R, P, width]
    if not memory._shares_allocation(child_environment.memory()):
        raise FailureReason[P.E].refused(
            Refusal(0, 0, 0, MemoryError.InvalidLayout)
        )
    if not prepared:
        prepared = _prepare_effect_start[A, R, P](memory, child)
    var result, jobs, inherited = _initialize_effect_start[A, R, P](
        recipe^, child_environment^, prepared.take()
    )
    worker._start_admitted(provider, jobs^, storage^, inherited^)
    if worker._accepted == 0:
        var refusal_context = RunContext()
        var ready = _poll_operation(worker, refusal_context)
        _ = ready.take().take()
        raise FailureReason[P.E].provider_failed(
            ProviderFailure(1, TaskStatus.rejected.code)
        )
    return Op(worker^, result^)


def _complete_queued_effect_start[
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    P: ErrorDomain & Deinitable,
    width: Int,
](
    var recipe: Effect[A, P.E, R],
    var environment: R,
    var worker: EffectFiberOperation[A, R, P, width].Worker,
    var storage: Optional[
        _MAXStartStorage[EffectFiberOperation[A, R, P, width].Job, P.E, width]
    ],
    var prepared: _EffectStartStorage[A, R, P],
    var race_witness: Optional[SharedSlot[_EffectRaceWitness]] = None,
    race_index: Int = -1,
) raises FailureReason[P.E] -> EffectFiberOperation[A, R, P, width]:
    """Commit a queued child after lane claim, using retained provider custody.
    """
    comptime Op = EffectFiberOperation[A, R, P, width]
    if worker._claimed != worker._selected or not storage:
        raise FailureReason[P.E].provider_failed(
            ProviderFailure(1, TaskStatus.rejected.code)
        )
    var result, jobs, inherited = _initialize_effect_start[A, R, P](
        recipe^, environment^, prepared^, race_witness^, race_index
    )
    worker._start_queued_admitted(jobs^, storage^, inherited^)
    if worker._accepted == 0:
        var context = RunContext()
        var ready = _poll_operation(worker, context)
        _ = ready.take().take()
        raise FailureReason[P.E].provider_failed(
            ProviderFailure(1, TaskStatus.rejected.code)
        )
    return Op(worker^, result^)


def _prepare_and_start_effect[
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    P: ErrorDomain & Deinitable,
    width: Int,
](
    var recipe: Effect[A, P.E, R],
    var child_environment: R,
    mut provider: MAXCPUProvider[width],
    memory: PreparedMemory,
    mut child: RunContext,
) raises FailureReason[P.E] -> EffectFiberOperation[A, R, P, width]:
    comptime Op = EffectFiberOperation[A, R, P, width]
    var worker = Op.Worker(policy_storage=None, race=False, selected_width=None)
    var storage: Optional[_MAXStartStorage[Op.Job, P.E, width]]
    try:
        storage = worker._prepare_start(provider, memory)
    except error:
        raise FailureReason[P.E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )
    if worker._initial:
        var refusal_context = RunContext()
        var ready = _poll_operation(worker, refusal_context)
        _ = ready.take().take()
    return _complete_effect_start[A, R, P, width](
        recipe^, child_environment^, worker^, storage^, provider, memory, child
    )


struct _EffectErrorDomain[ErrorType: Movable & Deinitable](ErrorDomain):
    comptime E = Self.ErrorType


comptime RawEffectFiberOperation[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    width: Int,
] = EffectFiberOperation[A, R, _EffectErrorDomain[E], width]


def fork_effect_owned[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    width: Int,
](
    var recipe: Effect[A, E, R],
    var child_environment: R,
    mut provider: MAXCPUProvider[width],
    mut scope: ScopeOwner[E],
    mut context: RunContext,
) raises FailureReason[E] -> OwnedFiber[
    RawEffectFiberOperation[A, E, R, width], E
]:
    """Start a raw child in an owning scope without inventing an E policy.

    Child R is independently owned and contains the checked service handles.
    The provider borrow ends at launch; its admitted contexts/jobs stay owned
    by the existing operation until settlement. Business work stays cold until
    both scope and worker admission have succeeded.
    """
    var memory: PreparedMemory
    try:
        memory = child_environment.memory().try_clone()
    except error:
        raise FailureReason[E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )
    var recipe_owner = Optional(recipe^)
    var environment_owner = Optional(child_environment^)

    def start(
        mut child: RunContext,
    ) raises FailureReason[E] {
        mut recipe_owner, mut environment_owner, mut provider, memory
    } -> RawEffectFiberOperation[A, E, R, width]:
        return _prepare_and_start_effect[A, R, _EffectErrorDomain[E], width](
            recipe_owner.take(),
            environment_owner.take(),
            provider,
            memory,
            child,
        )

    return scope._fork_owned_with_context(memory, context, start)


def fork_effect[
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    P: FailurePolicy & Deinitable,
    width: Int,
](
    var recipe: Effect[A, P.E, R],
    var child_environment: R,
    mut provider: MAXCPUProvider[width],
    mut scope: ScopeOwner[P.E],
    mut context: RunContext,
) raises FailureReason[P.E] -> ScopedFiber[
    EffectFiberOperation[A, R, P, width], origin_of(scope)
]:
    """Fork an owned Effect/R on selected task lanes; join exposes raw Exit.

    Supply an independently owned child environment. No arbitrary R is cloned
    or shared mutably. The policy type selects E; classification stays with the
    caller's final run boundary, including child cleanup and scope loss.
    """
    comptime Op = EffectFiberOperation[A, R, P, width]
    var memory: PreparedMemory
    try:
        memory = child_environment.memory().try_clone()
    except error:
        raise FailureReason[P.E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )

    var recipe_owner = Optional(recipe^)
    var environment_owner = Optional(child_environment^)

    def start(
        mut child: RunContext,
    ) raises FailureReason[P.E] {
        mut recipe_owner, mut environment_owner, mut provider, memory
    } -> Op:
        return _prepare_and_start_effect[A, R, P, width](
            recipe_owner.take(),
            environment_owner.take(),
            provider,
            memory,
            child,
        )

    return scope._fork_with_context(memory, context, start)


@fieldwise_init
struct _EffectForkCapture[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    ChildR: HasMemory & Deinitable,
](Movable):
    var input: Self.C
    var recipe: Effect[Self.A, Self.E, Self.ChildR]


struct _ColdFork[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    ParentR: HasMemory & HasScope & HasMAXTaskProvider & Deinitable,
    ChildR: HasMemory & Deinitable,
    P: FailurePolicy & Deinitable,
    make_child: def(C, ParentR) thin -> Outcome[ChildR, P.E],
]:
    comptime Op = EffectFiberOperation[
        Self.A, Self.ChildR, Self.P, Self.ParentR.task_width
    ]
    comptime Handle = OwnedFiber[Self.Op, Self.P.E]
    comptime Capture = _EffectForkCapture[Self.C, Self.A, Self.P.E, Self.ChildR]

    @staticmethod
    def apply(
        capture: Self.Capture, mut env: Self.ParentR, mut context: RunContext
    ) -> Exit[Self.Handle, Self.P.E]:
        comptime assert (
            Self.ParentR.E == Self.P.E
        ), "scope and child error types must match"
        var memory: PreparedMemory
        try:
            memory = env.memory().try_clone()
        except error:
            return Exit[Self.Handle, Self.P.E].failure(
                FailureReason[Self.P.E].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        # These role pointers are used only by ScopeOwner's synchronous start
        # callback. No parent R/provider pointer is stored in the owned handle.
        var provider = Pointer[
            MAXCPUProvider[Self.ParentR.task_width], MutUnsafeUntrackedOrigin
        ](unsafe_from_address=Int(Pointer(to=env.task_provider())))
        var parent = Pointer[Self.ParentR, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        )

        def start(
            mut child: RunContext,
        ) raises FailureReason[Self.P.E] {
            capture, memory, provider, parent
        } -> Self.Op:
            var worker = Self.Op.Worker(
                policy_storage=None, race=False, selected_width=None
            )
            var storage: Optional[
                _MAXStartStorage[Self.Op.Job, Self.P.E, Self.ParentR.task_width]
            ]
            try:
                storage = worker._prepare_start(provider[], memory)
            except error:
                raise FailureReason[Self.P.E].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            if worker._initial:
                var rejected_context = RunContext()
                var rejected = _poll_operation(worker, rejected_context)
                _ = rejected.take().take()
            var child_env: Self.ChildR
            var made = Self.make_child(capture.input, parent[])
            try:
                child_env = made^.take()
            except error:
                raise FailureReason[Self.P.E].expected(error^)
            var recipe: Effect[Self.A, Self.P.E, Self.ChildR]
            try:
                recipe = capture.recipe.try_clone_shared()
            except error:
                raise FailureReason[Self.P.E].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            return _complete_effect_start[
                Self.A, Self.ChildR, Self.P, Self.ParentR.task_width
            ](recipe^, child_env^, worker^, storage^, provider[], memory, child)

        # The associated error equality above is checked at expansion; express
        # that identical capability type for the generic scope call as well.
        ref scope = rebind[ScopeOwner[Self.P.E]](env.scope())
        try:
            return Exit[Self.Handle, Self.P.E].success(
                scope._fork_owned_with_context(memory, context, start)
            )
        except reason:
            return Exit[Self.Handle, Self.P.E].failure(reason^)


def fork_effect_recipe[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    ParentR: HasMemory & HasScope & HasMAXTaskProvider & Deinitable,
    ChildR: HasMemory & Deinitable,
    P: FailurePolicy & Deinitable,
    make_child: def(C, ParentR) thin -> Outcome[ChildR, P.E],
    on_memory: def(MemoryError) thin -> P.E,
](
    var input: C,
    var recipe: Effect[A, P.E, ChildR],
    mut construction: PreparedMemory,
) -> Effect[
    OwnedFiber[EffectFiberOperation[A, ChildR, P, ParentR.task_width], P.E],
    P.E,
    ParentR,
]:
    """Cold reusable scope fork; ParentR selects task lanes and scope.

    The explicit factory constructs one owned ChildR after physical scope and
    worker admission. It borrows ParentR immutably. The returned owned fiber
    retains completion without borrowing ParentR or extending the scope's work.
    """
    comptime Factory = _ColdFork[C, A, ParentR, ChildR, P, make_child]
    var shared: Effect[A, P.E, ChildR]
    try:
        shared = recipe._try_clone_preserving_refusal(construction)
    except error:
        return Effect[Factory.Handle, P.E, ParentR].refused(error^, on_memory)
    return Effect[Factory.Handle, P.E, ParentR].leaf_context[
        Factory.Capture, Factory.apply, on_memory
    ](Factory.Capture(input^, shared^), construction)


def task_pending_effect[
    C: Movable & Deinitable,
    Op: PendingOperation,
    A: Movable & Deinitable,
    P: FailurePolicy & Deinitable,
    R: HasMemory & HasMAXTaskProvider,
    count: Int,
    make_jobs: def(C, mut R) thin -> Outcome[
        SlotLease[Array[DriverJob[Op], count]], P.E
    ],
    finish: def(
        var SlotLease[Array[DriverJob[Op], count]], ParallelReport
    ) thin -> Outcome[A, P.E],
    cleanup: def(
        mut SlotLease[Array[DriverJob[Op], count]], ParallelReport
    ) thin -> CleanupCustody[P.E],
    on_memory: def(MemoryError) thin -> P.E,
](
    var input: C,
    var policy: P,
    mut construction: PreparedMemory,
    *,
    selected_width: Optional[PositiveWidth] = None,
) -> Effect[A, P.E, R]:
    """Drive admitted pending operations on the task lanes selected by R."""
    comptime assert Op.E == P.E, "task and task-provider error types must match"
    return _provider_pending_effect[
        C,
        DriverJob[Op],
        A,
        P,
        R,
        R.task_width,
        _task_provider[R],
        count,
        make_jobs,
        finish,
        cleanup,
        on_memory,
    ](input^, policy^, construction, selected_width)


def blocking_pending_effect[
    C: Movable & Deinitable,
    J: ParallelJob,
    A: Movable & Deinitable,
    P: FailurePolicy & Deinitable,
    R: HasMemory & HasMAXBlockingProvider,
    count: Int,
    make_jobs: def(C, mut R) thin -> Outcome[SlotLease[Array[J, count]], P.E],
    finish: def(var SlotLease[Array[J, count]], ParallelReport) thin -> Outcome[
        A, P.E
    ],
    cleanup: def(
        mut SlotLease[Array[J, count]], ParallelReport
    ) thin -> CleanupCustody[P.E],
    on_memory: def(MemoryError) thin -> P.E,
](
    var input: C,
    var policy: P,
    mut construction: PreparedMemory,
    *,
    selected_width: Optional[PositiveWidth] = None,
) -> Effect[A, P.E, R]:
    """Schedule blocking jobs through the blocking lanes selected by R."""
    return _provider_pending_effect[
        C,
        J,
        A,
        P,
        R,
        R.blocking_width,
        _blocking_provider[R],
        count,
        make_jobs,
        finish,
        cleanup,
        on_memory,
    ](input^, policy^, construction, selected_width)
