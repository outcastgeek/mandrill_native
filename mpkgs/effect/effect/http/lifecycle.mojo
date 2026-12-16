"""Native response ownership, abort, read-drain and close retirement."""
from ..core.defect import LibraryDefect
from std.atomic import Atomic
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import (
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
    Refusal,
    ProviderFailure,
    _Failure,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.memory.storage import (
    PreparedMemory,
    Reservation,
    SlotLease,
    PoolLease,
    SharedSlot,
    MemoryError,
)
from effect.http.body import (
    HttpBodyMemory,
    HttpBodyStorage,
    HttpBodyReadError,
    ReadAuthority,
)
from effect.http.headers import (
    HttpHeaders,
    HttpHeadersMemory,
    HttpHeadersBuilder,
)
from effect.http.request import HttpStatus
from effect.http.memory import (
    HttpReadAdmission,
    HttpProviderDrain,
    HttpCapacityPermit,
    HttpDriverPermit,
)
from effect.core.defect import PreparedPanicReservation
from effect.memory.cleanup import (
    PreparedCleanupAccumulator,
    PreparedCleanupReservation,
)


def _settle_http_operation[
    Op: PendingOperation
](mut operation: Op, mut context: RunContext) -> Outcome[Op.A, Op.E]:
    # The accepted provider owns its native wait/loss acknowledgement. A
    # synchronous boundary must not require another poll by this same caller.
    if case .some(var ready) = operation.poll(context):
        return ready^
    operation.request_interrupt()
    return operation.settle_driver_loss_outcome()


trait HttpBody(Deinitable, Movable):
    """Provider retains native state and settles accepted reads before close."""

    comptime Read: PendingOperation
    comptime Close: PendingOperation

    def read(
        self,
        var destination: HttpBodyStorage,
        memory: PreparedMemory,
        mut context: RunContext,
    ) raises MemoryError -> Self.Read:
        ...

    def abort(self) -> Outcome[NoneType, Defect]:
        ...


def _check_body[B: HttpBody]():
    comptime assert (
        B.Read.A == HttpBodyStorage and B.Read.E == HttpBodyReadError
    ), "HTTP read must return the exact quota and typed provider error"
    comptime assert (
        B.Close.A == NoneType and B.Close.E == Defect
    ), "HTTP close must return unit or native Defect"


@fieldwise_init
struct RegionalHttpBody[B: HttpBody](HttpBody, UnsafeAuditedCapture):
    """Immutable regional provider ownership through the stock shared slot."""

    comptime Read = Self.B.Read
    comptime Close = Self.B.Close
    var owner: SharedSlot[Self.B]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()

    def read(
        self,
        var destination: HttpBodyStorage,
        memory: PreparedMemory,
        mut context: RunContext,
    ) raises MemoryError -> Self.Read:
        var result = self.owner.value().read(destination^, memory, context)
        _ = self.owner
        return result^

    def abort(self) -> Outcome[NoneType, Defect]:
        var result = self.owner.value().abort()
        _ = self.owner
        return result^


@fieldwise_init
struct OwnedHttpBody[B: HttpBody](Movable):
    """Acquired native body paired with its already-admitted lazy close."""

    var body: Self.B
    var closing: Self.B.Close

    @staticmethod
    def new(var body: Self.B, var closing: Self.B.Close) -> Self:
        return Self(body^, closing^)

    @staticmethod
    def from_regional(
        var body: SharedSlot[Self.B], var closing: Self.B.Close
    ) -> OwnedHttpBody[RegionalHttpBody[Self.B]]:
        return OwnedHttpBody[RegionalHttpBody[Self.B]](
            RegionalHttpBody[Self.B](body^), closing^
        )

    def unpack(deinit self) -> Tuple[Self.B, Self.B.Close]:
        return self.body^, self.closing^


@fieldwise_init
struct _ResponseState[B: HttpBody, E: Movable & Deinitable](Movable):
    var body: Self.B
    var closing: Optional[Self.B.Close]
    var lifetime: RunContext
    var active: Atomic[Int64]
    var read_limit: Int
    var phase: Atomic[Int64]
    var abort_done: Atomic[Int64]
    var unpublished: CleanupCustody[Defect]
    var gate: BlockingSpinLock
    var abort_cleanup: Optional[Reservation[CleanupRecord[Defect]]]
    var close_cleanup: Optional[Reservation[CleanupRecord[Defect]]]
    var close_frame: Optional[Reservation[_CloseState[Self.B, Self.E]]]
    var reads: Optional[PoolLease[HttpReadAdmission]]
    var draining: Optional[HttpProviderDrain]
    var abort_panic: Optional[PreparedPanicReservation]
    var close_panic: Optional[PreparedPanicReservation]
    var read_failures: Optional[PreparedCleanupAccumulator[NoneType, Defect]]

    def record_read_failure(
        mut self,
        var defect: Defect,
        mut fallback: Optional[Reservation[CleanupRecord[Defect]]],
    ):
        with BlockingScopedLock(self.gate):
            if self.read_failures:
                self.read_failures.value()._unsafe_append_reason(
                    FailureReason[Defect].defected(defect^), fallback
                )
            else:
                self.unpublished.append(
                    ReadyCleanup(
                        fallback.take(), CleanupFailure[Defect].defect(defect^)
                    )
                )

    def take_failures(
        mut self,
    ) -> Tuple[PrimaryOutcome[Defect], CleanupCustody[Defect]]:
        var failures: CleanupCustody[Defect]
        var ledger: Optional[
            PreparedCleanupAccumulator[NoneType, Defect]
        ] = None
        with BlockingScopedLock(self.gate):
            failures = self.unpublished^
            self.unpublished = CleanupCustody[Defect]()
            if self.read_failures:
                ledger = self.read_failures.take()
        var primary = PrimaryOutcome[Defect].succeeded()
        if ledger:
            var result = ledger.take().finish()
            try:
                _ = result^.take()
            except reason:
                try:
                    primary = reason^.into_primary()
                except details:
                    var source, children = details^._take_parts()
                    primary = source^
                    failures.append_custody(children^)
        return primary^, failures^

    def __deinit__(deinit self):
        # The last state owner cannot have an active read permit. Raw ownership
        # drop still settles its native input before returning physical storage.
        if self.closing:
            self.lifetime.request_cancel()
            if self.abort_done.fetch_add(1) == 0:
                _ = self.body.abort()
            var context = RunContext()
            context.mask_depth = 1
            ref close = self.closing.value()
            _ = _settle_http_operation(close, context)


@fieldwise_init
struct _ReadPermit[B: HttpBody, E: Movable & Deinitable](Movable):
    var owner: SharedSlot[_ResponseState[Self.B, Self.E]]
    var active: Bool
    var capacity: Optional[HttpCapacityPermit]
    var driver: Optional[HttpDriverPermit]

    def retire(mut self):
        if self.active:
            _ = self.owner._unsafe_mut_pointer()[].active.fetch_sub(1)
            self.active = False
        if self.capacity:
            self.capacity.value().retire()
            self.capacity = None
        if self.driver:
            self.driver.value().retire()
            self.driver = None

    def __deinit__(deinit self):
        self.retire()


@fieldwise_init
struct _CloseState[B: HttpBody, E: Movable & Deinitable](Movable):
    var owner: SharedSlot[_ResponseState[Self.B, Self.E]]
    var operation: Optional[Self.B.Close]
    var custody: CleanupCustody[Defect]
    var aborted: Bool
    var done: Bool
    var primary: PrimaryOutcome[Defect]

    def __init__(
        out self,
        var owner: SharedSlot[_ResponseState[Self.B, Self.E]],
        var operation: Optional[Self.B.Close],
        var custody: CleanupCustody[Defect],
        aborted: Bool,
        done: Bool,
    ):
        self.owner = owner^
        self.operation = operation^
        self.custody = custody^
        self.aborted = aborted
        self.done = done
        self.primary = PrimaryOutcome[Defect].succeeded()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Defect]]]:
        comptime assert Self.B.Close.A == NoneType and Self.B.Close.E == Defect
        if self.done:
            return None
        var state = self.owner._unsafe_mut_pointer()
        if not self.aborted:
            if self.owner.value().reads:
                self.owner.value().reads.value().value().stop_now()
            # No metadata lock is held while invoking the provider abort role.
            if state[].abort_done.fetch_add(1) == 0:
                var aborted = state[].body.abort()
                try:
                    _ = aborted^.take()
                except defect:
                    self.custody.append(
                        ReadyCleanup(
                            state[].abort_cleanup.take(),
                            CleanupFailure[Defect].defect(defect^),
                        )
                    )
            self.aborted = True
        if state[].draining:
            var depth = context.mask_depth
            context.mask_depth = max(1, depth)
            var drained = state[].draining.value().poll_ready(context)
            context.mask_depth = depth
            if not drained:
                return None
            state[].draining = None
        elif state[].active.load() != 0:
            return None
        if not self.operation:
            var primary, earlier = state[].take_failures()
            self.primary = primary^
            earlier.append_custody(self.custody^)
            self.custody = earlier^
            if state[].closing:
                self.operation = state[].closing.take()
            else:
                self.custody.append(
                    ReadyCleanup(
                        state[].close_cleanup.take(),
                        CleanupFailure[Defect].defect(
                            Defect.library(LibraryDefect.ResourceReleasedTwice)
                        ),
                    )
                )
                return self._finish()
        var depth = context.mask_depth
        context.mask_depth = max(1, depth)
        var ready = self.operation.value().poll(context)
        context.mask_depth = depth
        if not ready:
            return None
        var closed = rebind_var[Outcome[NoneType, Defect]](ready.take())
        try:
            _ = closed^.take()
        except defect:
            self.custody.append(
                ReadyCleanup(
                    state[].close_cleanup.take(),
                    CleanupFailure[Defect].defect(defect^),
                )
            )
        self.operation = None
        return self._finish()

    def _finish(mut self) -> Outcome[NoneType, FailureReason[Defect]]:
        self.done = True
        self.owner._unsafe_mut_pointer()[].phase.store(2)
        var primary = self.primary^
        self.primary = PrimaryOutcome[Defect].succeeded()
        if self.custody.count() != 0:
            var custody = self.custody^
            self.custody = CleanupCustody[Defect]()
            return Outcome[NoneType, FailureReason[Defect]].failure(
                FailureReason[Defect].finalization_failed(
                    Finalization(
                        primary=primary^,
                        transferred_cleanups=custody^,
                    )
                )
            )
        if case .some(var reason) = primary^.into_reason():
            return Outcome[NoneType, FailureReason[Defect]].failure(reason^)
        return Outcome[NoneType, FailureReason[Defect]].success(None)

    def __deinit__(deinit self):
        if not self.done:
            # Raw close-future drop cannot synchronously wait on a read future
            # still owned by the same caller. Park close ownership with the
            # retained response; the final read/response owner settles it.
            var state = self.owner._unsafe_mut_pointer()
            with BlockingScopedLock(state[].gate):
                if self.operation:
                    state[].closing = self.operation.take()
                state[].unpublished.append_custody(self.custody^)


