from std.runtime._asyncrt import create_raising_task
from effect.runtime.async_run import RunObserver, observe_run


def abandon(mut observer: RunObserver[Int, Int]):
    # expected-error: abandoned without being explicitly destroyed
    var task = create_raising_task(observe_run(observer))


def main():
    pass
