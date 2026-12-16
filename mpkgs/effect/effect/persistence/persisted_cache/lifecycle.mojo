"""Invalidate memory before backing removal while holding the shared identity gate."""
from ...cache.runtime import Cache
from ...cache.shared import SharedValue
from ...core.computation import Effect, HasMemory
from ...data.primary_key import KeyDomain
from ...memory.storage import PreparedMemory
from ...pool.resource import PoolEndStatus
from .errors import PersistedCacheError
from .runtime import CacheKey, PersistedCache


def shutdown[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory,
](
    cache: PersistedCache[K, A, E, B, W, D], mut construction: PreparedMemory
) -> Effect[PoolEndStatus, SharedValue[PersistedCacheError[E, B, W]], R]:
    # The backing store is a selected service, not an owned cache lifetime.
    return cache.memory.shutdown[R](construction)


from ...core.computation import Exit
from ...core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError, SharedSlot
from ...cache.prepared_outcome import OutcomeStorage
from ...scope.finalization import ensuring_with_unclassified
from ...runtime.poll import PendingOperation, RunContext
from ...encoding.owned import EncodingBytes
from ..persistable import _freeze
from ..types import StoreRequest, StoreResponse
from ..store import HasKeyValueStore, store_request_unclassified
from .gate import CacheGatePermit


@fieldwise_init
struct _Permit(Movable, UnsafeAuditedCapture):
    var value: Optional[CacheGatePermit]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[CacheGatePermit]()


@fieldwise_init
struct _Release[ErrorType: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.ErrorType]
    var permit: Optional[CacheGatePermit]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[CacheGatePermit]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.ErrorType]]:
        self.permit = None
        return Exit[NoneType, Self.ErrorType].success(None)

    def settle_driver_loss_outcome(mut self) -> Exit[NoneType, Self.ErrorType]:
        self.permit = None
        return .success(None)


def _release[
    E: Movable & Deinitable, R: HasMemory
](
    holder: SharedSlot[_Permit], primary: PrimaryOutcome[E], mut env: R
) raises FailureReason[E] -> _Release[E]:
    var pointer = holder._unsafe_mut_pointer()
    var permit: Optional[CacheGatePermit] = None
    if pointer[].value:
        permit = pointer[].value.take()
    return _Release[E](permit^)


def hold[
    T: Movable & Deinitable, RawE: Movable & Deinitable, R: HasMemory
](
    var body: Effect[T, SharedValue[RawE], R],
    var permit: CacheGatePermit,
    mut storage: PreparedMemory,
) -> Effect[T, SharedValue[RawE], R]:
    # This callback-local description has one evaluation. The protected existing
    # finalizer retains the permit through normal/cancel/loss child settlement.
    try:
        var held = (
            storage.reserve[_Permit]().initialize(_Permit(permit^)).share()
        )
        return ensuring_with_unclassified[
            SharedSlot[_Permit],
            T,
            SharedValue[RawE],
            R,
            _Release[SharedValue[RawE]],
            _release[SharedValue[RawE], R],
        ](body^, held^, storage)
    except error:
        return .refused(error^, None)


