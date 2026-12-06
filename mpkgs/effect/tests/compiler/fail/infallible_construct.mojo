from effect.core.infallible import Infallible


def main():
    # expected-error: missing required argument: '_never'
    var impossible = Infallible()
    _ = impossible
