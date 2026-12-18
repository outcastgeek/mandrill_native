"""A parent-scope-owned child scope, observed through stock ResourceValue."""
from ..memory.storage import SharedSlot, MemoryError
from ..core.outcome import Refusal
from ..scope.shared import SharedScope, SharedRegistration
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from ..memory.storage import PreparedMemory
from ..runtime.poll import PendingOperation, RunContext
from ..scope.owner import ScopeOwner, ResourceValue, ScopeFinalization


struct _ResolverLifetime[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var scope: Optional[ScopeOwner[Self.E]]
    var gate: BlockingSpinLock
    var busy: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self):
        self.scope = ScopeOwner[Self.E](suspending_releases=True)
        self.gate = BlockingSpinLock()
        self.busy = False

    def _take_scope(mut self) -> Optional[ScopeOwner[Self.E]]:
        return self.scope.take() if self.scope else None

    def with_scope[
        B: Movable & Deinitable, F: def(mut ScopeOwner[Self.E]) -> B
    ](self, action: F) -> Optional[B]:
        # ResourceValue pins this exact owning value throughout the callback.
        # Mutate the pinned scope in place under an exclusive busy flag so
        # _PreparedOwnedChild observes a stable ScopeOwner identity without
        # holding the lock across callbacks, provider admission, or waits.
        var pointer = Pointer[Self, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        var acquired = False
        with BlockingScopedLock(pointer[].gate):
            if pointer[].scope and not pointer[].busy:
                pointer[].busy = True
                acquired = True
        if not acquired:
            return None
        var result = action(pointer[].scope.value())
        with BlockingScopedLock(pointer[].gate):
            pointer[].busy = False
        return result^


struct _CloseLifetime[Domain: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Domain]
    var _scope: Optional[ScopeOwner[Self.Domain]]
    var _report: Optional[ScopeFinalization[Self.Domain]]
    var _done: Bool
    var _loss_result: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Domain]()

    def __init__(out self, var value: _ResolverLifetime[Self.Domain]):
        # Parent scope waits for ResourceValue pins before moving the resource.
        self._scope = value._take_scope()
        # This private scope contains loader children only, never user resource
        # releases. The outer parent already owns its body primary; starting
        # nested cleanup from success avoids duplicating that move-only E.
        self._report = ScopeFinalization[Self.Domain](
            PrimaryOutcome[Self.Domain].succeeded()
        )
        self._done = False
        self._loss_result = None

    def __init__(
        out self, *, var unsafe_scope: Optional[ScopeOwner[Self.Domain]]
    ):
        self._scope = unsafe_scope^
        self._report = ScopeFinalization[Self.Domain](
            PrimaryOutcome[Self.Domain].succeeded()
        )
        self._done = False
        self._loss_result = None

    @staticmethod
    def release(
        var value: _ResolverLifetime[Self.Domain],
        primary: PrimaryOutcome[Self.Domain],
    ) -> Self:
        return Self(value^)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.ScopeCloseDriverDropped)
        )

    def settle_driver_loss(mut self) -> Self.E:
        if self._done:
            if self._loss_result:
                return self._loss_result.take()
            return self.driver_lost()
        if self._report:
            self._report.value().primary = PrimaryOutcome[Self.Domain].defected(
                Defect.library(LibraryDefect.ScopeCloseDriverDropped)
            )
        if self._scope:
            # The canonical synchronous scope drain invokes each accepted
            # child's acknowledged loss role outside its metadata gate.
            var report = self._report.take()
            var closed = self._scope.value().close_collect(
                report.take_primary()
            )
            var primary, remaining = closed^._take_parts()
            report.primary = primary^
            report.cleanups.append_custody(remaining^)
            self._loss_result = report^.into_reason()
            self._scope = None
        self._report = None
        self._done = True
        if self._loss_result:
            return self._loss_result.take()
        return self.driver_lost()

    def __deinit__(deinit self):
        if not self._done and self._scope:
            _ = self.settle_driver_loss()
        _ = self._scope^
        _ = self._report^
        _ = self._loss_result^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self._done:
            return None
        if not self._scope:
            self._done = True
            return Outcome[NoneType, Self.E].failure(self.driver_lost())
        if not self._scope.value().poll_close(self._report.value(), context):
            return None
        var report = self._report.take()
        var failure = report^.into_reason()
        self._scope = None
        self._done = True
        if failure:
            return Outcome[NoneType, Self.E].failure(failure.take())
        return Outcome[NoneType, Self.E].success(None)


def _release_lifetime[
    E: Movable & Deinitable
](
    var value: _ResolverLifetime[E], primary: PrimaryOutcome[E]
) -> _CloseLifetime[E]:
    return _CloseLifetime[E](value^)


def _prepare_lifetime[
    E: Movable & Deinitable
](mut parent: ScopeOwner[E], memory: PreparedMemory) raises FailureReason[
    E
] -> ResourceValue[_ResolverLifetime[E]]:
    def acquire() raises FailureReason[E] -> _ResolverLifetime[E]:
        return _ResolverLifetime[E]()

    var view = parent.acquire_pending[release=_release_lifetime[E]](
        memory, acquire
    )
    return view^.into_owned()


struct _LifetimeCapture[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var scope: Optional[ScopeOwner[Self.E]]
    var gate: BlockingSpinLock

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self, var scope: ScopeOwner[Self.E]):
        self.scope = scope^
        self.gate = BlockingSpinLock()

    def take(mut self) -> Optional[ScopeOwner[Self.E]]:
        with BlockingScopedLock(self.gate):
            return self.scope.take() if self.scope else None


def _release_captured_scope[
    E: Movable & Deinitable
](
    capture: SharedSlot[_LifetimeCapture[E]], primary: PrimaryOutcome[E]
) -> _CloseLifetime[E]:
    var scope = capture._unsafe_mut_pointer()[].take()
    _ = capture
    return _CloseLifetime[E](unsafe_scope=scope^)


comptime _LifetimeRegistration[E: Movable & Deinitable] = SharedRegistration[
    SharedSlot[_LifetimeCapture[E]],
    _CloseLifetime[E],
    E,
    _release_captured_scope[E],
]


def _prepare_shared_lifetime[
    E: Movable & Deinitable
](parent: SharedScope[E], memory: PreparedMemory) -> Outcome[
    Tuple[ResourceValue[_ResolverLifetime[E]], _LifetimeRegistration[E]],
    FailureReason[E],
]:
    var local = ScopeOwner[E](suspending_releases=True)
    var value: ResourceValue[_ResolverLifetime[E]]
    try:
        value = _prepare_lifetime(local, memory)
    except reason:
        return Outcome[
            Tuple[
                ResourceValue[_ResolverLifetime[E]], _LifetimeRegistration[E]
            ],
            FailureReason[E],
        ].failure(reason^)
    try:
        var capture = (
            memory.reserve[_LifetimeCapture[E]]()
            .initialize(_LifetimeCapture(local^))
            .share()
        )
        var registration = parent.register_release[
            SharedSlot[_LifetimeCapture[E]],
            _CloseLifetime[E],
            _release_captured_scope[E],
        ](memory, capture^)
        return Outcome[
            Tuple[
                ResourceValue[_ResolverLifetime[E]], _LifetimeRegistration[E]
            ],
            FailureReason[E],
        ].success((value^, registration^))
    except error:
        return Outcome[
            Tuple[
                ResourceValue[_ResolverLifetime[E]], _LifetimeRegistration[E]
            ],
            FailureReason[E],
        ].failure(
            FailureReason[E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )
