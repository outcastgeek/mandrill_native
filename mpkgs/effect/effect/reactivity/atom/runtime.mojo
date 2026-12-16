"""Derived atoms retain typed evaluators and publish only checked generations."""
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome
from ...memory.storage import PreparedMemory, MemoryError, SharedErasedLease
from ...concurrent.subscription_ref import SubscriptionRef
from ...concurrent.pub_sub import (
    PayloadView,
    PubSubError,
    PubSubOverflow,
    PubSubShutdown,
)
from ...concurrent.semaphore import Semaphore, SemaphoreError, PositiveWeight
from ...scope.execution import PreparedScopedExecution
from ..async_result import AsyncResult
from ..registry.identity import AtomId, AtomKind
from ..registry.runtime import AtomRegistry
from ..atom_ref.context import AtomReadContext
from .errors import AtomError
from .memory import AtomMemory


def memory_error[E: Movable & Deinitable](error: MemoryError) -> AtomError[E]:
    return AtomError[E].memory(error)


def publication_error[
    E: Movable & Deinitable
](unused: NoneType, var error: PubSubError) -> AtomError[E]:
    return AtomError[E].publication(error)


def admission_error[
    E: Movable & Deinitable
](unused: NoneType, var error: SemaphoreError) -> AtomError[E]:
    return AtomError[E].admission(error)


def publication_memory(error: MemoryError) -> PubSubError:
    return PubSubError(PubSubError.memory_refused, error.copy())


