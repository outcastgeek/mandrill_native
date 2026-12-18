"""Shared UUID parsing, step-up `RecentSelfGrant` auth, optimistic concurrency check, and `PageListing` loaders for RBAC admin views."""

from std.collections import Array
from std.collections.string import StringSpan
from effect import Effect, EffectConstruction, PreparedMemory, RegionAllocator
from effect_sql import OneShotStatement, SqlError, SqlParam, SqlRowSet
from effect_server_identity import (
    IdentityError,
    LoginResult,
    PERM_OP_ACCOUNTS_READ,
    PERM_OP_ROLES_READ,
    PERM_TARGET_ACCOUNTS,
    PERM_TARGET_ROLES,
    PageListing,
    RecentSelfGrant,
    ScopeGrant,
    SecretBytes,
    SelfGrant,
    Uuid16,
)
from effect_server_web import parse_json_document
from mer import (
    MerError,
    env_effect_construction,
    env_fail,
    env_succeed,
)
from ...database import on_sql_mem
from ...env import CafeEnv
from ...schemas import (
    AdminAccountItem,
    AdminRoleItem,
    cafe_json_parse_policy,
)
from ..errors import (
    CafeError,
    id_err_to_mer,
    mer_http_err,
    on_id_mem,
    on_mer_cafe_mem,
    sql_err_to_mer,
)

comptime _ADMIN_PAGE_LIMIT = UInt16(100)
comptime _SQL_LIST_ROLES: StaticString = (
    "SELECT id, normalized_name, concurrency_stamp"
    " FROM effect_identity_roles ORDER BY normalized_name ASC"
)
comptime _SQL_LIST_USERS: StaticString = (
    "SELECT id, normalized_user_name, concurrency_stamp, payload"
    " FROM effect_identity_users ORDER BY normalized_user_name ASC"
)
comptime _SQL_ROLE_STAMP_BY_ID: StaticString = (
    "SELECT concurrency_stamp FROM effect_identity_roles WHERE id = ?1"
)


# ---------------------------------------------------------------------------
# 1. RFC 4122 UUID Parsing & CSV Name Matching
# ---------------------------------------------------------------------------


def _hex_nibble(b: UInt8) -> Int:
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b - UInt8(ord("0")))
    if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return 10 + Int(b - UInt8(ord("a")))
    if b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
        return 10 + Int(b - UInt8(ord("A")))
    return -1


def parse_uuid16_rfc4122(text: String) -> Optional[Uuid16]:
    """Parse canonical 36-character RFC 4122 UUID text (`8-4-4-4-12`) into `Uuid16`."""
    var raw = text.as_bytes()
    if len(raw) != 36:
        return None
    if (
        raw[8] != UInt8(ord("-"))
        or raw[13] != UInt8(ord("-"))
        or raw[18] != UInt8(ord("-"))
        or raw[23] != UInt8(ord("-"))
    ):
        return None
    var out = Array[UInt8, 16](fill=UInt8(0))
    var byte_idx = 0
    var i = 0
    while i < 36:
        if i == 8 or i == 13 or i == 18 or i == 23:
            i += 1
            continue
        var hi = _hex_nibble(raw[i])
        var lo = _hex_nibble(raw[i + 1])
        if hi < 0 or lo < 0:
            return None
        out[byte_idx] = UInt8((hi << 4) | lo)
        byte_idx += 1
        i += 2
    return Uuid16(out^)


def ascii_upper(text: String) -> String:
    """Return an ASCII-uppercased copy matching `identity_rs` normalized name columns."""
    var raw = text.as_bytes()
    var buf = List[UInt8](capacity=len(raw))
    for i in range(len(raw)):
        var b = raw[i]
        if b >= UInt8(ord("a")) and b <= UInt8(ord("z")):
            buf.append(b - UInt8(32))
        else:
            buf.append(b)
    return String(StringSpan(unsafe_from_utf8=Span(buf)))


