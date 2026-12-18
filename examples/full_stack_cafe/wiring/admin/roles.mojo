"""Runtime RBAC role & role-claim API views (`/admin/roles*`) enforcing `RecentSelfGrant`, `ConcurrencyStamp`, and `RoleGrant`."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from effect_server_identity import (
    IdentityError,
    PERM_OP_ROLE_CLAIM_ADD,
    PERM_OP_ROLE_CLAIM_REMOVE,
    PERM_OP_ROLE_CREATE,
    PERM_OP_ROLE_DELETE,
    PERM_OP_ROLE_RENAME,
    PERM_TARGET_ROLES,
    PermissionGrant,
    RecentSelfGrant,
    RoleGrant,
    RoleView,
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
    AdminMutationResponse,
    AdminRoleItem,
    AdminRoleListResponse,
    extract_admin_role_claim,
    extract_admin_role_delete,
    extract_admin_role_name,
    extract_admin_role_rename,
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
from .helpers import (
    load_authorized_roles_effect,
    parse_uuid16_rfc4122,
    stepup_recent_login_effect,
    verify_role_concurrency_stamp_effect,
)


# ---------------------------------------------------------------------------
# 1. `GET /admin/roles` — Authorized Role Listing (`ScopeGrant` + `roles_page`)
# ---------------------------------------------------------------------------


def _render_roles_list_json(
    var cap: Int, var roles: List[AdminRoleItem], mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = cap
    return render_json_dto_response(
        AdminRoleListResponse(roles^, None), env, UInt16(200)
    )


def admin_list_roles_view(
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound env-first view for `GET /admin/roles` (`permission="admin.roles.manage"`)."""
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
    return load_authorized_roles_effect(env, actor).flat_map_once_with_storage[
        Int, MerResponse, _render_roles_list_json
    ](c, 0)


# ---------------------------------------------------------------------------
# 2. `POST /admin/roles` — Create Role (`RecentSelfGrant` + `PERM_OP_ROLE_CREATE`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _RoleBodyActorCap(Movable, UnsafeAuditedCapture):
    var actor_username: String
    var media: UInt8

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[String, UInt8]:
        return (self.actor_username^, self.media)


def _after_role_created(
    var cap: Int, var role_view: RoleView, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = cap
    return render_json_dto_response(
        AdminMutationResponse(True, String("role.create"), role_view.name.copy()),
        env,
        UInt16(201),
    )


def _after_create_role_perm(
    var role_name: String, var perm: PermissionGrant, mut env: CafeEnv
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
    return (
        env.identity()
        .create_role(id_c, perm^, role_name)
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[Int, MerResponse, _after_role_created](c, 0)
    )


def _after_create_role_recent(
    var role_name: String, var recent: RecentSelfGrant, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        _ = recent^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return (
        env.identity()
        .authorize_once_permission_recent(
            id_c,
            recent^,
            String("roles.create"),
            String("roles"),
            PERM_TARGET_ROLES,
            Uuid16.nil(),
            PERM_OP_ROLE_CREATE,
        )
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            String, MerResponse, _after_create_role_perm
        ](c, role_name^)
    )


def _handle_create_role_body(
    var cap: _RoleBodyActorCap, var body: EncodingBytes, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var actor_username, media = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var role_name: String
    var password: String
    try:
        var inp = extract_admin_role_name(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
        )
        role_name, password = inp^.into_parts()
    except werr:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, MerError[CafeError].from_web(werr)
        )
    return stepup_recent_login_effect(
        env, actor_username, password
    ).flat_map_once_with_storage[
        String, MerResponse, _after_create_role_recent
    ](
        c, role_name^
    )


def admin_create_role_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound view for `POST /admin/roles` (`permission="admin.roles.manage"`, CSRF + `RecentSelfGrant`)."""
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(400), "invalid_request")
        )
    guard case .some(var actor_uname) = req.authenticated_userid() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(401), "unauthorized")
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
        _RoleBodyActorCap, MerResponse, _handle_create_role_body
    ](c, _RoleBodyActorCap(actor_uname^, media))


# ---------------------------------------------------------------------------
# 3. `POST /admin/roles/rename` — Rename Role (`ConcurrencyStamp` + `RecentSelfGrant` + `RoleGrant`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _RenameRoleCap(Movable, UnsafeAuditedCapture):
    var actor_username: String
    var role_uuid: Uuid16
    var new_name: String
    var password: String

    @staticmethod
    def audit_capture():
        Uuid16.audit_capture()

    def into_parts(deinit self) -> Tuple[String, Uuid16, String, String]:
        return (
            self.actor_username^,
            self.role_uuid,
            self.new_name^,
            self.password^,
        )


def _after_role_renamed(
    var cap: Int, var role_view: RoleView, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = cap
    return render_json_dto_response(
        AdminMutationResponse(True, String("role.rename"), role_view.name.copy()),
        env,
        UInt16(200),
    )


def _after_rename_role_grant(
    var new_name: String, var role_grant: RoleGrant, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        _ = role_grant^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return (
        env.identity()
        .rename_role(id_c, role_grant^, new_name)
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[Int, MerResponse, _after_role_renamed](c, 0)
    )


def _after_rename_role_recent(
    var cap: _RenameRoleCap, var recent: RecentSelfGrant, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var _actor, role_uuid, new_name, _pw = cap^.into_parts()
    _ = _actor^
    _ = _pw^
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        _ = recent^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return (
        env.identity()
        .authorize_once_role_recent(
            id_c,
            recent^,
            String("roles.rename"),
            String("roles"),
            role_uuid,
            PERM_OP_ROLE_RENAME,
        )
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            String, MerResponse, _after_rename_role_grant
        ](c, new_name^)
    )


def _after_rename_stamp_ok(
    var cap: _RenameRoleCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return stepup_recent_login_effect(
        env, cap.actor_username, cap.password
    ).flat_map_once_with_storage[
        _RenameRoleCap, MerResponse, _after_rename_role_recent
    ](
        c, cap^
    )


def _handle_rename_role_body(
    var cap: _RoleBodyActorCap, var body: EncodingBytes, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var actor_username, media = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var role_id: String
    var new_name: String
    var stamp: String
    var password: String
    try:
        var inp = extract_admin_role_rename(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
        )
        role_id, new_name, stamp, password = inp^.into_parts()
    except werr:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, MerError[CafeError].from_web(werr)
        )
    guard case .some(role_uuid) = parse_uuid16_rfc4122(role_id) else:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(400), "invalid_role_id")
        )
    return verify_role_concurrency_stamp_effect(
        env, role_id, stamp
    ).flat_map_once_with_storage[
        _RenameRoleCap, MerResponse, _after_rename_stamp_ok
    ](
        c, _RenameRoleCap(actor_username^, role_uuid, new_name^, password^)
    )


def admin_rename_role_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound view for `POST /admin/roles/rename` (`permission="admin.roles.manage"`)."""
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(400), "invalid_request")
        )
    guard case .some(var actor_uname) = req.authenticated_userid() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(401), "unauthorized")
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
        _RoleBodyActorCap, MerResponse, _handle_rename_role_body
    ](c, _RoleBodyActorCap(actor_uname^, media))


