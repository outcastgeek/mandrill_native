"""Cold stable-identity lookup serialized by the existing per-key cache gate."""
from .runtime import CacheKey
from .errors import PersistedCacheError
from .identity import PersistedIdentity
from .gate import CacheGate, CacheGatePermit
from ..persistable import Persistable
from ...cache.runtime import Cache
from ...cache.capture import CacheCapture
from ...cache.shared import SharedValue, PreparedSharedValueReservation
from ...core.computation import Effect, Exit, HasMemory
from ...core.outcome import FailureReason, Refusal
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...data.primary_key import KeyDomain
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...concurrent.semaphore import SemaphoreError


@fieldwise_init
struct PreparedGet[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
](Movable):
    var memory: Cache[
        CacheKey[Self.K], Self.A, PersistedCacheError[Self.E, Self.B, Self.W]
    ]
    var key: CacheKey[Self.K]

    def into_parts(
        deinit self,
    ) -> Tuple[
        Cache[
            CacheKey[Self.K],
            Self.A,
            PersistedCacheError[Self.E, Self.B, Self.W],
        ],
        CacheKey[Self.K],
    ]:
        return self.memory^, self.key^


@fieldwise_init
struct _Prepare[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    D: KeyDomain,
](Movable):
    comptime Error = PersistedCacheError[Self.E, Self.B, Self.W]
    comptime Prepared = PreparedGet[Self.K, Self.A, Self.E, Self.B, Self.W]
    var cache: CacheCapture[CacheKey[Self.K], Self.A, Self.Error]
    var definition: Persistable[Self.K, Self.A, Self.E, Self.D]
    var request: SharedSlot[Self.K]
    var memory: PreparedMemory

    @staticmethod
    def apply[
        R: HasMemory
    ](capture: SharedSlot[Self], mut env: R) -> Exit[
        Self.Prepared, SharedValue[Self.Error]
    ]:
        ref data = capture.value()
        var memory: Cache[CacheKey[Self.K], Self.A, Self.Error]
        # Cache retention is resolved before the application key callback.
        var retained = data.cache.retained_exit()
        try:
            memory = retained^.take()
        except reason:
            return .failure(reason^)
        var key: type_of(data.definition.key(data.request.value()))
        try:
            key = data.definition.key(data.request.value())
        except error:
            if error.memory:
                return .failure(
                    FailureReason[SharedValue[Self.Error]].refused(
                        Refusal.from_memory(error.memory.value())
                    )
                )
            try:
                return .failure(
                    FailureReason[SharedValue[Self.Error]].expected(
                        SharedValue[Self.Error].prepare(
                            data.memory, Self.Error.identity(error.key.value())
                        )
                    )
                )
            except failure:
                return .failure(
                    FailureReason[SharedValue[Self.Error]].refused(
                        Refusal.from_memory(failure)
                    )
                )
        try:
            return .success(
                Self.Prepared(
                    memory^,
                    CacheKey[Self.K](
                        data.request.try_clone(),
                        PersistedIdentity.from_key(key^),
                    ),
                )
            )
        except error:
            return .failure(
                FailureReason[SharedValue[Self.Error]].refused(
                    Refusal.from_memory(error)
                )
            )


def prepare[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory,
](
    memory: Cache[CacheKey[K], A, PersistedCacheError[E, B, W]],
    definition: Persistable[K, A, E, D],
    var request: K,
    mut construction: PreparedMemory,
) -> Effect[
    PreparedGet[K, A, E, B, W], SharedValue[PersistedCacheError[E, B, W]], R
]:
    comptime State = _Prepare[K, A, E, B, W, D]
    try:
        var captured = CacheCapture[CacheKey[K], A, State.Error].new(memory)
        var key = construction.reserve[K]().initialize(request^).share()
        var state = (
            construction.reserve[State]()
            .initialize(
                State(
                    captured^,
                    definition.try_clone(),
                    key^,
                    construction.try_clone(),
                )
            )
            .share()
        )
        return .leaf_reason_unclassified[SharedSlot[State], State.apply[R]](
            state^, construction
        )
    except error:
        return .refused(error^)


