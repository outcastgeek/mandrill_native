"""Compile-fail negative test: calling `sign_in_cookie` without `POL_COOKIES` must fail `comptime assert`."""

from effect import EffectConstruction, HasMemory, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    CAP_PASSWORD,
    CompletedLogin,
    IdentityError,
    IdentityHandle,
    POL_BEARER,
)


struct _Env(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


def _missing_cookie_policy(
    identity: IdentityHandle[CAP_PASSWORD, POL_BEARER],
    c: EffectConstruction[IdentityError, _Env],
    var completed: CompletedLogin,
):
    # Must fail `comptime assert`: handle enables only `POL_BEARER`, not `POL_COOKIES`!
    _ = identity.sign_in_cookie(c, completed^)


def main():
    pass
