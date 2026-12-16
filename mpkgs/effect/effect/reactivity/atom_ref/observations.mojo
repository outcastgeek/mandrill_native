"""First-read observations and a once-only preadmitted publication snapshot."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..registry.identity import AtomId
from ..registry.runtime import AtomRegistry
from ..registry.collections import insert_reserved
from ...memory.buffer import PreparedValues
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


def _reserve_geometric[
    T: Movable & Deinitable
](
    mut values: PreparedValues[T], memory: PreparedMemory, required: Int
) raises MemoryError:
    if required < 0:
        raise MemoryError(MemoryError.InvalidRange)
    var cap = values.capacity()
    if required <= cap:
        return
    var doubled = cap * 2 if cap <= Int.max // 2 else required
    var target = max(required, doubled)
    if target > required:
        try:
            values.reserve_capacity(memory, target)
            return
        except:
            pass
    values.reserve_capacity(memory, required)


@fieldwise_init
struct AtomObservation(Movable):
    var id: AtomId
    var version: UInt64


@fieldwise_init
struct AtomObservations(Movable, Sized):
    var _registry: AtomRegistry
    var _values: PreparedValues[AtomObservation]

    def as_span(self) -> Span[mut=False, AtomObservation, origin_of(self)]:
        var values = self._values.as_span()
        return Span(
            unsafe_ptr=Pointer[AtomObservation, origin_of(self)](
                unsafe_from_address=Int(values.unsafe_ptr())
            ),
            length=len(values),
        )

    def items(self) -> Span[mut=False, AtomObservation, origin_of(self)]:
        return self.as_span()

    def __len__(self) -> Int:
        return len(self._values)


struct _ReadState(Movable):
    var gate: BlockingSpinLock
    var registry: AtomRegistry
    var dependencies: PreparedValues[AtomObservation]
    var snapshot: Optional[AtomObservations]
    var controls: PreparedMemory
    var bounded: Bool

    def __init__(
        out self,
        var registry: AtomRegistry,
        var dependencies: PreparedValues[AtomObservation],
        var snapshot: AtomObservations,
        var controls: PreparedMemory,
        bounded: Bool,
    ):
        self.gate = BlockingSpinLock()
        self.registry = registry^
        self.dependencies = dependencies^
        self.snapshot = snapshot^
        self.controls = controls^
        self.bounded = bounded


@fieldwise_init
struct AtomReadContext(Movable, UnsafeAuditedCapture):
    var _state: SharedSlot[_ReadState]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[_ReadState]]()

    @staticmethod
    def new(
        var registry: AtomRegistry, controls: PreparedMemory
    ) raises MemoryError -> Self:
        return Self._prepare(registry^, controls, 0, False)

    @staticmethod
    def new_with_memory(
        var registry: AtomRegistry, controls: PreparedMemory, dependencies: Int
    ) raises MemoryError -> Self:
        if dependencies < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        return Self._prepare(registry^, controls, dependencies, True)

    @staticmethod
    def _prepare(
        var registry: AtomRegistry,
        controls: PreparedMemory,
        count: Int,
        bounded: Bool,
    ) raises MemoryError -> Self:
        var owner = controls.reserve[_ReadState]()
        var retained = controls.try_clone()
        var snapshot_registry = registry.try_clone()
        var dependencies = PreparedValues[AtomObservation](controls, count)
        var snapshot = PreparedValues[AtomObservation](controls, count)
        return Self(
            owner
            ^.initialize(
                _ReadState(
                    registry^,
                    dependencies^,
                    AtomObservations(snapshot_registry^, snapshot^),
                    retained^,
                    bounded,
                )
            ).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def registry(ref self) -> ref[self] AtomRegistry:
        var registry = Pointer(to=self._state.value().registry)
        return Pointer[AtomRegistry, origin_of(self)](
            unsafe_from_address=Int(registry)
        )[]

    def remember(self, id: AtomId, version: UInt64) raises MemoryError:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var position = 0
            var recorded = state[].dependencies.as_span()
            for index in range(len(recorded)):
                ref observation = recorded[index]
                if observation.id.equals(id):
                    return
                if observation.id.less(id):
                    position += 1
            if not state[].bounded:
                var required = len(state[].dependencies) + 1
                _reserve_geometric(
                    state[].dependencies, state[].controls, required
                )
                if state[].snapshot:
                    _reserve_geometric(
                        state[].snapshot.value()._values,
                        state[].controls,
                        required,
                    )
            if len(state[].dependencies) == state[].dependencies.capacity():
                raise MemoryError(MemoryError.NoSlot)
            if (
                state[].snapshot
                and len(state[].snapshot.value()._values)
                == state[].snapshot.value()._values.capacity()
            ):
                raise MemoryError(MemoryError.NoSlot)
            # Retain both identities before recording the first version. Both
            # initialized-prefix moves below have prechecked admitted capacity.
            var first = id.try_clone()
            var published: Optional[AtomId] = None
            if state[].snapshot:
                published = id.try_clone()
            if published:
                insert_reserved(
                    state[].snapshot.value()._values,
                    position,
                    AtomObservation(published.take(), version),
                )
            insert_reserved(
                state[].dependencies, position, AtomObservation(first^, version)
            )

    def read[
        A: Movable & Deinitable, R: HasMemory & Deinitable
    ](self, source: AtomRef[A], mut construction: PreparedMemory) -> Effect[
        PayloadView[A], AtomRefError, R
    ]:
        return read_source[A, R](self, source, construction)

    def read_derived[
        A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
    ](self, source: Atom[A, E, R], mut construction: PreparedMemory) -> Effect[
        SharedValue[A], AtomDependencyError[E], R
    ]:
        return _read_derived[A, E, R](self, source, construction)

    def collected(self) raises MemoryError -> AtomObservations:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if not state[].snapshot:
                raise MemoryError(MemoryError.NoSlot)
            return state[].snapshot.take()


from .runtime import AtomRef
from .errors import AtomRefError, AtomDependencyError
from ..atom.runtime import Atom
from ...concurrent.pub_sub import PayloadView
from ...cache.shared import SharedValue
from ...core.computation import Effect, HasMemory
from .reads import read_source, read_derived as _read_derived
