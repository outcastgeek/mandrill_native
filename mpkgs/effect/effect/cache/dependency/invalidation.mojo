"""Dependency selection over the existing versioned Cache retirement engine."""
from std.utils import Variant
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, HasMemory
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...memory.buffer import PreparedValues
from ...runtime.poll import RunContext
from ..runtime import Cache
from ..shared import SharedValue
from ..capture import CacheCapture
from ..lifecycle import InvalidationCallbacks, InvalidationOperation
from .errors import DependencyCacheError
from .values import DependencyValue
from .prepared_values import PreparedDependencyValue, PreparedDependencies
from .policy import DependencyEqual


@fieldwise_init
struct _DependencyMatch[D: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var equal: DependencyEqual[Self.D]
    var dependency: Self.D

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.D]()


@fieldwise_init
struct _InvalidationCapture[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    V: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var cache: CacheCapture[Self.K, Self.V, DependencyCacheError[Self.E]]
    var predicate: Variant[SharedSlot[_DependencyMatch[Self.D]], MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.V]()
        require_owned_capture[Self.E]()


def _committed[D: Movable & Deinitable](predicate: _DependencyMatch[D]):
    pass


def _choose[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    V: Movable & Deinitable,
    matches: def(SharedValue[V], DependencyEqual[D], D) thin -> Bool,
](
    predicate: _DependencyMatch[D],
    key: K,
    var value: Optional[SharedValue[V]],
    pending: Bool,
) -> Bool:
    if pending:
        return True
    guard case .some(var retained) = value^ else:
        return True
    return matches(retained, predicate.equal, predicate.dependency)


def _factory[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    V: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    matches: def(SharedValue[V], DependencyEqual[D], D) thin -> Bool,
](
    capture: _InvalidationCapture[K, D, V, E],
    mut env: R,
    context: RunContext,
) raises MemoryError -> InvalidationOperation[K, V, DependencyCacheError[E]]:
    comptime Op = InvalidationOperation[K, V, DependencyCacheError[E]]
    var cache: Cache[K, V, DependencyCacheError[E]]
    try:
        cache = capture.cache.retain()
    except reason:
        return Op(None, failure=reason^)
    if capture.predicate.isa[MemoryError]():
        return Op(
            None,
            failure=capture.cache.index_error(
                capture.predicate[MemoryError].copy()
            ),
        )
    try:
        var callbacks = InvalidationCallbacks[
            K, V, DependencyCacheError[E]
        ].from_shared[
            _DependencyMatch[D], _choose[K, D, V, matches], _committed[D]
        ](
            capture.predicate[SharedSlot[_DependencyMatch[D]]].try_clone()
        )
        return Op(cache^, callbacks=callbacks^)
    except error:
        return Op(None, failure=capture.cache.index_error(error))


def _invalidate[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    V: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    matches: def(SharedValue[V], DependencyEqual[D], D) thin -> Bool,
](
    cache: Cache[K, V, DependencyCacheError[E]],
    equal: DependencyEqual[D],
    var dependency: D,
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[DependencyCacheError[E]], R]:
    comptime Capture = _InvalidationCapture[K, D, V, E]
    comptime Op = InvalidationOperation[K, V, DependencyCacheError[E]]
    try:
        var retained = CacheCapture[K, V, DependencyCacheError[E]].new(cache)
        var predicate: Variant[SharedSlot[_DependencyMatch[D]], MemoryError]
        try:
            var owner = (
                cache._unsafe_inner.value()
                .controls.reserve[_DependencyMatch[D]]()
                .initialize(_DependencyMatch[D](equal.try_clone(), dependency^))
                .share()
            )
            predicate = Variant[SharedSlot[_DependencyMatch[D]], MemoryError](
                owner^
            )
        except error:
            predicate = Variant[SharedSlot[_DependencyMatch[D]], MemoryError](
                error^
            )
        var capture = Capture(retained^, predicate^)
        var recipe = Effect[
            NoneType, SharedValue[DependencyCacheError[E]], R
        ].pending_reason_unclassified[
            Capture, Op, _factory[K, D, V, E, R, matches]
        ](
            capture^, construction
        )
        return recipe^.uninterruptible(construction)
    except error:
        return Effect[
            NoneType, SharedValue[DependencyCacheError[E]], R
        ].refused(error^)


def _ordinary_matches[
    A: Movable & Deinitable, D: Movable & Deinitable
](
    value: SharedValue[DependencyValue[A, D]],
    equal: DependencyEqual[D],
    dependency: D,
) -> Bool:
    def retain(
        payload: DependencyValue[A, D]
    ) -> Optional[SharedSlot[PreparedValues[D]]]:
        try:
            return payload.dependencies.try_clone()
        except:
            return None

    var retained = value.with_value(retain)
    guard case .some(var dependencies) = retained^ else:
        return True
    # Equality runs after the cache payload gate has released.
    for candidate in dependencies.value().as_span():
        if equal.equal(candidate, dependency):
            return True
    return False


def _prepared_matches[
    A: Movable & Deinitable, D: Movable & Deinitable
](
    value: SharedValue[PreparedDependencyValue[A, D]],
    equal: DependencyEqual[D],
    dependency: D,
) -> Bool:
    def retain(
        payload: PreparedDependencyValue[A, D]
    ) -> Optional[PreparedDependencies[D]]:
        try:
            return payload.dependencies.try_clone()
        except:
            return None

    var retained = value.with_value(retain)
    guard case .some(var dependencies) = retained^ else:
        return True
    for candidate in dependencies.as_span():
        if equal.equal(candidate, dependency):
            return True
    return False


def invalidate_dependency[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, DependencyValue[A, D], DependencyCacheError[E]],
    equal: DependencyEqual[D],
    var dependency: D,
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[DependencyCacheError[E]], R]:
    return _invalidate[
        K, D, DependencyValue[A, D], E, R, _ordinary_matches[A, D]
    ](cache, equal, dependency^, construction)


def invalidate_prepared_dependency[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    cache: Cache[K, PreparedDependencyValue[A, D], DependencyCacheError[E]],
    equal: DependencyEqual[D],
    var dependency: D,
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[DependencyCacheError[E]], R]:
    return _invalidate[
        K, D, PreparedDependencyValue[A, D], E, R, _prepared_matches[A, D]
    ](cache, equal, dependency^, construction)
