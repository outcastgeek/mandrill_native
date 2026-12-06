from effect import Deadline, MonotonicClock


def main():
    var clock = MonotonicClock()
    # expected-error: value passed to 'instant' cannot be converted from 'Duration' to 'UtcMillis'
    _ = Deadline.at(clock.now())
