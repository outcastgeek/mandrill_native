from effect import (
    BorrowedEnvironment,
    Defect,
    Effect,
    FailurePolicy,
    Finalization,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
    ProviderFailure,
    Refusal,
    RunDriver,
    borrowed_leaf,
    start_effect,
)


@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory
    var offset: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def read(input: Int, mut env: Environment) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(input + env.offset)


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var value: Refusal) -> Int:
        return -value.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def defect(self, var reason: Defect) -> Int:
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -50


def refusal(error: MemoryError) -> Int:
    return -error.code


def escape_input() raises MemoryError -> ref[ImmStaticOrigin] Int:
    var local = 42
    var environment = BorrowedEnvironment(
        local, Environment(PreparedMemory(1, 512), 0)
    )
    # expected-error: cannot return reference with incompatible origin
    return environment.input()


from effect.runtime.async_run import EffectOperation


def escape[
    origin: ImmOrigin
](
    var recipe: Effect[Int, Int, BorrowedEnvironment[Int, Environment, origin]],
    var environment: BorrowedEnvironment[Int, Environment, origin],
) -> Optional[
    RunDriver[
        EffectOperation[
            Int, BorrowedEnvironment[Int, Environment, origin], Policy
        ]
    ]
]:
    try:
        var driver, observer = start_effect(
            Policy(), recipe^, environment^
        ).take()
        _ = observer^
        return driver^
    except:
        return None


def main() raises:
    var local = 41
    var storage = PreparedMemory(12, 2048)
    # expected-error: value passed to 'use' cannot be converted
    _ = borrowed_leaf[apply=read, on_memory=refusal, use=escape](
        local,
        Environment(storage.try_clone(), 1),
        storage,
    )
