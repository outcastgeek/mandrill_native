from effect.core.outcome import FailurePolicy, Refusal


@fieldwise_init
# expected-error: does not implement all requirements
struct PartialPolicy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return reason.requested_bytes


def main():
    _ = PartialPolicy()
