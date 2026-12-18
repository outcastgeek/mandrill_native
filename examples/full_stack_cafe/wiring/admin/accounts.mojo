"""Runtime RBAC account & membership/claim API views (`/admin/accounts*`) enforcing `ScopeGrant` and `PermissionGrant`."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from effect_server_identity import (
    IdentityError,
    PERM_OP_ACCOUNT_MUTATION,
    PERM_OP_MEMBERSHIP_ADD,
    PERM_OP_MEMBERSHIP_REMOVE,
    PERM_TARGET_ACCOUNT,
    PermissionGrant,
    Uuid16,
)
from mer import (
    MerError,
    MerRequest,
    MerResponse,
    env_effect_construction,
    env_fail,
)
from ...env import CafeEnv
from ...schemas import (
    AdminAccountItem,
    AdminAccountListResponse,
    AdminMutationResponse,
    extract_admin_account_claim,
    extract_admin_account_role,
)
from ..errors import (
    CafeError,
    id_err_to_mer,
    mer_http_err,
    on_id_mem,
    on_mer_cafe_mem,
)
from ..http import (
    BODY_MEDIA_JSON,
    BODY_MEDIA_UNSUPPORTED,
    parse_body_media_type,
    read_cafe_body,
    render_json_dto_response,
)
from .helpers import load_authorized_accounts_effect, parse_uuid16_rfc4122


# ---------------------------------------------------------------------------
# 1. `GET /admin/accounts` — Authorized Account Listing (`ScopeGrant` + `accounts_page`)
# ---------------------------------------------------------------------------


def _render_accounts_list_json(
    var cap: Int, var accounts: List[AdminAccountItem], mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = cap
    return render_json_dto_response(
        AdminAccountListResponse(accounts^, None), env, UInt16(200)
    )


def admin_list_accounts_view(
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound env-first view for `GET /admin/accounts` (`permission="admin.accounts.manage"`)."""
    var grant_opt = env.mer_request().identity_grant()
    if not grant_opt:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(401), "unauthorized")
        )
    var sg = grant_opt.take()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var actor = sg.borrow_self_grant(env.identity().raw_handle())
    return load_authorized_accounts_effect(
        env, actor
    ).flat_map_once_with_storage[Int, MerResponse, _render_accounts_list_json](
        c, 0
    )


# ---------------------------------------------------------------------------
# 2. `POST /admin/accounts/roles/{assign,revoke}` (`PermissionGrant` + `admin_assign/remove_role`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _AccountOpBodyCap(Movable, UnsafeAuditedCapture):
    var media: UInt8
    var is_add: Bool

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[UInt8, Bool]:
        return (self.media, self.is_add)


@fieldwise_init
struct _AccountRoleMutationCap(Movable, UnsafeAuditedCapture):
    var user_uuid: Uuid16
    var role_name: String
    var is_assign: Bool

    @staticmethod
    def audit_capture():
        Uuid16.audit_capture()

    def into_parts(deinit self) -> Tuple[Uuid16, String, Bool]:
        return (self.user_uuid, self.role_name^, self.is_assign)


def _after_account_role_mutated(
    var cap: _AccountRoleMutationCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var _uuid, role_name, is_assign = cap^.into_parts()
    var action = (
        String("account.role.assign")
        if is_assign
        else String("account.role.revoke")
    )
    return render_json_dto_response(
        AdminMutationResponse(True, action^, role_name^), env, UInt16(200)
    )


def _after_account_role_perm(
    var cap: _AccountRoleMutationCap, var perm: PermissionGrant, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        _ = perm^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var eff = (
        env.identity().admin_assign_role(
            id_c, perm^, cap.user_uuid, cap.role_name
        )
        if cap.is_assign
        else env.identity().admin_remove_role(
            id_c, perm^, cap.user_uuid, cap.role_name
        )
    )
    return eff^.map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](
        c, 0
    ).flat_map_once_with_storage[
        _AccountRoleMutationCap, MerResponse, _after_account_role_mutated
    ](
        c, cap^
    )


def _handle_account_role_body(
    var cap: _AccountOpBodyCap, var body: EncodingBytes, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var media, is_assign = cap^.into_parts()
    var grant_opt = env.mer_request().identity_grant()
    if not grant_opt:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(401), "unauthorized")
        )
    var sg = grant_opt.take()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var user_id_str: String
    var role_name: String
    try:
        var inp = extract_admin_account_role(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
        )
        user_id_str, role_name = inp^.into_parts()
    except werr:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, MerError[CafeError].from_web(werr)
        )
    guard case .some(user_uuid) = parse_uuid16_rfc4122(user_id_str) else:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(400), "invalid_user_id")
        )
    var actor = sg.borrow_self_grant(env.identity().raw_handle())
    var op = (
        PERM_OP_MEMBERSHIP_ADD if is_assign else PERM_OP_MEMBERSHIP_REMOVE
    )
    var act_name = (
        String("membership.add") if is_assign else String("membership.remove")
    )
    return (
        env.identity()
        .authorize_once_permission(
            id_c,
            actor,
            act_name,
            String("accounts"),
            PERM_TARGET_ACCOUNT,
            user_uuid,
            op,
        )
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            _AccountRoleMutationCap, MerResponse, _after_account_role_perm
        ](c, _AccountRoleMutationCap(user_uuid, role_name^, is_assign))
    )


