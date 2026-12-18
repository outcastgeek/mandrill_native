"""Negative Proof #72a: abandoning linear `CompletedLogin` without consuming or discarding must fail."""

from effect_server_identity import CompletedLogin


def _abandon_completed_login(var completed: CompletedLogin):
    # Must fail at compile time: `CompletedLogin` is linear (`not Deinitable`).
    pass


def main():
    pass
