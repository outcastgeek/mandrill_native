"""Owned Effect runs admitted through explicit independent work/cleanup frames."""
from ..core.computation import Effect
from ..core.capture import require_owned_capture
from ..core.outcome import FailurePolicy
from ..memory.frames import RunFrames
from ..memory.storage import HasMemory, MemoryError
from .poll import RunContext
from .wake import _RunWake
from .async_run import (
    EffectOperation,
    CancellableEffectOperation,
    HasCancellation,
    RunDriver,
    RunObserver,
    unsafe_owned_run,
)


def try_owned_run_with_frames[
    A: Movable & Deinitable,
    R: HasMemory & Deinitable,
    P: FailurePolicy & Deinitable,
    //,
](
    frames: RunFrames,
    var policy: P,
    var recipe: Effect[A, P.E, R],
    var environment: R,
    *,
    wake: Bool = False,
) raises MemoryError -> Tuple[
    RunDriver[EffectOperation[A, R, P]], RunObserver[A, P.E]
]:
    """Admit before polling. Admission raises MemoryError; execution delivers A/E.
    """
    require_owned_capture[A]()
    require_owned_capture[P.E]()
    require_owned_capture[R]()
    require_owned_capture[P]()
    var runtime = RunContext()
    frames._configure_context(runtime)
    if wake:
        runtime._wake = _RunWake.prepare(frames.work())
        runtime._enable_cancellation(frames.work())
    var operation = EffectOperation[A, R, P](
        recipe^,
        environment^,
        policy^,
        admitted_memory=frames.work().try_clone(),
    )
    # SAFETY: EffectOperation owns recipe/R/policy and retires its cursor first;
    # no constructor starts business work or exposes internal cursor pointers.
    var driver, observer = unsafe_owned_run(frames.work(), operation^)
    driver._context.value().value() = runtime^
    return (driver^, observer^)


def try_owned_run_cancellable_with_frames[
    A: Movable & Deinitable,
    R: HasMemory & HasCancellation & Deinitable,
    P: FailurePolicy & Deinitable,
    //,
](
    frames: RunFrames,
    var policy: P,
    var recipe: Effect[A, P.E, R],
    var environment: R,
) raises MemoryError -> Tuple[
    RunDriver[CancellableEffectOperation[A, R, P]], RunObserver[A, P.E]
]:
    """Select external cancellation on first poll; preserve the internal handle.
    """
    require_owned_capture[A]()
    require_owned_capture[P.E]()
    require_owned_capture[R]()
    require_owned_capture[P]()
    var runtime = RunContext()
    frames._configure_context(runtime)
    runtime._wake = _RunWake.prepare(frames.work())
    runtime._enable_cancellation(frames.work())
    var inner = EffectOperation[A, R, P](
        recipe^,
        environment^,
        policy^,
        admitted_memory=frames.work().try_clone(),
    )
    var operation = CancellableEffectOperation[A, R, P](inner^)
    # SAFETY: the wrapper owns the same guarded recipe/R/policy plus checked
    # external-source ownership; the selector remains cold until its first poll.
    var driver, observer = unsafe_owned_run(frames.work(), operation^)
    driver._context.value().value() = runtime^
    return (driver^, observer^)
