"""Reusable physical publication contexts bound to an existing broadcast hub."""
from std.sys import size_of, align_of
from ..pub_sub import (
    PreparedPubSub,
    PreparedPublication,
    PreparedPublish,
    PublishReport,
    PubSubError,
)
from ..pub_sub_capacity import PubSubPublicationCapacity, native_count
from .publication_rows import _PublicationRow
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    SlotPool,
    SharedSlot,
    MemoryError,
    ReturnWaker,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
)
from ...runtime.poll import (
    ComposedOperation,
    RunContext,
    _poll_operation,
    _ContinuationBorrow,
)
from ...runtime.cancellation import Cancellation, OwnedCancellationWait
from ...memory.payload import PreparedPayloadPool
from std.utils import Variant


struct _PublicationRows:
    pass


struct _Payloads:
    pass


def _reset[T: Movable & Deinitable](row: _PublicationRow[T]):
    # The return receipt owns the checked-out pool row until notification
    # completes. No other publication can address this row before its return.
    var owned = Pointer[_PublicationRow[T], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=row))
    )
    owned[].clear()


@fieldwise_init
struct PubSubPublicationMemory[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var rows: SlotPool[_PublicationRow[Self.T]]
    var payloads: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_PublicationRow[Self.T]]()

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PubSubPublicationCapacity
    ) raises MemoryError -> Self:
        var publishers = native_count(capacity.publishers)
        var subscribers = native_count(capacity.subscribers)
        var retained = native_count(capacity.retained_values)
        # This inventory counts payload frames across all escaped aliases,
        # including subscriber outputs and replay/current retention.
        var payload_layout = PreparedPayloadPool[Self.T].layout()
        var payloads = plan.partition(
            Partition[_Payloads](
                retained,
                payload_layout.size(),
                max(CACHE_LINE_ALIGNMENT, payload_layout.alignment()),
            )
        )._seal_backing()
        var region = plan.partition(
            Partition[_PublicationRows](
                publishers,
                size_of[_PublicationRow[Self.T]](),
                max(CACHE_LINE_ALIGNMENT, align_of[_PublicationRow[Self.T]]()),
            )
        )

        def create(
            index: Int,
        ) raises MemoryError {imm plan, subscribers} -> _PublicationRow[Self.T]:
            _ = index
            return _PublicationRow[Self.T].prepare(plan, subscribers)

        var rows = region^.prepare_pool[_PublicationRow[Self.T]](create)
        return Self(rows^, payloads^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.rows.try_clone(), self.payloads.try_clone())

    def bind(
        self, hub: PreparedPubSub[Self.T]
    ) raises MemoryError -> PubSubPublicationStorage[Self.T]:
        var bound = PreparedPubSub[Self.T](
            unsafe_hub=hub._unsafe_hub.try_clone(),
            unsafe_payloads=self.payloads.try_clone(),
            unsafe_subscribers=hub._unsafe_subscribers.try_clone(),
            unsafe_links=hub._unsafe_links.try_clone(),
        )
        bound._unsafe_payload_pool = None
        bound._unsafe_rows = self.rows.try_clone()
        return PubSubPublicationStorage[Self.T](
            bound^, self.rows.try_clone(), self.payloads.try_clone()
        )


@fieldwise_init
struct PubSubPublicationStorage[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var hub: PreparedPubSub[Self.T]
    var rows: SlotPool[_PublicationRow[Self.T]]
    var payloads: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedPubSub[Self.T]]()
        require_owned_capture[_PublicationRow[Self.T]]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.hub.try_clone(),
            self.rows.try_clone(),
            self.payloads.try_clone(),
        )

    def admit_callback_publication(
        self,
    ) raises PubSubError -> PreparedPublication[Self.T]:
        return self.hub.admit_callback_publication(self.payloads)

    def admit_publication(
        self,
    ) raises PubSubError -> PreparedPublication[Self.T]:
        var row: SharedSlot[_PublicationRow[Self.T]]
        try:
            row = self.rows.try_checkout().share()
        except error:
            raise PubSubError(PubSubError.memory_refused, error^)
        return self.hub._admit_row(row^)


struct PreparedCandidateFailure(Movable, UnsafeAuditedCapture):
    """The candidate factory's expected policy failure or existing defect."""

    var _arm: Variant[PubSubError, Defect]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PubSubError]()

    def __init__(out self, var arm: Variant[PubSubError, Defect]):
        self._arm = arm^

    @staticmethod
    def policy(var error: PubSubError) -> Self:
        return Self(Variant[PubSubError, Defect](error^))

    @staticmethod
    def defect(var error: Defect) -> Self:
        return Self(Variant[PubSubError, Defect](error^))

    def into_reason(deinit self) -> FailureReason[PubSubError]:
        if self._arm.isa[PubSubError]():
            return FailureReason[PubSubError].expected(
                self._arm^.unwrap[PubSubError]()
            )
        return FailureReason[PubSubError].defected(self._arm^.unwrap[Defect]())


