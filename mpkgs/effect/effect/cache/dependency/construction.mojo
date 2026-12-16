"""Dependency policies and loaders composed over the scoped Cache engine."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason, Defect
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...memory.buffer import PreparedValues
from ...runtime.max_cpu import HasMAXTaskProvider
from ...scope.owner import HasScope
from ...time.schedule import HasClock
from ..runtime import Cache, Entry, Diagnostic
from ..entry import EntryKey
from ..index import PreparedCacheIndex
from ..shared import SharedValue, PreparedSharedValueReservation
from ..construction import _BorrowedLoad, _OwnedLoad
from .errors import DependencyCacheError
from .values import DependencyValue
from .policy import (
    DependencyEqual,
    DependencyCachePolicy,
    DependencyCacheCoalescingPolicy,
)
from .runtime import DependencyCache


def memory_error[
    E: Movable & Deinitable
](error: MemoryError) -> DependencyCacheError[E]:
    return DependencyCacheError[E].memory(error.copy())


def load_error[
    E: Movable & Deinitable
](var error: E) -> DependencyCacheError[E]:
    return DependencyCacheError[E].load(error^)


def package_value[
    A: Movable & Deinitable, D: Movable & Deinitable
](
    var value: A, var dependencies: PreparedValues[D], controls: PreparedMemory
) raises MemoryError -> DependencyValue[A, D]:
    """Admit both shared owners before publishing either owned payload."""
    var payload = PreparedSharedValueReservation[A](controls)
    var identities = controls.reserve[PreparedValues[D]]()
    var owned_dependencies = identities^.initialize(dependencies^).share()
    return DependencyValue[A, D](payload^.publish(value^), owned_dependencies^)


@fieldwise_init
struct _Finish[D: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var maximum: Int
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.D]()


def finish[
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: _Finish[D], var loaded: Tuple[A, PreparedValues[D]], mut env: R
) -> Effect[DependencyValue[A, D], DependencyCacheError[E], R]:
    comptime Result = Effect[DependencyValue[A, D], DependencyCacheError[E], R]
    try:
        var controls = capture.controls.try_clone()
        var value, dependencies = loaded^
        var result: Outcome[DependencyValue[A, D], DependencyCacheError[E]]
        if len(dependencies) > capture.maximum:
            result = Outcome[
                DependencyValue[A, D], DependencyCacheError[E]
            ].failure(
                DependencyCacheError[E].dependency_capacity(
                    capture.maximum, len(dependencies)
                )
            )
        else:
            try:
                result = Outcome[
                    DependencyValue[A, D], DependencyCacheError[E]
                ].success(package_value(value^, dependencies^, env.memory()))
            except error:
                result = Outcome[
                    DependencyValue[A, D], DependencyCacheError[E]
                ].failure(memory_error[E](error))
        return Result.from_result_once[memory_error[E]](result^, controls)
    except error:
        return Result.refused(error^, memory_error[E])


@fieldwise_init
struct _WrappedLoad[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Load: def(EntryKey[K]) -> Effect[Tuple[A, PreparedValues[D]], E, R],
](
    Movable,
    UnsafeAuditedCapture,
    def(
        var EntryKey[K],
    ) -> Effect[DependencyValue[A, D], DependencyCacheError[E], R],
):
    var load: Self.Load
    var maximum: Int
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Load]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __call__(
        self, var key: EntryKey[Self.K]
    ) -> Effect[
        DependencyValue[Self.A, Self.D], DependencyCacheError[Self.E], Self.R
    ]:
        comptime Result = Effect[
            DependencyValue[Self.A, Self.D],
            DependencyCacheError[Self.E],
            Self.R,
        ]
        try:
            var controls = self.controls.try_clone()
            var retained = self.controls.try_clone()
            var source = self.load(key)
            var mapped = source^.map_error[
                DependencyCacheError[Self.E],
                load_error[Self.E],
                memory_error[Self.E],
            ](controls)
            return mapped^.bind_with[
                _Finish[Self.D],
                DependencyValue[Self.A, Self.D],
                finish[Self.A, Self.D, Self.E, Self.R],
                memory_error[Self.E],
            ](_Finish[Self.D](self.maximum, retained^), controls)
        except error:
            return Result.refused(error^, memory_error[Self.E])


@fieldwise_init
struct _Facade[D: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var equal: DependencyEqual[Self.D]
    var maximum: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.D]()


def wrap_cache[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](
    capture: _Facade[D],
    var outcome: Exit[
        Cache[K, DependencyValue[A, D], DependencyCacheError[E]],
        SharedValue[DependencyCacheError[E]],
    ],
) -> Exit[DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]]]:
    comptime Result = Exit[
        DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]]
    ]
    var cache: Cache[K, DependencyValue[A, D], DependencyCacheError[E]]
    try:
        cache = outcome^.take()
    except reason:
        return Result.failure(reason^)
    try:
        var equal = capture.equal.try_clone()
        return Result.success(
            DependencyCache[K, D, A, E](cache^, equal^, capture.maximum)
        )
    except error:
        try:
            var mapper = cache.memory_mapper()
            return Result.failure(mapper.reason(error))
        except retention_error:
            return Result.failure(
                FailureReason[SharedValue[DependencyCacheError[E]]].defected(
                    Defect.from_memory(error)
                )
            )


def make[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(K) -> Effect[Tuple[A, PreparedValues[D]], E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var policy: DependencyCachePolicy[K, D, A, E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[
    DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
] where (
    R.E == SharedValue[DependencyCacheError[E]]
):
    comptime Result = Effect[
        DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
    ]
    try:
        var config, options, equal, maximum = policy^.into_cache_parts(
            construction
        )
        var owner = construction.reserve[Load]().initialize(load^).share()
        var adapted = _BorrowedLoad[
            K, Tuple[A, PreparedValues[D]], E, BusinessR, Load
        ](owner^)
        var wrapped = _WrappedLoad[K, D, A, E, BusinessR, type_of(adapted)](
            adapted^, maximum, construction.try_clone()
        )
        var cache = Cache[
            K, DependencyValue[A, D], DependencyCacheError[E]
        ].make_with_shared_key[
            Services,
            BusinessR,
            R,
            type_of(wrapped),
            make_services,
            make_business,
        ](
            config^, options^, wrapped^, construction
        )
        return cache^.fold_exit_with_unclassified[
            _Facade[D], DependencyCache[K, D, A, E], wrap_cache[K, D, A, E]
        ](_Facade[D](equal^, maximum), construction)
    except error:
        return Result.refused(error^)


def make_with_shared_key[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var EntryKey[K]) -> Effect[
        Tuple[A, PreparedValues[D]], E, BusinessR
    ],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var policy: DependencyCachePolicy[K, D, A, E],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[
    DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
] where (
    R.E == SharedValue[DependencyCacheError[E]]
):
    comptime Result = Effect[
        DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
    ]
    try:
        var config, options, equal, maximum = policy^.into_cache_parts(
            construction
        )
        var owner = construction.reserve[Load]().initialize(load^).share()
        var adapted = _OwnedLoad[
            K, Tuple[A, PreparedValues[D]], E, BusinessR, Load
        ](owner^, construction.try_clone())
        var wrapped = _WrappedLoad[K, D, A, E, BusinessR, type_of(adapted)](
            adapted^, maximum, construction.try_clone()
        )
        var cache = Cache[
            K, DependencyValue[A, D], DependencyCacheError[E]
        ].make_with_shared_key[
            Services,
            BusinessR,
            R,
            type_of(wrapped),
            make_services,
            make_business,
        ](
            config^, options^, wrapped^, construction
        )
        return cache^.fold_exit_with_unclassified[
            _Facade[D], DependencyCache[K, D, A, E], wrap_cache[K, D, A, E]
        ](_Facade[D](equal^, maximum), construction)
    except error:
        return Result.refused(error^)


def make_with_prepared_index[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var EntryKey[K]) -> Effect[
        Tuple[A, PreparedValues[D]], E, BusinessR
    ],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var policy: DependencyCachePolicy[K, D, A, E],
    var index: PreparedCacheIndex[
        Entry[K, DependencyValue[A, D], DependencyCacheError[E]],
        Diagnostic[K, DependencyValue[A, D], DependencyCacheError[E]],
    ],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[
    DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
] where (
    R.E == SharedValue[DependencyCacheError[E]]
):
    comptime Result = Effect[
        DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
    ]
    try:
        var config, options, equal, maximum = policy^.into_cache_parts(
            construction
        )
        var owner = construction.reserve[Load]().initialize(load^).share()
        var adapted = _OwnedLoad[
            K, Tuple[A, PreparedValues[D]], E, BusinessR, Load
        ](owner^, construction.try_clone())
        var wrapped = _WrappedLoad[K, D, A, E, BusinessR, type_of(adapted)](
            adapted^, maximum, construction.try_clone()
        )
        var cache = Cache[
            K, DependencyValue[A, D], DependencyCacheError[E]
        ].make_with_prepared_index[
            Services,
            BusinessR,
            R,
            type_of(wrapped),
            make_services,
            make_business,
            type_of(memory_error[E]),
        ](
            config^, options^, index^, memory_error[E], wrapped^, construction
        )
        return cache^.fold_exit_with_unclassified[
            _Facade[D], DependencyCache[K, D, A, E], wrap_cache[K, D, A, E]
        ](_Facade[D](equal^, maximum), construction)
    except error:
        return Result.refused(error^)


def make_coalescing[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(K) -> Effect[Tuple[A, PreparedValues[D]], E, BusinessR],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var policy: DependencyCacheCoalescingPolicy[K, D],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[
    DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
] where (
    R.E == SharedValue[DependencyCacheError[E]]
):
    comptime Result = Effect[
        DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
    ]
    try:
        var config, options, equal, maximum = policy^.into_cache_parts[A, E](
            construction
        )
        var owner = construction.reserve[Load]().initialize(load^).share()
        var adapted = _BorrowedLoad[
            K, Tuple[A, PreparedValues[D]], E, BusinessR, Load
        ](owner^)
        var wrapped = _WrappedLoad[K, D, A, E, BusinessR, type_of(adapted)](
            adapted^, maximum, construction.try_clone()
        )
        var cache = Cache[
            K, DependencyValue[A, D], DependencyCacheError[E]
        ].make_with_shared_key[
            Services,
            BusinessR,
            R,
            type_of(wrapped),
            make_services,
            make_business,
        ](
            config^, options^, wrapped^, construction
        )
        return cache^.fold_exit_with_unclassified[
            _Facade[D], DependencyCache[K, D, A, E], wrap_cache[K, D, A, E]
        ](_Facade[D](equal^, maximum), construction)
    except error:
        return Result.refused(error^)


def make_coalescing_with_shared_key[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var EntryKey[K]) -> Effect[
        Tuple[A, PreparedValues[D]], E, BusinessR
    ],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var policy: DependencyCacheCoalescingPolicy[K, D],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[
    DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
] where (
    R.E == SharedValue[DependencyCacheError[E]]
):
    comptime Result = Effect[
        DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
    ]
    try:
        var config, options, equal, maximum = policy^.into_cache_parts[A, E](
            construction
        )
        var owner = construction.reserve[Load]().initialize(load^).share()
        var adapted = _OwnedLoad[
            K, Tuple[A, PreparedValues[D]], E, BusinessR, Load
        ](owner^, construction.try_clone())
        var wrapped = _WrappedLoad[K, D, A, E, BusinessR, type_of(adapted)](
            adapted^, maximum, construction.try_clone()
        )
        var cache = Cache[
            K, DependencyValue[A, D], DependencyCacheError[E]
        ].make_with_shared_key[
            Services,
            BusinessR,
            R,
            type_of(wrapped),
            make_services,
            make_business,
        ](
            config^, options^, wrapped^, construction
        )
        return cache^.fold_exit_with_unclassified[
            _Facade[D], DependencyCache[K, D, A, E], wrap_cache[K, D, A, E]
        ](_Facade[D](equal^, maximum), construction)
    except error:
        return Result.refused(error^)


def make_coalescing_with_prepared_index[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    R: HasMemory & HasScope,
    Load: def(var EntryKey[K]) -> Effect[
        Tuple[A, PreparedValues[D]], E, BusinessR
    ],
    make_services: def(R) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
](
    var policy: DependencyCacheCoalescingPolicy[K, D],
    var index: PreparedCacheIndex[
        Entry[K, DependencyValue[A, D], DependencyCacheError[E]],
        Diagnostic[K, DependencyValue[A, D], DependencyCacheError[E]],
    ],
    var load: Load,
    mut construction: PreparedMemory,
) -> Effect[
    DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
] where (
    R.E == SharedValue[DependencyCacheError[E]]
):
    comptime Result = Effect[
        DependencyCache[K, D, A, E], SharedValue[DependencyCacheError[E]], R
    ]
    try:
        var config, options, equal, maximum = policy^.into_cache_parts[A, E](
            construction
        )
        var owner = construction.reserve[Load]().initialize(load^).share()
        var adapted = _OwnedLoad[
            K, Tuple[A, PreparedValues[D]], E, BusinessR, Load
        ](owner^, construction.try_clone())
        var wrapped = _WrappedLoad[K, D, A, E, BusinessR, type_of(adapted)](
            adapted^, maximum, construction.try_clone()
        )
        var cache = Cache[
            K, DependencyValue[A, D], DependencyCacheError[E]
        ].make_with_prepared_index[
            Services,
            BusinessR,
            R,
            type_of(wrapped),
            make_services,
            make_business,
            type_of(memory_error[E]),
        ](
            config^, options^, index^, memory_error[E], wrapped^, construction
        )
        return cache^.fold_exit_with_unclassified[
            _Facade[D], DependencyCache[K, D, A, E], wrap_cache[K, D, A, E]
        ](_Facade[D](equal^, maximum), construction)
    except error:
        return Result.refused(error^)
