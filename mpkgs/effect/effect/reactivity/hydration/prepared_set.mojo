"""Frozen typed hydration bindings and independently retained finite pages."""
from std.utils.lock import BlockingScopedLock
from .types import (
    HydrationError,
    PreparedHydrationError,
    HydrationConflictPolicy,
    HydrationImportOutcome,
)
from .prepared_schema import (
    PreparedHydrationCodec,
    PreparedHydrationSchema,
    PreparedHydrationDescription,
)
from .binding import HydrationBinding, make_binding, insert_binding
from .environment import HydrationEnvironment, RecordBytes
from .loop import HydrationLoop, run_loop
from .operations import InputCell, PreparedHydrationInput, memory_error
from .pages import (
    PreparedHydrationStorage,
    PreparedHydrationSetCapacity,
    PreparedHydrationPage,
    PreparedHydrationInputPage,
    PreparedHydrationImportPage,
    PreparedHydrationRecord,
    PreparedHydrationRecordResult,
    _PreparedInput,
)
from .routing import route_view
from .wire import strict_wire_policy
from .bytes import HydrationBytesInspector
from ..registry.identity import AtomId
from ..registry.runtime import AtomRegistry
from ..atom_ref.runtime import AtomRef
from ...schema.memory import PreparedSchemaMemory
from ...schema.json import JsonValue
from ...schema.document import PreparedJsonParseReservation
from ...schema.owned_writer import PreparedJsonOutput
from ...schema.prepared_array import PreparedJsonArrayBuilder
from ...schema.context import ParseLimits
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome
from ...memory.storage import (
    PreparedMemory,
    MemoryPlan,
    SharedSlot,
    MemoryError,
)

comptime Binding = HydrationBinding[PreparedJsonOutput, PreparedHydrationError]


@fieldwise_init
struct _SetState(Movable):
    var registry: AtomRegistry
    var schemas: PreparedSchemaMemory
    var limits: ParseLimits
    var storage: PreparedHydrationStorage[Binding]


@fieldwise_init
struct _PreparedRoute[origin: ImmOrigin](HydrationBytesInspector):
    comptime Result = Int
    comptime Error = PreparedHydrationError
    var state: Pointer[_SetState, Self.origin]

    def inspect[
        input_origin: ImmOrigin
    ](
        self, bytes: Span[mut=False, UInt8, input_origin]
    ) raises Self.Error -> Int:
        var reserved: PreparedJsonParseReservation
        try:
            reserved = (
                self.state[]
                .schemas.parser()
                .reserve_parse(strict_wire_policy(self.state[].limits))
            )
        except error:
            raise PreparedHydrationError.memory(error^)
        var document: JsonValue
        try:
            document = reserved^.parse(bytes)
        except issue:
            raise PreparedHydrationError.schema(issue^)
        try:
            return route_view(document.view(), self.state[].storage.bindings)
        except error:
            raise PreparedHydrationError.hydration(error^)


@fieldwise_init
struct _ExportPage(HydrationLoop):
    comptime Value = PreparedJsonOutput
    comptime Error = PreparedHydrationError
    comptime Result = PreparedHydrationPage
    var state: SharedSlot[_SetState]
    var position: Int
    var end: Int
    var records: PreparedJsonArrayBuilder[PreparedHydrationRecord]
    var next_cursor: Optional[AtomId]
    var pending_atom: Optional[AtomId]

    def remaining(self) -> Bool:
        return self.position < self.end

    def next(
        mut self,
    ) raises Self.Error -> Tuple[
        Effect[Self.Value, Self.Error, HydrationEnvironment],
        HydrationEnvironment,
    ]:
        ref binding = self.state.value().storage.bindings.as_span()[
            self.position
        ]
        try:
            self.pending_atom = binding.atom.try_clone()
            var program = binding.export.try_clone_shared()
            var environment = HydrationEnvironment(
                self.state.value().storage.bridge.try_clone(),
                None,
                .only_if_newer(),
            )
            self.position += 1
            return program^, environment^
        except error:
            raise PreparedHydrationError.memory(error^)

    def accept(mut self, var bytes: Self.Value) raises Self.Error:
        if not self.pending_atom:
            raise PreparedHydrationError.hydration(
                HydrationError.input_consumed()
            )
        try:
            self.records.append(
                PreparedHydrationRecord(self.pending_atom.take(), bytes^)
            )
        except error:
            raise PreparedHydrationError.memory(error^)

    def finish(deinit self) -> PreparedHydrationPage:
        var records, next = self.records^, self.next_cursor^
        return PreparedHydrationPage(records^.into_unique(), next^)


@fieldwise_init
struct _ExportStart(Movable):
    var state: SharedSlot[_SetState]
    var after: Optional[AtomId]
    var limit: Int


