"""An owning Snapshot cannot hide a borrowed payload in an owned Effect."""
from effect.concurrent.synchronized_ref import Snapshot
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryError


@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def on_memory(error: MemoryError) -> Int:
    return error.code


def invoke[
    origin: ImmOrigin
](
    capture: Snapshot[Pointer[Int, origin]], mut environment: Environment
) -> Outcome[Int, Int]:
    return .success(0)


def main() raises:
    var value = 17
    var pointer = Pointer(to=value).as_imm()
    var payloads = PreparedMemory(1, 512)
    var construction = PreparedMemory(2, 4096)
    var snapshot = Snapshot(
        payloads.reserve[type_of(pointer)]().initialize(pointer).share()
    )
    comptime Capture = type_of(snapshot)
    # expected-error: stored capture contains a borrowed reference
    var recipe = Effect[Int, Int, Environment].leaf[
        Capture, invoke[origin_of(value)], on_memory
    ](snapshot^, construction)
    _ = recipe^
    _ = value