def split_csv_names(csv: String) -> List[String]:
    """Split a comma-separated `PageListing.names_csv` into trimmed non-empty strings."""
    var out = List[String]()
    var raw = csv.as_bytes()
    var n = len(raw)
    if n == 0:
        return out^
    var start = 0
    for i in range(n + 1):
        var at_end = i == n
        var is_sep = False
        if not at_end:
            is_sep = raw[i] == UInt8(ord(","))
        if at_end or is_sep:
            var s = start
            var e = i
            while s < e and (raw[s] == UInt8(32) or raw[s] == UInt8(9)):
                s += 1
            while e > s and (raw[e - 1] == UInt8(32) or raw[e - 1] == UInt8(9)):
                e -= 1
            if e > s:
                out.append(String(StringSpan(unsafe_from_utf8=raw[s:e])))
            start = i + 1
    return out^


def _find_display_name(
    allowed_names: List[String], normalized: String
) -> Optional[String]:
    for i in range(len(allowed_names)):
        if ascii_upper(allowed_names[i]) == normalized:
            return allowed_names[i].copy()
    return None


def _is_account_locked_out(payload: String, ctrl_mem: PreparedMemory) -> Bool:
    if payload.byte_length() == 0:
        return False
    try:
        var doc = parse_json_document(
            payload.as_bytes(), cafe_json_parse_policy(), ctrl_mem
        )
        var root = doc.view()
        if case .some(val) = root.get(StringSpan("lockout_end")):
            if case .some(s) = val.as_str():
                return len(s.as_bytes()) > 0
            if case .some(tok) = val.number_token():
                return len(tok.as_bytes()) > 0
    except:
        pass
    return False


# ---------------------------------------------------------------------------
# 2. Authorized Roles & Accounts Listing (`ScopeGrant` + `roles_page`/`accounts_page`)
# ---------------------------------------------------------------------------


def _enrich_authorized_roles(
    var names_csv: String, var rows: SqlRowSet, mut env: CafeEnv
) -> Effect[List[AdminRoleItem], MerError[CafeError], CafeEnv]:
    var allowed_names = split_csv_names(names_csv)
    var items = List[AdminRoleItem]()
    try:
        for i in range(rows.len()):
            var row = rows.row(i)
            var rid = String(row.get_text(0))
            var norm = String(row.get_text(1))
            var stamp = String(row.get_text(2))
            if case .some(var disp) = _find_display_name(allowed_names, norm):
                items.append(AdminRoleItem(rid^, disp^, stamp^))
        _ = rows^
    except sql_err:
        return env_fail[List[AdminRoleItem], CafeError, CafeEnv](
            env, MerError[CafeError].from_sql(sql_err)
        )
    return env_succeed[List[AdminRoleItem], CafeError, CafeEnv](env, items^)


def _after_roles_page(
    var cap: Int, var page: PageListing, mut env: CafeEnv
) -> Effect[List[AdminRoleItem], MerError[CafeError], CafeEnv]:
    _ = cap
    if page.names_csv.byte_length() == 0:
        return env_succeed[List[AdminRoleItem], CafeError, CafeEnv](
            env, List[AdminRoleItem]()
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var sql_c: EffectConstruction[SqlError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        sql_c = EffectConstruction[SqlError, CafeEnv](
            env.memory().try_clone(), on_sql_mem
        )
    except err:
        return Effect[
            List[AdminRoleItem], MerError[CafeError], CafeEnv
        ].refused(err^, on_mer_cafe_mem)
    var stmt = OneShotStatement(static_sql=_SQL_LIST_ROLES)
    return (
        env.sql_client()
        .query_rows(sql_c, stmt^)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            String, List[AdminRoleItem], _enrich_authorized_roles
        ](c, page.names_csv.copy())
    )


def _after_roles_scope(
    var cap: Int, var scope_grant: ScopeGrant, mut env: CafeEnv
) -> Effect[List[AdminRoleItem], MerError[CafeError], CafeEnv]:
    _ = cap
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        _ = scope_grant^
        return Effect[
            List[AdminRoleItem], MerError[CafeError], CafeEnv
        ].refused(err^, on_mer_cafe_mem)
    return (
        env.identity()
        .roles_page(id_c, scope_grant^, _ADMIN_PAGE_LIMIT)
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[Int, List[AdminRoleItem], _after_roles_page](
            c, 0
        )
    )


def load_authorized_roles_effect(
    mut env: CafeEnv, actor: SelfGrant
) -> Effect[List[AdminRoleItem], MerError[CafeError], CafeEnv]:
    """Authorize `PERM_OP_ROLES_READ` via `ScopeGrant`, call `roles_page`, and attach live UUID/stamp metadata."""
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        return Effect[
            List[AdminRoleItem], MerError[CafeError], CafeEnv
        ].refused(err^, on_mer_cafe_mem)
    return (
        env.identity()
        .authorize_once_scope(
            id_c,
            actor,
            String("roles.read"),
            String("roles"),
            PERM_TARGET_ROLES,
            PERM_OP_ROLES_READ,
        )
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            Int, List[AdminRoleItem], _after_roles_scope
        ](c, 0)
    )


