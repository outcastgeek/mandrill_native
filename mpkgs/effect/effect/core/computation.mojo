"""Typed lazy recipes and an iterative, physically admitted execution kernel.

Capture adapters pair a concrete layout with its invocation and destructor.  A
recipe's chain owns its nodes; retirement detaches each link before destroying
it, so destruction does not recurse with graph depth.
"""
from std.memory import Pointer
from std.atomic import Atomic
from std.builtin.rebind import rebind_var
from ..memory.storage import (
    PreparedMemory,
    HasMemory,
    MemoryError,
    ErasedLease,
    Reservation,
    SharedSlot,
    SlotLease,
)
from .infallible import Infallible
from .outcome import (
    Outcome,
    FailureReason,
    FailurePolicy,
    Refusal,
    Defect,
    LibraryDefect,
    Finalization,
    PrimaryOutcome,
    classify,
    ErrorMapAdmission,
    RuntimeErrorMapTarget,
    CleanupCustody,
)
from ..runtime.poll import (
    RunContext,
    PendingOperation,
    ComposedOperation,
    _poll_operation,
    _ContinuationBorrow,
)
from ..runtime.prepared_protocol import Description, PreparedGraphWitness, Ready
from ..runtime.prepared_bind import PreparedSyncBind
from ..runtime.prepared_then_bind import PreparedThenBind
from ..runtime.prepared_successor import _SuccessorCell
from std.reflection import get_linkage_name
from ..runtime.native_context import (
    FutureFactory,
    OnceFutureFactory,
    _NativeFactory,
)
from ..runtime.trace import TraceContext, SharedAnnotations
from ..services.telemetry import TelemetryText, LogLevel, HasLogger, HasTracer
from ..time.schedule import HasClock
from ..memory.frames import RunFrames
from ..memory._step_frames import _PreparedStepFrames
from ..memory.layout import MemoryLayout
from ..memory.admission import BoundedFailureReason, BoundedExit
from .capture import require_owned_capture, UnsafeAuditedCapture
from ..http.transport import HasHttpTransport
from ..http.construction import HttpResponseContext, FetchFailure
from ..http.request import HttpRequest

comptime Exit[A: Movable & Deinitable, E: Movable & Deinitable] = Outcome[
    A, FailureReason[E]
]


@fieldwise_init
struct _OptionCapture[A: Movable & Deinitable, C: Movable & Deinitable](
    Movable
):
    var value: Optional[Self.A]
    var missing: Self.C

    def into_parts(deinit self) -> Tuple[Optional[Self.A], Self.C]:
        return (self.value^, self.missing^)


@inline(.always)
def _lift[
    A: Movable & Deinitable, E: Movable & Deinitable
](var value: Outcome[A, E]) -> Exit[A, E]:
    try:
        return Exit[A, E].success(value^.take())
    except error:
        return Exit[A, E].failure(FailureReason[E].expected(error^))


@inline(.always)
def _cancel_success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var exit: Exit[A, E], context: RunContext) -> Exit[A, E]:
    try:
        var value = exit^.take()
        if context.interrupted() and not context._preserve_terminal_success:
            return Exit[A, E].failure(FailureReason[E].interrupted())
        return Exit[A, E].success(value^)
    except reason:
        return Exit[A, E].failure(reason^)


@inline(.always)
def _refused[
    A: Movable & Deinitable, E: Movable & Deinitable
](error: MemoryError) -> Exit[A, E]:
    return Exit[A, E].failure(
        FailureReason[E].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )
    )


@inline(.always)
def _capacity_exit[
    A: Movable & Deinitable, E: Movable & Deinitable
](map_error: def(MemoryError) thin -> E, error: MemoryError) -> Exit[A, E]:
    return Exit[A, E].failure(FailureReason[E].expected(map_error(error)))


@inline(.always)
def _capacity_exit[
    A: Movable & Deinitable, E: Movable & Deinitable
](map_error: Optional[def(MemoryError) thin -> E], error: MemoryError) -> Exit[
    A, E
]:
    return Exit[A, E].failure(_capacity_reason[E](map_error, error))


@inline(.always)
def _capacity_reason[
    E: Movable & Deinitable
](
    map_error: Optional[def(MemoryError) thin -> E], error: MemoryError
) -> FailureReason[E]:
    if case .some(mapper) = map_error:
        return FailureReason[E].expected(mapper(error))
    return FailureReason[E].refused(
        Refusal(error.requested, error.available, 0, error.code)
    )


@inline(.always)
def _classify_capacity[
    E: Movable & Deinitable, P: FailurePolicy
](
    map_error: Optional[def(MemoryError) thin -> E],
    error: MemoryError,
    policy: P,
) -> E where (P.E == E):
    if case .some(mapper) = map_error:
        return mapper(error)
    return rebind_var[E](
        policy.refusal(Refusal(error.requested, error.available, 0, error.code))
    )


@fieldwise_init
struct CompositionRefusal[P: Movable & Deinitable](Movable):
    var error: MemoryError
    var source: Self.P

    def into_parts(deinit self) -> Tuple[MemoryError, Self.P]:
        return (self.error^, self.source^)


struct _PreparedGraphRecipe[D: Description](Movable, UnsafeAuditedCapture):
    var graph: Optional[Self.D]
    var claimed: Atomic[Int64]
    var on_consumed: Optional[def() thin -> Self.D.Error]

    def __init__(
        out self,
        var graph: Self.D,
        on_consumed: Optional[def() thin -> Self.D.Error],
    ):
        self.graph = graph^
        self.claimed = Atomic[Int64](0)
        self.on_consumed = on_consumed

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.D]()


@fieldwise_init
struct _PreparedGraphOperation[D: Description](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Self.D.Value
    comptime E = FailureReason[Self.D.Error]
    var owner: Optional[ErasedLease]
    var running: Optional[Self.D.Operation]
    var initial: Optional[Self.E]
    var done: Bool

    def __deinit__(deinit self):
        _ = self.running^
        _ = self.owner^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.D]()
        require_owned_capture[Self.D.Admission]()
        require_owned_capture[Self.D.Operation]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.D.Error]()
        require_owned_capture[Self.D.Environment]()

    @staticmethod
    def _start(
        var owner: ErasedLease,
        var admission: Self.D.Admission,
        mut environment: Self.D.Environment,
        context: RunContext,
    ) -> Self:
        comptime assert (
            Self.D.Operation.A == Self.A
        ), "prepared operation success role must equal description Value"
        comptime assert Self.D.Operation.E == Self.E, (
            "prepared operation error role must equal description"
            " FailureReason[Error]"
        )
        var recipe = owner._unsafe_data().unsafe_bitcast[
            _PreparedGraphRecipe[Self.D]
        ]()
        var expected = Int64(0)
        if not recipe[].claimed.compare_exchange(expected, 1):
            var reason = Self.E.defected(
                Defect.library(LibraryDefect.WorkflowConsumed)
            )
            if recipe[].on_consumed:
                reason = Self.E.expected(recipe[].on_consumed.value()())
            _ = owner._unsafe_data()
            return Self(owner^, None, reason^, False)
        var description = recipe[].graph.take()
        var operation = description^.start(admission^, environment, context)
        _ = owner._unsafe_data()
        return Self(owner^, operation^, None, False)

    @staticmethod
    def make(
        description: StoredPreparedGraphDescription[Self.D],
        mut environment: Self.D.Environment,
        context: RunContext,
    ) raises MemoryError -> Self:
        var memory = context.work_memory(environment.memory())
        var owner = description._owner._unsafe_try_clone_shared()
        var admission: Self.D.Admission
        try:
            admission = Self.D.admit(memory, environment, context)
        except reason:
            return Self(owner^, None, reason^, False)
        return Self._start(owner^, admission^, environment, context)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.initial:
            self.done = True
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        if context.interrupted():
            self.running.value().request_interrupt()
        var result = self.running.value().poll(context)
        if result:
            self.done = True
            self.running = None
            return rebind_var[Outcome[Self.A, Self.E]](result.take())
        return None

    def request_interrupt(mut self):
        if self.running:
            self.running.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        self.done = True
        if self.initial:
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        if self.running:
            var result = self.running.value().settle_driver_loss_outcome()
            self.running = None
            return rebind_var[Outcome[Self.A, Self.E]](result^)
        return Outcome[Self.A, Self.E].failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var result = self.settle_driver_loss_outcome()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()


struct StoredPreparedGraphDescription[D: Description](Description):
    comptime Value = Self.D.Value
    comptime Error = Self.D.Error
    comptime Environment = Self.D.Environment
    comptime Admission = Self.D.Admission
    comptime Operation = _PreparedGraphOperation[Self.D]
    var _owner: ErasedLease

    def __init__(out self, *, var unsafe_owner: ErasedLease):
        self._owner = unsafe_owner^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.D]()

    @staticmethod
    def admit(
        memory: PreparedMemory,
        environment: Self.Environment,
        context: RunContext,
    ) raises FailureReason[Self.Error] -> Self.Admission:
        return Self.D.admit(memory, environment, context)

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.Environment,
        context: RunContext,
    ) -> Self.Operation:
        return Self.Operation._start(
            self._owner^, admission^, environment, context
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._owner._unsafe_try_clone_shared())

    def lower(
        deinit self,
        construction: EffectConstruction[Self.Error, Self.Environment],
    ) -> Effect[Self.Value, Self.Error, Self.Environment]:
        return Effect[
            Self.Value, Self.Error, Self.Environment
        ].pending_reason_with_storage[
            Self, Self.Operation, Self.Operation.make
        ](
            construction, self^
        )


struct PreparedSyncDescription[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Description):
    """Constructor-paired callback ownership lowered without running its body.
    """

    comptime Value = Self.A
    comptime Error = Self.E
    comptime Environment = Self.R
    comptime Admission = NoneType
    comptime Leaf = Ready[Self, Self.A, Self.E, Self.R, Self._execute]
    comptime Operation = Self.Leaf.Operation
    var _owner: ErasedLease
    var _invoke: def(
        Pointer[UInt8, MutUntrackedOrigin], mut Self.R
    ) thin -> Outcome[Self.A, Self.E]

    def __init__(
        out self,
        *,
        var unsafe_owner: ErasedLease,
        unsafe_invoke: def(
            Pointer[UInt8, MutUntrackedOrigin], mut Self.R
        ) thin -> Outcome[Self.A, Self.E],
    ):
        self._owner = unsafe_owner^
        self._invoke = unsafe_invoke

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        # The private lowering constructor pairs the exact owner with invoke.

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_owner=self._owner._unsafe_try_clone_shared(),
            unsafe_invoke=self._invoke,
        )

    def _call(self, mut environment: Self.R) -> Outcome[Self.A, Self.E]:
        return self._invoke(self._owner._unsafe_data(), environment)

    @staticmethod
    def _execute(
        var capture: Self, mut environment: Self.R
    ) -> Exit[Self.A, Self.E]:
        return _lift(capture._call(environment))

    @staticmethod
    def admit(
        memory: PreparedMemory, environment: Self.R, context: RunContext
    ) raises FailureReason[Self.E] -> NoneType:
        return None

    def start(
        deinit self,
        var admission: NoneType,
        mut environment: Self.R,
        context: RunContext,
    ) -> Self.Operation:
        var leaf = Self.Leaf(self^)
        return leaf^.start(admission, environment, context)

    def lower(
        deinit self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Effect[Self.A, Self.E, Self.R]:
        return Effect[Self.A, Self.E, Self.R]._lower_reserved_description(
            construction, self^
        )


@fieldwise_init
struct _ReservedSyncBind[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    X: Movable & Deinitable,
    R: HasMemory,
    F: Movable & Deinitable,
    G: Movable & Deinitable,
    callback_pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(F, var A) thin -> G,
    next: def(G, mut R) thin -> Outcome[B, X],
    map_error: def(var E) thin -> X,
    on_capacity: def(MemoryError) thin -> X,
](Movable, UnsafeAuditedCapture):
    var left: PreparedSyncDescription[Self.A, Self.E, Self.R]
    var factory_capture: Self.F

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.X]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.G]()

    def apply(self, mut environment: Self.R) -> Outcome[Self.B, Self.X]:
        var reservation: Reservation[Self.G]
        try:
            var memory = Self.callback_pool(environment)
            reservation = memory.reserve[Self.G]()
        except error:
            return Outcome[Self.B, Self.X].failure(Self.on_capacity(error))
        var value: Self.A
        try:
            value = self.left._call(environment).take()
        except error:
            return Outcome[Self.B, Self.X].failure(Self.map_error(error^))
        var callback = reservation^.initialize(
            Self.factory(self.factory_capture, value^)
        )
        return Self.next(callback.value(), environment)


@fieldwise_init
struct _StoredBindCapture[C: Movable & Deinitable, E: Movable & Deinitable](
    Movable
):
    var value: Self.C
    var on_memory: Optional[def(MemoryError) thin -> Self.E]


@fieldwise_init
struct _RefusedRecipe[E: Movable & Deinitable]:
    var map_error: Optional[def(MemoryError) thin -> Self.E]
    var error: MemoryError


@inline(.always)
def _reserve_step[
    T: Movable & Deinitable, R: HasMemory
](
    fallback: Optional[PreparedMemory],
    env: R,
) raises MemoryError -> Reservation[T]:
    if case .some(ref selected) = fallback:
        return selected.reserve[T]()
    return env.memory().reserve[T]()


@inline(.always)
def _reserve_step[
    T: Movable & Deinitable, R: HasMemory
](
    fallback: Optional[PreparedMemory],
    env: R,
    mut context: RunContext,
) raises MemoryError -> Reservation[T]:
    if case .some(frames) = context._unsafe_step_frames:
        var accepted = frames[].take[T]()
        if accepted:
            return accepted.take()
    return _reserve_step[T](fallback, env)


@inline(.always)
def _forward_failure[
    A: Movable & Deinitable, B: Movable & Deinitable, E: Movable & Deinitable
](var source: Exit[A, E]) -> Exit[B, E]:
    try:
        _ = source^.take()
    except reason:
        return Exit[B, E].failure(reason^)
    return _refused[B, E](MemoryError(MemoryError.InvalidLayout))


@inline(.always)
def _replace_exit[
    A: Movable & Deinitable, E: Movable & Deinitable
](var owner: ErasedLease, var exit: Exit[A, E]) -> ErasedLease:
    # SAFETY: the caller retains the constructor-paired exact Exit layout and
    # unique owner. Taking then writing leaves the destructor witness unchanged.
    var pointer = owner._unsafe_data().unsafe_bitcast[Exit[A, E]]()
    _ = pointer.unsafe_take_pointee()
    pointer.unsafe_write(exit^)
    return owner^


@inline(.always)
def _root_refusal_exit[
    A: Movable & Deinitable, E: Movable & Deinitable
](var exit: Exit[A, E],) -> Exit[A, E]:
    try:
        _ = exit^.take()
    except reason:
        return Exit[A, E].failure(reason^)
    return _refused[A, E](MemoryError(MemoryError.InvalidLayout))


