"""Typed snapshot/commit graphs share the source's real mutation permit."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .types import (
    HydrationError,
    PreparedHydrationError,
    HydrationConflictPolicy,
    HydrationImportOutcome,
)
from .description import HydrationDescription, HydrationRuntimeError
from .schema import HydrationSchema
from .prepared_schema import (
    PreparedHydrationCodec,
    PreparedHydrationSchema,
    PreparedHydrationDescription,
)
from .bytes import (
    PreparedHydrationBytes,
    HydrationByteInput,
    HydrationBytesInspector,
)
from ..atom_ref.runtime import AtomRef, _Revision
from ..atom_ref.errors import AtomRefError
from ..atom_ref.mutation import mutation_use_mapped
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...concurrent.pub_sub import PayloadView, PublishReport, PubSubError
from ...concurrent.semaphore import PreparedSemaphorePermit, SemaphoreError
from ...scope.resource import ResourceValue
from ...persistence.types import StoreRevision
from ...encoding.owned import EncodingBytes
from ...encoding.bytes import SharedPreparedBytes
from ...schema.memory import PreparedSchemaMemory
from ...schema.owned_writer import PreparedJsonOutput
from ..registry.runtime import AtomRegistry
from ..registry.identity import AtomId
from ..registry.error import AtomRegistryError
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


def memory_error[E: HydrationRuntimeError](error: MemoryError) -> E:
    return E.from_memory(error)


def source_error[
    E: HydrationRuntimeError
](unused: NoneType, var error: AtomRefError) -> E:
    return E.from_source(error^)


def admission_error[
    E: HydrationRuntimeError
](unused: NoneType, var error: SemaphoreError) -> E:
    return E.from_source(AtomRefError.admission(error^))


@fieldwise_init
struct _Export[D: HydrationDescription, R: HasMemory](Movable):
    var source: AtomRef[Self.D.A]
    var description: Self.D
    var construction: EffectConstruction[Self.D.Error, Self.R]


def _encode_snapshot[
    D: HydrationDescription, R: HasMemory
](capture: _Export[D, R], var value: PayloadView[D.A], mut env: R) -> Effect[
    D.Encoded, D.Error, R
]:
    var raw = capture.source._revision_now()
    var revision: StoreRevision
    try:
        revision = StoreRevision(raw)
    except error:
        return .from_result_once_with_storage(
            capture.construction,
            .failure(D.Error.from_hydration(HydrationError.invalid_record())),
        )
    var result: Outcome[D.Encoded, D.Error]
    try:
        result = .success(capture.description.encode(value.value(), revision))
    except error:
        result = .failure(error^)
    return .from_result_once_with_storage(capture.construction, result^)


def _export_held[
    D: HydrationDescription, R: HasMemory & Deinitable
](
    capture: _Export[D, R],
    var permit: ResourceValue[PreparedSemaphorePermit],
    mut env: R,
) -> Effect[D.Encoded, D.Error, R]:
    try:
        var selected = EffectConstruction[AtomRefError, R](
            capture.construction.memory().try_clone(), AtomRefError.memory
        )
        var read = capture.source._read_held[R](selected)
        var mapped = read^.map_error_with_storage[
            NoneType, D.Error, source_error[D.Error]
        ](capture.construction, None)
        var next = _Export[D, R](
            capture.source.try_clone(),
            capture.description.try_clone(),
            capture.construction.try_clone(),
        )
        return mapped^.flat_map_with_storage[
            _Export[D, R], D.Encoded, _encode_snapshot[D, R]
        ](capture.construction, next^)
    except error:
        return .construction_refused(capture.construction, error^)


def export_description[
    D: HydrationDescription, R: HasMemory & Deinitable
](
    source: AtomRef[D.A],
    description: D,
    construction: EffectConstruction[D.Error, R],
) -> Effect[D.Encoded, D.Error, R]:
    if not source.id().equals(description.atom()):
        return .from_result_once_with_storage(
            construction,
            .failure(D.Error.from_hydration(HydrationError.wrong_atom())),
        )
    try:
        var capture = _Export[D, R](
            source.try_clone(),
            description.try_clone(),
            construction.try_clone(),
        )
        return mutation_use_mapped[
            D.A,
            D.Encoded,
            D.Error,
            R,
            _Export[D, R],
            _export_held[D, R],
            admission_error[D.Error],
            memory_error[D.Error],
        ](source, capture^, construction)
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct OwnedHydrationInput(HydrationByteInput):
    var bytes: EncodingBytes

    def with_bytes[
        I: HydrationBytesInspector
    ](self, inspect: I) raises I.Error -> I.Result:
        return inspect.inspect(self.bytes.as_slice())


@fieldwise_init
struct BufferedHydrationInput(HydrationByteInput):
    var bytes: SharedPreparedBytes

    def with_bytes[
        I: HydrationBytesInspector
    ](self, inspect: I) raises I.Error -> I.Result:
        return inspect.inspect(self.bytes.as_span())


@fieldwise_init
struct PreparedHydrationInput(HydrationByteInput):
    var bytes: PreparedHydrationBytes

    def with_bytes[
        I: HydrationBytesInspector
    ](self, inspect: I) raises I.Error -> I.Result:
        return self.bytes.with_bytes(inspect)


struct InputCell[B: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var value: Optional[Self.B]

    def __init__(out self, var value: Self.B):
        self.gate = BlockingSpinLock()
        self.value = Optional[Self.B](value=value^)


@fieldwise_init
struct _Decode[D: HydrationDescription, B: HydrationByteInput](Movable):
    var description: Self.D
    var input: SharedSlot[InputCell[Self.B]]


@fieldwise_init
struct _DecodeBytes[D: HydrationDescription, origin: ImmOrigin](
    HydrationBytesInspector
):
    comptime Result = Tuple[Self.D.A, StoreRevision]
    comptime Error = Self.D.Error
    var description: Pointer[Self.D, Self.origin]

    def inspect[
        input_origin: ImmOrigin
    ](
        self, bytes: Span[mut=False, UInt8, input_origin]
    ) raises Self.Error -> Self.Result:
        return self.description[].decode(bytes)


def _decode[
    D: HydrationDescription, B: HydrationByteInput, R: HasMemory
](capture: _Decode[D, B], mut env: R) -> Outcome[
    Tuple[D.A, StoreRevision], D.Error
]:
    var pointer = capture.input._unsafe_mut_pointer()
    var input: Optional[B] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            input = pointer[].value.take()
    if not input:
        return .failure(D.Error.from_hydration(HydrationError.input_consumed()))
    try:
        return .success(
            input.value().with_bytes(
                _DecodeBytes(Pointer(to=capture.description))
            )
        )
    except error:
        return .failure(error^)


@fieldwise_init
struct _Apply[A: Movable & Deinitable, E: HydrationRuntimeError, R: HasMemory](
    Movable
):
    var source: AtomRef[Self.A]
    var policy: HydrationConflictPolicy
    var construction: EffectConstruction[Self.E, Self.R]


@fieldwise_init
struct _ImportHeld[
    A: Movable & Deinitable, E: HydrationRuntimeError, R: HasMemory
](Movable):
    var source: AtomRef[Self.A]
    var input: SharedSlot[InputCell[Self.A]]
    var incoming: StoreRevision
    var policy: HydrationConflictPolicy
    var construction: EffectConstruction[Self.E, Self.R]


@fieldwise_init
struct _RevisionCommit(Movable, UnsafeAuditedCapture):
    var state: SharedSlot[_Revision]
    var incoming: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[_Revision]]()


def _commit_revision[
    A: Movable & Deinitable
](capture: _RevisionCommit, value: A) -> Bool:
    var revision = capture.state._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=revision[].gate)):
        revision[].value = capture.incoming
    return True


def _publication_error[
    E: HydrationRuntimeError
](unused: NoneType, var error: PubSubError) -> E:
    return E.from_source(AtomRefError.publication(error^))


def _publication_memory(error: MemoryError) -> PubSubError:
    return PubSubError(PubSubError.memory_refused, error.copy())


def _committed_error[
    E: HydrationRuntimeError
](unused: NoneType, var error: AtomRegistryError) -> E:
    return E.from_source(AtomRefError.committed_without_invalidation(error^))


def _committed_memory[E: HydrationRuntimeError](error: MemoryError) -> E:
    return E.from_source(
        AtomRefError.committed_without_invalidation(
            AtomRegistryError.from_memory(error)
        )
    )


@fieldwise_init
struct _Notification[E: HydrationRuntimeError, R: HasMemory](Movable):
    var registry: AtomRegistry
    var id: Optional[AtomId]
    var revision: StoreRevision
    var forced: Bool
    var construction: EffectConstruction[Self.E, Self.R]


@fieldwise_init
struct _Imported(Movable):
    var revision: StoreRevision
    var forced: Bool
    var publication: PublishReport


def _imported(
    capture: _Imported, var unused: NoneType
) -> HydrationImportOutcome:
    return HydrationImportOutcome(
        capture.revision, capture.forced, capture.publication
    )


def _notify_import[
    E: HydrationRuntimeError, R: HasMemory
](
    owner: SharedSlot[_Notification[E, R]],
    var publication: PublishReport,
    mut env: R,
) -> Effect[HydrationImportOutcome, E, R]:
    ref capture = owner.value()
    var changed = capture.registry.changed[R](
        owner._unsafe_mut_pointer()[].id.take()
    )
    var mapped = changed^.map_error_with_storage[
        NoneType, E, _committed_error[E]
    ](capture.construction, None)
    return mapped^.map_with_storage[
        _Imported, HydrationImportOutcome, _imported
    ](
        capture.construction,
        _Imported(capture.revision, capture.forced, publication),
    )


def _import_held[
    A: Movable & Deinitable, E: HydrationRuntimeError, R: HasMemory
](
    capture: _ImportHeld[A, E, R],
    var permit: ResourceValue[PreparedSemaphorePermit],
    mut env: R,
) -> Effect[HydrationImportOutcome, E, R]:
    var pointer = capture.input._unsafe_mut_pointer()
    var value: Optional[A] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            value = pointer[].value.take()
    if not value:
        return .from_result_once_with_storage(
            capture.construction,
            .failure(E.from_hydration(HydrationError.input_consumed())),
        )
    var current = capture.source._revision_now()
    var revision = capture.incoming.value()
    if not capture.policy.is_forced() and revision <= current:
        var checked: StoreRevision
        try:
            checked = StoreRevision(current)
        except error:
            return .from_result_once_with_storage(
                capture.construction,
                .failure(E.from_hydration(HydrationError.invalid_record())),
            )
        return .from_result_once_with_storage(
            capture.construction,
            .failure(
                E.from_hydration(
                    HydrationError.stale(checked, capture.incoming)
                )
            ),
        )
    if capture.policy.is_forced() and revision <= current:
        if current == UInt64.max:
            return .from_result_once_with_storage(
                capture.construction,
                .failure(E.from_hydration(HydrationError.revision_exhausted())),
            )
        revision = current + 1
    var checked: StoreRevision
    try:
        checked = StoreRevision(revision)
    except error:
        return .from_result_once_with_storage(
            capture.construction,
            .failure(E.from_hydration(HydrationError.invalid_record())),
        )
    try:
        # Hydration commits this source's value/revision first. Registry.changed
        # addresses the current registration by ID afterwards; an old source
        # owner must not turn that postcommit failure into a rejected value.
        var changed_construction = EffectConstruction[E, R](
            capture.construction.memory().try_clone(), _committed_memory[E]
        )
        var notification = (
            capture.construction.memory()
            .reserve[_Notification[E, R]]()
            .initialize(
                _Notification[E, R](
                    capture.source.registry().try_clone(),
                    capture.source.id().try_clone(),
                    checked,
                    capture.policy.is_forced(),
                    changed_construction^,
                )
            )
            .share()
        )
        var commit = _RevisionCommit(
            capture.source._revision.try_clone(), revision
        )
        var selected = EffectConstruction[PubSubError, R](
            capture.construction.memory().try_clone(), _publication_memory
        )
        var set = capture.source._value.set_with_guard[
            _RevisionCommit, _commit_revision[A], R
        ](value.take(), commit^, selected)
        var mapped = set^.map_error_with_storage[
            NoneType, E, _publication_error[E]
        ](capture.construction, None)
        var outcome = mapped^.flat_map_with_storage[
            SharedSlot[_Notification[E, R]],
            HydrationImportOutcome,
            _notify_import[E, R],
        ](capture.construction, notification^)
        return outcome^.uninterruptible_with_storage(capture.construction)
    except error:
        return .construction_refused(capture.construction, error^)


def _apply_decoded[
    A: Movable & Deinitable, E: HydrationRuntimeError, R: HasMemory & Deinitable
](
    capture: _Apply[A, E, R], var decoded: Tuple[A, StoreRevision], mut env: R
) -> Effect[HydrationImportOutcome, E, R]:
    var value, incoming = decoded^
    try:
        var input = (
            capture.construction.memory()
            .reserve[InputCell[A]]()
            .initialize(InputCell[A](value^))
            .share()
        )
        var next = _ImportHeld[A, E, R](
            capture.source.try_clone(),
            input^,
            incoming,
            capture.policy,
            capture.construction.try_clone(),
        )
        return mutation_use_mapped[
            A,
            HydrationImportOutcome,
            E,
            R,
            _ImportHeld[A, E, R],
            _import_held[A, E, R],
            admission_error[E],
            memory_error[E],
        ](capture.source, next^, capture.construction)
    except error:
        return .construction_refused(capture.construction, error^)


def import_description[
    D: HydrationDescription, B: HydrationByteInput, R: HasMemory & Deinitable
](
    source: AtomRef[D.A],
    description: D,
    var bytes: B,
    policy: HydrationConflictPolicy,
    construction: EffectConstruction[D.Error, R],
) -> Effect[HydrationImportOutcome, D.Error, R]:
    if not source.id().equals(description.atom()):
        return .from_result_once_with_storage(
            construction,
            .failure(D.Error.from_hydration(HydrationError.wrong_atom())),
        )
    try:
        var input = (
            construction.memory()
            .reserve[InputCell[B]]()
            .initialize(InputCell[B](bytes^))
            .share()
        )
        var decode = Effect[
            Tuple[D.A, StoreRevision], D.Error, R
        ]._leaf_with_storage[_Decode[D, B], _decode[D, B, R]](
            construction, _Decode[D, B](description.try_clone(), input^)
        )
        var next = _Apply[D.A, D.Error, R](
            source.try_clone(), policy, construction.try_clone()
        )
        return decode^.flat_map_with_storage[
            _Apply[D.A, D.Error, R],
            HydrationImportOutcome,
            _apply_decoded[D.A, D.Error, R],
        ](construction, next^)
    except error:
        return .construction_refused(construction, error^)


def export_atom[
    A: Movable & Deinitable, R: HasMemory & Deinitable
](
    source: AtomRef[A],
    schema: HydrationSchema[A],
    construction: EffectConstruction[HydrationError, R],
) -> Effect[EncodingBytes, HydrationError, R]:
    return export_description[HydrationSchema[A], R](
        source, schema, construction
    )


def import_atom[
    A: Movable & Deinitable, R: HasMemory & Deinitable
](
    source: AtomRef[A],
    schema: HydrationSchema[A],
    var bytes: SharedPreparedBytes,
    policy: HydrationConflictPolicy,
    construction: EffectConstruction[HydrationError, R],
) -> Effect[HydrationImportOutcome, HydrationError, R]:
    return import_description[HydrationSchema[A], BufferedHydrationInput, R](
        source, schema, BufferedHydrationInput(bytes^), policy, construction
    )


def import_owned_atom[
    A: Movable & Deinitable, R: HasMemory & Deinitable
](
    source: AtomRef[A],
    schema: HydrationSchema[A],
    var bytes: EncodingBytes,
    policy: HydrationConflictPolicy,
    construction: EffectConstruction[HydrationError, R],
) -> Effect[HydrationImportOutcome, HydrationError, R]:
    return import_description[HydrationSchema[A], OwnedHydrationInput, R](
        source, schema, OwnedHydrationInput(bytes^), policy, construction
    )


def export_prepared_atom[
    C: PreparedHydrationCodec, R: HasMemory & Deinitable
](
    source: AtomRef[C.A],
    schema: PreparedHydrationSchema[C],
    memory: PreparedSchemaMemory,
    construction: EffectConstruction[PreparedHydrationError, R],
) -> Effect[PreparedJsonOutput, PreparedHydrationError, R]:
    var description: PreparedHydrationDescription[C]
    try:
        description = PreparedHydrationDescription[C](
            schema.try_clone(), memory.try_clone()
        )
    except error:
        return .construction_refused(construction, error^)
    return export_description[PreparedHydrationDescription[C], R](
        source, description, construction
    )


def import_prepared_atom[
    C: PreparedHydrationCodec, R: HasMemory & Deinitable
](
    source: AtomRef[C.A],
    schema: PreparedHydrationSchema[C],
    memory: PreparedSchemaMemory,
    var bytes: PreparedHydrationBytes,
    policy: HydrationConflictPolicy,
    construction: EffectConstruction[PreparedHydrationError, R],
) -> Effect[HydrationImportOutcome, PreparedHydrationError, R]:
    var description: PreparedHydrationDescription[C]
    try:
        description = PreparedHydrationDescription[C](
            schema.try_clone(), memory.try_clone()
        )
    except error:
        return .construction_refused(construction, error^)
    return import_description[
        PreparedHydrationDescription[C], PreparedHydrationInput, R
    ](source, description, PreparedHydrationInput(bytes^), policy, construction)
