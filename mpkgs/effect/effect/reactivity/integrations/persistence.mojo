"""Cold atom hydration over the selected store's actual read and CAS operations."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .persistence_types import (
    PersistedAtomError,
    PersistedAtomLoad,
    PersistedAtomSave,
)
from ._bytes import shared_bytes
from ..atom_ref.runtime import AtomRef
from ..hydration.schema import HydrationSchema
from ..hydration.types import (
    HydrationError,
    HydrationConflictPolicy,
    HydrationImportOutcome,
)
from ..hydration.operations import export_atom, import_atom
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ...runtime.poll import RunContext, PendingOperation
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...encoding.bytes import SharedPreparedBytes
from ...encoding.owned import EncodingBytes
from ...persistence.store import (
    HasKeyValueStore,
    ConditionalKeyValueStore,
    KeyValueStore,
    _StoreCall,
)
from ...persistence.types import (
    StoreRequest,
    StoreResponse,
    StoreRead,
    StoredValue,
    StoreRevision,
    CompareExchangeRequest,
)
from ...time.duration import UtcMillis


@fieldwise_init
struct PersistedAtom[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _source: AtomRef[Self.A]
    var _schema: HydrationSchema[Self.A]
    var _key: SharedPreparedBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[AtomRef[Self.A]]()
        require_owned_capture[HydrationSchema[Self.A]]()
        require_owned_capture[SharedPreparedBytes]()

    @staticmethod
    def new(
        var source: AtomRef[Self.A],
        var schema: HydrationSchema[Self.A],
        memory: PreparedMemory,
    ) raises HydrationError -> Self:
        if not source.id().equals(schema.atom()):
            raise HydrationError.wrong_atom()
        var key: SharedPreparedBytes
        try:
            key = shared_bytes(source.id().as_bytes(), memory)
        except error:
            raise HydrationError.memory(error)
        return Self(source^, schema^, key^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._source.try_clone(),
            self._schema.try_clone(),
            self._key.try_clone(),
        )

    def load[
        R: HasMemory & HasKeyValueStore & Deinitable
    ](
        self,
        now: UtcMillis,
        policy: HydrationConflictPolicy,
        mut construction: PreparedMemory,
    ) -> Effect[PersistedAtomLoad, PersistedAtomError[R.Store.Error], R]:
        comptime Error = PersistedAtomError[R.Store.Error]
        try:
            var capture = _Load[Self.A](self.try_clone(), now, policy)
            var later = capture.atom.try_clone()
            var program = Effect[
                StoreResponse[R.Store.Error], R.Store.Error, R
            ].pending_reason_unclassified[
                type_of(capture), _StoreCall[R.Store], _get[Self.A, R]
            ](
                capture^, construction
            )
            var mapped = program^.map_error[
                Error, _read_error[R.Store.Error], _memory[R.Store.Error]
            ](construction)
            var next = _Import[Self.A](later^, policy)
            return mapped^.bind_with[
                type_of(next),
                PersistedAtomLoad,
                _loaded[Self.A, R],
                _memory[R.Store.Error],
            ](next^, construction)
        except error:
            return Effect[PersistedAtomLoad, Error, R].refused(
                error^, _memory[R.Store.Error]
            )

    def save[
        R: HasMemory & HasKeyValueStore & Deinitable
    ](
        self,
        expected: Optional[StoreRevision],
        expires_at: Optional[UtcMillis],
        mut construction: PreparedMemory,
    ) -> Effect[
        PersistedAtomSave, PersistedAtomError[R.Store.Error], R
    ] where conforms_to(
        R.Store, ConditionalKeyValueStore
    ):
        comptime Error = PersistedAtomError[R.Store.Error]
        try:
            var atom = self.try_clone()
            var capture = _Save[Self.A](
                atom.try_clone(), expected.copy(), expires_at.copy()
            )
            var selected = EffectConstruction[HydrationError, R](
                construction.try_clone(), HydrationError.memory
            )
            var exported = export_atom[Self.A, R](
                atom._source, atom._schema, selected
            )
            var mapped = exported^.map_error[
                Error, _hydration_error[R.Store.Error], _memory[R.Store.Error]
            ](construction)
            return mapped^.bind_with[
                type_of(capture),
                PersistedAtomSave,
                _exported[Self.A, R],
                _memory[R.Store.Error],
            ](capture^, construction)
        except error:
            return Effect[PersistedAtomSave, Error, R].refused(
                error^, _memory[R.Store.Error]
            )


def _memory[
    B: Movable & Deinitable
](error: MemoryError) -> PersistedAtomError[B]:
    return PersistedAtomError[B].hydration(HydrationError.memory(error))


def _hydration_error[
    B: Movable & Deinitable
](var error: HydrationError) -> PersistedAtomError[B]:
    return PersistedAtomError[B].hydration(error^)


def _read_error[B: Movable & Deinitable](var error: B) -> PersistedAtomError[B]:
    return PersistedAtomError[B].read(error^)


@fieldwise_init
struct _Load[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var atom: PersistedAtom[Self.A]
    var now: UtcMillis
    var policy: HydrationConflictPolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PersistedAtom[Self.A]]()


@fieldwise_init
struct _Import[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var atom: PersistedAtom[Self.A]
    var policy: HydrationConflictPolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PersistedAtom[Self.A]]()


@fieldwise_init
struct _Save[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var atom: PersistedAtom[Self.A]
    var expected: Optional[StoreRevision]
    var expires_at: Optional[UtcMillis]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PersistedAtom[Self.A]]()


def _get[
    A: Movable & Deinitable, R: HasMemory & HasKeyValueStore & Deinitable
](
    capture: _Load[A], mut env: R, context: RunContext
) raises MemoryError -> _StoreCall[R.Store]:
    var key = capture.atom._key.try_clone()
    var request = StoreRequest.get(key^, capture.now)
    return _StoreCall[R.Store](env.key_value_store().start(request^), None)


def _loaded[
    A: Movable & Deinitable, R: HasMemory & HasKeyValueStore & Deinitable
](
    capture: _Import[A], var response: StoreResponse[R.Store.Error], mut env: R
) -> Effect[PersistedAtomLoad, PersistedAtomError[R.Store.Error], R]:
    comptime Error = PersistedAtomError[R.Store.Error]
    var memory: PreparedMemory
    try:
        memory = env.memory().try_clone()
    except error:
        return Effect[PersistedAtomLoad, Error, R].refused(
            error^, _memory[R.Store.Error]
        )
    if response.kind != StoreResponse.Read or not response.read:
        return Effect[PersistedAtomLoad, Error, R].fail_once[
            _memory[R.Store.Error]
        ](Error.hydration(HydrationError.invalid_record()), memory)
    var read = response.read.take()
    if read.is_missing():
        return Effect[PersistedAtomLoad, Error, R].succeed_once[
            _memory[R.Store.Error]
        ](PersistedAtomLoad.missing(), memory)
    if not read.entry:
        return Effect[PersistedAtomLoad, Error, R].fail_once[
            _memory[R.Store.Error]
        ](Error.hydration(HydrationError.invalid_record()), memory)
    var entry = read.entry.take()
    var revision = entry.revision
    if read.is_expired():
        if not entry.value.expires_at:
            return Effect[PersistedAtomLoad, Error, R].fail_once[
                _memory[R.Store.Error]
            ](Error.hydration(HydrationError.invalid_record()), memory)
        return Effect[PersistedAtomLoad, Error, R].succeed_once[
            _memory[R.Store.Error]
        ](
            PersistedAtomLoad.expired(revision, entry.value.expires_at.value()),
            memory,
        )
    if not read.is_found():
        return Effect[PersistedAtomLoad, Error, R].fail_once[
            _memory[R.Store.Error]
        ](Error.hydration(HydrationError.invalid_record()), memory)
    try:
        var bytes = entry.value.bytes.try_clone()
        var selected = EffectConstruction[HydrationError, R](
            memory.try_clone(), HydrationError.memory
        )
        var imported = import_atom[A, R](
            capture.atom._source,
            capture.atom._schema,
            bytes^,
            capture.policy,
            selected,
        )
        var mapped = imported^.map_error[
            Error, _hydration_error[R.Store.Error], _memory[R.Store.Error]
        ](memory)
        return mapped^.map_with[
            StoreRevision, PersistedAtomLoad, _imported, _memory[R.Store.Error]
        ](revision, memory)
    except error:
        return Effect[PersistedAtomLoad, Error, R].refused(
            error^, _memory[R.Store.Error]
        )


def _imported(
    revision: StoreRevision, var source: HydrationImportOutcome
) -> PersistedAtomLoad:
    return PersistedAtomLoad.imported(revision, source^)


struct _Input(Movable):
    var gate: BlockingSpinLock
    var value: Optional[StoredValue]

    def __init__(out self, var value: StoredValue):
        self.gate = BlockingSpinLock()
        self.value = value^


@fieldwise_init
struct _CAS(Movable, UnsafeAuditedCapture):
    var key: SharedPreparedBytes
    var expected: Optional[StoreRevision]
    var input: SharedSlot[_Input]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedPreparedBytes]()
        require_owned_capture[SharedSlot[_Input]]()


@fieldwise_init
struct _ConditionalCall[S: KeyValueStore](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Optional[StoreResponse[Self.S.Error]]
    comptime E = FailureReason[Self.S.Error]
    var operation: Optional[_StoreCall[Self.S]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_StoreCall[Self.S]]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        if self.operation:
            return self.operation.value().settle_driver_loss()
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self.operation:
            return Outcome[Self.A, Self.E].success(None)
        var result = self.operation.value().poll(context)
        if not result:
            return None
        var outcome = result.take()
        try:
            return Outcome[Self.A, Self.E].success(outcome^.take())
        except reason:
            return Outcome[Self.A, Self.E].failure(reason^)


def _exported[
    A: Movable & Deinitable, R: HasMemory & HasKeyValueStore & Deinitable
](capture: _Save[A], var bytes: EncodingBytes, mut env: R) -> Effect[
    PersistedAtomSave, PersistedAtomError[R.Store.Error], R
] where conforms_to(R.Store, ConditionalKeyValueStore):
    comptime Error = PersistedAtomError[R.Store.Error]
    try:
        var memory = env.memory().try_clone()
        var encoded = shared_bytes(bytes.as_slice(), memory)
        var key = capture.atom._key.try_clone()
        var error_key = key.try_clone()
        var owner = (
            memory.reserve[_Input]()
            .initialize(
                _Input(StoredValue(encoded^, capture.expires_at.copy()))
            )
            .share()
        )
        var request = _CAS(key^, capture.expected.copy(), owner^)
        var native = Effect[
            Optional[StoreResponse[R.Store.Error]], R.Store.Error, R
        ].pending_reason_unclassified[_CAS, _ConditionalCall[R.Store], _cas[R]](
            request^, memory
        )
        var mapped = native^.map_error_with[
            SharedPreparedBytes,
            Error,
            _uncertain[R.Store.Error],
            _memory[R.Store.Error],
        ](error_key^, memory)
        return mapped^.bind_with[
            NoneType, PersistedAtomSave, _saved[R], _memory[R.Store.Error]
        ](None, memory)
    except error:
        return Effect[PersistedAtomSave, Error, R].refused(
            error^, _memory[R.Store.Error]
        )


def _cas[
    R: HasMemory & HasKeyValueStore & Deinitable
](
    capture: _CAS, mut env: R, context: RunContext
) raises MemoryError -> _ConditionalCall[R.Store] where conforms_to(
    R.Store, ConditionalKeyValueStore
):
    var key = capture.key.try_clone()
    var state = capture.input._unsafe_mut_pointer()
    var value: Optional[StoredValue] = None
    with BlockingScopedLock(Pointer(to=state[].gate)):
        if state[].value:
            value = state[].value.take()
    if not value:
        return _ConditionalCall[R.Store](None)
    var request = CompareExchangeRequest(key^, capture.expected.copy(), value^)
    return _ConditionalCall[R.Store](
        _StoreCall[R.Store](
            env.key_value_store().start_compare_exchange(request^), None
        )
    )


def _uncertain[
    B: Movable & Deinitable
](key: SharedPreparedBytes, var source: B) -> PersistedAtomError[B]:
    var retained: SharedPreparedBytes
    try:
        retained = key.try_clone()
    except error:
        return PersistedAtomError[B].uncertain_write_key_refused(error, source^)
    return PersistedAtomError[B].uncertain_write(retained^, source^)


def _saved[
    R: HasMemory & HasKeyValueStore & Deinitable
](
    unused: NoneType,
    var result: Optional[StoreResponse[R.Store.Error]],
    mut env: R,
) -> Effect[PersistedAtomSave, PersistedAtomError[R.Store.Error], R]:
    comptime Error = PersistedAtomError[R.Store.Error]
    var memory: PreparedMemory
    try:
        memory = env.memory().try_clone()
    except error:
        return Effect[PersistedAtomSave, Error, R].refused(
            error^, _memory[R.Store.Error]
        )
    if not result:
        return Effect[PersistedAtomSave, Error, R].fail_once[
            _memory[R.Store.Error]
        ](Error.input_consumed(), memory)
    var response = result.take()
    if response.kind != StoreResponse.Conditional or not response.conditional:
        return Effect[PersistedAtomSave, Error, R].fail_once[
            _memory[R.Store.Error]
        ](Error.hydration(HydrationError.invalid_record()), memory)
    var conditional = response.conditional.take()
    if conditional.written:
        if not conditional.revision:
            return Effect[PersistedAtomSave, Error, R].fail_once[
                _memory[R.Store.Error]
            ](Error.hydration(HydrationError.invalid_record()), memory)
        return Effect[PersistedAtomSave, Error, R].succeed_once[
            _memory[R.Store.Error]
        ](PersistedAtomSave.written(conditional.revision.value()), memory)
    return Effect[PersistedAtomSave, Error, R].succeed_once[
        _memory[R.Store.Error]
    ](PersistedAtomSave.conflict(conditional.revision.copy()), memory)
