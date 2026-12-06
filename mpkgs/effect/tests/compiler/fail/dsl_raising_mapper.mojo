from effect import HasMemory, leaf, PreparedMemory, Outcome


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


def classify(var error: Int) raises Int -> Int:
    return error


def main():
    comptime program = leaf[operation=start]().bind[next_step=next_step]()
    # expected-error: value passed to 'transform' cannot be converted from 'def classify(var error: Int) raises Int thin -> Int' to 'def(var Int) thin -> E2', function must not be 'raises'
    comptime mapped = program.map_error[transform=classify]()
    _ = mapped