def _enrich_authorized_accounts(
    var names_csv: String, var rows: SqlRowSet, mut env: CafeEnv
) -> Effect[List[AdminAccountItem], MerError[CafeError], CafeEnv]:
    var allowed_names = split_csv_names(names_csv)
    var items = List[AdminAccountItem]()
    try:
        ref ctrl = env.sql_control_memory()
        for i in range(rows.len()):
            var row = rows.row(i)
            var uid = String(row.get_text(0))
            var norm = String(row.get_text(1))
            var stamp = String(row.get_text(2))
            var payload = String(row.get_text(3))
            if case .some(var disp) = _find_display_name(allowed_names, norm):
                var locked = _is_account_locked_out(payload, ctrl)
                items.append(AdminAccountItem(uid^, disp^, locked, stamp^))
        _ = rows^
    except sql_err:
        return env_fail[List[AdminAccountItem], CafeError, CafeEnv](
            env, MerError[CafeError].from_sql(sql_err)
        )
    return env_succeed[List[AdminAccountItem], CafeError, CafeEnv](env, items^)


def _after_accounts_page(
    var cap: Int, var page: PageListing, mut env: CafeEnv
) -> Effect[List[AdminAccountItem], MerError[CafeError], CafeEnv]:
    _ = cap
    if page.names_csv.byte_length() == 0:
        return env_succeed[List[AdminAccountItem], CafeError, CafeEnv](
            env, List[AdminAccountItem]()
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var sql_c: EffectConstruction[SqlError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        sql_c = EffectConstruction[SqlError, CafeEnv](
            env.memory().try_clone(), on_sql_mem
        )
    except err:
        return Effect[
            List[AdminAccountItem], MerError[CafeError], CafeEnv
        ].refused(err^, on_mer_cafe_mem)
    var stmt = OneShotStatement(static_sql=_SQL_LIST_USERS)
    return (
        env.sql_client()
        .query_rows(sql_c, stmt^)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            String, List[AdminAccountItem], _enrich_authorized_accounts
        ](c, page.names_csv.copy())
    )


def _after_accounts_scope(
    var cap: Int, var scope_grant: ScopeGrant, mut env: CafeEnv
) -> Effect[List[AdminAccountItem], MerError[CafeError], CafeEnv]:
    _ = cap
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        _ = scope_grant^
        return Effect[
            List[AdminAccountItem], MerError[CafeError], CafeEnv
        ].refused(err^, on_mer_cafe_mem)
    return (
        env.identity()
        .accounts_page(id_c, scope_grant^, _ADMIN_PAGE_LIMIT)
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            Int, List[AdminAccountItem], _after_accounts_page
        ](c, 0)
    )


def load_authorized_accounts_effect(
    mut env: CafeEnv, actor: SelfGrant
) -> Effect[List[AdminAccountItem], MerError[CafeError], CafeEnv]:
    """Authorize `PERM_OP_ACCOUNTS_READ` via `ScopeGrant`, call `accounts_page`, and attach live UUID/stamp/lockout."""
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        return Effect[
            List[AdminAccountItem], MerError[CafeError], CafeEnv
        ].refused(err^, on_mer_cafe_mem)
    return (
        env.identity()
        .authorize_once_scope(
            id_c,
            actor,
            String("accounts.read"),
            String("accounts"),
            PERM_TARGET_ACCOUNTS,
            PERM_OP_ACCOUNTS_READ,
        )
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            Int, List[AdminAccountItem], _after_accounts_scope
        ](c, 0)
    )


# ---------------------------------------------------------------------------
# 3. Optimistic `ConcurrencyStamp` Verification & Step-Up `RecentSelfGrant`
# ---------------------------------------------------------------------------


