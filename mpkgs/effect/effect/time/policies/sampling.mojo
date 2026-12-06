"""Typed schedule random-capability requirements and one-sample helpers."""
from ...core.computation import HasMemory
from ...core.outcome import Defect
from ..random import HasRandom, UnitInterval, validated_sample


trait ScheduleSampling(Deinitable, Movable):
    comptime requires_random: Bool

    @staticmethod
    def sample[
        Env: HasMemory
    ](mut environment: Env) raises Defect -> Optional[UnitInterval]:
        """Select one sample for a decision; custom markers may override."""
        comptime if Self.requires_random:
            comptime if conforms_to(Env, HasRandom):
                return validated_sample(environment)
            else:
                comptime assert False, "randomized sampling requires HasRandom"
        else:
            return None


struct Deterministic(ImplicitlyCopyable, ScheduleSampling):
    comptime requires_random = False


struct Randomized(ImplicitlyCopyable, ScheduleSampling):
    comptime requires_random = True


struct CombinedSampling[L: ScheduleSampling, R: ScheduleSampling](
    ImplicitlyCopyable, ScheduleSampling
):
    comptime requires_random = Self.L.requires_random or Self.R.requires_random


def sample_deterministic[
    R: HasMemory
](mut environment: R) -> Optional[UnitInterval]:
    """A deterministic decision consumes no random capability."""
    return None


def sample_randomized[
    R: HasRandom
](mut environment: R) raises Defect -> Optional[UnitInterval]:
    """Draw one validated value for the entire composed decision."""
    return validated_sample(environment)
