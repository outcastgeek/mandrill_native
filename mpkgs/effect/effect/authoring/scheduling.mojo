"""Infer Effect and schedule roles while retaining existing time capabilities."""
from ..core.computation import Effect
from ..memory.storage import PreparedMemory, MemoryError
from ..time.schedule import Duration, Schedule
from ..time.jitter import JitteredSchedule
from ..time.random import HasRandom
from ..time.clock_wait import ClockSleep, HasPreparedClock
from ..time.scheduled import (
    ScheduledEnvironment,
    retry as _retry,
    repeat as _repeat,
)
from ..time.timeout import timeout as _timeout
from ..time.policies.core import TypedSchedule
from ..time.policies.sampling import ScheduleSampling


def _wait[
    E: Movable & Deinitable, R: ScheduledEnvironment & HasPreparedClock
](delay: Duration, mut environment: R) -> ClockSleep[E]:
    return ClockSleep[E].prepare(
        environment.wait_clock(), environment.memory(), delay
    )


def timeout[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock,
    //,
    on_timeout: def() thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    duration: Duration,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R]:
    """Infer source roles; preserve lazy timeout selection and loser settlement.
    """
    return _timeout[A, E, R, on_timeout, on_memory](
        program^, duration, construction
    )


def retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    policy: Schedule,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R]:
    """Retry expected failures using the deterministic legacy counter policy."""
    return _retry[A, E, R, ClockSleep[E], _wait[E, R], on_memory](
        program^, policy, construction
    )


def repeat[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    policy: Schedule,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R]:
    """Repeat successes using the deterministic legacy counter policy."""
    return _repeat[A, E, R, ClockSleep[E], _wait[E, R], on_memory](
        program^, policy, construction
    )


def retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock & HasRandom,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    policy: JitteredSchedule,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R]:
    """Keep randomized legacy policies constrained to R's random capability."""
    return _retry[A, E, R, ClockSleep[E], _wait[E, R], on_memory](
        program^, policy, construction
    )


def repeat[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock & HasRandom,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    policy: JitteredSchedule,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R]:
    """Keep randomized legacy policies constrained to R's random capability."""
    return _repeat[A, E, R, ClockSleep[E], _wait[E, R], on_memory](
        program^, policy, construction
    )


def retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock,
    O: Movable & Deinitable,
    S: ScheduleSampling,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    var policy: TypedSchedule[E, O, S],
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where not S.requires_random:
    """Infer typed retry input/output roles without requiring random for deterministic policy.
    """
    return _retry[A, E, R, ClockSleep[E], _wait[E, R], on_memory, O, S](
        program^, policy^, construction
    )


def repeat[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock,
    O: Movable & Deinitable,
    S: ScheduleSampling,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    var policy: TypedSchedule[A, O, S],
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where not S.requires_random:
    """Infer typed repeat input/output roles without requiring random for deterministic policy.
    """
    return _repeat[A, E, R, ClockSleep[E], _wait[E, R], on_memory, O, S](
        program^, policy^, construction
    )


def retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock & HasRandom,
    O: Movable & Deinitable,
    S: ScheduleSampling,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    var policy: TypedSchedule[E, O, S],
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where S.requires_random:
    """Infer randomized retry roles while preserving the random requirement."""
    return _retry[A, E, R, ClockSleep[E], _wait[E, R], on_memory, O, S](
        program^, policy^, construction
    )


def repeat[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock & HasRandom,
    O: Movable & Deinitable,
    S: ScheduleSampling,
    //,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    var policy: TypedSchedule[A, O, S],
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, E, R] where S.requires_random:
    """Infer randomized repeat roles while preserving the random requirement."""
    return _repeat[A, E, R, ClockSleep[E], _wait[E, R], on_memory, O, S](
        program^, policy^, construction
    )
