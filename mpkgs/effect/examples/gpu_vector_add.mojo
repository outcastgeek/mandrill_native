"""Two GPU Effects share a caller-selected aggregate budget and host inputs."""
from max.gpu import global_idx
from max.gpu.host import DeviceContext
from layout import ImmTileTensor, MutTileTensor, row_major
from effect.runtime.gpu import (
    BinaryInputs,
    GPUError,
    GPUProvider,
    HasGPU,
    submit_binary,
)
from effect.memory.storage import (
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
    SlotLease,
)
from effect.core.computation import Effect
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.runtime.async_run import start_effect

comptime N = 128
comptime shape = row_major[N]()


struct Construction:
    pass


struct Work:
    pass


struct Inputs:
    pass


struct DeviceState:
    pass


struct Results:
    pass


def vector_add(
    left: ImmTileTensor[.float32, type_of(shape), ImmUnsafeUntrackedOrigin],
    right: ImmTileTensor[.float32, type_of(shape), ImmUnsafeUntrackedOrigin],
    result: MutTileTensor[.float32, type_of(shape), MutUnsafeUntrackedOrigin],
    count: Int32,
):
    comptime assert (
        left.flat_rank == 1 and right.flat_rank == 1 and result.flat_rank == 1
    )
    var index = global_idx.x
    if index < Int(count):
        result[index] = left[index] + right[index]


@fieldwise_init
struct Environment(HasGPU):
    var frames: PreparedMemory
    var results: PreparedMemory
    var device: GPUProvider

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def gpu_memory(ref self) -> ref[self] PreparedMemory:
        return self.results

    def gpu(ref self) -> ref[self] GPUProvider:
        return self.device

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.frames.try_clone(),
            self.results.try_clone(),
            self.device.try_clone(),
        )


struct Errors(FailurePolicy):
    comptime E = GPUError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> GPUError:
        return GPUError(100 + reason.code)

    def interruption(self) -> GPUError:
        return GPUError(201)

    def provider_failure(self, reason: ProviderFailure) -> GPUError:
        return GPUError(300 + reason.code)

    def defect(self, reason: Defect) -> GPUError:
        return GPUError(401)

    def finalization(self, var reason: Finalization[GPUError]) -> GPUError:
        return GPUError(501)


def memory_error(error: MemoryError) -> GPUError:
    return GPUError(100 + error.code)


def total(var result: SlotLease[Array[Float32, N]]) -> Int:
    var sum = 0
    for value in result.value():
        sum += Int(value)
    return sum


def selected_context() -> Optional[DeviceContext[]]:
    # Device selection belongs to this application. The Effect never creates
    # or substitutes a context on behalf of its caller.
    try:
        return DeviceContext()
    except:
        return None


def require[A: Movable](var result: Outcome[A, GPUError]) raises -> A:
    try:
        return result^.take()
    except error:
        raise Error(
            String(t"GPU driver admission failed with code {error.code}")
        )


def display(label: StaticString, var result: Outcome[Int, GPUError]):
    try:
        print(label, "host total:", result^.take())
    except error:
        if error.code == GPUError.unavailable:
            print(label, "typed GPUError.unavailable; no GPU work accepted")
        else:
            print(label, "typed GPU failure code:", error.code)


def run_pair(
    var first: Effect[Int, GPUError, Environment],
    var second: Effect[Int, GPUError, Environment],
    env: Environment,
) raises:
    var first_start = start_effect(Errors(), first^, env.try_clone())
    var first_driver, first_observer = require(first_start^)
    var second_start = start_effect(Errors(), second^, env.try_clone())
    var second_driver, second_observer = require(second_start^)
    # Poll both independent jobs before draining either result. Overlapping
    # jobs share the byte budget and retain distinct completion-event custody.
    var first_done = first_driver.poll()
    var second_done = second_driver.poll()
    print(
        "currently accepted GPU jobs and device bytes:",
        env.device.active_count(),
        env.device.in_flight_bytes(),
    )
    while not first_done or not second_done:
        if not first_done:
            first_done = first_driver.poll()
        if not second_done:
            second_done = second_driver.poll()
    guard case .some(var first_result) = first_observer.poll() else:
        raise Error("first driver settled without its result")
    guard case .some(var second_result) = second_observer.poll() else:
        raise Error("second driver settled without its result")
    display("first", first_result^)
    display("second", second_result^)


def main() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var recipes = plan.partition(Partition[Construction](64, 8192))
    var work = plan.partition(Partition[Work](128, 16384))
    var input_region = plan.partition(Partition[Inputs](2, 4096))
    var state_region = plan.partition(Partition[DeviceState](4, 4096))
    var result_region = plan.partition(Partition[Results](2, 4096))
    var construction = recipes.select(RegionKey[Construction]()).try_clone()
    var inputs = input_region.select(RegionKey[Inputs]()).try_clone()
    var state = state_region.select(RegionKey[DeviceState]()).try_clone()
    var results = result_region.select(RegionKey[Results]()).try_clone()
    var left = (
        inputs.reserve[Array[Float32, N]]()
        .initialize(Array[Float32, N](fill=1))
        .share()
    )
    var right = (
        inputs.reserve[Array[Float32, N]]()
        .initialize(Array[Float32, N](fill=2))
        .share()
    )
    var env = Environment(
        work.select(RegionKey[Work]()).try_clone(),
        results.try_clone(),
        GPUProvider(selected_context(), state, 2 * 3 * N * 4),
    )
    var backing = plan^.seal()
    var first = submit_binary[
        .float32, N, Environment, vector_add, memory_error
    ](BinaryInputs(left.try_clone(), right.try_clone()), construction).map[
        Int, total, memory_error
    ](
        construction
    )
    var second = submit_binary[
        .float32, N, Environment, vector_add, memory_error
    ](BinaryInputs(left^, right^), construction).map[Int, total, memory_error](
        construction
    )
    print(
        "two cold recipes constructed; accepted submissions:",
        env.device.submissions(),
    )
    run_pair(first^, second^, env)
    env.device.close()
    _ = backing^
