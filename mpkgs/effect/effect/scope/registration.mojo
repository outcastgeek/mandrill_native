"""Cold standalone release registration, including yielding closed-scope cleanup."""
from ..core.defect import LibraryDefect
from .shared import SharedRegistration
from .acquisition import HasSharedScope
from .owner import (
    HasScope,
    ScopeFinalization,
    _Registration,
    _StandaloneRelease,
    _prepare_standalone,
    _poll_standalone_release,
    _lose_standalone_release,
    retain_cleanup_failure,
)
from ..core.capture import require_owned_capture
from ..core.computation import Effect, Exit, HasMemory
from ..core.outcome import PrimaryOutcome, FailureReason, Defect, Refusal
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    ErasedLease,
)
from ..runtime.poll import PendingOperation, RunContext, ComposedOperation


def _shared_release[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    Op: PendingOperation,
    make: def(C, PrimaryOutcome[E]) thin -> Op,
](capture: SharedSlot[C], primary: PrimaryOutcome[E]) -> Op:
    return make(capture.value(), primary)


struct _RegisterRelease[
    C: Movable & Deinitable,
    Op: PendingOperation,
    R: HasMemory & HasScope & Deinitable,
    make: def(C, PrimaryOutcome[R.E]) thin -> Op,
](ComposedOperation):
    comptime A = NoneType
    comptime E = FailureReason[Self.R.E]
    comptime Stored = _StandaloneRelease[SharedSlot[Self.C], Self.Op]
    var _unsafe_capture: Pointer[SharedSlot[Self.C], ImmUntrackedOrigin]
    var _unsafe_env: Pointer[Self.R, MutUntrackedOrigin]
    var _entry: Optional[ErasedLease]
    var _report: ScopeFinalization[Self.R.E]
    var _done: Bool
    var _accepted: Bool

    def __init__(
        out self,
        *,
        unsafe_capture: Pointer[SharedSlot[Self.C], ImmUntrackedOrigin],
        unsafe_env: Pointer[Self.R, MutUntrackedOrigin],
    ):
        # The pending graph bridge retains both original owners until this
        # cursor retires. Accepted scope entries retain their own capture owner.
        self._unsafe_capture = unsafe_capture
        self._unsafe_env = unsafe_env
        self._entry = None
        self._report = ScopeFinalization[Self.R.E](
            PrimaryOutcome[Self.R.E].defected(
                Defect.library(LibraryDefect.ScopeRegistrationClosed, code=4108)
            )
        )
        self._done = False
        self._accepted = False

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.RunDriverDropped, code=4109)
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.R.E]]:
        if self._done:
            return None
        ref scope = self._unsafe_env[].scope()
        if self._accepted:
            var settled, reason = scope._poll_registration_rejections(context)
            if not settled:
                return None
            self._done = True
            if reason:
                return Exit[NoneType, Self.R.E].failure(reason.take())
            return Exit[NoneType, Self.R.E].success(None)
        if not self._entry:
            if not scope.is_closed() and not scope._suspending_releases:
                self._done = True
                return Exit[NoneType, Self.R.E].failure(
                    Self.E.refused(Refusal(0, 0, 0, MemoryError.InvalidLayout))
                )
            try:
                scope._select_cleanup_context(context)
                var memory = self._unsafe_env[].memory().try_clone()
                if scope._metadata:
                    memory = (
                        scope._metadata.value()
                        .value()
                        .resource_memory.try_clone()
                    )
                var admitted = _prepare_standalone[Self.Stored, Self.R.E](
                    scope, memory
                )
                var held = self._unsafe_capture[].try_clone()
                self._entry = admitted.install(
                    Self.Stored(held^, None),
                    _poll_standalone_release[
                        Self.R.E,
                        SharedSlot[Self.C],
                        Self.Op,
                        _shared_release[Self.C, Self.R.E, Self.Op, Self.make],
                    ],
                    _lose_standalone_release[
                        Self.R.E, SharedSlot[Self.C], Self.Op
                    ],
                )
            except error:
                self._done = True
                return Exit[NoneType, Self.R.E].failure(
                    Self.E.refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
            if not scope.is_closed():
                scope._accept_standalone(self._entry.take())
                self._accepted = True
                return self.poll(context)

        var pointer = (
            self._entry.value()
            ._unsafe_data()
            .unsafe_bitcast[_Registration[Self.R.E]]()
        )
        var depth = context.mask_depth
        context.mask_depth = max(depth, 1)
        var settled = pointer[].poll(
            pointer[].storage._unsafe_data(), self._report.primary, context
        )
        context.mask_depth = depth
        if not settled:
            return None
        try:
            _ = settled.take().take()
        except reason:
            retain_cleanup_failure(
                self._report.cleanups, reason^, pointer[].cleanup.take()
            )
        # Keep the erased entry visible until its raw callback and cleanup
        # custody accesses are finished.
        var retired = self._entry.take()
        _ = retired^
        self._done = True
        var reason = self._report^.into_reason()
        self._report = ScopeFinalization[Self.R.E](
            PrimaryOutcome[Self.R.E].succeeded()
        )
        if reason:
            return Exit[NoneType, Self.R.E].failure(reason.take())
        return Exit[NoneType, Self.R.E].success(None)

    def settle_driver_loss(mut self) -> Self.E:
        if self._entry:
            var pointer = (
                self._entry.value()
                ._unsafe_data()
                .unsafe_bitcast[_Registration[Self.R.E]]()
            )
            var lost = pointer[].lose.value()(pointer[].storage._unsafe_data())
            if lost:
                retain_cleanup_failure(
                    self._report.cleanups, lost.take(), pointer[].cleanup.take()
                )
            var retired = self._entry.take()
            _ = retired^
            self._done = True
            var reason = self._report^.into_reason()
            self._report = ScopeFinalization[Self.R.E](
                PrimaryOutcome[Self.R.E].succeeded()
            )
            if reason:
                return reason.take()
        return self.driver_lost()


def _unsafe_start_registration[
    C: Movable & Deinitable,
    Op: PendingOperation,
    R: HasMemory & HasScope & Deinitable,
    make: def(C, PrimaryOutcome[R.E]) thin -> Op,
](capture: SharedSlot[C], mut env: R,) -> _RegisterRelease[C, Op, R, make]:
    return _RegisterRelease[C, Op, R, make](
        unsafe_capture=Pointer[SharedSlot[C], ImmUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=capture))
        ),
        unsafe_env=Pointer[R, MutUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )


