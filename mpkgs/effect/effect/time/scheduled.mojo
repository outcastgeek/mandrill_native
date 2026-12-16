"""Lazy retry/repeat with one cursor, retained exit, and settled wait at a time."""
from std.builtin.rebind import rebind_var
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, Exit, HasMemory, _GraphState
from ..memory.storage import PreparedMemory, MemoryError, Reservation
from ..core.outcome import (
    CleanupRecord,
    CleanupFailure,
    ReadyCleanup,
    Defect,
    LibraryDefect,
    FailureReason,
    Finalization,
    PrimaryOutcome,
    Refusal,
    ProviderFailure,
)
from ..runtime.poll import (
    PendingOperation,
    ComposedOperation,
    _poll_operation,
    RunContext,
    ContinuationAcknowledgment,
)
from .schedule import Duration, HasClock, Schedule, ScheduleError, elapsed_in
from .jitter import JitteredSchedule
from .random import HasRandom, UnitInterval
from .policies.core import TypedSchedule, TypedScheduleDecision
from .policies.sampling import ScheduleSampling


trait ScheduledEnvironment(Deinitable, HasClock, HasMemory):
    """Own the same services/memory across polls, preserving their identities.

    Retain owners; never erase a borrowed R origin to manufacture this value.
    """

    def retain(self) raises MemoryError -> Self:
        ...


def _refusal[E: Movable & Deinitable](error: MemoryError) -> FailureReason[E]:
    return FailureReason[E].refused(Refusal.from_memory(error))


def _schedule_defect(error: ScheduleError) -> Defect:
    match error.code:
        case ScheduleError.InvalidSchedulePolicy:
            return Defect.library(
                LibraryDefect.InvalidSchedulePolicy, code=error.code
            )
        case ScheduleError.ClockDeadlineOverflow:
            return Defect.library(
                LibraryDefect.ClockDeadlineOverflow, code=error.code
            )
        case _:
            return Defect.library(
                LibraryDefect.ScheduleCountOverflow, code=error.code
            )


from .policies.failure import _decision_failure