def _export_start[
    R: HasMemory
](capture: _ExportStart, mut env: R) -> Outcome[
    _ExportPage, PreparedHydrationError
]:
    if (
        capture.limit <= 0
        or capture.limit
        > capture.state.value().storage.capacity.records_per_page
    ):
        return .failure(
            PreparedHydrationError.memory(
                MemoryError(MemoryError.CollectionReservationFailed)
            )
        )
    try:
        var records = capture.state.value().storage.reserve_page()
        var count = len(capture.state.value().storage.bindings)
        var start = 0
        if capture.after:
            while start < count:
                if capture.after.value().less(
                    capture.state.value().storage.bindings.as_span()[start].atom
                ):
                    break
                start += 1
        var end = start + min(capture.limit, count - start)
        var next: Optional[AtomId] = None
        if end < count and start < end:
            next = (
                capture.state.value()
                .storage.bindings.as_span()[end - 1]
                .atom.try_clone()
            )
        return .success(
            _ExportPage(
                capture.state.try_clone(), start, end, records^, next^, None
            )
        )
    except error:
        return .failure(PreparedHydrationError.memory(error^))


@fieldwise_init
struct _ImportPage(HydrationLoop):
    comptime Value = Outcome[HydrationImportOutcome, PreparedHydrationError]
    comptime Error = PreparedHydrationError
    comptime Result = PreparedHydrationImportPage
    var state: SharedSlot[_SetState]
    var input: PreparedHydrationInputPage
    var output: PreparedJsonArrayBuilder[PreparedHydrationRecordResult]
    var policy: HydrationConflictPolicy
    var pending_atom: Optional[AtomId]

    def remaining(self) -> Bool:
        return len(self.input) != 0

    def next(
        mut self,
    ) raises Self.Error -> Tuple[
        Effect[Self.Value, Self.Error, HydrationEnvironment],
        HydrationEnvironment,
    ]:
        var record = self.input.take_next()
        if not record:
            raise PreparedHydrationError.hydration(
                HydrationError.input_consumed()
            )
        var bytes, index = record.take().into_parts()
        if (
            not index
            or index.value() < 0
            or index.value() >= len(self.state.value().storage.bindings)
        ):
            raise PreparedHydrationError.hydration(
                HydrationError.unknown_atom()
            )
        ref binding = self.state.value().storage.bindings.as_span()[
            index.value()
        ]
        try:
            self.pending_atom = binding.atom.try_clone()
            ref bridge = self.state.value().storage.bridge
            var owned_bytes = RecordBytes(PreparedHydrationInput(bytes^))
            var input = (
                bridge.reserve[InputCell[RecordBytes]]()
                .initialize(InputCell[RecordBytes](owned_bytes^))
                .share()
            )
            var selected = EffectConstruction[Self.Error, HydrationEnvironment](
                bridge.try_clone(), memory_error[Self.Error]
            )
            var program = binding.import_.try_clone_shared()
            return program^.either_with_storage(selected), HydrationEnvironment(
                bridge.try_clone(), input^, self.policy
            )
        except error:
            raise PreparedHydrationError.memory(error^)

    def accept(mut self, var outcome: Self.Value) raises Self.Error:
        if not self.pending_atom:
            raise PreparedHydrationError.hydration(
                HydrationError.input_consumed()
            )
        try:
            self.output.append(
                PreparedHydrationRecordResult(
                    self.pending_atom.take(), outcome^
                )
            )
        except error:
            raise PreparedHydrationError.memory(error^)

    def finish(deinit self) -> PreparedHydrationImportPage:
        return PreparedHydrationImportPage(self.output^.into_unique())


@fieldwise_init
struct _ImportStart(Movable):
    var state: SharedSlot[_SetState]
    var input: SharedSlot[InputCell[PreparedHydrationInputPage]]
    var policy: HydrationConflictPolicy


def _import_start[
    R: HasMemory
](capture: _ImportStart, mut env: R) -> Outcome[
    _ImportPage, PreparedHydrationError
]:
    var pointer = capture.input._unsafe_mut_pointer()
    var input: Optional[PreparedHydrationInputPage] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            input = pointer[].value.take()
    if not input:
        return .failure(
            PreparedHydrationError.hydration(HydrationError.input_consumed())
        )
    if (
        len(input.value())
        > capture.state.value().storage.capacity.records_per_page
    ):
        return .failure(
            PreparedHydrationError.memory(
                MemoryError(MemoryError.CollectionReservationFailed)
            )
        )
    var output: PreparedJsonArrayBuilder[PreparedHydrationRecordResult]
    try:
        output = capture.state.value().storage.reserve_import_page()
    except error:
        return .failure(PreparedHydrationError.memory(error^))
    # Each original record rotates once. Only resolved indices are retained;
    # there is no mutation until the complete page has passed this boundary.
    var count = len(input.value())
    for position in range(count):
        var record = input.value().take_next()
        var bytes, previous = record.take().into_parts()
        var index: Int
        try:
            index = bytes.with_bytes(
                _PreparedRoute(Pointer(to=capture.state.value()))
            )
        except error:
            return .failure(error^)
        for existing_index in range(len(input.value()._records)):
            ref existing = input.value()._records.as_slice()[existing_index]
            if existing.binding and existing.binding.value() == index:
                return .failure(
                    PreparedHydrationError.hydration(
                        HydrationError.duplicate_record()
                    )
                )
        try:
            input.value().append_routed(_PreparedInput(bytes^, index))
        except error:
            return .failure(PreparedHydrationError.memory(error^))
    try:
        return .success(
            _ImportPage(
                capture.state.try_clone(),
                input.take(),
                output^,
                capture.policy,
                None,
            )
        )
    except error:
        return .failure(PreparedHydrationError.memory(error^))