struct PublicationRunRejection[
    T: Movable & Deinitable, F: Movable & Deinitable
](Movable):
    """Failed attachment retaining both admitted publication and original F."""

    var _error: MemoryError
    var _publication: PreparedPublication[Self.T]
    var _factory: Self.F

    def __init__(
        out self,
        var error: MemoryError,
        var publication: PreparedPublication[Self.T],
        var factory: Self.F,
    ):
        self._error = error^
        self._publication = publication^
        self._factory = factory^

    def into_parts(
        deinit self,
    ) -> Tuple[MemoryError, PreparedPublication[Self.T], Self.F]:
        return (self._error^, self._publication^, self._factory^)


struct PreparedPublishFactory[T: Movable & Deinitable, F: Movable & Deinitable](
    ComposedOperation, UnsafeAuditedCapture
):
    """One cold factory over an admitted publication and cancellation owner."""

    comptime A = PublishReport
    comptime E = FailureReason[PubSubError]
    var _publication: Optional[PreparedPublication[Self.T]]
    var _factory: Optional[Self.F]
    var _apply: def(var Self.F) thin -> Outcome[Self.T, Self.E]
    var _operation: Optional[PreparedPublish[Self.T]]
    var _context: Optional[RunContext]
    var _cancellation_wait: Optional[OwnedCancellationWait]
    var _external_wait: Optional[OwnedCancellationWait]
    var _keeper: Optional[ReturnWaker]
    var _armed: Bool
    var _interrupted: Bool
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.F]()

    def __init__(
        out self,
        var publication: PreparedPublication[Self.T],
        var factory: Self.F,
        apply: def(var Self.F) thin -> Outcome[Self.T, Self.E],
        var context: RunContext,
        var cancellation_wait: Optional[OwnedCancellationWait],
        var external_wait: Optional[OwnedCancellationWait] = None,
    ):
        self._keeper = (
            publication._unsafe_control.value()
            .keeper.take() if publication._unsafe_control.value()
            .keeper else None
        )
        self._publication = publication^
        self._factory = factory^
        self._apply = apply
        self._operation = None
        self._context = context^
        self._cancellation_wait = cancellation_wait^
        self._external_wait = external_wait^
        self._armed = False
        self._interrupted = False
        self._done = False

    def _retire(mut self):
        self._done = True
        self._operation = None
        self._factory = None
        self._cancellation_wait = None
        self._external_wait = None
        self._context = None
        self._publication = None
        if self._keeper:
            var keeper = self._keeper.take()
            keeper.notify()

    def __deinit__(deinit self):
        self._retire()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self._interrupted = True
        if self._operation:
            self._operation.value().request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        var failure = self.driver_lost()
        self._retire()
        return failure^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[PublishReport, Self.E]]:
        if self._done:
            return None
        if (
            self._interrupted
            or context.interrupted()
            or self._context.value().interrupted()
        ):
            self._retire()
            return Outcome[PublishReport, Self.E].failure(self.cancelled())
        # A standalone token observer is physically admitted at run attachment.
        # Retain its native readiness alias before evaluating the candidate.
        if context._wake and (
            not self._context.value()._wake or not self._armed
        ):
            try:
                if not self._context.value()._wake:
                    self._context.value()._wake = (
                        context._wake.value().try_clone()
                    )
                if self._cancellation_wait:
                    _ = self._cancellation_wait.value().arm_driver(
                        context._wake.value()
                    )
                if self._external_wait:
                    _ = self._external_wait.value().arm_driver(
                        context._wake.value()
                    )
                self._armed = True
            except error:
                self._retire()
                return Outcome[PublishReport, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(error))
                )
        if (
            self._interrupted
            or context.interrupted()
            or self._context.value().interrupted()
        ):
            self._retire()
            return Outcome[PublishReport, Self.E].failure(self.cancelled())
        if not self._operation:
            var factory = self._factory.take()
            var candidate = self._apply(factory^)
            var value: Self.T
            try:
                value = candidate^.take()
            except reason:
                self._retire()
                return Outcome[PublishReport, Self.E].failure(reason^)
            # Parent's preclaim protocol must make this a nonallocating move.
            var publication = self._publication.take()
            self._operation = publication^.start(value^)
        var ready: Optional[Outcome[PublishReport, PubSubError]]
        # This context is an owned cancellation snapshot of the same operation;
        # its borrowed frontier is confined to the synchronous provider poll.
        var borrow = _ContinuationBorrow(self._context.value(), context)
        ready = _poll_operation(self._operation.value(), self._context.value())
        _ = borrow^
        context._inherit_readiness(self._context.value())
        if not ready:
            return None
        var result = ready.take()
        self._retire()
        try:
            return Outcome[PublishReport, Self.E].success(result^.take())
        except error:
            if error.code == PubSubError.interrupted:
                return Outcome[PublishReport, Self.E].failure(
                    Self.E.interrupted()
                )
            if error.code == PubSubError.driver_lost:
                return Outcome[PublishReport, Self.E].failure(
                    self.driver_lost()
                )
            return Outcome[PublishReport, Self.E].failure(
                Self.E.expected(error^)
            )


