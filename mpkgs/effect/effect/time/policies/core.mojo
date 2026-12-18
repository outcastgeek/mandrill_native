"""Reusable typed schedules with checked R-selected stored policy ownership."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from std.builtin.rebind import rebind_var
from ...core.outcome import Outcome, Defect, LibraryDefect
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ..schedule import Duration, GrowthFactor, Schedule, ScheduleError
from ..random import UnitInterval
from .sampling import ScheduleSampling, Deterministic


def _counter_defect(error: ScheduleError) -> Defect:
    if error.code == ScheduleError.ClockDeadlineOverflow:
        return Defect.library(LibraryDefect.ClockDeadlineOverflow)
    if error.code == ScheduleError.ScheduleCountOverflow:
        return Defect.library(LibraryDefect.ScheduleCountOverflow)
    return Defect.library(LibraryDefect.InvalidSchedulePolicy)


struct TypedSchedule[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    S: ScheduleSampling = Deterministic,
](Movable, UnsafeAuditedCapture):
    """One uniform typed policy retaining a checked reusable capture.

    Stop is success(output, None); Continue includes (delay, next policy).
    Invalid decisions retain Defect. Physical admission failures remain distinct
    in step_checked; step maps only those failures to ProviderCapacityFull.
    """

    var _counter: Optional[Schedule]
    var _owner: Optional[SharedErasedLease]
    var _memory: Optional[PreparedMemory]
    var _step: Optional[
        def(
            SharedErasedLease,
            Self.I,
            Duration,
            Optional[UnitInterval],
            PreparedMemory,
            Pointer[UInt8, MutUnsafeUntrackedOrigin],
        ) thin raises MemoryError -> NoneType
    ]
    var _refusal: Optional[MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Typed construction validates C before erasure and installs its exact
        # shim. Cloning can only retain an already checked owner/shim pair.
        require_owned_capture[Self.I]()
        require_owned_capture[Self.O]()
        require_owned_capture[Self.S]()

    def __init__[
        C: Movable & Deinitable,
        step: def(
            C, Self.I, Duration, Optional[UnitInterval], PreparedMemory
        ) thin raises MemoryError -> TypedScheduleDecision[
            Self.I, Self.O, Self.S
        ],
    ](out self, var memory: PreparedMemory, var owner: SharedSlot[C]):
        require_owned_capture[C]()
        Self.audit_capture()
        self._counter = None
        self._owner = owner^.erase()
        self._memory = memory^
        self._step = Self._invoke[C, step]
        self._refusal = None

    def __init__(out self, var error: MemoryError):
        self._counter = None
        self._owner = None
        self._memory = None
        self._step = None
        self._refusal = error^

    def __init__(out self, counter: Schedule):
        comptime assert Self.O == UInt, "counter schedule output must be UInt"
        Self.audit_capture()
        self._counter = counter
        self._owner = None
        self._memory = None
        self._step = None
        self._refusal = None

    def __init__(out self, *, clone: Self) raises MemoryError:
        self._counter = clone._counter
        self._refusal = clone._refusal.copy()
        self._step = clone._step
        self._owner = None
        self._memory = None
        if clone._owner:
            self._owner = clone._owner.value().try_clone()
            self._memory = clone._memory.value().try_clone()

    @staticmethod
    def _invoke[
        C: Movable & Deinitable,
        step: def(
            C, Self.I, Duration, Optional[UnitInterval], PreparedMemory
        ) thin raises MemoryError -> TypedScheduleDecision[
            Self.I, Self.O, Self.S
        ],
    ](
        owner: SharedErasedLease,
        input: Self.I,
        elapsed: Duration,
        sample: Optional[UnitInterval],
        memory: PreparedMemory,
        result: Pointer[UInt8, MutUnsafeUntrackedOrigin],
    ) raises MemoryError -> NoneType:
        # This constructor-paired shim is the sole writer of the caller's
        # initialized Optional[Decision]. The private pointer exists only for
        # this synchronous call and is never given to the user callback. Keeping
        # it out of the stored function type breaks recursive callback layout;
        # public captures, inputs and decisions remain statically checked.
        result.unsafe_bitcast[
            Optional[TypedScheduleDecision[Self.I, Self.O, Self.S]]
        ]()[] = step(
            owner._unsafe_data().unsafe_bitcast[C]()[],
            input,
            elapsed,
            sample,
            memory,
        )
        return None

    @staticmethod
    def new_checked[
        C: Movable & Deinitable,
        step: def(
            C, Self.I, Duration, Optional[UnitInterval], PreparedMemory
        ) thin raises MemoryError -> TypedScheduleDecision[
            Self.I, Self.O, Self.S
        ],
    ](memory: PreparedMemory, var capture: C) raises MemoryError -> Self:
        """Retain C and its next-state bank before publishing an erased policy.
        """
        require_owned_capture[C]()
        Self.audit_capture()
        var selected = memory.try_clone()
        var owner = memory.reserve[C]().initialize(capture^).share()
        return Self.__init__[C, step](selected^, owner^)

    @staticmethod
    def new_with_storage[
        C: Movable & Deinitable,
        step: def(
            C, Self.I, Duration, Optional[UnitInterval], PreparedMemory
        ) thin raises MemoryError -> TypedScheduleDecision[
            Self.I, Self.O, Self.S
        ],
    ](memory: PreparedMemory, var capture: C) -> Self:
        """Construct a cold stored policy or preserve its exact physical refusal.
        """
        try:
            return Self.new_checked[C, step](memory, capture^)
        except error:
            return Self.refused(error^)

    @staticmethod
    def refused(var error: MemoryError) -> Self:
        return Self(error^)

    def construction_error(self) -> Optional[MemoryError]:
        return self._refusal.copy()

    def try_clone(self) raises MemoryError -> Self:
        """Retain the same policy; refusal leaves the original usable."""
        return Self(clone=self)

    @staticmethod
    def counter(policy: Schedule) -> Self:
        return Self(policy)

    @staticmethod
    def recurs(count: UInt) -> Self:
        return Self.counter(Schedule.recurs(count))

    @staticmethod
    def spaced(delay: Duration) -> Self:
        return Self.counter(Schedule.spaced(delay))

    @staticmethod
    def exponential(initial: Duration, factor: GrowthFactor) -> Self:
        return Self.counter(Schedule.exponential(initial, factor))

    def step_checked(
        self,
        input: Self.I,
        elapsed: Duration,
        sample: Optional[UnitInterval] = None,
    ) raises MemoryError -> TypedScheduleDecision[Self.I, Self.O, Self.S]:
        """Borrow input once; the caller supplies any selected random sample."""
        comptime Decision = TypedScheduleDecision[Self.I, Self.O, Self.S]
        if self._refusal:
            raise self._refusal.value().copy()
        if self._counter:
            comptime if Self.O == UInt:
                var decided = self._counter.value().step()
                if case .some(output) = decided.stopped():
                    return Decision.stop(rebind_var[Self.O](output))
                if case .some(current) = decided.continued():
                    return Decision.success(
                        (
                            rebind_var[Self.O](current.output),
                            Optional(
                                (current.delay, Self.counter(current.next))
                            ),
                        )
                    )
                if case .some(error) = decided.invalid():
                    return Decision.failure(_counter_defect(error))
            return Decision.failure(
                Defect.library(LibraryDefect.MissingScheduleRecipe)
            )
        if Bool(self._step) and Bool(self._owner) and Bool(self._memory):
            var result: Optional[
                TypedScheduleDecision[Self.I, Self.O, Self.S]
            ] = None
            # The paired shim writes this exact live stack slot before return;
            # exceptions leave None and unwind it normally. Nothing escapes.
            var output = Pointer[UInt8, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=result))
            )
            _ = self._step.value()(
                self._owner.value(),
                input,
                elapsed,
                sample,
                self._memory.value(),
                output,
            )
            return result.take()
        return Decision.failure(
            Defect.library(LibraryDefect.MissingScheduleRecipe)
        )

    def step(
        self,
        input: Self.I,
        elapsed: Duration,
        sample: Optional[UnitInterval] = None,
    ) -> TypedScheduleDecision[Self.I, Self.O, Self.S]:
        try:
            return self.step_checked(input, elapsed, sample)
        except error:
            return TypedScheduleDecision[Self.I, Self.O, Self.S].failure(
                Defect.library(LibraryDefect.ProviderCapacityFull)
            )


struct TypedScheduleDecision[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    S: ScheduleSampling = Deterministic,
](Movable):
    """An owned Stop/Continue/Invalid result with a nominal recursive boundary.

    The nominal result lets a policy's thin step signature refer to its next
    policy without eagerly resolving a recursive tuple alias. The result owns
    its next policy inline; no box or additional allocation is introduced.
    """

    comptime Payload = Tuple[
        Self.O, Optional[Tuple[Duration, TypedSchedule[Self.I, Self.O, Self.S]]]
    ]
    var _outcome: Outcome[Self.Payload, Defect]

    def __init__(out self, var outcome: Outcome[Self.Payload, Defect]):
        self._outcome = outcome^

    @staticmethod
    def success(var payload: Self.Payload) -> Self:
        return Self(Outcome[Self.Payload, Defect].success(payload^))

    @staticmethod
    def stop(var output: Self.O) -> Self:
        """Construct Stop without requiring a typed Optional at every call."""
        var next: Optional[
            Tuple[Duration, TypedSchedule[Self.I, Self.O, Self.S]]
        ] = None
        return Self(Outcome[Self.Payload, Defect].success((output^, next^)))

    @staticmethod
    def failure(var defect: Defect) -> Self:
        return Self(Outcome[Self.Payload, Defect].failure(defect^))

    def is_success(self) -> Bool:
        return self._outcome.is_success()

    def is_failure(self) -> Bool:
        return self._outcome.is_failure()

    def visit[
        B: Movable, Success: def(Self.Payload) -> B, Failure: def(Defect) -> B
    ](self, success: Success, failure: Failure,) -> B:
        return self._outcome.visit(success, failure)

    def take(deinit self) raises Defect -> Self.Payload:
        return self._outcome^.take()
