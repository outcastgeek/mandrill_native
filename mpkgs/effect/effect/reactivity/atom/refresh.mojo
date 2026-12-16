"""Generation-fenced derived evaluation, atomic status commit and rejection custody."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .runtime import (
    Atom,
    memory_error,
    publication_error,
    admission_error,
    publication_memory,
)
from .errors import AtomError
from ..async_result import AsyncResult
from ..atom_ref.context import AtomReadContext, AtomObservations
from ..registry.error import AtomRegistryError
from ..registry.snapshots import AtomChanges
from ...core.computation import Effect, EffectConstruction, Exit, HasMemory
from ...core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    RuntimeErrorMapTarget,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...cache.shared import SharedValue
from ...concurrent.pub_sub import (
    PubSubError,
    PublishReport,
    PayloadView,
    PubSubShutdown,
)
from ...concurrent.semaphore import PreparedSemaphorePermit, PositiveWeight
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
)
from ...scope.finalization import ensuring


@fieldwise_init
struct _Permit(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var permit: Optional[PreparedSemaphorePermit]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedSemaphorePermit]()


def _release[
    E: Movable & Deinitable, R: HasMemory
](cell: SharedSlot[_Permit], mut env: R) -> Outcome[NoneType, AtomError[E]]:
    var permit: Optional[PreparedSemaphorePermit] = None
    var pointer = cell._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].permit:
            permit = pointer[].permit.take()
    _ = permit^
    return .success(None)


@fieldwise_init
struct _Plan[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var atom: Atom[Self.A, Self.E, Self.R]
    var construction: EffectConstruction[AtomError[Self.E], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()


@fieldwise_init
struct _Start[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var generation: UInt64
    var previous: Optional[SharedValue[Self.A]]
    var tracking: AtomReadContext

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    def into_parts(
        deinit self,
    ) -> Tuple[UInt64, Optional[SharedValue[Self.A]], AtomReadContext]:
        return self.generation, self.previous^, self.tracking^


@fieldwise_init
struct _Running[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var start: _Start[Self.A]
    var status: AsyncResult[Self.A, AtomError[Self.E]]

    def into_parts(
        deinit self,
    ) -> Tuple[_Start[Self.A], AsyncResult[Self.A, AtomError[Self.E]]]:
        return self.start^, self.status^


def _start[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Plan[A, E, R], mut env: R) -> Outcome[_Running[A, E], AtomError[E]]:
    var tracking: AtomReadContext
    try:
        tracking = capture.atom.read_context()
    except error:
        return .failure(AtomError[E].memory(error))
    var generation: UInt64
    try:
        generation = capture.atom._registry.begin_evaluation_owned(
            capture.atom._id, capture.atom._owner
        )
    except error:
        return .failure(AtomError[E].registry(error^))
    var snapshot: PayloadView[AsyncResult[A, AtomError[E]]]
    try:
        snapshot = capture.atom._status.read_now()
    except error:
        return .failure(AtomError[E].publication(error))
    var previous: Optional[SharedValue[A]] = None
    var running_previous: Optional[SharedValue[A]] = None
    try:
        var current = snapshot.value().current_success()
        if current:
            previous = current.value()[].try_clone()
        if previous:
            running_previous = previous.value().try_clone()
        var running = AsyncResult[A, AtomError[E]].running(
            generation, running_previous^, Bool(previous)
        )
        return .success(
            _Running[A, E](
                _Start[A](generation, previous^, tracking^), running^
            )
        )
    except error:
        return .failure(AtomError[E].memory(error))


@fieldwise_init
struct _OnceStart[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var value: Optional[_Start[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()


@fieldwise_init
struct _TakeStart[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var cell: SharedSlot[_OnceStart[Self.A]]
    var construction: EffectConstruction[AtomError[Self.E], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _take_start[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _TakeStart[A, E, R], var report: PublishReport, mut env: R
) -> Effect[_Start[A], AtomError[E], R]:
    var start: Optional[_Start[A]] = None
    var pointer = capture.cell._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            start = pointer[].value.take()
    var result: Outcome[_Start[A], AtomError[E]]
    if start:
        result = .success(start.take())
    else:
        result = .failure(AtomError[E].input_consumed())
    return Effect[_Start[A], AtomError[E], R].from_result_once_with_storage(
        capture.construction, result^
    )


def _publish_running[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Plan[A, E, R], var running: _Running[A, E], mut env: R) -> Effect[
    _Start[A], AtomError[E], R
]:
    var start, status = running^.into_parts()
    try:
        var cell = capture.construction.capture(
            _OnceStart[A](BlockingSpinLock(), Optional(start^))
        )
        var publication = EffectConstruction[PubSubError, R](
            capture.construction.memory().try_clone(), publication_memory
        )
        var program = capture.atom._status.set(status^, publication)
        var mapped = program^.map_error_with_storage[
            NoneType, AtomError[E], publication_error[E]
        ](capture.construction, None)
        return mapped^.flat_map_with_storage[
            _TakeStart[A, E, R], _Start[A], _take_start[A, E, R]
        ](
            capture.construction,
            _TakeStart[A, E, R](cell^, capture.construction.try_clone()),
        )
    except error:
        return .construction_refused(capture.construction, error^)


def _begin_permit[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Plan[A, E, R], var permit: PreparedSemaphorePermit, mut env: R
) -> Effect[_Start[A], AtomError[E], R]:
    try:
        var memory = capture.construction.memory().try_clone()
        var held = (
            memory.reserve[_Permit]()
            .initialize(_Permit(BlockingSpinLock(), Optional(permit^)))
            .share()
        )
        var start = Effect[_Running[A, E], AtomError[E], R]._leaf_with_storage[
            _Plan[A, E, R], _start[A, E, R]
        ](
            capture.construction,
            _Plan[A, E, R](
                capture.atom.try_clone(), capture.construction.try_clone()
            ),
        )
        var body = start^.flat_map_with_storage[
            _Plan[A, E, R], _Start[A], _publish_running[A, E, R]
        ](
            capture.construction,
            _Plan[A, E, R](
                capture.atom.try_clone(), capture.construction.try_clone()
            ),
        )
        var cleanup = Effect[NoneType, AtomError[E], R]._leaf_with_storage[
            SharedSlot[_Permit], _release[E, R]
        ](capture.construction, held^)
        return ensuring[_Start[A], AtomError[E], R, memory_error[E]](
            body^, cleanup^, memory
        )
    except error:
        return .construction_refused(capture.construction, error^)


def _map_evaluation[
    E: Movable & Deinitable
](unused: NoneType, var error: E) -> AtomError[E]:
    return AtomError[E].evaluation(error^)


def _materialize[
    A: Movable & Deinitable, E: Movable & Deinitable
](unused: NoneType, var result: Exit[A, AtomError[E]]) -> Exit[
    Exit[A, AtomError[E]], AtomError[E]
]:
    return .success(result^)


def _materialize_publication[
    E: Movable & Deinitable
](unused: NoneType, var result: Exit[PublishReport, AtomError[E]]) -> Exit[
    Exit[PublishReport, AtomError[E]], AtomError[E]
]:
    return .success(result^)


@fieldwise_init
struct _Evaluation[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var plan: _Plan[Self.A, Self.E, Self.R]
    var generation: UInt64
    var previous: Optional[SharedValue[Self.A]]
    var tracking: AtomReadContext

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()

    def into_parts(
        deinit self,
    ) -> Tuple[
        _Plan[Self.A, Self.E, Self.R],
        UInt64,
        Optional[SharedValue[Self.A]],
        AtomReadContext,
    ]:
        return self.plan^, self.generation, self.previous^, self.tracking^


@fieldwise_init
struct _Pending[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var gate: BlockingSpinLock
    var outcome: Optional[Exit[Self.A, AtomError[Self.E]]]
    var previous: Optional[SharedValue[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _Commit[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var evaluation: _Evaluation[Self.A, Self.E, Self.R]
    var pending: SharedSlot[_Pending[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()


def _evaluated[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Evaluation[A, E, R],
    var outcome: Exit[A, AtomError[E]],
    mut env: R,
) -> Effect[NoneType, AtomError[E], R]:
    try:
        var pending = capture.plan.construction.capture(
            _Pending[A, E](BlockingSpinLock(), Optional(outcome^), None)
        )
        var pointer = pending._unsafe_mut_pointer()
        if capture.previous:
            pointer[].previous = capture.previous.value().try_clone()
        var evaluation = _Evaluation[A, E, R](
            _Plan[A, E, R](
                capture.plan.atom.try_clone(),
                capture.plan.construction.try_clone(),
            ),
            capture.generation,
            None,
            capture.tracking.try_clone(),
        )
        var memory = capture.plan.construction.memory().try_clone()
        var admitted = _acquire(
            capture.plan.atom, capture.plan.construction, memory
        )
        return admitted^.flat_map_with_storage[
            _Commit[A, E, R], NoneType, _commit_permit[A, E, R]
        ](capture.plan.construction, _Commit[A, E, R](evaluation^, pending^))
    except error:
        return .construction_refused(capture.plan.construction, error^)


def _evaluate[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Plan[A, E, R], var start: _Start[A], mut env: R) -> Effect[
    NoneType, AtomError[E], R
]:
    var generation, previous, tracking = start^.into_parts()
    try:
        var selected = tracking.try_clone()
        var evaluation = _Evaluation[A, E, R](
            _Plan[A, E, R](
                capture.atom.try_clone(), capture.construction.try_clone()
            ),
            generation,
            previous^,
            tracking^,
        )
        var source = capture.atom._evaluate.call(selected^)
        var mapped = source^.map_error_with_storage[
            NoneType, AtomError[E], _map_evaluation[E]
        ](capture.construction, None)
        var materialized = mapped^.fold_exit_with_storage[
            NoneType, Exit[A, AtomError[E]], AtomError[E], _materialize[A, E]
        ](capture.construction, None)
        return materialized^.flat_map_with_storage[
            _Evaluation[A, E, R], NoneType, _evaluated[A, E, R]
        ](capture.construction, evaluation^)
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct _Decision(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var result: Optional[Outcome[Tuple[Bool, AtomChanges], AtomRegistryError]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[AtomRegistryError]()


@fieldwise_init
struct _Guard[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var atom: Atom[Self.A, Self.E, Self.R]
    var generation: UInt64
    var observed: Optional[AtomObservations]
    var decision: SharedSlot[_Decision]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()


def _guard[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Guard[A, E, R], status: AsyncResult[A, AtomError[E]]) -> Bool:
    var result: Outcome[Tuple[Bool, AtomChanges], AtomRegistryError]
    var accepted = False
    try:
        var committed = capture.atom._registry.commit_evaluation(
            capture.atom._id, capture.generation, capture.observed
        )
        accepted = committed[0]
        result = .success(committed^)
    except error:
        result = .failure(error^)
    var pointer = capture.decision._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        pointer[].result = result^
    return accepted


@fieldwise_init
struct _Rejected[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var gate: BlockingSpinLock
    var status: Optional[AsyncResult[Self.A, AtomError[Self.E]]]
    var target: Optional[RuntimeErrorMapTarget[AtomError[Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _discard[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Exit[A, E]) -> Exit[NoneType, E]:
    try:
        var value = outcome^.take()
        _ = value^
        return .success(None)
    except reason:
        return .failure(reason^)


def _recover_error[
    E: Movable & Deinitable
](var error: SharedValue[AtomError[E]]) -> AtomError[E]:
    var value, retained = error^.try_into_owned()
    if value:
        return value.take()
    return AtomError[E].retained_failure(retained.take())


def _rejected[
    A: Movable & Deinitable, E: Movable & Deinitable
](cell: SharedSlot[_Rejected[A, E]]) -> Exit[NoneType, AtomError[E]]:
    var status: Optional[AsyncResult[A, AtomError[E]]] = None
    var target: Optional[RuntimeErrorMapTarget[AtomError[E]]] = None
    var pointer = cell._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].status:
            status = pointer[].status.take()
        if pointer[].target:
            target = pointer[].target.take()
    if not status or not target:
        return .failure(
            FailureReason[AtomError[E]].expected(AtomError[E].input_consumed())
        )
    var settled = status.take().into_outcome()
    if not settled:
        return .failure(
            FailureReason[AtomError[E]].expected(AtomError[E].input_consumed())
        )
    var outcome = _discard(settled.take())
    try:
        return .success(outcome^.take())
    except reason:
        return .failure(
            reason
            ^._unsafe_map_error_target_with(target.value(), _recover_error[E])
        )


@fieldwise_init
struct _Publication[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var plan: _Plan[Self.A, Self.E, Self.R]
    var generation: UInt64
    var previous: Optional[SharedValue[Self.A]]
    var decision: SharedSlot[_Decision]
    var rejected: SharedSlot[_Rejected[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()


@fieldwise_init
struct _Publish[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable
):
    var publication: _Publication[Self.A, Self.E, Self.R]
    var status: AsyncResult[Self.A, AtomError[Self.E]]
    var predicate: _Guard[Self.A, Self.E, Self.R]

    def into_parts(
        deinit self,
    ) -> Tuple[
        _Publication[Self.A, Self.E, Self.R],
        AsyncResult[Self.A, AtomError[Self.E]],
        _Guard[Self.A, Self.E, Self.R],
    ]:
        return self.publication^, self.status^, self.predicate^


@fieldwise_init
struct _Stale[E: Movable & Deinitable](Movable):
    var outcome: Exit[NoneType, AtomError[Self.E]]

    def into_outcome(deinit self) -> Exit[NoneType, AtomError[Self.E]]:
        return self.outcome^


comptime _Prepared[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
] = Variant[_Stale[E], _Publish[A, E, R]]


def _prepare[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Commit[A, E, R], mut env: R) -> Outcome[
    _Prepared[A, E, R], AtomError[E]
]:
    var outcome: Optional[Exit[A, AtomError[E]]] = None
    var previous: Optional[SharedValue[A]] = None
    var pointer = capture.pending._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].outcome:
            outcome = pointer[].outcome.take()
        if pointer[].previous:
            previous = pointer[].previous.take()
    if not outcome:
        return .failure(AtomError[E].input_consumed())
    ref atom = capture.evaluation.plan.atom
    var generation = capture.evaluation.generation
    if not atom._registry.is_current(atom._id, generation):
        return .success(_Prepared[A, E, R](_Stale[E](_discard(outcome.take()))))
    var observed: Optional[AtomObservations] = None
    var previous_for_stale: Optional[SharedValue[A]] = None
    try:
        if outcome.value().is_success():
            observed = capture.evaluation.tracking.collected()
        if previous:
            previous_for_stale = previous.value().try_clone()
        var status = AsyncResult[A, AtomError[E]].settle(
            generation,
            outcome.take(),
            previous^,
            capture.evaluation.plan.construction.memory(),
        )
        var rejected = status.try_clone()
        var count = 0
        var stored = rejected.outcome()
        if stored:
            count = stored.value()[].visit(
                lambda (value: SharedValue[A]) -> Int: 0,
                lambda (
                    reason: FailureReason[SharedValue[AtomError[E]]]
                ) -> Int: reason.cleanup_count(),
            )
        var target = RuntimeErrorMapTarget[AtomError[E]](
            capture.evaluation.plan.construction.memory(), count
        )
        var rejection = capture.evaluation.plan.construction.capture(
            _Rejected[A, E](
                BlockingSpinLock(), Optional(rejected^), Optional(target^)
            )
        )
        var decision = capture.evaluation.plan.construction.capture(
            _Decision(BlockingSpinLock(), None)
        )
        var predicate = _Guard[A, E, R](
            atom.try_clone(), generation, observed^, decision.try_clone()
        )
        var publication = _Publication[A, E, R](
            _Plan[A, E, R](
                atom.try_clone(),
                capture.evaluation.plan.construction.try_clone(),
            ),
            generation,
            previous_for_stale^,
            decision^,
            rejection^,
        )
        return .success(
            _Prepared[A, E, R](
                _Publish[A, E, R](publication^, status^, predicate^)
            )
        )
    except error:
        return .failure(AtomError[E].memory(error))


def _unit_effect[
    E: Movable & Deinitable, R: HasMemory
](
    construction: EffectConstruction[AtomError[E], R],
    var result: Exit[NoneType, AtomError[E]],
) -> Effect[NoneType, AtomError[E], R]:
    return Effect[NoneType, AtomError[E], R].from_exit_once_with_storage(
        construction, result^
    )


def _notify[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](plan: _Plan[A, E, R], var changes: AtomChanges) -> Effect[
    NoneType, AtomError[E], R
]:
    var source = plan.atom._registry.notify[R](changes^)
    return source^.map_error_with_storage[
        NoneType, AtomError[E], _committed_map[E]
    ](plan.construction, None)


def _committed[
    E: Movable & Deinitable
](var error: AtomRegistryError) -> AtomError[E]:
    return AtomError[E].committed_without_invalidation(error^)


def _committed_map[
    E: Movable & Deinitable
](capture: NoneType, var error: AtomRegistryError) -> AtomError[E]:
    return _committed[E](error^)


def _settle_stale[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Publication[A, E, R],
    var changes: Optional[AtomChanges],
    mut env: R,
) -> Effect[NoneType, AtomError[E], R]:
    try:
        var previous: Optional[SharedValue[A]] = None
        if capture.previous:
            previous = capture.previous.value().try_clone()
        var status = AsyncResult[A, AtomError[E]].settle(
            capture.generation,
            Exit[A, AtomError[E]].failure(
                FailureReason[AtomError[E]].interrupted()
            ),
            previous^,
            capture.plan.construction.memory(),
        )
        var publication = EffectConstruction[PubSubError, R](
            capture.plan.construction.memory().try_clone(), publication_memory
        )
        var set = capture.plan.atom._status.set(status^, publication)
        var mapped = set^.map_error_with_storage[
            NoneType, AtomError[E], publication_error[E]
        ](capture.plan.construction, None)
        if not changes:
            return mapped^.map_with_storage[NoneType, NoneType, _unit_report](
                capture.plan.construction, None
            )
        var next = _Notify[A, E, R](
            _Plan[A, E, R](
                capture.plan.atom.try_clone(),
                capture.plan.construction.try_clone(),
            ),
            changes.take(),
        )
        return mapped^.flat_map_with_storage[
            _Notify[A, E, R], NoneType, _after_stale[A, E, R]
        ](capture.plan.construction, next^)
    except error:
        return .construction_refused(capture.plan.construction, error^)


@fieldwise_init
struct _Notify[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var plan: _Plan[Self.A, Self.E, Self.R]
    var changes: AtomChanges

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()


def _after_stale[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Notify[A, E, R], var report: PublishReport, mut env: R) -> Effect[
    NoneType, AtomError[E], R
]:
    try:
        return _notify(capture.plan, capture.changes.try_clone())
    except error:
        return .construction_refused(capture.plan.construction, error^)


def _published[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Publication[A, E, R],
    var publication: Exit[PublishReport, AtomError[E]],
    mut env: R,
) -> Effect[NoneType, AtomError[E], R]:
    var decision: Optional[
        Outcome[Tuple[Bool, AtomChanges], AtomRegistryError]
    ] = None
    var pointer = capture.decision._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].result:
            decision = pointer[].result.take()
    var memory: PreparedMemory
    try:
        memory = capture.plan.construction.memory().try_clone()
    except error:
        return .construction_refused(capture.plan.construction, error^)
    if not publication.is_success():
        var primary = _unit_effect(
            capture.plan.construction, _rejected(capture.rejected)
        )
        var cleanup = _unit_effect(
            capture.plan.construction, _discard(publication^)
        )
        var result = ensuring[NoneType, AtomError[E], R, memory_error[E]](
            primary^, cleanup^, memory
        )
        if decision:
            try:
                var accepted, changes = decision.take().take()
                if accepted:
                    return ensuring[NoneType, AtomError[E], R, memory_error[E]](
                        result^, _notify(capture.plan, changes^), memory
                    )
            except error:
                var registry = _unit_effect(
                    capture.plan.construction,
                    Exit[NoneType, AtomError[E]].failure(
                        FailureReason[AtomError[E]].expected(
                            AtomError[E].registry(error^)
                        )
                    ),
                )
                return ensuring[NoneType, AtomError[E], R, memory_error[E]](
                    result^, registry^, memory
                )
        return result^
    if not decision:
        return _unit_effect(
            capture.plan.construction,
            Exit[NoneType, AtomError[E]].failure(
                FailureReason[AtomError[E]].expected(
                    AtomError[E].input_consumed()
                )
            ),
        )
    var accepted: Bool
    var changes: AtomChanges
    try:
        accepted, changes = decision.take().take()
    except error:
        var primary = _unit_effect(
            capture.plan.construction, _rejected(capture.rejected)
        )
        var registry = _unit_effect(
            capture.plan.construction,
            Exit[NoneType, AtomError[E]].failure(
                FailureReason[AtomError[E]].expected(
                    AtomError[E].registry(error^)
                )
            ),
        )
        var result = ensuring[NoneType, AtomError[E], R, memory_error[E]](
            primary^, registry^, memory
        )
        var stale = _settle_stale(capture, None, env)
        return ensuring[NoneType, AtomError[E], R, memory_error[E]](
            result^, stale^, memory
        )
    if accepted:
        return _notify(capture.plan, changes^)
    var primary = _unit_effect(
        capture.plan.construction, _rejected(capture.rejected)
    )
    if not capture.plan.atom._registry.owns_evaluation(
        capture.plan.atom._id, capture.generation
    ):
        return primary^
    var stale = _settle_stale(capture, Optional(changes^), env)
    return ensuring[NoneType, AtomError[E], R, memory_error[E]](
        primary^, stale^, memory
    )


def _publish[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Plan[A, E, R], var prepared: _Prepared[A, E, R], mut env: R
) -> Effect[NoneType, AtomError[E], R]:
    if prepared.isa[_Stale[E]]():
        var stale = prepared^.unwrap[_Stale[E]]()
        return _unit_effect(capture.construction, stale^.into_outcome())
    var ready = prepared^.unwrap[_Publish[A, E, R]]()
    var publication, status, predicate = ready^.into_parts()
    try:
        var memory = EffectConstruction[PubSubError, R](
            capture.construction.memory().try_clone(), publication_memory
        )
        var source = capture.atom._status.set_with_guard[
            _Guard[A, E, R], _guard[A, E, R], R
        ](status^, predicate^, memory)
        var mapped = source^.map_error_with_storage[
            NoneType, AtomError[E], publication_error[E]
        ](capture.construction, None)
        var materialized = mapped^.fold_exit_with_storage[
            NoneType,
            Exit[PublishReport, AtomError[E]],
            AtomError[E],
            _materialize_publication[E],
        ](capture.construction, None)
        return materialized^.flat_map_with_storage[
            _Publication[A, E, R], NoneType, _published[A, E, R]
        ](capture.construction, publication^)
    except error:
        return .construction_refused(capture.construction, error^)


def _commit_permit[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Commit[A, E, R], var permit: PreparedSemaphorePermit, mut env: R
) -> Effect[NoneType, AtomError[E], R]:
    ref construction = capture.evaluation.plan.construction
    try:
        var memory = construction.memory().try_clone()
        var held = (
            memory.reserve[_Permit]()
            .initialize(_Permit(BlockingSpinLock(), Optional(permit^)))
            .share()
        )
        var call = _Commit[A, E, R](
            _Evaluation[A, E, R](
                _Plan[A, E, R](
                    capture.evaluation.plan.atom.try_clone(),
                    construction.try_clone(),
                ),
                capture.evaluation.generation,
                None,
                capture.evaluation.tracking.try_clone(),
            ),
            capture.pending.try_clone(),
        )
        var first = Effect[
            _Prepared[A, E, R], AtomError[E], R
        ]._leaf_with_storage[_Commit[A, E, R], _prepare[A, E, R]](
            construction, call^
        )
        var body = first^.flat_map_with_storage[
            _Plan[A, E, R], NoneType, _publish[A, E, R]
        ](
            construction,
            _Plan[A, E, R](
                capture.evaluation.plan.atom.try_clone(),
                construction.try_clone(),
            ),
        )
        var protected = body^.uninterruptible_with_storage(construction)
        var cleanup = Effect[NoneType, AtomError[E], R]._leaf_with_storage[
            SharedSlot[_Permit], _release[E, R]
        ](construction, held^)
        return ensuring[NoneType, AtomError[E], R, memory_error[E]](
            protected^, cleanup^, memory
        )
    except error:
        return .construction_refused(construction, error^)


def refresh_atom[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](atom: Atom[A, E, R], mut construction: PreparedMemory) -> Effect[
    NoneType, AtomError[E], R
]:
    try:
        var selected = atom.construction(construction)
        var memory = selected.memory().try_clone()
        var admitted = _acquire(atom, selected, memory)
        var begin = admitted^.flat_map_with_storage[
            _Plan[A, E, R], _Start[A], _begin_permit[A, E, R]
        ](selected, _Plan[A, E, R](atom.try_clone(), selected.try_clone()))
        return begin^.flat_map_with_storage[
            _Plan[A, E, R], NoneType, _evaluate[A, E, R]
        ](selected, _Plan[A, E, R](atom.try_clone(), selected.try_clone()))
    except error:
        return .refused(error^, memory_error[E])


def _acquire[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    atom: Atom[A, E, R],
    selected: EffectConstruction[AtomError[E], R],
    mut memory: PreparedMemory,
) -> Effect[PreparedSemaphorePermit, AtomError[E], R]:
    var weight: PositiveWeight
    try:
        weight = PositiveWeight(1)
    except error:
        return .from_result_once_with_storage(
            selected,
            Outcome[PreparedSemaphorePermit, AtomError[E]].failure(
                AtomError[E].admission(error)
            ),
        )
    var gate = atom._commit.acquire[R](weight, memory)
    return gate^.map_error_with_storage[
        NoneType, AtomError[E], admission_error[E]
    ](selected, None)


@fieldwise_init
struct _Dispose[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var plan: _Plan[Self.A, Self.E, Self.R]
    var mode: PubSubShutdown

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Atom[Self.A, Self.E, Self.R]]()


def _registry_map[
    E: Movable & Deinitable
](capture: NoneType, var error: AtomRegistryError) -> AtomError[E]:
    return .registry(error^)


def _removed[
    E: Movable & Deinitable
](capture: NoneType, value: Bool) -> NoneType:
    return None


def _remove[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](plan: _Plan[A, E, R], var unit: NoneType, mut env: R) -> Effect[
    NoneType, AtomError[E], R
]:
    try:
        var source = plan.atom._registry.remove_owned[R](
            plan.atom._id.try_clone(), Optional(plan.atom._owner)
        )
        var mapped = source^.map_error_with_storage[
            NoneType, AtomError[E], _registry_map[E]
        ](plan.construction, None)
        return mapped^.map_with_storage[NoneType, NoneType, _removed[E]](
            plan.construction, None
        )
    except error:
        return .construction_refused(plan.construction, error^)


def _dispose_permit[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    capture: _Dispose[A, E, R], var permit: PreparedSemaphorePermit, mut env: R
) -> Effect[NoneType, AtomError[E], R]:
    ref construction = capture.plan.construction
    try:
        var memory = construction.memory().try_clone()
        var held = construction.capture(
            _Permit(BlockingSpinLock(), Optional(permit^))
        )
        var publication = EffectConstruction[PubSubError, R](
            memory.try_clone(), publication_memory
        )
        var shutdown = capture.plan.atom._status.shutdown(
            capture.mode, publication
        )
        var mapped = shutdown^.map_error_with_storage[
            NoneType, AtomError[E], publication_error[E]
        ](construction, None)
        var release = mapped^.flat_map_with_storage[
            _Plan[A, E, R], NoneType, _remove[A, E, R]
        ](
            construction,
            _Plan[A, E, R](
                capture.plan.atom.try_clone(), construction.try_clone()
            ),
        )
        var protected = release^.uninterruptible_with_storage(construction)
        var cleanup = Effect[NoneType, AtomError[E], R]._leaf_with_storage[
            SharedSlot[_Permit], _release[E, R]
        ](construction, held^)
        return ensuring[NoneType, AtomError[E], R, memory_error[E]](
            protected^, cleanup^, memory
        )
    except error:
        return .construction_refused(construction, error^)


def dispose_atom[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    atom: Atom[A, E, R], mode: PubSubShutdown, mut construction: PreparedMemory
) -> Effect[NoneType, AtomError[E], R]:
    try:
        var selected = atom.construction(construction)
        var memory = selected.memory().try_clone()
        var admitted = _acquire(atom, selected, memory)
        return admitted^.flat_map_with_storage[
            _Dispose[A, E, R], NoneType, _dispose_permit[A, E, R]
        ](
            selected,
            _Dispose[A, E, R](
                _Plan[A, E, R](atom.try_clone(), selected.try_clone()), mode
            ),
        )
    except error:
        return .refused(error^, memory_error[E])


def _unit_report(capture: NoneType, var report: PublishReport) -> NoneType:
    return None
