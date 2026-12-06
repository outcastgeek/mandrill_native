"""Compile rejection: replacing a linear field abandons its prior obligation."""


struct LinearToken(not Deinitable else "call finish", Movable):
    var value: Int

    def __init__(out self, value: Int):
        self.value = value

    def finish(deinit self):
        _ = self.value


struct Holder(not Deinitable else "call finish", Movable):
    var token: LinearToken

    def __init__(out self):
        self.token = LinearToken(7)

    def finish(deinit self):
        self.token^.finish()


# expected-error: abandoned without being explicitly destroyed
def overwrite(mut holder: Holder):
    holder.token = LinearToken(9)


def main():
    var holder = Holder()
    overwrite(holder)
    holder^.finish()
