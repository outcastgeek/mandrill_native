"""Compile-fail negative test: replaying an affine `RecentSelfGrant` must be rejected by Mojo."""

from effect import EffectConstruction, HasMemory, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    CAP_PASSWORD,
    IdentityError,
    IdentityHandle,
    POL_COOKIES,
    RecentSelfGrant,
    SecretBytes,
)


struct _Env(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


def _replay_recent_grant(
    identity: IdentityHandle[CAP_PASSWORD, POL_COOKIES],
    c: EffectConstruction[IdentityError, _Env],
    var grant: RecentSelfGrant,
    var cur: SecretBytes,
    var next1: SecretBytes,
    var next2: SecretBytes,
):
    _ = identity.change_password(c, grant^, cur^, next1^)
    # Must fail at compile time: `grant` was already consumed above!
    _ = identity.change_password(c, grant^, next2^, SecretBytes())


def main():
    pass
