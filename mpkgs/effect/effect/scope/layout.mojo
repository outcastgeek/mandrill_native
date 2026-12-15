"""Compiler-derived demands for concrete scope control records.

These describe the named controls. Callers also fund their opaque acquisition,
body and release operations using those producers' concrete layout witnesses.
"""
from .owner import (
    _ScopeMetadata,
    _ResourceCell,
    _Finalizer,
    _Registration,
    _StandaloneRelease,
    _StandaloneSync,
)
from .acquisition import ResourceAcquisition, _CapturedRelease, _EffectAcquire
from .finalization import _Ensured, _Recipes
from ..memory.layout import MemoryLayout
from ..core.outcome import CleanupRecord, PrimaryOutcome, FailureReason
from ..core.computation import Effect, HasMemory
from ..runtime.poll import PendingOperation


def ensuring_execution_layout[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
]() -> MemoryLayout:
    """Exact execution, recipe, and cleanup layout for `ensuring` / `on_interrupt`.
    """
    comptime Op = _Ensured[A, E, R, False]
    comptime Cap = _Recipes[A, E, R]
    return (
        Effect[A, E, R]
        .pending_execution_layout[Op]()
        .maximum(Effect[A, E, R].direct_pending_recipe_layout[Cap, Op]())
        .maximum(MemoryLayout.of[CleanupRecord[E]]())
    )


def scope_execution_layout[E: Movable & Deinitable]() -> MemoryLayout:
    return MemoryLayout.of[_ScopeMetadata[E]]()


def resource_execution_layout[
    T: Movable & Deinitable, E: Movable & Deinitable, F: Movable & Deinitable
](release: F) -> MemoryLayout:
    """Four resource records, sized for an owning concrete release capture."""
    return (
        MemoryLayout.of[_ResourceCell[T]]()
        .maximum(MemoryLayout.of[_Finalizer[T, F]]())
        .maximum(MemoryLayout.of[_Registration[E]]())
        .maximum(MemoryLayout.of[CleanupRecord[E]]())
    )


def pending_resource_execution_layout[
    T: Movable & Deinitable, E: Movable & Deinitable, Op: PendingOperation
]() -> MemoryLayout:
    return (
        MemoryLayout.of[_ResourceCell[T]]()
        .maximum(MemoryLayout.of[_Finalizer[T, Optional[Op]]]())
        .maximum(MemoryLayout.of[_Registration[E]]())
        .maximum(MemoryLayout.of[CleanupRecord[E]]())
    )


def standalone_execution_layout[
    E: Movable & Deinitable, F: Movable & Deinitable
](release: F) -> MemoryLayout:
    return (
        MemoryLayout.of[_StandaloneSync[F]]()
        .maximum(MemoryLayout.of[_Registration[E]]())
        .maximum(MemoryLayout.of[CleanupRecord[E]]())
    )


def standalone_pending_execution_layout[
    C: Movable & Deinitable, E: Movable & Deinitable, Op: PendingOperation
]() -> MemoryLayout:
    return (
        MemoryLayout.of[_StandaloneRelease[C, Op]]()
        .maximum(MemoryLayout.of[_Registration[E]]())
        .maximum(MemoryLayout.of[CleanupRecord[E]]())
    )


def effect_acquisition_execution_layout[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Release: PendingOperation,
    release: def(C, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> Release,
]() -> MemoryLayout:
    """Handoff wrapper + resource controls; the acquisition graph has its own demand.
    """
    comptime Op = ResourceAcquisition[
        C, T, E, _EffectAcquire[T, E, R], Release, release
    ]
    return (
        Effect[Op.A, E, R]
        .pending_execution_layout[Op]()
        .maximum(MemoryLayout.of[_ResourceCell[T]]())
        .maximum(MemoryLayout.of[_Finalizer[T, _CapturedRelease[C, Release]]]())
        .maximum(MemoryLayout.of[_Registration[E]]())
        .maximum(MemoryLayout.of[CleanupRecord[E]]())
    )
