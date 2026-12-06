"""Tracked source and derived reads over the existing graph and scope bindings."""
from .observations import AtomReadContext
from .runtime import AtomRef, memory_error, admission_error
from .errors import AtomRefError, AtomDependencyError
from .mutation import _Release, _release
from ..registry.identity import AtomId
from ..registry.runtime import AtomRegistry
from ..atom.runtime import Atom
from ..atom.errors import AtomError
from ..async_result import AsyncResult
from ...cache.shared import SharedValue
from ...cache.observation import clone_observed
from ...concurrent.pub_sub import PayloadView
from ...concurrent.semaphore import PreparedSemaphorePermit, PositiveWeight
from ...core.computation import Effect, EffectConstruction, Exit, HasMemory
from ...core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Refusal,
    ProviderFailure,
    Finalization,
    Interrupted,
    _Failure,
)
from ...core.defect import Defect
from ...memory.cleanup import PreparedCleanupReservation
from ...memory.storage import PreparedMemory, MemoryError
from ...scope.resource import ResourceBinding
from ...scope.owner import ResourceValue


@fieldwise_init
struct _Tracked[A: Movable & Deinitable](Movable):
    var source: AtomRef[Self.A]
    var context: AtomReadContext
    var controls: PreparedMemory


def _version[
    A: Movable & Deinitable, R: HasMemory
](capture: _Tracked[A], mut env: R) -> Outcome[UInt64, AtomRefError]:
    try:
        return .success(
            capture.source.registry().dependency_version(
                capture.source.id(), capture.source._owner
            )
        )
    except error:
        return .failure(AtomRefError.registry(error^))


@fieldwise_init
struct _Remember(Movable):
    var context: AtomReadContext
    var id: AtomId
    var version: UInt64


def _remember[
    A: Movable & Deinitable
](capture: _Remember, var value: PayloadView[A]) -> Exit[
    PayloadView[A], AtomRefError
]:
    try:
        capture.context.remember(capture.id, capture.version)
        return .success(value^)
    except error:
        return .failure(.expected(AtomRefError.memory(error)))


def _read_value[
    A: Movable & Deinitable, R: HasMemory
](capture: _Tracked[A], var version: UInt64, mut env: R) -> Effect[
    PayloadView[A], AtomRefError, R
]:
    try:
        var memory = capture.controls.try_clone()
        var remembered = _Remember(
            capture.context.try_clone(),
            capture.source.id().try_clone(),
            version,
        )
        var read = capture.source.read[R](memory)
        return read^.fold_exit_with[
            _Remember,
            PayloadView[A],
            AtomRefError,
            _remember_exit[A],
            memory_error,
        ](remembered^, memory)
    except error:
        return .refused(error^, memory_error)


def _remember_exit[
    A: Movable & Deinitable
](capture: _Remember, var result: Exit[PayloadView[A], AtomRefError]) -> Exit[
    PayloadView[A], AtomRefError
]:
    try:
        return _remember[A](capture, result^.take())
    except reason:
        return .failure(reason^)


def _tracked[
    A: Movable & Deinitable, R: HasMemory
](
    capture: _Tracked[A],
    var permit: ResourceValue[PreparedSemaphorePermit],
    mut env: R,
) -> Effect[PayloadView[A], AtomRefError, R]:
    try:
        var memory = capture.controls.try_clone()
        var next = _Tracked[A](
            capture.source.try_clone(),
            capture.context.try_clone(),
            memory.try_clone(),
        )
        var version = Effect[UInt64, AtomRefError, R].leaf[
            _Tracked[A], _version[A, R], memory_error
        ](
            _Tracked[A](
                capture.source.try_clone(),
                capture.context.try_clone(),
                memory.try_clone(),
            ),
            memory,
        )
        return version^.bind_with[
            _Tracked[A], PayloadView[A], _read_value[A, R], memory_error
        ](next^, memory)
    except error:
        return .refused(error^, memory_error)


def read_source[
    A: Movable & Deinitable, R: HasMemory & Deinitable
](
    context: AtomReadContext,
    source: AtomRef[A],
    mut construction: PreparedMemory,
) -> Effect[PayloadView[A], AtomRefError, R]:
    if not context.registry().same_instance(source.registry()):
        return .fail_once[memory_error](
            AtomRefError.foreign_registry(), construction
        )
    var weight: PositiveWeight
    try:
        weight = PositiveWeight(1)
    except error:
        return .fail_once[memory_error](
            AtomRefError.admission(error^), construction
        )
    try:
        var captured = _Tracked[A](
            source.try_clone(), context.try_clone(), construction.try_clone()
        )
        var acquire = source.mutation().acquire[R](weight, construction)
        var mapped = acquire^.map_error_with[
            NoneType, AtomRefError, admission_error, memory_error
        ](None, construction)
        var binding = ResourceBinding[
            NoneType,
            PreparedSemaphorePermit,
            AtomRefError,
            R,
            _Release,
            _release,
        ].new(mapped^, None, construction)
        if source._execution:
            var selected = EffectConstruction[AtomRefError, R](
                construction.try_clone(), memory_error
            )
            return binding.use_with_storage[
                _Tracked[A], PayloadView[A], _tracked[A, R]
            ](selected, captured^, source._execution.value().try_clone())
        return binding.use_with[
            _Tracked[A], PayloadView[A], _tracked[A, R], memory_error
        ](captured^, construction)
    except error:
        return .refused(error^, memory_error)


