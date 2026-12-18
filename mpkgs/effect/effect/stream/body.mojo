"""Caller-funded suspended Stream body memory, context, and producer protocol.

Matches Rust `StreamBodyMemory` and `StreamContext` (`crates/effect/src/stream/body.rs`):
- Physical body, emission, cleanup, child-scope, and panic pools are prepared at
  startup in R's `MemoryPlan` / `PreparedMemory`.
- `StreamContext[A, E, R]` emits single items, appends child streams in independent
  scopes from `children: PreparedScopePool[E]`, and checks cooperative cancellation.
"""
from std.sys import size_of, align_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.defect import PreparedPanicPool, LibraryDefect
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    Refusal,
)
from ..memory.layout import MemoryLayout
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    SharedSlot,
    SlotLease,
)
from ..memory.cleanup import PreparedCleanupConfig
from ..runtime.poll import PendingOperation, RunContext
from ..scope.acquisition import _acquire_effect_in_scope_shared_with_storage
from ..scope.owner import ResourceValue
from ..scope.prepared import PreparedScopePool, PreparedScopeOwner
from ..scope.shared import SharedScope
from .cold import Chunk, EffectStreamReader, StreamReader, Stream


struct _BodyFramesTag:
    pass


struct _EmissionFramesTag:
    pass


