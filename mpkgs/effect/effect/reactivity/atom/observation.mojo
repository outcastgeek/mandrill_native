"""Scoped atom invalidation observation, composed through the canonical Effect graph."""
from .runtime import Atom, memory_error
from .errors import AtomError
from ..registry.error import AtomRegistryError
from ..ordinary_invalidation import InvalidationError, InvalidationBatch
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome, FailureReason, PrimaryOutcome, Defect
from ...core.defect import LibraryDefect
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...concurrent.pub_sub import (
    PreparedSubscription,
    PreparedSubscriptionTake,
    SubscriptionEvent,
    PubSubError,
)
from ...scope.owner import ResourceValue
from ...scope.shared import SharedScope
from ...scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ...runtime.poll import PendingOperation, RunContext


def _invalidation[
    E: Movable & Deinitable
](unused: NoneType, var error: InvalidationError) -> AtomError[E]:
    return AtomError[E].registry(AtomRegistryError.from_invalidation(error^))


def _delivery[E: Movable & Deinitable](var error: PubSubError) -> AtomError[E]:
    return AtomError[E].registry(
        AtomRegistryError.from_invalidation(
            InvalidationError.from_delivery(error^)
        )
    )


@fieldwise_init
struct _Subscription(Movable, UnsafeAuditedCapture):
    var subscription: PreparedSubscription[InvalidationBatch]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedSubscription[InvalidationBatch]]()

    def close_now(self):
        # A scoped resource owns this pinned row. Closing only changes the hub's
        # guarded subscriber state; the retained handle fields are not moved.
        var pointer = Pointer[
            PreparedSubscription[InvalidationBatch], MutUnsafeUntrackedOrigin
        ](unsafe_from_address=Int(Pointer(to=self.subscription)))
        _ = pointer[].close_now()


