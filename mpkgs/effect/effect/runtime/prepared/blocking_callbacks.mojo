"""Cold conversion of reserved synchronous leaves to owned MAX callbacks."""

from ...core.computation import (
    Effect,
    CompositionRefusal,
    PreparedSyncDescription,
)
from ...core.outcome import Outcome
from ...memory.storage import HasMemory, MemoryError
from ..max_cpu import HasMAXBlockingProvider
from .owned_description import OwnedBlocking


def _call_reserved[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
](
    var callback: PreparedSyncDescription[A, E, R], mut environment: R
) -> Outcome[A, E]:
    return callback._call(environment)


comptime ReservedBlocking[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
] = OwnedBlocking[
    PreparedSyncDescription[A, E, R],
    A,
    E,
    R,
    project,
    _call_reserved[A, E, R],
    False,
]


comptime RetiringReservedBlocking[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
] = OwnedBlocking[
    PreparedSyncDescription[A, E, R],
    A,
    E,
    R,
    project,
    _call_reserved[A, E, R],
    True,
]


def blocking_reserved[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
](var source: Effect[A, E, R]) raises CompositionRefusal[
    Effect[A, E, R]
] -> ReservedBlocking[A, E, R, project]:
    """Lower one reserved leaf without invoking its projection or business body.

    A representation or retention refusal returns the unchanged source. The
    admitted descriptor projects an owned view of R before scheduling on MAX.
    """
    ReservedBlocking[A, E, R, project].audit_capture()
    var callback = source^.into_prepared_sync()
    return ReservedBlocking[A, E, R, project](callback^)


def unsafe_retiring_blocking_reserved[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
](var source: Effect[A, E, R]) raises CompositionRefusal[
    Effect[A, E, R]
] -> RetiringReservedBlocking[A, E, R, project]:
    """Lower a leaf whose result cannot retain its projected worker authority.

    The caller guarantees that neither success nor failure escapes a borrow or
    dependency on the projected R cell. Its physical cell retires before Exit.
    Conversion itself remains cold and preserves the source on refusal.
    """
    RetiringReservedBlocking[A, E, R, project].audit_capture()
    var callback = source^.into_prepared_sync()
    return RetiringReservedBlocking[A, E, R, project](callback^)
