"""Typed admission/start roles for descriptions lowered to the Effect cursor."""
from .poll import RunContext, PendingOperation
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from std.memory import Pointer
from std.builtin.rebind import rebind, rebind_var
from ..memory.storage import HasMemory, PreparedMemory, MemoryError


trait Description(Deinitable, Movable, UnsafeAuditedCapture):
    """Unsafe extension role: admission describes physical custody without business.

    Operation carries all running state and returns exactly Value/FailureReason
    Error. Admission is complete before start consumes or dispatches description state.
    Built-in combinators retain both arms' typed admission before dispatch.
    """

    comptime Value: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory
    comptime Admission: Movable & Deinitable
    comptime Operation: PendingOperation

    @staticmethod
    def admit(
        memory: PreparedMemory,
        environment: Self.Environment,
        context: RunContext,
    ) raises FailureReason[Self.Error] -> Self.Admission:
        ...

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.Environment,
        context: RunContext,
    ) -> Self.Operation:
        ...


struct PreparedGraphWitness[D: Description](ImplicitlyCopyable, Movable):
    """Compiler descriptor identity; it contains no work or application strings.
    """

    def __init__(out self):
        pass


struct _ReadyOperation[
    C: Movable & Deinitable,
    AType: Movable & Deinitable,
    EType: Movable & Deinitable,
    R: HasMemory,
    apply: def(var C, mut R) thin -> Outcome[AType, FailureReason[EType]],
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.AType
    comptime E = FailureReason[Self.EType]
    var capture: Optional[Self.C]
    var _unsafe_environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]

    def __init__(
        out self,
        var capture: Self.C,
        *,
        unsafe_environment: Pointer[Self.R, MutUnsafeUntrackedOrigin],
    ):
        self.capture = capture^
        self._unsafe_environment = unsafe_environment

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.EType]()
        require_owned_capture[Self.R]()
        # Only Description.start creates the environment pointer. Its graph
        # retires the pending frame before its owned or lexical R can retire.

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, FailureReason[Self.EType]]]:
        if not self.capture:
            return None
        if context.interrupted():
            self.capture = None
            return Outcome[Self.A, Self.E].failure(Self.E.interrupted())
        return Self.apply(self.capture.take(), self._unsafe_environment[])

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


@fieldwise_init
struct Ready[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    apply: def(var C, mut R) thin -> Outcome[A, FailureReason[E]],
](Description):
    comptime Value = Self.A
    comptime Error = Self.E
    comptime Environment = Self.R
    comptime Admission = NoneType
    comptime Operation = _ReadyOperation[
        Self.C, Self.A, Self.E, Self.R, Self.apply
    ]
    var capture: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    @staticmethod
    def admit(
        memory: PreparedMemory, environment: Self.R, context: RunContext
    ) raises FailureReason[Self.E] -> NoneType:
        # The enclosing pending frame contains the complete concrete operation.
        return None

    def start(
        deinit self,
        var admission: NoneType,
        mut environment: Self.R,
        context: RunContext,
    ) -> Self.Operation:
        return Self.Operation(
            self.capture^,
            unsafe_environment=Pointer[Self.R, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=environment))
            ),
        )


