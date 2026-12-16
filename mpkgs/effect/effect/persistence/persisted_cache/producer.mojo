"""Stored lookup and load/write stages composed through the existing Effect graph."""
from ...core.computation import Effect, Exit
from ...core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    Refusal,
    _Success,
    _Failure,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot, HasMemory
from ...time.duration import HasWallClock, UtcMillis
from ...data.primary_key import KeyDomain
from ...encoding.bytes import SharedPreparedBytes
from ...schema.variants.outcome_values import (
    StoredOutcome,
    _Success as StoredSuccess,
    _Expected as StoredFailure,
)
from ..persistable import Persistable, PersistedRecordError
from ..types import StoreRequest, StoreResponse, StoredValue, StoreRead
from ..store import HasKeyValueStore, store_request_unclassified
from .identity import PersistedIdentity
from .policy import PersistedCachePolicy
from .errors import PersistedCacheError


@fieldwise_init
struct _Load[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](Movable, UnsafeAuditedCapture):
    comptime Error = PersistedCacheError[
        Self.E, Self.R.Store.Error, Self.R.WallClockType.Failure
    ]
    var application: Effect[Self.A, Self.E, Self.R]
    var identity: PersistedIdentity
    var key: SharedPreparedBytes
    var definition: Persistable[Self.K, Self.A, Self.E, Self.D]
    var policy: PersistedCachePolicy
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R.Store.Error]()
        require_owned_capture[Self.R.WallClockType.Failure]()


def _physical[
    A: Movable & Deinitable, E: Movable & Deinitable
](error: MemoryError) -> Exit[A, E]:
    return .failure(.refused(Refusal.from_memory(error)))


def _clock[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](state: SharedSlot[_Load[K, A, E, D, R]], mut env: R) -> Exit[
    UtcMillis, _Load[K, A, E, D, R].Error
]:
    var result = env.wall_clock().now()
    try:
        return .success(result^.take())
    except error:
        return .failure(.expected(_Load[K, A, E, D, R].Error.clock(error^)))


def _read_error[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](state: SharedSlot[_Load[K, A, E, D, R]], var error: R.Store.Error) -> _Load[
    K, A, E, D, R
].Error:
    return .read(error^)


def _write_error[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](state: SharedSlot[_Load[K, A, E, D, R]], var error: R.Store.Error) -> _Load[
    K, A, E, D, R
].Error:
    var key: Outcome[PersistedIdentity, MemoryError]
    try:
        key = .success(state.value().identity.try_clone())
    except refusal:
        key = .failure(refusal^)
    return .uncertain_write(key^, error^)


def _remove_error[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](state: SharedSlot[_Load[K, A, E, D, R]], var error: R.Store.Error) -> _Load[
    K, A, E, D, R
].Error:
    var key: Outcome[PersistedIdentity, MemoryError]
    try:
        key = .success(state.value().identity.try_clone())
    except refusal:
        key = .failure(refusal^)
    return .uncertain_removal(key^, error^)


def load_persisted[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](
    var application: Effect[A, E, R],
    var identity: PersistedIdentity,
    var key: SharedPreparedBytes,
    definition: Persistable[K, A, E, D],
    policy: PersistedCachePolicy,
    mut controls: PreparedMemory,
) -> Effect[A, _Load[K, A, E, D, R].Error, R]:
    comptime State = _Load[K, A, E, D, R]
    try:
        # Promote the supplied immutable recipe once; later aliases are read-only.
        _ = application._try_clone_preserving_refusal(controls)
        var state = (
            controls.reserve[State]()
            .initialize(
                State(
                    application^,
                    identity^,
                    key^,
                    definition.try_clone(),
                    policy,
                    controls.try_clone(),
                )
            )
            .share()
        )
        var clock = Effect[UtcMillis, State.Error, R].leaf_reason_unclassified[
            SharedSlot[State], _clock[K, A, E, D, R]
        ](state.try_clone(), controls)
        return clock^.flat_map_with_unclassified[
            SharedSlot[State], A, _read[K, A, E, D, R]
        ](state^, controls)
    except error:
        return .refused(error^, None)


def _read[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](
    state: SharedSlot[_Load[K, A, E, D, R]], var now: UtcMillis, mut env: R
) -> Effect[A, _Load[K, A, E, D, R].Error, R]:
    comptime State = _Load[K, A, E, D, R]
    try:
        var storage = state.value().controls.try_clone()
        var request = StoreRequest.get(state.value().key.try_clone(), now)
        var read = store_request_unclassified[
            SharedSlot[State], State.Error, R, _read_error[K, A, E, D, R]
        ](storage, request^, state.try_clone())
        return read^.flat_map_with_unclassified[
            SharedSlot[State], A, _after_read[K, A, E, D, R]
        ](state.try_clone(), storage)
    except error:
        return .refused(error^, None)