def _admin_mutate_account_role_view(
    mut req: MerRequest, is_assign: Bool
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(400), "invalid_request")
        )
    var media = parse_body_media_type(scope)
    if media == BODY_MEDIA_UNSUPPORTED:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(415), "unsupported_media_type")
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = req.effect_construction[CafeError, CafeEnv]()
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return read_cafe_body(req).flat_map_once_with_storage[
        _AccountOpBodyCap, MerResponse, _handle_account_role_body
    ](c, _AccountOpBodyCap(media, is_assign))


def admin_assign_account_role_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound view for `POST /admin/accounts/roles/assign` (`permission="admin.accounts.manage"`)."""
    return _admin_mutate_account_role_view(req, True)


def admin_revoke_account_role_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound view for `POST /admin/accounts/roles/revoke` (`permission="admin.accounts.manage"`)."""
    return _admin_mutate_account_role_view(req, False)


# ---------------------------------------------------------------------------
# 3. `POST /admin/accounts/claims/{add,remove}` (`PermissionGrant`, NEVER `SelfGrant`!)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _AccountClaimMutationCap(Movable, UnsafeAuditedCapture):
    var user_uuid: Uuid16
    var claim_type: String
    var claim_value: String
    var is_add: Bool

    @staticmethod
    def audit_capture():
        Uuid16.audit_capture()

    def into_parts(deinit self) -> Tuple[Uuid16, String, String, Bool]:
        return (
            self.user_uuid,
            self.claim_type^,
            self.claim_value^,
            self.is_add,
        )


def _after_account_claim_mutated(
    var cap: _AccountClaimMutationCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var _uuid, ctype, cval, is_add = cap^.into_parts()
    var action = (
        String("account.claim.add")
        if is_add
        else String("account.claim.remove")
    )
    var target = ctype + String("=") + cval
    return render_json_dto_response(
        AdminMutationResponse(True, action^, target^), env, UInt16(200)
    )


def _after_account_claim_perm(
    var cap: _AccountClaimMutationCap,
    var perm: PermissionGrant,
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        _ = perm^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var eff = (
        env.identity().admin_add_user_claim(
            id_c, perm^, cap.user_uuid, cap.claim_type, cap.claim_value
        )
        if cap.is_add
        else env.identity().admin_remove_user_claim(
            id_c, perm^, cap.user_uuid, cap.claim_type, cap.claim_value
        )
    )
    return eff^.map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](
        c, 0
    ).flat_map_once_with_storage[
        _AccountClaimMutationCap, MerResponse, _after_account_claim_mutated
    ](
        c, cap^
    )


def _handle_account_claim_body(
    var cap: _AccountOpBodyCap, var body: EncodingBytes, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var media, is_add = cap^.into_parts()
    var grant_opt = env.mer_request().identity_grant()
    if not grant_opt:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(401), "unauthorized")
        )
    var sg = grant_opt.take()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var user_id_str: String
    var claim_type: String
    var claim_value: String
    try:
        var inp = extract_admin_account_claim(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
        )
        user_id_str, claim_type, claim_value = inp^.into_parts()
    except werr:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, MerError[CafeError].from_web(werr)
        )
    guard case .some(user_uuid) = parse_uuid16_rfc4122(user_id_str) else:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(400), "invalid_user_id")
        )
    var actor = sg.borrow_self_grant(env.identity().raw_handle())
    var act_name = (
        String("accounts.claim.add")
        if is_add
        else String("accounts.claim.remove")
    )
    return (
        env.identity()
        .authorize_once_permission(
            id_c,
            actor,
            act_name,
            String("accounts"),
            PERM_TARGET_ACCOUNT,
            user_uuid,
            PERM_OP_ACCOUNT_MUTATION,
        )
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            _AccountClaimMutationCap, MerResponse, _after_account_claim_perm
        ](
            c,
            _AccountClaimMutationCap(
                user_uuid, claim_type^, claim_value^, is_add
            ),
        )
    )


def _admin_mutate_account_claim_view(
    mut req: MerRequest, is_add: Bool
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(400), "invalid_request")
        )
    var media = parse_body_media_type(scope)
    if media == BODY_MEDIA_UNSUPPORTED:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(415), "unsupported_media_type")
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = req.effect_construction[CafeError, CafeEnv]()
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return read_cafe_body(req).flat_map_once_with_storage[
        _AccountOpBodyCap, MerResponse, _handle_account_claim_body
    ](c, _AccountOpBodyCap(media, is_add))


def admin_add_account_claim_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound view for `POST /admin/accounts/claims/add` (`permission="admin.accounts.manage"`)."""
    return _admin_mutate_account_claim_view(req, True)


def admin_remove_account_claim_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound view for `POST /admin/accounts/claims/remove` (`permission="admin.accounts.manage"`)."""
    return _admin_mutate_account_claim_view(req, False)