# ---------------------------------------------------------------------------
# 4. `POST /admin/roles/delete` — Delete Role (`ConcurrencyStamp` + `RecentSelfGrant` + `RoleGrant`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _DeleteRoleCap(Movable, UnsafeAuditedCapture):
    var actor_username: String
    var role_id_str: String
    var role_uuid: Uuid16
    var password: String

    @staticmethod
    def audit_capture():
        Uuid16.audit_capture()

    def into_parts(deinit self) -> Tuple[String, String, Uuid16, String]:
        return (
            self.actor_username^,
            self.role_id_str^,
            self.role_uuid,
            self.password^,
        )


def _after_role_deleted(
    var role_id_str: String, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    return render_json_dto_response(
        AdminMutationResponse(True, String("role.delete"), role_id_str^),
        env,
        UInt16(200),
    )


def _after_delete_role_grant(
    var role_id_str: String, var role_grant: RoleGrant, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        _ = role_grant^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return (
        env.identity()
        .delete_role(id_c, role_grant^)
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[String, MerResponse, _after_role_deleted](
            c, role_id_str^
        )
    )


def _after_delete_role_recent(
    var cap: _DeleteRoleCap, var recent: RecentSelfGrant, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var _actor, role_id_str, role_uuid, _pw = cap^.into_parts()
    _ = _actor^
    _ = _pw^
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        _ = recent^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return (
        env.identity()
        .authorize_once_role_recent(
            id_c,
            recent^,
            String("roles.delete"),
            String("roles"),
            role_uuid,
            PERM_OP_ROLE_DELETE,
        )
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            String, MerResponse, _after_delete_role_grant
        ](c, role_id_str^)
    )


def _after_delete_stamp_ok(
    var cap: _DeleteRoleCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return stepup_recent_login_effect(
        env, cap.actor_username, cap.password
    ).flat_map_once_with_storage[
        _DeleteRoleCap, MerResponse, _after_delete_role_recent
    ](
        c, cap^
    )


def _handle_delete_role_body(
    var cap: _RoleBodyActorCap, var body: EncodingBytes, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var actor_username, media = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var role_id: String
    var stamp: String
    var password: String
    try:
        var inp = extract_admin_role_delete(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
        )
        role_id, stamp, password = inp^.into_parts()
    except werr:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, MerError[CafeError].from_web(werr)
        )
    guard case .some(role_uuid) = parse_uuid16_rfc4122(role_id) else:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(400), "invalid_role_id")
        )
    return verify_role_concurrency_stamp_effect(
        env, role_id, stamp
    ).flat_map_once_with_storage[
        _DeleteRoleCap, MerResponse, _after_delete_stamp_ok
    ](
        c, _DeleteRoleCap(actor_username^, role_id^, role_uuid, password^)
    )


def admin_delete_role_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound view for `POST /admin/roles/delete` (`permission="admin.roles.manage"`)."""
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(400), "invalid_request")
        )
    guard case .some(var actor_uname) = req.authenticated_userid() else:
        return req.fail[MerResponse, CafeError, CafeEnv](
            mer_http_err(UInt16(401), "unauthorized")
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
        _RoleBodyActorCap, MerResponse, _handle_delete_role_body
    ](c, _RoleBodyActorCap(actor_uname^, media))


# ---------------------------------------------------------------------------
# 5. `POST /admin/roles/claims/{add,remove}` — Role Claims (`RoleGrant` + `ConcurrencyStamp`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct _RoleClaimBodyCap(Movable, UnsafeAuditedCapture):
    var media: UInt8
    var is_add: Bool

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[UInt8, Bool]:
        return (self.media, self.is_add)


@fieldwise_init
struct _RoleClaimMutationCap(Movable, UnsafeAuditedCapture):
    var role_uuid: Uuid16
    var claim_type: String
    var claim_value: String
    var is_add: Bool

    @staticmethod
    def audit_capture():
        Uuid16.audit_capture()

    def into_parts(deinit self) -> Tuple[Uuid16, String, String, Bool]:
        return (
            self.role_uuid,
            self.claim_type^,
            self.claim_value^,
            self.is_add,
        )


def _after_role_claim_mutated(
    var cap: _RoleClaimMutationCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var _uuid, ctype, cval, is_add = cap^.into_parts()
    var action = (
        String("role.claim.add") if is_add else String("role.claim.remove")
    )
    var target = ctype + String("=") + cval
    return render_json_dto_response(
        AdminMutationResponse(True, action^, target^), env, UInt16(200)
    )


def _after_role_claim_grant(
    var cap: _RoleClaimMutationCap, var role_grant: RoleGrant, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        _ = role_grant^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var eff = (
        env.identity().add_role_claim(
            id_c, role_grant^, cap.claim_type, cap.claim_value
        )
        if cap.is_add
        else env.identity().remove_role_claim(
            id_c, role_grant^, cap.claim_type, cap.claim_value
        )
    )
    return eff^.map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](
        c, 0
    ).flat_map_once_with_storage[
        _RoleClaimMutationCap, MerResponse, _after_role_claim_mutated
    ](
        c, cap^
    )


def _after_role_claim_stamp_ok(
    var cap: _RoleClaimMutationCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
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
    var actor = sg.borrow_self_grant(env.identity().raw_handle())
    var op = (
        PERM_OP_ROLE_CLAIM_ADD if cap.is_add else PERM_OP_ROLE_CLAIM_REMOVE
    )
    var act_name = (
        String("roles.claim.add") if cap.is_add else String("roles.claim.remove")
    )
    return (
        env.identity()
        .authorize_once_role(
            id_c, actor, act_name, String("roles"), cap.role_uuid, op
        )
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            _RoleClaimMutationCap, MerResponse, _after_role_claim_grant
        ](c, cap^)
    )


def _handle_role_claim_body(
    var cap: _RoleClaimBodyCap, var body: EncodingBytes, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var media, is_add = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var role_id: String
    var claim_type: String
    var claim_value: String
    var stamp: String
    try:
        var inp = extract_admin_role_claim(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
        )
        role_id, claim_type, claim_value, stamp = inp^.into_parts()
    except werr:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, MerError[CafeError].from_web(werr)
        )
    guard case .some(role_uuid) = parse_uuid16_rfc4122(role_id) else:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(400), "invalid_role_id")
        )
    return verify_role_concurrency_stamp_effect(
        env, role_id, stamp
    ).flat_map_once_with_storage[
        _RoleClaimMutationCap, MerResponse, _after_role_claim_stamp_ok
    ](
        c, _RoleClaimMutationCap(role_uuid, claim_type^, claim_value^, is_add)
    )


def _admin_mutate_role_claim_view(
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
        _RoleClaimBodyCap, MerResponse, _handle_role_claim_body
    ](c, _RoleClaimBodyCap(media, is_add))


def admin_add_role_claim_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound view for `POST /admin/roles/claims/add` (`permission="admin.roles.manage"`)."""
    return _admin_mutate_role_claim_view(req, True)


def admin_remove_role_claim_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound view for `POST /admin/roles/claims/remove` (`permission="admin.roles.manage"`)."""
    return _admin_mutate_role_claim_view(req, False)
