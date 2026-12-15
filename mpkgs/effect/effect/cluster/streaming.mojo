"""Owned cold chunk publication, observation, acknowledgement and reclamation."""
from std.builtin.rebind import rebind_var
from ..core.computation import Effect, Exit
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..core.identity import _ErasedIdentity
from ..memory.storage import HasMemory, PreparedMemory, MemoryError
from ..time.duration import UtcMillis
from .identity import ClusterRequestId, ClusterObserverId
from .typed import ClusterAddress, ClaimToken, _check
from .types import (
    HasClusterMessageStore,
    SavedChunk,
    StoreObservation,
    StoreMutation,
    ChunkSequence,
    ClusterAddress as _Address,
    ClaimToken as _Token,
)
from .operations import _once


def _save[
    R: HasMemory & HasClusterMessageStore
](
    var value: Tuple[_Token[R.Store.Key], SavedChunk[R.Store.Bytes], Int],
    mut env: R,
) -> Outcome[StoreMutation, R.Store.Error]:
    try:
        return Outcome[StoreMutation, R.Store.Error].success(
            env.cluster_message_store().save_chunk_now(
                value[0], value[1], value[2]
            )
        )
    except error:
        return Outcome[StoreMutation, R.Store.Error].failure(error^)


def save_chunk[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var token: ClaimToken,
    var chunk: SavedChunk[R.Store.Bytes],
    now: UtcMillis,
    mut construction: PreparedMemory,
) -> Effect[StoreMutation, R.Store.Error, R]:
    _check[R]()
    var erased: _Token[_ErasedIdentity]
    try:
        erased = token^._erase()
    except error:
        return Effect[StoreMutation, R.Store.Error, R].from_exit_once[
            on_memory
        ](
            Exit[StoreMutation, R.Store.Error].failure(
                FailureReason[R.Store.Error].defected(
                    Defect.library(
                        LibraryDefect.MissingInterpreterOutcome, code=error.code
                    )
                )
            ),
            construction,
        )
    # SAFETY: _check fixes the retained key owner representation exactly.
    var raw = rebind_var[_Token[R.Store.Key]](erased^)
    return _once[
        StoreMutation,
        Tuple[_Token[R.Store.Key], SavedChunk[R.Store.Bytes], Int],
        R,
        _save[R],
        on_memory,
    ]((raw^, chunk^, Int(now.value())), construction)


def _address[
    R: HasMemory & HasClusterMessageStore
](var value: ClusterAddress) -> _Address[R.Store.Key]:
    _check[R]()
    # SAFETY: the compile-time check fixes the exact checked erasure layout.
    return rebind_var[_Address[R.Store.Key]](value^._erase())


def _request[
    R: HasMemory & HasClusterMessageStore
](var value: ClusterRequestId) -> R.Store.Key:
    _check[R]()
    # SAFETY: only the exact typed request role selects this retained owner tag.
    return rebind_var[R.Store.Key](
        _ErasedIdentity.from_stable[
            ClusterRequestId.RoleType, ClusterRequestId.RoleType.ROLE_TAG
        ](value^)
    )


def _observer[
    R: HasMemory & HasClusterMessageStore
](var value: ClusterObserverId) -> R.Store.Key:
    _check[R]()
    # SAFETY: only the exact typed observer role selects this retained owner tag.
    return rebind_var[R.Store.Key](
        _ErasedIdentity.from_stable[
            ClusterObserverId.RoleType, ClusterObserverId.RoleType.ROLE_TAG
        ](value^)
    )


def _observe[
    R: HasMemory & HasClusterMessageStore
](
    var value: Tuple[
        _Address[R.Store.Key], R.Store.Key, R.Store.Key, Optional[ChunkSequence]
    ],
    mut env: R,
) -> Outcome[
    StoreObservation[R.Store.Bytes, R.Store.ChunkCapacity], R.Store.Error
]:
    try:
        return Outcome[
            StoreObservation[R.Store.Bytes, R.Store.ChunkCapacity],
            R.Store.Error,
        ].success(
            env.cluster_message_store().observe_now(
                value[0], value[1], value[2], value[3]
            )
        )
    except error:
        return Outcome[
            StoreObservation[R.Store.Bytes, R.Store.ChunkCapacity],
            R.Store.Error,
        ].failure(error^)


