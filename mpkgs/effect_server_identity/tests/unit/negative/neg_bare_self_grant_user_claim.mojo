"""Negative Proof #69: passing bare `SelfGrant` to `admin_add_user_claim` must fail compilation."""

from effect import EffectConstruction, HasMemory, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    CAP_ADMIN,
    IdentityError,
    IdentityHandle,
    POL_COOKIES,
    SelfGrant,
    Uuid16,
)


struct _Env(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


def _bare_self_grant_rejected(
    identity: IdentityHandle[CAP_ADMIN, POL_COOKIES],
    c: EffectConstruction[IdentityError, _Env],
    actor: SelfGrant,
    target: Uuid16,
):
    # Must fail at compile time: `admin_add_user_claim` requires an authorized `PermissionGrant`!
    _ = identity.admin_add_user_claim(
        c, actor, target, String("permission"), String("orders.write")
    )


def main():
    pass
