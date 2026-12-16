"""Split MAX child admission and deferred native child interpretation.

The existing MAX job starts its owned AsyncRT child; factory callbacks execute
in that admitted child, outside parent traversal and bookkeeping gates.
"""
from std.atomic import Atomic
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, EffectConstruction, Exit, HasMemory
from ...core.outcome import FailureReason, Refusal
from ...memory.storage import (
    MemoryError,
    PreparedMemory,
    Reservation,
    SharedSlot,
)
from ...scope.owner import (
    ScopeOwner,
    OwnedFiber,
    _PreparedOwnedChild,
    _CellCheckout,
)
from ...scope.shared import SharedScope
from ..poll import RunContext
from ..parallel import TaskStatus
from ..max_cpu import (
    RawEffectFiberOperation,
    MAXCPUProvider,
    _MAXStartStorage,
    _EffectErrorDomain,
    _EffectStartStorage,
    _prepare_effect_start_checked,
    _complete_effect_start,
)
from .source import TraversalSource


struct _TraversalOrder(Movable):
    var gate: BlockingSpinLock
    var next: Atomic[Int64]
    var stopped: Atomic[Int64]

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.next = Atomic(Int64(0))
        self.stopped = Atomic(Int64(0))


struct _CompletionStamp(Movable):
    var ordinal: Atomic[Int64]
    var index: Int

    def __init__(out self):
        self.ordinal = Atomic(Int64(-1))
        self.index = -1


@fieldwise_init
struct _DeferredCall[S: TraversalSource](Movable, UnsafeAuditedCapture):
    var source: SharedSlot[Self.S]
    var ticket: Optional[Self.S.Ticket]
    var construction: EffectConstruction[Self.S.E, Self.S.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.Ticket]()
        require_owned_capture[EffectConstruction[Self.S.E, Self.S.R]]()


@fieldwise_init
struct _CompletionCapture(Movable, UnsafeAuditedCapture):
    var order: SharedSlot[_TraversalOrder]
    var stamp: SharedSlot[_CompletionStamp]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[_TraversalOrder]]()
        require_owned_capture[SharedSlot[_CompletionStamp]]()