@fieldwise_init
struct _Release[Domain: Movable & Deinitable](PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[AtomError[Self.Domain]]
    var subscription: Optional[_Subscription]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.subscription:
            self.subscription.value().close_now()
            self.subscription = None
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _release[
    E: Movable & Deinitable
](
    unused: NoneType,
    var subscription: _Subscription,
    primary: PrimaryOutcome[AtomError[E]],
) raises FailureReason[AtomError[E]] -> _Release[E]:
    return _Release[E](subscription^)


def _wrap(
    unused: NoneType, var subscription: PreparedSubscription[InvalidationBatch]
) -> _Subscription:
    return _Subscription(subscription^)


@fieldwise_init
struct _Drive[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var atom: Atom[Self.A, Self.E, Self.R]
    var subscription: ResourceValue[_Subscription]
    var construction: EffectConstruction[AtomError[Self.E], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()
        require_owned_capture[ResourceValue[_Subscription]]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.atom.try_clone(),
            self.subscription.try_clone(),
            self.construction.try_clone(),
        )


@fieldwise_init
struct _Take[Domain: Movable & Deinitable](PendingOperation):
    comptime A = SubscriptionEvent[InvalidationBatch]
    comptime E = FailureReason[AtomError[Self.Domain]]
    var operation: Optional[PreparedSubscriptionTake[InvalidationBatch]]
    var failure: Optional[Self.E]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.failure:
            return Outcome[Self.A, Self.E].failure(self.failure.take())
        if not self.operation:
            return None
        var result = self.operation.value().poll(context)
        if not result:
            return None
        try:
            return Outcome[Self.A, Self.E].success(result.take().take())
        except error:
            if error.code == PubSubError.interrupted:
                return Outcome[Self.A, Self.E].failure(self.cancelled())
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(_delivery[Self.Domain](error^))
            )

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()


def _take[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Drive[A, E, R], mut environment: R, context: RunContext
) raises MemoryError -> _Take[E]:
    def admitted(
        subscription: _Subscription,
    ) {capture} -> Outcome[
        PreparedSubscriptionTake[InvalidationBatch], PubSubError
    ]:
        try:
            return .success(
                subscription.subscription.take(capture.construction.memory())
            )
        except error:
            return .failure(error^)

    var ready = capture.subscription.with_value(admitted)
    if not ready:
        return _Take[E](
            None,
            FailureReason[AtomError[E]].defected(
                Defect.library(LibraryDefect.ResourceScopeEnded)
            ),
        )
    try:
        return _Take[E](ready.take().take(), None)
    except error:
        return _Take[E](
            None, FailureReason[AtomError[E]].expected(_delivery[E](error^))
        )


def _continue[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Drive[A, E, R], var ready: NoneType, mut environment: R) -> Effect[
    NoneType, AtomError[E], R
]:
    return drive_atom[A, E, R](capture)


def _observed[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Drive[A, E, R],
    var event: SubscriptionEvent[InvalidationBatch],
    mut environment: R,
) -> Effect[NoneType, AtomError[E], R]:
    comptime Result = Effect[NoneType, AtomError[E], R]
    if event.is_end():
        return Result.from_result_once_with_storage(
            capture.construction, .success(None)
        )
    var relevant = event.is_lagged()
    if not relevant:
        var item = event^.take_item()
        try:
            var dependencies = capture.atom.registry().dependencies_of(
                capture.atom.id()
            )
            ref keys = item.value().value().keys
            var selected_keys = keys.as_span()
            for position in range(len(selected_keys)):
                ref key = selected_keys[position]
                for index in range(len(dependencies)):
                    # Borrow canonical identity bytes; do not retain keys merely
                    # to compare the current graph snapshot.
                    var left = dependencies.at(index).as_bytes()
                    var right = key.as_bytes()
                    var equal = len(left) == len(right)
                    if equal:
                        for byte in range(len(left)):
                            if left[byte] != right[byte]:
                                equal = False
                                break
                    if equal:
                        relevant = True
                        break
                if relevant:
                    break
        except error:
            return Result.from_result_once_with_storage(
                capture.construction, .failure(AtomError[E].registry(error^))
            )
    if relevant:
        try:
            var following = capture.try_clone()
            var memory = capture.construction.memory().try_clone()
            var refresh = capture.atom.refresh(memory)
            return refresh^.flat_map_with_storage[
                _Drive[A, E, R], NoneType, _continue[A, E, R]
            ](capture.construction, following^)
        except error:
            return Result.construction_refused(capture.construction, error^)
    return drive_atom[A, E, R](capture)


def drive_atom[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Drive[A, E, R]) -> Effect[NoneType, AtomError[E], R]:
    try:
        var waiting = Effect[
            SubscriptionEvent[InvalidationBatch], AtomError[E], R
        ].pending_reason_with_storage[
            _Drive[A, E, R], _Take[E], _take[A, E, R]
        ](
            capture.construction, capture.try_clone()
        )
        return waiting^.flat_map_with_storage[
            _Drive[A, E, R], NoneType, _observed[A, E, R]
        ](capture.construction, capture.try_clone())
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct _Acquire[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var atom: Optional[Atom[Self.A, Self.E, Self.R]]
    var construction: Optional[EffectConstruction[AtomError[Self.E], Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()


def _driver[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: SharedSlot[_Acquire[A, E, R]],
    var subscription: ResourceValue[_Subscription],
) -> _Drive[A, E, R]:
    var owner = capture._unsafe_mut_pointer()
    return _Drive[A, E, R](
        owner[].atom.take(), subscription^, owner[].construction.take()
    )


def _acquire_observation_attempt[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    atom: Atom[A, E, R],
    scope: SharedScope[AtomError[E]],
    construction: EffectConstruction[AtomError[E], R],
) -> Effect[_Drive[A, E, R], AtomError[E], R]:
    """Acquire and register subscription before any initial evaluation is run.
    """
    try:
        var retained = (
            construction.memory()
            .reserve[_Acquire[A, E, R]]()
            .initialize(
                _Acquire[A, E, R](atom.try_clone(), construction.try_clone())
            )
            .share()
        )
        var release_capture = (
            construction.memory().reserve[NoneType]().initialize(None).share()
        )
        var invalidations = atom.registry().invalidations()
        var subscribed = invalidations.subscribe[R]()
        var mapped = subscribed^.map_error_with_storage[
            NoneType, AtomError[E], _invalidation[E]
        ](construction, None)
        var wrapped = mapped^.map_with_storage[NoneType, _Subscription, _wrap](
            construction, None
        )
        var resource = _acquire_effect_in_scope_shared_with_storage[
            NoneType, _Subscription, AtomError[E], R, _Release[E], _release[E]
        ](construction, wrapped^, release_capture, scope)
        return resource^.map_with_storage[
            SharedSlot[_Acquire[A, E, R]], _Drive[A, E, R], _driver[A, E, R]
        ](construction, retained^)
    except error:
        return .construction_refused(construction, error^)


def initial_driver[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Drive[A, E, R]) -> Effect[NoneType, AtomError[E], R]:
    """The owning task runs initial refresh, then waits for relevant changes."""
    try:
        var next = capture.try_clone()
        var memory = capture.construction.memory().try_clone()
        var refreshed = capture.atom.refresh(memory)
        return refreshed^.flat_map_with_storage[
            _Drive[A, E, R], NoneType, _continue[A, E, R]
        ](capture.construction, next^)
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct _Plan[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var atom: Atom[Self.A, Self.E, Self.R]
    var scope: SharedScope[AtomError[Self.E]]
    var construction: EffectConstruction[AtomError[Self.E], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()
        require_owned_capture[SharedScope[AtomError[Self.E]]]()


def _seed[
    E: Movable & Deinitable, R: HasMemory
](unused: NoneType, mut environment: R) -> Outcome[NoneType, AtomError[E]]:
    return .success(None)


def _acquire_next[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](plan: _Plan[A, E, R], var ready: NoneType, mut environment: R) -> Effect[
    _Drive[A, E, R], AtomError[E], R
]:
    return _acquire_observation_attempt[A, E, R](
        plan.atom, plan.scope, plan.construction
    )


def acquire_observation[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    atom: Atom[A, E, R],
    scope: SharedScope[AtomError[E]],
    construction: EffectConstruction[AtomError[E], R],
) -> Effect[_Drive[A, E, R], AtomError[E], R]:
    """Every execution acquires an independent scoped subscription before refresh.
    """
    try:
        var plan = _Plan[A, E, R](
            atom.try_clone(), scope.try_clone(), construction.try_clone()
        )
        var seed = Effect[NoneType, AtomError[E], R]._leaf_with_storage[
            NoneType, _seed[E, R]
        ](construction, None)
        return seed^.flat_map_with_storage[
            _Plan[A, E, R], _Drive[A, E, R], _acquire_next[A, E, R]
        ](construction, plan^)
    except error:
        return .construction_refused(construction, error^)


from ...runtime.shared_fork import HasTaskEnvironment, fork_shared_effect_recipe
from ...runtime.max_cpu import HasMAXTaskProvider, RawEffectFiberOperation
from ...scope.owner import OwnedFiber

comptime ObserverFiber[
    E: Movable & Deinitable,
    R: HasTaskEnvironment & HasMAXTaskProvider & Deinitable,
] = OwnedFiber[
    RawEffectFiberOperation[NoneType, AtomError[E], R, R.task_width],
    AtomError[E],
]


def _child[
    E: Movable & Deinitable,
    R: HasTaskEnvironment & HasMAXTaskProvider & Deinitable,
](unused: NoneType, environment: R) raises FailureReason[AtomError[E]] -> R:
    try:
        return environment.task_environment()
    except error:
        raise FailureReason[AtomError[E]].expected(AtomError[E].memory(error))


@fieldwise_init
struct _ForkPlan[
    E: Movable & Deinitable,
    R: HasTaskEnvironment & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    var scope: SharedScope[AtomError[Self.E]]
    var construction: EffectConstruction[AtomError[Self.E], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedScope[AtomError[Self.E]]]()


def _fork_driver[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskEnvironment & HasMAXTaskProvider & Deinitable,
](
    capture: _ForkPlan[E, R], var driver: _Drive[A, E, R], mut environment: R
) -> Effect[ObserverFiber[E, R], AtomError[E], R]:
    try:
        var memory = capture.construction.memory().try_clone()
        var program = initial_driver[A, E, R](driver)
        return fork_shared_effect_recipe[
            NoneType,
            NoneType,
            AtomError[E],
            R,
            R,
            _child[E, R],
            memory_error[E],
        ](None, program^, capture.scope, memory)
    except error:
        return .construction_refused(capture.construction, error^)


def observe[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTaskEnvironment & HasMAXTaskProvider & Deinitable,
](
    atom: Atom[A, E, R],
    scope: SharedScope[AtomError[E]],
    mut construction: PreparedMemory,
) -> Effect[ObserverFiber[E, R], AtomError[E], R]:
    """Register subscription, then admit one scope-owned native driver task."""
    try:
        var selected = atom.construction(construction)
        var fork = _ForkPlan[E, R](scope.try_clone(), selected.try_clone())
        var acquired = acquire_observation[A, E, R](atom, scope, selected)
        return acquired^.flat_map_with_storage[
            _ForkPlan[E, R], ObserverFiber[E, R], _fork_driver[A, E, R]
        ](selected, fork^)
    except error:
        return .refused(error^, memory_error[E])
