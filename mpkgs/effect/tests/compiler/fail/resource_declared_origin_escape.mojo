from effect.scope.owner import ResourceOwner


def escape() -> ResourceOwner[Pointer[Int, ImmStaticOrigin]]:
    var value = 41
    # expected-error: ImmStaticOrigin
    return ResourceOwner(Pointer(to=value).as_imm())


def main():
    _ = escape()
