from effect import Effect, HasMemory, Outcome, PreparedMemory, MemoryError
from effect.memory import HasMemory as MemoryCapability
from effect.core import Effect as CoreEffect
from effect.runtime import RunContext, MAXCPUProvider
from effect.concurrent import PreparedQueue, Deferred
from effect.time import Schedule


@fieldwise_init
struct Environment(MemoryCapability):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def read(value: Int, mut env: Environment) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(value + 1)


def refused(error: MemoryError) -> Int:
    return -error.code


def main() raises:
    var construction = PreparedMemory(8, 2048)
    var effect = Effect[Int, Int, Environment].leaf[
        apply=read, on_memory=refused
    ](41, construction)
    _ = effect