@fieldwise_init
struct SharedPreparedHydrationSet[R: HasMemory & Deinitable](Movable):
    var _state: SharedSlot[_SetState]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def reserve_input_page(
        self,
    ) raises MemoryError -> PreparedHydrationInputPage:
        return self._state.value().storage.reserve_input_page()

    def export_page(
        self,
        var after: Optional[AtomId],
        limit: Int,
        construction: EffectConstruction[PreparedHydrationError, Self.R],
    ) -> Effect[PreparedHydrationPage, PreparedHydrationError, Self.R]:
        try:
            var capture = _ExportStart(self._state.try_clone(), after^, limit)
            var initial = Effect[
                _ExportPage, PreparedHydrationError, Self.R
            ]._leaf_with_storage[_ExportStart, _export_start[Self.R]](
                construction, capture^
            )
            return run_loop(initial^, construction)
        except error:
            return .construction_refused(construction, error^)

    def import_page(
        self,
        var input: PreparedHydrationInputPage,
        policy: HydrationConflictPolicy,
        construction: EffectConstruction[PreparedHydrationError, Self.R],
    ) -> Effect[PreparedHydrationImportPage, PreparedHydrationError, Self.R]:
        try:
            var holder = (
                construction.memory()
                .reserve[InputCell[PreparedHydrationInputPage]]()
                .initialize(InputCell[PreparedHydrationInputPage](input^))
                .share()
            )
            var capture = _ImportStart(self._state.try_clone(), holder^, policy)
            var initial = Effect[
                _ImportPage, PreparedHydrationError, Self.R
            ]._leaf_with_storage[_ImportStart, _import_start[Self.R]](
                construction, capture^
            )
            return run_loop(initial^, construction)
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct PreparedHydrationSet[R: HasMemory & Deinitable](Movable):
    var _state: _SetState

    @staticmethod
    def storage_bytes(
        capacity: PreparedHydrationSetCapacity,
    ) raises MemoryError -> Int:
        return PreparedHydrationStorage[Binding].storage_bytes(capacity)

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        var registry: AtomRegistry,
        var schemas: PreparedSchemaMemory,
        limits: ParseLimits,
        capacity: PreparedHydrationSetCapacity,
        bridge: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            _SetState(
                registry^,
                schemas^,
                limits,
                PreparedHydrationStorage[Binding].prepare(
                    plan, capacity, bridge
                ),
            )
        )

    def register[
        C: PreparedHydrationCodec
    ](
        mut self, source: AtomRef[C.A], schema: PreparedHydrationSchema[C]
    ) raises PreparedHydrationError:
        if not self._state.registry.same_instance(source.registry()):
            raise PreparedHydrationError.hydration(
                HydrationError.foreign_registry()
            )
        if not source.id().equals(schema.atom()):
            raise PreparedHydrationError.hydration(HydrationError.wrong_atom())
        for binding_index in range(len(self._state.storage.bindings)):
            ref binding = self._state.storage.bindings.as_span()[binding_index]
            if binding.atom.equals(source.id()):
                raise PreparedHydrationError.hydration(
                    HydrationError.duplicate_atom()
                )
        if (
            len(source.id().as_bytes())
            > self._state.storage.capacity.bytes_per_atom
        ):
            raise PreparedHydrationError.memory(
                MemoryError(
                    MemoryError.ValueTooLarge,
                    len(source.id().as_bytes()),
                    self._state.storage.capacity.bytes_per_atom,
                )
            )
        if (
            len(self._state.storage.bindings)
            == self._state.storage.capacity.bindings
        ):
            raise PreparedHydrationError.memory(MemoryError(MemoryError.NoSlot))
        try:
            var description = PreparedHydrationDescription[C](
                schema.try_clone(), self._state.schemas.try_clone()
            )
            var binding = make_binding[PreparedHydrationDescription[C]](
                source, description, self._state.storage.bridge
            )
            insert_binding(self._state.storage.bindings, binding^)
        except error:
            raise PreparedHydrationError.memory(error^)

    def into_shared(
        deinit self,
    ) raises MemoryError -> SharedPreparedHydrationSet[Self.R]:
        var selected = self._state.storage.bridge.try_clone()
        return SharedPreparedHydrationSet[Self.R](
            selected.reserve[_SetState]().initialize(self._state^).share()
        )
