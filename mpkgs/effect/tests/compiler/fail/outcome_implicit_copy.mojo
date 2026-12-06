from effect import Outcome


def consume(var value: Outcome[Int, Int]):
    _ = value


def main():
    var value = Outcome[Int, Int].success(7)
    # expected-error: cannot be implicitly copied
    consume(value)
    _ = value.is_success()