def observe[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var address: ClusterAddress,
    var request: ClusterRequestId,
    var observer: ClusterObserverId,
    after: Optional[ChunkSequence],
    mut construction: PreparedMemory,
) -> Effect[
    StoreObservation[R.Store.Bytes, R.Store.ChunkCapacity], R.Store.Error, R
]:
    _check[R]()
    return _once[
        StoreObservation[R.Store.Bytes, R.Store.ChunkCapacity],
        Tuple[
            _Address[R.Store.Key],
            R.Store.Key,
            R.Store.Key,
            Optional[ChunkSequence],
        ],
        R,
        _observe[R],
        on_memory,
    ](
        (
            _address[R](address^),
            _request[R](request^),
            _observer[R](observer^),
            after,
        ),
        construction,
    )


def _ack_chunk[
    R: HasMemory & HasClusterMessageStore
](
    var value: Tuple[
        _Address[R.Store.Key], R.Store.Key, R.Store.Key, ChunkSequence
    ],
    mut env: R,
) -> Outcome[StoreMutation, R.Store.Error]:
    try:
        return Outcome[StoreMutation, R.Store.Error].success(
            env.cluster_message_store().acknowledge_chunk_now(
                value[0], value[1], value[2], value[3]
            )
        )
    except error:
        return Outcome[StoreMutation, R.Store.Error].failure(error^)


def acknowledge_chunk[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var address: ClusterAddress,
    var request: ClusterRequestId,
    var observer: ClusterObserverId,
    sequence: ChunkSequence,
    mut construction: PreparedMemory,
) -> Effect[StoreMutation, R.Store.Error, R]:
    _check[R]()
    return _once[
        StoreMutation,
        Tuple[_Address[R.Store.Key], R.Store.Key, R.Store.Key, ChunkSequence],
        R,
        _ack_chunk[R],
        on_memory,
    ](
        (
            _address[R](address^),
            _request[R](request^),
            _observer[R](observer^),
            sequence,
        ),
        construction,
    )


def _ack_reply[
    R: HasMemory & HasClusterMessageStore
](
    var value: Tuple[_Address[R.Store.Key], R.Store.Key, R.Store.Key],
    mut env: R,
) -> Outcome[StoreMutation, R.Store.Error]:
    try:
        return Outcome[StoreMutation, R.Store.Error].success(
            env.cluster_message_store().acknowledge_reply_now(
                value[0], value[1], value[2]
            )
        )
    except error:
        return Outcome[StoreMutation, R.Store.Error].failure(error^)


def acknowledge_reply[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var address: ClusterAddress,
    var request: ClusterRequestId,
    var observer: ClusterObserverId,
    mut construction: PreparedMemory,
) -> Effect[StoreMutation, R.Store.Error, R]:
    _check[R]()
    return _once[
        StoreMutation,
        Tuple[_Address[R.Store.Key], R.Store.Key, R.Store.Key],
        R,
        _ack_reply[R],
        on_memory,
    ](
        (_address[R](address^), _request[R](request^), _observer[R](observer^)),
        construction,
    )


def _detach[
    R: HasMemory & HasClusterMessageStore
](
    var value: Tuple[_Address[R.Store.Key], R.Store.Key, R.Store.Key],
    mut env: R,
) -> Outcome[Bool, R.Store.Error]:
    try:
        return Outcome[Bool, R.Store.Error].success(
            env.cluster_message_store().detach_observer_now(
                value[0], value[1], value[2]
            )
        )
    except error:
        return Outcome[Bool, R.Store.Error].failure(error^)


def detach_observer[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](
    var address: ClusterAddress,
    var request: ClusterRequestId,
    var observer: ClusterObserverId,
    mut construction: PreparedMemory,
) -> Effect[Bool, R.Store.Error, R]:
    _check[R]()
    return _once[
        Bool,
        Tuple[_Address[R.Store.Key], R.Store.Key, R.Store.Key],
        R,
        _detach[R],
        on_memory,
    ](
        (_address[R](address^), _request[R](request^), _observer[R](observer^)),
        construction,
    )


def _cleanup[
    R: HasMemory & HasClusterMessageStore
](var now: Int, mut env: R) -> Outcome[Int, R.Store.Error]:
    try:
        return Outcome[Int, R.Store.Error].success(
            env.cluster_message_store().cleanup_now(now)
        )
    except error:
        return Outcome[Int, R.Store.Error].failure(error^)


def cleanup[
    R: HasMemory & HasClusterMessageStore,
    on_memory: def(MemoryError) thin -> R.Store.Error,
](now: UtcMillis, mut construction: PreparedMemory) -> Effect[
    Int, R.Store.Error, R
]:
    return _once[Int, Int, R, _cleanup[R], on_memory](
        Int(now.value()), construction
    )
