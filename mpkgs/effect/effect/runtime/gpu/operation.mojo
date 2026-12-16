"""Cold, typed GPU buffer operations on the environment's MAX context.

Device allocations use MAX, while recipe, invocation and delivered host values
use PreparedMemory. The device-byte limit is an admission budget, not a claim
that MAX's allocator or kernel compiler uses prepared host storage.
"""
from layout import TileTensor, ImmTileTensor, MutTileTensor, row_major
from max.gpu.host import DeviceContext, DeviceBuffer
from std.atomic import Atomic
from std.math import ceildiv
from std.sys import size_of
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, HasMemory
from ...core.outcome import (
    LibraryDefect,
    Outcome,
    Refusal,
    ProviderFailure,
    Defect,
    PrimaryOutcome,
    CleanupFailure,
    CleanupRecord,
    CleanupCustody,
    ReadyCleanup,
    Finalization,
    FailureReason,
)
from ...memory.admission import BoundedFailureReason
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
    ErasedLease,
    Reservation,
)
from ..poll import PendingOperation, RunContext


from .provider import GPUError, GPUProvider, HasGPU, _DeviceClaim
from .work import GPUWork
from .completion import _GPUCompletion


@fieldwise_init
struct _Submission[C: Movable & Deinitable](Movable):
    var capture: Self.C
    var device_bytes: Int


@fieldwise_init
struct _GPUCustody[W: GPUWork](Movable, UnsafeAuditedCapture):
    var context: DeviceContext[]
    var claim: _DeviceClaim
    var work: Self.W

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: context is an owning stock MAX handle; claim owns the admitted
        # state. Validate all application storage before this carrier is erased.
        require_owned_capture[Self.W]()
        require_owned_capture[Self.W.A]()
        require_owned_capture[Self.W.E]()

    def __deinit__(deinit self):
        _ = self.work^
        _ = self.context^
        _ = self.claim^


