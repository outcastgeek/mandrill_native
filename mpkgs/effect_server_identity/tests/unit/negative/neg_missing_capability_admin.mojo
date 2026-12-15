"""Compile-fail negative test: calling `admin_assign_role` without `CAP_ADMIN` must fail `comptime assert`."""

from effect import EffectConstruction, HasMemory, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    CAP_PASSWORD,
    IdentityError,
    IdentityHandle,
    POL_COOKIES,
    PermissionGrant,
    Uuid16,
)


struct _Env(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


def _missing_admin_capability(
    identity: IdentityHandle[CAP_PASSWORD, POL_COOKIES],
    c: EffectConstruction[IdentityError, _Env],
    var perm: PermissionGrant,
):
    # Must fail `comptime assert`: handle enables only `CAP_PASSWORD`, not `CAP_ADMIN`!
    _ = identity.admin_assign_role(c, perm^, Uuid16(), String("Admin"))


def main():
    pass
