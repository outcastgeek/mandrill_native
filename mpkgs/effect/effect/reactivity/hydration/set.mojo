"""Ordinary heterogeneous hydration sets with whole-batch routing preflight."""
from std.utils.lock import BlockingScopedLock
from .types import (
    HydrationError,
    HydrationConflictPolicy,
    HydrationImportOutcome,
)
from .schema import HydrationSchema
from .binding import (
    HydrationBinding,
    make_binding,
    clone_bindings,
    insert_binding,
)
from .environment import HydrationEnvironment, RecordBytes
from .loop import HydrationLoop, run_loop
from .operations import InputCell, memory_error
from .pages import HydrationRecordResult
from .routing import RouteBytes
from ..registry.identity import AtomId
from ..registry.runtime import AtomRegistry
from ..atom_ref.runtime import AtomRef
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome
from ...encoding.owned import EncodingBytes
from ...memory.buffer import PreparedValues
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...schema.context import ParseLimits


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


comptime Binding = HydrationBinding[EncodingBytes, HydrationError]


@fieldwise_init
struct _ExportAll(HydrationLoop):
    comptime Value = EncodingBytes
    comptime Error = HydrationError
    comptime Result = PreparedValues[EncodingBytes]
    var bindings: PreparedValues[Binding]
    var output: PreparedValues[EncodingBytes]
    var controls: PreparedMemory

    def remaining(self) -> Bool:
        return len(self.bindings) != 0

    def next(
        mut self,
    ) raises HydrationError -> Tuple[
        Effect[EncodingBytes, HydrationError, HydrationEnvironment],
        HydrationEnvironment,
    ]:
        var binding = self.bindings.pop_front()
        try:
            return (
                binding.value().export.try_clone_shared(),
                HydrationEnvironment(
                    self.controls.try_clone(), None, .only_if_newer()
                ),
            )
        except error:
            raise HydrationError.memory(error)

    def accept(mut self, var value: EncodingBytes) raises HydrationError:
        try:
            self.output.append(value^)
        except error:
            raise HydrationError.memory(error)

    def finish(deinit self) -> Self.Result:
        return self.output^


@fieldwise_init
struct _ExportRecipe(Movable):
    var bindings: PreparedValues[Binding]
    var controls: PreparedMemory


def _export_start[
    R: HasMemory
](capture: _ExportRecipe, mut env: R) -> Outcome[_ExportAll, HydrationError]:
    try:
        var bindings = clone_bindings(capture.bindings, env.memory())
        return .success(
            _ExportAll(
                bindings^,
                PreparedValues[EncodingBytes](
                    env.memory(), len(capture.bindings)
                ),
                env.memory().try_clone(),
            )
        )
    except error:
        return .failure(HydrationError.memory(error))


@fieldwise_init
struct _Selected(Movable):
    var binding: Binding
    var bytes: RecordBytes

    def into_parts(deinit self) -> Tuple[Binding, RecordBytes]:
        return self.binding^, self.bytes^


def record_outcome(
    atom: AtomId,
    var outcome: Outcome[HydrationImportOutcome, HydrationError],
    mut env: HydrationEnvironment,
) -> Effect[HydrationRecordResult, HydrationError, HydrationEnvironment]:
    var selected: EffectConstruction[HydrationError, HydrationEnvironment]
    try:
        selected = EffectConstruction[
            HydrationError, HydrationEnvironment
        ].from_environment(env, memory_error[HydrationError])
    except error:
        return .refused(error^, memory_error[HydrationError])
    try:
        return .from_result_once_with_storage(
            selected,
            .success(HydrationRecordResult(atom.try_clone(), outcome^)),
        )
    except error:
        return .construction_refused(selected, error^)


@fieldwise_init
struct _ImportAll(HydrationLoop):
    comptime Value = HydrationRecordResult
    comptime Error = HydrationError
    comptime Result = PreparedValues[HydrationRecordResult]
    var selected: PreparedValues[_Selected]
    var output: PreparedValues[HydrationRecordResult]
    var controls: PreparedMemory
    var policy: HydrationConflictPolicy

    def remaining(self) -> Bool:
        return len(self.selected) != 0

    def next(
        mut self,
    ) raises HydrationError -> Tuple[
        Effect[Self.Value, HydrationError, HydrationEnvironment],
        HydrationEnvironment,
    ]:
        var selected = self.selected.pop_front()
        var binding, bytes = selected.take().into_parts()
        try:
            var input = (
                self.controls.reserve[InputCell[RecordBytes]]()
                .initialize(InputCell[RecordBytes](bytes^))
                .share()
            )
            var construction = EffectConstruction[
                HydrationError, HydrationEnvironment
            ](self.controls.try_clone(), memory_error[HydrationError])
            var program = binding.import_.try_clone_shared()
            var either = program^.either_with_storage(construction)
            var result = either^.flat_map_with_storage[
                AtomId, HydrationRecordResult, record_outcome
            ](construction, binding.atom.try_clone())
            return result^, HydrationEnvironment(
                self.controls.try_clone(), input^, self.policy
            )
        except error:
            raise HydrationError.memory(error)

    def accept(mut self, var value: Self.Value) raises HydrationError:
        try:
            self.output.append(value^)
        except error:
            raise HydrationError.memory(error)

    def finish(deinit self) -> Self.Result:
        return self.output^


