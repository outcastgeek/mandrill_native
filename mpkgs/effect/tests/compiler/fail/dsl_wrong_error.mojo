from effect import HasMemory, leaf, PreparedMemory, Outcome


@fieldwise_init
struct Environment(HasMemory):
    var backing: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


def start(var value: Int, mut env: Environment) -> Outcome[Int, Int]:
    _ = env
    return Outcome[Int, Int].success(value)


def next_step(var value: Int, mut env: Environment) -> Outcome[Int, String]:
    _ = env
    return Outcome[Int, String].success(value)


def classify(var error: Int) -> Int:
    return error


def main():
    # expected-error: value passed to 'next_step' cannot be converted from 'def next_step(var value: Int, mut env: Environment) thin -> Outcome[Int, String]' to 'def(var Int, mut Environment) thin -> Outcome[Int, Int]'
    comptime program = leaf[operation=start]().bind[next_step=next_step]()
    comptime mapped = program.map_error[transform=classify]()
    _ = mapped