def _from_stored[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    W: Movable & Deinitable,
](var stored: StoredOutcome[A, E]) -> Exit[A, PersistedCacheError[E, B, W]]:
    var arm = stored^.into_parts()
    if arm.isa[StoredSuccess[A]]():
        var success = arm^.unwrap[StoredSuccess[A]]()
        return .success(success^.take())
    if arm.isa[StoredFailure[E]]():
        var failure = arm^.unwrap[StoredFailure[E]]()
        return .failure(
            .expected(PersistedCacheError[E, B, W].domain(failure^.take()))
        )
    return .failure(
        .expected(PersistedCacheError[E, B, W].unsupported_stored_outcome())
    )


def _after_read[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](
    state: SharedSlot[_Load[K, A, E, D, R]],
    var response: StoreResponse[R.Store.Error],
    mut env: R,
) -> Effect[A, _Load[K, A, E, D, R].Error, R]:
    comptime State = _Load[K, A, E, D, R]
    comptime Error = State.Error
    var storage: PreparedMemory
    try:
        storage = state.value().controls.try_clone()
    except error:
        return .refused(error^, None)
    if response.kind != StoreResponse[R.Store.Error].Read or not response.read:
        return .from_exit_once_unclassified(
            .failure(
                .defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
            storage,
        )
    var read = response.read.take()
    if read.is_missing() or read.is_expired():
        return _load_and_store[K, A, E, D, R](state, storage)
    if not read.entry:
        return .from_exit_once_unclassified(
            .failure(
                .defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
            storage,
        )
    var decoded: StoredOutcome[A, E]
    try:
        decoded = state.value().definition.decode(
            read.entry.value().value.bytes.as_span()
        )
    except error:
        var failure: Error
        if error.is_codec():
            try:
                failure = Error.decode(error^.take_codec())
            except preserved:
                return .from_exit_once_unclassified(
                    .failure(
                        .defected(
                            Defect.library(
                                LibraryDefect.MissingInterpreterOutcome
                            )
                        )
                    ),
                    storage,
                )
        else:
            failure = Error.version_mismatch()
        return _bad_record[K, A, E, D, R](state, failure^, storage)
    if (
        not decoded._arm.isa[StoredSuccess[A]]()
        and not decoded._arm.isa[StoredFailure[E]]()
    ):
        return _bad_record[K, A, E, D, R](
            state, Error.unsupported_stored_outcome(), storage
        )
    return .from_exit_once_unclassified(
        _from_stored[A, E, R.Store.Error, R.WallClockType.Failure](decoded^),
        storage,
    )


def _bad_record[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](
    state: SharedSlot[_Load[K, A, E, D, R]],
    var error: _Load[K, A, E, D, R].Error,
    mut storage: PreparedMemory,
) -> Effect[A, _Load[K, A, E, D, R].Error, R]:
    comptime State = _Load[K, A, E, D, R]
    if not state.value().policy.corrupt_record.is_evict_and_reload():
        return .from_exit_once_unclassified(
            .failure(.expected(error^)), storage
        )
    try:
        var remove = store_request_unclassified[
            SharedSlot[State], State.Error, R, _remove_error[K, A, E, D, R]
        ](
            storage,
            StoreRequest.remove(state.value().key.try_clone()),
            state.try_clone(),
        )
        return remove^.flat_map_with_unclassified[
            SharedSlot[State], A, _after_remove[K, A, E, D, R]
        ](state.try_clone(), storage)
    except refusal:
        return .refused(refusal^, None)


def _after_remove[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](
    state: SharedSlot[_Load[K, A, E, D, R]],
    var response: StoreResponse[R.Store.Error],
    mut env: R,
) -> Effect[A, _Load[K, A, E, D, R].Error, R]:
    try:
        var storage = state.value().controls.try_clone()
        return _load_and_store[K, A, E, D, R](state, storage)
    except error:
        return .refused(error^, None)


def _either[
    A: Movable & Deinitable, E: Movable & Deinitable
](unused: NoneType, var source: Exit[A, E]) -> Exit[Outcome[A, E], E]:
    try:
        return .success(Outcome[A, E].success(source^.take()))
    except reason:
        try:
            return .success(Outcome[A, E].failure(reason^.take_expected()))
        except preserved:
            return .failure(preserved^)


def _domain[
    E: Movable & Deinitable, B: Movable & Deinitable, W: Movable & Deinitable
](unused: NoneType, var error: E) -> PersistedCacheError[E, B, W]:
    return .domain(error^)


def _load_and_store[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](
    state: SharedSlot[_Load[K, A, E, D, R]], mut storage: PreparedMemory
) -> Effect[A, _Load[K, A, E, D, R].Error, R]:
    comptime State = _Load[K, A, E, D, R]
    try:
        var source = state.value().application.try_clone_shared()
        var either = source^.fold_exit_with_unclassified[
            NoneType, Outcome[A, E], _either[A, E]
        ](None, storage)
        var mapped = either^.map_error_with_unclassified[
            NoneType,
            State.Error,
            _domain[E, R.Store.Error, R.WallClockType.Failure],
        ](None, storage)
        return mapped^.flat_map_with_unclassified[
            SharedSlot[State], A, _persist[K, A, E, D, R]
        ](state.try_clone(), storage)
    except error:
        return .refused(error^, None)


@fieldwise_init
struct _Saved[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](Movable, UnsafeAuditedCapture):
    var load: SharedSlot[_Load[Self.K, Self.A, Self.E, Self.D, Self.R]]
    var stored: Optional[StoredOutcome[Self.A, Self.E]]
    var complete: Optional[Outcome[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Load[Self.K, Self.A, Self.E, Self.D, Self.R].audit_capture()


def _persist[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](
    state: SharedSlot[_Load[K, A, E, D, R]],
    var result: Outcome[A, E],
    mut env: R,
) -> Effect[A, _Load[K, A, E, D, R].Error, R]:
    comptime State = _Load[K, A, E, D, R]
    try:
        var storage = state.value().controls.try_clone()
        if (
            not result.is_success()
            and not state.value().policy.persist_failures
        ):
            try:
                return .from_exit_once_unclassified(
                    .success(result^.take()), storage
                )
            except error:
                return .from_exit_once_unclassified(
                    .failure(.expected(State.Error.domain(error^))), storage
                )
        var stored: StoredOutcome[A, E]
        try:
            stored = .success(result^.take())
        except error:
            stored = .failure(error^)
        var saved = (
            storage.reserve[_Saved[K, A, E, D, R]]()
            .initialize(_Saved[K, A, E, D, R](state.try_clone(), stored^, None))
            .share()
        )
        var clock = Effect[UtcMillis, State.Error, R].leaf_reason_unclassified[
            SharedSlot[State], _clock[K, A, E, D, R]
        ](state.try_clone(), storage)
        return clock^.flat_map_with_unclassified[
            SharedSlot[_Saved[K, A, E, D, R]], A, _encode_put[K, A, E, D, R]
        ](saved^, storage)
    except error:
        return .refused(error^, None)


def _encode_put[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](
    saved: SharedSlot[_Saved[K, A, E, D, R]], var now: UtcMillis, mut env: R
) -> Effect[A, _Load[K, A, E, D, R].Error, R]:
    comptime State = _Load[K, A, E, D, R]
    var data = saved._unsafe_mut_pointer()
    var storage: PreparedMemory
    try:
        storage = data[].load.value().controls.try_clone()
    except error:
        return .refused(error^, None)
    if not data[].stored:
        return .from_exit_once_unclassified(
            .failure(.expected(State.Error.input_consumed())), storage
        )
    var stored = data[].stored.take()
    var encoded: type_of(data[].load.value().definition.encode(stored))
    try:
        encoded = data[].load.value().definition.encode(stored)
    except issue:
        return .from_exit_once_unclassified(
            .failure(.expected(State.Error.encode(issue^))), storage
        )
    var arm = stored^.into_parts()
    if arm.isa[StoredSuccess[A]]():
        var value = arm^.unwrap[StoredSuccess[A]]()
        data[].complete = Outcome[A, E].success(value^.take())
    elif arm.isa[StoredFailure[E]]():
        var error = arm^.unwrap[StoredFailure[E]]()
        data[].complete = Outcome[A, E].failure(error^.take())
    else:
        return .from_exit_once_unclassified(
            .failure(.expected(State.Error.unsupported_stored_outcome())),
            storage,
        )
    var expires: Optional[UtcMillis] = None
    if data[].load.value().policy.persistent_ttl:
        try:
            expires = now.checked_add(
                data[].load.value().policy.persistent_ttl.value()
            )
        except error:
            return .from_exit_once_unclassified(
                .failure(.expected(State.Error.time(error))), storage
            )
    try:
        var value = StoredValue(encoded^.into_storage(), expires)
        var put = store_request_unclassified[
            SharedSlot[State], State.Error, R, _write_error[K, A, E, D, R]
        ](
            storage,
            StoreRequest.put(data[].load.value().key.try_clone(), value^),
            data[].load.try_clone(),
        )
        return put^.flat_map_with_unclassified[
            SharedSlot[_Saved[K, A, E, D, R]], A, _after_put[K, A, E, D, R]
        ](saved.try_clone(), storage)
    except error:
        return .refused(error^, None)


def _after_put[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory & HasKeyValueStore & HasWallClock,
](
    saved: SharedSlot[_Saved[K, A, E, D, R]],
    var response: StoreResponse[R.Store.Error],
    mut env: R,
) -> Effect[A, _Load[K, A, E, D, R].Error, R]:
    comptime State = _Load[K, A, E, D, R]
    var data = saved._unsafe_mut_pointer()
    try:
        var storage = data[].load.value().controls.try_clone()
        if not data[].complete:
            return .from_exit_once_unclassified(
                .failure(.expected(State.Error.input_consumed())), storage
            )
        var outcome = data[].complete.take()
        try:
            return .from_exit_once_unclassified(
                .success(outcome^.take()), storage
            )
        except error:
            return .from_exit_once_unclassified(
                .failure(.expected(State.Error.domain(error^))), storage
            )
    except error:
        return .refused(error^, None)
