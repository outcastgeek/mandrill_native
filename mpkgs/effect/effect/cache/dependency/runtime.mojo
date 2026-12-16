"""Dependency payload views over the existing scoped keyed cache."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from ...runtime.max_cpu import HasMAXTaskProvider
from ...time.schedule import HasClock
from ...scope.owner import HasScope
from ...pool.resource import PoolEndStatus
from ..runtime import Cache
from ..shared import SharedValue
from ..errors import CacheMemoryMapper
from ..config import CacheLookup, CacheObservation
from ..entry import EntryKey
from ..storage import PreparedCacheIndex
from ..lookup import LookupKey, get_key, try_get_key, _observed
from .errors import DependencyCacheError
from .values import DependencyValue
from .policy import (
    DependencyEqual,
    DependencyCachePolicy,
    DependencyCacheCoalescingPolicy,
)
import effect.cache.dependency.construction as _construction
import effect.cache.dependency.invalidation as _invalidation


def _project_exit[
    Source: Movable & Deinitable,
    Result: Movable & Deinitable,
    E: Movable & Deinitable,
    project: def(CacheMemoryMapper[E], var Source) thin -> Outcome[
        Result, FailureReason[SharedValue[E]]
    ],
](
    errors: CacheMemoryMapper[E], var source: Exit[Source, SharedValue[E]]
) -> Exit[Result, SharedValue[E]]:
    try:
        return project(errors, source^.take())
    except reason:
        return Exit[Result, SharedValue[E]].failure(reason^)


def project_effect[
    Source: Movable & Deinitable,
    Result: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    project: def(CacheMemoryMapper[E], var Source) thin -> Outcome[
        Result, FailureReason[SharedValue[E]]
    ],
](
    var source: Effect[Source, SharedValue[E], R],
    var errors: CacheMemoryMapper[E],
    mut construction: PreparedMemory,
) -> Effect[Result, SharedValue[E], R]:
    return source^.fold_exit_with_unclassified[
        CacheMemoryMapper[E], Result, _project_exit[Source, Result, E, project]
    ](errors^, construction)


def project_get[
    K: Movable & Deinitable,
    Payload: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
    project: def(
        CacheMemoryMapper[E], var CacheLookup[Payload]
    ) thin -> Outcome[B, FailureReason[SharedValue[E]]],
](
    cache: Cache[K, Payload, E],
    var key: LookupKey[K],
    mut construction: PreparedMemory,
) -> Effect[B, SharedValue[E], R]:
    try:
        var errors = cache.memory_mapper()
        var source = get_key[
            K, Payload, E, CacheLookup[Payload], R, _observed[Payload]
        ](cache, key^, construction)
        return project_effect[CacheLookup[Payload], B, E, R, project](
            source^, errors^, construction
        )
    except error:
        return Effect[B, SharedValue[E], R].refused(error^)


def project_try_get[
    K: Movable & Deinitable,
    Payload: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
    project: def(
        CacheMemoryMapper[E], var Optional[SharedValue[Payload]]
    ) thin -> Outcome[B, FailureReason[SharedValue[E]]],
](
    cache: Cache[K, Payload, E],
    var key: LookupKey[K],
    mut construction: PreparedMemory,
) -> Effect[B, SharedValue[E], R]:
    try:
        var errors = cache.memory_mapper()
        var source = try_get_key[K, Payload, E, R](cache, key^, construction)
        return project_effect[Optional[SharedValue[Payload]], B, E, R, project](
            source^, errors^, construction
        )
    except error:
        return Effect[B, SharedValue[E], R].refused(error^)


comptime PreparedDependencyCacheIndex[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
] = PreparedCacheIndex[K, DependencyValue[A, D], DependencyCacheError[E]]


struct DependencyCache[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime Error = DependencyCacheError[Self.E]
    comptime Payload = DependencyValue[Self.A, Self.D]
    var cache: Cache[Self.K, Self.Payload, Self.Error]
    var equal: DependencyEqual[Self.D]
    var maximum_dependencies: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var cache: Cache[Self.K, Self.Payload, Self.Error],
        var equal: DependencyEqual[Self.D],
        maximum_dependencies: Int,
    ):
        self.cache = cache^
        self.equal = equal^
        self.maximum_dependencies = maximum_dependencies

    @staticmethod
    def make[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(Self.K) -> Effect[
            Tuple[Self.A, PreparedValues[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: DependencyCachePolicy[Self.K, Self.D, Self.A, Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        return _construction.make[
            Self.K,
            Self.D,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](policy^, load^, construction)

    @staticmethod
    def make_with_shared_key[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[
            Tuple[Self.A, PreparedValues[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: DependencyCachePolicy[Self.K, Self.D, Self.A, Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        return _construction.make_with_shared_key[
            Self.K,
            Self.D,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](policy^, load^, construction)

    @staticmethod
    def make_with_prepared_index[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[
            Tuple[Self.A, PreparedValues[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: DependencyCachePolicy[Self.K, Self.D, Self.A, Self.E],
        var index: PreparedDependencyCacheIndex[Self.K, Self.D, Self.A, Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        return _construction.make_with_prepared_index[
            Self.K,
            Self.D,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](policy^, index^, load^, construction)

    @staticmethod
    def make_coalescing[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(Self.K) -> Effect[
            Tuple[Self.A, PreparedValues[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: DependencyCacheCoalescingPolicy[Self.K, Self.D],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        return _construction.make_coalescing[
            Self.K,
            Self.D,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](policy^, load^, construction)

    @staticmethod
    def make_coalescing_with_shared_key[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[
            Tuple[Self.A, PreparedValues[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: DependencyCacheCoalescingPolicy[Self.K, Self.D],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        return _construction.make_coalescing_with_shared_key[
            Self.K,
            Self.D,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](policy^, load^, construction)

    @staticmethod
    def make_coalescing_with_prepared_index[
        Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
        BusinessR: HasMemory & Deinitable,
        R: HasMemory & HasScope,
        Load: def(var EntryKey[Self.K]) -> Effect[
            Tuple[Self.A, PreparedValues[Self.D]], Self.E, BusinessR
        ],
        make_services: def(R) thin raises MemoryError -> Services,
        make_business: def(Services) thin raises MemoryError -> BusinessR,
    ](
        var policy: DependencyCacheCoalescingPolicy[Self.K, Self.D],
        var index: PreparedDependencyCacheIndex[Self.K, Self.D, Self.A, Self.E],
        var load: Load,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SharedValue[Self.Error], R] where (
        R.E == SharedValue[Self.Error]
    ):
        return _construction.make_coalescing_with_prepared_index[
            Self.K,
            Self.D,
            Self.A,
            Self.E,
            Services,
            BusinessR,
            R,
            Load,
            make_services,
            make_business,
        ](policy^, index^, load^, construction)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.cache.try_clone(),
            self.equal.try_clone(),
            self.maximum_dependencies,
        )

    @staticmethod
    def _clone_payload(
        payload: Self.Payload,
    ) -> Outcome[SharedValue[Self.A], MemoryError]:
        try:
            return Outcome[SharedValue[Self.A], MemoryError].success(
                payload.value.try_clone()
            )
        except error:
            return Outcome[SharedValue[Self.A], MemoryError].failure(error^)

    @staticmethod
    def _observed(
        errors: CacheMemoryMapper[Self.Error],
        var lookup: CacheLookup[Self.Payload],
    ) -> Outcome[CacheLookup[Self.A], FailureReason[SharedValue[Self.Error]]]:
        var projected = lookup.value.with_value(Self._clone_payload)
        try:
            return Outcome[
                CacheLookup[Self.A], FailureReason[SharedValue[Self.Error]]
            ].success(
                CacheLookup[Self.A](projected^.take(), lookup.observation)
            )
        except error:
            return Outcome[
                CacheLookup[Self.A], FailureReason[SharedValue[Self.Error]]
            ].failure(errors.reason(error))

    @staticmethod
    def _value(
        errors: CacheMemoryMapper[Self.Error],
        var lookup: CacheLookup[Self.Payload],
    ) -> Outcome[SharedValue[Self.A], FailureReason[SharedValue[Self.Error]]]:
        var projected = lookup.value.with_value(Self._clone_payload)
        try:
            return Outcome[
                SharedValue[Self.A], FailureReason[SharedValue[Self.Error]]
            ].success(projected^.take())
        except error:
            return Outcome[
                SharedValue[Self.A], FailureReason[SharedValue[Self.Error]]
            ].failure(errors.reason(error))

    @staticmethod
    def _optional(
        errors: CacheMemoryMapper[Self.Error],
        var source: Optional[SharedValue[Self.Payload]],
    ) -> Outcome[
        Optional[SharedValue[Self.A]], FailureReason[SharedValue[Self.Error]]
    ]:
        if not source:
            return Outcome[
                Optional[SharedValue[Self.A]],
                FailureReason[SharedValue[Self.Error]],
            ].success(None)
        var projected = Self._value(
            errors,
            CacheLookup[Self.Payload](
                source.take(), CacheObservation(CacheObservation.Retained)
            ),
        )
        try:
            return Outcome[
                Optional[SharedValue[Self.A]],
                FailureReason[SharedValue[Self.Error]],
            ].success(Optional(projected^.take()))
        except reason:
            return Outcome[
                Optional[SharedValue[Self.A]],
                FailureReason[SharedValue[Self.Error]],
            ].failure(reason^)

    def get_observed[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        CacheLookup[Self.A], SharedValue[Self.Error], R
    ]:
        return project_get[
            Self.K,
            Self.Payload,
            Self.Error,
            CacheLookup[Self.A],
            R,
            Self._observed,
        ](
            self.cache,
            LookupKey[Self.K].for_cache(self.cache, key^),
            construction,
        )

    def get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        SharedValue[Self.A], SharedValue[Self.Error], R
    ]:
        return project_get[
            Self.K,
            Self.Payload,
            Self.Error,
            SharedValue[Self.A],
            R,
            Self._value,
        ](
            self.cache,
            LookupKey[Self.K].for_cache(self.cache, key^),
            construction,
        )

    def try_get[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        Optional[SharedValue[Self.A]], SharedValue[Self.Error], R
    ]:
        return project_try_get[
            Self.K,
            Self.Payload,
            Self.Error,
            Optional[SharedValue[Self.A]],
            R,
            Self._optional,
        ](
            self.cache,
            LookupKey[Self.K].for_cache(self.cache, key^),
            construction,
        )

    def set[
        R: HasMemory
    ](
        self,
        var key: Self.K,
        var value: Self.A,
        var dependencies: PreparedValues[Self.D],
        mut construction: PreparedMemory,
    ) -> Effect[NoneType, SharedValue[Self.Error], R]:
        var reason: FailureReason[SharedValue[Self.Error]]
        try:
            if len(dependencies) > self.maximum_dependencies:
                var error = self.cache.share_expected_error(
                    Self.Error.dependency_capacity(
                        self.maximum_dependencies, len(dependencies)
                    )
                )
                reason = FailureReason[SharedValue[Self.Error]].expected(error^)
            else:
                var payload = _construction.package_value[Self.A, Self.D](
                    value^,
                    dependencies^,
                    self.cache._unsafe_inner.value().controls,
                )
                return self.cache.set[R](key^, payload^, construction)
        except error:
            reason = self.cache.index_error(error)
        return Effect[
            NoneType, SharedValue[Self.Error], R
        ].from_exit_once_unclassified(
            Exit[NoneType, SharedValue[Self.Error]].failure(reason^),
            construction,
        )

    def invalidate[
        R: HasMemory
    ](self, var key: Self.K, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.Error], R
    ]:
        return self.cache.invalidate[R](key^, construction)

    def invalidate_dependency[
        R: HasMemory
    ](self, var dependency: Self.D, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.Error], R
    ]:
        return _invalidation.invalidate_dependency[
            Self.K, Self.D, Self.A, Self.E, R
        ](self.cache, self.equal, dependency^, construction)

    def clear[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        NoneType, SharedValue[Self.Error], R
    ]:
        return self.cache.clear[R](construction)

    def shutdown[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        PoolEndStatus, SharedValue[Self.Error], R
    ]:
        return self.cache.shutdown[R](construction)
