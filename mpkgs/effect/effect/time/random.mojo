"""Validated random samples from a capability chosen by the running R."""

from std.random.philox import Random as Philox

from ..core.computation import Effect, Exit, HasMemory
from ..memory.storage import MemoryError, PreparedMemory
from ..core.outcome import Defect, FailureReason, LibraryDefect
from ..core.capture import UnsafeAuditedCapture


struct UnitInterval(Equatable, ImplicitlyCopyable, Movable):
    """A finite sample in the inclusive interval [0, 1]."""

    comptime InvalidSample = 401
    var _unsafe_value: Float64

    def __init__(out self, value: Float64) raises Defect:
        if not (0 <= value and value <= 1):
            raise Self._invalid()
        self._unsafe_value = value

    @staticmethod
    def _invalid() -> Defect:
        return Defect.library(
            LibraryDefect.InvalidRandomSample, code=Self.InvalidSample
        )

    def get(self) -> Float64:
        return self._unsafe_value

    def __eq__(self, other: Self) -> Bool:
        return self.get() == other.get()


trait Random(Deinitable, Movable):
    def sample(mut self) raises Defect -> UnitInterval:
        ...


trait HasRandom(HasMemory):
    comptime RandomType: Random

    def random[
        origin: MutOrigin
    ](ref[origin] self) -> ref[origin] Self.RandomType:
        ...


struct PhiloxRandom(Random, UnsafeAuditedCapture):
    """Own an independent instance of the standard library Philox generator."""

    var _generator: Philox[10]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # This wrapper owns a standard-library generator constructed from scalar
        # seeds; it accepts no application borrow or captured callback.
        pass

    def __init__(out self, seed: UInt64, subsequence: UInt64 = 0):
        self._generator = Philox(seed=seed, subsequence=subsequence)

    def sample(mut self) raises Defect -> UnitInterval:
        return UnitInterval(Float64(self._generator.step_uniform()[0]))


@fieldwise_init
struct RandomFn[
    State: Movable & Deinitable,
    draw: def(mut State) thin raises Defect -> UnitInterval,
](Random):
    """Use an explicit state value and a typed sampling function."""

    var state: Self.State

    def sample(mut self) raises Defect -> UnitInterval:
        return Self.draw(self.state)


def _sample[
    R: HasRandom, E: Movable & Deinitable
](unused: NoneType, mut environment: R) -> Exit[UnitInterval, E]:
    try:
        return Exit[UnitInterval, E].success(validated_sample(environment))
    except defect:
        return Exit[UnitInterval, E].failure(FailureReason[E].defected(defect^))


def validated_sample[
    R: HasRandom
](mut environment: R) raises Defect -> UnitInterval:
    """Check the sample again at the environment provider boundary."""
    return UnitInterval(environment.random().sample().get())


def random_sample[
    R: HasRandom,
    E: Movable & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[UnitInterval, E, R]:
    """Draw only once execution admits the output; classify defects at run."""

    return Effect[UnitInterval, E, R].leaf_reason[
        NoneType, _sample[R, E], on_memory
    ](None, construction)