@fieldwise_init
struct _Removal[RawE: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var identity: PersistedIdentity
    var publisher: Optional[OutcomeStorage[NoneType, Self.RawE]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PersistedIdentity]()
        require_owned_capture[OutcomeStorage[NoneType, Self.RawE]]()


def _removal_error[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
](
    state: SharedSlot[_Removal[PersistedCacheError[E, B, W]]],
    var error: R.Store.Error,
) -> PersistedCacheError[E, B, W]:
    comptime assert R.Store.Error == B, "checked backend identity"
    var identity: Outcome[PersistedIdentity, MemoryError]
    try:
        identity = .success(state.value().identity.try_clone())
    except refused:
        identity = .failure(refused^)
    return .uncertain_removal(identity^, rebind_var[B](error^))


def _publish_removal[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
](
    state: SharedSlot[_Removal[PersistedCacheError[E, B, W]]],
    var outcome: Exit[
        StoreResponse[R.Store.Error], PersistedCacheError[E, B, W]
    ],
) -> Exit[NoneType, SharedValue[PersistedCacheError[E, B, W]]]:
    var raw: Exit[NoneType, PersistedCacheError[E, B, W]]
    try:
        _ = outcome^.take()
        raw = .success(None)
    except reason:
        raw = .failure(reason^)
    var pointer = state._unsafe_mut_pointer()
    if not pointer[].publisher:
        return .failure(
            .defected(Defect.library(LibraryDefect.SyncCallbackConsumed))
        )
    var published = pointer[].publisher.take().publish(raw^)
    try:
        _ = published^.take()
        return .success(None)
    except reason:
        return .failure(reason^)


def _remove[
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
](identity: PersistedIdentity, mut construction: PreparedMemory) -> Effect[
    NoneType, SharedValue[PersistedCacheError[E, B, W]], R
]:
    comptime assert (
        R.Store.Error == B
    ), "removal must preserve the selected backend role"
    comptime Error = PersistedCacheError[E, B, W]
    try:
        var bytes = EncodingBytes(construction)
        bytes.extend(identity.as_span())
        var key = _freeze(bytes, construction)
        var state = (
            construction.reserve[_Removal[Error]]()
            .initialize(
                _Removal[Error](
                    identity.try_clone(),
                    OutcomeStorage[NoneType, Error].reserve_ordinary(
                        construction
                    ),
                )
            )
            .share()
        )
        var request = StoreRequest.remove(key.storage.try_clone())
        var removal = store_request_unclassified[
            SharedSlot[_Removal[Error]], Error, R, _removal_error[E, B, W, R]
        ](construction, request^, state.try_clone())
        return removal^.fold_exit_as_unclassified[
            SharedSlot[_Removal[Error]],
            NoneType,
            SharedValue[Error],
            _publish_removal[E, B, W, R],
        ](state^, construction)
    except error:
        return .refused(error^, None)


from .identity import PersistedIdentity
from .get import prepare, enter, PreparedGet


@fieldwise_init
struct _Invalidation[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var prepared: SharedSlot[
        PreparedGet[Self.K, Self.A, Self.E, Self.B, Self.W]
    ]
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            PreparedGet[Self.K, Self.A, Self.E, Self.B, Self.W]
        ]()
        require_owned_capture[PreparedMemory]()


def _after_memory[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
](state: _Invalidation[K, A, E, B, W], unit: NoneType, mut env: R) -> Effect[
    NoneType, SharedValue[PersistedCacheError[E, B, W]], R
]:
    try:
        var controls = state.controls.try_clone()
        return _remove[E, B, W, R](
            state.prepared.value().key.identity, controls
        )
    except error:
        return .refused(error^, None)


def _under_gate[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
](
    state: _Invalidation[K, A, E, B, W], var permit: CacheGatePermit, mut env: R
) -> Effect[NoneType, SharedValue[PersistedCacheError[E, B, W]], R]:
    try:
        var controls = state.controls.try_clone()
        var key = state.prepared.value().key.try_clone()
        var next = _Invalidation[K, A, E, B, W](
            state.prepared.try_clone(), controls.try_clone()
        )
        var invalidated = state.prepared.value().memory.invalidate[R](
            key^, controls
        )
        var body = invalidated^.flat_map_with_unclassified[
            _Invalidation[K, A, E, B, W],
            NoneType,
            _after_memory[K, A, E, B, W, R],
        ](next^, controls)
        return hold[NoneType, PersistedCacheError[E, B, W], R](
            body^, permit^, controls
        )
    except error:
        return .refused(error^, None)


@fieldwise_init
struct _Start[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
](Movable):
    var gate: CacheGate
    var controls: PreparedMemory


def _prepared[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    R: HasMemory & HasKeyValueStore,
](
    start: _Start[K, A, E, B, W],
    var prepared: PreparedGet[K, A, E, B, W],
    mut env: R,
) -> Effect[NoneType, SharedValue[PersistedCacheError[E, B, W]], R]:
    try:
        var controls = start.controls.try_clone()
        var identity = prepared.key.identity.try_clone()
        var retained = (
            controls.reserve[PreparedGet[K, A, E, B, W]]()
            .initialize(prepared^)
            .share()
        )
        var state = _Invalidation[K, A, E, B, W](
            retained^, controls.try_clone()
        )
        var acquired = enter[E, B, W, R](start.gate, identity^, controls)
        return acquired^.flat_map_with_unclassified[
            _Invalidation[K, A, E, B, W],
            NoneType,
            _under_gate[K, A, E, B, W, R],
        ](state^, controls)
    except error:
        return .refused(error^, None)


from .gate import CacheGate


def invalidate[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore,
](
    cache: PersistedCache[K, A, E, B, W, D],
    var key: K,
    mut construction: PreparedMemory,
) -> Effect[NoneType, SharedValue[PersistedCacheError[E, B, W]], R]:
    comptime assert (
        R.Store.Error == B
    ), "invalidation must preserve selected backend errors"
    try:
        var start = _Start[K, A, E, B, W](
            cache.gate.try_clone(), construction.try_clone()
        )
        var prepared = prepare[K, A, E, B, W, D, R](
            cache.memory, cache.definition, key^, construction
        )
        return prepared^.flat_map_with_unclassified[
            _Start[K, A, E, B, W], NoneType, _prepared[K, A, E, B, W, R]
        ](start^, construction)
    except error:
        return .refused(error^, None)


from std.builtin.rebind import rebind_var