def register_release[
    C: Movable & Deinitable,
    Op: PendingOperation,
    R: HasMemory & HasScope & Deinitable,
    make: def(C, PrimaryOutcome[R.E]) thin -> Op,
    on_memory: def(MemoryError) thin -> R.E,
](var capture: C, mut storage: PreparedMemory) -> Effect[NoneType, R.E, R]:
    """Register once per run; closed scopes await the admitted release immediately.

    The closed-scope defect remains primary, and release failures are retained
    as cleanup. Physical preadmission refusal skips the release factory.
    """
    comptime assert Op.A == NoneType, "registered release must return None"
    comptime assert (
        Op.E == FailureReason[R.E]
    ), "registered release error must match scope E"
    require_owned_capture[C]()
    require_owned_capture[Op]()
    require_owned_capture[R]()
    try:
        var slot = storage.reserve[C]()
        var held = slot^.initialize(capture^).share()
        # The graph owns SharedSlot[C] and R until this borrowed cursor retires.
        return Effect[NoneType, R.E, R].unsafe_pending_reason[
            SharedSlot[C],
            _RegisterRelease[C, Op, R, make],
            _unsafe_start_registration[C, Op, R, make],
            on_memory,
        ](held^, storage)
    except error:
        var refused = Effect[NoneType, R.E, R](on_memory)
        refused._refusal = error^
        return refused^


def _start_shared_registration[
    C: Movable & Deinitable,
    Op: PendingOperation,
    R: HasMemory & HasSharedScope & Deinitable,
    make: def(C, PrimaryOutcome[R.E]) thin -> Op,
](
    capture: SharedSlot[C], mut env: R, context: RunContext
) raises MemoryError -> SharedRegistration[
    SharedSlot[C], Op, R.E, _shared_release[C, R.E, Op, make]
]:
    var scope = env.shared_scope()
    return SharedRegistration[
        SharedSlot[C], Op, R.E, _shared_release[C, R.E, Op, make]
    ].prepare(
        scope,
        env.memory(),
        capture.try_clone(),
        context._cleanup_context(),
        unsafe_resource_memory=scope._state.value().resource_memory.try_clone(),
    )


def register_shared_release[
    C: Movable & Deinitable,
    Op: PendingOperation,
    R: HasMemory & HasSharedScope & Deinitable,
    make: def(C, PrimaryOutcome[R.E]) thin -> Op,
    on_memory: def(MemoryError) thin -> R.E,
](var capture: C, mut construction: PreparedMemory) -> Effect[NoneType, R.E, R]:
    """Cold counted-scope registration with preadmitted protected rejection."""
    require_owned_capture[C]()
    comptime Registration = SharedRegistration[
        SharedSlot[C], Op, R.E, _shared_release[C, R.E, Op, make]
    ]
    Registration.audit_capture()
    try:
        var held = construction.reserve[C]().initialize(capture^).share()
        return Effect[NoneType, R.E, R].pending_reason_fallible[
            SharedSlot[C],
            Registration,
            _start_shared_registration[C, Op, R, make],
            on_memory,
        ](held^, construction)
    except error:
        var refused = Effect[NoneType, R.E, R](on_memory)
        refused._refusal = error^
        return refused^
