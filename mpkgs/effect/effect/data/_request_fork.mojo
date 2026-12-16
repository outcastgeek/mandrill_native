"""Prepared request fork reusing the existing stock queued MAX child consumer."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import HasMemory, Effect
from ..core.outcome import FailureReason, Outcome, CleanupRecord
from ..memory.admission import TaskAdmissionError
from ..memory.layout import MemoryLayout
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError, PoolLease
from ..runtime.poll import RunContext, _CancellationLink
from ..runtime.cancellation import (
    PreparedCancellationBank,
    _State as _CancellationState,
    _ChildLink,
)
from ..runtime.max_cpu import (
    HasMAXTaskProvider,
    MAXCPUProvider,
    _MAXStartStorage,
    _prepare_effect_start_checked,
    _EffectForkResult,
    _EffectForkJob,
)
from ..runtime.parallel import _Batch
from ..scope.owner import (
    ScopeOwner,
    OwnedFiber,
    _ResourceCell,
    _Child,
    _OwnedCompletion,
    _Finalizer,
    _Registration,
)
from ..concurrent.deferred import _State as _DeferredState
from ..pool.native import _QueuedChild, PreparedNativePoolTask
from ._request_loader import _LoaderEnvironment, _request_context


struct _RequestServices[width: Int](
    HasMAXTaskProvider, HasMemory, UnsafeAuditedCapture
):
    comptime task_width = Self.width
    var frames: PreparedMemory
    var provider: MAXCPUProvider[Self.width]
    var cancellation_storage: Optional[PoolLease[PreparedCancellationBank]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[MAXCPUProvider[Self.width]]()
        require_owned_capture[PoolLease[PreparedCancellationBank]]()

    def __init__(
        out self,
        var frames: PreparedMemory,
        var provider: MAXCPUProvider[Self.width],
        var cancellation_storage: Optional[
            PoolLease[PreparedCancellationBank]
        ] = None,
    ):
        self.frames = frames^
        self.provider = provider^
        self.cancellation_storage = cancellation_storage^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def task_provider(ref self) -> ref[self] MAXCPUProvider[Self.width]:
        return self.provider


def _loader_environment[
    width: Int
](services: _RequestServices[width]) raises MemoryError -> _LoaderEnvironment:
    return _LoaderEnvironment(services.frames.try_clone())


comptime _RequestForkOperation[
    E: Movable & Deinitable, width: Int
] = _QueuedChild[
    NoneType,
    E,
    _RequestServices[width],
    _LoaderEnvironment,
    _loader_environment[width],
]


def _request_fork_cells() -> Int:
    """Maximum selected controls, excluding request recipe and group storage."""
    # Scope Deferred/receipt/finalizer/registration/cleanup/resource6;
    # provider3; driver link1; queued state1; result/jobs2; services1;
    # fallback linked cancellation state/one-child span2.
    return 6 + 3 + 1 + 1 + 2 + 1 + 2


def _request_fork_layout[E: Movable & Deinitable, width: Int]() -> MemoryLayout:
    """Maximum compiler layout of the existing queued native child's cells."""
    comptime Op = _RequestForkOperation[E, width]
    var layout = MemoryLayout.of[Op.State]().maximum(
        MemoryLayout.of[_RequestServices[width]]()
    )
    layout = layout.maximum(
        MemoryLayout.of[_EffectForkResult[NoneType, E, _LoaderEnvironment]]()
    )
    layout = layout.maximum(MemoryLayout.of[_Batch[Op.State.Raw.Job]]())
    layout = layout.maximum(MemoryLayout.of[_ResourceCell[_Child[Op]]]())
    layout = layout.maximum(MemoryLayout.of[_DeferredState[NoneType, E]]())
    layout = layout.maximum(MemoryLayout.of[_OwnedCompletion[NoneType, E]]())
    layout = layout.maximum(MemoryLayout.of[_Finalizer[_Child[Op], NoneType]]())
    layout = layout.maximum(MemoryLayout.of[_Registration[E]]())
    layout = layout.maximum(MemoryLayout.of[_CancellationLink]())
    layout = layout.maximum(MemoryLayout.of[_CancellationState]())
    layout = layout.maximum(MemoryLayout.of[_ChildLink]())
    layout = layout.maximum(
        MemoryLayout.of[
            Array[_EffectForkJob[NoneType, E, _LoaderEnvironment], 1]
        ]()
    )
    return layout.maximum(MemoryLayout.of[CleanupRecord[E]]())