struct _ThenOperation[
    L: Description,
    N: Description,
    F: Movable & Deinitable,
    factory: def(var F, var L.Value) thin -> N,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.N.Value
    comptime E = FailureReason[Self.L.Error]
    var left: Optional[Self.L.Operation]
    var right: Optional[Self.N.Operation]
    var factory_capture: Optional[Self.F]
    var admission: Optional[Self.N.Admission]
    var _unsafe_environment: Pointer[Self.L.Environment, MutUnsafeUntrackedOrigin]
    var done: Bool

    def __init__(
        out self,
        var left: Self.L.Operation,
        var factory_capture: Self.F,
        var admission: Self.N.Admission,
        *,
        unsafe_environment: Pointer[Self.L.Environment, MutUnsafeUntrackedOrigin],
    ):
        self.left = left^
        self.right = None
        self.factory_capture = factory_capture^
        self.admission = admission^
        self._unsafe_environment = unsafe_environment
        self.done = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.L.Error == Self.N.Error
        ), "prepared sequence errors must match"
        comptime assert (
            Self.L.Environment == Self.N.Environment
        ), "prepared sequence environments must match"
        comptime assert (
            Self.L.Operation.A == Self.L.Value
        ), "prepared predecessor value role must match"
        comptime assert (
            Self.L.Operation.E == Self.E
        ), "prepared predecessor reason role must match"
        comptime assert (
            Self.N.Operation.A == Self.A
        ), "prepared successor value role must match"
        comptime assert (
            Self.N.Operation.E == Self.E
        ), "prepared successor reason role must match"
        require_owned_capture[Self.L]()
        require_owned_capture[Self.N]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.L.Operation]()
        require_owned_capture[Self.N.Operation]()
        require_owned_capture[Self.N.Admission]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.left:
            var result = self.left.value().poll(context)
            if not result:
                return None
            self.left = None
            var value: Self.L.Value
            try:
                var terminal = result.take()
                value = rebind_var[Self.L.Value](terminal^.take())
            except reason:
                self.done = True
                return Outcome[Self.A, Self.E].failure(
                    rebind_var[Self.E](reason^)
                )
            if context.interrupted():
                self.done = True
                return Outcome[Self.A, Self.E].failure(Self.E.interrupted())
            var next = Self.factory(self.factory_capture.take(), value^)
            self.right = next^.start(
                self.admission.take(),
                rebind[Self.N.Environment](self._unsafe_environment[]),
                context,
            )
        var result = self.right.value().poll(context)
        if result:
            self.done = True
            self.right = None
            return rebind_var[Outcome[Self.A, Self.E]](result.take())
        return None

    def request_interrupt(mut self):
        if self.left:
            self.left.value().request_interrupt()
        if self.right:
            self.right.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        self.done = True
        if self.right:
            var settled = self.right.value().settle_driver_loss_outcome()
            self.right = None
            return rebind_var[Outcome[Self.A, Self.E]](settled^)
        if self.left:
            var settled = self.left.value().settle_driver_loss_outcome()
            self.left = None
            try:
                _ = settled^.take()
            except reason:
                return Outcome[Self.A, Self.E].failure(
                    rebind_var[Self.E](reason^)
                )
        return Outcome[Self.A, Self.E].failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var result = self.settle_driver_loss_outcome()
        try:
            _ = result^.take()
        except reason:
            return reason^
        return self.driver_lost()


@fieldwise_init
struct Then[
    L: Description,
    N: Description,
    F: Movable & Deinitable,
    factory: def(var F, var L.Value) thin -> N,
](Description):
    comptime Value = Self.N.Value
    comptime Error = Self.L.Error
    comptime Environment = Self.L.Environment
    comptime Admission = Tuple[Self.L.Admission, Self.N.Admission]
    comptime Operation = _ThenOperation[Self.L, Self.N, Self.F, Self.factory]
    var left: Self.L
    var factory_capture: Self.F

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Operation.audit_capture()

    @staticmethod
    def admit(
        memory: PreparedMemory,
        environment: Self.Environment,
        context: RunContext,
    ) raises FailureReason[Self.Error] -> Self.Admission:
        var left = Self.L.admit(memory, environment, context)
        var right: Self.N.Admission
        try:
            right = Self.N.admit(
                memory, rebind[Self.N.Environment](environment), context
            )
        except reason:
            raise rebind_var[FailureReason[Self.Error]](reason^)
        return (left^, right^)

    def take_parts(deinit self) -> Tuple[Self.L, Self.F]:
        return (self.left^, self.factory_capture^)

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.Environment,
        context: RunContext,
    ) -> Self.Operation:
        var left, capture = self^.take_parts()
        var admitted_left, admitted_right = admission^
        var operation = left^.start(admitted_left^, environment, context)
        return Self.Operation(
            operation^,
            capture^,
            admitted_right^,
            unsafe_environment=Pointer[Self.Environment, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=environment))
            ),
        )