struct _GPUOperation[W: GPUWork](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.W.A
    comptime E = BoundedFailureReason[Self.W.E, 2]
    var _custody: Optional[SlotLease[_GPUCustody[Self.W]]]
    var _completion: Optional[_GPUCompletion]
    var _launch_cleanup: Optional[Reservation[CleanupRecord[Self.W.E]]]
    var _wait_cleanup: Optional[Reservation[CleanupRecord[Self.W.E]]]
    var _failure: Optional[Self.E]
    var _accepted: Bool
    var _settled: Bool
    var _interrupted: Bool
    var _launch_failed: Bool
    var _completion_failed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.W]()
        require_owned_capture[Self.W.A]()
        require_owned_capture[Self.W.E]()
        require_owned_capture[_GPUCompletion]()
        require_owned_capture[_GPUCustody[Self.W]]()

    def __init__[
        C: Movable & Deinitable, R: HasGPU
    ](
        out self,
        submission: _Submission[C],
        mut env: R,
        factory: def(C, mut R) thin raises MemoryError -> Outcome[
            Self.W, Self.W.E
        ],
        on_gpu: def(GPUError) thin -> Self.W.E,
    ):
        self._custody = None
        self._completion = None
        self._launch_cleanup = None
        self._wait_cleanup = None
        self._failure = None
        self._accepted = False
        self._settled = False
        self._interrupted = False
        self._launch_failed = False
        self._completion_failed = False
        if submission.device_bytes < 0:
            self._failure = Self.E.expected(
                on_gpu(GPUError(GPUError.invalid_budget))
            )
            return
        var claim: _DeviceClaim
        try:
            claim = env.gpu()._claim(submission.device_bytes)
        except error:
            self._failure = Self.E.expected(on_gpu(error))
            return
        # Both custody and full cleanup demand are admitted before the factory.
        try:
            var record = env.memory().reserve[_GPUCustody[Self.W]]()
            self._launch_cleanup = env.memory().reserve[
                CleanupRecord[Self.W.E]
            ]()
            self._wait_cleanup = env.memory().reserve[CleanupRecord[Self.W.E]]()
            var completion = _GPUCompletion.prepare(
                env.memory(), env.gpu()._context.value()
            )
            try:
                self._completion = completion^.take()
            except error:
                self._failure = Self.E.expected(on_gpu(error))
                return
            var work = factory(submission.capture, env)
            try:
                self._custody = record^.initialize(
                    _GPUCustody(
                        env.gpu()._context.value(),
                        claim^,
                        work^.take(),
                    )
                )
            except error:
                self._failure = Self.E.expected(error^)
        except error:
            self._failure = Self.E.refused(
                Refusal(error.requested, error.available, 1, error.code)
            )

    def _settle(mut self):
        if not self._accepted or self._settled:
            return
        self._completion.value().join()
        self._completion_failed = self._completion.value().failed()
        self._settled = True

    def __deinit__(deinit self):
        # Accepted work owns all transfer endpoints until the native receipt
        # acknowledges completion, including cancellation and raw driver loss.
        self._settle()
        _ = self._custody^
        _ = self._completion^

    def _reason(self, lost: Bool, interrupted: Bool) -> Self.E:
        if lost:
            return self.driver_lost()
        if interrupted:
            return Self.E.interrupted()
        if self._launch_failed:
            return Self.E.provider_failed(ProviderFailure(2, 1))
        return Self.E.provider_failed(ProviderFailure(2, 2))

    def _terminal_reason(mut self, lost: Bool, interrupted: Bool) -> Self.E:
        var launch_cleanup = self._launch_failed and (lost or interrupted)
        var wait_cleanup = self._completion_failed and (
            lost or interrupted or self._launch_failed
        )
        if not launch_cleanup and not wait_cleanup:
            return self._reason(lost, interrupted)
        var custody = CleanupCustody[Self.W.E]()
        if launch_cleanup:
            custody.append(
                ReadyCleanup(
                    self._launch_cleanup.take(),
                    CleanupFailure[Self.W.E].provider_failed(
                        ProviderFailure(2, 1)
                    ),
                )
            )
        if wait_cleanup:
            custody.append(
                ReadyCleanup(
                    self._wait_cleanup.take(),
                    CleanupFailure[Self.W.E].provider_failed(
                        ProviderFailure(2, 2)
                    ),
                )
            )
        var primary = PrimaryOutcome[Self.W.E].provider_failed(
            ProviderFailure(2, 1)
        )
        if lost:
            primary = PrimaryOutcome[Self.W.E].defected(
                Defect.library(LibraryDefect.RunDriverDropped)
            )
        elif interrupted:
            primary = PrimaryOutcome[Self.W.E].interrupted()
        # SAFETY: only the two preadmitted native-cleanup cells can be appended.
        return Self.E(
            unsafe_reason=FailureReason[Self.W.E].finalization_failed(
                Finalization(primary=primary^, transferred_cleanups=custody^),
            )
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._failure and not self._accepted:
            return Outcome[Self.A, Self.E].failure(self._failure.take())
        if not self._accepted:
            if context.interrupted() or self._interrupted:
                return Outcome[Self.A, Self.E].failure(Self.E.interrupted())
            # An enqueue can accept some transfers before raising.
            self._accepted = True
            try:
                ref custody = self._custody.value().value()
                custody.work.enqueue(custody.context)
                custody.claim.mark_submitted()
            except:
                self._launch_failed = True
            # Even a failed enqueue may have accepted transfers. The receipt's
            # ordered dependency covers that accepted prefix before W can drop.
            self._completion.value().after_submit()
            self._completion.value().register_waiter(context)
            return None
        var interrupted = context.interrupted() or self._interrupted
        if not self._completion.value().ready():
            self._completion.value().register_waiter(context)
            return None
        self._settled = True
        self._completion_failed = self._completion.value().failed()
        if self._completion_failed:
            return Outcome[Self.A, Self.E].failure(
                self._terminal_reason(False, interrupted)
            )
        if self._launch_failed or interrupted:
            return Outcome[Self.A, Self.E].failure(
                self._terminal_reason(False, interrupted)
            )
        var finished = self._custody.value().value().work.finish()
        try:
            return Outcome[Self.A, Self.E].success(finished^.take())
        except error:
            return Outcome[Self.A, Self.E].failure(Self.E.expected(error^))

    def request_interrupt(mut self):
        self._interrupted = True

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self._settle()
        return self._terminal_reason(True, False)


def _prepare[
    C: Movable & Deinitable,
    W: GPUWork,
    R: HasGPU,
    factory: def(C, mut R) thin raises MemoryError -> Outcome[W, W.E],
    on_gpu: def(GPUError) thin -> W.E,
](submission: _Submission[C], mut env: R) -> _GPUOperation[W]:
    return _GPUOperation[W](submission, env, factory, on_gpu)


def submit[
    C: Movable & Deinitable,
    W: GPUWork,
    R: HasGPU,
    factory: def(C, mut R) thin raises MemoryError -> Outcome[W, W.E],
    on_gpu: def(GPUError) thin -> W.E,
    on_memory: def(MemoryError) thin -> W.E,
](
    var capture: C, device_bytes: Int, mut construction: PreparedMemory
) -> Effect[W.A, W.E, R]:
    """Build a cold Effect for arbitrary caller-defined typed GPU work.

    The immutable captured factory input can itself be move-only. R selects the
    stream and host memory at invocation. Device demand is checked and W's actual
    host record is physically reserved before factory invocation. MAX owns device
    allocation, compilation and stream internals. Use map_error for E conversion.
    """
    require_owned_capture[C]()
    require_owned_capture[W]()
    require_owned_capture[W.A]()
    require_owned_capture[W.E]()
    return Effect[W.A, W.E, R].pending_bounded[
        _Submission[C],
        _GPUOperation[W],
        2,
        _prepare[C, W, R, factory, on_gpu],
        on_memory,
    ](_Submission(capture^, device_bytes), construction)
