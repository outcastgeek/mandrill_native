"""Uniform encoded input environments retain no erased application values."""
from std.utils import Variant
from std.utils.lock import BlockingScopedLock
from .bytes import HydrationByteInput, HydrationBytesInspector
from .description import HydrationDescription
from .types import (
    HydrationConflictPolicy,
    HydrationError,
    HydrationImportOutcome,
)
from .operations import (
    InputCell,
    OwnedHydrationInput,
    BufferedHydrationInput,
    PreparedHydrationInput,
    _DecodeBytes,
    _Apply,
    _apply_decoded,
    memory_error,
)
from ..atom_ref.runtime import AtomRef
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...persistence.types import StoreRevision


struct RecordBytes(HydrationByteInput):
    var _arm: Variant[
        OwnedHydrationInput, BufferedHydrationInput, PreparedHydrationInput
    ]

    def __init__(
        out self,
        var arm: Variant[
            OwnedHydrationInput, BufferedHydrationInput, PreparedHydrationInput
        ],
    ):
        self._arm = arm^

    @staticmethod
    def owned(var bytes: EncodingBytes) -> Self:
        return Self(OwnedHydrationInput(bytes^))

    @staticmethod
    def buffer(var bytes: SharedPreparedBytes) -> Self:
        return Self(BufferedHydrationInput(bytes^))

    @staticmethod
    def prepared(var bytes: PreparedHydrationBytes) -> Self:
        return Self(PreparedHydrationInput(bytes^))

    def with_bytes[
        I: HydrationBytesInspector
    ](self, inspect: I) raises I.Error -> I.Result:
        if self._arm.isa[OwnedHydrationInput]():
            return self._arm[OwnedHydrationInput].with_bytes(inspect)
        if self._arm.isa[BufferedHydrationInput]():
            return self._arm[BufferedHydrationInput].with_bytes(inspect)
        return self._arm[PreparedHydrationInput].with_bytes(inspect)


@fieldwise_init
struct HydrationEnvironment(HasMemory):
    var frames: PreparedMemory
    var input: Optional[SharedSlot[InputCell[RecordBytes]]]
    var policy: HydrationConflictPolicy

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def try_clone(self) raises MemoryError -> Self:
        var input: Optional[SharedSlot[InputCell[RecordBytes]]] = None
        if self.input:
            input = self.input.value().try_clone()
        return Self(self.frames.try_clone(), input^, self.policy)


def project_environment[
    R: HasMemory
](
    capture: HydrationEnvironment, outer: R
) raises MemoryError -> HydrationEnvironment:
    return capture.try_clone()


def provide[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](
    var program: Effect[A, E, HydrationEnvironment],
    var environment: HydrationEnvironment,
    construction: EffectConstruction[E, R],
) -> Effect[A, E, R]:
    return program^.provide_some_with_storage[
        HydrationEnvironment, R, project_environment[R]
    ](construction, environment^)


def _decode_environment[
    D: HydrationDescription
](capture: D, mut env: HydrationEnvironment) -> Outcome[
    Tuple[D.A, StoreRevision], D.Error
]:
    if not env.input:
        return .failure(D.Error.from_hydration(HydrationError.input_consumed()))
    var pointer = env.input.value()._unsafe_mut_pointer()
    var bytes: Optional[RecordBytes] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            bytes = pointer[].value.take()
    if not bytes:
        return .failure(D.Error.from_hydration(HydrationError.input_consumed()))
    try:
        return .success(
            bytes.value().with_bytes(_DecodeBytes(Pointer(to=capture)))
        )
    except error:
        return .failure(error^)


@fieldwise_init
struct _EnvironmentApply[D: HydrationDescription](Movable):
    var source: AtomRef[Self.D.A]
    var construction: EffectConstruction[Self.D.Error, HydrationEnvironment]


def _apply_environment[
    D: HydrationDescription
](
    capture: _EnvironmentApply[D],
    var decoded: Tuple[D.A, StoreRevision],
    mut env: HydrationEnvironment,
) -> Effect[HydrationImportOutcome, D.Error, HydrationEnvironment]:
    try:
        var next = _Apply[D.A, D.Error, HydrationEnvironment](
            capture.source.try_clone(),
            env.policy,
            capture.construction.try_clone(),
        )
        return _apply_decoded[D.A, D.Error, HydrationEnvironment](
            next, decoded^, env
        )
    except error:
        return .construction_refused(capture.construction, error^)


def import_environment[
    D: HydrationDescription
](
    source: AtomRef[D.A],
    description: D,
    construction: EffectConstruction[D.Error, HydrationEnvironment],
) -> Effect[HydrationImportOutcome, D.Error, HydrationEnvironment]:
    try:
        var decode = Effect[
            Tuple[D.A, StoreRevision], D.Error, HydrationEnvironment
        ]._leaf_with_storage[D, _decode_environment[D]](
            construction, description.try_clone()
        )
        var next = _EnvironmentApply[D](
            source.try_clone(), construction.try_clone()
        )
        return decode^.flat_map_with_storage[
            _EnvironmentApply[D], HydrationImportOutcome, _apply_environment[D]
        ](construction, next^)
    except error:
        return .construction_refused(construction, error^)


from ...encoding.owned import EncodingBytes
from ...encoding.bytes import SharedPreparedBytes
from .bytes import PreparedHydrationBytes