struct _PreparedRequestFork[E: Movable & Deinitable, width: Int](
    Movable, UnsafeAuditedCapture
):
    comptime Op = _RequestForkOperation[Self.E, Self.width]
    comptime Token = PreparedNativePoolTask[
        NoneType,
        Self.E,
        _RequestServices[Self.width],
        _LoaderEnvironment,
        _loader_environment[Self.width],
    ]
    var token: Self.Token

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Op]()

    def __init__(out self, var token: Self.Token):
        self.token = token^

    def on_completion[
        C: Movable & Deinitable,
        complete: def(
            C, var Outcome[NoneType, FailureReason[Self.E]]
        ) thin -> Outcome[NoneType, FailureReason[Self.E]],
    ](mut self, var owner: SharedSlot[C]):
        """Install the admitted handoff before committing native work."""
        self.token.on_completion[C, complete](owner^)

    def commit(
        deinit self, mut scope: ScopeOwner[Self.E]
    ) raises FailureReason[Self.E] -> OwnedFiber[Self.Op, Self.E]:
        var child = self.token.child.take()
        var state = self.token.state.take()
        var pointer = state._unsafe_mut_pointer()
        var pending = Optional(state^)

        def start(
            mut unused: RunContext,
        ) raises FailureReason[Self.E] {mut pending} -> Self.Op:
            return Self.Op(pending.take())

        var fiber = child^._unsafe_commit(scope, start)
        pointer[].committed.store(1)
        pointer[].activate_driver()
        return fiber^


def _prepare_request_fork[
    E: Movable & Deinitable, width: Int
](
    var recipe: Effect[NoneType, E, _LoaderEnvironment],
    memory: PreparedMemory,
    mut provider: MAXCPUProvider[width],
    mut scope: ScopeOwner[E],
    mut context: RunContext,
    var cancellation_storage: Optional[PoolLease[PreparedCancellationBank]],
) raises FailureReason[E] -> _PreparedRequestFork[E, width]:
    try:
        return _prepare_request_fork_checked[E, width](
            recipe^, memory, provider, scope, context, cancellation_storage^
        )
    except admission:
        raise admission^.into_reason()


def _prepare_request_fork_checked[
    E: Movable & Deinitable, width: Int
](
    var recipe: Effect[NoneType, E, _LoaderEnvironment],
    memory: PreparedMemory,
    mut provider: MAXCPUProvider[width],
    mut scope: ScopeOwner[E],
    mut context: RunContext,
    var cancellation_storage: Optional[PoolLease[PreparedCancellationBank]],
) raises TaskAdmissionError[E] -> _PreparedRequestFork[E, width]:
    comptime Op = _RequestForkOperation[E, width]
    var protected: RunContext
    try:
        # Fork independently from requester cancellation while preserving the
        # caller's distinct business and cleanup storage authorities.
        protected = _request_context(context)
        protected.mask_depth = 1
        if cancellation_storage:
            protected._root_cancellations = (
                cancellation_storage.value().value().try_clone()
            )
    except error:
        raise TaskAdmissionError[E].memory(error^)
    var child = scope._prepare_owned_child_checked[Op](memory, protected)
    var worker = Op.State.Raw.Worker(
        policy_storage=None, race=False, selected_width=None
    )
    var callbacks: Optional[_MAXStartStorage[Op.State.Raw.Job, E, width]]
    var driver_context: RunContext
    var services: SharedSlot[_RequestServices[width]]
    try:
        callbacks = worker._prepare_queued_start(provider, memory)
        driver_context = child.context._fork(memory)
        var service_slot = memory.reserve[_RequestServices[width]]()
        services = (
            service_slot
            ^.initialize(
                _RequestServices[width](
                    memory.try_clone(),
                    provider.try_clone(),
                    cancellation_storage^,
                )
            ).share()
        )
    except error:
        raise TaskAdmissionError[E].memory(error^)
    if worker._initial:
        var rejected_context = RunContext()
        var rejected = worker.poll(rejected_context)
        try:
            _ = rejected.take().take()
        except reason:
            raise TaskAdmissionError[E].native(reason^)
    var state: SharedSlot[Op.State]
    try:
        var prepared = _prepare_effect_start_checked[
            NoneType, _LoaderEnvironment, Op.State.Raw.P
        ](memory, child.context)
        state = (
            memory.reserve[Op.State]()
            .initialize(
                Op.State(
                    services^,
                    recipe^,
                    worker^,
                    callbacks^,
                    prepared^,
                    driver_context^,
                )
            )
            .share()
        )
    except error:
        raise TaskAdmissionError[E].memory(error^)
    state._unsafe_mut_pointer()[].prepare_driver()
    return _PreparedRequestFork[E, width](
        _PreparedRequestFork[E, width].Token(child^, state^)
    )
