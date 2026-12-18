"""Capture an evaluator's original graph exit without replacing its capacity policy."""
from .errors import ReactiveQueryError
from .evaluator import QueryEvaluator
from ...core.computation import Effect, HasMemory, Exit, _GraphState
from ...core.outcome import Outcome, FailureReason, Refusal, _Failure, Defect
from ...core.defect import LibraryDefect
from ...memory.storage import MemoryError
from ...runtime.poll import ComposedOperation, RunContext


struct CaptureEvaluation[
    AType: Movable & Deinitable, Domain: Movable & Deinitable, R: HasMemory
](ComposedOperation):
    comptime A = Exit[Self.AType, Self.Domain]
    comptime E = FailureReason[ReactiveQueryError]
    var _program: Effect[Self.AType, Self.Domain, Self.R]
    var _graph: _GraphState[Self.AType, Self.Domain, Self.R]
    var _unsafe_env: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var _loss_context: RunContext
    var _done: Bool

    def __init__(
        out self,
        *,
        var program: Effect[Self.AType, Self.Domain, Self.R],
        unsafe_env: Pointer[Self.R, MutUnsafeUntrackedOrigin],
        var context: RunContext,
    ):
        # Only the enclosing Effect's private pending cursor creates this value.
        # That cursor pins its actual R through poll/loss/destruction, exactly as
        # the existing scope.finalization graph adapter; no R owner escapes it.
        self._program = program^
        self._graph = _GraphState[Self.AType, Self.Domain, Self.R]()
        self._unsafe_env = unsafe_env
        self._loss_context = context^
        self._done = False

    def __deinit__(deinit self):
        _ = self._graph^
        _ = self._loss_context^
        _ = self._program^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self._graph._request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._done:
            return None
        var observed = self._graph._unsafe_poll(
            self._program, self._unsafe_env[], context
        )
        if not observed:
            return None
        self._done = True
        var outcome = observed.take()
        # A completed compound failure remains data. A bare runtime capacity
        # refusal with no evaluator mapper is native.try_run's infrastructure
        # error, rather than a fabricated application-domain error.
        if not self._program._on_memory and outcome.is_failure():
            ref reason = outcome._arm[
                _Failure[FailureReason[Self.Domain]]
            ].error
            if reason._arm.isa[Refusal]():
                ref refused = reason._arm[Refusal]
                if refused.code != 0 and not refused.has_source_cause():
                    return Outcome[Self.A, Self.E].failure(
                        Self.E.expected(
                            ReactiveQueryError.memory(
                                MemoryError(
                                    refused.code,
                                    refused.requested_bytes,
                                    refused.available_bytes,
                                )
                            )
                        )
                    )
        context._preserve_terminal_success = True
        return Outcome[Self.A, Self.E].success(outcome^)

    def settle_driver_loss(mut self) -> Self.E:
        if not self._done:
            self._graph._request_interrupt()
            self._loss_context.request_cancel()
            var settled = self._graph._unsafe_settle_acquisition_driver_loss(
                self._program, self._unsafe_env[], self._loss_context
            )
            _ = settled^
            self._done = True
        return self.driver_lost()


def start_evaluation[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    evaluator: QueryEvaluator[A, E, R], mut environment: R, context: RunContext
) raises MemoryError -> CaptureEvaluation[A, E, R]:
    # The pending node and its output/operation rows are already admitted.
    var loss = RunContext()
    loss.mask_depth = context.mask_depth
    loss.trace = context.trace.try_clone()
    if case .some(ref frames) = context._work_frames:
        loss._work_frames = frames.try_clone()
    if case .some(ref frames) = context._cleanup_frames:
        loss._cleanup_frames = frames.try_clone()
    if case .some(ref bank) = context._root_cancellations:
        loss._root_cancellations = bank.try_clone()
    if case .some(ref bank) = context._child_cancellations:
        loss._child_cancellations = bank.try_clone()
    var program = evaluator.call()
    return CaptureEvaluation[A, E, R](
        program=program^,
        unsafe_env=Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=environment))
        ),
        context=loss^,
    )
