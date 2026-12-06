from effect import Effect, HasMemory, PreparedMemory
from effect.core.capture import require_owned_capture


@fieldwise_init
struct Environment(HasMemory):
    var backing: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


def reject[origin: MutOrigin]():
    # expected-error: function instantiation failed
    require_owned_capture[Effect[Pointer[Int, origin], Int, Environment]]()


def main():
    var value = 7
    reject[origin_of(value)]()
