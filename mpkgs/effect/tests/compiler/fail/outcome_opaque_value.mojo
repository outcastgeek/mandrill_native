from effect.core.capture import require_owned_capture
from effect.core.outcome import Outcome


def main():
    # expected-error: opaque field without audited ownership evidence
    require_owned_capture[Outcome[Pointer[Int, MutUnsafeUntrackedOrigin], Int]]()
