"""Public account registration view (`POST /identity/register`), locked strictly to `customer` role."""

from effect import Effect, EffectConstruction, RegionAllocator
from effect.encoding.owned import EncodingBytes
from effect_server_identity import (
    IdentityError,
    LoginResult,
    PERM_OP_MEMBERSHIP_ADD,
    PERM_TARGET_ACCOUNT,
    RegisteredAccount,
    SecretBytes,
)
from mer import MerError, MerRequest, MerResponse
from ...env import CafeEnv
from ...schemas import extract_credentials_body
from ..errors import (
    CafeError,
    mer_http_err,
    on_id_mem,
    on_mer_cafe_mem,
    register_id_err_to_mer,
)
from ..http import (
    BODY_MEDIA_JSON,
    BODY_MEDIA_UNSUPPORTED,
    client_rate_limit_key,
    enforce_cafe_rate_limit,
    parse_body_media_type,
    read_cafe_body,
)
from .register_roles import RegisterCap, register_assign_customer_role


def _register_after_login(
    var cap: RegisterCap, var login_res: LoginResult, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var username, _pw, uid, _old_actor = cap^.into_parts()
    _ = _pw^
    _ = _old_actor^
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
    if not login_res.is_completed():
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "role_grant_login_failed"), c.memory())
    try:
        var split = env.identity().split_completed_login(
            login_res.take_completed()
        )
        var actor, recent = split^.into_parts()
        _ = recent^
        var perm_eff = env.identity().authorize_once_permission(
            id_c,
            actor,
            String("membership.add"),
            String("accounts"),
            PERM_TARGET_ACCOUNT,
            uid,
            PERM_OP_MEMBERSHIP_ADD,
        )
        var next_cap = RegisterCap(
            username^, SecretBytes(), uid, Optional(actor^)
        )
        return perm_eff^.map_error_with_storage[
            Int, MerError[CafeError], register_id_err_to_mer
        ](c, 0).flat_map_once_with_storage[
            RegisterCap, MerResponse, register_assign_customer_role
        ](
            c, next_cap^
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](
            MerError[CafeError].domain(CafeError.from_identity(err)),
            env.memory(),
        )


def _register_after_create(
    var cap: RegisterCap, var reg: RegisteredAccount, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var username, password, _uid, _actor = cap^.into_parts()
    _ = _actor^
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
    var login_eff = env.identity().login(
        id_c,
        username.copy(),
        password^,
        persistent=False,
        lockout_on_failure=False,
    )
    var next_cap = RegisterCap(username^, SecretBytes(), reg.user_id)
    return login_eff^.map_error_with_storage[
        Int, MerError[CafeError], register_id_err_to_mer
    ](c, 0).flat_map_once_with_storage[
        RegisterCap, MerResponse, _register_after_login
    ](
        c, next_cap^
    )


def _handle_register_body(
    var media: UInt8, var body: EncodingBytes, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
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
    var ctrl_alloc: RegionAllocator
    try:
        ctrl_alloc = RegionAllocator(env.control_memory())
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    var username: String
    var pw_for_reg: SecretBytes
    try:
        username, pw_for_reg = extract_credentials_body(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
            ctrl_alloc,
        )
    except werr:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(werr)), env.memory())
    if username.byte_length() == 0 or pw_for_reg.byte_len() == 0:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](
            mer_http_err(UInt16(400), "username_and_password_required"),
            c.memory(),
        )
    var pw_for_cap: SecretBytes
    try:
        pw_for_cap = pw_for_reg.try_clone_in_region(ctrl_alloc)
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    var reg_eff = env.identity().register(id_c, username.copy(), pw_for_reg^)
    return reg_eff^.map_error_with_storage[
        Int, MerError[CafeError], register_id_err_to_mer
    ](c, 0).flat_map_once_with_storage[
        RegisterCap, MerResponse, _register_after_create
    ](
        c, RegisterCap(username^, pw_for_cap^)
    )


def register_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `POST /identity/register`."""
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(400), "invalid_request")
        )
    var media = parse_body_media_type(scope)
    if media == BODY_MEDIA_UNSUPPORTED:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(415), "unsupported_media_type")
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = req.effect_construction[CafeError]()
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    var body_eff = read_cafe_body(req).flat_map_once_with_storage[
        UInt8, MerResponse, _handle_register_body
    ](c, media)
    return enforce_cafe_rate_limit(
        req, client_rate_limit_key(scope, "register"), body_eff^
    )
