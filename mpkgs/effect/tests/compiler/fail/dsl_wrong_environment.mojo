from effect import HasMemory, leaf, PreparedMemory, Outcome


@fieldwise_init
struct Environment(HasMemory):
    var backing: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


def start(var value: Int, mut env: Environment) -> Outcome[Int, Int]:
    _ = env
    return Outcome[Int, Int].success(value)


def next_step(var value: Int, mut env: Int) -> Outcome[Int, Int]:
    _ = env
    return Outcome[Int, Int].success(value)


def classify(var error: Int) -> Int:
    return error


def main():
    # expected-error: value passed to 'next_step' cannot be converted from 'def next_step(var value: Int, mut env: Int) thin -> Outcome[Int, Int]' to 'def(var Int, mut Environment) thin -> Outcome[B, Int]'
    comptime program = leaf[operation=start]().bind[next_step=next_step]()
    comptime mapped = program.map_error[transform=classify]()
    _ = mapped
