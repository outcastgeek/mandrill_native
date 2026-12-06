from effect.time.cron import CalendarTransitionPolicy


def main():
    # expected-error: call expansion failed
    _ = CalendarTransitionPolicy[False, 4]()