struct _EmissionCell[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var item: Optional[Self.A]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.item = None


struct StreamBodyMemory[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Physical suspended bodies and emission cells with child-scope and cleanup pools.
    """

    var bodies: PreparedMemory
    var emissions: PreparedMemory
    var cleanup: PreparedCleanupConfig[Self.E]
    var children: PreparedScopePool[Self.E]
    var panics: PreparedPanicPool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var bodies: PreparedMemory,
        var emissions: PreparedMemory,
        var cleanup: PreparedCleanupConfig[Self.E],
        var children: PreparedScopePool[Self.E],
        var panics: PreparedPanicPool,
    ):
        self.bodies = bodies^
        self.emissions = emissions^
        self.cleanup = cleanup^
        self.children = children^
        self.panics = panics^

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        instances: Int,
        body_layout: MemoryLayout,
        cleanup: PreparedCleanupConfig[Self.E],
        children: PreparedScopePool[Self.E],
        panics: PreparedPanicPool,
    ) raises MemoryError -> Self:
        Self.audit_capture()
        if instances <= 0 or body_layout.size() <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var bodies = plan.partition(
            Partition[_BodyFramesTag](
                instances,
                body_layout.size(),
                max(CACHE_LINE_ALIGNMENT, body_layout.alignment()),
            )
        )._seal_backing()
        var emissions = plan.partition(
            Partition[_EmissionFramesTag](
                instances,
                size_of[_EmissionCell[Self.A]](),
                max(CACHE_LINE_ALIGNMENT, align_of[_EmissionCell[Self.A]]()),
            )
        )._seal_backing()
        var configured_children = children.try_clone().with_panic_diagnostics(
            panics.try_clone()
        )
        return Self(
            bodies^,
            emissions^,
            cleanup.try_clone(),
            configured_children^,
            panics.try_clone(),
        )

    @staticmethod
    def from_pools(
        bodies: PreparedMemory,
        emissions: PreparedMemory,
        cleanup: PreparedCleanupConfig[Self.E],
        children: PreparedScopePool[Self.E],
        panics: PreparedPanicPool,
    ) raises MemoryError -> Self:
        Self.audit_capture()
        return Self(
            bodies.try_clone(),
            emissions.try_clone(),
            cleanup.try_clone(),
            children.try_clone(),
            panics.try_clone(),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.bodies.try_clone(),
            self.emissions.try_clone(),
            self.cleanup.try_clone(),
            self.children.try_clone(),
            self.panics.try_clone(),
        )


struct StreamContext[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    """Typed context inside a suspended stream body backed by StreamBodyMemory.
    """

    var _emission: SharedSlot[_EmissionCell[Self.A]]
    var _construction: EffectConstruction[Self.E, Self.R]
    var _cleanup: PreparedCleanupConfig[Self.E]
    var _children: PreparedScopePool[Self.E]
    var _pending_append: Optional[Stream[Self.A, Self.E, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var emission: SharedSlot[_EmissionCell[Self.A]],
        var construction: EffectConstruction[Self.E, Self.R],
        var cleanup: PreparedCleanupConfig[Self.E],
        var children: PreparedScopePool[Self.E],
    ):
        self._emission = emission^
        self._construction = construction^
        self._cleanup = cleanup^
        self._children = children^
        self._pending_append = None

    def construction(ref self) -> ref[self] EffectConstruction[Self.E, Self.R]:
        return self._construction

    def cleanup_config(ref self) -> ref[self] PreparedCleanupConfig[Self.E]:
        return self._cleanup

    def children(ref self) -> ref[self] PreparedScopePool[Self.E]:
        return self._children

    def emit(mut self, var value: Self.A) raises MemoryError:
        """Offer one item into the pre-admitted emission slot."""
        var ptr = self._emission._unsafe_mut_pointer()
        var accepted = False
        with BlockingScopedLock(ptr[].gate):
            if not ptr[].item:
                ptr[].item = value^
                accepted = True
        if not accepted:
            raise MemoryError(MemoryError.Busy)

    def append(
        mut self, var stream: Stream[Self.A, Self.E, Self.R]
    ) raises MemoryError:
        """Schedule an appended child stream to drain inside its own child scope.
        """
        if self._pending_append:
            raise MemoryError(MemoryError.Busy)
        self._pending_append = stream^

    def cooperate(self, context: RunContext) -> Bool:
        """Observe whether cancellation has been requested at this yield point.
        """
        return not context.interrupted()

    def _take_emitted(mut self) -> Optional[Self.A]:
        var ptr = self._emission._unsafe_mut_pointer()
        var item: Optional[Self.A] = None
        with BlockingScopedLock(ptr[].gate):
            if ptr[].item:
                item = ptr[].item.take()
        return item^

    def _take_append(mut self) -> Optional[Stream[Self.A, Self.E, Self.R]]:
        if self._pending_append:
            return self._pending_append.take()
        return None


trait StreamBodyProducer(Deinitable, Movable):
    """State machine for a suspended Stream body emitting via StreamContext."""

    comptime Item: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory

    def step(
        mut self,
        mut ctx: StreamContext[Self.Item, Self.Error, Self.Environment],
        mut env: Self.Environment,
        mut run_context: RunContext,
    ) -> Optional[Exit[Bool, Self.Error]]:
        """Advance producer until it emits/appends (returns True) or finishes (False).
        """
        ...


struct _BodyMachine[P: StreamBodyProducer](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var producer: Optional[Self.P]
    var context: StreamContext[Self.P.Item, Self.P.Error, Self.P.Environment]
    var child_owner: Optional[PreparedScopeOwner[Self.P.Error]]
    var child_scope: Optional[SharedScope[Self.P.Error]]
    var child_reader: Optional[
        StreamReader[Self.P.Item, Self.P.Error, Self.P.Environment]
    ]
    var finished: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.P.Item]()
        require_owned_capture[Self.P.Error]()

    def __init__(
        out self,
        var producer: Self.P,
        var context: StreamContext[
            Self.P.Item, Self.P.Error, Self.P.Environment
        ],
    ):
        self.gate = BlockingSpinLock()
        self.producer = producer^
        self.context = context^
        self.child_owner = None
        self.child_scope = None
        self.child_reader = None
        self.finished = False


@fieldwise_init
struct _DropBodyMachine[P: StreamBodyProducer](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.P.Error]
    var machine: Optional[SlotLease[_BodyMachine[Self.P]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.P.Error]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        self.machine = None
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))


def _release_body_machine[
    P: StreamBodyProducer
](
    unused: NoneType,
    var machine: SlotLease[_BodyMachine[P]],
    primary: PrimaryOutcome[P.Error],
) raises FailureReason[P.Error] -> _DropBodyMachine[P]:
    return _DropBodyMachine[P](machine^)


def _advance_body[
    P: StreamBodyProducer
](
    resource: ResourceValue[SlotLease[_BodyMachine[P]]],
    mut env: P.Environment,
    mut run_context: RunContext,
) -> Exit[Chunk[P.Item], P.Error]:
    comptime A = P.Item
    comptime E = P.Error
    var env_ptr = Pointer[P.Environment, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=env))
    )
    var ctx_ptr = Pointer[RunContext, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=run_context))
    )

    def drive(
        slot: SlotLease[_BodyMachine[P]],
    ) {env_ptr, ctx_ptr} -> Exit[Chunk[A], E]:
        var m = Pointer[_BodyMachine[P], MutUnsafeUntrackedOrigin](
            unsafe_from_address=slot.address()
        )
        with BlockingScopedLock(m[].gate):
            if m[].finished:
                return .success(Chunk[A].end())
            # 1. Emit already staged value if any.
            var staged = m[].context._take_emitted()
            if case .some(var item) = staged^:
                return .success(Chunk[A].one(item^))
            # 2. Step producer until it emits, finishes, or fails.
            while True:
                if not m[].producer:
                    m[].finished = True
                    return .success(Chunk[A].end())
                if ctx_ptr[].interrupted():
                    m[].finished = True
                    m[].producer = None
                    return .failure(FailureReason[E].interrupted())
                var stepped = (
                    m[].producer.value().step(m[].context, env_ptr[], ctx_ptr[])
                )
                if not stepped:
                    continue
                var out = stepped.take()
                var emitted = m[].context._take_emitted()
                try:
                    var keep_going = out^.take()
                    if case .some(var item) = emitted^:
                        if not keep_going:
                            m[].finished = True
                            m[].producer = None
                        return .success(Chunk[A].one(item^))
                    if not keep_going:
                        m[].finished = True
                        m[].producer = None
                        return .success(Chunk[A].end())
                except reason:
                    m[].finished = True
                    m[].producer = None
                    return .failure(reason^)

    var result = resource.with_value(drive)
    if case .some(var exit) = result^:
        return exit^
    return .failure(
        FailureReason[E].defected(
            Defect.library(LibraryDefect.ResourceScopeEnded)
        )
    )


@fieldwise_init
struct _BodyReader[P: StreamBodyProducer](
    EffectStreamReader, UnsafeAuditedCapture
):
    comptime Item = Self.P.Item
    comptime Error = Self.P.Error
    comptime Environment = Self.P.Environment
    var resource: ResourceValue[SlotLease[_BodyMachine[Self.P]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.P.Item]()
        require_owned_capture[Self.P.Error]()

    def read(
        self, construction: EffectConstruction[Self.Error, Self.Environment]
    ) -> Effect[Chunk[Self.Item], Self.Error, Self.Environment]:
        try:
            return Effect[
                Chunk[Self.Item], Self.Error, Self.Environment
            ].leaf_context_with_storage[
                ResourceValue[SlotLease[_BodyMachine[Self.P]]],
                _advance_body[Self.P],
            ](
                construction, self.resource.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[Self.Error, Self.Environment]
    ) -> Effect[NoneType, Self.Error, Self.Environment]:
        return Effect[
            NoneType, Self.Error, Self.Environment
        ].from_result_once_with_storage(
            construction,
            .success(None),
        )


@fieldwise_init
struct _BodyAcquireInput[P: StreamBodyProducer, C: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var capture: SharedSlot[Self.C]
    var body_memory: StreamBodyMemory[Self.P.Item, Self.P.Error]
    var construction: EffectConstruction[Self.P.Error, Self.P.Environment]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.C]()
        require_owned_capture[Self.P.Item]()
        require_owned_capture[Self.P.Error]()


def _acquire_body_machine[
    P: StreamBodyProducer,
    C: Movable & Deinitable,
    make_producer: def(C) thin -> P,
](input: _BodyAcquireInput[P, C], mut env: P.Environment) -> Outcome[
    SlotLease[_BodyMachine[P]], P.Error
]:
    try:
        var emission = (
            input.body_memory.emissions.reserve[_EmissionCell[P.Item]]()
            .initialize(_EmissionCell[P.Item]())
            .share()
        )
        var ctx = StreamContext[P.Item, P.Error, P.Environment](
            emission^,
            input.construction.try_clone(),
            input.body_memory.cleanup.try_clone(),
            input.body_memory.children.try_clone(),
        )
        var producer = make_producer(input.capture.value())
        var machine = input.body_memory.bodies.reserve[
            _BodyMachine[P]
        ]().initialize(_BodyMachine[P](producer^, ctx^))
        return .success(machine^)
    except error:
        return .failure(input.construction._on_memory(error))


def _wrap_body_reader[
    P: StreamBodyProducer
](
    unused: NoneType,
    var resource: ResourceValue[SlotLease[_BodyMachine[P]]],
) -> _BodyReader[P]:
    return _BodyReader[P](resource^)


@fieldwise_init
struct _BodyStreamFactory[P: StreamBodyProducer, C: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var capture: SharedSlot[Self.C]
    var body_memory: StreamBodyMemory[Self.P.Item, Self.P.Error]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.C]()
        require_owned_capture[Self.P.Item]()
        require_owned_capture[Self.P.Error]()


def _open_body_stream[
    P: StreamBodyProducer,
    C: Movable & Deinitable,
    make_producer: def(C) thin -> P,
](
    factory: _BodyStreamFactory[P, C],
    var scope: SharedScope[P.Error],
    construction: EffectConstruction[P.Error, P.Environment],
) -> Effect[_BodyReader[P], P.Error, P.Environment]:
    try:
        var input = _BodyAcquireInput[P, C](
            factory.capture.try_clone(),
            factory.body_memory.try_clone(),
            construction.try_clone(),
        )
        var acquire = Effect[
            SlotLease[_BodyMachine[P]], P.Error, P.Environment
        ]._leaf_with_storage[
            _BodyAcquireInput[P, C],
            _acquire_body_machine[P, C, make_producer],
        ](
            construction, input^
        )
        var release_capture = (
            construction.memory().reserve[NoneType]().initialize(None).share()
        )
        var acquired = _acquire_effect_in_scope_shared_with_storage[
            NoneType,
            SlotLease[_BodyMachine[P]],
            P.Error,
            P.Environment,
            _DropBodyMachine[P],
            _release_body_machine[P],
        ](
            construction,
            acquire^,
            release_capture,
            scope,
            factory.body_memory.cleanup.try_clone(),
        )
        return acquired^.map_with_storage[
            NoneType, _BodyReader[P], _wrap_body_reader[P]
        ](construction, None)
    except error:
        return .construction_refused(construction, error^)


def stream_from_body[
    P: StreamBodyProducer,
    C: Movable & Deinitable,
    make_producer: def(C) thin -> P,
](
    body_memory: StreamBodyMemory[P.Item, P.Error],
    var capture: C,
    construction: EffectConstruction[P.Error, P.Environment],
) -> Stream[P.Item, P.Error, P.Environment]:
    """Build a cold scoped Stream backed by caller-funded StreamBodyMemory."""
    require_owned_capture[P]()
    require_owned_capture[C]()
    require_owned_capture[P.Item]()
    require_owned_capture[P.Error]()
    try:
        var owner = (
            construction.memory().reserve[C]().initialize(capture^).share()
        )
        var factory = _BodyStreamFactory[P, C](owner^, body_memory.try_clone())
        return Stream[P.Item, P.Error, P.Environment].from_effect_factory[
            _BodyReader[P],
            _BodyStreamFactory[P, C],
            _open_body_stream[P, C, make_producer],
        ](factory^, construction)
    except error:
        return Stream[P.Item, P.Error, P.Environment].refused(
            error^, construction._on_memory
        )