struct _Once[C: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var claim: Atomic[Int64]
    var value: Optional[Self.C]

    @inline(.always)
    def __init__(out self, var value: Self.C):
        self.claim = Atomic[Int64](0)
        self.value = value^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: graph constructors validate application payloads before
        # erasure. Native pointers refer only to retained owned slots or to a
        # parent recipe whose cursor is retired before its owning graph.
        require_owned_capture[Self.C]()


@fieldwise_init
struct _Pending(Movable, UnsafeAuditedCapture):
    var frame: ErasedLease
    var poll: def(
        Pointer[UInt8, MutUntrackedOrigin], mut RunContext
    ) thin -> Optional[ErasedLease]
    var settle_loss: def(Pointer[UInt8, MutUntrackedOrigin]) thin -> Optional[
        ErasedLease
    ]
    var interrupt: def(Pointer[UInt8, MutUntrackedOrigin]) thin -> None

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: graph constructors validate application payloads before
        # erasure. Native pointers refer only to retained owned slots or to a
        # parent recipe whose cursor is retired before its owning graph.
        pass


@fieldwise_init
struct _PendingFrame[Op: PendingOperation, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var operation: Self.Op
    var output: Optional[Reservation[Exit[Self.Op.A, Self.E]]]
    var refused_root: Optional[RunContext]
    var preserve_terminal_loss: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The operation and its reserved terminal payload remain owned across
        # suspension; auditing Op alone does not cover its associated A or E.
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.Op.A]()
        require_owned_capture[Self.E]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        if case .some(ref closing) = self.refused_root:
            var borrow = _ContinuationBorrow(closing, context)
            var result = _poll_operation(self.operation, closing)
            _ = borrow^
            return result^
        return _poll_operation(self.operation, context)

    @inline(.always)
    def exit(
        self, var value: Exit[Self.Op.A, Self.E], context: RunContext
    ) -> Exit[Self.Op.A, Self.E]:
        if self.refused_root:
            return _root_refusal_exit(value^)
        return _cancel_success(value^, context)


struct _Transition(Movable, UnsafeAuditedCapture):
    var value: Optional[ErasedLease]
    var branch: Optional[ErasedLease]
    var refusal: Optional[MemoryError]
    var pending: Optional[_Pending]
    var root_reject: Optional[def(var ErasedLease) thin -> ErasedLease]

    def __init__(
        out self,
        var value: Optional[ErasedLease],
        var branch: Optional[ErasedLease],
        var refusal: Optional[MemoryError],
        var pending: Optional[_Pending],
        root_reject: Optional[def(var ErasedLease) thin -> ErasedLease] = None,
    ):
        self.value = value^
        self.branch = branch^
        self.refusal = refusal^
        self.pending = pending^
        self.root_reject = root_reject

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: graph constructors validate application payloads before
        # erasure. Native pointers refer only to retained owned slots or to a
        # parent recipe whose cursor is retired before its owning graph.
        pass


def _reject_storage_root[
    A: Movable & Deinitable, E: Movable & Deinitable
](var owner: ErasedLease) -> ErasedLease:
    # SAFETY: the producer supplies its exact constructor-paired Exit layout.
    # Existing failure custody transfers unchanged, with no new admission.
    var pointer = owner._unsafe_data().unsafe_bitcast[Exit[A, E]]()
    if pointer[].is_failure():
        return owner^
    return _replace_exit[A, E](
        owner^, _refused[A, E](MemoryError(MemoryError.InvalidLayout))
    )


@inline(.always)
def _typed_transition[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    var value: Optional[ErasedLease],
    var branch: Optional[ErasedLease],
    var refusal: Optional[MemoryError],
    var pending: Optional[_Pending],
) -> _Transition:
    return _Transition(
        value^, branch^, refusal^, pending^, _reject_storage_root[A, E]
    )


@fieldwise_init
struct _RunFrame[R: HasMemory](Movable, UnsafeAuditedCapture):
    var graph: Optional[ErasedLease]
    var entry: Pointer[_Node[Self.R], MutUntrackedOrigin]
    var resume: Optional[Pointer[_Node[Self.R], MutUntrackedOrigin]]
    var previous: Optional[ErasedLease]
    var refuse: Optional[
        def(
            var ErasedLease, MemoryError, mut Self.R
        ) thin -> Outcome[ErasedLease, MemoryError]
    ]
    var needs_prepare: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: graph constructors validate application payloads before
        # erasure. Native pointers refer only to retained owned slots or to a
        # parent recipe whose cursor is retired before its owning graph.
        pass


def _retire_frames[R: HasMemory](var stack: Optional[ErasedLease]):
    while stack:
        var owner = stack.take()
        var frame = owner._unsafe_data().unsafe_bitcast[_RunFrame[R]]()
        if frame[].previous:
            stack = frame[].previous.take()
        else:
            stack = None
        _ = owner^


@fieldwise_init
struct _ErrorMapState[
    A: Movable & Deinitable, E: Movable & Deinitable, capacity: Int
](Movable, UnsafeAuditedCapture):
    var targets: ErrorMapAdmission[Self.E, max(Self.capacity, 0)]
    var output: Optional[Reservation[Exit[Self.A, Self.E]]]
    var cleanup: Optional[PreparedMemory]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: graph constructors validate application payloads before
        # erasure. Native pointers refer only to retained owned slots or to a
        # parent recipe whose cursor is retired before its owning graph.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _ErrorMapCapture[C: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var demand: Int
    var value: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()


@fieldwise_init
struct _ZipState[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var left: Optional[Self.A]
    var output: Optional[ErasedLease]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the invocation owns its left value and admitted pair output.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _Admission(Movable, UnsafeAuditedCapture):
    var node: Int
    var value: Optional[ErasedLease]
    var next: Optional[ErasedLease]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: graph constructors validate application payloads before
        # erasure. Native pointers refer only to retained owned slots or to a
        # parent recipe whose cursor is retired before its owning graph.
        pass


def _unsafe_retire_admissions(var head: Optional[ErasedLease]):
    """Retire a constructor-verified list of admitted control records."""
    while head:
        var owner = head.take()
        var record = owner._unsafe_data().unsafe_bitcast[_Admission]()
        if record[].next:
            head = record[].next.take()
        else:
            head = None
        _ = owner^


@fieldwise_init
struct _Node[R: HasMemory](Movable, UnsafeAuditedCapture):
    # Only instructions that ignore the capture argument omit its lease.
    var capture: Optional[ErasedLease]
    var invoke: def(
        Pointer[UInt8, MutUntrackedOrigin],
        var Optional[ErasedLease],
        var Optional[ErasedLease],
        mut Self.R,
        mut RunContext,
        Optional[PreparedMemory],
    ) thin -> _Transition
    var next: Optional[ErasedLease]
    var imported: Bool
    var prepare: Optional[
        def(
            Optional[Pointer[UInt8, MutUntrackedOrigin]],
            mut Self.R,
            PreparedMemory,
            PreparedMemory,
        ) thin -> Outcome[ErasedLease, MemoryError]
    ]
    var mask_delta: Int
    var validate_output: Optional[
        def(PreparedMemory) thin raises MemoryError -> None
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: graph constructors validate application payloads before
        # erasure. Native pointers refer only to retained owned slots or to a
        # parent recipe whose cursor is retired before its owning graph.
        pass


struct _RecipeRoot[R: HasMemory](Movable, UnsafeAuditedCapture):
    var _unsafe_head: Optional[ErasedLease]
    var _unsafe_tail: Optional[Pointer[_Node[Self.R], MutUntrackedOrigin]]
    var _needs_prepare: Bool

    def __init__(
        out self,
        *,
        var unsafe_head: ErasedLease,
        unsafe_tail: Optional[Pointer[_Node[Self.R], MutUntrackedOrigin]],
        needs_prepare: Bool = True,
    ):
        """Unsafe: head/tail must describe one constructor-verified Node chain.
        """
        self._unsafe_head = unsafe_head^
        self._unsafe_tail = unsafe_tail
        self._needs_prepare = needs_prepare

    def __deinit__(deinit self):
        _unsafe_retire_nodes[Self.R](self._unsafe_head^)

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: graph constructors validate application payloads before
        # erasure. Native pointers refer only to retained owned slots or to a
        # parent recipe whose cursor is retired before its owning graph.
        pass


def _unsafe_retire_nodes[R: HasMemory](var current: Optional[ErasedLease]):
    """Retire a constructor-verified node chain and its imported roots."""
    while current:
        var owner = current.take()
        var node = owner._unsafe_data().unsafe_bitcast[_Node[R]]()
        if node[].next:
            current = node[].next.take()
        else:
            current = None
        if node[].imported and node[].capture:
            var captured = node[].capture.take()
            # SAFETY: only _materialize installs imported=True, paired with
            # this exact SharedSlot root capture and _invoke_import adapter.
            var shared = captured^.unsafe_take[SharedSlot[_RecipeRoot[R]]]()
            var unique = shared^.into_inner()
            if unique:
                var root = unique.take()
                if root._unsafe_head:
                    var head = root._unsafe_head.take()
                    if root._unsafe_tail:
                        root._unsafe_tail.value()[].next = current^
                    current = head^
                # The root now owns no head; its destructor cannot recurse.
        _ = owner^


@fieldwise_init
struct _ProvidedRecipe[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var program: Effect[Self.A, Self.E, Self.R]
    var environment: Self.R

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Effect[Self.A, Self.E, Self.R]]()
        require_owned_capture[Self.R]()


struct _ProvidedOperation[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory & Deinitable,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var _program: Pointer[
        Effect[Self.A, Self.ErrorType, Self.R], ImmUntrackedOrigin
    ]
    var _environment: Optional[Self.R]
    var _failure: Optional[Self.E]
    var _state: _GraphState[Self.A, Self.ErrorType, Self.R]
    var _loss_context: Optional[RunContext]

    def __init__(
        out self,
        *,
        unsafe_program: Pointer[
            Effect[Self.A, Self.ErrorType, Self.R], ImmUntrackedOrigin
        ],
        var environment: Optional[Self.R],
        var failure: Optional[Self.E],
        var loss_context: Optional[RunContext] = None,
    ):
        self._program = unsafe_program
        self._environment = environment^
        self._failure = failure^
        self._state = _GraphState[Self.A, Self.ErrorType, Self.R]()
        self._loss_context = loss_context^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the pending node retains its recipe capture until this cursor
        # retires; every invocation owns its separately cloned environment.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.ErrorType]()
        require_owned_capture[Self.R]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self._failure:
            return Exit[Self.A, Self.ErrorType].failure(self._failure.take())
        return self._state._unsafe_poll(
            self._program[], self._environment.value(), context
        )

    def request_interrupt(mut self):
        self._state._request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        if self._environment:
            if self._loss_context:
                # Retain selected frame/trace authorities while matching the
                # canonical lost-driver context: stop business continuations;
                # lexical graph masks still protect accepted cleanup.
                self._loss_context.value().mask_depth = 0
                self._loss_context.value().request_cancel()
                var reason = self._state._unsafe_settle_driver_loss(
                    self._program[],
                    self._environment.value(),
                    self._loss_context.value(),
                )
                if reason:
                    return reason.take()
                return self.driver_lost()
            var reason = self._state._unsafe_settle_driver_loss(
                self._program[], self._environment.value()
            )
            if reason:
                return reason.take()
        return self.driver_lost()

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.ErrorType]:
        """Preserve a terminal acquisition through a provided-R boundary."""
        if self._failure:
            return Exit[Self.A, Self.ErrorType].failure(self._failure.take())
        if self._environment:
            var settled: Optional[Exit[Self.A, Self.ErrorType]]
            if self._loss_context:
                self._loss_context.value().mask_depth = 0
                self._loss_context.value().request_cancel()
                settled = self._state._unsafe_settle_acquisition_driver_loss(
                    self._program[],
                    self._environment.value(),
                    self._loss_context.value(),
                )
            else:
                settled = self._state._unsafe_settle_acquisition_driver_loss(
                    self._program[], self._environment.value()
                )
            if settled:
                return settled.take()
        return Exit[Self.A, Self.ErrorType].failure(self.driver_lost())


trait EffectIterator(Deinitable, Movable):
    """An owning finite or application-controlled iterator for sequential Effects.
    """

    comptime Item: Movable & Deinitable

    def next(mut self) -> Optional[Self.Item]:
        ...


@fieldwise_init
struct _StoredPendingCapture[
    C: Movable & Deinitable,
    Op: PendingOperation,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var value: Self.C
    var on_memory: Optional[def(MemoryError) thin -> Self.E]
    var factory: def(
        Self.C, mut Self.R, RunContext
    ) thin raises MemoryError -> Self.Op

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.E]()
        # factory is a typed thin address; Op/R are roles, not captured owners.


@fieldwise_init
struct _StoredPendingOnceCapture[
    C: Movable & Deinitable,
    Op: PendingOperation,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var value: _Once[Self.C]
    var on_memory: Optional[def(MemoryError) thin -> Self.E]
    var factory: def(
        var Self.C, mut Self.R, RunContext
    ) thin raises MemoryError -> Self.Op

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.E]()
        # factory is a typed thin address; Op/R are roles, not captured owners.


@fieldwise_init
struct _DirectPendingCapture[
    C: Movable & Deinitable,
    Op: PendingOperation,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var value: Self.C
    var factory: def(Self.C, mut Self.R, RunContext) thin -> Self.Op
    var on_memory: def(MemoryError) thin -> Self.E
    var poll: def(
        Pointer[UInt8, MutUntrackedOrigin], mut RunContext
    ) thin -> Optional[ErasedLease]
    var settle_loss: def(Pointer[UInt8, MutUntrackedOrigin]) thin -> Optional[
        ErasedLease
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.E]()
        # Remaining fields are typed thin addresses without captured owners.


struct EffectConstruction[E: Movable & Deinitable, R: HasMemory](
    HasMemory, UnsafeAuditedCapture
):
    """Retain explicitly selected construction storage and its capacity mapper.
    """

    var _storage: PreparedMemory
    var _on_memory: def(MemoryError) thin -> Self.E

    @inline(.always)
    def __init__(
        out self,
        var storage: PreparedMemory,
        on_memory: def(MemoryError) thin -> Self.E,
    ):
        self._storage = storage^
        self._on_memory = on_memory

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: the capability owns its memory handle and a thin mapper;
        # R is a static role and no environment value is retained here.
        require_owned_capture[Self.E]()

    @staticmethod
    @inline(.always)
    def from_environment(
        environment: Self.R,
        on_memory: def(MemoryError) thin -> Self.E,
    ) raises MemoryError -> Self:
        """Retain the construction region selected by the environment."""
        return Self(environment.memory().try_clone(), on_memory)

    @staticmethod
    @inline(.always)
    def from_selected_environment[
        select: def(Self.R) thin raises MemoryError -> PreparedMemory,
    ](
        environment: Self.R,
        on_memory: def(MemoryError) thin -> Self.E,
    ) raises MemoryError -> Self:
        """Call a typed selector once; retain exactly its chosen owned region.
        """
        return Self(select(environment), on_memory)

    @inline(.always)
    def memory(ref self) -> ref[self] PreparedMemory:
        """Borrow the selected region for ordinary Effect constructors."""
        return self._storage

    @staticmethod
    @inline(.always)
    def from_pool(
        pool: PreparedMemory, on_memory: def(MemoryError) thin -> Self.E
    ) raises MemoryError -> Self:
        return Self(pool.try_clone(), on_memory)

    def build_for_environment[
        A: Movable & Deinitable,
        Outer: HasMemory,
        C: Movable & Deinitable,
        build: def(var C, EffectConstruction[Self.E, Outer]) thin -> Effect[
            A, Self.E, Outer
        ],
    ](self, var capture: C) -> Effect[A, Self.E, Outer]:
        require_owned_capture[C]()
        var selected: EffectConstruction[Self.E, Outer]
        try:
            selected = EffectConstruction[Self.E, Outer](
                self._storage.try_clone(), self._on_memory
            )
        except error:
            return Effect[A, Self.E, Outer].refused(error^, self._on_memory)
        return build(capture^, selected)

    def retain_effect(self) -> Effect[Self, Self.E, Self.R]:
        var retained: Self
        try:
            retained = self.try_clone()
        except error:
            return Effect[Self, Self.E, Self.R].refused(error^, self._on_memory)
        return Effect[Self, Self.E, Self.R]._leaf_with_storage[
            Self, Self._retain
        ](self, retained^)

    @staticmethod
    def _retain(value: Self, mut env: Self.R) -> Outcome[Self, Self.E]:
        try:
            return Outcome[Self, Self.E].success(value.try_clone())
        except error:
            return Outcome[Self, Self.E].failure(value.capacity_error(error))

    @inline(.always)
    def capacity_error(self, error: MemoryError) -> Self.E:
        return self._on_memory(error)

    @inline(.always)
    def capture[
        T: Movable & Deinitable
    ](self, var value: T) raises MemoryError -> SharedSlot[T]:
        """Admit an audited immutable capture in the selected physical region.
        """
        require_owned_capture[T]()
        return self._storage.reserve[T]().initialize(value^).share()

    @inline(.always)
    def try_clone(self) raises MemoryError -> Self:
        return Self(self._storage.try_clone(), self._on_memory)

    @inline(.always)
    def with_capacity[
        E2: Movable & Deinitable
    ](
        self,
        on_memory: def(MemoryError) thin -> E2,
    ) raises MemoryError -> EffectConstruction[E2, Self.R]:
        return EffectConstruction[E2, Self.R](
            self._storage.try_clone(), on_memory
        )


struct Effect[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    """An owned, reusable lazy recipe with terminal types A/E and environment R.

    Construction storage retains captures; each run obtains intermediate value
    storage from that run's R. Business callbacks execute only during run.
    """

    comptime Value = Self.A
    comptime Error = Self.E
    comptime Environment = Self.R

    var _unsafe_head: Optional[ErasedLease]
    var _unsafe_tail: Optional[Pointer[_Node[Self.R], MutUntrackedOrigin]]
    var _unsafe_retained: Optional[SharedSlot[_RecipeRoot[Self.R]]]
    var _refusal: Optional[MemoryError]
    var _on_memory: Optional[def(MemoryError) thin -> Self.E]
    var _unsafe_cleanup_bound: Int
    var _unsafe_prepared_owner: Optional[ErasedLease]
    var _unsafe_prepared_identity: StaticString
    var _unsafe_reserved_node: Optional[
        Pointer[_Node[Self.R], MutUntrackedOrigin]
    ]
    var _unsafe_reserved_invoke: Optional[
        def(
            Pointer[UInt8, MutUntrackedOrigin], mut Self.R
        ) thin -> Outcome[Self.A, Self.E]
    ]
    var _needs_prepare: Bool

    @inline(.always)
    def __init__(
        out self, on_memory: Optional[def(MemoryError) thin -> Self.E] = None
    ):
        self._unsafe_head = None
        self._unsafe_tail = None
        self._unsafe_retained = None
        self._refusal = MemoryError(MemoryError.InvalidLayout)
        self._on_memory = on_memory
        self._unsafe_cleanup_bound = 0
        self._unsafe_prepared_owner = None
        self._unsafe_prepared_identity = ""
        self._unsafe_reserved_node = None
        self._unsafe_reserved_invoke = None
        self._needs_prepare = False

    @inline(.always)
    def __init__(out self, on_memory: def(MemoryError) thin -> Self.E):
        self = Self(Optional[def(MemoryError) thin -> Self.E](on_memory))

    @staticmethod
    @inline(.always)
    def refused(
        var error: MemoryError,
        on_memory: Optional[def(MemoryError) thin -> Self.E] = None,
    ) -> Self:
        """Retain construction refusal without invoking a business callback."""
        var result = Self(on_memory)
        result._refusal = error^
        return result^

    @staticmethod
    @inline(.always)
    def refused(
        var error: MemoryError, on_memory: def(MemoryError) thin -> Self.E
    ) -> Self:
        return Self.refused(
            error^, Optional[def(MemoryError) thin -> Self.E](on_memory)
        )

    @inline(.always)
    def _set_refusal(mut self, var error: MemoryError):
        """Retire unreachable construction storage and retain its refusal."""
        _unsafe_retire_nodes[Self.R](self._unsafe_head^)
        self._unsafe_head = None
        self._unsafe_tail = None
        self._unsafe_retained = None
        self._unsafe_prepared_owner = None
        self._unsafe_prepared_identity = ""
        self._unsafe_cleanup_bound = 0
        self._unsafe_reserved_node = None
        self._unsafe_reserved_invoke = None
        self._needs_prepare = False
        self._refusal = error^

    def __deinit__(deinit self):
        _unsafe_retire_nodes[Self.R](self._unsafe_head^)

    @inline(.always)
    def construction_error(self) -> Optional[MemoryError]:
        """Read the original construction refusal without consuming the recipe.
        """
        return self._refusal.copy()

    @inline(.always)
    def _take_recipe_head(deinit self) -> Optional[ErasedLease]:
        """Internal: materialized private wrapper transfers its owned chain."""
        return self._unsafe_head^

    def _unsafe_entry(
        self,
    ) -> Optional[Pointer[_Node[Self.R], MutUntrackedOrigin]]:
        """Borrow raw topology while retaining the recipe and its verified layout.
        """
        if self._unsafe_head:
            return (
                self._unsafe_head.value()
                ._unsafe_data()
                .unsafe_bitcast[_Node[Self.R]]()
            )
        if case .some(ref retained) = self._unsafe_retained:
            if case .some(ref head) = retained.value()._unsafe_head:
                return head._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
        return None

    def _has_prepare(self) -> Bool:
        if self._needs_prepare:
            return True
        if case .some(tail) = self._unsafe_tail:
            if tail[].validate_output or tail[].prepare:
                return True
        if case .some(ref retained) = self._unsafe_retained:
            if retained.value()._needs_prepare:
                return True
        return False

    @staticmethod
    def _validate_output_layout(memory: PreparedMemory) raises MemoryError:
        memory._validate_slot_layout[Exit[Self.A, Self.E]]()

    def try_clone_recipe(
        mut self, mut storage: PreparedMemory
    ) raises MemoryError -> Self:
        """Retain immutable graph ownership without cloning captures or work.

        The first retain physically admits one root in construction storage.
        Refusal leaves this recipe valid. An existing inline refusal raises its
        original MemoryError. Subsequent clones increment checked ownership;
        concurrent runs borrow the same read-only topology.
        """
        if case .some(ref error) = self._refusal:
            raise error.copy()
        if self._unsafe_prepared_owner:
            var prepared = Self(self._on_memory)
            prepared._unsafe_prepared_owner = (
                self._unsafe_prepared_owner.value()._unsafe_try_clone_shared()
            )
            prepared._unsafe_prepared_identity = self._unsafe_prepared_identity
            prepared._refusal = None
            prepared._unsafe_cleanup_bound = -1
            return prepared^
        if not self._unsafe_retained and self._unsafe_head:
            var needs_prepare = self._has_prepare()
            var slot = storage.reserve[_RecipeRoot[Self.R]]()
            var head = self._unsafe_head.take()
            var root = (
                slot
                ^.initialize(
                    _RecipeRoot[Self.R](
                        unsafe_head=head^,
                        unsafe_tail=self._unsafe_tail,
                        needs_prepare=needs_prepare,
                    )
                ).share()
            )
            self._unsafe_tail = None
            self._unsafe_retained = root^
            self._needs_prepare = needs_prepare
        var result = Self(self._on_memory)
        result._unsafe_cleanup_bound = self._unsafe_cleanup_bound
        result._unsafe_reserved_node = self._unsafe_reserved_node
        result._unsafe_reserved_invoke = self._unsafe_reserved_invoke
        result._needs_prepare = self._has_prepare()
        if self._refusal:
            result._refusal = self._refusal.value().copy()
            return result^
        if self._unsafe_retained:
            result._unsafe_retained = self._unsafe_retained.value().try_clone()
            result._refusal = None
        return result^

    def _try_clone_preserving_refusal(
        mut self, mut storage: PreparedMemory
    ) raises MemoryError -> Self:
        """Retain a child recipe or copy only its inert refusal and mapper."""
        if case .some(ref error) = self._refusal:
            return Self.refused(error.copy(), self._on_memory)
        return self.try_clone_recipe(storage)

    def try_clone_shared(self) raises MemoryError -> Self:
        """Retain an already-promoted root, preserving an inert lazy refusal."""
        var result = Self(self._on_memory)
        result._unsafe_cleanup_bound = self._unsafe_cleanup_bound
        result._unsafe_reserved_node = self._unsafe_reserved_node
        result._unsafe_reserved_invoke = self._unsafe_reserved_invoke
        result._needs_prepare = self._has_prepare()
        if self._refusal:
            result._refusal = self._refusal.value().copy()
            return result^
        if self._unsafe_prepared_owner:
            result._unsafe_prepared_owner = (
                self._unsafe_prepared_owner.value()._unsafe_try_clone_shared()
            )
            result._unsafe_prepared_identity = self._unsafe_prepared_identity
            result._refusal = None
            result._unsafe_cleanup_bound = -1
            return result^
        if not self._unsafe_retained:
            raise MemoryError(MemoryError.InvalidLayout)
        result._unsafe_retained = self._unsafe_retained.value().try_clone()
        result._refusal = None
        return result^

    def _materialize(mut self, storage: PreparedMemory):
        if self._unsafe_prepared_owner:
            self._set_refusal(MemoryError(MemoryError.UnsupportedRunContract))
        if self._refusal:
            self._materialize_refused(storage)
            return
        if not self._unsafe_retained:
            return
        try:
            var slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[
                SharedSlot[_RecipeRoot[Self.R]]
            ]()
            var root = self._unsafe_retained.take()
            var root_needs_prepare = root.value()._needs_prepare
            var held = capture_slot^.initialize(root^)._unsafe_erase()
            var owner = (
                slot
                ^.initialize(
                    _Node[Self.R](
                        held^, Self._invoke_import, None, True, None, 0, None
                    )
                )._unsafe_erase()
            )
            self._unsafe_tail = owner._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            self._unsafe_head = owner^
            self._needs_prepare = root_needs_prepare
        except error:
            self._set_refusal(error^)

    def _materialize_refused(mut self, storage: PreparedMemory):
        # The enclosing recipe must resume at its normal typed continuation.
        # Retain the source's own mapper and invoke it only during evaluation.
        try:
            var slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[_RefusedRecipe[Self.E]]()
            var capture = (
                capture_slot
                ^.initialize(
                    _RefusedRecipe[Self.E](
                        self._on_memory, self._refusal.take()
                    )
                )._unsafe_erase()
            )
            var owner = (
                slot
                ^.initialize(
                    _Node[Self.R](
                        capture^,
                        Self._invoke_refused_recipe,
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            if self._unsafe_head:
                _unsafe_retire_nodes[Self.R](self._unsafe_head.take())
            self._unsafe_retained = None
            self._unsafe_tail = owner._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            self._unsafe_head = owner^
            self._unsafe_cleanup_bound = 0
            self._needs_prepare = False
        except error:
            # No continuation was admitted. Keep the source failure rather
            # than replacing it with this attempt's storage failure.
            _ = error^
            self._set_refusal(self._refusal.take())

    @staticmethod
    def _invoke_refused_recipe(
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        try:
            var output = _reserve_step[Exit[Self.A, Self.E]](
                fallback, env, context
            )
            var refusal = capture.unsafe_bitcast[_RefusedRecipe[Self.E]]()
            var exit = _capacity_exit[Self.A, Self.E](
                refusal[].map_error, refusal[].error
            )
            return _typed_transition[Self.A, Self.E](
                output^.initialize(exit^)._unsafe_erase(), None, None, None
            )
        except error:
            return _typed_transition[Self.A, Self.E](None, None, error^, None)

    @staticmethod
    def _invoke_import(
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var control: Reservation[_RunFrame[Self.R]]
        try:
            control = _reserve_step[_RunFrame[Self.R]](fallback, env, context)
        except error:
            return _Transition(None, None, error^, None)
        var root = capture.unsafe_bitcast[SharedSlot[_RecipeRoot[Self.R]]]()
        var entry = (
            root[]
            .value()
            ._unsafe_head.value()
            ._unsafe_data()
            .unsafe_bitcast[_Node[Self.R]]()
        )
        # The import capture retains root until its owning graph is retired;
        # cursor state always retires before that graph. This frame borrows it.
        var frame = (
            control
            ^.initialize(
                _RunFrame[Self.R](None, entry, None, None, None, False)
            )._unsafe_erase()
        )
        return _Transition(None, frame^, None, None)

    @staticmethod
    @inline(.always)
    def leaf[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Outcome[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Check complete owned capture evidence before erased storage.

        Borrowed captures require an origin-carrying lexical API. The explicit
        unsafe_leaf role is only for callers proving all retained origins.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        return Self.unsafe_leaf[C, apply, on_memory](capture^, storage)

    @staticmethod
    @inline(.always)
    def leaf_once[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R) thin -> Outcome[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Check complete owned capture evidence before erased storage.

        Borrowed captures require an origin-carrying lexical API. The explicit
        unsafe_leaf_once role is only for callers proving all retained origins.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        return Self.unsafe_leaf_once[C, apply, on_memory](capture^, storage)

    @staticmethod
    @inline(.always)
    def leaf_once_bounded[
        C: Movable & Deinitable,
        cleanup_bound: Int,
        apply: def(var C, mut Self.R) thin -> BoundedExit[
            Self.A, Self.E, cleanup_bound
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Consume an audited bounded source only after its output is admitted.
        """
        comptime assert cleanup_bound >= 0, "cleanup bound must be nonnegative"
        Self.audit_capture()
        require_owned_capture[C]()
        var result = Self._unsafe_leaf_once_reason[
            C, Self._once_bounded[C, cleanup_bound, apply], on_memory
        ](capture^, storage)
        if not result._refusal:
            result._unsafe_cleanup_bound = cleanup_bound
        return result^

    @staticmethod
    def _once_bounded[
        C: Movable & Deinitable,
        cleanup_bound: Int,
        apply: def(var C, mut Self.R) thin -> BoundedExit[
            Self.A, Self.E, cleanup_bound
        ],
    ](var capture: C, mut env: Self.R) -> Exit[Self.A, Self.E]:
        var bounded = apply(capture^, env)
        try:
            return Exit[Self.A, Self.E].success(bounded^.take())
        except reason:
            return Exit[Self.A, Self.E].failure(reason^.into_reason())

    @staticmethod
    @inline(.always)
    def leaf_reason[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Exit[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Check complete owned capture evidence before erased storage.

        Borrowed captures require an origin-carrying lexical API. The explicit
        unsafe_leaf_reason role is only for callers proving all retained origins.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        return Self.unsafe_leaf_reason[C, apply, on_memory](capture^, storage)

    @staticmethod
    @inline(.always)
    def leaf_reason_unclassified[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Exit[Self.A, Self.E],
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Build a cold reusable leaf while retaining physical refusal intact.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        return Self._unsafe_reason_selected[C, apply](capture^, storage, None)

    @staticmethod
    @inline(.always)
    def leaf_reason_with_storage[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Exit[Self.A, Self.E],
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        """Retain a reusable full-exit leaf with the selected capacity policy.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        try:
            var storage = construction.memory().try_clone()
            return Self._unsafe_reason_selected[C, apply](
                capture^, storage, construction._on_memory
            )
        except error:
            return Self.construction_refused(construction, error^)

    @staticmethod
    def leaf_context[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R, mut RunContext) thin -> Exit[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Check complete owned capture evidence before erased storage.

        Borrowed captures require an origin-carrying lexical API. The explicit
        unsafe_leaf_context role is only for callers proving all retained origins.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        return Self.unsafe_leaf_context[C, apply, on_memory](capture^, storage)

    @staticmethod
    def leaf_context_with_storage[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R, mut RunContext) thin -> Exit[Self.A, Self.E],
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        """Use the canonical context leaf with a runtime-selected policy."""
        Self.audit_capture()
        require_owned_capture[C]()
        try:
            var storage = construction.memory().try_clone()
            return Self._unsafe_context_selected[C, apply](
                capture^, storage, construction._on_memory
            )
        except error:
            return Self.construction_refused(construction, error^)

    @staticmethod
    def leaf_bounded[
        C: Movable & Deinitable,
        cleanup_bound: Int,
        apply: def(C, mut Self.R) thin -> BoundedExit[
            Self.A, Self.E, cleanup_bound
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Check complete owned capture evidence before erased storage.

        Borrowed captures require an origin-carrying lexical API. The explicit
        unsafe_leaf_bounded role is only for callers proving all retained origins.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        return Self.unsafe_leaf_bounded[C, cleanup_bound, apply, on_memory](
            capture^, storage
        )

    @staticmethod
    def leaf_context_bounded[
        C: Movable & Deinitable,
        cleanup_bound: Int,
        apply: def(C, mut Self.R, mut RunContext) thin -> BoundedExit[
            Self.A, Self.E, cleanup_bound
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Check complete owned capture evidence before erased storage.

        Borrowed captures require an origin-carrying lexical API. The explicit
        unsafe_leaf_context_bounded role is only for callers proving all retained origins.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        return Self.unsafe_leaf_context_bounded[
            C, cleanup_bound, apply, on_memory
        ](capture^, storage)

    def annotate[
        on_memory: def(MemoryError) thin -> Self.E
    ](
        deinit self,
        var annotations: SharedAnnotations,
        mut storage: PreparedMemory,
    ) -> Self:
        from ..services.telemetry_effect import annotate

        return annotate[Self.A, Self.E, Self.R, on_memory](
            self^, annotations^, storage
        )

    def annotate_with_storage(
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var annotations: SharedAnnotations,
    ) -> Self:
        from ..services.telemetry_effect import annotate_with_storage

        return annotate_with_storage[Self.A, Self.E, Self.R](
            self^, construction, annotations^
        )

    def with_span[
        on_memory: def(MemoryError) thin -> Self.E,
        R2: HasMemory & HasTracer & HasClock = Self.R,
    ](
        deinit self, var name: TelemetryText, mut storage: PreparedMemory
    ) -> Self:
        comptime assert R2 == Self.R, "span environment must equal Effect R"
        from ..services.telemetry_effect import with_span

        var body = rebind_var[Effect[Self.A, Self.E, R2]](self^)
        return rebind_var[Self](
            with_span[Self.A, Self.E, R2, on_memory](body^, name^, storage)
        )

    def with_span_with_storage[
        R2: HasMemory & HasTracer & HasClock = Self.R
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var name: TelemetryText,
    ) -> Self:
        comptime assert R2 == Self.R, "span environment must equal Effect R"
        from ..services.telemetry_effect import with_span_with_storage

        try:
            var selected = EffectConstruction[Self.E, R2](
                construction.memory().try_clone(), construction._on_memory
            )
            var body = rebind_var[Effect[Self.A, Self.E, R2]](self^)
            return rebind_var[Self](
                with_span_with_storage[Self.A, Self.E, R2](
                    body^, selected, name^
                )
            )
        except error:
            return Self.refused(error^, construction._on_memory)

    @staticmethod
    def trace_context[
        on_memory: def(MemoryError) thin -> Self.E
    ](mut storage: PreparedMemory) -> Self where Self.A == TraceContext:
        comptime assert (
            Self.A == TraceContext
        ), "trace_context requires Effect A=TraceContext"
        from ..services.telemetry_effect import trace_context

        return rebind_var[Self](
            trace_context[Self.E, Self.R, on_memory](storage)
        )

    @staticmethod
    def log[
        on_memory: def(MemoryError) thin -> Self.E,
        R2: HasMemory & HasLogger = Self.R,
    ](
        level: LogLevel, var message: TelemetryText, mut storage: PreparedMemory
    ) -> Self where (Self.A == NoneType):
        comptime assert Self.A == NoneType, "log requires Effect A=NoneType"
        comptime assert R2 == Self.R, "log environment must equal Effect R"
        from ..services.telemetry_effect import log

        return rebind_var[Self](
            log[Self.E, R2, on_memory](level, message^, storage)
        )

    @staticmethod
    def _future_success[
        C: _NativeFactory
    ](mapper: NoneType, var value: C.Value) -> Exit[Self.A, Self.E]:
        comptime assert (
            C.Value == Self.A
        ), "native success role must equal Effect A"
        return Exit[Self.A, Self.E].success(rebind_var[Self.A](value^))

    @staticmethod
    def _future_result[
        C: _NativeFactory,
        X: Movable & Deinitable,
        M: Movable & Deinitable,
        transform: def(M, var X) thin -> Self.E,
    ](mapper: M, var value: C.Value) -> Exit[Self.A, Self.E]:
        comptime assert (
            C.Value == Outcome[Self.A, X]
        ), "native result must equal Outcome[A,X]"
        var result = rebind_var[Outcome[Self.A, X]](value^)
        try:
            return Exit[Self.A, Self.E].success(result^.take())
        except error:
            return Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].expected(transform(mapper, error^))
            )

    @staticmethod
    def _future_exit[
        C: _NativeFactory
    ](mapper: NoneType, var value: C.Value) -> Exit[Self.A, Self.E]:
        comptime assert (
            C.Value == Exit[Self.A, Self.E]
        ), "native exit roles must equal Effect A/E"
        return rebind_var[Exit[Self.A, Self.E]](value^)

    @staticmethod
    def _future_once_success[
        C: _NativeFactory
    ](var mapper: NoneType, var value: C.Value) -> Exit[Self.A, Self.E]:
        return Self._future_success[C](None, value^)

    @staticmethod
    def _future_once_result[
        C: _NativeFactory,
        X: Movable & Deinitable,
        M: Movable & Deinitable,
        transform: def(var M, var X) thin -> Self.E,
    ](var mapper: M, var value: C.Value) -> Exit[Self.A, Self.E]:
        comptime assert (
            C.Value == Outcome[Self.A, X]
        ), "native result must equal Outcome[A,X]"
        var result = rebind_var[Outcome[Self.A, X]](value^)
        try:
            return Exit[Self.A, Self.E].success(result^.take())
        except error:
            return Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].expected(transform(mapper^, error^))
            )

    @staticmethod
    def _future_with_storage[
        C: FutureFactory & Deinitable,
        M: Movable & Deinitable,
        transform: def(M, var C.Value) thin -> Exit[Self.A, Self.E],
        require_frames: Bool = False,
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var factory: C,
        var mapper: M,
    ) -> Self:
        comptime assert (
            C.Environment == Self.R
        ), "native environment must equal Effect R"
        from ..runtime.native_future import _native_selected

        try:
            var selected = EffectConstruction[Self.E, C.Environment](
                construction.memory().try_clone(), construction._on_memory
            )
            var result = _native_selected[
                C, M, Self.A, Self.E, transform, require_frames
            ](selected, factory^, mapper^)
            return rebind_var[Self](result^)
        except error:
            return Self.refused(error^, construction._on_memory)

    @staticmethod
    def _future_once_with_storage[
        C: OnceFutureFactory & Deinitable,
        M: Movable & Deinitable,
        transform: def(var M, var C.Value) thin -> Exit[Self.A, Self.E],
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var factory: C,
        var mapper: M,
    ) -> Self:
        comptime assert (
            C.Environment == Self.R
        ), "native environment must equal Effect R"
        from ..runtime.native_future import _native_selected_once

        try:
            var selected = EffectConstruction[Self.E, C.Environment](
                construction.memory().try_clone(), construction._on_memory
            )
            var result = _native_selected_once[C, M, Self.A, Self.E, transform](
                selected, factory^, mapper^
            )
            return rebind_var[Self](result^)
        except error:
            return Self.refused(error^, construction._on_memory)

    @staticmethod
    def from_future[
        C: FutureFactory & Deinitable,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var factory: C, mut storage: PreparedMemory) -> Self where (
        C.Value == Self.A
    ) where (C.Environment == Self.R):
        from ..runtime.native_future import _native, _native_success

        var result = _native[
            C, NoneType, Self.A, Self.E, Self._future_success[C], on_memory
        ](factory^, None, storage)
        result._unsafe_cleanup_bound = 0
        return rebind_var[Self](result^)

    @staticmethod
    def from_future_with_storage[
        C: FutureFactory & Deinitable
    ](
        construction: EffectConstruction[Self.E, Self.R], var factory: C
    ) -> Self where (C.Value == Self.A) where (C.Environment == Self.R):
        from ..runtime.native_future import _native_selected, _native_success

        var result = Self._future_with_storage[
            C, NoneType, Self._future_success[C]
        ](construction, factory^, None)
        result._unsafe_cleanup_bound = 0
        return rebind_var[Self](result^)

    @staticmethod
    def from_prepared_future[
        C: FutureFactory & Deinitable,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var factory: C, mut storage: PreparedMemory) -> Self where (
        C.Value == Self.A
    ) where (C.Environment == Self.R):
        try:
            var construction = EffectConstruction[Self.E, Self.R](
                storage.try_clone(), on_memory
            )
            var result = Self._future_with_storage[
                C, NoneType, Self._future_success[C], True
            ](construction, factory^, None)
            result._unsafe_cleanup_bound = 0
            return result^
        except error:
            return Self.refused(error^, on_memory)

    @staticmethod
    def from_future_once[
        C: OnceFutureFactory & Deinitable,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var factory: C, mut storage: PreparedMemory) -> Self where (
        C.Value == Self.A
    ) where (C.Environment == Self.R):
        from ..runtime.native_future import _native_once, _native_success

        var result = _native_once[
            C, NoneType, Self.A, Self.E, Self._future_once_success[C], on_memory
        ](factory^, None, storage)
        result._unsafe_cleanup_bound = 0
        return rebind_var[Self](result^)

    @staticmethod
    def from_future_once_with_storage[
        C: OnceFutureFactory & Deinitable
    ](
        construction: EffectConstruction[Self.E, Self.R], var factory: C
    ) -> Self where (C.Value == Self.A) where (C.Environment == Self.R):
        from ..runtime.native_future import _native_selected, _native_success

        var result = Self._future_once_with_storage[
            C, NoneType, Self._future_once_success[C]
        ](construction, factory^, None)
        result._unsafe_cleanup_bound = 0
        return rebind_var[Self](result^)

    @staticmethod
    def try_future[
        C: FutureFactory & Deinitable,
        X: Movable & Deinitable,
        M: Movable & Deinitable,
        transform: def(M, var X) thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        var factory: C, var mapper: M, mut storage: PreparedMemory
    ) -> Self where (C.Value == Outcome[Self.A, X]) where (
        C.Environment == Self.R
    ):
        from ..runtime.native_future import _native, _native_result

        var result = _native[
            C,
            M,
            Self.A,
            Self.E,
            Self._future_result[C, X, M, transform],
            on_memory,
        ](factory^, mapper^, storage)
        result._unsafe_cleanup_bound = 0
        return rebind_var[Self](result^)

    @staticmethod
    def try_future_with_storage[
        C: FutureFactory & Deinitable,
        X: Movable & Deinitable,
        M: Movable & Deinitable,
        transform: def(M, var X) thin -> Self.E,
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var factory: C,
        var mapper: M,
    ) -> Self where (C.Value == Outcome[Self.A, X]) where (
        C.Environment == Self.R
    ):
        from ..runtime.native_future import _native_selected, _native_result

        var result = Self._future_with_storage[
            C, M, Self._future_result[C, X, M, transform]
        ](construction, factory^, mapper^)
        result._unsafe_cleanup_bound = 0
        return rebind_var[Self](result^)

    @staticmethod
    def try_future_once[
        C: OnceFutureFactory & Deinitable,
        X: Movable & Deinitable,
        M: Movable & Deinitable,
        transform: def(var M, var X) thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        var factory: C, var mapper: M, mut storage: PreparedMemory
    ) -> Self where (C.Value == Outcome[Self.A, X]) where (
        C.Environment == Self.R
    ):
        from ..runtime.native_future import _native_once, _native_result

        var result = _native_once[
            C,
            M,
            Self.A,
            Self.E,
            Self._future_once_result[C, X, M, transform],
            on_memory,
        ](factory^, mapper^, storage)
        result._unsafe_cleanup_bound = 0
        return rebind_var[Self](result^)

    @staticmethod
    def try_future_once_with_storage[
        C: OnceFutureFactory & Deinitable,
        X: Movable & Deinitable,
        M: Movable & Deinitable,
        transform: def(var M, var X) thin -> Self.E,
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var factory: C,
        var mapper: M,
    ) -> Self where (C.Value == Outcome[Self.A, X]) where (
        C.Environment == Self.R
    ):
        from ..runtime.native_future import _native_selected, _native_result

        var result = Self._future_once_with_storage[
            C, M, Self._future_once_result[C, X, M, transform]
        ](construction, factory^, mapper^)
        result._unsafe_cleanup_bound = 0
        return rebind_var[Self](result^)

    @staticmethod
    def from_future_with_env[
        C: FutureFactory & Deinitable,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var factory: C, mut storage: PreparedMemory) -> Self where (
        C.Value == Self.A
    ) where (C.Environment == Self.R):
        return Self.from_future[C, on_memory](factory^, storage)

    @staticmethod
    def from_future_with_env_with_storage[
        C: FutureFactory & Deinitable
    ](
        construction: EffectConstruction[Self.E, Self.R], var factory: C
    ) -> Self where (C.Value == Self.A) where (C.Environment == Self.R):
        return Self.from_future_with_storage[C](construction, factory^)

    @staticmethod
    def try_future_with_env[
        C: FutureFactory & Deinitable,
        X: Movable & Deinitable,
        M: Movable & Deinitable,
        transform: def(M, var X) thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        var factory: C, var mapper: M, mut storage: PreparedMemory
    ) -> Self where (C.Value == Outcome[Self.A, X]) where (
        C.Environment == Self.R
    ):
        return Self.try_future[C, X, M, transform, on_memory](
            factory^, mapper^, storage
        )

    @staticmethod
    def try_future_with_env_with_storage[
        C: FutureFactory & Deinitable,
        X: Movable & Deinitable,
        M: Movable & Deinitable,
        transform: def(M, var X) thin -> Self.E,
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var factory: C,
        var mapper: M,
    ) -> Self where (C.Value == Outcome[Self.A, X]) where (
        C.Environment == Self.R
    ):
        return Self.try_future_with_storage[C, X, M, transform](
            construction, factory^, mapper^
        )

    @staticmethod
    def from_exit_future_with_context_with_storage[
        C: FutureFactory & Deinitable
    ](
        construction: EffectConstruction[Self.E, Self.R], var factory: C
    ) -> Self where (C.Value == Exit[Self.A, Self.E]) where (
        C.Environment == Self.R
    ):
        from ..runtime.native_future import _native_selected, _native_exit

        return Self._future_with_storage[C, NoneType, Self._future_exit[C]](
            construction, factory^, None
        )

    @staticmethod
    def pending[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R) thin -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Check complete owned capture evidence before erased storage.

        Borrowed captures require an origin-carrying lexical API. The explicit
        unsafe_pending role is only for callers proving all retained origins.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        require_owned_capture[Op]()
        return Self.unsafe_pending[C, Op, factory, on_memory](capture^, storage)

    @staticmethod
    def pending_reason[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R) thin -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Check complete owned capture evidence before erased storage.

        Borrowed captures require an origin-carrying lexical API. The explicit
        unsafe_pending_reason role is only for callers proving all retained origins.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        require_owned_capture[Op]()
        return Self.unsafe_pending_reason[C, Op, factory, on_memory](
            capture^, storage
        )

    @staticmethod
    def pending_reason[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R, RunContext) thin -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Create owned pending state from the actual admitted run context.

        The factory may retain owned snapshots; it cannot retain a context
        borrow inside the audited operation state.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        require_owned_capture[Op]()
        return Self._unsafe_pending_reason_context[C, Op, factory, on_memory](
            capture^, storage
        )

    @staticmethod
    def pending_reason_fallible[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R, RunContext) thin raises MemoryError -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Create owned pending state from the actual admitted run context.

        The factory may retain owned snapshots; it cannot retain a context
        borrow inside the audited operation state.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        require_owned_capture[Op]()
        return Self._unsafe_pending_reason_fallible_context[
            C, Op, factory, on_memory
        ](capture^, storage)

    def provide_some_with_storage[
        C: Movable & Deinitable,
        Outer: HasMemory & Deinitable,
        project: def(C, Outer) thin raises MemoryError -> Self.R,
        Inner: HasMemory & Deinitable = Self.R,
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Outer],
        var capture: C,
    ) -> Effect[Self.A, Self.E, Outer]:
        """Project owning R per run without copying or retaining Outer."""
        from .projection import project_environment

        comptime assert (
            Inner == Self.R
        ), "projected environment must equal source R"
        var source = rebind_var[Effect[Self.A, Self.E, Inner]](self^)
        return project_environment[
            C, Outer, Self._project_owned_environment[C, Outer, Inner, project]
        ](source^, construction, capture^)

    @staticmethod
    def _project_owned_environment[
        C: Movable & Deinitable,
        Outer: HasMemory & Deinitable,
        Inner: HasMemory & Deinitable,
        project: def(C, Outer) thin raises MemoryError -> Self.R,
    ](capture: C, outer: Outer) raises MemoryError -> Inner:
        comptime assert (
            Inner == Self.R
        ), "projected environment must equal source R"
        return rebind_var[Inner](project(capture, outer))

    def adopt_acquired_with_storage[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        Reservation: Movable & Deinitable,
        reserve: def(C, mut Self.R) thin raises MemoryError -> Reservation,
        adopt: def(var Reservation, var Self.A) thin -> B,
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var capture: C,
    ) -> Effect[B, Self.E, Self.R]:
        """Reserve first and install an acquired owner before late cancellation.
        """
        from .adoption import adopt_acquired

        return adopt_acquired[C, B, Reservation, reserve, adopt](
            self^, construction, capture^
        )

    @staticmethod
    def pending_reason_with_storage[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R, RunContext) thin raises MemoryError -> Op,
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        Self.audit_capture()
        require_owned_capture[C]()
        require_owned_capture[Op]()
        return Self.unsafe_pending_reason_with_storage[C, Op, factory](
            construction, capture^
        )

    @staticmethod
    def pending_once_reason_with_storage[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(
            var C, mut Self.R, RunContext
        ) thin raises MemoryError -> Op,
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        """Admit a pending operation whose owned capture `C` is consumed atomically once.

        Repeated execution of the same effect reports `LibraryDefect.SyncCallbackConsumed`.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        require_owned_capture[Op]()
        comptime assert Op.A == Self.A, "pending operation success must match A"
        comptime assert (
            Op.E == FailureReason[Self.E]
        ), "pending operation reason must match E"
        var result = Self(construction._on_memory)
        result._unsafe_cleanup_bound = -1
        try:
            var node_slot = construction.memory().reserve[_Node[Self.R]]()
            var stored = (
                construction.memory()
                .reserve[_StoredPendingOnceCapture[C, Op, Self.E, Self.R]]()
                .initialize(
                    _StoredPendingOnceCapture[C, Op, Self.E, Self.R](
                        _Once[C](capture^), construction._on_memory, factory
                    )
                )
                ._unsafe_erase()
            )
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        stored^,
                        Self._invoke_stored_pending_once_fallible[C, Op],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def unsafe_pending_reason_with_storage[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R, RunContext) thin raises MemoryError -> Op,
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        """Unsafe: caller pins recipe and environment origins retained by Op.

        Runtime capacity selection uses the same admitted pending node as the
        checked owned entry point; only the capture audit is caller supplied.
        """
        comptime assert Op.A == Self.A, "pending operation success must match A"
        comptime assert (
            Op.E == FailureReason[Self.E]
        ), "pending operation reason must match E"
        var result = Self(construction._on_memory)
        result._unsafe_cleanup_bound = -1
        try:
            var node_slot = construction.memory().reserve[_Node[Self.R]]()
            var stored = (
                construction.memory()
                .reserve[_StoredPendingCapture[C, Op, Self.E, Self.R]]()
                .initialize(
                    _StoredPendingCapture[C, Op, Self.E, Self.R](
                        capture^, construction._on_memory, factory
                    )
                )
                ._unsafe_erase()
            )
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        stored^,
                        Self._invoke_stored_pending_fallible[C, Op],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def pending_reason_unclassified[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R, RunContext) thin raises MemoryError -> Op,
    ](var capture: C, storage: PreparedMemory) -> Self:
        """Preserve physical refusal as Refusal without manufacturing domain E.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        require_owned_capture[Op]()
        return Self.unsafe_pending_reason_unclassified[C, Op, factory](
            capture^, storage
        )

    @staticmethod
    def unsafe_pending_reason_unclassified[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R, RunContext) thin raises MemoryError -> Op,
    ](var capture: C, storage: PreparedMemory) -> Self:
        """Unsafe: the native bridge must pin every origin retained by Op."""
        comptime assert Op.A == Self.A, "pending operation success must match A"
        comptime assert (
            Op.E == FailureReason[Self.E]
        ), "pending operation reason must match E"
        var result = Self()
        result._unsafe_cleanup_bound = -1
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var held = (
                storage.reserve[_StoredPendingCapture[C, Op, Self.E, Self.R]]()
                .initialize(
                    _StoredPendingCapture[C, Op, Self.E, Self.R](
                        capture^, None, factory
                    )
                )
                ._unsafe_erase()
            )
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_stored_pending_fallible[C, Op],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def pending_bounded[
        C: Movable & Deinitable,
        Op: PendingOperation,
        cleanup_bound: Int,
        factory: def(C, mut Self.R) thin -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Check complete owned capture evidence before erased storage.

        Borrowed captures require an origin-carrying lexical API. The explicit
        unsafe_pending_bounded role is only for callers proving all retained origins.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        require_owned_capture[Op]()
        return Self.unsafe_pending_bounded[
            C, Op, cleanup_bound, factory, on_memory
        ](capture^, storage)

    @staticmethod
    def defer[
        C: Movable & Deinitable,
        factory: def(C, mut Self.R) thin -> Self,
        on_memory: def(MemoryError) thin -> Self.E,
        *,
        child_cleanup_bound: Int = -1,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Check complete owned capture evidence before erased storage.

        Borrowed captures require an origin-carrying lexical API. The explicit
        unsafe_defer role is only for callers proving all retained origins.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        return Self.unsafe_defer[
            C, factory, on_memory, child_cleanup_bound=child_cleanup_bound
        ](capture^, storage)

    @staticmethod
    def _prepared_identity[D: Description]():
        pass

    @staticmethod
    def _prepared_consumed[
        D: Description, on_consumed: def() thin -> Self.E
    ]() -> D.Error:
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        return rebind_var[D.Error](on_consumed())

    @staticmethod
    def _prepared_capacity[
        D: Description, on_capacity: def(MemoryError) thin -> D.Error
    ](error: MemoryError) -> Self.E:
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        return rebind_var[Self.E](on_capacity(error))

    @staticmethod
    def _install_prepared_graph[
        D: Description,
        on_consumed: def() thin -> Self.E,
    ](
        var reservation: Reservation[_PreparedGraphRecipe[D]],
        var description: D,
        on_capacity: def(MemoryError) thin -> Self.E,
    ) -> Self:
        """Install a checked description in its already-admitted recipe cell."""
        comptime assert D.Value == Self.A, "prepared value must equal Effect A"
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        comptime assert (
            D.Environment == Self.R
        ), "prepared environment must equal Effect R"
        require_owned_capture[D]()
        var owner = (
            reservation
            ^.initialize(
                _PreparedGraphRecipe[D](
                    description^,
                    Self._prepared_consumed[D, on_consumed],
                )
            )._unsafe_erase()
        )
        var result = Self(on_capacity)
        result._refusal = None
        result._unsafe_cleanup_bound = -1
        result._unsafe_prepared_identity = get_linkage_name[
            Self._prepared_identity[D]
        ]()
        result._unsafe_prepared_owner = owner^
        return result^

    @staticmethod
    def prepared_graph_recipe_layout[
        I: Movable & Deinitable, D: Description, factory: def(var I) thin -> D
    ]() -> MemoryLayout:
        return MemoryLayout.of[_PreparedGraphRecipe[D]]()

    @staticmethod
    def prepared_graph_execution_layout[D: Description]() -> MemoryLayout:
        return Self.pending_execution_layout[_PreparedGraphOperation[D]]()

    @staticmethod
    def prepared_graph_recipe_witness[
        I: Movable & Deinitable, D: Description, factory: def(var I) thin -> D
    ]() -> PreparedGraphWitness[D]:
        return PreparedGraphWitness[D]()

    @staticmethod
    def try_prepared_graph_in[
        I: Movable & Deinitable,
        D: Description,
        select: def(Self.R) thin raises MemoryError -> PreparedMemory,
        factory: def(var I) thin -> D,
        on_capacity: def(MemoryError) thin -> Self.E,
        on_consumed: def() thin -> Self.E,
    ](environment: Self.R, var input: I) raises MemoryError -> Self:
        comptime assert D.Value == Self.A, "prepared value must equal Effect A"
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        comptime assert (
            D.Environment == Self.R
        ), "prepared environment must equal Effect R"
        Self.audit_capture()
        require_owned_capture[D]()
        var storage = select(environment)
        var reservation = storage.reserve[_PreparedGraphRecipe[D]]()
        var description = factory(input^)
        return Self._install_prepared_graph[D, on_consumed](
            reservation^, description^, on_capacity
        )

    def _prepared_graph_refusal[D: Description](self) -> Optional[MemoryError]:
        """Check stored identity without transferring or admitting any work."""
        comptime assert D.Value == Self.A, "prepared value must equal Effect A"
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        comptime assert (
            D.Environment == Self.R
        ), "prepared environment must equal Effect R"
        if case .some(ref error) = self._refusal:
            return error.copy()
        if (
            not self._unsafe_prepared_owner
            or self._unsafe_prepared_identity
            != get_linkage_name[Self._prepared_identity[D]]()
        ):
            return MemoryError(MemoryError.UnsupportedRunContract)
        return None

    def into_prepared_graph_with_witness[
        D: Description
    ](deinit self, witness: PreparedGraphWitness[D]) raises CompositionRefusal[
        Self
    ] -> StoredPreparedGraphDescription[D]:
        var refusal = self._prepared_graph_refusal[D]()
        # Take the error before moving the source into the refusal owner.
        if refusal:
            var error = refusal.take()
            raise CompositionRefusal[Self](error^, self^)
        return StoredPreparedGraphDescription[D](
            unsafe_owner=self._unsafe_prepared_owner.take()
        )

    def into_prepared_graph[
        I: Movable & Deinitable, D: Description, factory: def(var I) thin -> D
    ](deinit self) raises CompositionRefusal[
        Self
    ] -> StoredPreparedGraphDescription[D]:
        return self^.into_prepared_graph_with_witness[D](
            PreparedGraphWitness[D]()
        )

    @staticmethod
    def bind_prepared_sync[
        L: Description,
        F: Movable & Deinitable,
        G: Movable & Deinitable,
        select: def(L.Environment) thin raises MemoryError -> PreparedMemory,
        factory: def(var F, var L.Value) thin -> G,
        invoke: def(G, mut L.Environment) thin -> Outcome[Self.A, L.Error],
        on_capacity: def(MemoryError) thin -> L.Error,
    ](var left: L, var capture: F) -> PreparedSyncBind[
        L, Self.A, F, G, select, factory, invoke, on_capacity
    ]:
        """Describe a dependent callback; admission precedes predecessor work.
        """
        comptime assert (
            L.Error == Self.E
        ), "prepared sync bind error must equal Effect E"
        comptime assert (
            L.Environment == Self.R
        ), "prepared sync bind environment must equal Effect R"
        comptime Bound = PreparedSyncBind[
            L, Self.A, F, G, select, factory, invoke, on_capacity
        ]
        Bound.audit_capture()
        return Bound(left^, capture^)

    @staticmethod
    def prepared_graph_sync_bind_recipe_layout[
        B: Movable & Deinitable,
        D: Description,
        F: Movable & Deinitable,
        G: Movable & Deinitable,
        callback_pool: def(
            D.Environment
        ) thin raises MemoryError -> PreparedMemory,
        factory: def(var F, var D.Value) thin -> G,
        invoke: def(G, mut D.Environment) thin -> Outcome[B, D.Error],
        on_capacity: def(MemoryError) thin -> D.Error,
    ]() -> MemoryLayout:
        """Exact composite record layout; no selector or factory is invoked."""
        comptime assert D.Value == Self.A, "prepared value must equal Effect A"
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        comptime assert (
            D.Environment == Self.R
        ), "prepared environment must equal Effect R"
        comptime Bound = PreparedSyncBind[
            StoredPreparedGraphDescription[D],
            B,
            F,
            G,
            callback_pool,
            factory,
            invoke,
            on_capacity,
        ]
        return MemoryLayout.of[_PreparedGraphRecipe[Bound]]()

    @staticmethod
    def prepared_graph_sync_bind_recipe_witness[
        B: Movable & Deinitable,
        D: Description,
        F: Movable & Deinitable,
        G: Movable & Deinitable,
        callback_pool: def(
            D.Environment
        ) thin raises MemoryError -> PreparedMemory,
        factory: def(var F, var D.Value) thin -> G,
        invoke: def(G, mut D.Environment) thin -> Outcome[B, D.Error],
        on_capacity: def(MemoryError) thin -> D.Error,
    ]() -> PreparedGraphWitness[
        PreparedSyncBind[
            StoredPreparedGraphDescription[D],
            B,
            F,
            G,
            callback_pool,
            factory,
            invoke,
            on_capacity,
        ]
    ]:
        comptime assert D.Value == Self.A, "prepared value must equal Effect A"
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        comptime assert (
            D.Environment == Self.R
        ), "prepared environment must equal Effect R"
        comptime Bound = PreparedSyncBind[
            StoredPreparedGraphDescription[D],
            B,
            F,
            G,
            callback_pool,
            factory,
            invoke,
            on_capacity,
        ]
        return PreparedGraphWitness[Bound]()

    def try_bind_prepared_graph_sync_in[
        B: Movable & Deinitable,
        D: Description,
        F: Movable & Deinitable,
        G: Movable & Deinitable,
        composite_pool: def(Self.R) thin raises MemoryError -> PreparedMemory,
        callback_pool: def(
            D.Environment
        ) thin raises MemoryError -> PreparedMemory,
        factory: def(var F, var D.Value) thin -> G,
        invoke: def(G, mut D.Environment) thin -> Outcome[B, D.Error],
        on_capacity: def(MemoryError) thin -> D.Error,
        on_consumed: def() thin -> Self.E,
    ](
        deinit self,
        witness: PreparedGraphWitness[D],
        environment: Self.R,
        var capture: F,
    ) raises CompositionRefusal[Self] -> Effect[B, Self.E, Self.R]:
        """Reserve the composite before transferring the checked predecessor."""
        comptime Bound = PreparedSyncBind[
            StoredPreparedGraphDescription[D],
            B,
            F,
            G,
            callback_pool,
            factory,
            invoke,
            on_capacity,
        ]
        comptime Result = Effect[B, Self.E, Self.R]
        Result.audit_capture()
        Bound.audit_capture()
        # A witness identifies stored payload; it never provides replacement work.
        var refusal = self._prepared_graph_refusal[D]()
        if refusal:
            var error = refusal.take()
            raise CompositionRefusal[Self](error^, self^)
        var reservation: Reservation[_PreparedGraphRecipe[Bound]]
        try:
            var memory = composite_pool(environment)
            reservation = memory.reserve[_PreparedGraphRecipe[Bound]]()
        except error:
            raise CompositionRefusal[Self](error^, self^)
        var predecessor = self^.into_prepared_graph_with_witness[D](witness)
        var description = Bound(predecessor^, capture^)
        return Result._install_prepared_graph[Bound, on_consumed](
            reservation^, description^, Self._prepared_capacity[D, on_capacity]
        )

    @staticmethod
    def into_prepared_graph_sync_bind[
        B: Movable & Deinitable,
        D: Description,
        F: Movable & Deinitable,
        G: Movable & Deinitable,
        callback_pool: def(
            D.Environment
        ) thin raises MemoryError -> PreparedMemory,
        factory: def(var F, var D.Value) thin -> G,
        invoke: def(G, mut D.Environment) thin -> Outcome[B, D.Error],
        on_capacity: def(MemoryError) thin -> D.Error,
    ](var operation: Effect[B, Self.E, Self.R]) raises CompositionRefusal[
        Effect[B, Self.E, Self.R]
    ] -> StoredPreparedGraphDescription[
        PreparedSyncBind[
            StoredPreparedGraphDescription[D],
            B,
            F,
            G,
            callback_pool,
            factory,
            invoke,
            on_capacity,
        ]
    ]:
        """Lower the exact composite payload through the existing graph boundary.
        """
        comptime assert D.Value == Self.A, "prepared value must equal Effect A"
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        comptime assert (
            D.Environment == Self.R
        ), "prepared environment must equal Effect R"
        comptime Bound = PreparedSyncBind[
            StoredPreparedGraphDescription[D],
            B,
            F,
            G,
            callback_pool,
            factory,
            invoke,
            on_capacity,
        ]
        return operation^.into_prepared_graph_with_witness[Bound](
            PreparedGraphWitness[Bound]()
        )

    @staticmethod
    def prepared_successor_recipe_layout[N: Description]() -> MemoryLayout:
        """Layout of the actual occupied Optional[N] successor recipe cell."""
        comptime assert (
            N.Value == Self.A
        ), "prepared successor value must equal Effect A"
        comptime assert (
            N.Error == Self.E
        ), "prepared successor error must equal Effect E"
        comptime assert (
            N.Environment == Self.R
        ), "prepared successor environment must equal Effect R"
        return MemoryLayout.of[_SuccessorCell[N]]()

    @staticmethod
    def prepared_graph_then_recipe_layout[
        B: Movable & Deinitable,
        D: Description,
        N: Description,
        F: Movable & Deinitable,
        successor_pool: def(
            N.Environment
        ) thin raises MemoryError -> PreparedMemory,
        factory: def(var F, var D.Value) thin -> N,
        on_capacity: def(MemoryError) thin -> N.Error,
    ]() -> MemoryLayout:
        """Exact composite recipe width; neither witness can provide work."""
        comptime assert D.Value == Self.A, "prepared value must equal Effect A"
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        comptime assert (
            D.Environment == Self.R
        ), "prepared environment must equal Effect R"
        comptime assert (
            N.Value == B
        ), "prepared successor value must equal Effect B"
        comptime assert (
            N.Error == Self.E
        ), "prepared successor error must equal Effect E"
        comptime assert (
            N.Environment == Self.R
        ), "prepared successor environment must equal Effect R"
        comptime Bound = PreparedThenBind[
            StoredPreparedGraphDescription[D],
            N,
            F,
            successor_pool,
            factory,
            on_capacity,
        ]
        return MemoryLayout.of[_PreparedGraphRecipe[Bound]]()

    @staticmethod
    def prepared_graph_then_recipe_witness[
        B: Movable & Deinitable,
        D: Description,
        N: Description,
        F: Movable & Deinitable,
        successor_pool: def(
            N.Environment
        ) thin raises MemoryError -> PreparedMemory,
        factory: def(var F, var D.Value) thin -> N,
        on_capacity: def(MemoryError) thin -> N.Error,
    ]() -> PreparedGraphWitness[
        PreparedThenBind[
            StoredPreparedGraphDescription[D],
            N,
            F,
            successor_pool,
            factory,
            on_capacity,
        ]
    ]:
        comptime assert D.Value == Self.A, "prepared value must equal Effect A"
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        comptime assert (
            D.Environment == Self.R
        ), "prepared environment must equal Effect R"
        comptime assert (
            N.Value == B
        ), "prepared successor value must equal Effect B"
        comptime assert (
            N.Error == Self.E
        ), "prepared successor error must equal Effect E"
        comptime assert (
            N.Environment == Self.R
        ), "prepared successor environment must equal Effect R"
        comptime Bound = PreparedThenBind[
            StoredPreparedGraphDescription[D],
            N,
            F,
            successor_pool,
            factory,
            on_capacity,
        ]
        return PreparedGraphWitness[Bound]()

    def try_bind_prepared_graph_then_in[
        B: Movable & Deinitable,
        D: Description,
        N: Description,
        F: Movable & Deinitable,
        composite_pool: def(Self.R) thin raises MemoryError -> PreparedMemory,
        successor_pool: def(
            N.Environment
        ) thin raises MemoryError -> PreparedMemory,
        factory: def(var F, var D.Value) thin -> N,
        on_capacity: def(MemoryError) thin -> N.Error,
        on_consumed: def() thin -> Self.E,
    ](
        deinit self,
        witness: PreparedGraphWitness[D],
        environment: Self.R,
        var capture: F,
    ) raises CompositionRefusal[Self] -> Effect[B, Self.E, Self.R]:
        """Preadmit the composite before transferring the original predecessor.
        """
        comptime assert D.Value == Self.A, "prepared value must equal Effect A"
        comptime assert D.Error == Self.E, "prepared error must equal Effect E"
        comptime assert (
            D.Environment == Self.R
        ), "prepared environment must equal Effect R"
        comptime assert (
            N.Value == B
        ), "prepared successor value must equal Effect B"
        comptime assert (
            N.Error == Self.E
        ), "prepared successor error must equal Effect E"
        comptime assert (
            N.Environment == Self.R
        ), "prepared successor environment must equal Effect R"
        comptime Bound = PreparedThenBind[
            StoredPreparedGraphDescription[D],
            N,
            F,
            successor_pool,
            factory,
            on_capacity,
        ]
        comptime Result = Effect[B, Self.E, Self.R]
        Result.audit_capture()
        Bound.audit_capture()
        var refusal = self._prepared_graph_refusal[D]()
        if refusal:
            var error = refusal.take()
            raise CompositionRefusal[Self](error^, self^)
        var reservation: Reservation[_PreparedGraphRecipe[Bound]]
        try:
            var memory = composite_pool(environment)
            reservation = memory.reserve[_PreparedGraphRecipe[Bound]]()
        except error:
            raise CompositionRefusal[Self](error^, self^)
        var predecessor = self^.into_prepared_graph_with_witness[D](witness)
        return Result._install_prepared_graph[Bound, on_consumed](
            reservation^,
            Bound(predecessor^, capture^),
            Self._prepared_capacity[N, on_capacity],
        )

    @staticmethod
    def prepared_blocking_execution_layout[
        C: Movable & Deinitable,
        J: ParallelJob,
        prepare: def(var C, Self.R) thin -> J,
        finish: def(var SlotLease[Array[J, 1]], ParallelReport) thin -> Outcome[
            Self.A, Self.E
        ],
        cleanup: def(
            mut SlotLease[Array[J, 1]], ParallelReport
        ) thin -> CleanupCustody[Self.E],
    ]() -> MemoryLayout where conforms_to(
        Self.R, HasMemory & HasMAXBlockingProvider
    ):
        """Maximum actual cell geometry, not a count or total-memory budget.

        The runtime query includes the owned jobs, MAX batch and cleanup record,
        start metadata, admission and operation. The graph query additionally
        includes its canonical pending frame and retained terminal output.
        """
        comptime assert conforms_to(
            Self.R, HasMemory & HasMAXBlockingProvider
        ), "prepared blocking requires HasMemory and HasMAXBlockingProvider"
        comptime D = PreparedBlocking[
            C, J, Self.A, Self.E, Self.R, prepare, finish, cleanup
        ]
        D.audit_capture()
        return Self.prepared_graph_execution_layout[D]().maximum(
            D.execution_layout()
        )

    @staticmethod
    def _reserved_invoke[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Outcome[Self.A, Self.E],
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin], mut environment: Self.R
    ) -> Outcome[Self.A, Self.E]:
        return apply(capture.unsafe_bitcast[C]()[], environment)

    def _prepared_sync_refusal(self) -> Optional[MemoryError]:
        """Inspect reserved synchronous identity before any composition checkout.
        """
        if case .some(ref error) = self._refusal:
            return error.copy()
        if not self._unsafe_reserved_node or not self._unsafe_reserved_invoke:
            return MemoryError(MemoryError.UnsupportedRunContract)
        var node = self._unsafe_reserved_node.value()
        if not node[].capture:
            return MemoryError(MemoryError.UnsupportedRunContract)
        return None

    def into_prepared_sync(
        deinit self,
    ) raises CompositionRefusal[Self] -> PreparedSyncDescription[
        Self.A, Self.E, Self.R
    ]:
        var refusal = self._prepared_sync_refusal()
        if refusal:
            var error = refusal.take()
            raise CompositionRefusal[Self](error^, self^)
        var node = self._unsafe_reserved_node.value()
        var owner: ErasedLease
        var owns_leaf = False
        if self._unsafe_head:
            owns_leaf = (
                self._unsafe_head.value()
                ._unsafe_data()
                .unsafe_bitcast[_Node[Self.R]]()
                == node
            )
        if not owns_leaf:
            try:
                owner = node[].capture.value()._unsafe_try_clone_shared()
            except error:
                raise CompositionRefusal[Self](error^, self^)
        else:
            owner = node[].capture.take()
        var invoke = self._unsafe_reserved_invoke.value()
        # The cached node pointer is untracked. Keep its owning topology live
        # until capture custody has actually transferred or checked-cloned.
        _ = self._unsafe_entry()
        return PreparedSyncDescription[Self.A, Self.E, Self.R](
            unsafe_owner=owner^, unsafe_invoke=invoke
        )

    @staticmethod
    def _apply_reserved_description(
        capture: PreparedSyncDescription[Self.A, Self.E, Self.R],
        mut environment: Self.R,
    ) -> Outcome[Self.A, Self.E]:
        return capture._call(environment)

    @staticmethod
    def _lower_reserved_description(
        construction: EffectConstruction[Self.E, Self.R],
        var description: PreparedSyncDescription[Self.A, Self.E, Self.R],
    ) -> Self:
        var result = Self._leaf_with_storage[
            PreparedSyncDescription[Self.A, Self.E, Self.R],
            Self._apply_reserved_description,
        ](construction, description^)
        if not result._refusal:
            result._unsafe_reserved_node = result._unsafe_tail
            result._unsafe_reserved_invoke = Self._reserved_invoke[
                PreparedSyncDescription[Self.A, Self.E, Self.R],
                Self._apply_reserved_description,
            ]
        return result^

    @staticmethod
    def _install_reserved[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Outcome[Self.A, Self.E],
    ](
        var node: Reservation[_Node[Self.R]],
        var capture: Reservation[C],
        var callback: C,
        on_memory: def(MemoryError) thin -> Self.E,
    ) -> Self:
        var held = capture^.initialize(callback^)._unsafe_erase()
        var owner = (
            node
            ^.initialize(
                _Node[Self.R](
                    held^,
                    Self._invoke_leaf[C, apply],
                    None,
                    False,
                    None,
                    0,
                    None,
                )
            )._unsafe_erase()
        )
        var result = Self(on_memory)
        result._refusal = None
        result._unsafe_reserved_node = owner._unsafe_data().unsafe_bitcast[
            _Node[Self.R]
        ]()
        result._unsafe_reserved_invoke = Self._reserved_invoke[C, apply]
        result._unsafe_tail = result._unsafe_reserved_node
        result._unsafe_head = owner^
        return result^

    @staticmethod
    def dependent_sync_recipe_layout[G: Movable & Deinitable]() -> MemoryLayout:
        return MemoryLayout.of[G]()

    @staticmethod
    def reserved_sync_bind_recipe_layout[
        B: Movable & Deinitable,
        X: Movable & Deinitable,
        F: Movable & Deinitable,
        G: Movable & Deinitable,
        callback_pool: def(Self.R) thin raises MemoryError -> PreparedMemory,
        factory: def(F, var Self.A) thin -> G,
        next: def(G, mut Self.R) thin -> Outcome[B, X],
        map_error: def(var Self.E) thin -> X,
        on_capacity: def(MemoryError) thin -> X,
    ]() -> MemoryLayout:
        comptime Composite = _ReservedSyncBind[
            Self.A,
            B,
            Self.E,
            X,
            Self.R,
            F,
            G,
            callback_pool,
            factory,
            next,
            map_error,
            on_capacity,
        ]
        return Effect[B, X, Self.R].sync_recipe_layout[Composite]()

    def try_bind_reserved_sync_in[
        B: Movable & Deinitable,
        X: Movable & Deinitable,
        F: Movable & Deinitable,
        G: Movable & Deinitable,
        composite_pool: def(Self.R) thin raises MemoryError -> PreparedMemory,
        callback_pool: def(Self.R) thin raises MemoryError -> PreparedMemory,
        factory: def(F, var Self.A) thin -> G,
        next: def(G, mut Self.R) thin -> Outcome[B, X],
        map_error: def(var Self.E) thin -> X,
        on_capacity: def(MemoryError) thin -> X,
    ](
        deinit self, environment: Self.R, var factory_capture: F
    ) raises CompositionRefusal[Self] -> Effect[B, X, Self.R]:
        comptime Composite = _ReservedSyncBind[
            Self.A,
            B,
            Self.E,
            X,
            Self.R,
            F,
            G,
            callback_pool,
            factory,
            next,
            map_error,
            on_capacity,
        ]
        Effect[B, X, Self.R].audit_capture()
        Composite.audit_capture()
        if self._refusal:
            raise CompositionRefusal[Self](self._refusal.value().copy(), self^)
        if not self._unsafe_reserved_node or not self._unsafe_reserved_invoke:
            raise CompositionRefusal[Self](
                MemoryError(MemoryError.UnsupportedRunContract), self^
            )
        var node: Reservation[_Node[Self.R]]
        var capture: Reservation[Composite]
        try:
            var selected = composite_pool(environment)
            node = selected.reserve[_Node[Self.R]]()
            capture = selected.reserve[Composite]()
        except error:
            raise CompositionRefusal[Self](error^, self^)
        var predecessor = self^.into_prepared_sync()
        return Effect[B, X, Self.R]._install_reserved[
            Composite, Composite.apply
        ](
            node^,
            capture^,
            Composite(predecessor^, factory_capture^),
            on_capacity,
        )

    @staticmethod
    def sync_recipe_layout[C: Movable & Deinitable]() -> MemoryLayout:
        """Maximum cell layout for the distinct node and capture reservations.
        """
        return MemoryLayout.of[_Node[Self.R]]().maximum(MemoryLayout.of[C]())

    @staticmethod
    def sync_recipe_slots() -> Int:
        return 2

    @staticmethod
    def sync_execution_layout() -> MemoryLayout:
        """Concrete leaf output and iterative graph continuation cell layout."""
        return (
            MemoryLayout.of[Exit[Self.A, Self.E]]()
            .maximum(MemoryLayout.of[_RunFrame[Self.R]]())
            .maximum(MemoryLayout.of[_Admission]())
        )

    @staticmethod
    def pending_execution_layout[Op: PendingOperation]() -> MemoryLayout:
        """Include the complete concrete pending operation and retained output.
        """
        return Self.sync_execution_layout().maximum(
            MemoryLayout.of[_PendingFrame[Op, Self.E]]()
        )

    @staticmethod
    def pending_recipe_layout[
        C: Movable & Deinitable, Op: PendingOperation
    ]() -> MemoryLayout:
        """Maximum cell layout for reusable pending recipe node and stored capture.
        """
        return MemoryLayout.of[_Node[Self.R]]().maximum(
            MemoryLayout.of[_StoredPendingCapture[C, Op, Self.E, Self.R]]()
        )

    @staticmethod
    def pending_once_recipe_layout[
        C: Movable & Deinitable, Op: PendingOperation
    ]() -> MemoryLayout:
        """Maximum cell layout for one-shot pending recipe node and stored capture.
        """
        return MemoryLayout.of[_Node[Self.R]]().maximum(
            MemoryLayout.of[_StoredPendingOnceCapture[C, Op, Self.E, Self.R]]()
        )

    @staticmethod
    def direct_pending_recipe_layout[
        C: Movable & Deinitable, Op: PendingOperation
    ]() -> MemoryLayout:
        """Maximum cell layout for direct pending recipe node and stored capture.
        """
        return MemoryLayout.of[_Node[Self.R]]().maximum(
            MemoryLayout.of[_DirectPendingCapture[C, Op, Self.E, Self.R]]()
        )

    @staticmethod
    def try_sync_in[
        C: Movable & Deinitable,
        FactoryCapture: Movable & Deinitable,
        select: def(Self.R) thin raises MemoryError -> PreparedMemory,
        factory: def(var FactoryCapture) thin -> C,
        apply: def(C, mut Self.R) thin -> Outcome[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        environment: Self.R, var factory_capture: FactoryCapture
    ) raises MemoryError -> Self:
        Self.audit_capture()
        require_owned_capture[C]()
        var storage = select(environment)
        var node = storage.reserve[_Node[Self.R]]()
        var capture = storage.reserve[C]()
        # Only construction work runs here, after both physical reservations.
        var callback = factory(factory_capture^)
        var held = capture^.initialize(callback^)._unsafe_erase()
        var owner = (
            node
            ^.initialize(
                _Node[Self.R](
                    held^,
                    Self._invoke_leaf[C, apply],
                    None,
                    False,
                    None,
                    0,
                    None,
                )
            )._unsafe_erase()
        )
        var result = Self(on_memory)
        result._refusal = None
        result._unsafe_reserved_node = owner._unsafe_data().unsafe_bitcast[
            _Node[Self.R]
        ]()
        result._unsafe_reserved_invoke = Self._reserved_invoke[C, apply]
        result._unsafe_cleanup_bound = 0
        result._unsafe_tail = owner._unsafe_data().unsafe_bitcast[
            _Node[Self.R]
        ]()
        result._unsafe_head = owner^
        return result^

    @staticmethod
    def sync[
        C: Movable & Deinitable,
        apply: def(C) thin -> Self.A,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        return Self.leaf[C, Self._sync[C, apply], on_memory](capture^, storage)

    @staticmethod
    def _sync[
        C: Movable & Deinitable, apply: def(C) thin -> Self.A
    ](capture: C, mut env: Self.R) -> Outcome[Self.A, Self.E]:
        return Outcome[Self.A, Self.E].success(apply(capture))

    @staticmethod
    def sync_once[
        C: Movable & Deinitable,
        apply: def(var C) thin -> Self.A,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        return Self.leaf_once[C, Self._sync_once[C, apply], on_memory](
            capture^, storage
        )

    @staticmethod
    def _sync_once[
        C: Movable & Deinitable, apply: def(var C) thin -> Self.A
    ](var capture: C, mut env: Self.R) -> Outcome[Self.A, Self.E]:
        return Outcome[Self.A, Self.E].success(apply(capture^))

    @staticmethod
    def try_sync[
        C: Movable & Deinitable,
        X: Movable & Deinitable,
        apply: def(C) thin raises X -> Self.A,
        on_error: def(var X) thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        return Self.leaf[C, Self._try_sync[C, X, apply, on_error], on_memory](
            capture^, storage
        )

    @staticmethod
    def _try_sync[
        C: Movable & Deinitable,
        X: Movable & Deinitable,
        apply: def(C) thin raises X -> Self.A,
        on_error: def(var X) thin -> Self.E,
    ](capture: C, mut env: Self.R) -> Outcome[Self.A, Self.E]:
        try:
            return Outcome[Self.A, Self.E].success(apply(capture))
        except error:
            return Outcome[Self.A, Self.E].failure(on_error(error^))

    @staticmethod
    def try_sync_once[
        C: Movable & Deinitable,
        X: Movable & Deinitable,
        apply: def(var C) thin raises X -> Self.A,
        on_error: def(var X) thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        return Self.leaf_once[
            C, Self._try_sync_once[C, X, apply, on_error], on_memory
        ](capture^, storage)

    @staticmethod
    def _try_sync_once[
        C: Movable & Deinitable,
        X: Movable & Deinitable,
        apply: def(var C) thin raises X -> Self.A,
        on_error: def(var X) thin -> Self.E,
    ](var capture: C, mut env: Self.R) -> Outcome[Self.A, Self.E]:
        try:
            return Outcome[Self.A, Self.E].success(apply(capture^))
        except error:
            return Outcome[Self.A, Self.E].failure(on_error(error^))

    @staticmethod
    def fail_with[
        C: Movable & Deinitable,
        apply: def(C) thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        return Self.leaf[C, Self._fail_with[C, apply], on_memory](
            capture^, storage
        )

    @staticmethod
    def _fail_with[
        C: Movable & Deinitable, apply: def(C) thin -> Self.E
    ](capture: C, mut env: Self.R) -> Outcome[Self.A, Self.E]:
        return Outcome[Self.A, Self.E].failure(apply(capture))

    @staticmethod
    def die[
        on_memory: def(MemoryError) thin -> Self.E
    ](var reason: Defect, mut storage: PreparedMemory) -> Self:
        return Self.defect[on_memory](reason^, storage)

    @staticmethod
    def sync_exit_once[
        C: Movable & Deinitable,
        apply: def(var C) thin -> Exit[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        Self.audit_capture()
        require_owned_capture[C]()
        var result = Self._unsafe_leaf_once_reason[
            C, Self._sync_exit_once[C, apply], on_memory
        ](capture^, storage)
        result._unsafe_cleanup_bound = -1
        return result^

    @staticmethod
    def _sync_exit_once[
        C: Movable & Deinitable, apply: def(var C) thin -> Exit[Self.A, Self.E]
    ](var capture: C, mut env: Self.R) -> Exit[Self.A, Self.E]:
        return apply(capture^)

    @staticmethod
    def from_exit_once[
        on_memory: def(MemoryError) thin -> Self.E
    ](var exit: Exit[Self.A, Self.E], mut storage: PreparedMemory) -> Self:
        var bound = exit.visit(Self._success_bound, Self._failure_bound)
        var result = Self.sync_exit_once[
            Exit[Self.A, Self.E], Self._owned_exit, on_memory
        ](exit^, storage)
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def from_exit_once_unclassified(
        var exit: Exit[Self.A, Self.E], mut storage: PreparedMemory
    ) -> Self:
        """Transfer one terminal exit, retaining raw physical admission refusal.
        """
        Self.audit_capture()
        require_owned_capture[Exit[Self.A, Self.E]]()
        var bound = exit.visit(Self._success_bound, Self._failure_bound)
        var result = Self._unsafe_once_selected[
            Exit[Self.A, Self.E],
            Self._apply_once_reason[
                Exit[Self.A, Self.E],
                Self._sync_exit_once[Exit[Self.A, Self.E], Self._owned_exit],
            ],
        ](exit^, storage, None)
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def _owned_exit(var exit: Exit[Self.A, Self.E]) -> Exit[Self.A, Self.E]:
        return exit^

    @staticmethod
    @inline(.always)
    def sync_with_storage[
        C: Movable & Deinitable, apply: def(C) thin -> Self.A
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        var result = Self._leaf_with_storage[C, Self._sync[C, apply]](
            construction, capture^
        )
        if not result._refusal:
            result._unsafe_reserved_node = result._unsafe_tail
            result._unsafe_reserved_invoke = Self._reserved_invoke[
                C, Self._sync[C, apply]
            ]
        return result^

    @staticmethod
    @inline(.always)
    def _leaf_with_storage[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Outcome[Self.A, Self.E],
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        Self.audit_capture()
        require_owned_capture[C]()
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Self.refused(error^, construction._on_memory)
        return Self._unsafe_leaf_selected[C, apply](
            capture^, storage, construction._on_memory
        )

    @staticmethod
    @inline(.always)
    def _once_with_storage[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R) thin -> Exit[Self.A, Self.E],
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        Self.audit_capture()
        require_owned_capture[C]()
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Self.refused(error^, construction._on_memory)
        return Self._unsafe_once_selected[C, Self._apply_once_reason[C, apply]](
            capture^, storage, construction._on_memory
        )

    @staticmethod
    @inline(.always)
    def leaf_once_reason_with_storage[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R) thin -> Exit[Self.A, Self.E],
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        """Admit an owned once callback using the descriptor's capacity policy.
        """
        var result = Self._once_with_storage[C, apply](construction, capture^)
        result._unsafe_cleanup_bound = -1
        return result^

    @staticmethod
    @inline(.always)
    def leaf_once_bounded_with_storage[
        C: Movable & Deinitable,
        cleanup_bound: Int,
        apply: def(var C, mut Self.R) thin -> BoundedExit[
            Self.A, Self.E, cleanup_bound
        ],
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        comptime assert cleanup_bound >= 0, "cleanup bound must be nonnegative"
        var result = Self._once_with_storage[
            C, Self._once_bounded[C, cleanup_bound, apply]
        ](construction, capture^)
        if not result._refusal:
            result._unsafe_cleanup_bound = cleanup_bound
        return result^

    @staticmethod
    @inline(.always)
    def sync_once_with_storage[
        C: Movable & Deinitable, apply: def(var C) thin -> Self.A
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        return Self._once_with_storage[
            C, Self._lift_once[C, Self._sync_once[C, apply]]
        ](construction, capture^)

    @staticmethod
    @inline(.always)
    def try_sync_with_storage[
        C: Movable & Deinitable,
        X: Movable & Deinitable,
        apply: def(C) thin raises X -> Self.A,
        on_error: def(var X) thin -> Self.E,
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        return Self._leaf_with_storage[
            C, Self._try_sync[C, X, apply, on_error]
        ](construction, capture^)

    @staticmethod
    @inline(.always)
    def try_sync_once_with_storage[
        C: Movable & Deinitable,
        X: Movable & Deinitable,
        apply: def(var C) thin raises X -> Self.A,
        on_error: def(var X) thin -> Self.E,
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        return Self._once_with_storage[
            C, Self._lift_once[C, Self._try_sync_once[C, X, apply, on_error]]
        ](construction, capture^)

    @staticmethod
    @inline(.always)
    def fail_with_storage[
        C: Movable & Deinitable, apply: def(C) thin -> Self.E
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        return Self._leaf_with_storage[C, Self._fail_with[C, apply]](
            construction, capture^
        )

    @staticmethod
    def die_with_storage(
        construction: EffectConstruction[Self.E, Self.R], var reason: Defect
    ) -> Self:
        Self.audit_capture()
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Self.refused(error^, construction._on_memory)
        var result = Self._unsafe_reason_selected[Defect, Self._defect_exit](
            reason^, storage, construction._on_memory
        )
        result._unsafe_cleanup_bound = 0
        return result^

    @staticmethod
    def _defect_exit(reason: Defect, mut env: Self.R) -> Exit[Self.A, Self.E]:
        try:
            return Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].defected(reason.try_clone())
            )
        except error:
            return Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].defected(Defect.from_memory(error))
            )

    @staticmethod
    def service_with_storage[
        C: Movable & Deinitable, project: def(C, Self.R) thin -> Self.A
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        return Self._leaf_with_storage[C, Self._service[C, project]](
            construction, capture^
        )

    @staticmethod
    def service[
        C: Movable & Deinitable,
        project: def(C, Self.R) thin -> Self.A,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        return Self.leaf[C, Self._service[C, project], on_memory](
            capture^, storage
        )

    @staticmethod
    def _service[
        C: Movable & Deinitable, project: def(C, Self.R) thin -> Self.A
    ](capture: C, env: Self.R) -> Outcome[Self.A, Self.E]:
        return Outcome[Self.A, Self.E].success(project(capture, env))

    @staticmethod
    def from_result_once_with_storage(
        construction: EffectConstruction[Self.E, Self.R],
        var value: Outcome[Self.A, Self.E],
    ) -> Self:
        return Self._once_with_storage[
            Outcome[Self.A, Self.E],
            Self._lift_once[Outcome[Self.A, Self.E], Self._owned_result],
        ](construction, value^)

    @staticmethod
    def from_result_with_storage[
        A2: Copyable & Deinitable, E2: Copyable & Deinitable
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var value: Outcome[A2, E2],
    ) -> Self:
        comptime assert (
            A2 == Self.A and E2 == Self.E
        ), "stored outcome types must match Effect A/E"
        return Self._leaf_with_storage[
            Outcome[A2, E2], Self._copy_result[A2, E2]
        ](construction, value^)

    @staticmethod
    def from_option_once_with_storage[
        on_none: def() thin -> Self.E
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var value: Optional[Self.A],
    ) -> Self:
        return Self._once_with_storage[
            Optional[Self.A],
            Self._lift_once[Optional[Self.A], Self._owned_option[on_none]],
        ](construction, value^)

    @staticmethod
    def from_option_with_storage[
        A2: Copyable & Deinitable, //, on_none: def() thin -> Self.E
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var value: Optional[A2],
    ) -> Self:
        comptime assert A2 == Self.A, "stored optional type must match Effect A"
        return Self._leaf_with_storage[
            Optional[A2], Self._copy_option[A2, on_none]
        ](construction, value^)

    @staticmethod
    def from_option_with_storage[
        A2: Copyable & Deinitable,
        C: Movable & Deinitable,
        //,
        on_none: def(C) thin -> Self.E,
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var value: Optional[A2],
        var missing: C,
    ) -> Self:
        """Retain missing-value callback state; borrow it only on absent runs.
        """
        comptime assert A2 == Self.A, "stored optional type must match Effect A"
        return Self._leaf_with_storage[
            _OptionCapture[A2, C], Self._copy_captured_option[A2, C, on_none]
        ](construction, _OptionCapture[A2, C](value^, missing^))

    @staticmethod
    def from_option_once_with_storage[
        C: Movable & Deinitable,
        //,
        on_none: def(var C) thin -> Self.E,
    ](
        construction: EffectConstruction[Self.E, Self.R],
        var value: Optional[Self.A],
        var missing: C,
    ) -> Self:
        """Claim the optional and missing callback together after admission."""
        comptime Capture = _OptionCapture[Self.A, C]
        return Self._once_with_storage[
            Capture,
            Self._lift_once[Capture, Self._owned_captured_option[C, on_none]],
        ](construction, Capture(value^, missing^))

    @staticmethod
    def from_exit_once_with_storage(
        construction: EffectConstruction[Self.E, Self.R],
        var value: Exit[Self.A, Self.E],
    ) -> Self:
        var bound = value.visit(Self._success_bound, Self._failure_bound)
        var result = Self._once_with_storage[
            Exit[Self.A, Self.E],
            Self._sync_exit_once[Exit[Self.A, Self.E], Self._owned_exit],
        ](construction, value^)
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def _success_bound(value: Self.A) -> Int:
        return 0

    @staticmethod
    def _failure_bound(value: FailureReason[Self.E]) -> Int:
        return value.cleanup_count()

    @staticmethod
    @inline(.always)
    def construction_refused(
        construction: EffectConstruction[Self.E, Self.R], var error: MemoryError
    ) -> Self:
        return Self.refused(error^, construction._on_memory)

    @staticmethod
    def http_request[
        Mapper: def(var FetchFailure) -> Self.E,
        R2: HasMemory & HasHttpTransport = Self.R,
    ](
        construction: EffectConstruction[Self.E, R2],
        response: HttpResponseContext[Self.E],
        var request: HttpRequest,
        var on_error: Mapper,
    ) -> Self:
        """Construct HTTP through the environment-selected transport."""
        from ..http.construction import http_request as make_request

        comptime assert R2 == Self.R, "HTTP environment must match Effect R"
        var program = make_request(construction, response, request^, on_error^)
        comptime assert (
            Self.A == type_of(program).A
        ), "HTTP success must match the transport response"
        return rebind_var[Self](program^)

    @staticmethod
    @inline(.always)
    def construction_refused_from_pool(
        pool: PreparedMemory,
        var error: MemoryError,
        on_memory: def(MemoryError) thin -> Self.E,
    ) -> Self:
        return Self.refused(error^, on_memory)

    @staticmethod
    @inline(.always)
    def succeed[
        T: Copyable & Deinitable,
        //,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var value: T, mut storage: PreparedMemory) -> Self:
        """Retain an explicitly copyable value without invoking user work."""
        comptime assert T == Self.A, "constant value type must match Effect A"
        return Self.leaf[T, Self._constant[T], on_memory](value^, storage)

    @staticmethod
    def _constant[
        T: Copyable & Deinitable
    ](value: T, mut env: Self.R) -> Outcome[Self.A, Self.E]:
        var exact = rebind_var[Self.A](value.copy())
        return Outcome[Self.A, Self.E].success(exact^)

    @staticmethod
    @inline(.always)
    def succeed_once[
        on_memory: def(MemoryError) thin -> Self.E
    ](var value: Self.A, mut storage: PreparedMemory) -> Self:
        """Move the captured success once, only after run output admission."""
        return Self.leaf_once[Self.A, Self._owned_success, on_memory](
            value^, storage
        )

    @staticmethod
    def _owned_success(
        var value: Self.A, mut env: Self.R
    ) -> Outcome[Self.A, Self.E]:
        return Outcome[Self.A, Self.E].success(value^)

    @staticmethod
    @inline(.always)
    def fail[
        T: Copyable & Deinitable,
        //,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var error: T, mut storage: PreparedMemory) -> Self:
        """Retain an explicitly copyable expected error."""
        comptime assert T == Self.E, "constant error type must match Effect E"
        return Self.leaf[T, Self._failure[T], on_memory](error^, storage)

    @staticmethod
    def _failure[
        T: Copyable & Deinitable
    ](error: T, mut env: Self.R) -> Outcome[Self.A, Self.E]:
        var exact = rebind_var[Self.E](error.copy())
        return Outcome[Self.A, Self.E].failure(exact^)

    @staticmethod
    @inline(.always)
    def fail_once[
        on_memory: def(MemoryError) thin -> Self.E
    ](var error: Self.E, mut storage: PreparedMemory) -> Self:
        """Transfer a move-only expected error exactly once."""
        return Self.leaf_once[Self.E, Self._owned_failure, on_memory](
            error^, storage
        )

    @staticmethod
    def _owned_failure(
        var error: Self.E, mut env: Self.R
    ) -> Outcome[Self.A, Self.E]:
        return Outcome[Self.A, Self.E].failure(error^)

    @staticmethod
    def from_result_once[
        on_memory: def(MemoryError) thin -> Self.E
    ](var value: Outcome[Self.A, Self.E], mut storage: PreparedMemory) -> Self:
        """Move a stored outcome into one admitted execution."""
        return Self.leaf_once[
            Outcome[Self.A, Self.E], Self._owned_result, on_memory
        ](value^, storage)

    @staticmethod
    def _owned_result(
        var value: Outcome[Self.A, Self.E], mut env: Self.R
    ) -> Outcome[Self.A, Self.E]:
        return value^

    @staticmethod
    def from_result[
        A2: Copyable & Deinitable,
        E2: Copyable & Deinitable,
        //,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var value: Outcome[A2, E2], mut storage: PreparedMemory) -> Self:
        """Replay a stored outcome by explicitly copying its active payload."""
        comptime assert (
            A2 == Self.A and E2 == Self.E
        ), "stored outcome types must match Effect A/E"
        return Self.leaf[Outcome[A2, E2], Self._copy_result[A2, E2], on_memory](
            value^, storage
        )

    @staticmethod
    def _copy_result[
        A2: Copyable & Deinitable,
        E2: Copyable & Deinitable,
    ](value: Outcome[A2, E2], mut env: Self.R) -> Outcome[Self.A, Self.E]:
        var copied = value.visit[Outcome[A2, E2]](
            Self._copy_success[A2, E2], Self._copy_failure[A2, E2]
        )
        return rebind_var[Outcome[Self.A, Self.E]](copied^)

    @staticmethod
    def _copy_success[
        A2: Copyable & Deinitable,
        E2: Copyable & Deinitable,
    ](value: A2) -> Outcome[A2, E2]:
        return Outcome[A2, E2].success(value.copy())

    @staticmethod
    def _copy_failure[
        A2: Copyable & Deinitable,
        E2: Copyable & Deinitable,
    ](error: E2) -> Outcome[A2, E2]:
        return Outcome[A2, E2].failure(error.copy())

    @staticmethod
    def from_option_once[
        on_none: def() thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var value: Optional[Self.A], mut storage: PreparedMemory) -> Self:
        """Move an optional payload once; call on_none only during execution."""
        return Self.leaf_once[
            Optional[Self.A], Self._owned_option[on_none], on_memory
        ](value^, storage)

    @staticmethod
    def _owned_option[
        on_none: def() thin -> Self.E,
    ](var value: Optional[Self.A], mut env: Self.R) -> Outcome[Self.A, Self.E]:
        if value:
            return Outcome[Self.A, Self.E].success(value.take())
        return Outcome[Self.A, Self.E].failure(on_none())

    @staticmethod
    def from_option[
        A2: Copyable & Deinitable,
        //,
        on_none: def() thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var value: Optional[A2], mut storage: PreparedMemory) -> Self:
        """Replay optional success or produce a fresh expected error per run."""
        comptime assert (
            A2 == Self.A
        ), "optional payload type must match Effect A"
        return Self.leaf[
            Optional[A2], Self._copy_option[A2, on_none], on_memory
        ](value^, storage)

    @staticmethod
    def _copy_option[
        A2: Copyable & Deinitable,
        on_none: def() thin -> Self.E,
    ](value: Optional[A2], mut env: Self.R) -> Outcome[Self.A, Self.E]:
        if case .some(ref payload) = value:
            return Outcome[Self.A, Self.E].success(
                rebind_var[Self.A](payload.copy())
            )
        return Outcome[Self.A, Self.E].failure(on_none())

    @staticmethod
    def from_option[
        A2: Copyable & Deinitable,
        C: Movable & Deinitable,
        //,
        on_none: def(C) thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        var value: Optional[A2], var missing: C, mut storage: PreparedMemory
    ) -> Self:
        """Copy a present value or borrow owned callback state on each run."""
        comptime assert (
            A2 == Self.A
        ), "optional payload type must match Effect A"
        return Self.leaf[
            _OptionCapture[A2, C],
            Self._copy_captured_option[A2, C, on_none],
            on_memory,
        ](_OptionCapture[A2, C](value^, missing^), storage)

    @staticmethod
    def _copy_captured_option[
        A2: Copyable & Deinitable,
        C: Movable & Deinitable,
        on_none: def(C) thin -> Self.E,
    ](capture: _OptionCapture[A2, C], mut env: Self.R) -> Outcome[
        Self.A, Self.E
    ]:
        if case .some(ref payload) = capture.value:
            return Outcome[Self.A, Self.E].success(
                rebind_var[Self.A](payload.copy())
            )
        return Outcome[Self.A, Self.E].failure(on_none(capture.missing))

    @staticmethod
    def from_option_once[
        C: Movable & Deinitable,
        //,
        on_none: def(var C) thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        var value: Optional[Self.A], var missing: C, mut storage: PreparedMemory
    ) -> Self:
        """Move an optional once; consume callback state only if absent."""
        return Self.leaf_once[
            _OptionCapture[Self.A, C],
            Self._owned_captured_option[C, on_none],
            on_memory,
        ](_OptionCapture[Self.A, C](value^, missing^), storage)

    @staticmethod
    def _owned_captured_option[
        C: Movable & Deinitable,
        on_none: def(var C) thin -> Self.E,
    ](var capture: _OptionCapture[Self.A, C], mut env: Self.R) -> Outcome[
        Self.A, Self.E
    ]:
        var value, missing = capture^.into_parts()
        if value:
            return Outcome[Self.A, Self.E].success(value.take())
        return Outcome[Self.A, Self.E].failure(on_none(missing^))

    @staticmethod
    def defect[
        on_memory: def(MemoryError) thin -> Self.E
    ](var reason: Defect, mut storage: PreparedMemory) -> Self:
        return Self.leaf_bounded[Defect, 0, Self._defect[on_memory], on_memory](
            reason^, storage
        )

    @staticmethod
    def _defect[
        on_memory: def(MemoryError) thin -> Self.E
    ](reason: Defect, mut env: Self.R) -> BoundedExit[Self.A, Self.E, 0]:
        try:
            var retained = reason.try_clone()
            return BoundedExit[Self.A, Self.E, 0].failure(
                BoundedFailureReason[Self.E, 0].defected(retained^)
            )
        except error:
            return BoundedExit[Self.A, Self.E, 0].failure(
                BoundedFailureReason[Self.E, 0].defected(
                    Defect.from_memory(error)
                )
            )

    @staticmethod
    def unsafe_defer[
        C: Movable & Deinitable,
        factory: def(C, mut Self.R) thin -> Self,
        on_memory: def(MemoryError) thin -> Self.E,
        *,
        child_cleanup_bound: Int = -1,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Delay a captured effect factory until its invocation is admitted."""
        comptime assert (
            child_cleanup_bound >= -1
        ), "child cleanup bound must be nonnegative or unspecified"
        var result = Self(on_memory)
        result._unsafe_cleanup_bound = child_cleanup_bound
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[C]()
            var held = capture_slot^.initialize(capture^)._unsafe_erase()
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_defer[
                            C, factory, on_memory, child_cleanup_bound
                        ],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_defer[
        C: Movable & Deinitable,
        factory: def(C, mut Self.R) thin -> Self,
        on_memory: def(MemoryError) thin -> Self.E,
        child_cleanup_bound: Int,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var control: Reservation[_RunFrame[Self.R]]
        var graph_slot: Reservation[Self]
        var fail_slot: Reservation[Exit[Self.A, Self.E]]
        try:
            fail_slot = _reserve_step[Exit[Self.A, Self.E]](
                fallback, env, context
            )
        except error:
            return _typed_transition[Self.A, Self.E](None, None, error^, None)
        if context.interrupted():
            var interrupted = Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
            return _typed_transition[Self.A, Self.E](
                fail_slot^.initialize(interrupted^)._unsafe_erase(),
                None,
                None,
                None,
            )
        try:
            control = _reserve_step[_RunFrame[Self.R]](fallback, env, context)
            graph_slot = _reserve_step[Self](fallback, env, context)
        except error:
            var exit = _capacity_exit[Self.A, Self.E](on_memory, error)
            return _typed_transition[Self.A, Self.E](
                fail_slot^.initialize(exit^)._unsafe_erase(), None, None, None
            )
        var graph = factory(capture.unsafe_bitcast[C]()[], env)
        if case .some(refusal) = graph._child_refusal[child_cleanup_bound]():
            var exit = _capacity_exit[Self.A, Self.E](graph._on_memory, refusal)
            return _typed_transition[Self.A, Self.E](
                fail_slot^.initialize(exit^)._unsafe_erase(), None, None, None
            )
        guard case .some(entry) = graph._unsafe_entry() else:
            return _typed_transition[Self.A, Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var child_needs_prepare = graph._has_prepare()
        var held = graph_slot^.initialize(graph^)._unsafe_erase()
        var frame = (
            control
            ^.initialize(
                _RunFrame[Self.R](
                    held^,
                    entry,
                    None,
                    None,
                    Self._deliver_preflight_refusal,
                    child_needs_prepare,
                )
            )._unsafe_erase()
        )
        return _typed_transition[Self.A, Self.E](None, frame^, None, None)

    def _child_refusal[cleanup_bound: Int](self) -> Optional[MemoryError]:
        if self._refusal:
            return self._refusal.value().copy()
        comptime if cleanup_bound >= 0:
            if (
                self._unsafe_cleanup_bound < 0
                or self._unsafe_cleanup_bound > cleanup_bound
            ):
                return MemoryError(
                    MemoryError.ValueTooLarge,
                    self._unsafe_cleanup_bound,
                    cleanup_bound,
                )
        return None

    @staticmethod
    def _deliver_preflight_refusal(
        var owner: ErasedLease, error: MemoryError, mut env: Self.R
    ) -> Outcome[ErasedLease, MemoryError]:
        # SAFETY: the dynamic frame installs this thunk with exactly Self.
        var child = owner^.unsafe_take[Self]()
        var mapper = child._on_memory
        _ = child^
        try:
            var slot = env.memory().reserve[Exit[Self.A, Self.E]]()
            var exit = _capacity_exit[Self.A, Self.E](mapper, error)
            return Outcome[ErasedLease, MemoryError].success(
                slot^.initialize(exit^)._unsafe_erase()
            )
        except refused:
            return Outcome[ErasedLease, MemoryError].failure(refused^)

    @staticmethod
    def unsafe_leaf[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Outcome[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Admit an owned capture and its node; refusal remains a lazy recipe.

        The callback borrows C and may be called by independent runs. Neither
        this constructor nor a refused recipe invokes the business callback.
        """
        return Self._unsafe_leaf_selected[C, apply](
            capture^, storage, on_memory
        )

    @staticmethod
    def _unsafe_leaf_selected[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Outcome[Self.A, Self.E],
    ](
        var capture: C,
        mut storage: PreparedMemory,
        on_memory: def(MemoryError) thin -> Self.E,
    ) -> Self:
        var result = Self(on_memory)
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[C]()
            var held = capture_slot^.initialize(capture^)._unsafe_erase()
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_leaf[C, apply],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_leaf[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Outcome[Self.A, Self.E],
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var output: Reservation[Exit[Self.A, Self.E]]
        try:
            output = _reserve_step[Exit[Self.A, Self.E]](fallback, env, context)
        except error:
            return _typed_transition[Self.A, Self.E](None, None, error^, None)
        if context.interrupted():
            var interrupted = Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
            return _typed_transition[Self.A, Self.E](
                output^.initialize(interrupted^)._unsafe_erase(),
                None,
                None,
                None,
            )
        var value = _lift(apply(capture.unsafe_bitcast[C]()[], env))
        return _typed_transition[Self.A, Self.E](
            output
            ^.initialize(_cancel_success(value^, context))._unsafe_erase(),
            None,
            None,
            None,
        )

    @staticmethod
    def unsafe_leaf_reason[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Exit[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Admit an owned capture and its node; refusal remains a lazy recipe.

        The callback borrows C and may be called by independent runs. Neither
        this constructor nor a refused recipe invokes the business callback.
        """
        return Self._unsafe_reason_selected[C, apply](
            capture^, storage, on_memory
        )

    @staticmethod
    def _unsafe_reason_selected[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Exit[Self.A, Self.E],
    ](
        var capture: C,
        mut storage: PreparedMemory,
        on_memory: Optional[def(MemoryError) thin -> Self.E],
    ) -> Self:
        var result = Self(on_memory)
        result._unsafe_cleanup_bound = -1
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[C]()
            var held = capture_slot^.initialize(capture^)._unsafe_erase()
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_reason[C, apply],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_reason[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R) thin -> Exit[Self.A, Self.E],
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var output: Reservation[Exit[Self.A, Self.E]]
        try:
            output = _reserve_step[Exit[Self.A, Self.E]](fallback, env, context)
        except error:
            return _typed_transition[Self.A, Self.E](None, None, error^, None)
        if context.interrupted():
            var interrupted = Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
            return _typed_transition[Self.A, Self.E](
                output^.initialize(interrupted^)._unsafe_erase(),
                None,
                None,
                None,
            )
        var value = apply(capture.unsafe_bitcast[C]()[], env)
        return _typed_transition[Self.A, Self.E](
            output
            ^.initialize(_cancel_success(value^, context))._unsafe_erase(),
            None,
            None,
            None,
        )

    @staticmethod
    def unsafe_leaf_context[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R, mut RunContext) thin -> Exit[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Admit an owned capture and its node; refusal remains a lazy recipe.

        The callback borrows C and may be called by independent runs. Neither
        this constructor nor a refused recipe invokes the business callback.
        """
        return Self._unsafe_context_selected[C, apply](
            capture^, storage, on_memory
        )

    @staticmethod
    def _unsafe_context_selected[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R, mut RunContext) thin -> Exit[Self.A, Self.E],
    ](
        var capture: C,
        mut storage: PreparedMemory,
        on_memory: def(MemoryError) thin -> Self.E,
    ) -> Self:
        var result = Self(on_memory)
        result._unsafe_cleanup_bound = -1
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[C]()
            var held = capture_slot^.initialize(capture^)._unsafe_erase()
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_context[C, apply],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_context[
        C: Movable & Deinitable,
        apply: def(C, mut Self.R, mut RunContext) thin -> Exit[Self.A, Self.E],
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var output: Reservation[Exit[Self.A, Self.E]]
        try:
            output = _reserve_step[Exit[Self.A, Self.E]](fallback, env, context)
        except error:
            return _typed_transition[Self.A, Self.E](None, None, error^, None)
        if context.interrupted():
            var interrupted = Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
            return _typed_transition[Self.A, Self.E](
                output^.initialize(interrupted^)._unsafe_erase(),
                None,
                None,
                None,
            )
        var value = apply(capture.unsafe_bitcast[C]()[], env, context)
        return _typed_transition[Self.A, Self.E](
            output
            ^.initialize(_cancel_success(value^, context))._unsafe_erase(),
            None,
            None,
            None,
        )

    @staticmethod
    def unsafe_leaf_bounded[
        C: Movable & Deinitable,
        cleanup_bound: Int,
        apply: def(C, mut Self.R) thin -> BoundedExit[
            Self.A, Self.E, cleanup_bound
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """A typed source with checked complete cleanup demand before mapping.
        """
        comptime assert cleanup_bound >= 0, "cleanup bound must be nonnegative"
        var result = Self(on_memory)
        result._unsafe_cleanup_bound = cleanup_bound
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[C]()
            var held = capture_slot^.initialize(capture^)._unsafe_erase()
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_bounded[C, cleanup_bound, apply],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_bounded[
        C: Movable & Deinitable,
        cleanup_bound: Int,
        apply: def(C, mut Self.R) thin -> BoundedExit[
            Self.A, Self.E, cleanup_bound
        ],
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var output: Reservation[Exit[Self.A, Self.E]]
        try:
            output = _reserve_step[Exit[Self.A, Self.E]](fallback, env, context)
        except error:
            return _typed_transition[Self.A, Self.E](None, None, error^, None)
        if context.interrupted():
            var cancelled = Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
            return _typed_transition[Self.A, Self.E](
                output^.initialize(cancelled^)._unsafe_erase(), None, None, None
            )
        var bounded = apply(capture.unsafe_bitcast[C]()[], env)
        var result: Exit[Self.A, Self.E]
        try:
            result = Exit[Self.A, Self.E].success(bounded^.take())
        except reason:
            result = Exit[Self.A, Self.E].failure(reason^.into_reason())
        return _typed_transition[Self.A, Self.E](
            output
            ^.initialize(_cancel_success(result^, context))._unsafe_erase(),
            None,
            None,
            None,
        )

    @staticmethod
    def unsafe_leaf_context_bounded[
        C: Movable & Deinitable,
        cleanup_bound: Int,
        apply: def(C, mut Self.R, mut RunContext) thin -> BoundedExit[
            Self.A, Self.E, cleanup_bound
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """A typed source with checked complete cleanup demand before mapping.
        """
        comptime assert cleanup_bound >= 0, "cleanup bound must be nonnegative"
        var result = Self(on_memory)
        result._unsafe_cleanup_bound = cleanup_bound
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[C]()
            var held = capture_slot^.initialize(capture^)._unsafe_erase()
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_context_bounded[C, cleanup_bound, apply],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_context_bounded[
        C: Movable & Deinitable,
        cleanup_bound: Int,
        apply: def(C, mut Self.R, mut RunContext) thin -> BoundedExit[
            Self.A, Self.E, cleanup_bound
        ],
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var output: Reservation[Exit[Self.A, Self.E]]
        try:
            output = _reserve_step[Exit[Self.A, Self.E]](fallback, env, context)
        except error:
            return _typed_transition[Self.A, Self.E](None, None, error^, None)
        if context.interrupted():
            var cancelled = Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
            return _typed_transition[Self.A, Self.E](
                output^.initialize(cancelled^)._unsafe_erase(), None, None, None
            )
        var bounded = apply(capture.unsafe_bitcast[C]()[], env, context)
        var result: Exit[Self.A, Self.E]
        try:
            result = Exit[Self.A, Self.E].success(bounded^.take())
        except reason:
            result = Exit[Self.A, Self.E].failure(reason^.into_reason())
        return _typed_transition[Self.A, Self.E](
            output
            ^.initialize(_cancel_success(result^, context))._unsafe_erase(),
            None,
            None,
            None,
        )

    @staticmethod
    def unsafe_leaf_once[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R) thin -> Outcome[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Own a move-only input; atomically claim it only after run admission.

        A repeated claim reports a consumed-callback defect.
        A refusal before the claim leaves the input available for a later run.
        """
        return Self._unsafe_leaf_once_reason[
            C, Self._lift_once[C, apply], on_memory
        ](capture^, storage)

    @staticmethod
    def _lift_once[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R) thin -> Outcome[Self.A, Self.E],
    ](var capture: C, mut env: Self.R) -> Exit[Self.A, Self.E]:
        return _lift(apply(capture^, env))

    @staticmethod
    def _unsafe_leaf_once_reason[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R) thin -> Exit[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """The caller verifies ownership before capture erasure."""
        return Self._unsafe_leaf_once_context[
            C, Self._apply_once_reason[C, apply], on_memory
        ](capture^, storage)

    @staticmethod
    def _apply_once_reason[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R) thin -> Exit[Self.A, Self.E],
    ](var capture: C, mut env: Self.R, mut context: RunContext) -> Exit[
        Self.A, Self.E
    ]:
        return apply(capture^, env)

    @staticmethod
    def _unsafe_leaf_once_context[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R, mut RunContext) thin -> Exit[
            Self.A, Self.E
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """The caller verifies ownership before capture erasure."""
        return Self._unsafe_once_selected[C, apply](
            capture^, storage, on_memory
        )

    @staticmethod
    def _unsafe_once_selected[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R, mut RunContext) thin -> Exit[
            Self.A, Self.E
        ],
        on_consumed: def() thin -> FailureReason[
            Self.E
        ] = Self._default_once_consumed,
    ](
        var capture: C,
        mut storage: PreparedMemory,
        on_memory: Optional[def(MemoryError) thin -> Self.E],
    ) -> Self:
        var result = Self(on_memory)
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[_Once[C]]()
            var held = (
                capture_slot^.initialize(_Once[C](capture^))._unsafe_erase()
            )
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_once[C, apply, on_consumed],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_once[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R, mut RunContext) thin -> Exit[
            Self.A, Self.E
        ],
        on_consumed: def() thin -> FailureReason[
            Self.E
        ] = Self._default_once_consumed,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var output: Reservation[Exit[Self.A, Self.E]]
        try:
            output = _reserve_step[Exit[Self.A, Self.E]](fallback, env, context)
        except error:
            return _typed_transition[Self.A, Self.E](None, None, error^, None)
        if context.interrupted():
            var interrupted = Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
            return _typed_transition[Self.A, Self.E](
                output^.initialize(interrupted^)._unsafe_erase(),
                None,
                None,
                None,
            )
        var cell = capture.unsafe_bitcast[_Once[C]]()
        var expected = Int64(0)
        if not cell[].claim.compare_exchange(expected, 1):
            var exit = Exit[Self.A, Self.E].failure(on_consumed())
            return _typed_transition[Self.A, Self.E](
                output^.initialize(exit^)._unsafe_erase(), None, None, None
            )
        if not cell[].value:
            return _typed_transition[Self.A, Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var value = cell[].value.take()
        var result = apply(value^, env, context)
        return _typed_transition[Self.A, Self.E](
            output
            ^.initialize(_cancel_success(result^, context))._unsafe_erase(),
            None,
            None,
            None,
        )

    @staticmethod
    def _default_once_consumed() -> FailureReason[Self.E]:
        return FailureReason[Self.E].defected(
            Defect.library(LibraryDefect.SyncCallbackConsumed)
        )

    @staticmethod
    def _expected_once_consumed[
        on_consumed: def() thin -> Self.E
    ]() -> FailureReason[Self.E]:
        return FailureReason[Self.E].expected(on_consumed())

    @staticmethod
    def once_reason_with_storage[
        C: Movable & Deinitable,
        apply: def(var C, mut Self.R) thin -> Exit[Self.A, Self.E],
        on_consumed: def() thin -> Self.E,
    ](construction: EffectConstruction[Self.E, Self.R], var capture: C) -> Self:
        """Consume an input once and classify repeated demand in the domain E.
        """
        Self.audit_capture()
        require_owned_capture[C]()
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Self.construction_refused(construction, error^)
        var result = Self._unsafe_once_selected[
            C,
            Self._apply_once_reason[C, apply],
            Self._expected_once_consumed[on_consumed],
        ](capture^, storage, construction._on_memory)
        result._unsafe_cleanup_bound = -1
        return result^

    @staticmethod
    def unsafe_pending[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R) thin -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Admit a domain-only operation that may suspend across polls.

        Loss settles its ownership, then reports an unclassified driver defect.
        Use pending_reason for full typed cleanup custody during driver loss.
        """
        comptime assert (
            Op.A == Self.A
        ), "pending operation success type must match Effect A"
        comptime assert (
            Op.E == Self.E
        ), "pending operation error type must match Effect E"
        var result = Self(on_memory)
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[
                _DirectPendingCapture[C, Op, Self.E, Self.R]
            ]()
            var held = (
                capture_slot
                ^.initialize(
                    _DirectPendingCapture[C, Op, Self.E, Self.R](
                        capture^,
                        Self._pending_factory[C, Op, factory],
                        on_memory,
                        Self._poll_pending[Op],
                        Self._loss_pending[Op],
                    )
                )._unsafe_erase()
            )
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_stored_pending[C, Op],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _pending_factory[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R) thin -> Op,
    ](capture: C, mut env: Self.R, context: RunContext) -> Op:
        return factory(capture, env)

    @staticmethod
    def _invoke_stored_pending[
        C: Movable & Deinitable, Op: PendingOperation
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var stored = capture.unsafe_bitcast[
            _DirectPendingCapture[C, Op, Self.E, Self.R]
        ]()
        return Self._invoke_pending[C, Op](
            Pointer(to=stored[].value).unsafe_bitcast[UInt8](),
            input^,
            admission^,
            env,
            context,
            fallback,
            stored[].factory,
            stored[].on_memory,
            stored[].poll,
            stored[].settle_loss,
        )

    @staticmethod
    def _invoke_pending[
        C: Movable & Deinitable,
        Op: PendingOperation,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
        factory: def(C, mut Self.R, RunContext) thin -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
        poll: def(
            Pointer[UInt8, MutUntrackedOrigin], mut RunContext
        ) thin -> Optional[ErasedLease],
        settle_loss: def(Pointer[UInt8, MutUntrackedOrigin]) thin -> Optional[
            ErasedLease
        ],
    ) -> _Transition:
        var output: Reservation[Exit[Op.A, Self.E]]
        var frame: Reservation[_PendingFrame[Op, Self.E]]
        try:
            output = _reserve_step[Exit[Op.A, Self.E]](fallback, env, context)
        except error:
            return _typed_transition[Op.A, Self.E](None, None, error^, None)
        try:
            frame = _reserve_step[_PendingFrame[Op, Self.E]](
                fallback, env, context
            )
        except error:
            var exit = _capacity_exit[Op.A, Self.E](on_memory, error)
            return _typed_transition[Op.A, Self.E](
                output^.initialize(exit^)._unsafe_erase(), None, None, None
            )
        if context.interrupted():
            var interrupted = Exit[Op.A, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
            return _typed_transition[Op.A, Self.E](
                output^.initialize(interrupted^)._unsafe_erase(),
                None,
                None,
                None,
            )
        var expected_root = env.memory()._allocation_identity()
        var operation = factory(capture.unsafe_bitcast[C]()[], env, context)
        var refused_root: Optional[RunContext] = None
        if expected_root != env.memory()._allocation_identity():
            var closing = RunContext()
            closing.request_cancel()
            operation.request_interrupt()
            refused_root = closing^
        var held = (
            frame
            ^.initialize(
                _PendingFrame[Op, Self.E](
                    operation^,
                    output^,
                    refused_root^,
                    context._preserve_terminal_success,
                )
            )._unsafe_erase()
        )
        return _typed_transition[Op.A, Self.E](
            None,
            None,
            None,
            _Pending(held^, poll, settle_loss, Self._interrupt_pending[Op]),
        )

    @staticmethod
    def _invoke_stored_pending_once_fallible[
        C: Movable & Deinitable,
        Op: PendingOperation,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var stored = capture.unsafe_bitcast[
            _StoredPendingOnceCapture[C, Op, Self.E, Self.R]
        ]()
        var output: Reservation[Exit[Op.A, Self.E]]
        var frame: Reservation[_PendingFrame[Op, Self.E]]
        try:
            output = _reserve_step[Exit[Op.A, Self.E]](fallback, env, context)
        except error:
            return _typed_transition[Op.A, Self.E](None, None, error^, None)
        try:
            frame = _reserve_step[_PendingFrame[Op, Self.E]](
                fallback, env, context
            )
        except error:
            var exit = _capacity_exit[Op.A, Self.E](stored[].on_memory, error)
            return _typed_transition[Op.A, Self.E](
                output^.initialize(exit^)._unsafe_erase(), None, None, None
            )
        if context.interrupted():
            var interrupted = Exit[Op.A, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
            return _typed_transition[Op.A, Self.E](
                output^.initialize(interrupted^)._unsafe_erase(),
                None,
                None,
                None,
            )
        var expected = Int64(0)
        if not stored[].value.claim.compare_exchange(expected, 1):
            var consumed = Exit[Op.A, Self.E].failure(
                Self._default_once_consumed()
            )
            return _typed_transition[Op.A, Self.E](
                output^.initialize(consumed^)._unsafe_erase(),
                None,
                None,
                None,
            )
        if not stored[].value.value:
            return _typed_transition[Op.A, Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var owned_cap = stored[].value.value.take()
        var expected_root = env.memory()._allocation_identity()
        var operation: Op
        try:
            operation = stored[].factory(owned_cap^, env, context)
        except error:
            return _typed_transition[Op.A, Self.E](
                output
                ^.initialize(
                    _capacity_exit[Op.A, Self.E](stored[].on_memory, error)
                )._unsafe_erase(),
                None,
                None,
                None,
            )
        var refused_root: Optional[RunContext] = None
        if expected_root != env.memory()._allocation_identity():
            var closing = RunContext()
            closing.request_cancel()
            operation.request_interrupt()
            refused_root = closing^
        var held = (
            frame
            ^.initialize(
                _PendingFrame[Op, Self.E](
                    operation^,
                    output^,
                    refused_root^,
                    context._preserve_terminal_success,
                )
            )._unsafe_erase()
        )
        return _typed_transition[Op.A, Self.E](
            None,
            None,
            None,
            _Pending(
                held^,
                Self._poll_pending_reason[Op],
                Self._loss_pending_reason[Op],
                Self._interrupt_pending[Op],
            ),
        )

    @staticmethod
    def _invoke_stored_pending_fallible[
        C: Movable & Deinitable,
        Op: PendingOperation,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var stored = capture.unsafe_bitcast[
            _StoredPendingCapture[C, Op, Self.E, Self.R]
        ]()
        return Self._invoke_pending_fallible_selected[C, Op](
            Pointer(to=stored[].value).unsafe_bitcast[UInt8](),
            input^,
            admission^,
            env,
            context,
            fallback,
            stored[].on_memory,
            stored[].factory,
            Self._poll_pending_reason[Op],
            Self._loss_pending_reason[Op],
        )

    @staticmethod
    def _invoke_pending_fallible_selected[
        C: Movable & Deinitable,
        Op: PendingOperation,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
        on_memory: Optional[def(MemoryError) thin -> Self.E],
        factory: def(C, mut Self.R, RunContext) thin raises MemoryError -> Op,
        poll: def(
            Pointer[UInt8, MutUntrackedOrigin], mut RunContext
        ) thin -> Optional[ErasedLease],
        settle_loss: def(Pointer[UInt8, MutUntrackedOrigin]) thin -> Optional[
            ErasedLease
        ],
    ) -> _Transition:
        var output: Reservation[Exit[Op.A, Self.E]]
        var frame: Reservation[_PendingFrame[Op, Self.E]]
        try:
            output = _reserve_step[Exit[Op.A, Self.E]](fallback, env, context)
        except error:
            return _typed_transition[Op.A, Self.E](None, None, error^, None)
        try:
            frame = _reserve_step[_PendingFrame[Op, Self.E]](
                fallback, env, context
            )
        except error:
            var exit = _capacity_exit[Op.A, Self.E](on_memory, error)
            return _typed_transition[Op.A, Self.E](
                output^.initialize(exit^)._unsafe_erase(), None, None, None
            )
        if context.interrupted():
            var interrupted = Exit[Op.A, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
            return _typed_transition[Op.A, Self.E](
                output^.initialize(interrupted^)._unsafe_erase(),
                None,
                None,
                None,
            )
        var expected_root = env.memory()._allocation_identity()
        var operation: Op
        try:
            operation = factory(capture.unsafe_bitcast[C]()[], env, context)
        except error:
            return _typed_transition[Op.A, Self.E](
                output
                ^.initialize(
                    _capacity_exit[Op.A, Self.E](on_memory, error)
                )._unsafe_erase(),
                None,
                None,
                None,
            )
        var refused_root: Optional[RunContext] = None
        if expected_root != env.memory()._allocation_identity():
            var closing = RunContext()
            closing.request_cancel()
            operation.request_interrupt()
            refused_root = closing^
        var held = (
            frame
            ^.initialize(
                _PendingFrame[Op, Self.E](
                    operation^,
                    output^,
                    refused_root^,
                    context._preserve_terminal_success,
                )
            )._unsafe_erase()
        )
        return _typed_transition[Op.A, Self.E](
            None,
            None,
            None,
            _Pending(held^, poll, settle_loss, Self._interrupt_pending[Op]),
        )

    @staticmethod
    def _interrupt_pending[
        Op: PendingOperation
    ](pointer: Pointer[UInt8, MutUntrackedOrigin],):
        var frame = pointer.unsafe_bitcast[_PendingFrame[Op, Self.E]]()
        if not frame[].refused_root:
            frame[].operation.request_interrupt()

    @staticmethod
    def _poll_pending[
        Op: PendingOperation
    ](
        pointer: Pointer[UInt8, MutUntrackedOrigin], mut context: RunContext
    ) -> Optional[ErasedLease]:
        var frame = pointer.unsafe_bitcast[_PendingFrame[Op, Self.E]]()
        var outcome = frame[].poll(context)
        if not outcome:
            return None
        if not frame[].output:
            return None
        var slot = frame[].output.take()
        var lifted = _lift(outcome.take())
        var value = rebind_var[Exit[Op.A, Self.E]](lifted^)
        return slot^.initialize(frame[].exit(value^, context))._unsafe_erase()

    @staticmethod
    def unsafe_pending_reason[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R) thin -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Admit a lazy operation that may genuinely suspend across polls."""
        return Self._unsafe_pending_reason_context[
            C,
            Op,
            Self._pending_factory[C, Op, factory],
            on_memory,
        ](capture^, storage)

    @staticmethod
    def _unsafe_pending_reason_context[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R, RunContext) thin -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        comptime assert (
            Op.A == Self.A
        ), "pending operation success type must match Effect A"
        comptime assert (
            Op.E == FailureReason[Self.E]
        ), "pending operation error type must match Effect E"
        var result = Self(on_memory)
        result._unsafe_cleanup_bound = -1
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[
                _DirectPendingCapture[C, Op, Self.E, Self.R]
            ]()
            var held = (
                capture_slot
                ^.initialize(
                    _DirectPendingCapture[C, Op, Self.E, Self.R](
                        capture^,
                        factory,
                        on_memory,
                        Self._poll_pending_reason[Op],
                        Self._loss_pending_reason[Op],
                    )
                )._unsafe_erase()
            )
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_stored_pending[C, Op],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _unsafe_pending_reason_fallible_context[
        C: Movable & Deinitable,
        Op: PendingOperation,
        factory: def(C, mut Self.R, RunContext) thin raises MemoryError -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        comptime assert (
            Op.A == Self.A
        ), "pending operation success type must match Effect A"
        comptime assert (
            Op.E == FailureReason[Self.E]
        ), "pending operation error type must match Effect E"
        var result = Self(on_memory)
        result._unsafe_cleanup_bound = -1
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[
                _StoredPendingCapture[C, Op, Self.E, Self.R]
            ]()
            var held = (
                capture_slot
                ^.initialize(
                    _StoredPendingCapture[C, Op, Self.E, Self.R](
                        capture^, on_memory, factory
                    )
                )._unsafe_erase()
            )
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_stored_pending_fallible[C, Op],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _poll_pending_reason[
        Op: PendingOperation
    ](
        pointer: Pointer[UInt8, MutUntrackedOrigin], mut context: RunContext
    ) -> Optional[ErasedLease]:
        var frame = pointer.unsafe_bitcast[_PendingFrame[Op, Self.E]]()
        var outcome = frame[].poll(context)
        if not outcome:
            return None
        if not frame[].output:
            return None
        var slot = frame[].output.take()
        var ready = outcome.take()
        var value = rebind_var[Exit[Op.A, Self.E]](ready^)
        return slot^.initialize(frame[].exit(value^, context))._unsafe_erase()

    @staticmethod
    def unsafe_pending_bounded[
        C: Movable & Deinitable,
        Op: PendingOperation,
        cleanup_bound: Int,
        factory: def(C, mut Self.R) thin -> Op,
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Self:
        """Admit a lazy operation that may genuinely suspend across polls."""
        comptime assert (
            Op.A == Self.A
        ), "pending operation success type must match Effect A"
        comptime assert (
            Op.E == BoundedFailureReason[Self.E, cleanup_bound]
        ), "pending operation error type must match Effect E"
        var result = Self(on_memory)
        result._unsafe_cleanup_bound = cleanup_bound
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[
                _DirectPendingCapture[C, Op, Self.E, Self.R]
            ]()
            var held = (
                capture_slot
                ^.initialize(
                    _DirectPendingCapture[C, Op, Self.E, Self.R](
                        capture^,
                        Self._pending_factory[C, Op, factory],
                        on_memory,
                        Self._poll_pending_bounded[Op, cleanup_bound],
                        Self._loss_pending_bounded[Op, cleanup_bound],
                    )
                )._unsafe_erase()
            )
            var node = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_stored_pending[C, Op],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            result._refusal = None
            result._unsafe_tail = node._unsafe_data().unsafe_bitcast[
                _Node[Self.R]
            ]()
            result._unsafe_head = node^
        except error:
            result._set_refusal(error^)
        return result^

    @staticmethod
    def _poll_pending_bounded[
        Op: PendingOperation, cleanup_bound: Int
    ](
        pointer: Pointer[UInt8, MutUntrackedOrigin], mut context: RunContext
    ) -> Optional[ErasedLease]:
        var frame = pointer.unsafe_bitcast[_PendingFrame[Op, Self.E]]()
        var outcome = frame[].poll(context)
        if not outcome:
            return None
        if not frame[].output:
            return None
        var slot = frame[].output.take()
        var ready = outcome.take()
        var exact = rebind_var[BoundedExit[Op.A, Self.E, cleanup_bound]](ready^)
        var value: Exit[Op.A, Self.E]
        try:
            value = Exit[Op.A, Self.E].success(exact^.take())
        except reason:
            value = Exit[Op.A, Self.E].failure(reason^.into_reason())
        return slot^.initialize(frame[].exit(value^, context))._unsafe_erase()

    @staticmethod
    def _loss_pending[
        Op: PendingOperation
    ](pointer: Pointer[UInt8, MutUntrackedOrigin]) -> Optional[ErasedLease]:
        # SAFETY: constructor-paired Op/E/bound matches this retained frame;
        # its terminal output was admitted before the business factory.
        var frame = pointer.unsafe_bitcast[_PendingFrame[Op, Self.E]]()
        if not frame[].output:
            return None
        var slot = frame[].output.take()
        if frame[].preserve_terminal_loss:
            var actual = frame[].operation.settle_driver_loss_outcome()
            var lifted = _lift(actual^)
            var preserved = rebind_var[Exit[Op.A, Self.E]](lifted^)
            if frame[].refused_root:
                preserved = _root_refusal_exit(preserved^)
            return slot^.initialize(preserved^)._unsafe_erase()
        var raw = frame[].operation.settle_driver_loss()
        # Domain E supplies no evidence of a distinct cleanup failure. Settle
        # ownership, then preserve driver loss as an unclassified defect.
        _ = raw^
        var exit = Exit[Op.A, Self.E].failure(
            FailureReason[Self.E].defected(
                Defect.library(LibraryDefect.RunDriverDropped)
            )
        )
        if frame[].refused_root:
            exit = _root_refusal_exit(exit^)
        return slot^.initialize(exit^)._unsafe_erase()

    @staticmethod
    def _loss_pending_reason[
        Op: PendingOperation
    ](pointer: Pointer[UInt8, MutUntrackedOrigin]) -> Optional[ErasedLease]:
        # SAFETY: constructor-paired Op/E/bound matches this retained frame;
        # its terminal output was admitted before the business factory.
        var frame = pointer.unsafe_bitcast[_PendingFrame[Op, Self.E]]()
        if not frame[].output:
            return None
        var slot = frame[].output.take()
        if frame[].preserve_terminal_loss:
            var actual = frame[].operation.settle_driver_loss_outcome()
            var preserved = rebind_var[Exit[Op.A, Self.E]](actual^)
            if frame[].refused_root:
                preserved = _root_refusal_exit(preserved^)
            return slot^.initialize(preserved^)._unsafe_erase()
        var raw = frame[].operation.settle_driver_loss()
        var exact = rebind_var[FailureReason[Self.E]](raw^)
        var exit = Exit[Op.A, Self.E].failure(exact^)
        if frame[].refused_root:
            exit = _root_refusal_exit(exit^)
        return slot^.initialize(exit^)._unsafe_erase()

    @staticmethod
    def _loss_pending_bounded[
        Op: PendingOperation, cleanup_bound: Int
    ](pointer: Pointer[UInt8, MutUntrackedOrigin]) -> Optional[ErasedLease]:
        # SAFETY: constructor-paired Op/E/bound matches this retained frame;
        # its terminal output was admitted before the business factory.
        var frame = pointer.unsafe_bitcast[_PendingFrame[Op, Self.E]]()
        if not frame[].output:
            return None
        var slot = frame[].output.take()
        if frame[].preserve_terminal_loss:
            var actual = frame[].operation.settle_driver_loss_outcome()
            var preserved: Exit[Op.A, Self.E]
            try:
                preserved = Exit[Op.A, Self.E].success(actual^.take())
            except failure:
                var exact = rebind_var[
                    BoundedFailureReason[Self.E, cleanup_bound]
                ](failure^)
                preserved = Exit[Op.A, Self.E].failure(exact^.into_reason())
            if frame[].refused_root:
                preserved = _root_refusal_exit(preserved^)
            return slot^.initialize(preserved^)._unsafe_erase()
        var raw = frame[].operation.settle_driver_loss()
        var exact = rebind_var[BoundedFailureReason[Self.E, cleanup_bound]](
            raw^
        )
        var exit = Exit[Op.A, Self.E].failure(exact^.into_reason())
        if frame[].refused_root:
            exit = _root_refusal_exit(exit^)
        return slot^.initialize(exit^)._unsafe_erase()

    @inline(.always)
    def map[
        B: Movable & Deinitable,
        transform: def(var Self.A) thin -> B,
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, mut storage: PreparedMemory) -> Effect[B, Self.E, Self.R]:
        """Append a typed pure transform without invoking it during construction.
        """
        return self^._bind_outcome[
            B, Self._map_outcome[B, transform], on_memory
        ](storage)

    @staticmethod
    def _map_outcome[
        B: Movable & Deinitable,
        transform: def(var Self.A) thin -> B,
    ](var value: Self.A, mut env: Self.R) -> Outcome[B, Self.E]:
        return Outcome[B, Self.E].success(transform(value^))

    def _bind_outcome[
        B: Movable & Deinitable,
        next_step: def(var Self.A, mut Self.R) thin -> Outcome[B, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, mut storage: PreparedMemory) -> Effect[B, Self.E, Self.R]:
        require_owned_capture[B]()
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        var result = Effect[B, Self.E, Self.R](on_memory)
        result._unsafe_head = self._unsafe_head^
        result._unsafe_tail = self._unsafe_tail^
        result._refusal = self._refusal^
        result._unsafe_cleanup_bound = self._unsafe_cleanup_bound
        if result._refusal:
            return result^
        try:
            var slot = storage.reserve[_Node[Self.R]]()
            var owner = (
                slot
                ^.initialize(
                    _Node[Self.R](
                        None,
                        Self._invoke_outcome[B, next_step],
                        None,
                        False,
                        None,
                        0,
                        Effect[B, Self.E, Self.R]._validate_output_layout,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if result._unsafe_tail:
                result._unsafe_tail.value()[].next = owner^
            else:
                result._unsafe_head = owner^
            result._unsafe_tail = tail
            result._needs_prepare = True
        except error:
            if source_refusal:
                result._set_refusal(source_refusal.take())
            else:
                result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_outcome[
        B: Movable & Deinitable,
        next_step: def(var Self.A, mut Self.R) thin -> Outcome[B, Self.E],
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        if not input:
            return _typed_transition[B, Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var owner = input.take()
        var environment = Pointer(to=env)
        var run_context = Pointer(to=context)

        def convert(
            var value: Exit[Self.A, Self.E]
        ) {environment, run_context} -> Exit[B, Self.E]:
            try:
                var successful = value^.take()
                if run_context[].interrupted():
                    return Exit[B, Self.E].failure(
                        FailureReason[Self.E].interrupted()
                    )
                return _lift(next_step(successful^, environment[]))
            except error:
                return Exit[B, Self.E].failure(error^)

        try:
            # SAFETY: constructor-paired predecessor and preflight-checked B
            # share this uniquely owned physical cell; convert cannot escape.
            owner._unsafe_transform[Exit[Self.A, Self.E], Exit[B, Self.E]](
                convert
            )
            return _typed_transition[B, Self.E](owner^, None, None, None)
        except error:
            return _typed_transition[B, Self.E](None, None, error^, None)

    def bind[
        B: Movable & Deinitable,
        next: def(var Self.A, mut Self.R) thin -> Effect[B, Self.E, Self.R],
        on_memory: def(MemoryError) thin -> Self.E,
        *,
        child_cleanup_bound: Int = -1,
    ](deinit self, mut storage: PreparedMemory) -> Effect[B, Self.E, Self.R]:
        """Append a data-dependent factory, admitted before factory invocation.
        """
        comptime assert (
            child_cleanup_bound >= -1
        ), "child cleanup bound must be nonnegative or unspecified"
        require_owned_capture[B]()
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        var bound = self._unsafe_cleanup_bound
        var result = Effect[B, Self.E, Self.R](on_memory)
        result._unsafe_head = self._unsafe_head^
        result._unsafe_tail = self._unsafe_tail^
        result._refusal = self._refusal^
        result._unsafe_cleanup_bound = -1
        if bound >= 0 and child_cleanup_bound >= 0:
            result._unsafe_cleanup_bound = max(bound, child_cleanup_bound)
        if result._refusal:
            return result^
        try:
            var slot = storage.reserve[_Node[Self.R]]()
            var owner = (
                slot
                ^.initialize(
                    _Node[Self.R](
                        None,
                        Self._invoke_bind[
                            B, next, on_memory, child_cleanup_bound
                        ],
                        None,
                        False,
                        None,
                        0,
                        Effect[B, Self.E, Self.R]._validate_output_layout,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if result._unsafe_tail:
                result._unsafe_tail.value()[].next = owner^
            else:
                result._unsafe_head = owner^
            result._unsafe_tail = tail
            result._needs_prepare = True
        except error:
            if source_refusal:
                result._set_refusal(source_refusal.take())
            else:
                result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_bind[
        B: Movable & Deinitable,
        next: def(var Self.A, mut Self.R) thin -> Effect[B, Self.E, Self.R],
        on_memory: def(MemoryError) thin -> Self.E,
        child_cleanup_bound: Int,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        def next_step(
            var value: Self.A, mut environment: Self.R
        ) -> Effect[B, Self.E, Self.R]:
            return next(value^, environment)

        return Self._invoke_bind_policy[B, child_cleanup_bound](
            capture,
            input^,
            admission^,
            env,
            context,
            fallback,
            on_memory,
            next_step,
        )

    @staticmethod
    @inline(.always)
    def _invoke_bind_policy[
        B: Movable & Deinitable,
        child_cleanup_bound: Int,
        Next: def(var Self.A, mut Self.R) -> Effect[B, Self.E, Self.R],
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
        on_memory: Optional[def(MemoryError) thin -> Self.E],
        next_step: Next,
    ) -> _Transition:
        if not input:
            return _typed_transition[B, Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var owner = input.take()
        var value: Optional[Self.A] = None

        def extract(
            var outcome: Exit[Self.A, Self.E]
        ) {mut value} -> Exit[B, Self.E]:
            try:
                value = outcome^.take()
                # A temporary initialized exit keeps exact destructor custody
                # until branch admission either replaces it or retires it.
                return Exit[B, Self.E].failure(
                    FailureReason[Self.E].interrupted()
                )
            except reason:
                return Exit[B, Self.E].failure(reason^)

        try:
            # SAFETY: constructor-paired input and checked B reuse its owner.
            owner._unsafe_transform[Exit[Self.A, Self.E], Exit[B, Self.E]](
                extract
            )
        except error:
            return _typed_transition[B, Self.E](None, None, error^, None)
        if not value or context.interrupted():
            return _typed_transition[B, Self.E](owner^, None, None, None)
        var control: Reservation[_RunFrame[Self.R]]
        var graph_slot: Reservation[Effect[B, Self.E, Self.R]]
        try:
            control = _reserve_step[_RunFrame[Self.R]](fallback, env, context)
            graph_slot = _reserve_step[Effect[B, Self.E, Self.R]](
                fallback, env, context
            )
        except error:
            var exit = _capacity_exit[B, Self.E](on_memory, error)
            return _typed_transition[B, Self.E](
                _replace_exit[B, Self.E](owner^, exit^), None, None, None
            )
        var graph = next_step(value.take(), env)
        if case .some(refusal) = graph._child_refusal[child_cleanup_bound]():
            var exit = _capacity_exit[B, Self.E](graph._on_memory, refusal)
            return _typed_transition[B, Self.E](
                _replace_exit[B, Self.E](owner^, exit^), None, None, None
            )
        guard case .some(entry) = graph._unsafe_entry() else:
            return _typed_transition[B, Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var child_needs_prepare = graph._has_prepare()
        var held = graph_slot^.initialize(graph^)._unsafe_erase()
        var frame = (
            control
            ^.initialize(
                _RunFrame[Self.R](
                    held^,
                    entry,
                    None,
                    None,
                    Effect[B, Self.E, Self.R]._deliver_preflight_refusal,
                    child_needs_prepare,
                )
            )._unsafe_erase()
        )
        return _typed_transition[B, Self.E](None, frame^, None, None)

    def zip[
        B: Movable & Deinitable,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        deinit self,
        var right: Effect[B, Self.E, Self.R],
        mut storage: PreparedMemory,
    ) -> Effect[Tuple[Self.A, B], Self.E, Self.R]:
        """Run left then right, retaining the left value across right suspension.
        """
        require_owned_capture[Self.A]()
        require_owned_capture[Effect[B, Self.E, Self.R]]()
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        var result = Effect[Tuple[Self.A, B], Self.E, Self.R](on_memory)
        result._unsafe_head = self._unsafe_head^
        result._unsafe_tail = self._unsafe_tail^
        result._refusal = self._refusal^
        result._unsafe_cleanup_bound = -1
        if self._unsafe_cleanup_bound >= 0 and right._unsafe_cleanup_bound >= 0:
            result._unsafe_cleanup_bound = max(
                self._unsafe_cleanup_bound, right._unsafe_cleanup_bound
            )
        if result._refusal:
            return result^
        try:
            var node_slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[Effect[B, Self.E, Self.R]]()
            var retained = right._try_clone_preserving_refusal(storage)
            var capture = capture_slot^.initialize(retained^)._unsafe_erase()
            var owner = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        capture^,
                        Self._invoke_zip[B, on_memory],
                        None,
                        False,
                        None,
                        0,
                        Effect[
                            Tuple[Self.A, B], Self.E, Self.R
                        ]._validate_output_layout,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if result._unsafe_tail:
                result._unsafe_tail.value()[].next = owner^
            else:
                result._unsafe_head = owner^
            result._unsafe_tail = tail
            result._needs_prepare = True
        except error:
            if source_refusal:
                result._set_refusal(source_refusal.take())
            else:
                result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_zip[
        B: Movable & Deinitable,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        comptime Pair = Tuple[Self.A, B]
        if not input:
            return _typed_transition[Tuple[Self.A, B], Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var output = input.take()
        var left: Optional[Self.A] = None

        def extract(
            var source: Exit[Self.A, Self.E]
        ) {mut left} -> Exit[Pair, Self.E]:
            try:
                left = source^.take()
                return Exit[Pair, Self.E].failure(
                    FailureReason[Self.E].interrupted()
                )
            except reason:
                return Exit[Pair, Self.E].failure(reason^)

        try:
            # SAFETY: zip's typed predecessor and pair layout were checked
            # before work. The source owner becomes the per-run pair carry.
            output._unsafe_transform[Exit[Self.A, Self.E], Exit[Pair, Self.E]](
                extract
            )
        except error:
            return _typed_transition[Tuple[Self.A, B], Self.E](
                None, None, error^, None
            )
        if not left or context.interrupted():
            return _typed_transition[Tuple[Self.A, B], Self.E](
                output^, None, None, None
            )
        try:
            var control = _reserve_step[_RunFrame[Self.R]](
                fallback, env, context
            )
            var graph_slot = _reserve_step[Effect[Pair, Self.E, Self.R]](
                fallback, env, context
            )
            var node_slot = _reserve_step[_Node[Self.R]](fallback, env, context)
            var value_slot = _reserve_step[_ZipState[Self.A, B, Self.E]](
                fallback, env, context
            )
            # SAFETY: the zip constructor installed this exact right recipe.
            var right = capture.unsafe_bitcast[Effect[B, Self.E, Self.R]]()
            var child = right[].try_clone_shared()
            if case .some(ref selected) = fallback:
                child._materialize(selected)
            else:
                child._materialize(env.memory())
            if child._refusal:
                var exit = _capacity_exit[Pair, Self.E](
                    child._on_memory, child._refusal.value()
                )
                return _typed_transition[Tuple[Self.A, B], Self.E](
                    _replace_exit[Pair, Self.E](output^, exit^),
                    None,
                    None,
                    None,
                )
            var graph = Effect[Pair, Self.E, Self.R](child._on_memory)
            graph._unsafe_cleanup_bound = child._unsafe_cleanup_bound
            graph._unsafe_tail = child._unsafe_tail
            if child._unsafe_head:
                graph._unsafe_head = child._unsafe_head.take()
            child._unsafe_tail = None
            graph._refusal = None
            var held_left = (
                value_slot
                ^.initialize(
                    _ZipState[Self.A, B, Self.E](left.take(), output^)
                )._unsafe_erase()
            )
            var combine = (
                node_slot
                ^.initialize(
                    _Node[Self.R](
                        held_left^,
                        Self._invoke_zip_pair[B],
                        None,
                        False,
                        None,
                        0,
                        Effect[Pair, Self.E, Self.R]._validate_output_layout,
                    )
                )._unsafe_erase()
            )
            var tail = combine._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if graph._unsafe_tail:
                graph._unsafe_tail.value()[].next = combine^
            else:
                graph._unsafe_head = combine^
            graph._unsafe_tail = tail
            graph._needs_prepare = True
            var entry = graph._unsafe_entry().value()
            var held = graph_slot^.initialize(graph^)._unsafe_erase()
            var frame = (
                control
                ^.initialize(
                    _RunFrame[Self.R](
                        held^,
                        entry,
                        None,
                        None,
                        Effect[Pair, Self.E, Self.R]._deliver_preflight_refusal,
                        True,
                    )
                )._unsafe_erase()
            )
            return _typed_transition[Tuple[Self.A, B], Self.E](
                None, frame^, None, None
            )
        except error:
            var exit = _capacity_exit[Pair, Self.E](on_memory, error)
            return _typed_transition[Tuple[Self.A, B], Self.E](
                _replace_exit[Pair, Self.E](output^, exit^), None, None, None
            )

    @staticmethod
    def _invoke_zip_pair[
        B: Movable & Deinitable
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        comptime Pair = Tuple[Self.A, B]
        if not input:
            return _typed_transition[Tuple[Self.A, B], Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var owner = input.take()
        # SAFETY: the right recipe's terminal type is B/E; this per-run
        # combine capture owns the unique left value until branch retirement.
        var source = owner^.unsafe_take[Exit[B, Self.E]]()
        var state = capture.unsafe_bitcast[_ZipState[Self.A, B, Self.E]]()
        if not state[].output or not state[].left:
            return _typed_transition[Tuple[Self.A, B], Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var output = state[].output.take()
        var result: Exit[Pair, Self.E]
        try:
            var right = source^.take()
            if context.interrupted():
                result = Exit[Pair, Self.E].failure(
                    FailureReason[Self.E].interrupted()
                )
            else:
                result = Exit[Pair, Self.E].success(
                    (state[].left.take(), right^)
                )
        except reason:
            result = Exit[Pair, Self.E].failure(reason^)
        return _typed_transition[Tuple[Self.A, B], Self.E](
            _replace_exit[Pair, Self.E](output^, result^), None, None, None
        )

    @staticmethod
    def all[
        count: Int,
        //,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        var programs: Array[Self, count],
        mut storage: PreparedMemory,
    ) -> Effect[
        Array[Self.A, count], Self.E, Self.R
    ]:
        """Run a fixed collection sequentially, retaining results inline."""
        var collected = Effect[
            Array[Optional[Self.A], count], Self.E, Self.R
        ].leaf[NoneType, Self._empty_collection[count], on_memory](
            None, storage
        )
        for program in programs^:
            var paired = collected^.zip[Self.A, on_memory](program^, storage)
            collected = paired^._bind_outcome[
                Array[Optional[Self.A], count],
                Self._append_collection[count, on_memory],
                on_memory,
            ](storage)
        return collected^._bind_outcome[
            Array[Self.A, count],
            Self._finish_collection[count, on_memory],
            on_memory,
        ](storage)

    @staticmethod
    def for_each[
        T: Copyable & Deinitable,
        count: Int,
        //,
        body: def(var T, mut Self.R) thin -> Self,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        var values: Array[T, count],
        mut storage: PreparedMemory,
    ) -> Effect[
        Array[Self.A, count], Self.E, Self.R
    ]:
        """Create and run each fixed input's effect lazily in input order."""
        var collected = Effect[
            Array[Optional[Self.A], count], Self.E, Self.R
        ].leaf[NoneType, Self._empty_collection[count], on_memory](
            None, storage
        )
        for value in values^:
            var input = Effect[T, Self.E, Self.R].leaf[
                T, Self._collection_input[T], on_memory
            ](value^, storage)
            var program = input^.bind[Self.A, body, on_memory](storage)
            var paired = collected^.zip[Self.A, on_memory](program^, storage)
            collected = paired^._bind_outcome[
                Array[Optional[Self.A], count],
                Self._append_collection[count, on_memory],
                on_memory,
            ](storage)
        return collected^._bind_outcome[
            Array[Self.A, count],
            Self._finish_collection[count, on_memory],
            on_memory,
        ](storage)

    @staticmethod
    def while_loop[
        C: Movable & Deinitable,
        condition: def(C, Self.R) thin -> Bool,
        body: def(C, mut Self.R) thin -> Effect[NoneType, Self.E, Self.R],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Effect[
        NoneType, Self.E, Self.R
    ]:
        comptime assert Self.A == NoneType, "while_loop has a unit success type"
        from .sequential import while_loop as run_loop

        return run_loop[C, Self.E, Self.R, condition, body, on_memory](
            capture^, storage
        )

    @staticmethod
    def for_each_sequential[
        C: Movable & Deinitable,
        It: EffectIterator,
        factory: def(C, Self.R) thin -> It,
        body: def(C, var It.Item, mut Self.R) thin -> Effect[
            NoneType, Self.E, Self.R
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var capture: C, mut storage: PreparedMemory) -> Effect[
        NoneType, Self.E, Self.R
    ]:
        comptime assert (
            Self.A == NoneType
        ), "for_each_sequential has a unit success type"
        from .sequential import for_each_sequential as walk

        return walk[C, It, Self.E, Self.R, factory, body, on_memory](
            capture^, storage
        )

    @staticmethod
    def _collection_input[
        T: Copyable & Deinitable
    ](value: T, mut env: Self.R,) -> Outcome[T, Self.E]:
        return Outcome[T, Self.E].success(value.copy())

    @staticmethod
    def _empty_collection[
        count: Int
    ](
        descriptor: NoneType,
        mut env: Self.R,
    ) -> Outcome[
        Array[Optional[Self.A], count], Self.E
    ]:
        return Outcome[Array[Optional[Self.A], count], Self.E].success(
            Array[Optional[Self.A], count]()
        )

    @staticmethod
    def _append_collection[
        count: Int,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        var pair: Tuple[Array[Optional[Self.A], count], Self.A],
        mut env: Self.R,
    ) -> Outcome[Array[Optional[Self.A], count], Self.E]:
        var values, value = pair^
        for index in range(count):
            if not values[index]:
                values[index] = value^
                return Outcome[Array[Optional[Self.A], count], Self.E].success(
                    values^
                )
        return Outcome[Array[Optional[Self.A], count], Self.E].failure(
            on_memory(MemoryError(MemoryError.InvalidLayout))
        )

    @staticmethod
    def _finish_collection[
        count: Int,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        var values: Array[Optional[Self.A], count],
        mut env: Self.R,
    ) -> Outcome[
        Array[Self.A, count], Self.E
    ]:
        for index in range(count):
            if not values[index]:
                return Outcome[Array[Self.A, count], Self.E].failure(
                    on_memory(MemoryError(MemoryError.InvalidLayout))
                )

        def take_at(index: Int) {mut values} -> Self.A:
            return values[index].take()

        return Outcome[Array[Self.A, count], Self.E].success(
            Array[Self.A, count](fill_with=take_at)
        )

    def tap[
        observe: def(Self.A, mut Self.R) thin -> Effect[
            NoneType, Self.E, Self.R
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, mut storage: PreparedMemory) -> Self:
        """Run an effectful observation, then deliver the original owned success.
        """
        return self^.bind[
            Self.A, Self._tap_step[observe, on_memory], on_memory
        ](storage)

    @staticmethod
    def _tap_step[
        observe: def(Self.A, mut Self.R) thin -> Effect[
            NoneType, Self.E, Self.R
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](var value: Self.A, mut env: Self.R) -> Self:
        var observation = observe(value, env)
        var original = Self.succeed_once[on_memory](value^, env.memory())
        var pair = original^.zip[NoneType, on_memory](
            observation^, env.memory()
        )
        return pair^.map[Self.A, Self._tap_value, on_memory](env.memory())

    @staticmethod
    def _tap_value(var pair: Tuple[Self.A, NoneType]) -> Self.A:
        var value, _ = pair^
        return value^

    def provide[
        Outer: HasMemory,
        Inner: HasMemory & Deinitable,
        //,
        clone_environment: def(Inner) thin raises Self.E -> Inner,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        deinit self,
        var environment: Inner,
        mut storage: PreparedMemory,
    ) -> Effect[Self.A, Self.E, Outer]:
        """Supply the complete R; create an owned environment for every run.

        Outer supplies wrapper memory only. The supplied inner R selects the
        inner program's storage and services, independently of Outer.
        """
        comptime assert (
            Inner == Self.R
        ), "provided environment must match Effect R"
        Self.audit_capture()
        var bound = self._unsafe_cleanup_bound
        var program = rebind_var[Effect[Self.A, Self.E, Inner]](self^)
        var result = Effect[Self.A, Self.E, Outer].unsafe_pending_reason[
            _ProvidedRecipe[Self.A, Self.E, Inner],
            _ProvidedOperation[Self.A, Self.E, Inner],
            Self._start_provided[Outer, Inner, clone_environment],
            on_memory,
        ](
            _ProvidedRecipe[Self.A, Self.E, Inner](program^, environment^),
            storage,
        )
        result._unsafe_cleanup_bound = bound
        return result^

    def provide_unclassified[
        Inner: HasMemory & Deinitable,
        //,
        Outer: HasMemory,
        clone_environment: def(Inner) thin raises MemoryError -> Inner,
    ](
        deinit self,
        var environment: Inner,
        storage: PreparedMemory,
    ) -> Effect[
        Self.A, Self.E, Outer
    ]:
        """Provide owned R while retaining physical clone refusal as Refusal."""
        comptime assert (
            Inner == Self.R
        ), "provided environment must match Effect R"
        Self.audit_capture()
        var bound = self._unsafe_cleanup_bound
        var program = rebind_var[Effect[Self.A, Self.E, Inner]](self^)
        var result = Effect[Self.A, Self.E, Outer].pending_reason_unclassified[
            _ProvidedRecipe[Self.A, Self.E, Inner],
            _ProvidedOperation[Self.A, Self.E, Inner],
            Self._start_provided_checked[Outer, Inner, clone_environment],
        ](
            _ProvidedRecipe[Self.A, Self.E, Inner](program^, environment^),
            storage,
        )
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def _start_provided_checked[
        Outer: HasMemory,
        Inner: HasMemory & Deinitable,
        clone_environment: def(Inner) thin raises MemoryError -> Inner,
    ](
        capture: _ProvidedRecipe[Self.A, Self.E, Inner],
        mut outer: Outer,
        context: RunContext,
    ) raises MemoryError -> _ProvidedOperation[Self.A, Self.E, Inner]:
        var loss_context = context._cleanup_context()
        var environment = clone_environment(capture.environment)
        var program = Pointer[
            Effect[Self.A, Self.E, Inner], ImmUntrackedOrigin
        ](unsafe_from_address=Int(Pointer(to=capture.program)))
        return _ProvidedOperation[Self.A, Self.E, Inner](
            unsafe_program=program,
            environment=environment^,
            failure=None,
            loss_context=loss_context^,
        )

    @staticmethod
    def _start_provided[
        Outer: HasMemory,
        Inner: HasMemory & Deinitable,
        clone_environment: def(Inner) thin raises Self.E -> Inner,
    ](
        capture: _ProvidedRecipe[Self.A, Self.E, Inner],
        mut outer: Outer,
    ) -> _ProvidedOperation[Self.A, Self.E, Inner]:
        # SAFETY: the pending node retains capture until this operation and
        # its borrowed cursor have settled and retired.
        var program = Pointer[
            Effect[Self.A, Self.E, Inner], ImmUntrackedOrigin
        ](unsafe_from_address=Int(Pointer(to=capture.program)))
        try:
            var environment = clone_environment(capture.environment)
            return _ProvidedOperation[Self.A, Self.E, Inner](
                unsafe_program=program,
                environment=environment^,
                failure=None,
            )
        except error:
            return _ProvidedOperation[Self.A, Self.E, Inner](
                unsafe_program=program,
                environment=None,
                failure=FailureReason[Self.E].expected(error^),
            )

    def map_error[
        E2: Movable & Deinitable,
        transform: def(var Self.E) thin -> E2,
        on_memory: def(MemoryError) thin -> E2,
        cleanup_bound: Int = -1,
    ](deinit self, mut storage: PreparedMemory) -> Effect[Self.A, E2, Self.R]:
        """Eagerly map every expected error, including an arbitrary cleanup chain.

        A nonnegative explicit bound selects preadmission before source work.
        Ordinary mapping admits its actual target demand before mapper callbacks.
        """
        comptime assert (
            cleanup_bound >= -1
        ), "cleanup bound must be -1 or nonnegative"
        comptime target_capacity = cleanup_bound
        require_owned_capture[E2]()
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        var result = Effect[Self.A, E2, Self.R](on_memory)
        result._unsafe_head = self._unsafe_head^
        result._unsafe_tail = self._unsafe_tail^
        result._refusal = self._refusal^
        result._unsafe_cleanup_bound = self._unsafe_cleanup_bound
        if result._refusal:
            return result^
        comptime if cleanup_bound >= 0:
            if result._unsafe_cleanup_bound < 0:
                result._set_refusal(
                    MemoryError(MemoryError.UnsupportedRunContract)
                )
                return result^
            if result._unsafe_cleanup_bound > cleanup_bound:
                result._set_refusal(
                    MemoryError(
                        MemoryError.ValueTooLarge,
                        result._unsafe_cleanup_bound,
                        cleanup_bound,
                    )
                )
                return result^
        try:
            var slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[Int]()
            var capture = (
                capture_slot
                ^.initialize(result._unsafe_cleanup_bound)._unsafe_erase()
            )
            var owner = (
                slot
                ^.initialize(
                    _Node[Self.R](
                        capture^,
                        Self._invoke_error[E2, transform, target_capacity],
                        None,
                        False,
                        Self._prepare_error[E2, target_capacity],
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if result._unsafe_tail:
                result._unsafe_tail.value()[].next = owner^
            else:
                result._unsafe_head = owner^
            result._unsafe_tail = tail
            result._needs_prepare = True
        except error:
            if source_refusal:
                result._set_refusal(source_refusal.take())
            else:
                result._set_refusal(error^)
        return result^

    def map_error_with[
        C: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Self.E) thin -> E2,
        on_memory: def(MemoryError) thin -> E2,
        cleanup_bound: Int = -1,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Effect[
        Self.A, E2, Self.R
    ]:
        """Map errors with an owned runtime capture and admitted cleanup demand.
        """
        return self^._map_error_selected[C, E2, transform, cleanup_bound](
            capture^, storage, on_memory
        )

    def _map_error_selected[
        C: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Self.E) thin -> E2,
        cleanup_bound: Int,
    ](
        deinit self,
        var capture: C,
        mut storage: PreparedMemory,
        on_memory: Optional[def(MemoryError) thin -> E2],
    ) -> Effect[Self.A, E2, Self.R]:
        comptime assert (
            cleanup_bound >= -1
        ), "cleanup bound must be -1 or nonnegative"
        comptime target_capacity = cleanup_bound
        require_owned_capture[C]()
        require_owned_capture[E2]()
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        var result = Effect[Self.A, E2, Self.R](on_memory)
        result._unsafe_head = self._unsafe_head^
        result._unsafe_tail = self._unsafe_tail^
        result._refusal = self._refusal^
        result._unsafe_cleanup_bound = self._unsafe_cleanup_bound
        if result._refusal:
            return result^
        comptime if cleanup_bound >= 0:
            if result._unsafe_cleanup_bound < 0:
                result._set_refusal(
                    MemoryError(MemoryError.UnsupportedRunContract)
                )
                return result^
            if result._unsafe_cleanup_bound > cleanup_bound:
                result._set_refusal(
                    MemoryError(
                        MemoryError.ValueTooLarge,
                        result._unsafe_cleanup_bound,
                        cleanup_bound,
                    )
                )
                return result^
        try:
            var slot = storage.reserve[_Node[Self.R]]()
            var capture_slot = storage.reserve[_ErrorMapCapture[C]]()
            var held = (
                capture_slot
                ^.initialize(
                    _ErrorMapCapture[C](result._unsafe_cleanup_bound, capture^)
                )._unsafe_erase()
            )
            var owner = (
                slot
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_error_with[
                            C, E2, transform, target_capacity
                        ],
                        None,
                        False,
                        Self._prepare_error_with[C, E2, target_capacity],
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if result._unsafe_tail:
                result._unsafe_tail.value()[].next = owner^
            else:
                result._unsafe_head = owner^
            result._unsafe_tail = tail
            result._needs_prepare = True
        except error:
            if source_refusal:
                result._set_refusal(source_refusal.take())
            else:
                result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_error[
        E2: Movable & Deinitable,
        transform: def(var Self.E) thin -> E2,
        cleanup_bound: Int,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        if not input:
            return _typed_transition[Self.A, E2](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        if not admission:
            return _typed_transition[Self.A, E2](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var prepared = admission.take()
        var state = (
            prepared^.unsafe_take[_ErrorMapState[Self.A, E2, cleanup_bound]]()
        )
        if not state.output:
            return _typed_transition[Self.A, E2](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var output = state.output.take()
        var owner = input.take()
        comptime if cleanup_bound < 0 and E2 != Self.E:

            def mapper(var original: Self.E) -> E2:
                return transform(original^)

            return Self._invoke_runtime_error[E2](
                owner^, output^, state.cleanup.value(), mapper
            )
        var source = owner^.unsafe_take[Exit[Self.A, Self.E]]()
        var result: Exit[Self.A, E2]
        try:
            result = Exit[Self.A, E2].success(source^.take())
        except error:
            comptime if E2 == Self.E:
                var mapped = (
                    error^._map_error_reusing[Self._same_error[E2, transform]]()
                )
                result = Exit[Self.A, E2].failure(
                    rebind_var[FailureReason[E2]](mapped^)
                )
            else:
                # The preparation walk admitted the verified source demand
                # before starting any source effect.
                var mapped = error^._unsafe_map_error_admitted[
                    E2, transform, max(cleanup_bound, 0)
                ](state.targets)
                result = Exit[Self.A, E2].failure(mapped^)
        return _typed_transition[Self.A, E2](
            output^.initialize(result^)._unsafe_erase(), None, None, None
        )

    @staticmethod
    def _invoke_error_with[
        C: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Self.E) thin -> E2,
        cleanup_bound: Int,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        if not input or not admission:
            return _typed_transition[Self.A, E2](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var prepared = admission.take()
        var state = (
            prepared^.unsafe_take[_ErrorMapState[Self.A, E2, cleanup_bound]]()
        )
        if not state.output:
            return _typed_transition[Self.A, E2](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var output = state.output.take()
        var owner = input.take()
        var pointer = capture.unsafe_bitcast[_ErrorMapCapture[C]]()
        comptime if cleanup_bound < 0 and E2 != Self.E:

            def mapper(var original: Self.E) {pointer} -> E2:
                return transform(pointer[].value, original^)

            return Self._invoke_runtime_error[E2](
                owner^, output^, state.cleanup.value(), mapper
            )
        # SAFETY: the constructor pairs the predecessor E and this concrete C.
        # Both synchronous mapper closures finish before this node/capture retires.
        var source = owner^.unsafe_take[Exit[Self.A, Self.E]]()
        var result: Exit[Self.A, E2]
        try:
            result = Exit[Self.A, E2].success(source^.take())
        except error:
            comptime if E2 == Self.E:

                def same_mapper(var original: Self.E) {pointer} -> Self.E:
                    return rebind_var[Self.E](
                        transform(pointer[].value, original^)
                    )

                var mapped = error^._map_error_reusing_with(same_mapper)
                result = Exit[Self.A, E2].failure(
                    rebind_var[FailureReason[E2]](mapped^)
                )
            else:

                def changed_mapper(var original: Self.E) {pointer} -> E2:
                    return transform(pointer[].value, original^)

                var mapped = error^._unsafe_map_error_admitted_with[
                    E2, max(cleanup_bound, 0)
                ](state.targets, changed_mapper)
                result = Exit[Self.A, E2].failure(mapped^)
        return _typed_transition[Self.A, E2](
            output^.initialize(result^)._unsafe_erase(), None, None, None
        )

    @staticmethod
    def _invoke_runtime_error[
        E2: Movable & Deinitable,
        F: def(var Self.E) -> E2,
    ](
        var owner: ErasedLease,
        var output: Reservation[Exit[Self.A, E2]],
        cleanup: PreparedMemory,
        mapper: F,
    ) -> _Transition:
        # The input remains initialized until every target is admitted. A real
        # refusal transfers this exact source cell to the already admitted exit.
        var source_pointer = owner._unsafe_data().unsafe_bitcast[
            Exit[Self.A, Self.E]
        ]()
        var needed = source_pointer[].visit(
            lambda (value: Self.A) -> Int: 0,
            lambda (
                reason: FailureReason[Self.E]
            ) -> Int: reason.cleanup_count(),
        )
        var targets: RuntimeErrorMapTarget[E2]
        try:
            targets = RuntimeErrorMapTarget[E2](cleanup, needed)
        except error:
            var refusal = Refusal.with_source_cause(
                error.requested,
                error.available,
                0,
                error.code,
                unsafe_source=owner^,
            )
            refusal.resource = error.resource
            refusal.control = error.control
            refusal.key = error.key
            refusal.region = error.region
            var refused = Exit[Self.A, E2].failure(
                FailureReason[E2].refused(refusal^)
            )
            return _typed_transition[Self.A, E2](
                output^.initialize(refused^)._unsafe_erase(), None, None, None
            )
        var source = owner^.unsafe_take[Exit[Self.A, Self.E]]()
        var result: Exit[Self.A, E2]
        try:
            result = Exit[Self.A, E2].success(source^.take())
        except reason:
            var mapped = reason^._unsafe_map_error_target_with(targets, mapper)
            result = Exit[Self.A, E2].failure(mapped^)
        return _typed_transition[Self.A, E2](
            output^.initialize(result^)._unsafe_erase(), None, None, None
        )

    @staticmethod
    def _prepare_error_with[
        C: Movable & Deinitable,
        E2: Movable & Deinitable,
        cleanup_bound: Int,
    ](
        capture: Optional[Pointer[UInt8, MutUntrackedOrigin]],
        mut env: Self.R,
        work: PreparedMemory,
        cleanup: PreparedMemory,
    ) -> Outcome[ErasedLease, MemoryError]:
        guard case .some(pointer) = capture else:
            return Outcome[ErasedLease, MemoryError].failure(
                MemoryError(MemoryError.InvalidLayout)
            )
        var demand = (
            0 if E2
            == Self.E else pointer.unsafe_bitcast[
                _ErrorMapCapture[C]
            ]()[].demand
        )
        return Self._prepare_error_demand[E2, cleanup_bound](
            demand, work, cleanup
        )

    @staticmethod
    def _same_error[
        E2: Movable & Deinitable,
        transform: def(var Self.E) thin -> E2,
    ](var error: Self.E) -> Self.E:
        comptime assert Self.E == E2
        return rebind_var[Self.E](transform(error^))

    @staticmethod
    def _prepare_error[
        E2: Movable & Deinitable, cleanup_bound: Int
    ](
        capture: Optional[Pointer[UInt8, MutUntrackedOrigin]],
        mut env: Self.R,
        work: PreparedMemory,
        cleanup: PreparedMemory,
    ) -> Outcome[ErasedLease, MemoryError]:
        guard case .some(pointer) = capture else:
            return Outcome[ErasedLease, MemoryError].failure(
                MemoryError(MemoryError.InvalidLayout)
            )
        var demand = 0 if E2 == Self.E else pointer.unsafe_bitcast[Int]()[]
        return Self._prepare_error_demand[E2, cleanup_bound](
            demand, work, cleanup
        )

    @staticmethod
    def _prepare_error_demand[
        E2: Movable & Deinitable,
        cleanup_bound: Int,
    ](demand: Int, work: PreparedMemory, cleanup: PreparedMemory) -> Outcome[
        ErasedLease, MemoryError
    ]:
        try:
            var slot = work.reserve[_ErrorMapState[Self.A, E2, cleanup_bound]]()
            var output = work.reserve[Exit[Self.A, E2]]()
            var targets = ErrorMapAdmission[E2, max(cleanup_bound, 0)](
                cleanup, 0 if cleanup_bound < 0 else demand
            )
            var selected: Optional[PreparedMemory] = None
            comptime if cleanup_bound < 0 and E2 != Self.E:
                selected = cleanup.try_clone()
            return Outcome[ErasedLease, MemoryError].success(
                slot
                ^.initialize(
                    _ErrorMapState[Self.A, E2, cleanup_bound](
                        targets^, output^, selected^
                    )
                )._unsafe_erase()
            )
        except error:
            return Outcome[ErasedLease, MemoryError].failure(error^)

    def _fold_with[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Exit[Self.A, Self.E]) thin -> Exit[B, E2],
        on_memory: def(MemoryError) thin -> E2,
        cancel_success: Bool,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Effect[
        B, E2, Self.R
    ]:
        """Process the complete unclassified exit, including runtime reasons."""
        return self^._fold_selected[C, B, E2, transform, cancel_success](
            capture^, storage, on_memory
        )

    def _fold_selected[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Exit[Self.A, Self.E]) thin -> Exit[B, E2],
        cancel_success: Bool,
    ](
        deinit self,
        var capture: C,
        mut storage: PreparedMemory,
        on_memory: Optional[def(MemoryError) thin -> E2],
    ) -> Effect[B, E2, Self.R]:
        require_owned_capture[C]()
        require_owned_capture[B]()
        require_owned_capture[E2]()
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        var result = Effect[B, E2, Self.R](on_memory)
        result._unsafe_head = self._unsafe_head^
        result._unsafe_tail = self._unsafe_tail^
        result._refusal = self._refusal^
        result._unsafe_cleanup_bound = -1
        if result._refusal:
            return result^
        try:
            var slot = storage.reserve[_Node[Self.R]]()
            var captured = (
                storage.reserve[C]().initialize(capture^)._unsafe_erase()
            )
            var owner = (
                slot
                ^.initialize(
                    _Node[Self.R](
                        captured^,
                        Self._invoke_fold_with[
                            C, B, E2, transform, cancel_success
                        ],
                        None,
                        False,
                        None,
                        0,
                        Effect[B, E2, Self.R]._validate_output_layout,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if result._unsafe_tail:
                result._unsafe_tail.value()[].next = owner^
            else:
                result._unsafe_head = owner^
            result._unsafe_tail = tail
            result._needs_prepare = True
        except error:
            if source_refusal:
                result._set_refusal(source_refusal.take())
            else:
                result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_fold_with[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Exit[Self.A, Self.E]) thin -> Exit[B, E2],
        cancel_success: Bool,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        if not input:
            return _typed_transition[B, E2](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var owner = input.take()
        var data = capture.unsafe_bitcast[C]()
        var run_context = Pointer(to=context)

        def convert(
            var source: Exit[Self.A, Self.E]
        ) {data, run_context} -> Exit[B, E2]:
            comptime if E2 == Self.E:
                if run_context[]._storage_mismatch and source.is_failure():
                    return rebind_var[Exit[B, E2]](
                        _forward_failure[Self.A, B, Self.E](source^)
                    )
            comptime if cancel_success:
                return transform(
                    data[], _cancel_success(source^, run_context[])
                )
            else:
                return transform(data[], source^)

        try:
            # SAFETY: the constructor fixes capture C and both exact Exit types;
            # the synchronous closure borrows data only during this invocation.
            owner._unsafe_transform[Exit[Self.A, Self.E], Exit[B, E2]](convert)
            return _typed_transition[B, E2](owner^, None, None, None)
        except error:
            return _typed_transition[B, E2](None, None, error^, None)

    def fold_exit_with[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Exit[Self.A, Self.E]) thin -> Exit[B, E2],
        on_memory: def(MemoryError) thin -> E2,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Effect[
        B, E2, Self.R
    ]:
        return self^._fold_with[C, B, E2, transform, on_memory, False](
            capture^, storage
        )

    def map_with[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        transform: def(C, var Self.A) thin -> B,
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Effect[
        B, Self.E, Self.R
    ]:
        var bound = self._unsafe_cleanup_bound
        var result = self^._fold_with[
            C, B, Self.E, Self._map_exit_with[C, B, transform], on_memory, True
        ](capture^, storage)
        result._unsafe_cleanup_bound = bound
        return result^

    def fold_exit_with_unclassified[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        transform: def(C, var Exit[Self.A, Self.E]) thin -> Exit[B, Self.E],
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Effect[
        B, Self.E, Self.R
    ]:
        """Transform an owned exit without manufacturing E for physical refusal.
        """
        return self^._fold_selected[C, B, Self.E, transform, True](
            capture^, storage, None
        )

    def fold_exit_as_unclassified[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Exit[Self.A, Self.E]) thin -> Exit[B, E2],
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Effect[
        B, E2, Self.R
    ]:
        """Change typed outcomes while preserving physical refusal as refusal.
        """
        return self^._fold_selected[C, B, E2, transform, True](
            capture^, storage, None
        )

    def fold_exit_with_storage[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Exit[Self.A, Self.E]) thin -> Exit[B, E2],
    ](
        deinit self,
        construction: EffectConstruction[E2, Self.R],
        var capture: C,
    ) -> Effect[B, E2, Self.R]:
        """Fold the complete exit using the selected runtime capacity policy."""
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            if self._refusal:
                return Effect[B, E2, Self.R].refused(
                    self._refusal.take(), construction._on_memory
                )
            return Effect[B, E2, Self.R].refused(
                error^, construction._on_memory
            )
        return self^._fold_selected[C, B, E2, transform, False](
            capture^, storage, construction._on_memory
        )

    @staticmethod
    def _map_exit_with[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        transform: def(C, var Self.A) thin -> B,
    ](capture: C, var source: Exit[Self.A, Self.E]) -> Exit[B, Self.E]:
        try:
            return Exit[B, Self.E].success(transform(capture, source^.take()))
        except reason:
            return Exit[B, Self.E].failure(reason^)

    def bind_with[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(C, var Self.A, mut Self.R) thin -> Effect[B, Self.E, Self.R],
        on_memory: def(MemoryError) thin -> Self.E,
        *,
        child_cleanup_bound: Int = -1,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Effect[
        B, Self.E, Self.R
    ]:
        return self^._bind_captured[C, B, next, child_cleanup_bound](
            capture^, storage, on_memory
        )

    def flat_map_with_unclassified[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(C, var Self.A, mut Self.R) thin -> Effect[B, Self.E, Self.R],
        *,
        child_cleanup_bound: Int = -1,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Effect[
        B, Self.E, Self.R
    ]:
        """Bind with owned capture and raw physical admission refusal."""
        return self^._bind_captured[C, B, next, child_cleanup_bound](
            capture^, storage, None
        )

    def _bind_captured[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(C, var Self.A, mut Self.R) thin -> Effect[B, Self.E, Self.R],
        child_cleanup_bound: Int,
    ](
        deinit self,
        var capture: C,
        mut storage: PreparedMemory,
        on_memory: Optional[def(MemoryError) thin -> Self.E],
    ) -> Effect[B, Self.E, Self.R]:
        comptime assert (
            child_cleanup_bound >= -1
        ), "child cleanup bound must be nonnegative or unspecified"
        require_owned_capture[C]()
        require_owned_capture[B]()
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        var bound = self._unsafe_cleanup_bound
        var result = Effect[B, Self.E, Self.R](on_memory)
        result._unsafe_head = self._unsafe_head^
        result._unsafe_tail = self._unsafe_tail^
        result._refusal = self._refusal^
        result._unsafe_cleanup_bound = -1
        if bound >= 0 and child_cleanup_bound >= 0:
            result._unsafe_cleanup_bound = max(bound, child_cleanup_bound)
        if result._refusal:
            return result^
        try:
            var node = storage.reserve[_Node[Self.R]]()
            var captured = (
                storage.reserve[_StoredBindCapture[C, Self.E]]()
                .initialize(_StoredBindCapture[C, Self.E](capture^, on_memory))
                ._unsafe_erase()
            )
            var owner = (
                node
                ^.initialize(
                    _Node[Self.R](
                        captured^,
                        Self._invoke_bind_captured[
                            C, B, next, child_cleanup_bound
                        ],
                        None,
                        False,
                        None,
                        0,
                        Effect[B, Self.E, Self.R]._validate_output_layout,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if result._unsafe_tail:
                result._unsafe_tail.value()[].next = owner^
            else:
                result._unsafe_head = owner^
            result._unsafe_tail = tail
            result._needs_prepare = True
        except error:
            if source_refusal:
                result._set_refusal(source_refusal.take())
            else:
                result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_bind_captured[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(C, var Self.A, mut Self.R) thin -> Effect[B, Self.E, Self.R],
        child_cleanup_bound: Int,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var data = capture.unsafe_bitcast[_StoredBindCapture[C, Self.E]]()

        def next_step(
            var value: Self.A, mut environment: Self.R
        ) {data} -> Effect[B, Self.E, Self.R]:
            return next(data[].value, value^, environment)

        return Self._invoke_bind_policy[B, child_cleanup_bound](
            capture,
            input^,
            admission^,
            env,
            context,
            fallback,
            data[].on_memory,
            next_step,
        )

    def _bind_captured_once[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(var C, var Self.A, mut Self.R) thin -> Effect[
            B, Self.E, Self.R
        ],
        child_cleanup_bound: Int,
    ](
        deinit self,
        var capture: C,
        mut storage: PreparedMemory,
        on_memory: Optional[def(MemoryError) thin -> Self.E],
    ) -> Effect[B, Self.E, Self.R]:
        comptime assert (
            child_cleanup_bound >= -1
        ), "child cleanup bound must be nonnegative or unspecified"
        require_owned_capture[C]()
        require_owned_capture[B]()
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        var bound = self._unsafe_cleanup_bound
        var result = Effect[B, Self.E, Self.R](on_memory)
        result._unsafe_head = self._unsafe_head^
        result._unsafe_tail = self._unsafe_tail^
        result._refusal = self._refusal^
        result._unsafe_cleanup_bound = -1
        if bound >= 0 and child_cleanup_bound >= 0:
            result._unsafe_cleanup_bound = max(bound, child_cleanup_bound)
        if result._refusal:
            return result^
        try:
            var node = storage.reserve[_Node[Self.R]]()
            var captured = (
                storage.reserve[_StoredBindCapture[_Once[C], Self.E]]()
                .initialize(
                    _StoredBindCapture[_Once[C], Self.E](
                        _Once[C](capture^), on_memory
                    )
                )
                ._unsafe_erase()
            )
            var owner = (
                node
                ^.initialize(
                    _Node[Self.R](
                        captured^,
                        Self._invoke_bind_captured_once[
                            C, B, next, child_cleanup_bound
                        ],
                        None,
                        False,
                        None,
                        0,
                        Effect[B, Self.E, Self.R]._validate_output_layout,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if result._unsafe_tail:
                result._unsafe_tail.value()[].next = owner^
            else:
                result._unsafe_head = owner^
            result._unsafe_tail = tail
            result._needs_prepare = True
        except error:
            if source_refusal:
                result._set_refusal(source_refusal.take())
            else:
                result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_bind_captured_once[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(var C, var Self.A, mut Self.R) thin -> Effect[
            B, Self.E, Self.R
        ],
        child_cleanup_bound: Int,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        var data = capture.unsafe_bitcast[
            _StoredBindCapture[_Once[C], Self.E]
        ]()

        def next_step(
            var value: Self.A, mut environment: Self.R
        ) {data} -> Effect[B, Self.E, Self.R]:
            var expected = Int64(0)
            if not data[].value.claim.compare_exchange(expected, 1):
                return Effect[B, Self.E, Self.R].from_exit_once_unclassified(
                    Exit[B, Self.E].failure(Self._default_once_consumed()),
                    environment.memory(),
                )
            if not data[].value.value:
                return Effect[B, Self.E, Self.R].from_exit_once_unclassified(
                    Exit[B, Self.E].failure(Self._default_once_consumed()),
                    environment.memory(),
                )
            var owned_cap = data[].value.value.take()
            return next(owned_cap^, value^, environment)

        return Self._invoke_bind_policy[B, child_cleanup_bound](
            capture,
            input^,
            admission^,
            env,
            context,
            fallback,
            data[].on_memory,
            next_step,
        )

    @inline(.always)
    def flat_map[
        B: Movable & Deinitable,
        next: def(var Self.A, mut Self.R) thin -> Effect[B, Self.E, Self.R],
        on_memory: def(MemoryError) thin -> Self.E,
        *,
        child_cleanup_bound: Int = -1,
    ](deinit self, mut storage: PreparedMemory) -> Effect[B, Self.E, Self.R]:
        return self^.bind[
            B, next, on_memory, child_cleanup_bound=child_cleanup_bound
        ](storage)

    @inline(.always)
    def catch_all[
        handler: def(var Self.E, mut Self.R) thin -> Self,
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, mut storage: PreparedMemory) -> Self:
        return self^._catch_selected[NoneType, Self._catch[handler]](
            None, storage, on_memory
        )

    @staticmethod
    def _catch[
        handler: def(var Self.E, mut Self.R) thin -> Self,
    ](capture: NoneType, var error: Self.E, mut env: Self.R) -> Self:
        return handler(error^, env)

    @inline(.always)
    def catch_all_with[
        C: Movable & Deinitable,
        handler: def(C, var Self.E, mut Self.R) thin -> Self,
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Self:
        return self^._catch_selected[C, handler](capture^, storage, on_memory)

    def _catch_selected[
        C: Movable & Deinitable,
        handler: def(C, var Self.E, mut Self.R) thin -> Self,
    ](
        deinit self,
        var capture: C,
        mut storage: PreparedMemory,
        on_memory: Optional[def(MemoryError) thin -> Self.E],
    ) -> Self:
        require_owned_capture[C]()
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        var source_needs_prepare = self._has_prepare()
        var result = Self(on_memory)
        result._unsafe_head = self._unsafe_head^
        result._unsafe_tail = self._unsafe_tail^
        result._refusal = self._refusal^
        result._unsafe_cleanup_bound = -1
        result._needs_prepare = source_needs_prepare
        if result._refusal:
            return result^
        try:
            var slot = storage.reserve[_Node[Self.R]]()
            var captured = (
                storage.reserve[_StoredBindCapture[C, Self.E]]()
                .initialize(_StoredBindCapture[C, Self.E](capture^, on_memory))
                ._unsafe_erase()
            )
            var owner = (
                slot
                ^.initialize(
                    _Node[Self.R](
                        captured^,
                        Self._invoke_catch[C, handler],
                        None,
                        False,
                        None,
                        0,
                        None,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if result._unsafe_tail:
                result._unsafe_tail.value()[].next = owner^
            else:
                result._unsafe_head = owner^
            result._unsafe_tail = tail
        except error:
            if source_refusal:
                result._set_refusal(source_refusal.take())
            else:
                result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_catch[
        C: Movable & Deinitable,
        handler: def(C, var Self.E, mut Self.R) thin -> Self,
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        if not input:
            return _typed_transition[Self.A, Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var owner = input.take()
        var source = owner._unsafe_data().unsafe_bitcast[Exit[Self.A, Self.E]]()
        var recoverable = source[].visit(
            lambda (value: Self.A) -> Bool: False,
            lambda (
                reason: FailureReason[Self.E]
            ) -> Bool: reason.is_expected(),
        )
        if not recoverable or context._storage_mismatch:
            return _typed_transition[Self.A, Self.E](owner^, None, None, None)

        def select(var outcome: Exit[Self.A, Self.E]) -> Exit[Self.E, Self.E]:
            try:
                _ = outcome^.take()
                return Exit[Self.E, Self.E].failure(
                    FailureReason[Self.E].interrupted()
                )
            except reason:
                try:
                    return Exit[Self.E, Self.E].success(reason^.take_expected())
                except preserved:
                    return Exit[Self.E, Self.E].failure(preserved^)

        try:
            # Only the bare expected arm reaches this in-place normalization.
            # Its owned E fits the existing FailureReason[E] storage.
            owner._unsafe_transform[Exit[Self.A, Self.E], Exit[Self.E, Self.E]](
                select
            )
        except error:
            return _typed_transition[Self.A, Self.E](None, None, error^, None)
        var data = capture.unsafe_bitcast[_StoredBindCapture[C, Self.E]]()

        def recover(var error: Self.E, mut environment: Self.R) {data} -> Self:
            return handler(data[].value, error^, environment)

        return Effect[Self.E, Self.E, Self.R]._invoke_bind_policy[Self.A, -1](
            capture,
            owner^,
            admission^,
            env,
            context,
            fallback,
            data[].on_memory,
            recover,
        )

    def fold_exit[
        B: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(var Exit[Self.A, Self.E]) thin -> Exit[B, E2],
        on_memory: def(MemoryError) thin -> E2,
    ](deinit self, mut storage: PreparedMemory) -> Effect[B, E2, Self.R]:
        """Process the complete unclassified exit, including runtime reasons."""
        require_owned_capture[B]()
        require_owned_capture[E2]()
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        var result = Effect[B, E2, Self.R](on_memory)
        result._unsafe_head = self._unsafe_head^
        result._unsafe_tail = self._unsafe_tail^
        result._refusal = self._refusal^
        result._unsafe_cleanup_bound = -1
        if result._refusal:
            return result^
        try:
            var slot = storage.reserve[_Node[Self.R]]()
            var owner = (
                slot
                ^.initialize(
                    _Node[Self.R](
                        None,
                        Self._invoke_fold[B, E2, transform],
                        None,
                        False,
                        None,
                        0,
                        Effect[B, E2, Self.R]._validate_output_layout,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            if result._unsafe_tail:
                result._unsafe_tail.value()[].next = owner^
            else:
                result._unsafe_head = owner^
            result._unsafe_tail = tail
            result._needs_prepare = True
        except error:
            if source_refusal:
                result._set_refusal(source_refusal.take())
            else:
                result._set_refusal(error^)
        return result^

    @staticmethod
    def _invoke_fold[
        B: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(var Exit[Self.A, Self.E]) thin -> Exit[B, E2],
    ](
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        if not input:
            return _typed_transition[B, E2](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var owner = input.take()

        var closing = context._storage_mismatch

        def convert(var value: Exit[Self.A, Self.E]) {closing} -> Exit[B, E2]:
            comptime if E2 == Self.E:
                if closing and value.is_failure():
                    return rebind_var[Exit[B, E2]](
                        _forward_failure[Self.A, B, Self.E](value^)
                    )
            return transform(value^)

        try:
            # SAFETY: the node constructor fixes T/U and the nonraising
            # transform; preflight validates the original slab's U layout.
            owner._unsafe_transform[Exit[Self.A, Self.E], Exit[B, E2]](convert)
            return _typed_transition[B, E2](owner^, None, None, None)
        except error:
            return _typed_transition[B, E2](None, None, error^, None)

    def uninterruptible(deinit self, mut storage: PreparedMemory) -> Self:
        """Mask an accepted body, then restore and publish to the parent.

        An already interrupted ordinary run still skips this body. Cleanup
        already accepted by a parent runs under that parent's ambient mask.
        """
        self._unsafe_reserved_node = None
        self._unsafe_reserved_invoke = None
        var source_refusal = self._refusal.copy()
        self._materialize(storage)
        if self._refusal:
            return self^
        if not self._unsafe_head or not self._unsafe_tail:
            self._set_refusal(MemoryError(MemoryError.InvalidLayout))
            return self^
        try:
            var start_slot = storage.reserve[_Node[Self.R]]()
            var end_slot = storage.reserve[_Node[Self.R]]()
            var end = (
                end_slot
                ^.initialize(
                    _Node[Self.R](
                        None,
                        Self._invoke_unmask,
                        None,
                        False,
                        Self._prepare_unmask,
                        -1,
                        None,
                    )
                )._unsafe_erase()
            )
            var tail = end._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            self._unsafe_tail.value()[].next = end^
            var head = self._unsafe_head.take()
            var start = (
                start_slot
                ^.initialize(
                    _Node[Self.R](
                        None,
                        Self._invoke_mask_start,
                        head^,
                        False,
                        None,
                        1,
                        None,
                    )
                )._unsafe_erase()
            )
            self._unsafe_head = start^
            self._unsafe_tail = tail
            self._needs_prepare = True
        except error:
            if source_refusal:
                self._set_refusal(source_refusal.take())
            else:
                self._set_refusal(error^)
        return self^

    @staticmethod
    def _invoke_mask_start(
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        # A mask-start node is handled as control before callback dispatch.
        return _Transition(
            None, None, MemoryError(MemoryError.InvalidLayout), None
        )

    @staticmethod
    def _prepare_unmask(
        capture: Optional[Pointer[UInt8, MutUntrackedOrigin]],
        mut env: Self.R,
        work: PreparedMemory,
        cleanup: PreparedMemory,
    ) -> Outcome[ErasedLease, MemoryError]:
        try:
            var control = cleanup.reserve[Reservation[Exit[Self.A, Self.E]]]()
            var output = cleanup.reserve[Exit[Self.A, Self.E]]()
            return Outcome[ErasedLease, MemoryError].success(
                control^.initialize(output^)._unsafe_erase()
            )
        except error:
            return Outcome[ErasedLease, MemoryError].failure(error^)

    @staticmethod
    def _invoke_unmask(
        capture: Pointer[UInt8, MutUntrackedOrigin],
        var input: Optional[ErasedLease],
        var admission: Optional[ErasedLease],
        mut env: Self.R,
        mut context: RunContext,
        fallback: Optional[PreparedMemory],
    ) -> _Transition:
        if not admission or not input:
            return _typed_transition[Self.A, Self.E](
                None, None, MemoryError(MemoryError.InvalidLayout), None
            )
        var admitted = admission.take()
        var output = admitted^.unsafe_take[Reservation[Exit[Self.A, Self.E]]]()
        var owner = input.take()
        var exit = owner^.unsafe_take[Exit[Self.A, Self.E]]()
        return _typed_transition[Self.A, Self.E](
            output^.initialize(exit^)._unsafe_erase(),
            None,
            None,
            None,
        )

    def either[
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, mut storage: PreparedMemory) -> Effect[
        Outcome[Self.A, Self.E], Self.E, Self.R
    ]:
        """Expose success or expected failure as data; preserve runtime reasons.
        """
        var bound = self._unsafe_cleanup_bound
        var result = self^.fold_exit[
            Outcome[Self.A, Self.E], Self.E, Self._either, on_memory
        ](storage)
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def _either(
        var source: Exit[Self.A, Self.E]
    ) -> Exit[Outcome[Self.A, Self.E], Self.E]:
        comptime Result = Outcome[Self.A, Self.E]
        try:
            return Exit[Result, Self.E].success(Result.success(source^.take()))
        except reason:
            try:
                return Exit[Result, Self.E].success(
                    Result.failure(reason^.take_expected())
                )
            except preserved:
                return Exit[Result, Self.E].failure(preserved^)

    def result[
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, mut storage: PreparedMemory) -> Effect[
        Outcome[Self.A, Self.E], Self.E, Self.R
    ]:
        """Alias of either, using Mojo Outcome as the result data type."""
        return self^.either[on_memory](storage)

    def option[
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, mut storage: PreparedMemory) -> Effect[
        Optional[Self.A], Self.E, Self.R
    ]:
        """Expose success as some and expected failure as none."""
        var bound = self._unsafe_cleanup_bound
        var result = self^.fold_exit[
            Optional[Self.A], Self.E, Self._option, on_memory
        ](storage)
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def _option(
        var source: Exit[Self.A, Self.E]
    ) -> Exit[Optional[Self.A], Self.E]:
        try:
            return Exit[Optional[Self.A], Self.E].success(source^.take())
        except reason:
            try:
                _ = reason^.take_expected()
                return Exit[Optional[Self.A], Self.E].success(None)
            except preserved:
                return Exit[Optional[Self.A], Self.E].failure(preserved^)

    def sandbox[
        on_defect: def(Defect) thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, mut storage: PreparedMemory) -> Self:
        """Map a top-level defect to E; preserve structured cleanup failures."""
        var bound = self._unsafe_cleanup_bound
        var result = self^.fold_exit[
            Self.A, Self.E, Self._sandbox[on_defect], on_memory
        ](storage)
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def _sandbox[
        on_defect: def(Defect) thin -> Self.E,
    ](var source: Exit[Self.A, Self.E]) -> Exit[Self.A, Self.E]:
        try:
            return Exit[Self.A, Self.E].success(source^.take())
        except reason:
            try:
                var defect = reason^.take_defect()
                return Exit[Self.A, Self.E].failure(
                    FailureReason[Self.E].expected(on_defect(defect))
                )
            except preserved:
                return Exit[Self.A, Self.E].failure(preserved^)

    def materialize_exit(
        deinit self, mut storage: PreparedMemory
    ) -> Effect[Exit[Self.A, Self.E], Infallible, Self.R]:
        """Own the complete source exit as data, with no expected outer error.

        Physical refusal and other runtime reasons remain unclassified.
        """
        var result = self^._fold_selected[
            NoneType,
            Exit[Self.A, Self.E],
            Infallible,
            Self._materialize_exit,
            False,
        ](None, storage, None)
        result._unsafe_cleanup_bound = 0
        return result^

    @staticmethod
    def _materialize_exit(
        capture: NoneType,
        var source: Exit[Self.A, Self.E],
    ) -> Exit[Exit[Self.A, Self.E], Infallible]:
        return Exit[Exit[Self.A, Self.E], Infallible].success(source^)

    def try_map_in[
        C: Movable & Deinitable,
        FactoryCapture: Movable & Deinitable,
        B: Movable & Deinitable,
        select: def(Self.R) thin raises MemoryError -> PreparedMemory,
        factory: def(var FactoryCapture) thin -> C,
        transform: def(C, var Self.A) thin -> B,
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        deinit self, environment: Self.R, var factory_capture: FactoryCapture
    ) raises CompositionRefusal[Self] -> Effect[B, Self.E, Self.R]:
        require_owned_capture[C]()
        require_owned_capture[B]()
        try:
            var storage = select(environment)
            var node = storage.reserve[_Node[Self.R]]()
            var capture = storage.reserve[C]()
            # Retain and materialize a private wrapper before factory work. A
            # refusal destroys only this attempt and returns the original source.
            var retained = self.try_clone_recipe(storage)
            retained._materialize(storage)
            if retained._refusal:
                raise retained._refusal.value().copy()
            var callback = factory(factory_capture^)
            var held = capture^.initialize(callback^)._unsafe_erase()
            var owner = (
                node
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_fold_with[
                            C,
                            B,
                            Self.E,
                            Self._map_exit_with[C, B, transform],
                            True,
                        ],
                        None,
                        False,
                        None,
                        0,
                        Effect[B, Self.E, Self.R]._validate_output_layout,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            retained._unsafe_tail.value()[].next = owner^
            var result = Effect[B, Self.E, Self.R](on_memory)
            result._refusal = None
            result._unsafe_cleanup_bound = self._unsafe_cleanup_bound
            result._unsafe_head = retained^._take_recipe_head()
            result._unsafe_tail = tail
            result._needs_prepare = True
            return result^
        except error:
            raise CompositionRefusal[Self](error^, self^)

    def try_flat_map_in[
        C: Movable & Deinitable,
        FactoryCapture: Movable & Deinitable,
        B: Movable & Deinitable,
        select: def(Self.R) thin raises MemoryError -> PreparedMemory,
        factory: def(var FactoryCapture) thin -> C,
        next: def(C, var Self.A, mut Self.R) thin -> Effect[B, Self.E, Self.R],
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        deinit self, environment: Self.R, var factory_capture: FactoryCapture
    ) raises CompositionRefusal[Self] -> Effect[B, Self.E, Self.R]:
        require_owned_capture[C]()
        require_owned_capture[B]()
        try:
            var storage = select(environment)
            var node = storage.reserve[_Node[Self.R]]()
            var capture = storage.reserve[_StoredBindCapture[C, Self.E]]()
            # Retain and materialize a private wrapper before factory work. A
            # refusal destroys only this attempt and returns the original source.
            var retained = self.try_clone_recipe(storage)
            retained._materialize(storage)
            if retained._refusal:
                raise retained._refusal.value().copy()
            var callback = factory(factory_capture^)
            var held = (
                capture
                ^.initialize(
                    _StoredBindCapture[C, Self.E](callback^, on_memory)
                )._unsafe_erase()
            )
            var owner = (
                node
                ^.initialize(
                    _Node[Self.R](
                        held^,
                        Self._invoke_bind_captured[C, B, next, -1],
                        None,
                        False,
                        None,
                        0,
                        Effect[B, Self.E, Self.R]._validate_output_layout,
                    )
                )._unsafe_erase()
            )
            var tail = owner._unsafe_data().unsafe_bitcast[_Node[Self.R]]()
            retained._unsafe_tail.value()[].next = owner^
            var result = Effect[B, Self.E, Self.R](on_memory)
            result._refusal = None
            result._unsafe_cleanup_bound = -1
            result._unsafe_head = retained^._take_recipe_head()
            result._unsafe_tail = tail
            result._needs_prepare = True
            return result^
        except error:
            raise CompositionRefusal[Self](error^, self^)

    def map_with_storage[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        transform: def(C, var Self.A) thin -> B,
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var capture: C,
    ) -> Effect[B, Self.E, Self.R]:
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Effect[B, Self.E, Self.R].refused(
                error^, construction._on_memory
            )
        var bound = self._unsafe_cleanup_bound
        var result = self^._fold_selected[
            C, B, Self.E, Self._map_exit_with[C, B, transform], True
        ](capture^, storage, construction._on_memory)
        result._unsafe_cleanup_bound = bound
        return result^

    @inline(.always)
    def flat_map_with_storage[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(C, var Self.A, mut Self.R) thin -> Effect[B, Self.E, Self.R],
        *,
        child_cleanup_bound: Int = -1,
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var capture: C,
    ) -> Effect[B, Self.E, Self.R]:
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Effect[B, Self.E, Self.R].refused(
                error^, construction._on_memory
            )
        return self^._bind_captured[C, B, next, child_cleanup_bound](
            capture^, storage, construction._on_memory
        )

    @inline(.always)
    def flat_map_once_with_storage[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(var C, var Self.A, mut Self.R) thin -> Effect[
            B, Self.E, Self.R
        ],
        *,
        child_cleanup_bound: Int = -1,
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var capture: C,
    ) -> Effect[B, Self.E, Self.R]:
        """Chain a continuation whose owned capture `C` is consumed atomically once.
        """
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Effect[B, Self.E, Self.R].refused(
                error^, construction._on_memory
            )
        return self^._bind_captured_once[C, B, next, child_cleanup_bound](
            capture^, storage, construction._on_memory
        )

    def map_error_with_unclassified[
        C: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Self.E) thin -> E2,
        cleanup_bound: Int = -1,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Effect[
        Self.A, E2, Self.R
    ]:
        """Map original typed causes without manufacturing E2 for allocation."""
        comptime assert (
            cleanup_bound >= -1
        ), "cleanup bound must be -1 or nonnegative"
        return self^._map_error_selected[C, E2, transform, cleanup_bound](
            capture^, storage, None
        )

    def map_error_with_storage[
        C: Movable & Deinitable,
        E2: Movable & Deinitable,
        transform: def(C, var Self.E) thin -> E2,
        cleanup_bound: Int = -1,
    ](
        deinit self,
        construction: EffectConstruction[E2, Self.R],
        var capture: C,
    ) -> Effect[Self.A, E2, Self.R]:
        """Map all errors; an explicit finite bound selects prepared admission.

        Ordinary mapping admits the actual cleanup count before invoking the
        mapper and retains the original source on physical refusal.
        """
        comptime assert (
            cleanup_bound >= -1
        ), "cleanup bound must be -1 or nonnegative"
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Effect[Self.A, E2, Self.R].refused(
                error^, construction._on_memory
            )
        return self^._map_error_selected[C, E2, transform, cleanup_bound](
            capture^, storage, construction._on_memory
        )

    def either_with_storage(
        deinit self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Effect[Outcome[Self.A, Self.E], Self.E, Self.R]:
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Effect[Outcome[Self.A, Self.E], Self.E, Self.R].refused(
                error^, construction._on_memory
            )
        var bound = self._unsafe_cleanup_bound
        var result = self^._fold_selected[
            NoneType,
            Outcome[Self.A, Self.E],
            Self.E,
            Self._stored_either,
            False,
        ](None, storage, construction._on_memory)
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def _stored_either(
        capture: NoneType, var source: Exit[Self.A, Self.E]
    ) -> Exit[Outcome[Self.A, Self.E], Self.E]:
        return Self._either(source^)

    def sandbox_with_storage[
        C: Movable & Deinitable, on_defect: def(C, var Defect) thin -> Self.E
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var capture: C,
    ) -> Self:
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Self.refused(error^, construction._on_memory)
        var bound = self._unsafe_cleanup_bound
        var result = self^._fold_selected[
            C, Self.A, Self.E, Self._sandbox_with[C, on_defect], False
        ](capture^, storage, construction._on_memory)
        result._unsafe_cleanup_bound = bound
        return result^

    def catch_all_with_storage[
        C: Movable & Deinitable,
        handler: def(C, var Self.E, mut Self.R) thin -> Self,
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
        var capture: C,
    ) -> Self:
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Self.refused(error^, construction._on_memory)
        return self^._catch_selected[C, handler](
            capture^, storage, construction._on_memory
        )

    def uninterruptible_with_storage(
        deinit self, construction: EffectConstruction[Self.E, Self.R]
    ) -> Self:
        var storage: PreparedMemory
        try:
            storage = construction._storage.try_clone()
        except error:
            return Self.refused(error^, construction._on_memory)
        var result = self^.uninterruptible(storage)
        result._on_memory = construction._on_memory
        return result^

    def recover_with[
        C: Movable & Deinitable,
        handler: def(C, var Self.E) thin -> Outcome[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Self:
        var bound = self._unsafe_cleanup_bound
        var result = self^.fold_exit_with[
            C, Self.A, Self.E, Self._recover_with[C, handler], on_memory
        ](capture^, storage)
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def _recover_with[
        C: Movable & Deinitable,
        handler: def(C, var Self.E) thin -> Outcome[Self.A, Self.E],
    ](capture: C, var source: Exit[Self.A, Self.E]) -> Exit[Self.A, Self.E]:
        var reason: FailureReason[Self.E]
        try:
            return Exit[Self.A, Self.E].success(source^.take())
        except error:
            reason = error^
        var expected: Self.E
        try:
            expected = reason^.take_expected()
        except preserved:
            return Exit[Self.A, Self.E].failure(preserved^)
        return _lift(handler(capture, expected^))

    def sandbox_with[
        C: Movable & Deinitable,
        on_defect: def(C, var Defect) thin -> Self.E,
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Self:
        var bound = self._unsafe_cleanup_bound
        var result = self^.fold_exit_with[
            C, Self.A, Self.E, Self._sandbox_with[C, on_defect], on_memory
        ](capture^, storage)
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def _sandbox_with[
        C: Movable & Deinitable, on_defect: def(C, var Defect) thin -> Self.E
    ](capture: C, var source: Exit[Self.A, Self.E]) -> Exit[Self.A, Self.E]:
        var reason: FailureReason[Self.E]
        try:
            return Exit[Self.A, Self.E].success(source^.take())
        except error:
            reason = error^
        var defect: Defect
        try:
            defect = reason^.take_defect()
        except preserved:
            return Exit[Self.A, Self.E].failure(preserved^)
        return Exit[Self.A, Self.E].failure(
            FailureReason[Self.E].expected(on_defect(capture, defect^))
        )

    def tap_with[
        C: Movable & Deinitable,
        observe: def(C, Self.A, mut Self.R) thin -> Effect[
            NoneType, Self.E, Self.R
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, var capture: C, mut storage: PreparedMemory) -> Self:
        return self^.bind_with[
            C, Self.A, Self._tap_with[C, observe, on_memory], on_memory
        ](capture^, storage)

    @staticmethod
    def _tap_with[
        C: Movable & Deinitable,
        observe: def(C, Self.A, mut Self.R) thin -> Effect[
            NoneType, Self.E, Self.R
        ],
        on_memory: def(MemoryError) thin -> Self.E,
    ](capture: C, var value: Self.A, mut env: Self.R) -> Self:
        var inspection = observe(capture, value, env)
        var original = Self.succeed_once[on_memory](value^, env.memory())
        var paired = original^.zip[NoneType, on_memory](
            inspection^, env.memory()
        )
        return paired^.map[Self.A, Self._tap_value, on_memory](env.memory())

    def recover[
        handler: def(var Self.E) thin -> Outcome[Self.A, Self.E],
        on_memory: def(MemoryError) thin -> Self.E,
    ](deinit self, mut storage: PreparedMemory) -> Self:
        """Recover an expected failure; runtime reasons bypass the handler."""
        var bound = 0 if self._refusal else self._unsafe_cleanup_bound
        var result = self^.fold_exit[
            Self.A, Self.E, Self._recover[handler], on_memory
        ](storage)
        result._unsafe_cleanup_bound = bound
        return result^

    @staticmethod
    def _recover[
        handler: def(var Self.E) thin -> Outcome[Self.A, Self.E]
    ](var source: Exit[Self.A, Self.E]) -> Exit[Self.A, Self.E]:
        var reason: FailureReason[Self.E]
        try:
            return Exit[Self.A, Self.E].success(source^.take())
        except error:
            reason = error^
        var expected: Self.E
        try:
            expected = reason^.take_expected()
        except preserved:
            return Exit[Self.A, Self.E].failure(preserved^)
        return _lift(handler(expected^))

    def _unsafe_run_exit(self, mut env: Self.R) -> Exit[Self.A, Self.E]:
        var context = RunContext()
        return self._unsafe_run_exit(env, context)

    def _unsafe_run_exit(
        self, mut env: Self.R, mut context: RunContext
    ) -> Exit[Self.A, Self.E]:
        """Internal nested adapter preserving reasons and parent context."""
        var state = _GraphState[Self.A, Self.E, Self.R]()
        while True:
            var result = state._unsafe_poll(self, env, context)
            if result:
                return result.take()

    def run[
        P: FailurePolicy
    ](self, mut env: Self.R, policy: P) -> Outcome[Self.A, Self.E] where (
        P.E == Self.E
    ):
        """Classify once, after interpreting and settling the complete exit."""
        comptime assert P.E == Self.E, "policy error type must match Effect E"
        var state = _GraphState[Self.A, Self.E, Self.R]()
        var context = RunContext()
        while True:
            var result = state._unsafe_poll(self, env, context)
            if result:
                var exit = result.take()
                try:
                    return Outcome[Self.A, Self.E].success(exit^.take())
                except reason:
                    var typed = rebind_var[FailureReason[P.E]](reason^)
                    var error = classify[P](typed^, policy)
                    var same_error = rebind_var[Self.E](error^)
                    return Outcome[Self.A, Self.E].failure(same_error^)

    def run_with_frames[
        P: FailurePolicy
    ](self, mut env: Self.R, frames: RunFrames, policy: P) -> Outcome[
        Self.A, Self.E
    ] where (P.E == Self.E):
        """Synchronous typed observation using explicit work/cleanup authority.
        """
        comptime assert P.E == Self.E, "policy error type must match Effect E"
        if self._refusal:
            return Outcome[Self.A, Self.E].failure(
                _classify_capacity[Self.E, P](
                    self._on_memory, self._refusal.value(), policy
                )
            )
        var context = RunContext()
        try:
            frames._configure_context(context)
        except error:
            return Outcome[Self.A, Self.E].failure(
                _classify_capacity[Self.E, P](self._on_memory, error, policy)
            )
        var state = _GraphState[Self.A, Self.E, Self.R]()
        while True:
            var result = state._unsafe_poll(self, env, context)
            if result:
                var exit = result.take()
                try:
                    return Outcome[Self.A, Self.E].success(exit^.take())
                except reason:
                    var typed = rebind_var[FailureReason[P.E]](reason^)
                    return Outcome[Self.A, Self.E].failure(
                        rebind_var[Self.E](classify[P](typed^, policy))
                    )

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: constructor-paired erased nodes retain owned payloads.
        # Terminal types and R must also remain valid across deferred use.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()


struct _MaskRestore(Movable):
    var _unsafe_context: Pointer[RunContext, MutUntrackedOrigin]
    var base: Int
    var preserve_terminal_success: Bool
    var step_frames: Optional[Pointer[_PreparedStepFrames, MutUntrackedOrigin]]
    var continuation_frontier: Int

    def __init__(out self, mut context: RunContext):
        # SAFETY: this guard is confined to _unsafe_poll's call and explicitly
        # retired before that borrowed context can leave or move.
        self._unsafe_context = Pointer[RunContext, MutUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=context))
        )
        self.base = context.mask_depth
        self.preserve_terminal_success = context._preserve_terminal_success
        self.step_frames = context._unsafe_step_frames
        self.continuation_frontier = context._unsafe_continuation_frontier

    def __deinit__(deinit self):
        self._unsafe_context[].mask_depth = self.base
        self._unsafe_context[]._preserve_terminal_success = (
            self.preserve_terminal_success
        )
        self._unsafe_context[]._unsafe_step_frames = self.step_frames
        self._unsafe_context[]._unsafe_continuation_frontier = (
            self.continuation_frontier
        )


struct _GraphState[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable):
    """Per-invocation state retained across polls while recipe and R stay owned.

    The caller must pass the same recipe and environment for every poll. Public
    runners enforce that ownership by storing them beside this state.
    """

    var _unsafe_input: Optional[ErasedLease]
    var _unsafe_stack: Optional[ErasedLease]
    var _unsafe_cursor: Optional[Pointer[_Node[Self.R], MutUntrackedOrigin]]
    var _unsafe_pending: Optional[_Pending]
    var _unsafe_admissions: Optional[ErasedLease]
    var _unsafe_admission_tail: Optional[
        Pointer[_Admission, MutUntrackedOrigin]
    ]
    var _selected_memory: Optional[PreparedMemory]
    var _environment_memory: Optional[PreparedMemory]
    var _unsafe_mask_depth: Int
    var _unsafe_started: Bool
    var _unsafe_complete: Bool
    var _unsafe_acquisition_handoff: Bool
    var _prepared_frames: Optional[_PreparedStepFrames]
    var _continuation_frontier: Optional[ErasedLease]

    def __init__(
        out self,
        var admitted_memory: Optional[PreparedMemory] = None,
        var prepared_frames: Optional[_PreparedStepFrames] = None,
        *,
        var environment_memory: Optional[PreparedMemory] = None,
    ):
        self._unsafe_input = None
        self._unsafe_stack = None
        self._unsafe_cursor = None
        self._unsafe_pending = None
        self._unsafe_admissions = None
        self._unsafe_admission_tail = None
        self._selected_memory = admitted_memory^
        self._environment_memory = environment_memory^
        self._unsafe_mask_depth = 0
        self._unsafe_started = False
        self._unsafe_complete = False
        self._unsafe_acquisition_handoff = False
        self._prepared_frames = prepared_frames^
        self._continuation_frontier = None

    def __deinit__(deinit self):
        _ = self._unsafe_pending^
        _unsafe_retire_admissions(self._unsafe_admissions^)
        _retire_frames[Self.R](self._unsafe_stack^)

    def _request_interrupt(mut self):
        if self._unsafe_mask_depth == 0:
            if case .some(ref pending) = self._unsafe_pending:
                pending.interrupt(pending.frame._unsafe_data())

    def _work_memory(self) -> ref[self] PreparedMemory:
        if self._selected_memory:
            ref selected = self._selected_memory.value()
            return Pointer[PreparedMemory, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=selected))
            )[]
        ref fallback = self._environment_memory.value()
        return Pointer[PreparedMemory, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=fallback))
        )[]

    def _work_memory_option(self) -> ref[self] Optional[PreparedMemory]:
        if self._selected_memory:
            return Pointer[Optional[PreparedMemory], origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self._selected_memory))
            )[]
        return Pointer[Optional[PreparedMemory], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self._environment_memory))
        )[]

    def _prepare_graph(
        mut self,
        entry: Pointer[_Node[Self.R], MutUntrackedOrigin],
        mut env: Self.R,
        context: RunContext,
    ) raises MemoryError:
        var cleanup: Optional[PreparedMemory] = None
        var old: Optional[ErasedLease] = None
        if self._unsafe_admissions:
            old = self._unsafe_admissions.take()
        var old_tail = self._unsafe_admission_tail
        self._unsafe_admission_tail = None
        var cursor = entry
        var stack: Optional[ErasedLease] = None
        try:
            while True:
                if case .some(validate) = cursor[].validate_output:
                    validate(self._work_memory())
                if case .some(prepare) = cursor[].prepare:
                    if not cleanup:
                        cleanup = context.cleanup_memory(self._work_memory())
                    var capture: Optional[
                        Pointer[UInt8, MutUntrackedOrigin]
                    ] = None
                    if case .some(ref owner) = cursor[].capture:
                        capture = owner._unsafe_data()
                    var control = self._work_memory().reserve[_Admission]()
                    var value = prepare(
                        capture, env, self._work_memory(), cleanup.value()
                    ).take()
                    var held = (
                        control
                        ^.initialize(
                            _Admission(Int(cursor), value^, None)
                        )._unsafe_erase()
                    )
                    var tail = held._unsafe_data().unsafe_bitcast[_Admission]()
                    if self._unsafe_admission_tail:
                        self._unsafe_admission_tail.value()[].next = held^
                    else:
                        self._unsafe_admissions = held^
                    self._unsafe_admission_tail = tail
                if cursor[].imported:
                    var root = (
                        cursor[]
                        .capture.value()
                        ._unsafe_data()
                        .unsafe_bitcast[SharedSlot[_RecipeRoot[Self.R]]]()
                    )
                    if root[].value()._needs_prepare:
                        var slot = self._work_memory().reserve[
                            _RunFrame[Self.R]
                        ]()
                        var resume: Optional[
                            Pointer[_Node[Self.R], MutUntrackedOrigin]
                        ] = None
                        if cursor[].next:
                            resume = (
                                cursor[]
                                .next.value()
                                ._unsafe_data()
                                .unsafe_bitcast[_Node[Self.R]]()
                            )
                        var next = (
                            root[]
                            .value()
                            ._unsafe_head.value()
                            ._unsafe_data()
                            .unsafe_bitcast[_Node[Self.R]]()
                        )
                        var held = (
                            slot
                            ^.initialize(
                                _RunFrame[Self.R](
                                    None, next, resume, stack^, None, False
                                )
                            )._unsafe_erase()
                        )
                        stack = held^
                        cursor = next
                        continue
                if cursor[].next:
                    cursor = (
                        cursor[]
                        .next.value()
                        ._unsafe_data()
                        .unsafe_bitcast[_Node[Self.R]]()
                    )
                    continue
                var resumed = False
                while stack:
                    var held = stack.take()
                    var frame = held._unsafe_data().unsafe_bitcast[
                        _RunFrame[Self.R]
                    ]()
                    if frame[].previous:
                        stack = frame[].previous.take()
                    else:
                        stack = None
                    if frame[].resume:
                        cursor = frame[].resume.value()
                        resumed = True
                    _ = held^
                    if resumed:
                        break
                if not resumed:
                    break
        except error:
            _retire_frames[Self.R](stack^)
            _unsafe_retire_admissions(self._unsafe_admissions^)
            self._unsafe_admissions = old^
            self._unsafe_admission_tail = old_tail
            raise error^
        if self._unsafe_admission_tail:
            self._unsafe_admission_tail.value()[].next = old^
        else:
            self._unsafe_admissions = old^
        if old_tail:
            self._unsafe_admission_tail = old_tail

    def _advance(mut self) -> Bool:
        var cursor = self._unsafe_cursor.value()
        if cursor[].next:
            self._unsafe_cursor = (
                cursor[]
                .next.value()
                ._unsafe_data()
                .unsafe_bitcast[_Node[Self.R]]()
            )
            return True
        while self._unsafe_stack:
            var frame_owner = self._unsafe_stack.take()
            var frame = frame_owner._unsafe_data().unsafe_bitcast[
                _RunFrame[Self.R]
            ]()
            if frame[].previous:
                self._unsafe_stack = frame[].previous.take()
            else:
                self._unsafe_stack = None
            var resumed = False
            if frame[].resume:
                self._unsafe_cursor = frame[].resume.value()
                resumed = True
            _ = frame_owner^
            if resumed:
                return True
        return False

    def _unsafe_settle_driver_loss(
        mut self, recipe: Effect[Self.A, Self.E, Self.R], mut env: Self.R
    ) -> Optional[FailureReason[Self.E]]:
        var context = RunContext()
        context.request_cancel()
        return self._unsafe_settle_driver_loss(recipe, env, context)

    def _unsafe_settle_driver_loss(
        mut self,
        recipe: Effect[Self.A, Self.E, Self.R],
        mut env: Self.R,
        mut context: RunContext,
    ) -> Optional[FailureReason[Self.E]]:
        var settled = self._settle_driver_loss_exit(recipe, env, context)
        if not settled:
            return None
        var result = settled.take()
        try:
            _ = result^.take()
            return None
        except reason:
            return reason^

    def _unsafe_settle_acquisition_driver_loss(
        mut self, recipe: Effect[Self.A, Self.E, Self.R], mut env: Self.R
    ) -> Optional[Exit[Self.A, Self.E]]:
        var context = RunContext()
        context.request_cancel()
        return self._unsafe_settle_acquisition_driver_loss(recipe, env, context)

    def _unsafe_settle_acquisition_driver_loss(
        mut self,
        recipe: Effect[Self.A, Self.E, Self.R],
        mut env: Self.R,
        mut context: RunContext,
    ) -> Optional[Exit[Self.A, Self.E]]:
        var previous = self._unsafe_acquisition_handoff
        self._unsafe_acquisition_handoff = True
        var result = self._settle_driver_loss_exit(recipe, env, context)
        self._unsafe_acquisition_handoff = previous
        return result^

    def _settle_driver_loss_exit(
        mut self,
        recipe: Effect[Self.A, Self.E, Self.R],
        mut env: Self.R,
        mut context: RunContext,
    ) -> Optional[Exit[Self.A, Self.E]]:
        if self._unsafe_complete or not self._unsafe_pending:
            return None
        while True:
            if self._unsafe_pending:
                var ready = self._unsafe_pending.value().settle_loss(
                    self._unsafe_pending.value().frame._unsafe_data()
                )
                if not ready:
                    return None
                self._unsafe_input = ready.take()
                self._unsafe_pending = None
                if not self._advance():
                    self._unsafe_complete = True
                    if not self._unsafe_input:
                        return None
                    var owner = self._unsafe_input.take()
                    # SAFETY: terminal cursor output has public A/E types.
                    return owner^.unsafe_take[Exit[Self.A, Self.E]]()
            var result = self._unsafe_poll(recipe, env, context)
            if result:
                return result.take()

    def _unsafe_poll_acquisition(
        mut self,
        recipe: Effect[Self.A, Self.E, Self.R],
        mut env: Self.R,
        mut context: RunContext,
    ) -> Optional[Exit[Self.A, Self.E]]:
        """Internal Scope handoff: terminal success must install its release first.

        Cooperative interruption and all pre-callback checks remain active.
        Only an already produced terminal success bypasses late cancellation.
        The owning resource adapter must register/reject-and-release that value
        before exposing any public successful resource observer.
        """
        var previous = self._unsafe_acquisition_handoff
        self._unsafe_acquisition_handoff = True
        var result = self._unsafe_poll(recipe, env, context)
        self._unsafe_acquisition_handoff = previous
        return result^

    def _terminal_handoff(self) -> Bool:
        if not self._unsafe_acquisition_handoff or not self._unsafe_cursor:
            return False
        if self._unsafe_cursor.value()[].next:
            return False
        if not self._unsafe_stack:
            return True
        var frame = (
            self._unsafe_stack.value()
            ._unsafe_data()
            .unsafe_bitcast[_RunFrame[Self.R]]()
        )
        while True:
            if frame[].resume:
                return False
            if not frame[].previous:
                return True
            frame = (
                frame[]
                .previous.value()
                ._unsafe_data()
                .unsafe_bitcast[_RunFrame[Self.R]]()
            )

    def _unsafe_poll(
        mut self,
        recipe: Effect[Self.A, Self.E, Self.R],
        mut env: Self.R,
        mut context: RunContext,
    ) -> Optional[Exit[Self.A, Self.E]]:
        if (
            context.mask_depth < 0
            or self._unsafe_mask_depth < 0
            or context.mask_depth > Int.max - self._unsafe_mask_depth
        ):
            return _refused[Self.A, Self.E](
                MemoryError(MemoryError.ArithmeticOverflow)
            )
        var previous_handoff = self._unsafe_acquisition_handoff
        self._unsafe_acquisition_handoff = (
            previous_handoff or context._preserve_terminal_success
        )
        var restore = _MaskRestore(context)
        var owns_frontier = context._unsafe_continuation_frontier == 0
        if owns_frontier:
            # SAFETY: this field stays pinned by this synchronous mut borrow.
            # Nested graphs inherit the root frontier; the guard restores the
            # caller before either the graph or its context can leave/move.
            context._unsafe_continuation_frontier = Int(
                Pointer(to=self._continuation_frontier)
            )
        if self._prepared_frames:
            context._unsafe_step_frames = Pointer[
                _PreparedStepFrames, MutUntrackedOrigin
            ](
                unsafe_from_address=Int(
                    Pointer(to=self._prepared_frames.value())
                )
            )
        context._preserve_terminal_success = False
        context.mask_depth += self._unsafe_mask_depth
        var result = self._poll_inside(recipe, env, context)
        if owns_frontier and result:
            # Only terminal publication clears here. Native pending polls
            # acknowledge through _poll_operation; graph quantum yields retain.
            self._continuation_frontier = None
        self._unsafe_acquisition_handoff = previous_handoff
        _ = restore^
        return result^

    def _poll_inside(
        mut self,
        recipe: Effect[Self.A, Self.E, Self.R],
        mut env: Self.R,
        mut context: RunContext,
    ) -> Optional[Exit[Self.A, Self.E]]:
        if self._unsafe_complete:
            return None
        if not self._unsafe_started:
            self._unsafe_started = True
            if context.interrupted():
                self._unsafe_complete = True
                return Exit[Self.A, Self.E].failure(
                    FailureReason[Self.E].interrupted()
                )
            if recipe._refusal:
                self._unsafe_complete = True
                return _capacity_exit[Self.A, Self.E](
                    recipe._on_memory, recipe._refusal.value()
                )
            if recipe._unsafe_prepared_owner:
                self._unsafe_complete = True
                return _capacity_exit[Self.A, Self.E](
                    recipe._on_memory,
                    MemoryError(MemoryError.UnsupportedRunContract),
                )
            guard case .some(entry) = recipe._unsafe_entry() else:
                self._unsafe_complete = True
                return _refused[Self.A, Self.E](
                    MemoryError(MemoryError.InvalidLayout)
                )
            self._unsafe_cursor = entry
            try:
                if not self._environment_memory:
                    self._environment_memory = env.memory().try_clone()
                if not self._environment_memory.value()._shares_allocation(
                    env.memory()
                ):
                    self._unsafe_complete = True
                    return _refused[Self.A, Self.E](
                        MemoryError(MemoryError.InvalidLayout)
                    )
                if not self._selected_memory:
                    if context._work_frames:
                        self._selected_memory = context.work_memory(
                            env.memory()
                        )
                    elif not self._environment_memory.value().same_backing(
                        env.memory()
                    ):
                        self._selected_memory = env.memory().try_clone()
                if recipe._has_prepare():
                    self._prepare_graph(entry, env, context)
            except error:
                self._unsafe_complete = True
                return _capacity_exit[Self.A, Self.E](recipe._on_memory, error)
        # Bounded transitions allow drivers to observe cancellation between work.
        var step_budget = context.poll_slice
        if step_budget <= 0:
            self._unsafe_complete = True
            return _refused[Self.A, Self.E](
                MemoryError(MemoryError.InvalidRange, step_budget, 1)
            )
        for _ in range(step_budget):
            context._preserve_terminal_success = self._terminal_handoff()
            context.polls += Int(context.polls < Int.max)
            if self._unsafe_pending:
                if context.interrupted():
                    self._unsafe_pending.value().interrupt(
                        self._unsafe_pending.value().frame._unsafe_data()
                    )
                var ready = self._unsafe_pending.value().poll(
                    self._unsafe_pending.value().frame._unsafe_data(), context
                )
                if not ready:
                    return None
                self._unsafe_input = ready.take()
                self._unsafe_pending = None
                if not self._advance():
                    break
                continue
            var cursor = self._unsafe_cursor.value()
            if cursor[].mask_delta == 1:
                if context.interrupted():
                    self._unsafe_complete = True
                    return Exit[Self.A, Self.E].failure(
                        FailureReason[Self.E].interrupted()
                    )
                if (
                    context.mask_depth == Int.max
                    or self._unsafe_mask_depth == Int.max
                ):
                    self._unsafe_complete = True
                    return _refused[Self.A, Self.E](
                        MemoryError(MemoryError.ArithmeticOverflow)
                    )
                self._unsafe_mask_depth += 1
                context.mask_depth += 1
                if not self._advance():
                    self._unsafe_complete = True
                    return _refused[Self.A, Self.E](
                        MemoryError(MemoryError.InvalidLayout)
                    )
                continue
            if cursor[].mask_delta == -1:
                if self._unsafe_mask_depth <= 0:
                    self._unsafe_complete = True
                    return _refused[Self.A, Self.E](
                        MemoryError(MemoryError.InvalidLayout)
                    )
                self._unsafe_mask_depth -= 1
                context.mask_depth -= 1
            var input: Optional[ErasedLease] = None
            if self._unsafe_input:
                input = self._unsafe_input.take()
            var admission: Optional[ErasedLease] = None
            if cursor[].prepare:
                if not self._unsafe_admissions:
                    self._unsafe_complete = True
                    return _refused[Self.A, Self.E](
                        MemoryError(MemoryError.InvalidLayout)
                    )
                var held = self._unsafe_admissions.take()
                var record = held._unsafe_data().unsafe_bitcast[_Admission]()
                if record[].next:
                    self._unsafe_admissions = record[].next.take()
                else:
                    self._unsafe_admissions = None
                    self._unsafe_admission_tail = None
                if record[].node != Int(cursor):
                    _ = held^
                    self._unsafe_complete = True
                    return _refused[Self.A, Self.E](
                        MemoryError(MemoryError.InvalidLayout)
                    )
                if record[].value:
                    admission = record[].value.take()
                _ = held^
            # Captureless instructions ignore the address of the current node.
            var capture = cursor.unsafe_bitcast[UInt8]()
            if cursor[].capture:
                capture = cursor[].capture.value()._unsafe_data()
            var matched_memory = (
                self._environment_memory.value()._shares_allocation(
                    env.memory()
                )
            )
            var step: _Transition
            if matched_memory:
                step = cursor[].invoke(
                    capture,
                    input^,
                    admission^,
                    env,
                    context,
                    self._work_memory_option(),
                )
            else:
                # Error propagation and retirement still have the original
                # authority. Cancellation in this local context prevents a
                # later success path from starting work against the foreign R.
                var closing = RunContext()
                closing.request_cancel()
                closing._storage_mismatch = True
                step = cursor[].invoke(
                    capture,
                    input^,
                    admission^,
                    env,
                    closing,
                    self._work_memory_option(),
                )
            # A pending adapter owns its accepted work and must settle its
            # typed exit. Synchronous transitions own only admitted records.
            if step.pending:
                self._unsafe_pending = step.pending.take()
                # Poll once before retiring prior clock custody: adapters may
                # register their native wait lazily on that first poll.
                continue
            if not self._environment_memory.value()._shares_allocation(
                env.memory()
            ):
                if step.value and step.root_reject:
                    var reject = step.root_reject.value()
                    step.value = reject(step.value.take())
                else:
                    self._unsafe_complete = True
                    _ = step^
                    _retire_frames[Self.R](self._unsafe_stack^)
                    self._unsafe_stack = None
                    return _refused[Self.A, Self.E](
                        MemoryError(MemoryError.InvalidLayout)
                    )
            if step.refusal:
                self._unsafe_complete = True
                var error = step.refusal.take()
                _retire_frames[Self.R](self._unsafe_stack^)
                self._unsafe_stack = None
                if error.code == MemoryError.InvalidLayout:
                    return _refused[Self.A, Self.E](error)
                # An intermediate exit could not be stored. The public exit
                # can still carry the outer recipe's typed capacity error.
                return _capacity_exit[Self.A, Self.E](recipe._on_memory, error)
            if step.branch:
                var frame_owner = step.branch.take()
                var frame = frame_owner._unsafe_data().unsafe_bitcast[
                    _RunFrame[Self.R]
                ]()
                if not cursor[].imported and frame[].needs_prepare:
                    try:
                        self._prepare_graph(frame[].entry, env, context)
                    except error:
                        if not frame[].graph or not frame[].refuse:
                            self._unsafe_complete = True
                            return _refused[Self.A, Self.E](
                                MemoryError(MemoryError.InvalidLayout)
                            )
                        var refuse = frame[].refuse.value()
                        var child = frame[].graph.take()
                        _ = frame_owner^
                        try:
                            self._unsafe_input = refuse(
                                child^, error, env
                            ).take()
                        except unavailable:
                            self._unsafe_complete = True
                            return _capacity_exit[Self.A, Self.E](
                                recipe._on_memory, error
                            )
                        if not self._advance():
                            break
                        continue
                if cursor[].next:
                    frame[].resume = (
                        cursor[]
                        .next.value()
                        ._unsafe_data()
                        .unsafe_bitcast[_Node[Self.R]]()
                    )
                frame[].previous = self._unsafe_stack^
                self._unsafe_stack = None
                self._unsafe_cursor = frame[].entry
                self._unsafe_stack = frame_owner^
                continue
            if not step.value:
                self._unsafe_complete = True
                _retire_frames[Self.R](self._unsafe_stack^)
                self._unsafe_stack = None
                return _refused[Self.A, Self.E](
                    MemoryError(MemoryError.InvalidLayout)
                )
            self._unsafe_input = step.value.take()
            if not self._advance():
                break
        else:
            return None
        self._unsafe_complete = True
        if not self._unsafe_input:
            return _refused[Self.A, Self.E](
                MemoryError(MemoryError.InvalidLayout)
            )
        var terminal = self._unsafe_input.take()
        var result = terminal^.unsafe_take[Exit[Self.A, Self.E]]()
        if not self._environment_memory.value()._shares_allocation(
            env.memory()
        ):
            try:
                _ = result^.take()
            except reason:
                if not reason.is_interrupted():
                    return Exit[Self.A, Self.E].failure(reason^)
            return _refused[Self.A, Self.E](
                MemoryError(MemoryError.InvalidLayout)
            )
        return result^


# MAX imports Effect; bind these authoring-only names after the core declarations.
from ..runtime.parallel import ParallelJob, ParallelReport
from ..runtime.max_cpu import HasMAXBlockingProvider
from ..runtime.prepared_blocking import PreparedBlocking