@fieldwise_init
struct _Capture[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment,
    Policy: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var recipe: Effect[Self.A, Self.E, Self.R]
    var schedule: Self.Policy
    var retry_failure: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: recipe constructors validate captures before their erasure.
        require_owned_capture[Effect[Self.A, Self.E, Self.R]]()
        require_owned_capture[Self.Policy]()


struct _Iteration[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    Env: ScheduledEnvironment,
    Wait: PendingOperation,
    wait: def(Duration, mut Env) thin -> Wait,
    on_memory: def(MemoryError) thin -> ErrorType,
    Policy: Movable & Deinitable,
    clone: def(Policy) thin raises MemoryError -> Policy,
    advance: def(
        Policy, Exit[Value, ErrorType], mut Env, Duration
    ) thin -> _PolicyStep[Policy],
](ComposedOperation, UnsafeAuditedCapture):
    """Run source attempts with the parent context and retain exits across waits.

    Wait factories run only after Continue. Accepted waits must settle before
    terminal delivery. A success acknowledgment lives until the next source poll
    boundary or wait registration, so clock advancement observes new timers.
    The source must be reusable or create fresh inputs.
    """

    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    comptime SourceAcknowledgment = Self.A if conforms_to(
        Self.A, ContinuationAcknowledgment
    ) else NoneType
    var _recipe: Optional[Effect[Self.A, Self.ErrorType, Self.Env]]
    var _environment: Optional[Self.Env]
    var _state: Optional[_GraphState[Self.A, Self.ErrorType, Self.Env]]
    var _previous: Optional[Exit[Self.A, Self.ErrorType]]
    var _wait: Optional[Self.Wait]
    var _acknowledgment: Optional[Self.Wait.A]
    var _source_acknowledgment: Optional[Self.SourceAcknowledgment]
    var _decision_slot: Optional[Reservation[CleanupRecord[Self.ErrorType]]]
    var _initial_failure: Optional[Self.E]
    var _schedule: Optional[Self.Policy]
    var _started: Duration
    var _retry: Bool
    var _stage: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the cursor borrows the retained recipe/R until retirement.
        # Validate every application payload hidden behind its owning headers.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.ErrorType]()
        require_owned_capture[Self.Env]()
        require_owned_capture[Self.Wait]()
        require_owned_capture[Self.Wait.A]()
        require_owned_capture[Self.Policy]()

    def __init__(
        out self, var schedule: Optional[Self.Policy], retry_failure: Bool
    ):
        comptime assert (
            Self.Wait.E == Self.E
        ), "scheduled waits must preserve FailureReason[E]"
        self._recipe = None
        self._environment = None
        self._state = None
        self._previous = None
        self._wait = None
        self._acknowledgment = None
        self._source_acknowledgment = None
        self._decision_slot = None
        self._initial_failure = None
        self._schedule = schedule^
        self._started = Duration()
        self._retry = retry_failure
        self._stage = 0

    def __deinit__(deinit self):
        # Cursor borrows recipe/R. The driver owns accepted wait settlement.
        _ = self._state^
        _ = self._wait^
        _ = self._acknowledgment^
        _ = self._source_acknowledgment^

    def _release_acknowledgments(mut self):
        self._acknowledgment = None
        self._source_acknowledgment = None

    @staticmethod
    def create(
        capture: _Capture[Self.A, Self.ErrorType, Self.Env, Self.Policy],
        mut environment: Self.Env,
        context: RunContext,
    ) -> Self:
        var operation = Self(None, capture.retry_failure)
        try:
            operation._schedule = Self.clone(capture.schedule)
        except error:
            operation._initial_failure = FailureReason[Self.ErrorType].expected(
                Self.on_memory(error)
            )
            return operation^
        try:
            var cleanup = context.cleanup_memory(environment.memory())
            var decision_slot = cleanup.reserve[CleanupRecord[Self.ErrorType]]()
            var recipe = capture.recipe.try_clone_shared()
            var retained = environment.retain()
            if not retained.memory().same_backing(environment.memory()):
                operation._initial_failure = _refusal[Self.ErrorType](
                    MemoryError(MemoryError.InvalidLayout)
                )
                return operation^
            operation._started = retained.clock().now()
            operation._recipe = recipe^
            operation._environment = retained^
            operation._decision_slot = decision_slot^
            operation._state = _GraphState[Self.A, Self.ErrorType, Self.Env]()
        except error:
            operation._initial_failure = FailureReason[Self.ErrorType].expected(
                Self.on_memory(error)
            )
        return operation^

    @staticmethod
    def _no_success(value: Self.A) -> Bool:
        return False

    @staticmethod
    def _expected_failure(reason: Self.E) -> Bool:
        return reason.is_expected()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def request_interrupt(mut self):
        if self._state:
            self._state.value()._request_interrupt()
        if self._wait:
            self._wait.value().request_interrupt()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        """Settle nested accepted ownership before publishing driver loss."""
        self._stage = 3
        if self._state and self._recipe and self._environment:
            var settled = self._state.value()._unsafe_settle_driver_loss(
                self._recipe.value(), self._environment.value()
            )
            self._state = None
            if case .some(var reason) = settled^:
                self._release_acknowledgments()
                return reason^
        if self._wait:
            var reason = self._wait.value().settle_driver_loss()
            self._wait = None
            self._previous = None
            self._release_acknowledgments()
            return rebind_var[Self.E](reason^)
        self._release_acknowledgments()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self._stage == 3:
            return None
        if self._initial_failure:
            self._stage = 3
            return Exit[Self.A, Self.ErrorType].failure(
                self._initial_failure.take()
            )
        if not self._recipe or not self._environment:
            self._stage = 3
            return Exit[Self.A, Self.ErrorType].failure(self.driver_lost())
        if self._stage == 2:
            if not self._wait:
                self._stage = 3
                return Exit[Self.A, Self.ErrorType].failure(self.driver_lost())
            var slept = _poll_operation(self._wait.value(), context)
            if not slept:
                return None
            self._wait = None
            try:
                var acknowledgment = slept.take().take()
                self._acknowledgment = acknowledgment^
            except reason:
                self._stage = 3
                self._previous = None
                return Exit[Self.A, Self.ErrorType].failure(
                    rebind_var[Self.E](reason^)
                )
            comptime if conforms_to(Self.A, ContinuationAcknowledgment):
                # This explicit role acknowledges continuation progress. Keep
                # it until successor registration/poll; ordinary A still retires
                # before the next attempt, matching Rust discard_after_sleep.
                if self._previous:
                    var previous = self._previous.take()
                    try:
                        var acknowledgment = previous^.take()
                        self._source_acknowledgment = rebind_var[
                            Self.SourceAcknowledgment
                        ](acknowledgment^)
                    except reason:
                        _ = reason^
            else:
                self._previous = None
            self._state = _GraphState[Self.A, Self.ErrorType, Self.Env]()
            self._stage = 0
            return None
        if self._stage == 0:
            # A previously accepted source must keep polling through cancellation
            # until its pending work and cleanup settle. The graph gates new work.
            if not self._state:
                self._stage = 3
                return Exit[Self.A, Self.ErrorType].failure(self.driver_lost())
            var prior_suspension = context._native_suspension
            context._native_suspension = False
            var completed = self._state.value()._unsafe_poll(
                self._recipe.value(), self._environment.value(), context
            )
            var suspended = context._native_suspension
            context._native_suspension = prior_suspension or suspended
            if not completed:
                if suspended:
                    self._release_acknowledgments()
                return None
            self._previous = completed.take()
            self._state = None
            self._stage = 1
        var selected = self._previous.value().is_success()
        if self._retry:
            selected = self._previous.value().visit[Bool](
                Self._no_success, Self._expected_failure
            )
        if not selected:
            self._stage = 3
            self._release_acknowledgments()
            return self._previous.take()
        var decision = Self.advance(
            self._schedule.value(),
            self._previous.value(),
            self._environment.value(),
            self._started,
        )
        if decision.capacity:
            var error = decision.capacity.take()
            var failure = FailureReason[Self.ErrorType].expected(
                Self.on_memory(error)
            )
            self._stage = 3
            self._previous = None
            self._release_acknowledgments()
            return Exit[Self.A, Self.ErrorType].failure(failure^)
        if decision.defect:
            var error = decision.defect.take()
            self._stage = 3
            self._release_acknowledgments()
            if not self._decision_slot:
                return Exit[Self.A, Self.ErrorType].failure(self.driver_lost())
            return _decision_failure(
                self._previous.take(), self._decision_slot.take(), error^
            )
        if not decision.next:
            self._stage = 3
            self._release_acknowledgments()
            return self._previous.take()
        if context.interrupted():
            # Rust decides first: Stop preserves the prior expected failure.
            # Only a continuing policy would start a new cancellable wait.
            self._stage = 3
            self._previous = None
            self._release_acknowledgments()
            return Exit[Self.A, Self.ErrorType].failure(self.cancelled())
        self._schedule = decision.next.take()
        self._wait = Self.wait(decision.delay, self._environment.value())
        self._release_acknowledgments()
        self._stage = 2
        return None


struct _PolicyStep[Policy: Movable & Deinitable](Movable):
    var next: Optional[Self.Policy]
    var delay: Duration
    var defect: Optional[Defect]
    var capacity: Optional[MemoryError]

    def __init__(
        out self,
        var next: Optional[Self.Policy],
        delay: Duration,
        var defect: Optional[Defect],
        var capacity: Optional[MemoryError] = None,
    ):
        self.next = next^
        self.delay = delay
        self.defect = defect^
        self.capacity = capacity^


def _clone_schedule(policy: Schedule) raises MemoryError -> Schedule:
    return policy.try_clone()


def _clone_jitter(
    policy: JitteredSchedule,
) raises MemoryError -> JitteredSchedule:
    return policy.try_clone()


def _advance_schedule[
    A: Movable & Deinitable, E: Movable & Deinitable, R: ScheduledEnvironment
](
    schedule: Schedule,
    previous: Exit[A, E],
    mut environment: R,
    started: Duration,
) -> _PolicyStep[Schedule]:
    var decision = schedule.step_in(environment, started)
    if case .some(error) = decision.invalid():
        return _PolicyStep[Schedule](None, Duration(), _schedule_defect(error))
    if case .some(step) = decision.continued():
        return _PolicyStep[Schedule](step.next, step.delay, None)
    return _PolicyStep[Schedule](None, Duration(), None)


def _advance_jitter[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasRandom,
](
    schedule: JitteredSchedule,
    previous: Exit[A, E],
    mut environment: R,
    started: Duration,
) -> _PolicyStep[JitteredSchedule]:
    try:
        var decision = schedule.step_in(environment, started)
        if case .some(error) = decision.invalid():
            return _PolicyStep[JitteredSchedule](
                None, Duration(), _schedule_defect(error)
            )
        if case .some(step) = decision.continued():
            return _PolicyStep[JitteredSchedule](step.next, step.delay, None)
        return _PolicyStep[JitteredSchedule](None, Duration(), None)
    except defect:
        return _PolicyStep[JitteredSchedule](None, Duration(), defect^)


def _build[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment,
    Wait: PendingOperation,
    wait: def(Duration, mut R) thin -> Wait,
    on_memory: def(MemoryError) thin -> E,
    Policy: Movable & Deinitable,
    clone: def(Policy) thin raises MemoryError -> Policy,
    advance: def(Policy, Exit[A, E], mut R, Duration) thin -> _PolicyStep[
        Policy
    ],
](
    var program: Effect[A, E, R],
    var schedule: Policy,
    retry_failure: Bool,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where (Wait.E == FailureReason[E]):
    comptime Capture = _Capture[A, E, R, Policy]
    comptime Operation = _Iteration[
        A, E, R, Wait, wait, on_memory, Policy, clone, advance
    ]
    var retained = program._try_clone_preserving_refusal(construction)
    return Effect[A, E, R].pending_reason[
        Capture, Operation, Operation.create, on_memory
    ](Capture(retained^, schedule^, retry_failure), construction)


def retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment,
    Wait: PendingOperation,
    wait: def(Duration, mut R) thin -> Wait,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    schedule: Schedule,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where (Wait.E == FailureReason[E]):
    """Retry expected failures while the schedule permits; source stays cold.

    Root retention uses construction storage and may refuse immediately. Run
    admission/R retention use invocation R. Classify once at the outer runner.
    The program transfers into this constructor, including on refusal.
    """
    return _build[
        A,
        E,
        R,
        Wait,
        wait,
        on_memory,
        Schedule,
        _clone_schedule,
        _advance_schedule[A, E, R],
    ](program^, schedule, True, construction)


def repeat[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment,
    Wait: PendingOperation,
    wait: def(Duration, mut R) thin -> Wait,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    schedule: Schedule,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where (Wait.E == FailureReason[E]):
    """Consume a reusable source and repeat successes while permitted.

    Every nonsuccess reason bypasses recurrence. Construction can refuse root
    retention before callbacks; runtime work and wait admission resolve from R.
    """
    return _build[
        A,
        E,
        R,
        Wait,
        wait,
        on_memory,
        Schedule,
        _clone_schedule,
        _advance_schedule[A, E, R],
    ](program^, schedule, False, construction)


def retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasRandom,
    Wait: PendingOperation,
    wait: def(Duration, mut R) thin -> Wait,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    schedule: JitteredSchedule,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where (Wait.E == FailureReason[E]):
    """Retry expected failures while the schedule permits; source stays cold.

    Root retention uses construction storage and may refuse immediately. Run
    admission/R retention use invocation R. Classify once at the outer runner.
    The program transfers into this constructor, including on refusal.
    """
    return _build[
        A,
        E,
        R,
        Wait,
        wait,
        on_memory,
        JitteredSchedule,
        _clone_jitter,
        _advance_jitter[A, E, R],
    ](program^, schedule, True, construction)


def repeat[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasRandom,
    Wait: PendingOperation,
    wait: def(Duration, mut R) thin -> Wait,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    schedule: JitteredSchedule,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where (Wait.E == FailureReason[E]):
    """Consume a reusable source and repeat successes while permitted.

    Every nonsuccess reason bypasses recurrence. Construction can refuse root
    retention before callbacks; runtime work and wait admission resolve from R.
    """
    return _build[
        A,
        E,
        R,
        Wait,
        wait,
        on_memory,
        JitteredSchedule,
        _clone_jitter,
        _advance_jitter[A, E, R],
    ](program^, schedule, False, construction)


def _clone_typed[
    I: Movable & Deinitable, O: Movable & Deinitable, S: ScheduleSampling
](policy: TypedSchedule[I, O, S]) raises MemoryError -> TypedSchedule[I, O, S]:
    if case .some(var error) = policy.construction_error():
        raise error^
    return policy.try_clone()


def _selected_sample[
    S: ScheduleSampling, R: ScheduledEnvironment
](mut environment: R) raises Defect -> Optional[UnitInterval]:
    return S.sample(environment)


def _typed_decide[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    S: ScheduleSampling,
    R: ScheduledEnvironment,
    sample: def(mut R) thin raises Defect -> Optional[UnitInterval],
](
    policy: TypedSchedule[I, O, S],
    input: I,
    mut environment: R,
    started: Duration,
) -> _PolicyStep[TypedSchedule[I, O, S]]:
    comptime Policy = TypedSchedule[I, O, S]
    var elapsed: Duration
    try:
        elapsed = elapsed_in(environment, started)
    except error:
        return _PolicyStep[Policy](None, Duration(), _schedule_defect(error))
    var sampled: Optional[UnitInterval]
    try:
        sampled = sample(environment)
    except defect:
        return _PolicyStep[Policy](None, Duration(), defect^)
    var decision: TypedScheduleDecision[I, O, S]
    try:
        decision = policy.step_checked(input, elapsed, sampled)
    except error:
        return _PolicyStep[Policy](None, Duration(), None, error^)
    try:
        var output, continuation = decision^.take()
        _ = output^
        if continuation:
            var delay, next = continuation.take()
            return _PolicyStep[Policy](next^, delay, None)
        return _PolicyStep[Policy](None, Duration(), None)
    except defect:
        return _PolicyStep[Policy](None, Duration(), defect^)


def _advance_typed_retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment,
    O: Movable & Deinitable,
    S: ScheduleSampling,
    sample: def(mut R) thin raises Defect -> Optional[UnitInterval],
](
    policy: TypedSchedule[E, O, S],
    previous: Exit[A, E],
    mut environment: R,
    started: Duration,
) -> _PolicyStep[TypedSchedule[E, O, S]]:
    comptime Policy = TypedSchedule[E, O, S]

    def failed(
        reason: FailureReason[E],
    ) {policy, mut environment, started} -> _PolicyStep[Policy]:
        def expected(
            error: E,
        ) {policy, mut environment, started} -> _PolicyStep[Policy]:
            return _typed_decide[E, O, S, R, sample](
                policy, error, environment, started
            )

        return reason.visit(
            expected,
            lambda (error: Refusal) -> _PolicyStep[Policy]: _PolicyStep[Policy](
                None, Duration(), None
            ),
            lambda () -> _PolicyStep[Policy]: _PolicyStep[Policy](
                None, Duration(), None
            ),
            lambda (error: ProviderFailure) -> _PolicyStep[Policy]: _PolicyStep[
                Policy
            ](None, Duration(), None),
            lambda (error: Defect) -> _PolicyStep[Policy]: _PolicyStep[Policy](
                None, Duration(), None
            ),
            lambda (error: Finalization[E]) -> _PolicyStep[Policy]: _PolicyStep[
                Policy
            ](None, Duration(), None),
        )

    return previous.visit(
        lambda (value: A) -> _PolicyStep[Policy]: _PolicyStep[Policy](
            None, Duration(), None
        ),
        failed,
    )


def _advance_typed_repeat[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment,
    O: Movable & Deinitable,
    S: ScheduleSampling,
    sample: def(mut R) thin raises Defect -> Optional[UnitInterval],
](
    policy: TypedSchedule[A, O, S],
    previous: Exit[A, E],
    mut environment: R,
    started: Duration,
) -> _PolicyStep[TypedSchedule[A, O, S]]:
    comptime Policy = TypedSchedule[A, O, S]

    def succeeded(
        value: A,
    ) {policy, mut environment, started} -> _PolicyStep[Policy]:
        return _typed_decide[A, O, S, R, sample](
            policy, value, environment, started
        )

    return previous.visit(
        succeeded,
        lambda (reason: FailureReason[E]) -> _PolicyStep[Policy]: _PolicyStep[
            Policy
        ](None, Duration(), None),
    )


def retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment,
    Wait: PendingOperation,
    wait: def(Duration, mut R) thin -> Wait,
    on_memory: def(MemoryError) thin -> E,
    O: Movable & Deinitable,
    S: ScheduleSampling,
](
    var program: Effect[A, E, R],
    var schedule: TypedSchedule[E, O, S],
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where (
    Wait.E == FailureReason[E] and not S.requires_random
):
    """Run typed decisions against the actual borrowed E from each selected attempt.
    """
    return _build[
        A,
        E,
        R,
        Wait,
        wait,
        on_memory,
        TypedSchedule[E, O, S],
        _clone_typed[E, O, S],
        _advance_typed_retry[A, E, R, O, S, _selected_sample[S, R]],
    ](program^, schedule^, True, construction)


def repeat[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment,
    Wait: PendingOperation,
    wait: def(Duration, mut R) thin -> Wait,
    on_memory: def(MemoryError) thin -> E,
    O: Movable & Deinitable,
    S: ScheduleSampling,
](
    var program: Effect[A, E, R],
    var schedule: TypedSchedule[A, O, S],
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where (
    Wait.E == FailureReason[E] and not S.requires_random
):
    """Run typed decisions against the actual borrowed A from each selected attempt.
    """
    return _build[
        A,
        E,
        R,
        Wait,
        wait,
        on_memory,
        TypedSchedule[A, O, S],
        _clone_typed[A, O, S],
        _advance_typed_repeat[A, E, R, O, S, _selected_sample[S, R]],
    ](program^, schedule^, False, construction)


def retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasRandom,
    Wait: PendingOperation,
    wait: def(Duration, mut R) thin -> Wait,
    on_memory: def(MemoryError) thin -> E,
    O: Movable & Deinitable,
    S: ScheduleSampling,
](
    var program: Effect[A, E, R],
    var schedule: TypedSchedule[E, O, S],
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where (
    Wait.E == FailureReason[E] and S.requires_random
):
    """Run typed decisions against the actual borrowed E from each selected attempt.
    """
    return _build[
        A,
        E,
        R,
        Wait,
        wait,
        on_memory,
        TypedSchedule[E, O, S],
        _clone_typed[E, O, S],
        _advance_typed_retry[A, E, R, O, S, _selected_sample[S, R]],
    ](program^, schedule^, True, construction)


def repeat[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasRandom,
    Wait: PendingOperation,
    wait: def(Duration, mut R) thin -> Wait,
    on_memory: def(MemoryError) thin -> E,
    O: Movable & Deinitable,
    S: ScheduleSampling,
](
    var program: Effect[A, E, R],
    var schedule: TypedSchedule[A, O, S],
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where (
    Wait.E == FailureReason[E] and S.requires_random
):
    """Run typed decisions against the actual borrowed A from each selected attempt.
    """
    return _build[
        A,
        E,
        R,
        Wait,
        wait,
        on_memory,
        TypedSchedule[A, O, S],
        _clone_typed[A, O, S],
        _advance_typed_repeat[A, E, R, O, S, _selected_sample[S, R]],
    ](program^, schedule^, False, construction)
