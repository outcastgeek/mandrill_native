"""Negative Proof #71: passing ordinary `SelfGrant` to `authorize_once_role_recent` must fail compilation."""

from effect import EffectConstruction, HasMemory, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    CAP_ADMIN,
    IdentityError,
    IdentityHandle,
    PERM_OP_ROLE_DELETE,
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


def _self_grant_recent_authz_rejected(
    identity: IdentityHandle[CAP_ADMIN, POL_COOKIES],
    c: EffectConstruction[IdentityError, _Env],
    var actor: SelfGrant,
    role_id: Uuid16,
):
    # Must fail at compile time: `authorize_once_role_recent` requires affine `RecentSelfGrant`!
    _ = identity.authorize_once_role_recent(
        c,
        actor^,
        String("roles.delete"),
        String("roles"),
        role_id,
        PERM_OP_ROLE_DELETE,
    )


def main():
    pass
