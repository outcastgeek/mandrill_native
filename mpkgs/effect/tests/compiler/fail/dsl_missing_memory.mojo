from effect import HasMemory, leaf, PreparedMemory, Outcome


@fieldwise_init
struct Environment(Movable):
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


def main():
    # expected-error: argument type 'Environment' does not conform to trait 'HasMemory'
    comptime program = leaf[operation=start]().bind[next_step=next_step]()
    comptime mapped = program.map_error[transform=classify]()
    _ = mapped
