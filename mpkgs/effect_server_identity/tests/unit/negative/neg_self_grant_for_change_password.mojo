"""Compile-fail negative test: passing regular `SelfGrant` to `change_password` must fail."""

from effect import EffectConstruction, HasMemory, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    CAP_PASSWORD,
    IdentityError,
    IdentityHandle,
    POL_COOKIES,
    SecretBytes,
    SelfGrant,
)


struct _Env(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


def _wrong_grant_type(
    identity: IdentityHandle[CAP_PASSWORD, POL_COOKIES],
    c: EffectConstruction[IdentityError, _Env],
    var grant: SelfGrant,
    var cur: SecretBytes,
    var nxt: SecretBytes,
):
    # Must fail at compile time: `change_password` requires affine `RecentSelfGrant`, not `SelfGrant`!
    _ = identity.change_password(c, grant^, cur^, nxt^)


def main():
    pass