def dependency_memory[
    E: Movable & Deinitable
](error: MemoryError) -> AtomDependencyError[E]:
    return .read(AtomError[E].memory(error))


def dependency_read[
    E: Movable & Deinitable
](unused: NoneType, var error: AtomError[E]) -> AtomDependencyError[E]:
    return .read(error^)


@fieldwise_init
struct _DerivedVersion[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable):
    var context: AtomReadContext
    var atom: Atom[Self.A, Self.E, Self.R]
    var registry: AtomRegistry
    var controls: PreparedMemory


def _derived_version[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _DerivedVersion[A, E, R], mut env: R) -> Outcome[
    UInt64, AtomDependencyError[E]
]:
    try:
        return .success(
            capture.registry.dependency_version(
                capture.atom.id(), capture.atom.registration_owner()
            )
        )
    except error:
        return .failure(AtomDependencyError[E].unavailable())


def _observed[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _DerivedVersion[A, E, R], var version: UInt64, mut env: R) -> Effect[
    SharedValue[A], AtomDependencyError[E], R
]:
    try:
        var memory = capture.controls.try_clone()
        capture.context.remember(capture.atom.id(), version)
        var read = capture.atom.read(memory)
        var mapped = read^.map_error_with[
            NoneType,
            AtomDependencyError[E],
            dependency_read[E],
            dependency_memory[E],
        ](None, memory)
        return mapped^.fold_exit_with[
            PreparedMemory,
            SharedValue[A],
            AtomDependencyError[E],
            _outcome[A, E],
            dependency_memory[E],
        ](memory.try_clone(), memory)
    except error:
        return .refused(error^, dependency_memory[E])


def _outcome[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    memory: PreparedMemory,
    var result: Exit[
        PayloadView[AsyncResult[A, AtomError[E]]], AtomDependencyError[E]
    ],
) -> Exit[SharedValue[A], AtomDependencyError[E]]:
    var status: Optional[PayloadView[AsyncResult[A, AtomError[E]]]] = None
    try:
        status = result^.take()
    except reason:
        return .failure(reason^)
    var observed = status.value().value().outcome()
    if not observed:
        return .failure(.expected(AtomDependencyError[E].unavailable()))
    var value: Exit[SharedValue[A], SharedValue[AtomError[E]]]
    try:
        var cleanup: Optional[
            PreparedCleanupReservation[SharedValue[AtomError[E]]]
        ] = None
        value = clone_observed(observed.value()[], False, cleanup, memory)
    except error:
        return .failure(.expected(dependency_memory[E](error)))
    try:
        return .success(value^.take())
    except reason:
        var primary: PrimaryOutcome[SharedValue[AtomError[E]]]
        try:
            primary = reason^.into_primary()
        except compound:
            return .failure(
                .expected(AtomDependencyError[E].finalization_failed(compound^))
            )
        var mapped = primary^.map_error[AtomDependencyError[E], _failed[E]]()
        # A FailureReason cannot yield a successful PrimaryOutcome. This moves
        # the complete classified owner rather than extracting a middle field.
        var owned_reason = mapped^.into_reason()
        var classified = owned_reason.take()
        try:
            var defect = classified^.take_defect()
            return .failure(.expected(AtomDependencyError[E].defect(defect^)))
        except remaining:
            if remaining.is_interrupted():
                return .failure(.expected(AtomDependencyError[E].interrupted()))
            return .failure(remaining^)


def _failed[
    E: Movable & Deinitable
](var error: SharedValue[AtomError[E]]) -> AtomDependencyError[E]:
    return .failed(error^)


def read_derived[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    context: AtomReadContext,
    atom: Atom[A, E, R],
    mut construction: PreparedMemory,
) -> Effect[SharedValue[A], AtomDependencyError[E], R]:
    if not context.registry().same_instance(atom.registry()):
        return .fail_once[dependency_memory[E]](
            AtomDependencyError[E].foreign_registry(), construction
        )
    try:
        var capture = _DerivedVersion[A, E, R](
            context.try_clone(),
            atom.try_clone(),
            context.registry().try_clone(),
            construction.try_clone(),
        )
        var continuation = _DerivedVersion[A, E, R](
            context.try_clone(),
            atom.try_clone(),
            context.registry().try_clone(),
            construction.try_clone(),
        )
        var version = Effect[UInt64, AtomDependencyError[E], R].leaf[
            _DerivedVersion[A, E, R],
            _derived_version[A, E, R],
            dependency_memory[E],
        ](capture^, construction)
        return version^.bind_with[
            _DerivedVersion[A, E, R],
            SharedValue[A],
            _observed[A, E, R],
            dependency_memory[E],
        ](continuation^, construction)
    except error:
        return .refused(error^, dependency_memory[E])