@fieldwise_init
struct _Coordination[
    E: Movable & Deinitable, B: Movable & Deinitable, W: Movable & Deinitable
](Movable):
    var reservation: Optional[
        PreparedSharedValueReservation[
            PersistedCacheError[Self.E, Self.B, Self.W]
        ]
    ]

    @staticmethod
    def map(
        capture: SharedSlot[Self], var error: SemaphoreError
    ) -> SharedValue[PersistedCacheError[Self.E, Self.B, Self.W]]:
        # The gate's bounded-zero cleanup contract permits at most one expected
        # cause. This per-invocation cell is reserved before acquisition starts.
        return (
            capture._unsafe_mut_pointer()[]
            .reservation.take()
            .publish(
                PersistedCacheError[Self.E, Self.B, Self.W].coordination(error)
            )
        )


def enter[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    R: HasMemory,
](
    gate: CacheGate,
    var identity: PersistedIdentity,
    mut construction: PreparedMemory,
) -> Effect[CacheGatePermit, SharedValue[PersistedCacheError[E, B, W]], R]:
    comptime Mapper = _Coordination[E, B, W]
    try:
        var cell = PreparedSharedValueReservation[PersistedCacheError[E, B, W]](
            construction
        )
        var mapper = (
            construction.reserve[Mapper]()
            .initialize(Mapper(Optional(cell^)))
            .share()
        )
        var waiting = gate.acquire[R](identity^, construction)
        return waiting^.map_error_with_unclassified[
            SharedSlot[Mapper],
            SharedValue[PersistedCacheError[E, B, W]],
            Mapper.map,
            0,
        ](mapper^, construction)
    except error:
        return .refused(error^)


@fieldwise_init
struct _Lookup[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
](Movable):
    var gate: CacheGate
    var memory: PreparedMemory

    @staticmethod
    def acquire[
        R: HasMemory
    ](
        capture: SharedSlot[Self],
        var prepared: PreparedGet[Self.K, Self.A, Self.E, Self.B, Self.W],
        mut env: R,
    ) -> Effect[
        SharedValue[Self.A],
        SharedValue[PersistedCacheError[Self.E, Self.B, Self.W]],
        R,
    ]:
        ref data = capture.value()
        try:
            var identity = prepared.key.identity.try_clone()
            var retained = (
                data.memory.reserve[
                    PreparedGet[Self.K, Self.A, Self.E, Self.B, Self.W]
                ]()
                .initialize(prepared^)
                .share()
            )
            var selected = data.memory.try_clone()
            var waiting = enter[Self.E, Self.B, Self.W, R](
                data.gate, identity^, selected
            )
            var next = Tuple(retained^, data.memory.try_clone())
            return waiting^.flat_map_with_unclassified[
                type_of(next), SharedValue[Self.A], Self.lookup[R]
            ](next^, selected)
        except error:
            return .refused(error^)

    @staticmethod
    def lookup[
        R: HasMemory
    ](
        capture: Tuple[
            SharedSlot[PreparedGet[Self.K, Self.A, Self.E, Self.B, Self.W]],
            PreparedMemory,
        ],
        var permit: CacheGatePermit,
        mut env: R,
    ) -> Effect[
        SharedValue[Self.A],
        SharedValue[PersistedCacheError[Self.E, Self.B, Self.W]],
        R,
    ]:
        from .lifecycle import hold

        try:
            var selected = capture[1].try_clone()
            var body = (
                capture[0]
                .value()
                .memory.get[R](capture[0].value().key.try_clone(), selected)
            )
            return hold[
                SharedValue[Self.A],
                PersistedCacheError[Self.E, Self.B, Self.W],
                R,
            ](body^, permit^, selected)
        except error:
            return .refused(error^)


def get[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory,
](
    memory: Cache[CacheKey[K], A, PersistedCacheError[E, B, W]],
    definition: Persistable[K, A, E, D],
    gate: CacheGate,
    var key: K,
    mut construction: PreparedMemory,
) -> Effect[SharedValue[A], SharedValue[PersistedCacheError[E, B, W]], R]:
    comptime Lookup = _Lookup[K, A, E, B, W]
    try:
        var data = (
            construction.reserve[Lookup]()
            .initialize(Lookup(gate.try_clone(), construction.try_clone()))
            .share()
        )
        var prepared = prepare[K, A, E, B, W, D, R](
            memory, definition, key^, construction
        )
        return prepared^.flat_map_with_unclassified[
            SharedSlot[Lookup], SharedValue[A], Lookup.acquire[R]
        ](data^, construction)
    except error:
        return .refused(error^)