@fieldwise_init
struct _ImportRecipe(Movable):
    var bindings: PreparedValues[Binding]
    var input: SharedSlot[InputCell[PreparedValues[RecordBytes]]]
    var limits: ParseLimits
    var policy: HydrationConflictPolicy


def _import_start[
    R: HasMemory
](capture: _ImportRecipe, mut env: R) -> Outcome[_ImportAll, HydrationError]:
    var pointer = capture.input._unsafe_mut_pointer()
    var records: Optional[PreparedValues[RecordBytes]] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            records = pointer[].value.take()
    if not records:
        return .failure(HydrationError.input_consumed())
    try:
        var selected = PreparedValues[_Selected](
            env.memory(), len(records.value())
        )
        var seen = PreparedValues[Bool](env.memory(), len(capture.bindings))
        for index in range(len(capture.bindings)):
            seen.append(False)
        var output = PreparedValues[HydrationRecordResult](
            env.memory(), len(records.value())
        )
        while len(records.value()):
            var bytes = records.value().pop_front()
            var index: Int
            var inspector = RouteBytes(
                Pointer(to=capture.bindings),
                env.memory().try_clone(),
                capture.limits,
            )
            try:
                index = bytes.value().with_bytes(inspector)
            except error:
                return .failure(error^)
            if seen.as_span()[index]:
                return .failure(HydrationError.duplicate_record())
            seen.mutable_span()[index] = True
            selected.append(
                _Selected(
                    capture.bindings.as_span()[index].try_clone(), bytes.take()
                )
            )
        return .success(
            _ImportAll(
                selected^, output^, env.memory().try_clone(), capture.policy
            )
        )
    except error:
        return .failure(HydrationError.memory(error))


struct HydrationSet[R: HasMemory & Deinitable](Movable):
    var _registry: AtomRegistry
    var _limits: ParseLimits
    var _bindings: PreparedValues[Binding]
    var _controls: PreparedMemory

    def __init__(
        out self,
        var registry: AtomRegistry,
        limits: ParseLimits,
        controls: PreparedMemory,
    ) raises MemoryError:
        self._registry = registry^
        self._limits = limits
        self._bindings = PreparedValues[Binding]()
        self._controls = controls.try_clone()

    def register[
        A: Movable & Deinitable
    ](
        mut self, source: AtomRef[A], schema: HydrationSchema[A]
    ) raises HydrationError:
        if not self._registry.same_instance(source.registry()):
            raise HydrationError.foreign_registry()
        if not source.id().equals(schema.atom()):
            raise HydrationError.wrong_atom()
        for binding_index in range(len(self._bindings)):
            ref binding = self._bindings.as_span()[binding_index]
            if binding.atom.equals(source.id()):
                raise HydrationError.duplicate_atom()
        try:
            var binding = make_binding[HydrationSchema[A]](
                source, schema, self._controls
            )
            _reserve_geometric(
                self._bindings, self._controls, len(self._bindings) + 1
            )
            insert_binding(self._bindings, binding^)
        except error:
            raise HydrationError.memory(error)

    def export_all(
        self, construction: EffectConstruction[HydrationError, Self.R]
    ) -> Effect[PreparedValues[EncodingBytes], HydrationError, Self.R]:
        try:
            var capture = _ExportRecipe(
                clone_bindings(self._bindings, construction.memory()),
                construction.memory().try_clone(),
            )
            var start = Effect[
                _ExportAll, HydrationError, Self.R
            ]._leaf_with_storage[_ExportRecipe, _export_start[Self.R]](
                construction, capture^
            )
            return run_loop(start^, construction)
        except error:
            return .construction_refused(construction, error^)

    def import_all(
        self,
        var records: PreparedValues[RecordBytes],
        policy: HydrationConflictPolicy,
        construction: EffectConstruction[HydrationError, Self.R],
    ) -> Effect[PreparedValues[HydrationRecordResult], HydrationError, Self.R]:
        try:
            var input = (
                construction.memory()
                .reserve[InputCell[PreparedValues[RecordBytes]]]()
                .initialize(InputCell[PreparedValues[RecordBytes]](records^))
                .share()
            )
            var capture = _ImportRecipe(
                clone_bindings(self._bindings, construction.memory()),
                input^,
                self._limits,
                policy,
            )
            var start = Effect[
                _ImportAll, HydrationError, Self.R
            ]._leaf_with_storage[_ImportRecipe, _import_start[Self.R]](
                construction, capture^
            )
            return run_loop(start^, construction)
        except error:
            return .construction_refused(construction, error^)
