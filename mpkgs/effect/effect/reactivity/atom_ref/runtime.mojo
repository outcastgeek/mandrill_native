"""Registry-owned mutable sources with immutable snapshots and paired revisions."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..registry.identity import AtomId, AtomKind
from ..registry.runtime import AtomRegistry
from ..registry.error import AtomRegistryError
from ...concurrent.subscription_ref import SubscriptionRef
from ...concurrent.pub_sub import (
    PayloadView,
    PubSubError,
    PubSubOverflow,
    PubSubShutdown,
    PublishReport,
)
from ...concurrent.semaphore import Semaphore, PositiveWeight, SemaphoreError
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...scope.execution import PreparedScopedExecution
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from .errors import AtomRefError
from .memory import AtomRefMemory


struct _Revision(Movable):
    var gate: BlockingSpinLock
    var value: UInt64

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.value = 1


def pubsub_memory(error: MemoryError) -> PubSubError:
    return PubSubError(PubSubError.memory_refused, error.copy())


def memory_error(error: MemoryError) -> AtomRefError:
    return AtomRefError.memory(error)


def publication_error(
    capture: NoneType, var error: PubSubError
) -> AtomRefError:
    return AtomRefError.publication(error^)


def admission_error(
    capture: NoneType, var error: SemaphoreError
) -> AtomRefError:
    return AtomRefError.admission(error^)


def registry_error(
    capture: NoneType, var error: AtomRegistryError
) -> AtomRefError:
    return AtomRefError.registry(error^)


def _read_revision[
    R: HasMemory
](owner: SharedSlot[_Revision], mut env: R) -> Outcome[UInt64, AtomRefError]:
    var pointer = owner._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        return .success(pointer[].value)


@fieldwise_init
struct AtomRef[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _id: AtomId
    var _registry: AtomRegistry
    var _owner: UInt64
    var _value: SubscriptionRef[Self.A]
    var _revision: SharedSlot[_Revision]
    var _recipes: PreparedMemory
    var _allocator: PreparedMemory
    var _execution: Optional[PreparedScopedExecution[AtomRefError]]
    var _mutation: Semaphore

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[AtomRegistry]()
        require_owned_capture[SubscriptionRef[Self.A]]()
        require_owned_capture[SharedSlot[_Revision]]()
        require_owned_capture[Semaphore]()

    @staticmethod
    def new(
        var registry: AtomRegistry,
        var id: AtomId,
        var initial: Self.A,
        capacity: Int,
        overflow: PubSubOverflow,
        controls: PreparedMemory,
    ) raises AtomRefError -> Self:
        var recipes: PreparedMemory
        var allocator: PreparedMemory
        var revision: SharedSlot[_Revision]
        try:
            recipes = controls.try_clone()
            allocator = controls.try_clone()
        except error:
            raise AtomRefError.memory(error)
        var value: SubscriptionRef[Self.A]
        try:
            value = SubscriptionRef[Self.A].new(
                initial^, capacity, overflow, controls
            )
        except error:
            raise AtomRefError.publication(error^)
        try:
            revision = (
                allocator.reserve[_Revision]().initialize(_Revision()).share()
            )
        except error:
            raise AtomRefError.memory(error)
        var mutation: Semaphore
        try:
            mutation = Semaphore.full(controls, PositiveWeight(1))
        except error:
            raise AtomRefError.admission(error^)
        var owner: UInt64
        try:
            owner = registry.register_owned(id, AtomKind.source())
        except error:
            raise AtomRefError.registry(error^)
        return Self(
            id^,
            registry^,
            owner,
            value^,
            revision^,
            recipes^,
            allocator^,
            None,
            mutation^,
        )

    @staticmethod
    def new_with_memory(
        var registry: AtomRegistry,
        var id: AtomId,
        var initial: Self.A,
        storage: AtomRefMemory[Self.A],
    ) raises AtomRefError -> Self:
        var recipes: PreparedMemory
        var allocator: PreparedMemory
        var execution: PreparedScopedExecution[AtomRefError]
        var revision: SharedSlot[_Revision]
        try:
            recipes = storage.recipes.try_clone()
            execution = storage.execution.try_clone()
            allocator = storage.allocator.try_clone()
        except error:
            raise AtomRefError.memory(error)
        var value: SubscriptionRef[Self.A]
        try:
            value = SubscriptionRef[Self.A].new_with_memory(
                initial^, storage.values
            )
        except error:
            raise AtomRefError.publication(error^)
        try:
            revision = (
                allocator.reserve[_Revision]().initialize(_Revision()).share()
            )
        except error:
            raise AtomRefError.memory(error)
        var mutation: Semaphore
        try:
            mutation = Semaphore.new_with_memory(1, storage.mutation)
        except error:
            raise AtomRefError.admission(error^)
        var owner: UInt64
        try:
            owner = registry.register_owned(id, AtomKind.source())
        except error:
            raise AtomRefError.registry(error^)
        return Self(
            id^,
            registry^,
            owner,
            value^,
            revision^,
            recipes^,
            allocator^,
            execution^,
            mutation^,
        )

    def try_clone(self) raises MemoryError -> Self:
        var execution: Optional[PreparedScopedExecution[AtomRefError]] = None
        if self._execution:
            execution = self._execution.value().try_clone()
        return Self(
            self._id.try_clone(),
            self._registry.try_clone(),
            self._owner,
            self._value.try_clone(),
            self._revision.try_clone(),
            self._recipes.try_clone(),
            self._allocator.try_clone(),
            execution^,
            self._mutation.try_clone(),
        )

    def id(ref self) -> ref[self] AtomId:
        return self._id

    def registry(ref self) -> ref[self] AtomRegistry:
        return self._registry

    def mutation(ref self) -> ref[self] Semaphore:
        return self._mutation

    def _revision_now(self) -> UInt64:
        var pointer = self._revision._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            return pointer[].value

    def _recipes_for(
        self, construction: PreparedMemory
    ) raises MemoryError -> PreparedMemory:
        if self._execution:
            return self._recipes.try_clone()
        return construction.try_clone()

    def read[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        PayloadView[Self.A], AtomRefError, R
    ]:
        try:
            var memory = self._recipes_for(construction)
            var selected = EffectConstruction[PubSubError, R](
                memory.try_clone(), pubsub_memory
            )
            var source = self._value.read[R](selected)
            return source^.map_error_with[
                NoneType, AtomRefError, publication_error, memory_error
            ](None, memory)
        except error:
            return .refused(error^, memory_error)

    def _read_held[
        R: HasMemory
    ](self, construction: EffectConstruction[AtomRefError, R]) -> Effect[
        PayloadView[Self.A], AtomRefError, R
    ]:
        try:
            var memory = construction.memory().try_clone()
            return self.read[R](memory)
        except error:
            return .construction_refused(construction, error^)

    def revision[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        UInt64, AtomRefError, R
    ]:
        try:
            var memory = self._recipes_for(construction)
            return Effect[UInt64, AtomRefError, R].leaf[
                SharedSlot[_Revision], _read_revision[R], memory_error
            ](self._revision.try_clone(), memory)
        except error:
            return .refused(error^, memory_error)

    def set[
        R: HasMemory & Deinitable
    ](self, var next: Self.A, mut construction: PreparedMemory) -> Effect[
        PublishReport, AtomRefError, R
    ]:
        try:
            var memory = self._recipes_for(construction)
            return set_source[Self.A, R](self, next^, memory)
        except error:
            return .refused(error^, memory_error)

    def _set_revision_held[
        R: HasMemory
    ](
        self,
        var next: Self.A,
        revision: UInt64,
        construction: EffectConstruction[AtomRefError, R],
    ) -> Effect[PublishReport, AtomRefError, R]:
        try:
            var memory = construction.memory().try_clone()
            return set_revision_held[Self.A, R](self, next^, revision, memory)
        except error:
            return .construction_refused(construction, error^)

    def dispose[
        R: HasMemory & Deinitable
    ](self, mode: PubSubShutdown, mut construction: PreparedMemory) -> Effect[
        NoneType, AtomRefError, R
    ]:
        try:
            var memory = self._recipes_for(construction)
            return dispose_source[Self.A, R](self, mode, memory)
        except error:
            return .refused(error^, memory_error)

    def stream[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PubSubError, R],
        cleanup: PreparedCleanupConfig[PubSubError],
    ) -> Stream[PayloadView[Self.A], PubSubError, R]:
        return self._value.stream[R](construction, cleanup)

    def as_source[
        R: HasMemory
    ](
        self, construction: EffectConstruction[AtomRefError, R]
    ) raises MemoryError -> AtomRefSource[Self.A, R]:
        return AtomRefSource[Self.A, R].new(
            self.try_clone(), construction.try_clone()
        )


from .mutation import set_source, set_revision_held, dispose_source

from .source import AtomRefSource
from ...stream.cold import Stream
from ...memory.cleanup import PreparedCleanupConfig