def _make_on_worker[
    S: TraversalSource
](capture: SharedSlot[_DeferredCall[S]], mut env: S.R) -> Exit[
    Optional[Effect[S.A, S.E, S.R]], S.E
]:
    # This exclusive ticket belongs to one admitted worker. The source's own
    # reserve/make boundary controls its shared input synchronization.
    var state = capture._unsafe_mut_pointer()
    try:
        var made = (
            state[]
            .source.value()
            .make(state[].ticket.take(), state[].construction)
        )
        _ = capture
        return Exit[Optional[Effect[S.A, S.E, S.R]], S.E].success(made^)
    except error:
        return Exit[Optional[Effect[S.A, S.E, S.R]], S.E].failure(
            FailureReason[S.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def _optional_exit[
    A: Movable & Deinitable, E: Movable & Deinitable
](unused: NoneType, var source: Exit[A, E]) -> Exit[Optional[A], E]:
    try:
        return Exit[Optional[A], E].success(Optional(source^.take()))
    except reason:
        return Exit[Optional[A], E].failure(reason^)


def _absent[
    S: TraversalSource
](unused: NoneType, mut env: S.R) -> Exit[Optional[S.A], S.E]:
    return Exit[Optional[S.A], S.E].success(None)


def _adopt_on_worker[
    S: TraversalSource
](
    construction: EffectConstruction[S.E, S.R],
    var made: Optional[Effect[S.A, S.E, S.R]],
    mut env: S.R,
) -> Effect[Optional[S.A], S.E, S.R]:
    var memory: PreparedMemory
    try:
        memory = construction.memory().try_clone()
    except error:
        return Effect[Optional[S.A], S.E, S.R].refused(error^)
    if made:
        return made.take().fold_exit_with_unclassified[
            NoneType, Optional[S.A], _optional_exit[S.A, S.E]
        ](None, memory)
    return Effect[Optional[S.A], S.E, S.R].leaf_reason_unclassified[
        NoneType, _absent[S]
    ](None, memory)


def _stamp_exit[
    A: Movable & Deinitable, E: Movable & Deinitable
](capture: _CompletionCapture, var source: Exit[Optional[A], E]) -> Exit[
    Optional[A], E
]:
    var failed = source.visit(
        lambda (value: Optional[A]) -> Bool: not Bool(value),
        lambda (reason: FailureReason[E]) -> Bool: True,
    )
    with BlockingScopedLock(capture.order._unsafe_mut_pointer()[].gate):
        if failed:
            capture.order._unsafe_mut_pointer()[].stopped.store(1)
        var ordinal = capture.order._unsafe_mut_pointer()[].next.fetch_add(1)
        capture.stamp._unsafe_mut_pointer()[].ordinal.store(ordinal)
    return source^


@fieldwise_init
struct _CommitState[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    width: Int,
](Movable):
    comptime Op = RawEffectFiberOperation[Self.A, Self.E, Self.R, Self.width]
    var recipe: Optional[Effect[Self.A, Self.E, Self.R]]
    var environment: Optional[Self.R]
    var worker: Optional[Self.Op.Worker]
    var native: Optional[_MAXStartStorage[Self.Op.Job, Self.E, Self.width]]
    var prepared: Optional[
        _EffectStartStorage[Self.A, Self.R, _EffectErrorDomain[Self.E]]
    ]
    var provider: MAXCPUProvider[Self.width]
    var memory: PreparedMemory


@fieldwise_init
struct _CommitStart[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    width: Int,
    origin: MutOrigin,
](
    def(
        mut RunContext,
    ) raises FailureReason[E] -> RawEffectFiberOperation[A, E, R, width]
):
    var state: Pointer[
        _CommitState[Self.A, Self.E, Self.R, Self.width], Self.origin
    ]

    def __call__(
        self, mut child: RunContext
    ) raises FailureReason[Self.E] -> RawEffectFiberOperation[
        Self.A, Self.E, Self.R, Self.width
    ]:
        # Scope commit invokes this synchronously; the checked origin prevents
        # the stack-owned payload from escaping into the launched child.
        return _complete_effect_start[
            Self.A, Self.R, _EffectErrorDomain[Self.E], Self.width
        ](
            self.state[].recipe.take(),
            self.state[].environment.take(),
            self.state[].worker.take(),
            self.state[].native.take(),
            self.state[].provider,
            self.state[].memory,
            child,
            self.state[].prepared.take(),
        )


@fieldwise_init
struct _LaunchAdmission[
    S: TraversalSource,
    project: def(S.R) thin raises MemoryError -> S.R,
](Movable, UnsafeAuditedCapture):
    """Own all scope/native launch metadata before retaining child R or input.
    """

    comptime Domain = _EffectErrorDomain[Self.S.E]
    comptime Op = RawEffectFiberOperation[
        Optional[Self.S.A], Self.S.E, Self.S.R, Self.S.R.task_width
    ]
    comptime Fiber = OwnedFiber[Self.Op, Self.S.E]
    var _scope: ScopeOwner[Self.S.E]
    var _scoped: _PreparedOwnedChild[Self.Op, Self.S.E]
    var _worker: Self.Op.Worker
    var _native: Optional[
        _MAXStartStorage[Self.Op.Job, Self.S.E, Self.S.R.task_width]
    ]
    var _prepared: _EffectStartStorage[
        Optional[Self.S.A], Self.S.R, Self.Domain
    ]
    var _provider: MAXCPUProvider[Self.S.R.task_width]
    var _memory: PreparedMemory
    var _construction: EffectConstruction[Self.S.E, Self.S.R]
    var _deferred_construction: EffectConstruction[Self.S.E, Self.S.R]
    var _source: SharedSlot[Self.S]
    var _deferred: Reservation[_DeferredCall[Self.S]]
    var _completion: _CompletionCapture

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.S.A]()
        require_owned_capture[Self.S.E]()
        require_owned_capture[Self.S.R]()
        require_owned_capture[Self.S.Ticket]()
        require_owned_capture[Self.Op]()

    @staticmethod
    def prepare(
        mut env: Self.S.R,
        scope: SharedScope[Self.S.E],
        mut context: RunContext,
        construction: EffectConstruction[Self.S.E, Self.S.R],
        execution: PreparedMemory,
        source: SharedSlot[Self.S],
        order: SharedSlot[_TraversalOrder],
        stamp: SharedSlot[_CompletionStamp],
    ) raises FailureReason[Self.S.E] -> Self:
        var had_parent_link = Bool(context._published)
        try:
            return Self._prepare(
                env,
                scope,
                context,
                construction,
                execution,
                source,
                order,
                stamp,
            )
        except reason:
            if not had_parent_link:
                context._published = None
            raise reason^

    @staticmethod
    def _prepare(
        mut env: Self.S.R,
        scope: SharedScope[Self.S.E],
        mut context: RunContext,
        construction: EffectConstruction[Self.S.E, Self.S.R],
        execution: PreparedMemory,
        source: SharedSlot[Self.S],
        order: SharedSlot[_TraversalOrder],
        stamp: SharedSlot[_CompletionStamp],
    ) raises FailureReason[Self.S.E] -> Self:
        Self.audit_capture()
        var facade: ScopeOwner[Self.S.E]
        try:
            facade = scope._unsafe_owner_facade()
        except error:
            raise FailureReason[Self.S.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var scoped: _PreparedOwnedChild[Self.Op, Self.S.E]
        try:
            scoped = facade._prepare_owned_child_checked[Self.Op](
                execution, context
            )
        except error:
            raise error^.into_reason()
        var worker = Self.Op.Worker(
            policy_storage=None, race=False, selected_width=None
        )
        var native: Optional[
            _MAXStartStorage[Self.Op.Job, Self.S.E, Self.S.R.task_width]
        ]
        try:
            native = worker._prepare_queued_start(
                env.task_provider(), execution
            )
        except error:
            raise FailureReason[Self.S.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        if worker._initial:
            var rejected_context = RunContext()
            var rejected = worker.poll(rejected_context)
            _ = rejected.take().take()
        try:
            var prepared = _prepare_effect_start_checked[
                Optional[Self.S.A], Self.S.R, Self.Domain
            ](execution, scoped.context)
            return Self(
                facade^,
                scoped^,
                worker^,
                native^,
                prepared^,
                env.task_provider().try_clone(),
                execution.try_clone(),
                construction.try_clone(),
                construction.try_clone(),
                source.try_clone(),
                execution.reserve[_DeferredCall[Self.S]](),
                _CompletionCapture(order.try_clone(), stamp.try_clone()),
            )
        except error:
            raise FailureReason[Self.S.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )

    def try_claim(mut self) raises FailureReason[Self.S.E] -> Bool:
        if self._worker._try_claim_queued_lanes():
            return True
        if self._worker._initial:
            var context = RunContext()
            var rejected = self._worker.poll(context)
            _ = rejected.take().take()
        return False

    @staticmethod
    def receipt_failed(fiber: Self.Fiber) -> Bool:
        """Inspect a terminal observed receipt before registration retirement.

        Checkout moves typed child state outside its metadata gate. The prior
        terminal poll joined native work, so receipt fields are now stable.
        """
        var checked = _CellCheckout(Pointer(to=fiber._unsafe_cell))
        var failed = False
        if checked.value:
            ref child = checked.value.value()
            if child.observed:
                ref worker = child.operation._worker
                failed = (
                    worker._status != TaskStatus.success
                    or worker._synchronization_failed
                )
        _ = checked^
        return failed

    @staticmethod
    def retire(
        scope: SharedScope[Self.S.E], fiber: Self.Fiber
    ) raises MemoryError -> Bool:
        var facade = scope._unsafe_owner_facade()
        return facade._retire_owned_child(fiber)

    def start(
        deinit self, mut env: Self.S.R, var ticket: Self.S.Ticket, index: Int
    ) raises FailureReason[Self.S.E] -> Self.Fiber:
        var memory: PreparedMemory
        try:
            memory = self._construction.memory().try_clone()
        except error:
            raise FailureReason[Self.S.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        self._completion.stamp._unsafe_mut_pointer()[].index = index
        var call = (
            self._deferred
            ^.initialize(
                _DeferredCall[Self.S](
                    self._source^, ticket^, self._deferred_construction^
                )
            ).share()
        )
        var seed = Effect[
            Optional[Effect[Self.S.A, Self.S.E, Self.S.R]], Self.S.E, Self.S.R
        ].leaf_reason_unclassified[
            SharedSlot[_DeferredCall[Self.S]], _make_on_worker[Self.S]
        ](
            call^, memory
        )
        var chain = seed^.flat_map_with_unclassified[
            EffectConstruction[Self.S.E, Self.S.R],
            Optional[Self.S.A],
            _adopt_on_worker[Self.S],
        ](self._construction^, memory)
        var recipe = chain^.fold_exit_with_unclassified[
            _CompletionCapture,
            Optional[Self.S.A],
            _stamp_exit[Self.S.A, Self.S.E],
        ](self._completion^, memory)
        if case .some(error) = recipe.construction_error():
            raise FailureReason[Self.S.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var child_env: Self.S.R
        try:
            child_env = Self.project(env)
        except error:
            raise FailureReason[Self.S.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var state = _CommitState[
            Optional[Self.S.A], Self.S.E, Self.S.R, Self.S.R.task_width
        ](
            recipe^,
            child_env^,
            self._worker^,
            self._native^,
            self._prepared^,
            self._provider^,
            self._memory^,
        )
        var commit = _CommitStart[
            Optional[Self.S.A],
            Self.S.E,
            Self.S.R,
            Self.S.R.task_width,
            origin_of(state),
        ](Pointer(to=state))
        return self._scoped^._unsafe_commit(self._scope, commit)
