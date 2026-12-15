"""Arbitrary GPUWork, owning captures, caller A/E, and host admission."""
from gpu_vector_add import Environment, selected_context
from effect.runtime.gpu import GPUWork, GPUProvider, GPUError, submit
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from max.gpu.host import DeviceContext
from std.atomic import Atomic
from std.testing import assert_equal


@fieldwise_init
struct OwnedError(Movable):
    var code: Int
    var diagnostic: String


@fieldwise_init
struct Capture(Movable):
    var message: String
    var factories: SharedSlot[Atomic[Int64]]


def portable_noop():
    pass


struct Work(GPUWork):
    comptime A = String
    comptime E = OwnedError
    var _result: Optional[String]

    def __init__(out self, var result: String):
        self._result = result^

    def enqueue(mut self, context: DeviceContext[]) raises:
        context.enqueue_function[portable_noop](grid_dim=1, block_dim=1)

    def finish(mut self) -> Outcome[String, OwnedError]:
        return Outcome[String, OwnedError].success(self._result.take())


def make(
    capture: Capture, mut env: Environment
) raises MemoryError -> Outcome[Work, OwnedError]:
    # SAFETY: capture owns the admitted atomic cell across this synchronous use.
    _ = capture.factories._unsafe_mut_pointer()[].fetch_add(1)
    return Outcome[Work, OwnedError].success(Work(capture.message))


def gpu_error(error: GPUError) -> OwnedError:
    return OwnedError(error.code, "GPU preflight")


def memory_error(error: MemoryError) -> OwnedError:
    return OwnedError(100 + error.code, "host admission")


struct Errors(FailurePolicy):
    comptime E = OwnedError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> OwnedError:
        return OwnedError(100 + reason.code, "host admission")

    def interruption(self) -> OwnedError:
        return OwnedError(201, "interrupted")

    def provider_failure(self, reason: ProviderFailure) -> OwnedError:
        return OwnedError(300 + reason.code, "provider failure")

    def defect(self, var reason: Defect) -> OwnedError:
        return OwnedError(401, "driver retired")

    def finalization(self, var reason: Finalization[OwnedError]) -> OwnedError:
        return OwnedError(501, "finalization")


def failure_code(var result: Outcome[String, OwnedError]) -> Int:
    try:
        _ = result^.take()
    except error:
        return error.code
    return 0


def main() raises:
    var memory = PreparedMemory(12, 4096)
    var control = PreparedMemory(4, 256)
    var factories = (
        control.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var recipe = submit[
        Capture, Work, Environment, make, gpu_error, memory_error
    ](
        Capture("caller-owned result", factories.try_clone()),
        0,
        memory,
    )
    # No copy conformance is required for capture, work, A or E.
    assert_equal(factories.value().load(), Int64(0))
    var selected = selected_context()
    var env = Environment(
        PreparedMemory(0, 512),
        PreparedMemory(0, 512),
        GPUProvider(selected, control, 0),
    )
    assert_equal(
        failure_code(recipe.run(env, Errors())), 100 + MemoryError.NoSlot
    )
    assert_equal(factories.value().load(), Int64(0))
    var available = Environment(
        PreparedMemory(16, 4096),
        PreparedMemory(0, 512),
        GPUProvider(selected, control, 0),
    )
    if selected:
        var result = String()
        var code = 0
        try:
            result = recipe.run(available, Errors()).take()
        except error:
            code = error.code
        assert_equal(code, 0)
        assert_equal(result, "caller-owned result")
        assert_equal(factories.value().load(), Int64(1))
        print(
            "generic GPUWork: move-only capture/error, custom A, host refusal"
            " before factory and retry PASS"
        )
    else:
        assert_equal(
            failure_code(recipe.run(available, Errors())), GPUError.unavailable
        )
        assert_equal(factories.value().load(), Int64(0))
        print(
            "generic GPUWork: host refusal and typed unavailable PASS; kernel"
            " not executed"
        )
