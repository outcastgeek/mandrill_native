from effect import Outcome


def main():
    var value = Outcome[Int, Int].success(7)
    # expected-error: cannot call function that may raise in a context that cannot raise
    _ = value^.take()
