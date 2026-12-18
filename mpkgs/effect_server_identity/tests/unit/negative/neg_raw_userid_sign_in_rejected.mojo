"""Negative Proof #72b: passing raw String user ID to `sign_in_cookie` instead of `CompletedLogin` must fail."""

from effect import EffectConstruction, HasMemory, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    CAP_PASSWORD,
    IdentityError,
    IdentityHandle,
    POL_COOKIES,
)


struct _Env(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


def _raw_userid_sign_in_rejected(
    identity: IdentityHandle[CAP_PASSWORD, POL_COOKIES],
    c: EffectConstruction[IdentityError, _Env],
):
    # Must fail at compile time: `sign_in_cookie` requires linear `CompletedLogin`, never raw user ID!
    _ = identity.sign_in_cookie(c, String("forged-user-id"))


def main():
    pass
