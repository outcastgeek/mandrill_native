"""Native FIFO acquisition followed by the canonical guarded publication."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .prepared_invalidation import (
    InvalidationKey,
    InvalidationKeys,
    PreparedInvalidationRegistry,
    PendingInvalidation,
    PreparedInvalidationError,
)
from .invalidation_error import InvalidationError
from .invalidation_input import InvalidationInput
from .invalidation_memory import InvalidationOperations
from ..concurrent.semaphore import (
    Semaphore,
    PreparedSemaphoreAcquire,
    PreparedSemaphorePermit,
    PositiveWeight,
    SemaphoreError,
)
from ..concurrent.pub_sub import PublishReport, PubSubError, PreparedPublication
from .prepared_invalidation import PreparedInvalidationBatch
from ..memory.storage import SharedSlot, PreparedMemory, PoolLease, MemoryError
from ..memory.buffer import PreparedValues
from ..memory.admission import BoundedFailureReason, BoundedExit
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory
from ..core.outcome import Outcome, Refusal, Defect, LibraryDefect
from ..runtime.poll import PendingOperation, RunContext


def _nothing(unused: NoneType):
    pass


def _memory(error: MemoryError) -> InvalidationError:
    return InvalidationError.from_memory(error.copy())


comptime _Reason = BoundedFailureReason[InvalidationError, 0]


def _admission(var error: SemaphoreError) -> _Reason:
    # Same native classification as semaphore._acquire_failure, with the exact
    # ordinary registry Admission payload for expected semaphore failures.
    if error.code == SemaphoreError.memory_refused and error.memory:
        var memory = error.memory.value().copy()
        return .refused(
            Refusal(memory.requested, memory.available, 0, memory.code)
        )
    if error.code == SemaphoreError.interrupted:
        return .interrupted()
    if error.code == SemaphoreError.driver_lost:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))
    return .expected(InvalidationError.from_admission(error^))


@fieldwise_init
struct Request[I: InvalidationInput](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var engine: PreparedInvalidationRegistry
    var order: Semaphore
    var operations: InvalidationOperations
    var input: Optional[Self.I]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.I]()
        require_owned_capture[PreparedInvalidationRegistry]()
        require_owned_capture[Semaphore]()
        require_owned_capture[InvalidationOperations]()


struct OrderedInvalidation(PendingOperation, UnsafeAuditedCapture):
    comptime A = Optional[PublishReport]
    comptime E = _Reason
    var engine: Optional[PreparedInvalidationRegistry]
    var operations: Optional[InvalidationOperations]
    var batch: Optional[InvalidationKeys]
    var pending: Optional[PoolLease[PreparedValues[InvalidationKey]]]
    var acquisition: Optional[PreparedSemaphoreAcquire]
    var permit: Optional[PreparedSemaphorePermit]
    var publication: Optional[PendingInvalidation[NoneType, _nothing]]
    var initial: Optional[BoundedExit[Self.A, InvalidationError, 0]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedInvalidationRegistry]()
        require_owned_capture[InvalidationOperations]()
        require_owned_capture[InvalidationKeys]()
        PreparedSemaphoreAcquire.audit_capture()
        PendingInvalidation[NoneType, _nothing].audit_capture()

    def __init__(out self):
        self.engine = None
        self.operations = None
        self.batch = None
        self.pending = None
        self.acquisition = None
        self.permit = None
        self.publication = None
        self.initial = None

    def retire(mut self):
        self.publication = None
        self.acquisition = None
        if self.pending:
            while case .some(var key) = self.pending.value().value().pop():
                _ = key^
        self.pending = None
        self.batch = None
        self.permit = None

    def __deinit__(deinit self):
        # Native publication/commit retirement is outside its gates and before
        # returning the order permit; pending input cells are empty on reuse.
        _ = self.publication^
        _ = self.acquisition^
        if self.pending:
            while case .some(var key) = self.pending.value().value().pop():
                _ = key^
        _ = self.pending^
        _ = self.batch^
        _ = self.permit^
        _ = self.engine^
        _ = self.operations^
        _ = self.initial^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if context.interrupted():
            self.request_interrupt()
            self.retire()
            return Outcome[Self.A, Self.E].failure(.interrupted())
        if self.initial:
            return self.initial.take()
        if not self.publication:
            guard case .some(var outcome) = self.acquisition.value().poll(
                context
            ) else:
                return None
            try:
                self.permit = outcome^.take()
            except error:
                self.retire()
                return Outcome[Self.A, Self.E].failure(_admission(error^))
            self.acquisition = None
            try:
                if self.pending:
                    if self.operations.value().publications:
                        var admitted: PreparedPublication[
                            PreparedInvalidationBatch
                        ]
                        try:
                            admitted = (
                                self.operations.value()
                                .publications.value()
                                .admit_publication()
                            )
                        except error:
                            self.retire()
                            return Outcome[Self.A, Self.E].failure(
                                .expected(
                                    InvalidationError.from_delivery(error^)
                                )
                            )
                        self.publication = (
                            self.engine.value().start_ordered_with_publication[
                                NoneType, _nothing
                            ](
                                self.batch.take(),
                                self.pending.take(),
                                admitted^,
                                None,
                            )
                        )
                    else:
                        self.publication = self.engine.value().start_ordered[
                            NoneType, _nothing
                        ](self.batch.take(), self.pending.take(), None)
                else:
                    var pending = PreparedValues[InvalidationKey](
                        self.operations.value().recipes,
                        self.batch.value().size(),
                    )
                    self.publication = (
                        self.engine.value().start_ordered_ordinary[
                            NoneType, _nothing
                        ](self.batch.take(), pending^, None)
                    )
            except error:
                self.retire()
                return Outcome[Self.A, Self.E].failure(
                    .expected(InvalidationError.from_memory(error^))
                )
        guard case .some(var outcome) = self.publication.value().poll(
            context
        ) else:
            return None
        self.retire()
        try:
            return Outcome[Self.A, Self.E].success(outcome^.take())
        except error:
            return Outcome[Self.A, Self.E].failure(
                .expected(InvalidationError(error^))
            )

    def request_interrupt(mut self):
        if self.acquisition:
            self.acquisition.value().request_interrupt()
        if self.publication:
            self.publication.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


def start[
    I: InvalidationInput, R: HasMemory
](request: SharedSlot[Request[I]], mut env: R) -> OrderedInvalidation:
    var result = OrderedInvalidation()
    var cell = request._unsafe_mut_pointer()
    try:
        result.engine = cell[].engine.try_clone()
        result.operations = cell[].operations.try_clone()
        var row: Optional[PoolLease[PreparedValues[InvalidationKey]]] = None
        if cell[].operations.batches:
            row = cell[].operations.batches.value().try_checkout()
        if cell[].operations.pending:
            result.pending = cell[].operations.pending.value().try_checkout()
        var input: I
        with BlockingScopedLock(Pointer(to=cell[].gate)):
            if not cell[].input:
                result.initial = BoundedExit[
                    Optional[PublishReport], InvalidationError, 0
                ].failure(.expected(InvalidationError.input_consumed()))
                return result^
            input = cell[].input.take()
        result.batch = input^.normalize(row^, cell[].operations.recipes)
        if result.batch.value().size() == 0:
            result.retire()
            result.initial = BoundedExit[
                Optional[PublishReport], InvalidationError, 0
            ].success(None)
            return result^
    except error:
        result.retire()
        result.initial = BoundedExit[
            Optional[PublishReport], InvalidationError, 0
        ].failure(.expected(InvalidationError.from_memory(error^)))
        return result^
    try:
        result.acquisition = cell[].order._engine.acquire(PositiveWeight(1))
    except error:
        result.retire()
        result.initial = BoundedExit[
            Optional[PublishReport], InvalidationError, 0
        ].failure(_admission(error^))
    return result^


def invalidate[
    I: InvalidationInput, R: HasMemory
](
    engine: PreparedInvalidationRegistry,
    order: Semaphore,
    operations: InvalidationOperations,
    var input: I,
) -> Effect[Optional[PublishReport], InvalidationError, R]:
    try:
        var recipes = operations.recipes.try_clone()
        var request = (
            recipes.reserve[Request[I]]()
            .initialize(
                Request[I](
                    BlockingSpinLock(),
                    engine.try_clone(),
                    order.try_clone(),
                    operations.try_clone(),
                    input^,
                )
            )
            .share()
        )
        return Effect[
            Optional[PublishReport], InvalidationError, R
        ].pending_bounded[
            SharedSlot[Request[I]], OrderedInvalidation, 0, start[I, R], _memory
        ](
            request^, recipes
        )
    except error:
        return .refused(error^, _memory)
