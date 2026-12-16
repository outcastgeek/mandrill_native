"""Weak association setup over the existing scoped Cache constructors."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, HasMemory, Exit
from ...core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot, SlotPool
from ...memory.buffer import PreparedValues
from ...runtime.poll import PendingOperation, RunContext
from ...runtime.max_cpu import HasMAXTaskProvider
from ...scope.owner import HasScope, ScopeOwner
from ...time.schedule import HasClock
from ..runtime import Cache
from ..entry import EntryKey
from ..prepared import CacheKey
from ..shared import SharedValue
from ..config import CacheConfig, CacheOptions
from ..policy import CachePolicy, CacheCapacity, CacheTtl, CacheAdmission
from ..errors import CacheMemoryMapper, PreparedCacheRefusals
from ..loader_layout import CacheLoaderDemand
from ..construction import prepared_loader_demand_for
from .values import Key, StrongEntry, WeakEnvironment
from .associations import Association, Associations
from .storage import PreparedWeakCacheStorage
from .runtime import WeakCache


def _make_business[
    Services: HasMemory
](services: Services) raises MemoryError -> WeakEnvironment:
    return WeakEnvironment(services.memory().try_clone())


def _load[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](key: Key[K, A, E], controls: PreparedMemory) -> Effect[A, E, WeakEnvironment]:
    var source = key.take_load()
    if source:
        return source.take()
    var memory: PreparedMemory
    try:
        memory = controls.try_clone()
    except error:
        return Effect[A, E, WeakEnvironment].refused(error^)
    return Effect[A, E, WeakEnvironment].from_exit_once_unclassified(
        Exit[A, E].failure(
            FailureReason[E].defected(
                Defect.library(LibraryDefect.WeakCacheLoadConsumed)
            )
        ),
        memory,
    )


@fieldwise_init
struct _OrdinaryLoad[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    Movable,
    UnsafeAuditedCapture,
    def(var EntryKey[Key[K, A, E]]) -> Effect[A, E, WeakEnvironment],
):
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __call__(
        self, var key: EntryKey[Key[Self.K, Self.A, Self.E]]
    ) -> Effect[Self.A, Self.E, WeakEnvironment]:
        return _load(key.value(), self.controls)


@fieldwise_init
struct _PreparedLoad[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](
    Movable,
    UnsafeAuditedCapture,
    def(var CacheKey[Key[K, A, E]]) -> Effect[A, E, WeakEnvironment],
):
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __call__(
        self, var key: CacheKey[Key[Self.K, Self.A, Self.E]]
    ) -> Effect[Self.A, Self.E, WeakEnvironment]:
        return _load(key.value(), self.controls)


def loader_demand_for[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
]() -> CacheLoaderDemand:
    """Return the canonical typed producer demand without constructing services.
    """
    return prepared_loader_demand_for[
        Key[K, A, E],
        A,
        E,
        Services,
        WeakEnvironment,
        _PreparedLoad[K, A, E],
        _make_business[Services],
    ]()


def _equal[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](left: Key[K, A, E], right: Key[K, A, E]) -> Bool:
    return left.equals(right)


def _keep[E: Movable & Deinitable](error: E) -> Bool:
    return False


def _config[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
]() -> CacheConfig[Key[K, A, E], E]:
    return CacheConfig[Key[K, A, E], E](
        CachePolicy[Key[K, A, E], E].functions(
            CacheCapacity.no_retention(), _equal[K, A, E], _keep[E]
        ),
        None,
    )


@fieldwise_init
struct _TypedMapper[E: Movable & Deinitable, Mapper: def(MemoryError) -> E](
    Movable, UnsafeAuditedCapture, def(MemoryError) -> E
):
    var owner: SharedSlot[Self.Mapper]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Mapper]()
        require_owned_capture[Self.E]()

    def __call__(self, error: MemoryError) -> Self.E:
        return self.owner.value()(error)


def _active[
    E: Movable & Deinitable, Mapper: def(MemoryError) -> E
](owner: SharedSlot[Mapper]) -> E:
    return owner.value()(MemoryError(MemoryError.NoSlot))


@fieldwise_init
struct _Parts[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var entries: Associations[Self.K, Self.A, Self.E]
    var mapper: CacheMemoryMapper[Self.E]
    var retirement: Optional[
        SlotPool[PreparedValues[StrongEntry[Self.K, Self.A, Self.E]]]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def take_parts(
        deinit self,
    ) -> Tuple[
        Associations[Self.K, Self.A, Self.E],
        CacheMemoryMapper[Self.E],
        Optional[SlotPool[PreparedValues[StrongEntry[Self.K, Self.A, Self.E]]]],
    ]:
        return self.entries^, self.mapper^, self.retirement^


struct _IndexBox[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var parts: Optional[_Parts[Self.K, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Parts[Self.K, Self.A, Self.E].audit_capture()

    def __init__(out self, var parts: _Parts[Self.K, Self.A, Self.E]):
        self.gate = BlockingSpinLock()
        self.parts = parts^

    def take(mut self) raises MemoryError -> _Parts[Self.K, Self.A, Self.E]:
        with BlockingScopedLock(self.gate):
            if self.parts:
                return self.parts.take()
        raise MemoryError(MemoryError.ConstructionAlreadyClaimed)


@fieldwise_init
struct _Install[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var box: SharedSlot[_IndexBox[Self.K, Self.A, Self.E]]
    var mapper: CacheMemoryMapper[Self.E]
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _CloseClaim[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var cache: WeakCache[Self.K, Self.A, Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __deinit__(deinit self):
        self.cache.close_index()
        _ = self.cache


def _release[
    K: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](var claim: _CloseClaim[K, A, E]) raises FailureReason[SharedValue[E]]:
    _ = claim^


def _install[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasScope,
](
    capture: _Install[K, A, E], var cache: Cache[Key[K, A, E], A, E], mut env: R
) -> Effect[WeakCache[K, A, E], SharedValue[E], R] where (
    R.E == SharedValue[E]
):
    comptime Result = Effect[WeakCache[K, A, E], SharedValue[E], R]
    comptime Terminal = Exit[WeakCache[K, A, E], SharedValue[E]]
    var memory: PreparedMemory
    var weak: WeakCache[K, A, E]
    try:
        memory = capture.controls.try_clone()
        var parts = capture.box._unsafe_mut_pointer()[].take()
        var entries, mapper, retirement = parts^.take_parts()
        weak = WeakCache[K, A, E].make_inner(
            cache^, entries^, mapper^, retirement^, env.memory()
        )
    except error:
        var reason = capture.mapper.reason(error)
        try:
            var fallback = capture.controls.try_clone()
            return Result.from_exit_once_unclassified(
                Terminal.failure(reason^), fallback
            )
        except retention_error:
            return Result.refused(retention_error^)
    try:
        var pending = Optional(_CloseClaim[K, A, E](weak.try_clone()))
        var scope_memory = env.memory().try_clone()

        def acquire() raises FailureReason[
            SharedValue[E]
        ] {mut pending} -> _CloseClaim[K, A, E]:
            return pending.take()

        # The where contract fixes the exact scope domain; this typed borrow
        # only bridges the compiler's associated-type spelling at this call.
        var scope = Pointer[ScopeOwner[SharedValue[E]], origin_of(env)](
            unsafe_from_address=Int(Pointer(to=env.scope()))
        )
        try:
            _ = scope[].acquire_reason[
                _CloseClaim[K, A, E],
                type_of(acquire),
                type_of(_release[K, A, E]),
            ](scope_memory, acquire, _release[K, A, E])
        except reason:
            weak.close_index()
            return Result.from_exit_once_unclassified(
                Terminal.failure(reason^), memory
            )
    except error:
        weak.close_index()
        return Result.from_exit_once_unclassified(
            Terminal.failure(capture.mapper.reason(error)), memory
        )
    return Result.from_exit_once_unclassified(Terminal.success(weak^), memory)


struct _StoredCache[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var cache: Effect[
        Cache[Key[Self.K, Self.A, Self.E], Self.A, Self.E],
        SharedValue[Self.E],
        Self.R,
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var cache: Effect[
            Cache[Key[Self.K, Self.A, Self.E], Self.A, Self.E],
            SharedValue[Self.E],
            Self.R,
        ],
    ):
        self.gate = BlockingSpinLock()
        self.cache = cache^

    def retain(
        mut self, mut controls: PreparedMemory
    ) raises MemoryError -> Effect[
        Cache[Key[Self.K, Self.A, Self.E], Self.A, Self.E],
        SharedValue[Self.E],
        Self.R,
    ]:
        # Only the first checked retain materializes the immutable graph root.
        # The gate serializes that ownership transition for reusable recipes.
        with BlockingScopedLock(self.gate):
            return self.cache._try_clone_preserving_refusal(controls)


@fieldwise_init
struct _Setup[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var cache: SharedSlot[_StoredCache[Self.K, Self.A, Self.E, Self.R]]
    var associations: Optional[
        SlotPool[PreparedValues[Association[Self.K, Self.A, Self.E]]]
    ]
    var retirement: Optional[
        SlotPool[PreparedValues[StrongEntry[Self.K, Self.A, Self.E]]]
    ]
    var mapper: CacheMemoryMapper[Self.E]
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


@fieldwise_init
struct _Ready[Value: Movable & Deinitable, Error: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Self.Value
    comptime E = FailureReason[SharedValue[Self.Error]]
    var result: Optional[Outcome[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.Error]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.result:
            return self.result.take()
        return None

    def request_interrupt(mut self):
        pass

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _setup[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasScope,
](
    capture: _Setup[K, A, E, R], mut env: R, context: RunContext
) raises MemoryError -> _Ready[
    Effect[WeakCache[K, A, E], SharedValue[E], R], E
] where (
    R.E == SharedValue[E]
):
    comptime Program = Effect[WeakCache[K, A, E], SharedValue[E], R]
    comptime Terminal = Exit[Program, SharedValue[E]]
    if context.interrupted():
        return _Ready[Program, E](
            Optional(
                Terminal.failure(FailureReason[SharedValue[E]].interrupted())
            )
        )
    try:
        var controls = capture.controls.try_clone()
        var mapper = capture.mapper.try_clone()
        var installation_mapper = capture.mapper.try_clone()
        var retirement: Optional[
            SlotPool[PreparedValues[StrongEntry[K, A, E]]]
        ] = None
        if capture.retirement:
            retirement = capture.retirement.value().try_clone()
        var slot = env.memory().reserve[_IndexBox[K, A, E]]()
        var entries: Associations[K, A, E]
        if capture.associations:
            entries = Associations[K, A, E].prepared(
                capture.associations.value().try_checkout()
            )
        else:
            entries = Associations[K, A, E].ordinary(env.memory())
        var box = (
            slot
            ^.initialize(
                _IndexBox[K, A, E](
                    _Parts[K, A, E](entries^, mapper^, retirement^)
                )
            ).share()
        )
        var cache = capture.cache._unsafe_mut_pointer()[].retain(controls)
        var wrapped = cache^.flat_map_with_unclassified[
            _Install[K, A, E], WeakCache[K, A, E], _install[K, A, E, R]
        ](
            _Install[K, A, E](
                box^, installation_mapper^, capture.controls.try_clone()
            ),
            controls,
        )
        return _Ready[Program, E](Optional(Terminal.success(wrapped^)))
    except error:
        var reason: FailureReason[SharedValue[E]]
        if capture.mapper.is_mapped():
            reason = capture.mapper.reason(error)
        else:
            reason = FailureReason[SharedValue[E]].defected(
                Defect.library(LibraryDefect.RuntimeStorageRefused)
            )
        return _Ready[Program, E](Optional(Terminal.failure(reason^)))


def _flatten[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    unused: NoneType,
    var program: Effect[WeakCache[K, A, E], SharedValue[E], R],
    mut env: R,
) -> Effect[WeakCache[K, A, E], SharedValue[E], R]:
    return program^


def _recipe[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasScope,
](
    var cache: Effect[Cache[Key[K, A, E], A, E], SharedValue[E], R],
    var associations: Optional[SlotPool[PreparedValues[Association[K, A, E]]]],
    var retirement: Optional[SlotPool[PreparedValues[StrongEntry[K, A, E]]]],
    var mapper: CacheMemoryMapper[E],
    mut construction: PreparedMemory,
) -> Effect[WeakCache[K, A, E], SharedValue[E], R] where (
    R.E == SharedValue[E]
):
    comptime Program = Effect[WeakCache[K, A, E], SharedValue[E], R]
    comptime Capture = _Setup[K, A, E, R]
    try:
        var retained = (
            construction.reserve[_StoredCache[K, A, E, R]]()
            .initialize(_StoredCache[K, A, E, R](cache^))
            .share()
        )
        var capture = Capture(
            retained^,
            associations^,
            retirement^,
            mapper^,
            construction.try_clone(),
        )
        var preparing = Effect[
            Program, SharedValue[E], R
        ].pending_reason_unclassified[
            Capture, _Ready[Program, E], _setup[K, A, E, R]
        ](
            capture^, construction
        )
        return preparing^.flat_map_with_unclassified[
            NoneType, WeakCache[K, A, E], _flatten[K, A, E, R]
        ](None, construction)
    except error:
        return Program.refused(error^)


def make[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & HasScope,
    make_services: def(R) thin raises MemoryError -> Services,
](mut construction: PreparedMemory) -> Effect[
    WeakCache[K, A, E], SharedValue[E], R
] where (R.E == SharedValue[E]):
    comptime Result = Effect[WeakCache[K, A, E], SharedValue[E], R]
    try:
        var load = _OrdinaryLoad[K, A, E](construction.try_clone())
        var config = _config[K, A, E]()
        var options = CacheOptions[A, E](
            CacheTtl[A, E].fixed(), CacheAdmission[E].unbounded()
        )
        var cache = Cache[Key[K, A, E], A, E].make_with_shared_key[
            Services,
            WeakEnvironment,
            R,
            type_of(load),
            make_services,
            _make_business[Services],
        ](config^, options^, load^, construction)
        return _recipe[K, A, E, R](
            cache^, None, None, CacheMemoryMapper[E].unmapped(), construction
        )
    except error:
        return Result.refused(error^)


def make_with_prepared_storage[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & HasScope,
    make_services: def(R) thin raises MemoryError -> Services,
    Mapper: def(MemoryError) -> E,
](
    var storage: PreparedWeakCacheStorage[K, A, E],
    var on_error: Mapper,
    mut construction: PreparedMemory,
) -> Effect[WeakCache[K, A, E], SharedValue[E], R] where (
    R.E == SharedValue[E]
):
    comptime Result = Effect[WeakCache[K, A, E], SharedValue[E], R]
    try:
        var callback = (
            construction.reserve[Mapper]().initialize(on_error^).share()
        )
        var mapper = CacheMemoryMapper[E].from_error[_TypedMapper[E, Mapper]](
            _TypedMapper[E, Mapper](callback.try_clone()), construction
        )
        var backing, associations, retirement, active = storage^.take_parts()
        if active <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        var admission = CacheAdmission[E].captured[
            SharedSlot[Mapper], _active[E, Mapper]
        ](UInt(active), callback^, construction)
        var config = _config[K, A, E]()
        var options = CacheOptions[A, E](CacheTtl[A, E].fixed(), admission^)
        var load = _PreparedLoad[K, A, E](construction.try_clone())
        var cache = Cache[Key[K, A, E], A, E].make_prepared[
            Services,
            WeakEnvironment,
            R,
            type_of(load),
            make_services,
            _make_business[Services],
        ](config^, options^, backing^, mapper.try_clone(), load^, construction)
        return _recipe[K, A, E, R](
            cache^,
            Optional(associations^),
            Optional(retirement^),
            mapper^,
            construction,
        )
    except error:
        return Result.refused(error^)


def make_with_prepared_refusals[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    R: HasMemory & HasScope,
    make_services: def(R) thin raises MemoryError -> Services,
](
    var storage: PreparedWeakCacheStorage[K, A, E],
    var refusals: PreparedCacheRefusals[E],
    mut construction: PreparedMemory,
) -> Effect[WeakCache[K, A, E], SharedValue[E], R] where (
    R.E == SharedValue[E]
):
    comptime Result = Effect[WeakCache[K, A, E], SharedValue[E], R]
    try:
        var mapper = refusals.memory_mapper()
        var backing, associations, retirement, active = storage^.take_parts()
        if active <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        var config = _config[K, A, E]()
        var load = _PreparedLoad[K, A, E](construction.try_clone())
        var cache = Cache[
            Key[K, A, E], A, E
        ].make_prepared_with_active_refusals[
            Services,
            WeakEnvironment,
            R,
            type_of(load),
            make_services,
            _make_business[Services],
        ](
            config^,
            CacheTtl[A, E].fixed(),
            UInt(active),
            backing^,
            refusals^,
            load^,
            construction,
        )
        return _recipe[K, A, E, R](
            cache^,
            Optional(associations^),
            Optional(retirement^),
            mapper^,
            construction,
        )
    except error:
        return Result.refused(error^)