def _check_role_stamp_rows(
    var expected_stamp: String, var rows: SqlRowSet, mut env: CafeEnv
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    if rows.len() == 0:
        _ = rows^
        return env_fail[NoneType, CafeError, CafeEnv](
            env, mer_http_err(UInt16(404), "role_not_found")
        )
    try:
        var live_stamp = String(rows.row(0).get_text(0))
        _ = rows^
        if live_stamp != expected_stamp:
            return env_fail[NoneType, CafeError, CafeEnv](
                env, mer_http_err(UInt16(409), "concurrency_conflict")
            )
    except sql_err:
        return env_fail[NoneType, CafeError, CafeEnv](
            env, MerError[CafeError].from_sql(sql_err)
        )
    return env_succeed[NoneType, CafeError, CafeEnv](env, NoneType())


def verify_role_concurrency_stamp_effect(
    mut env: CafeEnv, role_id_str: String, expected_stamp: String
) -> Effect[NoneType, MerError[CafeError], CafeEnv]:
    """Verify optimistic `ConcurrencyStamp` against `effect_identity_roles` when supplied."""
    if expected_stamp.byte_length() == 0:
        return env_succeed[NoneType, CafeError, CafeEnv](env, NoneType())
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var sql_c: EffectConstruction[SqlError, CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        sql_c = EffectConstruction[SqlError, CafeEnv](
            env.memory().try_clone(), on_sql_mem
        )
    except err:
        return Effect[NoneType, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var params = List[SqlParam](capacity=1)
    params.append(SqlParam.text(role_id_str.copy()))
    var stmt = OneShotStatement(
        static_sql=_SQL_ROLE_STAMP_BY_ID, params=params^
    )
    return (
        env.sql_client()
        .query_rows(sql_c, stmt^)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[String, NoneType, _check_role_stamp_rows](
            c, expected_stamp.copy()
        )
    )


def _stepup_login_err_to_mer(
    cap: Int, var err: IdentityError
) -> MerError[CafeError]:
    _ = cap
    if (
        err.is_unauthorized()
        or err.code == IdentityError.NativeRejected
        or err.http_status == UInt16(401)
    ):
        return mer_http_err(UInt16(401), "invalid_stepup_credentials")
    return MerError[CafeError].from_identity(err)


def _extract_recent_from_stepup(
    var cap: Int, var login_res: LoginResult, mut env: CafeEnv
) -> Effect[RecentSelfGrant, MerError[CafeError], CafeEnv]:
    _ = cap
    if not login_res.is_completed():
        return env_fail[RecentSelfGrant, CafeError, CafeEnv](
            env, mer_http_err(UInt16(401), "invalid_stepup_credentials")
        )
    try:
        var split = env.identity().split_completed_login(
            login_res.take_completed()
        )
        var actor, recent = split^.into_parts()
        _ = actor^
        return env_succeed[RecentSelfGrant, CafeError, CafeEnv](env, recent^)
    except id_err:
        return env_fail[RecentSelfGrant, CafeError, CafeEnv](
            env, MerError[CafeError].from_identity(id_err)
        )


def stepup_recent_login_effect(
    mut env: CafeEnv, actor_username: String, password: String
) -> Effect[RecentSelfGrant, MerError[CafeError], CafeEnv]:
    """Perform step-up password authentication to mint a fresh affine `RecentSelfGrant`."""
    if password.byte_length() == 0:
        return env_fail[RecentSelfGrant, CafeError, CafeEnv](
            env, mer_http_err(UInt16(403), "recent_auth_required")
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    var pw_sec: SecretBytes
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
        var ctrl_alloc = RegionAllocator(env.control_memory())
        pw_sec = SecretBytes.from_region(ctrl_alloc, password.as_bytes())
    except err:
        return Effect[RecentSelfGrant, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return (
        env.identity()
        .login(
            id_c,
            actor_username.copy(),
            pw_sec^,
            persistent=False,
            lockout_on_failure=True,
        )
        .map_error_with_storage[
            Int, MerError[CafeError], _stepup_login_err_to_mer
        ](c, 0)
        .flat_map_once_with_storage[
            Int, RecentSelfGrant, _extract_recent_from_stepup
        ](c, 0)
    )
