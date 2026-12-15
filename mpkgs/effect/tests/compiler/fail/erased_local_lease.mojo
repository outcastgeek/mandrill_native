from effect.memory.storage import ErasedLease, PreparedMemory


@fieldwise_init
struct LocalView[origin: ImmOrigin](Movable):
    var view: Pointer[Int, Self.origin]

    def __deinit__(deinit self):
        print(self.view[])


def hold() raises -> ErasedLease:
    var local = 42
    var memory = PreparedMemory(1, 512)
    var view = LocalView(Pointer(to=local).as_imm())
    # expected-error: stored capture contains a borrowed reference or opaque field
    return memory.reserve[type_of(view)]().initialize(view^).erase()


def main() raises:
    var state = hold()
    _ = state^
