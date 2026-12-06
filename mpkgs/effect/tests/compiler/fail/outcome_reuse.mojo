from effect.core.outcome import Outcome


def reuse() raises Int:
    var original = Outcome[Int, Int].success(13)
    _ = original^.take()
    # expected-error: use of uninitialized value
    _ = original^.take()


def main():
    try:
        reuse()
    except error:
        _ = error
