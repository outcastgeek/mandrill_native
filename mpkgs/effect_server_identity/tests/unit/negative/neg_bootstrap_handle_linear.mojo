"""Negative Proof #70: abandoning linear `IdentityBootstrapHandle` without consuming must fail compilation."""

from effect_server_identity import IdentityBootstrapHandle


def _abandon_bootstrap_handle(var bootstrap: IdentityBootstrapHandle):
    # Must fail at compile time: `IdentityBootstrapHandle` is linear (`not Deinitable`)
    # and MUST be consumed via `apply_bootstrap()` or `discard()`.
    pass


def main():
    pass