struct _Evaluator[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var invoke: def(SharedErasedLease, var AtomReadContext) thin -> Effect[
        Self.A, Self.E, Self.R
    ]

    def __init__(
        out self,
        var owner: SharedErasedLease,
        invoke: def(SharedErasedLease, var AtomReadContext) thin -> Effect[
            Self.A, Self.E, Self.R
        ],
    ):
        self.owner = owner^
        self.invoke = invoke

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def capture[
        F: def(var AtomReadContext) -> Effect[Self.A, Self.E, Self.R]
    ](var evaluate: F, controls: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[F]()
        var owner = controls.reserve[F]().initialize(evaluate^).erase().share()
        return Self(owner^, Self.call_typed[F])

    @staticmethod
    def call_typed[
        F: def(var AtomReadContext) -> Effect[Self.A, Self.E, Self.R]
    ](owner: SharedErasedLease, var context: AtomReadContext) -> Effect[
        Self.A, Self.E, Self.R
    ]:
        # This dispatcher is installed only with an owner initialized as F.
        var function = owner._unsafe_data().unsafe_bitcast[F]()
        return function[](context^)

    def call(
        self, var context: AtomReadContext
    ) -> Effect[Self.A, Self.E, Self.R]:
        return self.invoke(self.owner, context^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)


struct Atom[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var _id: AtomId
    var _registry: AtomRegistry
    var _owner: UInt64
    var _status: SubscriptionRef[AsyncResult[Self.A, AtomError[Self.E]]]
    var _evaluate: _Evaluator[Self.A, Self.E, Self.R]
    var _context_memory: Optional[PreparedMemory]
    var _observations: UInt
    var _recipes: Optional[PreparedMemory]
    var _execution: Optional[PreparedScopedExecution[AtomError[Self.E]]]
    var _commit: Semaphore
    var _controls: PreparedMemory

    def __init__(
        out self,
        *,
        var unsafe_id: AtomId,
        var unsafe_registry: AtomRegistry,
        unsafe_owner: UInt64,
        var unsafe_status: SubscriptionRef[
            AsyncResult[Self.A, AtomError[Self.E]]
        ],
        var unsafe_evaluate: _Evaluator[Self.A, Self.E, Self.R],
        var unsafe_context_memory: Optional[PreparedMemory],
        observations: UInt,
        var unsafe_recipes: Optional[PreparedMemory],
        var unsafe_execution: Optional[
            PreparedScopedExecution[AtomError[Self.E]]
        ],
        var unsafe_commit: Semaphore,
        var unsafe_controls: PreparedMemory,
    ):
        self._id = unsafe_id^
        self._registry = unsafe_registry^
        self._owner = unsafe_owner
        self._status = unsafe_status^
        self._evaluate = unsafe_evaluate^
        self._context_memory = unsafe_context_memory^
        self._observations = observations
        self._recipes = unsafe_recipes^
        self._execution = unsafe_execution^
        self._commit = unsafe_commit^
        self._controls = unsafe_controls^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def new[
        F: def(var AtomReadContext) -> Effect[Self.A, Self.E, Self.R]
    ](
        var registry: AtomRegistry,
        var id: AtomId,
        capacity: Int,
        overflow: PubSubOverflow,
        var evaluate: F,
        controls: PreparedMemory,
    ) raises AtomError[Self.E] -> Self:
        var evaluator: _Evaluator[Self.A, Self.E, Self.R]
        var memory: PreparedMemory
        try:
            memory = controls.try_clone()
            evaluator = _Evaluator[Self.A, Self.E, Self.R].capture(
                evaluate^, controls
            )
        except error:
            raise AtomError[Self.E].memory(error)
        var status: SubscriptionRef[AsyncResult[Self.A, AtomError[Self.E]]]
        try:
            status = SubscriptionRef[
                AsyncResult[Self.A, AtomError[Self.E]]
            ].new(
                AsyncResult[Self.A, AtomError[Self.E]].initial(),
                capacity,
                overflow,
                controls,
            )
        except error:
            raise AtomError[Self.E].publication(error)
        var commit: Semaphore
        try:
            commit = Semaphore.full(controls, PositiveWeight(1))
        except error:
            raise AtomError[Self.E].admission(error)
        var owner: UInt64
        try:
            owner = registry.register_owned(id, AtomKind.derived())
        except error:
            raise AtomError[Self.E].registry(error^)
        return Self(
            unsafe_id=id^,
            unsafe_registry=registry^,
            unsafe_owner=owner,
            unsafe_status=status^,
            unsafe_evaluate=evaluator^,
            unsafe_context_memory=None,
            observations=0,
            unsafe_recipes=None,
            unsafe_execution=None,
            unsafe_commit=commit^,
            unsafe_controls=memory^,
        )

    @staticmethod
    def new_with_memory[
        F: def(var AtomReadContext) -> Effect[Self.A, Self.E, Self.R]
    ](
        var registry: AtomRegistry,
        var id: AtomId,
        var evaluate: F,
        storage: AtomMemory[Self.A, Self.E, Self.R],
    ) raises AtomError[Self.E] -> Self:
        var recipes: PreparedMemory
        var execution: PreparedScopedExecution[AtomError[Self.E]]
        var allocator: PreparedMemory
        var controls: PreparedMemory
        var evaluator: _Evaluator[Self.A, Self.E, Self.R]
        try:
            recipes = storage.recipes.try_clone()
            execution = storage.execution.try_clone()
            allocator = storage.allocator.try_clone()
            controls = storage.allocator.try_clone()
            evaluator = _Evaluator[Self.A, Self.E, Self.R].capture(
                evaluate^, storage.evaluators
            )
        except error:
            raise AtomError[Self.E].memory(error)
        var status: SubscriptionRef[AsyncResult[Self.A, AtomError[Self.E]]]
        try:
            status = SubscriptionRef[
                AsyncResult[Self.A, AtomError[Self.E]]
            ].new_with_memory(
                AsyncResult[Self.A, AtomError[Self.E]].initial(), storage.status
            )
        except error:
            raise AtomError[Self.E].publication(error)
        var commit: Semaphore
        try:
            commit = Semaphore.new_with_memory(1, storage.commit)
        except error:
            raise AtomError[Self.E].admission(error)
        try:
            if storage.observations > UInt(Int.max):
                raise MemoryError(MemoryError.ArithmeticOverflow)
            var preflight = AtomReadContext.new_with_memory(
                registry.try_clone(), allocator, Int(storage.observations)
            )
            _ = preflight^
        except error:
            raise AtomError[Self.E].memory(error)
        var owner: UInt64
        try:
            owner = registry.register_owned(id, AtomKind.derived())
        except error:
            raise AtomError[Self.E].registry(error^)
        return Self(
            unsafe_id=id^,
            unsafe_registry=registry^,
            unsafe_owner=owner,
            unsafe_status=status^,
            unsafe_evaluate=evaluator^,
            unsafe_context_memory=Optional(allocator^),
            observations=storage.observations,
            unsafe_recipes=Optional(recipes^),
            unsafe_execution=Optional(execution^),
            unsafe_commit=commit^,
            unsafe_controls=controls^,
        )

    def try_clone(self) raises MemoryError -> Self:
        var context: Optional[PreparedMemory] = None
        var recipes: Optional[PreparedMemory] = None
        var execution: Optional[
            PreparedScopedExecution[AtomError[Self.E]]
        ] = None
        if self._context_memory:
            context = self._context_memory.value().try_clone()
        if self._recipes:
            recipes = self._recipes.value().try_clone()
        if self._execution:
            execution = self._execution.value().try_clone()
        return Self(
            unsafe_id=self._id.try_clone(),
            unsafe_registry=self._registry.try_clone(),
            unsafe_owner=self._owner,
            unsafe_status=self._status.try_clone(),
            unsafe_evaluate=self._evaluate.try_clone(),
            unsafe_context_memory=context^,
            observations=self._observations,
            unsafe_recipes=recipes^,
            unsafe_execution=execution^,
            unsafe_commit=self._commit.try_clone(),
            unsafe_controls=self._controls.try_clone(),
        )

    def id(ref self) -> ref[self] AtomId:
        return self._id

    def registration_owner(self) -> UInt64:
        return self._owner

    def registry(ref self) -> ref[self] AtomRegistry:
        return self._registry

    def read_context(self) raises MemoryError -> AtomReadContext:
        var registry = self._registry.try_clone()
        if self._context_memory:
            if self._observations > UInt(Int.max):
                raise MemoryError(MemoryError.ArithmeticOverflow)
            return AtomReadContext.new_with_memory(
                registry^, self._context_memory.value(), Int(self._observations)
            )
        return AtomReadContext.new(registry^, self._controls)

    def construction(
        self, fallback: PreparedMemory
    ) raises MemoryError -> EffectConstruction[AtomError[Self.E], Self.R]:
        if self._recipes:
            return EffectConstruction[AtomError[Self.E], Self.R](
                self._recipes.value().try_clone(), memory_error[Self.E]
            )
        return EffectConstruction[AtomError[Self.E], Self.R](
            fallback.try_clone(), memory_error[Self.E]
        )

    def read(
        self, mut construction: PreparedMemory
    ) -> Effect[
        PayloadView[AsyncResult[Self.A, AtomError[Self.E]]],
        AtomError[Self.E],
        Self.R,
    ]:
        comptime Result = Effect[
            PayloadView[AsyncResult[Self.A, AtomError[Self.E]]],
            AtomError[Self.E],
            Self.R,
        ]
        try:
            var selected = self.construction(construction)
            var publication = EffectConstruction[PubSubError, Self.R](
                selected.memory().try_clone(), publication_memory
            )
            return self._status.read(publication).map_error_with_storage[
                NoneType, AtomError[Self.E], publication_error[Self.E]
            ](selected, None)
        except error:
            return Result.refused(error^, memory_error[Self.E])

    def refresh(
        self, mut construction: PreparedMemory
    ) -> Effect[NoneType, AtomError[Self.E], Self.R]:
        from .refresh import refresh_atom

        return refresh_atom(self, construction)

    def dispose(
        self, mode: PubSubShutdown, mut construction: PreparedMemory
    ) -> Effect[NoneType, AtomError[Self.E], Self.R]:
        from .refresh import dispose_atom

        return dispose_atom(self, mode, construction)

    def observe(
        self,
        scope: SharedScope[AtomError[Self.E]],
        mut construction: PreparedMemory,
    ) -> Effect[
        ObserverFiber[Self.E, Self.R], AtomError[Self.E], Self.R
    ] where conforms_to(
        Self.R, HasTaskEnvironment & HasMAXTaskProvider & Deinitable
    ):
        from .observation import observe

        return observe[Self.A, Self.E, Self.R](self, scope, construction)

    def stream(
        self,
        construction: EffectConstruction[PubSubError, Self.R],
        cleanup: PreparedCleanupConfig[PubSubError],
    ) -> Stream[
        PayloadView[AsyncResult[Self.A, AtomError[Self.E]]], PubSubError, Self.R
    ]:
        return self._status.stream[Self.R](construction, cleanup)

    def as_source(
        self, construction: EffectConstruction[AtomError[Self.E], Self.R]
    ) raises MemoryError -> AtomSource[Self.A, Self.E, Self.R]:
        return AtomSource[Self.A, Self.E, Self.R].new(
            self.try_clone(), construction.try_clone()
        )


from ...memory.cleanup import PreparedCleanupConfig
from ...stream.cold import Stream
from .source import AtomSource

from ...scope.shared import SharedScope
from ...runtime.shared_fork import HasTaskEnvironment
from ...runtime.max_cpu import HasMAXTaskProvider
from .observation import ObserverFiber
