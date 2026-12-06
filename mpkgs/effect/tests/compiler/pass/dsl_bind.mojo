from effect import (
    Effect,
    HasMemory,
    leaf,
    prepared,
    MemoryError,
    PreparedMemory,
    Outcome,
)


@fieldwise_init
struct Environment(HasMemory):
    var backing: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


def start(var value: Int, mut env: Environment) -> Outcome[Int, Int]:
    _ = env
    return Outcome[Int, Int].success(value)


def next_step(var value: Int, mut env: Environment) -> Outcome[Int, Int]:
    _ = env
    return Outcome[Int, Int].success(value)


def classify(var error: Int) -> Int:
    return error


def memory_error(error: MemoryError) -> Int:
    return -error.code


def text_step(
    var value: Int, mut env: Environment
) -> Effect[String, Int, Environment]:
    return Effect[String, Int, Environment].succeed_once[memory_error](
        String(value), env.memory()
    )


def length_step(
    var value: String, mut env: Environment
) -> Effect[Int, Int, Environment]:
    return Effect[Int, Int, Environment].succeed[memory_error](
        value.byte_length(), env.memory()
    )


def main():
    comptime program = leaf[operation=start]().bind[next_step=next_step]()
    comptime mapped = program.map_error[transform=classify]()
    _ = mapped
    comptime dynamic = leaf[operation=start]().bind_effect[
        next_step=text_step
    ]().bind_effect[next_step=length_step]()
    _ = dynamic
    comptime entry = prepared[factory=text_step]().bind_effect[
        next_step=length_step
    ]()
    _ = entry
    _ = program.either()
    _ = program.option()
    _ = entry.either()
    _ = entry.option()