struct HttpResponseClose[B: HttpBody, ErrorType: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Defect]
    var _state: Optional[SlotLease[_CloseState[Self.B, Self.ErrorType]]]
    var _done: Bool

    def __init__(
        out self,
        var state: Optional[SlotLease[_CloseState[Self.B, Self.ErrorType]]],
    ):
        self._state = state^
        self._done = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[Self.B.Close]()
        require_owned_capture[Self.ErrorType]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self._done:
            return None
        if not self._state:
            self._done = True
            return Outcome[NoneType, Self.E].failure(
                Self.E.defected(
                    Defect.library(LibraryDefect.ResourceReleasedTwice)
                )
            )
        var ready = self._state.value().value().poll(context)
        self._done = Bool(ready)
        return ready^

    def settle_driver_loss(mut self) -> Self.E:
        if self._done:
            return self.driver_lost()
        var context = RunContext()
        context.mask_depth = 1
        var ready = self.poll(context)
        if ready:
            var completed = ready.take()
            try:
                _ = completed^.take()
            except reason:
                return reason^
            return self.driver_lost()
        if not self._state:
            self._done = True
            return self.driver_lost()
        ref closing = self._state.value().value()
        if not closing.operation:
            # An independently retained read still owns its permit. Rust's
            # owned close future likewise awaits that read; losing this close
            # observer does not make the response phase closed. Destruction
            # parks abort custody with the response for its remaining owners.
            # take_failures has not run, so the read primary remains there too.
            self._state = None
            self._done = True
            return self.driver_lost()
        # Reads have drained and the actual provider close has begun. Settle
        # that exact native operation, never recurse through this composite.
        closing.operation.value().request_interrupt()
        var native = closing.operation.value().settle_driver_loss_outcome()
        var settled = rebind_var[Outcome[NoneType, Defect]](native^)
        try:
            _ = settled^.take()
        except defect:
            closing.custody.append(
                ReadyCleanup(
                    closing.owner._unsafe_mut_pointer()[].close_cleanup.take(),
                    CleanupFailure[Defect].defect(defect^),
                )
            )
        closing.operation = None
        var result = closing._finish()
        self._done = True
        self._state = None
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()


