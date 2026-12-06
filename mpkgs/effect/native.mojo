"""Concrete native exports and reusable Effect program with bounded R."""

from effect import (
    Effect,
    MemoryPlan,
    Partition,
    RegionKey,
    HasMemory,
    PreparedMemory,
    MemoryError,
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.layout import MemoryLayout


comptime NATIVE_SLOTS = 16


@fieldwise_init
struct NativeError(Movable):
    """Keep domain input and complete physical refusal facts distinct."""

    comptime Expected = 1
    comptime Refused = 2
    comptime Interrupted = 3
    comptime Provider = 4
    comptime Defected = 5
    comptime Finalized = 6

    var kind: Int
    var value: Int32
    var refusal: Optional[Refusal]


struct NativeEnvironment(HasMemory):
    var backing: PreparedMemory
    var value: Int32
    var visits: Int

    def __init__(out self, var backing: PreparedMemory, value: Int32):
        self.backing = backing^
        self.value = value
        self.visits = 0

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


struct NativePolicy(FailurePolicy):
    comptime E = NativeError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> NativeError:
        return NativeError(NativeError.Refused, 0, reason^)

    def interruption(self) -> NativeError:
        return NativeError(NativeError.Interrupted, 0, None)

    def provider_failure(self, reason: ProviderFailure) -> NativeError:
        return NativeError(NativeError.Provider, 0, None)

    def defect(self, var reason: Defect) -> NativeError:
        return NativeError(NativeError.Defected, 0, None)

    def finalization(
        self, var reason: Finalization[NativeError]
    ) -> NativeError:
        return NativeError(NativeError.Finalized, 0, None)


def _on_memory(error: MemoryError) -> NativeError:
    return NativeError(NativeError.Refused, 0, Refusal.from_memory(error))


def _read_input(
    capture: Int32, mut environment: NativeEnvironment
) -> Outcome[Int32, NativeError]:
    environment.visits += 1
    if environment.value != 0:
        return Outcome[Int32, NativeError].failure(
            NativeError(NativeError.Expected, environment.value, None)
        )
    return Outcome[Int32, NativeError].success(capture)


def _successful_value(var value: Int32) -> Int32:
    return value + 1


def native_layout() -> MemoryLayout:
    """Size both concrete recipe records and run admission/output records."""
    comptime Program = Effect[Int32, NativeError, NativeEnvironment]
    return Program.sync_recipe_layout[Int32]().maximum(
        Program.sync_execution_layout()
    )


def build_native_program(
    mut construction: PreparedMemory,
) -> Effect[Int32, NativeError, NativeEnvironment]:
    """Build without executing environment access or the pure transform."""
    var start = Effect[Int32, NativeError, NativeEnvironment].leaf[
        Int32, _read_input, _on_memory
    ](0, construction)
    return start^.map[Int32, _successful_value, _on_memory](construction)


def evaluate_native(
    mut environment: NativeEnvironment,
) -> Outcome[Int32, NativeError]:
    var program = build_native_program(environment.memory())
    return program.run(environment, NativePolicy())


struct NativeStorage:
    pass


@export("effect_outcome_succeeded")
def outcome_succeeded(value: Int32) abi("C") -> Int32:
    """Return one for a successful input status and zero for failure."""
    try:
        var layout = native_layout()
        var alignment = max(64, layout.alignment())
        var shape = Partition[NativeStorage](
            NATIVE_SLOTS, layout.size(), alignment
        )
        var root_bytes = (
            PreparedMemory.storage_bytes(0, 0, alignment)
            + shape.storage_bytes()
        )
        var plan = MemoryPlan(root_bytes, alignment)
        var region = plan.partition(shape)
        _ = plan^.seal()
        var selected = region.select(RegionKey[NativeStorage]()).try_clone()
        var environment = NativeEnvironment(selected^, value)
        var status = evaluate_native(environment)
        return 1 if status.is_success() else 0
    except error:
        return 0