def _policy_candidate[
    T: Movable & Deinitable, F: def() raises PubSubError -> T
](var factory: F) -> Outcome[T, FailureReason[PubSubError]]:
    try:
        return Outcome[T, FailureReason[PubSubError]].success(factory())
    except error:
        return Outcome[T, FailureReason[PubSubError]].failure(
            FailureReason[PubSubError].expected(error^)
        )


def _full_candidate[
    T: Movable & Deinitable, F: def() raises PreparedCandidateFailure -> T
](var factory: F) -> Outcome[T, FailureReason[PubSubError]]:
    try:
        return Outcome[T, FailureReason[PubSubError]].success(factory())
    except error:
        return Outcome[T, FailureReason[PubSubError]].failure(
            error^.into_reason()
        )


def _capture_publication_context(
    mut context: RunContext, memory: PreparedMemory
) raises MemoryError -> Tuple[
    RunContext, Optional[OwnedCancellationWait], Optional[OwnedCancellationWait]
]:
    var captured = context.try_capture(memory)
    var native: Optional[OwnedCancellationWait] = None
    var external: Optional[OwnedCancellationWait] = None
    if captured._cancellation:
        native = captured._cancellation.value().reserve_wait_owned()
    if captured._external_cancellation:
        external = captured._external_cancellation.value().reserve_wait_owned()
    return (captured^, native^, external^)


def run[
    T: Movable & Deinitable, F: def() raises PubSubError -> T
](
    var publication: PreparedPublication[T],
    token: Cancellation,
    var factory: F,
) raises PublicationRunRejection[T, F] -> PreparedPublishFactory[T, F]:
    """Attach a standalone cancellation observer, preserving inputs on refusal.
    """
    require_owned_capture[F]()
    var context = RunContext()
    var wait: OwnedCancellationWait
    try:
        wait = token.reserve_wait_owned()
        context._external_cancellation = token.try_clone()
    except error:
        raise PublicationRunRejection[T, F](error^, publication^, factory^)
    return PreparedPublishFactory[T, F](
        publication^, factory^, _policy_candidate[T, F], context^, wait^
    )


def run_with_context[
    T: Movable & Deinitable, F: def() raises PubSubError -> T
](
    var publication: PreparedPublication[T],
    mut context: RunContext,
    var factory: F,
) raises PublicationRunRejection[T, F] -> PreparedPublishFactory[T, F]:
    """Retain admitted upstream context before transferring the uninvoked F."""
    require_owned_capture[F]()
    var admitted: Tuple[
        RunContext,
        Optional[OwnedCancellationWait],
        Optional[OwnedCancellationWait],
    ]
    try:
        admitted = _capture_publication_context(
            context, publication._unsafe_operations
        )
    except error:
        raise PublicationRunRejection[T, F](error^, publication^, factory^)
    var captured, native, external = admitted^
    return PreparedPublishFactory[T, F](
        publication^,
        factory^,
        _policy_candidate[T, F],
        captured^,
        native^,
        external^,
    )


def run_candidate_with_context[
    T: Movable & Deinitable, F: def() raises PreparedCandidateFailure -> T
](
    var publication: PreparedPublication[T],
    mut context: RunContext,
    var factory: F,
) raises PublicationRunRejection[T, F] -> PreparedPublishFactory[T, F]:
    """Preserve policy/defect factory failures after checked context admission.
    """
    require_owned_capture[F]()
    var admitted: Tuple[
        RunContext,
        Optional[OwnedCancellationWait],
        Optional[OwnedCancellationWait],
    ]
    try:
        admitted = _capture_publication_context(
            context, publication._unsafe_operations
        )
    except error:
        raise PublicationRunRejection[T, F](error^, publication^, factory^)
    var captured, native, external = admitted^
    return PreparedPublishFactory[T, F](
        publication^,
        factory^,
        _full_candidate[T, F],
        captured^,
        native^,
        external^,
    )
