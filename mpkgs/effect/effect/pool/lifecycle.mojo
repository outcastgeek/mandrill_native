"""Constructor-paired, owning lifecycle recipes for resource pools."""

from std.atomic import Atomic
from ..core.lock import OwnedSpinLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory, Exit, _GraphState
from ..core.outcome import FailureReason, Refusal
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    ErasedLease,
    SharedSlot,
    _Gate,
    _retain,
)
from ..runtime.poll import RunContext, _ContinuationBorrow
from ..time.schedule import Duration

comptime _Address = Pointer[UInt8, MutUnsafeUntrackedOrigin]


@fieldwise_init
struct _PopulationTarget[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Constructor-paired ownership through publication or rejected disposition.
    """

    var owner: ErasedLease
    var advance: def(
        _Address, mut Optional[Exit[Self.T, Self.E]], mut RunContext
    ) thin -> Optional[Exit[NoneType, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def poll(
        mut self,
        mut result: Optional[Exit[Self.T, Self.E]],
        mut context: RunContext,
    ) -> Optional[Exit[NoneType, Self.E]]:
        var ready = self.advance(self.owner._unsafe_data(), result, context)
        _ = self.owner
        return ready^


@fieldwise_init
struct _AdmittedDisposal[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var owner: ErasedLease
    var advance: def(
        _Address, mut Optional[Self.T], mut RunContext
    ) thin -> Optional[Exit[NoneType, Self.E]]
    var clock: def(_Address) thin -> Duration

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Constructor-paired owning frame, independently audited before erasure.
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def now(self) -> Duration:
        var result = self.clock(self.owner._unsafe_data())
        _ = self.owner
        return result

    def poll(
        mut self, mut value: Optional[Self.T], mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.E]]:
        var result = self.advance(self.owner._unsafe_data(), value, context)
        _ = self.owner
        return result^


struct _Lifecycle[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var owner: ErasedLease
    var create: def(_Address, Int, mut RunContext) thin -> Optional[
        Exit[Self.T, Self.E]
    ]
    var validate: def(
        _Address, Int, Pointer[Self.T, ImmUnsafeUntrackedOrigin], mut RunContext
    ) thin -> Optional[Exit[Bool, Self.E]]
    var dispose: def(
        _Address, Int, mut Optional[Self.T], mut RunContext
    ) thin -> Optional[Exit[NoneType, Self.E]]
    var interrupt: def(_Address, Int) thin -> None
    var lose: def(_Address, Int) thin -> Optional[FailureReason[Self.E]]
    var command: def(_Address, Int) thin -> Int
    var clock: Optional[def(_Address) thin -> Duration]
    var finish: Optional[
        def(_Address, mut RunContext) thin -> Optional[Exit[NoneType, Self.E]]
    ]
    var interrupt_all: Optional[def(_Address) thin -> None]
    var admit_disposal_callback: Optional[
        def(_Address, mut RunContext) thin -> Exit[ErasedLease, Self.E]
    ]
    var independent_disposal_callback: Optional[
        def(
            _Address, mut RunContext
        ) thin -> Exit[_AdmittedDisposal[Self.T, Self.E], Self.E]
    ]
    var poll_disposal_callback: Optional[
        def(
            _Address, mut ErasedLease, mut Optional[Self.T], mut RunContext
        ) thin -> Optional[Exit[NoneType, Self.E]]
    ]
    var prepare_population_callback: Optional[
        def(
            _Address, Int, var _PopulationTarget[Self.T, Self.E], mut RunContext
        ) thin -> Exit[NoneType, Self.E]
    ]
    var commit_population_callback: Optional[
        def(_Address, Int, mut RunContext) thin -> Exit[NoneType, Self.E]
    ]
    var poll_population_callback: Optional[
        def(
            _Address, Int, mut RunContext
        ) thin -> Optional[Exit[NoneType, Self.E]]
    ]
    var abort_population_callback: Optional[def(_Address, Int) thin -> None]
    var reject_population_callback: Optional[
        def(_Address, Int, var FailureReason[Self.E]) thin -> None
    ]

    def __init__(
        out self,
        var owner: ErasedLease,
        create: def(_Address, Int, mut RunContext) thin -> Optional[
            Exit[Self.T, Self.E]
        ],
        validate: def(
            _Address, Int, Pointer[Self.T, ImmUnsafeUntrackedOrigin], mut RunContext
        ) thin -> Optional[Exit[Bool, Self.E]],
        dispose: def(
            _Address, Int, mut Optional[Self.T], mut RunContext
        ) thin -> Optional[Exit[NoneType, Self.E]],
        interrupt: def(_Address, Int) thin -> None,
        lose: def(_Address, Int) thin -> Optional[FailureReason[Self.E]],
        command: def(_Address, Int) thin -> Int,
        *,
        var clock: Optional[def(_Address) thin -> Duration] = None,
        var finish: Optional[
            def(
                _Address, mut RunContext
            ) thin -> Optional[Exit[NoneType, Self.E]]
        ] = None,
        var interrupt_all: Optional[def(_Address) thin -> None] = None,
        var admit_disposal: Optional[
            def(_Address, mut RunContext) thin -> Exit[ErasedLease, Self.E]
        ] = None,
        var admit_independent_disposal: Optional[
            def(
                _Address, mut RunContext
            ) thin -> Exit[_AdmittedDisposal[Self.T, Self.E], Self.E]
        ] = None,
        var poll_admitted_disposal: Optional[
            def(
                _Address, mut ErasedLease, mut Optional[Self.T], mut RunContext
            ) thin -> Optional[Exit[NoneType, Self.E]]
        ] = None,
        var prepare_population: Optional[
            def(
                _Address,
                Int,
                var _PopulationTarget[Self.T, Self.E],
                mut RunContext,
            ) thin -> Exit[NoneType, Self.E]
        ] = None,
        var commit_population: Optional[
            def(_Address, Int, mut RunContext) thin -> Exit[NoneType, Self.E]
        ] = None,
        var poll_population: Optional[
            def(
                _Address, Int, mut RunContext
            ) thin -> Optional[Exit[NoneType, Self.E]]
        ] = None,
        var abort_population: Optional[def(_Address, Int) thin -> None] = None,
        var reject_population: Optional[
            def(_Address, Int, var FailureReason[Self.E]) thin -> None
        ] = None,
    ):
        self.owner = owner^
        self.create = create
        self.validate = validate
        self.dispose = dispose
        self.interrupt = interrupt
        self.lose = lose
        self.command = command
        self.clock = clock^
        self.finish = finish^
        self.interrupt_all = interrupt_all^
        self.admit_disposal_callback = admit_disposal^
        self.independent_disposal_callback = admit_independent_disposal^
        self.poll_disposal_callback = poll_admitted_disposal^
        self.prepare_population_callback = prepare_population^
        self.commit_population_callback = commit_population^
        self.poll_population_callback = poll_population^
        self.abort_population_callback = abort_population^
        self.reject_population_callback = reject_population^

    def now(self) -> Duration:
        var result = Duration()
        if case .some(callback) = self.clock:
            result = callback(self.owner._unsafe_data())
        _ = self.owner
        return result

    def poll_finish(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.E]]:
        if case .some(callback) = self.finish:
            var result = callback(self.owner._unsafe_data(), context)
            _ = self.owner
            return result^
        return Exit[NoneType, Self.E].success(None)

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The constructor retains one BoundLifecycle audited before erasure.
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def admit_independent_disposal(
        mut self, mut context: RunContext
    ) -> Exit[_AdmittedDisposal[Self.T, Self.E], Self.E]:
        if case .some(callback) = self.independent_disposal_callback:
            var result = callback(self.owner._unsafe_data(), context)
            _ = self.owner
            return result^
        return Exit[_AdmittedDisposal[Self.T, Self.E], Self.E].failure(
            FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.UnsupportedRunContract)
            )
        )

    def admit_disposal(
        mut self, mut context: RunContext
    ) -> Exit[ErasedLease, Self.E]:
        if case .some(callback) = self.admit_disposal_callback:
            var result = callback(self.owner._unsafe_data(), context)
            _ = self.owner
            return result^
        try:
            var header = self.owner._unsafe_header
            var gate = _Gate(header)
            _retain(header)
            _ = gate^
            var memory = PreparedMemory(unsafe_header=header)
            var slot = memory.reserve[_CooperativeDisposal[Self.T, Self.E]]()
            var protected = context._cleanup_context()
            var policy = self.owner._unsafe_try_clone_shared()
            var frame = slot^.initialize(
                _CooperativeDisposal[Self.T, Self.E](
                    policy^, self.dispose, protected^
                )
            )
            return Exit[ErasedLease, Self.E].success(frame^._unsafe_erase())
        except error:
            return Exit[ErasedLease, Self.E].failure(
                FailureReason[Self.E].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )

    def poll_admitted_disposal(
        mut self,
        mut frame: ErasedLease,
        mut value: Optional[Self.T],
        mut context: RunContext,
    ) -> Optional[Exit[NoneType, Self.E]]:
        if case .some(callback) = self.poll_disposal_callback:
            var result = callback(
                self.owner._unsafe_data(), frame, value, context
            )
            _ = self.owner
            return result^
        var data = frame._unsafe_data().unsafe_bitcast[
            _CooperativeDisposal[Self.T, Self.E]
        ]()
        var result = data[].poll(value, context)
        _ = frame
        return result^

    def prepare_population(
        mut self,
        identity: Int,
        var target: _PopulationTarget[Self.T, Self.E],
        mut context: RunContext,
    ) -> Exit[NoneType, Self.E]:
        if case .some(callback) = self.prepare_population_callback:
            var result = callback(
                self.owner._unsafe_data(), identity, target^, context
            )
            _ = self.owner
            return result^
        return Exit[NoneType, Self.E].failure(
            FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.UnsupportedRunContract)
            )
        )

    def commit_population(
        mut self, identity: Int, mut context: RunContext
    ) -> Exit[NoneType, Self.E]:
        if case .some(callback) = self.commit_population_callback:
            var result = callback(self.owner._unsafe_data(), identity, context)
            _ = self.owner
            return result^
        return Exit[NoneType, Self.E].failure(
            FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.UnsupportedRunContract)
            )
        )

    def poll_population(
        mut self, identity: Int, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.E]]:
        if case .some(callback) = self.poll_population_callback:
            var result = callback(self.owner._unsafe_data(), identity, context)
            _ = self.owner
            return result^
        return Exit[NoneType, Self.E].failure(
            FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.UnsupportedRunContract)
            )
        )

    def reject_population(
        mut self, identity: Int, var reason: FailureReason[Self.E]
    ):
        if case .some(callback) = self.reject_population_callback:
            callback(self.owner._unsafe_data(), identity, reason^)
        _ = self.owner

    def abort_population(mut self, identity: Int):
        if case .some(callback) = self.abort_population_callback:
            callback(self.owner._unsafe_data(), identity)
        _ = self.owner

    def poll_create(
        mut self, identity: Int, mut context: RunContext
    ) -> Optional[Exit[Self.T, Self.E]]:
        var result = self.create(self.owner._unsafe_data(), identity, context)
        _ = self.owner
        return result^

    def poll_validate(
        mut self,
        identity: Int,
        pointer: Pointer[Self.T, ImmUnsafeUntrackedOrigin],
        mut context: RunContext,
    ) -> Optional[Exit[Bool, Self.E]]:
        var result = self.validate(
            self.owner._unsafe_data(), identity, pointer, context
        )
        _ = self.owner
        return result^

    def poll_dispose(
        mut self,
        identity: Int,
        mut value: Optional[Self.T],
        mut context: RunContext,
    ) -> Optional[Exit[NoneType, Self.E]]:
        var result = self.dispose(
            self.owner._unsafe_data(), identity, value, context
        )
        _ = self.owner
        return result^

    def request_interrupt_all(mut self):
        if case .some(callback) = self.interrupt_all:
            callback(self.owner._unsafe_data())
        _ = self.owner

    def request_interrupt(mut self, identity: Int):
        self.interrupt(self.owner._unsafe_data(), identity)
        _ = self.owner

    def active_command(self, identity: Int) -> Int:
        var result = self.command(self.owner._unsafe_data(), identity)
        _ = self.owner
        return result

    def driver_lost(mut self, identity: Int) -> Optional[FailureReason[Self.E]]:
        var result = self.lose(self.owner._unsafe_data(), identity)
        _ = self.owner
        return result^


@fieldwise_init
struct _CooperativeDisposal[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var owner: ErasedLease
    var invoke: def(
        _Address, Int, mut Optional[Self.T], mut RunContext
    ) thin -> Optional[Exit[NoneType, Self.E]]
    var context: RunContext

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Constructed only from the paired policy and _cleanup_context's owned
        # trace/readiness handles. No application R or borrow is erased here.
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def poll(
        mut self, mut value: Optional[Self.T], mut parent: RunContext
    ) -> Optional[Exit[NoneType, Self.E]]:
        var frontier = _ContinuationBorrow(self.context, parent)
        var result = self.invoke(
            self.owner._unsafe_data(),
            Int(Pointer(to=self)),
            value,
            self.context,
        )
        _ = frontier^
        parent._inherit_readiness(self.context)
        _ = self.owner
        return result^


struct _BoundLifecycle[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Validate: def(T) -> Effect[Bool, E, R],
    Dispose: def(var T) -> Effect[NoneType, E, R],
](Movable, UnsafeAuditedCapture):
    var environment: SharedSlot[Self.R]
    var create: SharedSlot[Effect[Self.T, Self.E, Self.R]]
    var validate: Self.Validate
    var dispose: Self.Dispose
    var gate: OwnedSpinLock
    var command_owner: Int
    var command: Int
    var command_ambient: Int
    var command_interrupted: Atomic[Int64]
    var interrupted_all: Atomic[Int64]
    var polling: Bool
    var create_cursor: Optional[_GraphState[Self.T, Self.E, Self.R]]
    var validate_cursor: Optional[_GraphState[Bool, Self.E, Self.R]]
    var dispose_cursor: Optional[_GraphState[NoneType, Self.E, Self.R]]
    var validation: Optional[Effect[Bool, Self.E, Self.R]]
    var disposal: Optional[Effect[NoneType, Self.E, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Validate]()
        require_owned_capture[Self.Dispose]()

    def __init__(
        out self,
        var environment: SharedSlot[Self.R],
        var create: SharedSlot[Effect[Self.T, Self.E, Self.R]],
        var validate: Self.Validate,
        var dispose: Self.Dispose,
    ):
        self.environment = environment^
        self.create = create^
        self.validate = validate^
        self.dispose = dispose^
        self.gate = OwnedSpinLock()
        self.command_owner = 0
        self.command = 0
        self.command_ambient = 0
        self.command_interrupted = Atomic[Int64](0)
        self.interrupted_all = Atomic[Int64](0)
        self.polling = False
        self.create_cursor = None
        self.validate_cursor = None
        self.dispose_cursor = None
        self.validation = None
        self.disposal = None

    def __deinit__(deinit self):
        # Cursors retain references into the recipes and environment.
        _ = self.create_cursor^
        _ = self.validate_cursor^
        _ = self.dispose_cursor^

    def enter(mut self, identity: Int, command: Int, ambient: Int) -> Bool:
        self.gate.lock()
        if self.polling or (
            self.command_owner != 0 and self.command_owner != identity
        ):
            self.gate.unlock()
            return False
        if self.command_owner == 0:
            self.command_owner = identity
            self.command = command
            self.command_ambient = ambient
            self.command_interrupted.store(
                Int64(self.interrupted_all.load() != 0 and command != 3)
            )
        if self.command != command:
            self.gate.unlock()
            return False
        self.polling = True
        self.gate.unlock()
        return True

    def enter_owned(mut self, identity: Int) -> Bool:
        self.gate.lock()
        if (
            self.polling
            or self.command_owner != identity
            or self.command_owner == 0
        ):
            self.gate.unlock()
            return False
        self.polling = True
        self.gate.unlock()
        return True

    def leave(mut self, completed: Bool):
        self.gate.lock()
        self.polling = False
        if completed:
            self.command_owner = 0
            self.command = 0
        self.gate.unlock()

    @staticmethod
    def _create(
        address: _Address, identity: Int, mut context: RunContext
    ) -> Optional[Exit[Self.T, Self.E]]:
        var state = address.unsafe_bitcast[Self]()
        if not state[].enter(identity, 1, context.mask_depth):
            return None
        if (
            not state[].create_cursor
            and state[].command_interrupted.load() != 0
        ):
            state[].leave(True)
            return Exit[Self.T, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
        if not state[].create_cursor:
            state[].create_cursor = _GraphState[Self.T, Self.E, Self.R]()
        var result: Optional[Exit[Self.T, Self.E]] = None
        var saved_mask = context.mask_depth
        var saved_handoff = context._preserve_terminal_success
        context.mask_depth = state[].command_ambient
        context._preserve_terminal_success = True
        if case .some(ref cursor) = state[].create_cursor:
            if state[].command_interrupted.load() != 0:
                cursor._request_interrupt()
            result = cursor._unsafe_poll(
                state[].create.value(),
                state[].environment._unsafe_mut_pointer()[],
                context,
            )
        context._preserve_terminal_success = saved_handoff
        context.mask_depth = saved_mask
        var complete = Bool(result)
        if complete:
            state[].create_cursor = None
        state[].leave(complete)
        return result^

    @staticmethod
    def _validate(
        address: _Address,
        identity: Int,
        value: Pointer[Self.T, ImmUnsafeUntrackedOrigin],
        mut context: RunContext,
    ) -> Optional[Exit[Bool, Self.E]]:
        var state = address.unsafe_bitcast[Self]()
        if not state[].enter(identity, 2, context.mask_depth):
            return None
        if (
            not state[].validate_cursor
            and state[].command_interrupted.load() != 0
        ):
            state[].leave(True)
            return Exit[Bool, Self.E].failure(
                FailureReason[Self.E].interrupted()
            )
        if not state[].validate_cursor:
            state[].validation = state[].validate(value[])
            state[].validate_cursor = _GraphState[Bool, Self.E, Self.R]()
        var result: Optional[Exit[Bool, Self.E]] = None
        var saved_mask = context.mask_depth
        var saved_handoff = context._preserve_terminal_success
        context.mask_depth = state[].command_ambient
        context._preserve_terminal_success = False
        if case .some(ref cursor) = state[].validate_cursor:
            if state[].command_interrupted.load() != 0:
                cursor._request_interrupt()
            if case .some(recipe) = state[].validation:
                result = cursor._unsafe_poll(
                    recipe, state[].environment._unsafe_mut_pointer()[], context
                )
        context._preserve_terminal_success = saved_handoff
        context.mask_depth = saved_mask
        var complete = Bool(result)
        if complete:
            state[].validate_cursor = None
            state[].validation = None
        state[].leave(complete)
        return result^

    @staticmethod
    def _dispose(
        address: _Address,
        identity: Int,
        mut value: Optional[Self.T],
        mut context: RunContext,
    ) -> Optional[Exit[NoneType, Self.E]]:
        var state = address.unsafe_bitcast[Self]()
        if not state[].enter(identity, 3, context.mask_depth):
            return None
        if not state[].dispose_cursor:
            state[].disposal = state[].dispose(value.take())
            state[].dispose_cursor = _GraphState[NoneType, Self.E, Self.R]()
        var result: Optional[Exit[NoneType, Self.E]] = None
        if case .some(ref cursor) = state[].dispose_cursor:
            if case .some(recipe) = state[].disposal:
                result = cursor._unsafe_poll(
                    recipe, state[].environment._unsafe_mut_pointer()[], context
                )
        var complete = Bool(result)
        if complete:
            state[].dispose_cursor = None
            state[].disposal = None
        state[].leave(complete)
        return result^

    @staticmethod
    def _command(address: _Address, identity: Int) -> Int:
        var state = address.unsafe_bitcast[Self]()
        state[].gate.lock()
        var result = state[].command if state[].command_owner == identity else 0
        state[].gate.unlock()
        return result

    @staticmethod
    def _interrupt(address: _Address, identity: Int):
        var state = address.unsafe_bitcast[Self]()
        state[].gate.lock()
        if state[].command_owner == identity and state[].command != 3:
            state[].command_interrupted.store(1)
        state[].gate.unlock()

    @staticmethod
    def _interrupt_all(address: _Address):
        var state = address.unsafe_bitcast[Self]()
        state[].gate.lock()
        state[].interrupted_all.store(1)
        if state[].command != 3:
            state[].command_interrupted.store(1)
        state[].gate.unlock()

    @staticmethod
    def _lose(
        address: _Address, identity: Int
    ) -> Optional[FailureReason[Self.E]]:
        var state = address.unsafe_bitcast[Self]()
        if not state[].enter_owned(identity):
            return None
        var reason: Optional[FailureReason[Self.E]] = None
        if case .some(ref cursor) = state[].create_cursor:
            reason = cursor._unsafe_settle_driver_loss(
                state[].create.value(),
                state[].environment._unsafe_mut_pointer()[],
            )
        if case .some(ref cursor) = state[].validate_cursor:
            if case .some(recipe) = state[].validation:
                reason = cursor._unsafe_settle_driver_loss(
                    recipe, state[].environment._unsafe_mut_pointer()[]
                )
        if case .some(ref cursor) = state[].dispose_cursor:
            if case .some(recipe) = state[].disposal:
                reason = cursor._unsafe_settle_driver_loss(
                    recipe, state[].environment._unsafe_mut_pointer()[]
                )
        state[].create_cursor = None
        state[].validate_cursor = None
        state[].dispose_cursor = None
        state[].validation = None
        state[].disposal = None
        state[].leave(True)
        return reason^


def _prepare_lifecycle[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Validate: def(T) -> Effect[Bool, E, R],
    Dispose: def(var T) -> Effect[NoneType, E, R],
](
    memory: PreparedMemory,
    var environment: R,
    var create: SharedSlot[Effect[T, E, R]],
    var validate: Validate,
    var dispose: Dispose,
) raises MemoryError -> _Lifecycle[T, E]:
    comptime Bound = _BoundLifecycle[T, E, R, Validate, Dispose]
    Bound.audit_capture()
    var env_slot = memory.reserve[R]()
    var policy_slot = memory.reserve[Bound]()
    var env = env_slot^.initialize(environment^).share()
    var bound = Bound(env^, create^, validate^, dispose^)
    var policy = policy_slot^.initialize(bound^)
    return _Lifecycle[T, E](
        policy^._unsafe_erase(),
        Bound._create,
        Bound._validate,
        Bound._dispose,
        Bound._interrupt,
        Bound._lose,
        Bound._command,
        interrupt_all=Bound._interrupt_all,
    )


from ..memory.cleanup import PreparedCleanupReservation
from ..core.outcome import CleanupRecord
from ..memory.storage import Reservation


struct _Entry[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var value: Optional[Self.T]
    var disposal: Optional[ErasedLease]
    var independent_disposal: Optional[_AdmittedDisposal[Self.T, Self.E]]
    var next_idle: Int
    var idle_since: Duration
    var cleanup: Optional[PreparedCleanupReservation[Self.E]]
    var recovery_cleanup: Optional[PreparedCleanupReservation[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var cleanup: Optional[PreparedCleanupReservation[Self.E]] = None,
        var recovery_cleanup: Optional[
            PreparedCleanupReservation[Self.E]
        ] = None,
    ):
        self.value = None
        self.disposal = None
        self.independent_disposal = None
        self.next_idle = -1
        self.idle_since = Duration()
        self.cleanup = cleanup^
        self.recovery_cleanup = recovery_cleanup^

    def __init__(
        out self,
        var cleanup: Reservation[CleanupRecord[Self.E]],
        var recovery_cleanup: Reservation[CleanupRecord[Self.E]],
    ):
        self.value = None
        self.disposal = None
        self.independent_disposal = None
        self.next_idle = -1
        self.idle_since = Duration()
        self.cleanup = PreparedCleanupReservation[Self.E](cleanup^)
        self.recovery_cleanup = PreparedCleanupReservation[Self.E](
            recovery_cleanup^
        )