def append_retirement[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    var reservation: PreparedCleanupReservation[E],
    var primary: Outcome[A, FailureReason[E]],
    var retirement: Outcome[NoneType, FailureReason[Defect]],
) -> Outcome[A, FailureReason[E]]:
    """Append native primary and cleanup failures into one preheld target.

    HTTP callers supply a prepared cleanup reservation before transport starts.
    No native failure payload is cloned or mapped into application error E.
    """
    # Normalize into the same destination while preserving the caller primary.
    var destination = reservation^.into_accumulator(primary^)
    try:
        _ = retirement^.take()
    except reason:
        try:
            var failure = reason^.into_cleanup()
            var mapped = _native_failure[E](failure^)
            var fallback: Optional[Reservation[CleanupRecord[E]]] = None
            destination._unsafe_append_reason(mapped^, fallback)
        except compound:
            var native_primary, children = compound^._take_parts()
            if case .some(var failure) = native_primary^.into_cleanup():
                var mapped = _native_failure[E](failure^)
                var fallback: Optional[Reservation[CleanupRecord[E]]] = None
                destination._unsafe_append_reason(mapped^, fallback)
            while case .some(var failure) = children.pop():
                var mapped = _native_failure[E](failure^)
                var fallback: Optional[Reservation[CleanupRecord[E]]] = None
                destination._unsafe_append_reason(mapped^, fallback)
    return destination^.finish()


def _native_failure[
    E: Movable & Deinitable
](var failure: CleanupFailure[Defect]) -> FailureReason[E]:
    var native = failure^._take_arm()
    if native.isa[_Failure[Defect]]():
        var expected = native^.unwrap[_Failure[Defect]]()
        return FailureReason[E].defected(expected^.take())
    if native.isa[Defect]():
        return FailureReason[E].defected(native^.unwrap[Defect]())
    if native.isa[Interrupted]():
        return FailureReason[E].interrupted()
    if native.isa[Refusal]():
        return FailureReason[E].refused(native^.unwrap[Refusal]())
    return FailureReason[E].provider_failed(native^.unwrap[ProviderFailure]())
