"""Post-registration `customer`-only role and `orders.write` claim assignment."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    IdentityError,
    PermissionGrant,
    SecretBytes,
    SelfGrant,
    Uuid16,
)
from mer import MerError, MerResponse
from ...env import CafeEnv
from ...schemas import RegisterResponse
from ..errors import (
    CafeError,
    on_id_mem,
    on_mer_cafe_mem,
    register_id_err_to_mer,
)
from ..http import render_json_dto_response


struct RegisterCap(Movable, UnsafeAuditedCapture):
    var username: String
    var password: SecretBytes
    var user_id: Uuid16
    var actor: Optional[SelfGrant]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var username: String,
        var password: SecretBytes,
        user_id: Uuid16 = Uuid16.nil(),
        var actor: Optional[SelfGrant] = None,
    ):
        self.username = username^
        self.password = password^
        self.user_id = user_id.copy()
        self.actor = actor^

    def into_parts(
        deinit self,
    ) -> Tuple[String, SecretBytes, Uuid16, Optional[SelfGrant]]:
        return (self.username^, self.password^, self.user_id^, self.actor^)


def _register_finish_ok(
    var cap: RegisterCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var uname, pw, _uid, actor = cap^.into_parts()
    _ = pw^
    _ = actor^
    return render_json_dto_response(
        RegisterResponse(True, uname^, String("customer")), env, UInt16(201)
    )


def _after_customer_role(
    var cap: RegisterCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    if not cap.actor:
        return _register_finish_ok(cap^, NoneType(), env)
    var actor = cap.actor.take()
    var uid = cap.user_id.copy()
    var claim_eff = env.identity().admin_add_user_claim(
        id_c, actor, uid, String("permission"), String("orders.write")
    )
    cap.actor = Optional(actor^)
    return claim_eff^.map_error_with_storage[
        Int, MerError[CafeError], register_id_err_to_mer
    ](c, 0).flat_map_once_with_storage[
        RegisterCap, MerResponse, _register_finish_ok
    ](
        c, cap^
    )


def register_assign_customer_role(
    var cap: RegisterCap, var perm: PermissionGrant, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Assign strictly the `customer` role (public registration never grants `operator`/`barista`).
    """
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var uid = cap.user_id.copy()
    var eff = env.identity().admin_assign_role(
        id_c, perm^, uid, String("customer")
    )
    return eff^.map_error_with_storage[
        Int, MerError[CafeError], register_id_err_to_mer
    ](c, 0).flat_map_once_with_storage[
        RegisterCap, MerResponse, _after_customer_role
    ](
        c, cap^
    )
