"""Compiled Mojo 1.3 runtime + shared SqlKernel + live ASGI test suite for `mpkgs/effect_server_identity`.

Verifies end-to-end (under BOTH Debug `-O0` and ReleaseFast `-O3`):
  1. C-ABI layout locks (`assert_identity_c_abi_layouts`) and `StaticGrantPolicy`.
  2. `SecretBytes` volatile zeroization on drop (`__deinit__`), inspecting the actual backing
     regional slab bytes after drop to prove LLVM `-O3` DSE does not elide scrubbing.
  3. `query_identity_demand` validation (`password_workers > max_blocking_threads` rejection)
     and undersized `Region[IdentitySegment]` refusal isolation (0 leaked bytes, sibling region untouched).
  4. Shared `AsgiTokioRuntime` -> `SharedTokioRuntime` -> `SqlClient` (`foreign_keys = True`)
     -> ONE `_sqlx_migrations` `SqlMigrator` combining `identity_migration_step()` + business table
     -> `open_sqlx_identity_from_client` sharing `SqlKernel` with zero duplicate pools.
  5. Full Mojo `Effect` workflows: `register`, `login`, `split_completed_login`, `sign_in_cookie`,
     `authenticate_cookie`, `issue_antiforgery`, `validate_antiforgery`, `issue_bearer`,
     `authenticate_bearer`, `refresh_bearer`, `authorize_once_permission` / `authorize_once_role` /
     `create_role` / `add_role_claim` / `admin_assign_role`, `rotate_keyring` + `reload_keyring`,
     affine single-use `RecentSelfGrant` `change_password`, `update_security_stamp` revocation,
     `logout_cookie`, `logout_bearer`.
  6. Live ASGI HTTP/1.1 server (`AsgiServer.with_host`) with `IdentityAsgiHook` installed on
     `AsgiExtensions`, verifying:
       - Unauthenticated `GET /admin/panel` -> `401`
       - Non-admin `GET /admin/panel` -> `403`
       - Admin `POST /protected/mutate` without CSRF -> `403`
       - Admin `POST /protected/mutate` with Cookie + Origin + `X-CSRF-Token` -> `200 OK`,
         projecting `EXT_IDENTITY_GRANT` into Mojo (`read_scope_identity_grant`), calling
         `authorize_once_permission` from the borrowed scope grant, and preserving multiple
         `Set-Cookie` headers!
  7. Teardown verifying `active_grant_count() == 0` AND `0` active bytes leaked across ALL
     Mojo regions (`AsgiRustSeg`, `AsgiDriverSeg`, `AsgiPayloadSeg`, `AsgiCleanupSeg`,
     `SqlSeg`, `IdentitySeg`, `ControlSeg`, `SecretSeg`, `SiblingSeg`).
"""

from std.atomic import Atomic
from std.collections import Array
from std.ffi import c_int, c_size_t, external_call
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    Effect,
    EffectConstruction,
    HasCancellation,
    HasMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionAllocator,
    RegionKey,
    RunCancellation,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_PROTOCOL_HTTP1,
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiExtensions,
    AsgiHost,
    AsgiHostCapacities,
    AsgiPolicy,
    AsgiRustSegmentBudget,
    AsgiServer,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    HeaderBuf,
    HostPolicy,
    HttpPhase,
    HttpResponseHandle,
    RouteEntry,
    StaticRouteTable,
    asgi_send_http_complete,
    asgi_tokio_blocking,
    query_rust_demand,
    run_effect_exit,
)
from effect_sql import (
    HasSqlMemory,
    HasSqlTokioRuntime,
    MigrationStep,
    SharedTokioRuntime,
    SqlCapacities,
    SqlClient,
    SqlConnectOptions,
    SqlDemand,
    SqlError,
    SqlMigrator,
    SqlSegmentBudget,
    query_sql_demand,
    run_sql_effect_exit,
)
from effect_server_identity import (
    AdminPolicyMap,
    AuthOutcome,
    AuthRequirement,
    BootstrapPlan,
    CAP_ALL,
    COOKIE_SAMESITE_LAX,
    CookiePolicy,
    HasIdentity,
    HttpHeader,
    IDENTITY_SCOPE_HEADER_BYTES,
    IdentityAsgiHook,
    IdentityCapacity,
    IdentityDemand,
    IdentityError,
    IdentityErrorKind,
    IdentityHandle,
    IdentitySegmentBudget,
    IdentityServiceConfig,
    PERM_OP_ACCOUNT_MUTATION,
    PERM_OP_APPLICATION,
    PERM_OP_MEMBERSHIP_ADD,
    PERM_OP_ROLE_CLAIM_ADD,
    PERM_OP_ROLE_CREATE,
    PERM_TARGET_ACCOUNT,
    PERM_TARGET_APPLICATION,
    PERM_TARGET_ROLES,
    POL_ALL,
    PasswordCryptoConfig,
    PermissionGrant,
    ProtectedRouteRule,
    SecretBytes,
    StaticGrantPolicy,
    Uuid16,
    assert_identity_c_abi_layouts,
    comptime_query_identity_demand,
    identity_migration_step,
    install_identity_hook,
    open_sqlx_identity_from_client,
    query_identity_demand,
    read_scope_identity_grant,
)


# ---------------------------------------------------------------------------
# Disjoint Regional Segment Markers
# ---------------------------------------------------------------------------


struct _AsgiRustSeg:
    pass


struct _AsgiDriverSeg:
    pass


struct _AsgiPayloadSeg:
    pass


struct _AsgiCleanupSeg:
    pass


struct _SqlSeg:
    pass


struct _IdentitySeg:
    pass


struct _ControlSeg:
    pass


struct _SecretSeg:
    pass


struct _SiblingSeg:
    pass


# ---------------------------------------------------------------------------
# KeyRing XML Fixtures (two valid AES-256-CBC + HMACSHA256 keys)
# ---------------------------------------------------------------------------


comptime _KEYRING_V1: StaticString = (
    '<repository><key id="11111111-1111-4111-8111-111111111111"'
    ' version="1"><creationDate>2025-01-01T00:00:00Z</creationDate><activationDate>2025-01-01T00:00:00Z</activationDate><expirationDate>2099-01-01T00:00:00Z</expirationDate><descriptor'
    ' deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer,'
    ' Microsoft.AspNetCore.DataProtection"><descriptor><encryption'
    ' algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey'
    ' xmlns:p4="http://schemas.asp.net/2015/03/dataProtection"'
    ' p4:requiresEncryption="true"><value>MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=</value></masterKey></descriptor></descriptor></key></repository>'
)

comptime _KEYRING_V2_WITH_V1: StaticString = (
    '<repository><key id="11111111-1111-4111-8111-111111111111"'
    ' version="1"><creationDate>2025-01-01T00:00:00Z</creationDate><activationDate>2025-01-01T00:00:00Z</activationDate><expirationDate>2099-01-01T00:00:00Z</expirationDate><descriptor'
    ' deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer,'
    ' Microsoft.AspNetCore.DataProtection"><descriptor><encryption'
    ' algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey'
    ' xmlns:p4="http://schemas.asp.net/2015/03/dataProtection"'
    ' p4:requiresEncryption="true"><value>MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=</value></masterKey></descriptor></descriptor></key><key'
    ' id="22222222-2222-4222-8222-222222222222"'
    ' version="1"><creationDate>2026-01-01T00:00:00Z</creationDate><activationDate>2026-01-01T00:00:00Z</activationDate><expirationDate>2099-12-31T00:00:00Z</expirationDate><descriptor'
    ' deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer,'
    ' Microsoft.AspNetCore.DataProtection"><descriptor><encryption'
    ' algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey'
    ' xmlns:p4="http://schemas.asp.net/2015/03/dataProtection"'
    ' p4:requiresEncryption="true"><value>ZmVkY2JhOTg3NjU0MzIxMGZlZGNiYTk4NzY1NDMyMTA=</value></masterKey></descriptor></descriptor></key></repository>'
)

comptime _KEYRING_V2_ONLY: StaticString = (
    '<repository><key id="22222222-2222-4222-8222-222222222222"'
    ' version="1"><creationDate>2026-01-01T00:00:00Z</creationDate><activationDate>2026-01-01T00:00:00Z</activationDate><expirationDate>2099-12-31T00:00:00Z</expirationDate><descriptor'
    ' deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer,'
    ' Microsoft.AspNetCore.DataProtection"><descriptor><encryption'
    ' algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey'
    ' xmlns:p4="http://schemas.asp.net/2015/03/dataProtection"'
    ' p4:requiresEncryption="true"><value>ZmVkY2JhOTg3NjU0MzIxMGZlZGNiYTk4NzY1NDMyMTA=</value></masterKey></descriptor></descriptor></key></repository>'
)


# ---------------------------------------------------------------------------
# Direct Effect Runner Environment (`HasSqlMemory`, `HasSqlTokioRuntime`, `HasIdentity`)
# ---------------------------------------------------------------------------


struct _SqlRunEnv(HasSqlMemory, HasSqlTokioRuntime, UnsafeAuditedCapture):
    var control_mem: PreparedMemory
    var sql_alloc: RegionAllocator
    var tokio_rt: SharedTokioRuntime

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        var sql_alloc: RegionAllocator,
        var tokio_rt: SharedTokioRuntime,
    ):
        self.control_mem = control_mem^
        self.sql_alloc = sql_alloc^
        self.tokio_rt = tokio_rt^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def sql_control_memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def sql_segment_allocator(ref self) -> ref[self] RegionAllocator:
        return self.sql_alloc

    def sql_tokio_runtime(ref self) -> ref[self] SharedTokioRuntime:
        return self.tokio_rt


struct _DirectEnv(
    HasIdentity, HasSqlMemory, HasSqlTokioRuntime, UnsafeAuditedCapture
):
    comptime IdentityCaps = CAP_ALL
    comptime IdentityPolicies = POL_ALL

    var control_mem: PreparedMemory
    var sql_alloc: RegionAllocator
    var id_alloc: RegionAllocator
    var tokio_rt: SharedTokioRuntime
    var identity_handle: IdentityHandle[CAP_ALL, POL_ALL]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        var sql_alloc: RegionAllocator,
        var id_alloc: RegionAllocator,
        var tokio_rt: SharedTokioRuntime,
        var identity_handle: IdentityHandle[CAP_ALL, POL_ALL],
    ):
        self.control_mem = control_mem^
        self.sql_alloc = sql_alloc^
        self.id_alloc = id_alloc^
        self.tokio_rt = tokio_rt^
        self.identity_handle = identity_handle^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def sql_control_memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def sql_segment_allocator(ref self) -> ref[self] RegionAllocator:
        return self.sql_alloc

    def sql_tokio_runtime(ref self) -> ref[self] SharedTokioRuntime:
        return self.tokio_rt

    def identity_control_memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def identity_segment_allocator(ref self) -> ref[self] RegionAllocator:
        return self.id_alloc

    def identity(ref self) -> ref[self] IdentityHandle[CAP_ALL, POL_ALL]:
        return self.identity_handle


def _on_sql_mem(err: MemoryError) -> SqlError:
    return SqlError.from_memory(err)


def _on_id_mem(err: MemoryError) -> IdentityError:
    return IdentityError.from_memory(err)


def _on_asgi_mem(err: MemoryError) -> AsgiError:
    return AsgiError.from_memory(err)


def _id_asgi_err(err: AsgiError) -> AsgiError:
    return err


def _run_sql_ok[
    A: Movable & Deinitable, //
](
    var effect: Effect[A, SqlError, _SqlRunEnv],
    control_mem: PreparedMemory,
    sql_alloc: RegionAllocator,
    tokio_rt: SharedTokioRuntime,
) raises -> A:
    var env = _SqlRunEnv(
        control_mem.try_clone(),
        sql_alloc.try_clone(),
        tokio_rt.try_clone(),
    )
    var exit = run_sql_effect_exit(effect^, env^)
    if not exit.is_success():
        raise Error("expected SQL effect to succeed")
    try:
        return exit^.take()
    except reason:
        _ = reason^
        raise Error("failed taking SQL effect success")


def _run_id_ok[
    A: Movable & Deinitable, //
](
    var effect: Effect[A, IdentityError, _DirectEnv],
    control_mem: PreparedMemory,
    sql_alloc: RegionAllocator,
    id_alloc: RegionAllocator,
    tokio_rt: SharedTokioRuntime,
    identity: IdentityHandle[CAP_ALL, POL_ALL],
) raises -> A:
    var env = _DirectEnv(
        control_mem.try_clone(),
        sql_alloc.try_clone(),
        id_alloc.try_clone(),
        tokio_rt.try_clone(),
        identity.try_clone(),
    )
    var exit = run_sql_effect_exit(effect^, env^)
    if not exit.is_success():
        raise Error("expected Identity effect to succeed")
    try:
        return exit^.take()
    except reason:
        _ = reason^
        raise Error("failed taking Identity effect success")


def _run_id_expect_err[
    A: Movable & Deinitable, //
](
    var effect: Effect[A, IdentityError, _DirectEnv],
    control_mem: PreparedMemory,
    sql_alloc: RegionAllocator,
    id_alloc: RegionAllocator,
    tokio_rt: SharedTokioRuntime,
    identity: IdentityHandle[CAP_ALL, POL_ALL],
) raises -> IdentityError:
    var env = _DirectEnv(
        control_mem.try_clone(),
        sql_alloc.try_clone(),
        id_alloc.try_clone(),
        tokio_rt.try_clone(),
        identity.try_clone(),
    )
    var exit = run_sql_effect_exit(effect^, env^)
    assert_false(exit.is_success())
    try:
        var v = exit^.take()
        _ = v^
    except reason:
        try:
            return reason^.take_expected()
        except other:
            _ = other^
            raise Error("expected typed IdentityError failure")
    raise Error("expected Identity effect failure")


def _extract_cookie_pair(set_cookie_header: String) -> String:
    var bytes = set_cookie_header.as_bytes()
    var end = len(bytes)
    for i in range(len(bytes)):
        if bytes[i] == UInt8(59):  # ';'
            end = i
            break
    var out = String()
    for i in range(end):
        out += chr(Int(bytes[i]))
    return out^


# ---------------------------------------------------------------------------
# Live ASGI Host Environment + Handler (`EXT_IDENTITY_GRANT` + Multi-Set-Cookie)
# ---------------------------------------------------------------------------


struct _HttpProbeArgs(Movable, UnsafeAuditedCapture):
    var port: UInt16
    var admin_cookie: String
    var admin_csrf_cookie: String
    var admin_csrf_token: String
    var plain_cookie: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        port: UInt16,
        var admin_cookie: String,
        var admin_csrf_cookie: String,
        var admin_csrf_token: String,
        var plain_cookie: String,
    ):
        self.port = port
        self.admin_cookie = admin_cookie^
        self.admin_csrf_cookie = admin_csrf_cookie^
        self.admin_csrf_token = admin_csrf_token^
        self.plain_cookie = plain_cookie^


struct _AsgiState(Movable, UnsafeAuditedCapture):
    var grant_seen_count: Atomic[Int64]
    var authz_once_ok_count: Atomic[Int64]
    var probe_admin_cookie: String
    var probe_admin_csrf_cookie: String
    var probe_admin_csrf_token: String
    var probe_plain_cookie: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var admin_cookie: String,
        var admin_csrf_cookie: String,
        var admin_csrf_token: String,
        var plain_cookie: String,
    ):
        self.grant_seen_count = Atomic[Int64](0)
        self.authz_once_ok_count = Atomic[Int64](0)
        self.probe_admin_cookie = admin_cookie^
        self.probe_admin_csrf_cookie = admin_csrf_cookie^
        self.probe_admin_csrf_token = admin_csrf_token^
        self.probe_plain_cookie = plain_cookie^


struct _HostServices(Movable, UnsafeAuditedCapture):
    var driver_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var identity: IdentityHandle[CAP_ALL, POL_ALL]
    var state: SharedSlot[_AsgiState]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var driver_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var payload_alloc: RegionAllocator,
        var rt: AsgiTokioRuntime,
        var identity: IdentityHandle[CAP_ALL, POL_ALL],
        var state: SharedSlot[_AsgiState],
    ):
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.rt = rt^
        self.identity = identity^
        self.state = state^


struct _HostEnv(
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasCancellation,
    HasTokioRuntime,
    UnsafeAuditedCapture,
):
    comptime SharedServices = _HostServices

    var driver_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var cancel: RunCancellation
    var conn: Optional[AsgiConnection]
    var identity: IdentityHandle[CAP_ALL, POL_ALL]
    var state: SharedSlot[_AsgiState]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var driver_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var payload_alloc: RegionAllocator,
        var rt: AsgiTokioRuntime,
        var cancel: RunCancellation,
        conn: Optional[AsgiConnection],
        var identity: IdentityHandle[CAP_ALL, POL_ALL],
        var state: SharedSlot[_AsgiState],
    ):
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.rt = rt^
        self.cancel = cancel^
        self.conn = conn
        self.identity = identity^
        self.state = state^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.driver_mem

    def asgi_driver_memory(ref self) -> ref[self] PreparedMemory:
        return self.driver_mem

    def asgi_cleanup_memory(ref self) -> ref[self] PreparedMemory:
        return self.cleanup_mem

    def rust_server_allocator(ref self) -> ref[self] RegionAllocator:
        return self.rust_alloc

    def asgi_payload_allocator(ref self) -> ref[self] RegionAllocator:
        return self.payload_alloc

    def tokio_runtime(ref self) -> ref[self] AsgiTokioRuntime:
        return self.rt

    def cancellation(ref self) -> ref[self] RunCancellation:
        return self.cancel

    def asgi_connection(self) -> Optional[AsgiConnection]:
        return self.conn

    def snapshot_host_services(self) raises MemoryError -> _HostServices:
        return _HostServices(
            self.driver_mem.try_clone(),
            self.cleanup_mem.try_clone(),
            self.rust_alloc.try_clone(),
            self.payload_alloc.try_clone(),
            self.rt.try_clone(),
            self.identity.try_clone(),
            self.state.try_clone(),
        )

    @staticmethod
    def bind_request(
        services: _HostServices,
        var connection: AsgiConnection,
        var cancel: RunCancellation,
    ) raises MemoryError -> Self:
        return Self(
            services.driver_mem.try_clone(),
            services.cleanup_mem.try_clone(),
            services.rust_alloc.try_clone(),
            services.payload_alloc.try_clone(),
            services.rt.try_clone(),
            cancel^,
            connection,
            services.identity.try_clone(),
            services.state.try_clone(),
        )


def _noop_unit(cap: Int) -> NoneType:
    return None


def _on_asgi_err(
    var err: AsgiError, c: EffectConstruction[AsgiError, _HostEnv]
) -> Effect[NoneType, AsgiError, _HostEnv]:
    return Effect[NoneType, AsgiError, _HostEnv].sync_with_storage[
        Int, _noop_unit
    ](c, 0)


def _drop_http_done(
    cap: Int, var done: HttpResponseHandle[HttpPhase.complete, False, True]
) -> NoneType:
    return None


def _map_id_err_to_asgi(cap: Int, var err: IdentityError) -> AsgiError:
    return AsgiError.protocol()


def _after_authorize_once(
    cap: Int,
    var perm: PermissionGrant,
    mut env: _HostEnv,
) -> Effect[NoneType, AsgiError, _HostEnv]:
    _ = perm^
    _ = env.state._unsafe_mut_pointer()[].authz_once_ok_count.fetch_add(1)
    var c: EffectConstruction[AsgiError, _HostEnv]
    try:
        c = EffectConstruction[AsgiError, _HostEnv](
            env.memory().try_clone(), _on_asgi_mem
        )
    except err:
        return Effect[NoneType, AsgiError, _HostEnv].refused(err^, _on_asgi_mem)
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, _HostEnv].succeed[_on_asgi_mem](
            NoneType(), c.memory()
        )
    # Emit TWO Set-Cookie headers to verify multi-Set-Cookie preservation through IdentityAsgiHook!
    var hdrs = HeaderBuf[4]()
    _ = hdrs.push_static["content-type", "text/plain"]()
    _ = hdrs.push_static["set-cookie", "app_a=1; Path=/"]()
    _ = hdrs.push_static["set-cookie", "app_b=2; Path=/"]()
    return asgi_send_http_complete[AsgiError, _HostEnv, 4](
        c,
        _id_asgi_err,
        UInt16(200),
        hdrs,
        AsgiBytes.from_static("mojo-mutate-ok"),
    )


comptime _ASGI_ROUTES: Array[RouteEntry, 2] = [
    RouteEntry("GET", "/admin/panel", 1),
    RouteEntry("POST", "/protected/mutate", 2),
]


def _app_dispatch(
    cap: Int, var ignored: NoneType, mut env: _HostEnv
) -> Effect[NoneType, AsgiError, _HostEnv]:
    var c: EffectConstruction[AsgiError, _HostEnv]
    try:
        c = EffectConstruction[AsgiError, _HostEnv](
            env.memory().try_clone(), _on_asgi_mem
        )
    except err:
        return Effect[NoneType, AsgiError, _HostEnv].refused(err^, _on_asgi_mem)
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, _HostEnv].succeed[_on_asgi_mem](
            NoneType(), c.memory()
        )
    var scope = conn.scope()
    var route_id = StaticRouteTable[2, _ASGI_ROUTES].dispatch(scope)

    if route_id == 1:
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[200, "text/plain", AsgiError, _HostEnv](
                c, _id_asgi_err, "admin-panel-ok"
            )
            .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
        )

    if route_id == 2:
        var grant_opt = read_scope_identity_grant(scope)
        if not grant_opt:
            return (
                HttpResponseHandle.begin(conn)
                .complete_static[500, "text/plain", AsgiError, _HostEnv](
                    c, _id_asgi_err, "missing-ext-grant"
                )
                .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
            )
        var sg = grant_opt.take()
        if (
            sg.authenticated
            and sg.has_protected_request_grant()
            and sg.username == "admin_mojo"
            and sg.has_role("Admin")
            and sg.has_permission("orders.write")
            and sg.grant_id != UInt64(0)
        ):
            _ = env.state._unsafe_mut_pointer()[].grant_seen_count.fetch_add(1)
            var id_c: EffectConstruction[IdentityError, _HostEnv]
            try:
                id_c = EffectConstruction[IdentityError, _HostEnv](
                    env.memory().try_clone(), _on_id_mem
                )
            except err:
                return Effect[NoneType, AsgiError, _HostEnv].refused(
                    err^, _on_asgi_mem
                )
            var actor = sg.borrow_self_grant(env.identity.raw_handle())
            var authz_eff = env.identity.authorize_once_permission(
                id_c,
                actor,
                String("orders.write"),
                String("orders"),
                PERM_TARGET_APPLICATION,
                Uuid16.nil(),
                PERM_OP_APPLICATION,
            )
            var mapped = authz_eff^.map_error_with_storage[
                Int, AsgiError, _map_id_err_to_asgi
            ](c, 0)
            return mapped^.flat_map_with_storage[
                Int, NoneType, _after_authorize_once
            ](c, 0)

        return (
            HttpResponseHandle.begin(conn)
            .complete_static[500, "text/plain", AsgiError, _HostEnv](
                c, _id_asgi_err, "bad-claims"
            )
            .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
        )

    return (
        HttpResponseHandle.begin(conn)
        .complete_static[404, "text/plain", AsgiError, _HostEnv](
            c, _id_asgi_err, "not-found"
        )
        .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
    )


def _raw_http_exchange(port: UInt16, raw_req: String) -> String:
    var fd = external_call["socket", c_int](c_int(2), c_int(1), c_int(0))
    if fd < 0:
        return String("")
    var sa = Array[UInt8, 16](fill=UInt8(0))
    from std.sys.info import CompilationTarget

    comptime if CompilationTarget.is_macos():
        sa[0] = UInt8(16)
        sa[1] = UInt8(2)
    else:
        sa[0] = UInt8(2)
        sa[1] = UInt8(0)
    sa[2] = UInt8((Int(port) >> 8) & 0xFF)
    sa[3] = UInt8(Int(port) & 0xFF)
    sa[4] = UInt8(127)
    sa[5] = UInt8(0)
    sa[6] = UInt8(0)
    sa[7] = UInt8(1)
    if external_call["connect", c_int](fd, Pointer(to=sa[0]), c_int(16)) != 0:
        _ = external_call["close", c_int](fd)
        return String("")
    var req_bytes = raw_req.as_bytes()
    _ = external_call["send", c_size_t](
        fd, req_bytes.unsafe_ptr(), c_size_t(len(req_bytes)), c_int(0)
    )
    var out = String()
    var buf = Array[UInt8, 1024](fill=UInt8(0))
    while True:
        var n = external_call["recv", Int](
            fd, Pointer(to=buf[0]), c_size_t(1024), c_int(0)
        )
        if n <= 0:
            break
        for i in range(n):
            out += chr(Int(buf[i]))
    _ = external_call["close", c_int](fd)
    return out^


struct _LiveProbePayload(Movable, UnsafeAuditedCapture):
    var port: UInt16
    var state_ptr: Int

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, port: UInt16, state_ptr: Int):
        self.port = port
        self.state_ptr = state_ptr


def _client_probe_job(ctx: c_size_t) abi(.c) -> Int32:
    var p_ptr = Pointer[_LiveProbePayload, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(ctx)
    )
    var port = p_ptr[].port
    var st_ptr = Pointer[_AsgiState, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=p_ptr[].state_ptr
    )
    var admin_cookie = st_ptr[].probe_admin_cookie.copy()
    var admin_csrf_cookie = st_ptr[].probe_admin_csrf_cookie.copy()
    var admin_csrf_tok = st_ptr[].probe_admin_csrf_token.copy()
    var plain_cookie = st_ptr[].probe_plain_cookie.copy()

    # 1. Unauthenticated GET /admin/panel -> 401
    var r1 = _raw_http_exchange(
        port,
        (
            "GET /admin/panel HTTP/1.1\r\nHost: localhost\r\nConnection:"
            " close\r\n\r\n"
        ),
    )
    if "401" not in r1:
        return Int32(1)

    # 2. Non-admin GET /admin/panel -> 403
    var r2 = _raw_http_exchange(
        port,
        "GET /admin/panel HTTP/1.1\r\nHost: localhost\r\nCookie: "
        + plain_cookie
        + "\r\nConnection: close\r\n\r\n",
    )
    if "403" not in r2:
        return Int32(2)

    # 3. Admin POST /protected/mutate without CSRF -> 403
    var r3 = _raw_http_exchange(
        port,
        "POST /protected/mutate HTTP/1.1\r\nHost: localhost\r\nOrigin:"
        " http://localhost\r\nCookie: "
        + admin_cookie
        + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    )
    if "403" not in r3:
        return Int32(3)

    # 4. Admin POST /protected/mutate WITH Cookie + Origin + X-CSRF-Token -> 200 + multi-Set-Cookie!
    var r4 = _raw_http_exchange(
        port,
        "POST /protected/mutate HTTP/1.1\r\nHost: localhost\r\nOrigin:"
        " http://localhost\r\nCookie: "
        + admin_cookie
        + "; "
        + admin_csrf_cookie
        + "\r\nX-CSRF-Token: "
        + admin_csrf_tok
        + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    )
    if "200 OK" not in r4 or "mojo-mutate-ok" not in r4:
        return Int32(4)
    if "app_a=1" not in r4 or "app_b=2" not in r4:
        return Int32(5)
    return Int32(0)


def _drop_probe_payload(
    cap: Int, var code: Int32, mut env: _HostEnv
) -> Effect[Int32, AsgiError, _HostEnv]:
    var c: EffectConstruction[AsgiError, _HostEnv]
    try:
        c = EffectConstruction[AsgiError, _HostEnv](
            env.memory().try_clone(), _on_asgi_mem
        )
    except err:
        return Effect[Int32, AsgiError, _HostEnv].refused(err^, _on_asgi_mem)
    return Effect[Int32, AsgiError, _HostEnv].succeed[_on_asgi_mem](
        code, c.memory()
    )


def _use_live_host_inner(
    cap: UInt16, var ignored: NoneType, mut env: _HostEnv
) -> Effect[Int32, AsgiError, _HostEnv]:
    var c: EffectConstruction[AsgiError, _HostEnv]
    try:
        c = EffectConstruction[AsgiError, _HostEnv](
            env.memory().try_clone(), _on_asgi_mem
        )
    except err:
        return Effect[Int32, AsgiError, _HostEnv].refused(err^, _on_asgi_mem)
    try:
        var payload_slot = (
            env.memory()
            .reserve[_LiveProbePayload]()
            .initialize(
                _LiveProbePayload(cap, Int(env.state._unsafe_mut_pointer()))
            )
            .share()
        )
        var raw_ctx = c_size_t(Int(payload_slot._unsafe_mut_pointer()))
        return asgi_tokio_blocking[AsgiError, _HostEnv](
            c, _id_asgi_err, raw_ctx, _client_probe_job
        ).flat_map_with_storage[
            SharedSlot[_LiveProbePayload], Int32, _release_probe_slot
        ](
            c, payload_slot^
        )
    except err:
        return Effect[Int32, AsgiError, _HostEnv].refused(err^, _on_asgi_mem)


def _release_probe_slot(
    cap: SharedSlot[_LiveProbePayload], var code: Int32, mut env: _HostEnv
) -> Effect[Int32, AsgiError, _HostEnv]:
    var c: EffectConstruction[AsgiError, _HostEnv]
    try:
        c = EffectConstruction[AsgiError, _HostEnv](
            env.memory().try_clone(), _on_asgi_mem
        )
    except err:
        return Effect[Int32, AsgiError, _HostEnv].refused(err^, _on_asgi_mem)
    return Effect[Int32, AsgiError, _HostEnv].succeed[_on_asgi_mem](
        code, c.memory()
    )


def _use_live_host(
    host: AsgiHost, c: EffectConstruction[AsgiError, _HostEnv]
) -> Effect[Int32, AsgiError, _HostEnv]:
    var mem: PreparedMemory
    try:
        mem = c.memory().try_clone()
    except err:
        return Effect[Int32, AsgiError, _HostEnv].refused(err^, _on_asgi_mem)
    return (
        Effect[NoneType, AsgiError, _HostEnv]
        .succeed[_on_asgi_mem](NoneType(), mem)
        .flat_map_with_storage[UInt16, Int32, _use_live_host_inner](
            c, host.port()
        )
    )


# ---------------------------------------------------------------------------
# Helpers for Configs & Budgets
# ---------------------------------------------------------------------------


def _identity_capacities(pw_workers: UInt32) -> IdentityCapacity:
    return IdentityCapacity(
        workflow_admission=UInt32(8),
        password_workers=pw_workers,
        password_managers=UInt32(8),
        max_blocking_threads=UInt32(4),
        invocations=UInt32(8),
        security_records_per_invocation=UInt32(4),
        security_record_bytes=UInt32(16384),
        record_operations=UInt32(8),
        record_bytes=UInt32(16384),
        challenge_capacity=UInt32(16),
        scope_payload_bytes=UInt32(1024),
        result_text_bytes=UInt32(8192),
        grants_per_admitted_lane=UInt32(8),
    )


def _identity_budget(d: IdentityDemand) -> IdentitySegmentBudget:
    var align = d.required_alignment
    var meta = d.min_meta_bytes + 32 * 1024
    var adm = d.min_admission_bytes + 16 * 1024
    var crypto = d.min_crypto_bytes + 32 * 1024
    var inv = d.min_invocations_bytes + 32 * 1024
    var sec = d.min_security_records_bytes + 32 * 1024
    var rec = d.min_records_bytes + 32 * 1024
    var total = meta + adm + crypto + inv + sec + rec + 128 * 1024
    if total < d.min_total_segment_bytes:
        total = d.min_total_segment_bytes + 128 * 1024
    return IdentitySegmentBudget(
        total_segment_bytes=total,
        alignment=align,
        meta_bytes=meta,
        admission_bytes=adm,
        crypto_bytes=crypto,
        invocations_bytes=inv,
        security_records_bytes=sec,
        records_bytes=rec,
    )


def _identity_service_config() -> IdentityServiceConfig:
    var gp = StaticGrantPolicy[600, 180]().to_grant_policy()
    var cp = CookiePolicy(
        cookie_name=String(".Id.MojoTest"),
        cookie_path=String("/"),
        same_site=COOKIE_SAMESITE_LAX,
        secure=False,
        http_only=True,
        allow_refresh=True,
        session_lifetime_secs=UInt64(3600),
        cookie_header_limit_bytes=16384,
    )
    var admin_policies = AdminPolicyMap()
    admin_policies.require_role_for_all_admin_ops(String("SuperAdmin"))
    return IdentityServiceConfig(
        grant_policy=gp,
        cookie_policy=cp^,
        password_crypto=PasswordCryptoConfig(UInt32(5000)),
        bearer_lifetime_secs=UInt64(1800),
        bearer_header_limit_bytes=16384,
        auth_scheme=String("Id.MojoTest"),
        trusted_origin=String("http://localhost"),
        initial_keyring_xml=String(_KEYRING_V1),
        passkey_rp_id=String("localhost"),
        passkey_rp_name=String("Mojo Identity Test"),
        passkey_origin=String("http://localhost"),
        external_shared_secret=String("mojo-ext-secret"),
        key_repo_owner=String("mojo-test-host"),
        default_registration_roles=String("Member"),
        admin_policies=admin_policies^,
    )


def _sql_capacities() -> SqlCapacities:
    return SqlCapacities(
        max_connections=UInt32(4),
        sessions=UInt32(4),
        frames_per_session=UInt32(8),
        row_lanes=UInt32(4),
        rows_per_lane=UInt32(32),
        max_columns_per_row=UInt32(16),
        bytes_per_row=UInt32(4096),
        column_name_bytes=UInt32(256),
        column_type_bytes=UInt32(256),
        prepared_statements=UInt32(8),
        statement_sql_bytes=UInt32(2048),
        statement_bindings=UInt32(16),
        statement_binding_bytes=UInt32(2048),
        prepared_batches=UInt32(4),
        statements_per_batch=UInt32(8),
        result_outputs=UInt32(8),
        rows_per_output=UInt32(32),
        cleanup_buffers=UInt32(8),
        cleanup_retained_entries=UInt32(8),
        panic_slots=UInt32(4),
        panic_bytes_per_message=UInt32(512),
        recipe_frames=UInt32(16),
    )


def _sql_budget(d: SqlDemand) -> SqlSegmentBudget:
    var align = d.required_alignment
    var meta = d.min_meta_bytes + 64 * 1024
    var sessions = d.min_sessions_bytes + 32 * 1024
    var row_lanes = d.min_row_lanes_bytes + 64 * 1024
    var statements = d.min_statements_bytes + 32 * 1024
    var batches = d.min_batches_bytes + 32 * 1024
    var rows = d.min_rows_bytes + 32 * 1024
    var cleanup = d.min_cleanup_bytes + 32 * 1024
    var total = (
        meta
        + sessions
        + row_lanes
        + statements
        + batches
        + rows
        + cleanup
        + 256 * 1024
    )
    if total < d.min_total_bytes:
        total = d.min_total_bytes + 256 * 1024
    return SqlSegmentBudget(
        total_segment_bytes=total,
        alignment=align,
        meta_bytes=meta,
        sessions_bytes=sessions,
        row_lanes_bytes=row_lanes,
        statements_bytes=statements,
        batches_bytes=batches,
        rows_bytes=rows,
        cleanup_bytes=cleanup,
    )


def _consume_secret(var s: SecretBytes):
    _ = s^


def _unlink_file(path: String):
    var raw = path.as_bytes()
    var buf = List[UInt8](capacity=len(raw) + 1)
    for i in range(len(raw)):
        buf.append(raw[i])
    buf.append(UInt8(0))
    _ = external_call["unlink", c_int](buf.unsafe_ptr())


def main() raises:
    # -----------------------------------------------------------------------
    # 1. C-ABI Layout Locks & StaticGrantPolicy
    # -----------------------------------------------------------------------
    assert_identity_c_abi_layouts()
    var gp = StaticGrantPolicy[600, 180]().to_grant_policy()
    assert_equal(gp.self_lifetime_secs, Int64(600))
    assert_equal(gp.recent_lifetime_secs, Int64(180))

    # -----------------------------------------------------------------------
    # 2. Demand Validation (Reject password_workers > max_blocking_threads)
    # -----------------------------------------------------------------------
    var bad_cap = _identity_capacities(UInt32(8))
    var rejected_bad_cap = False
    try:
        _ = query_identity_demand(bad_cap)
    except err:
        _ = err
        rejected_bad_cap = True
    assert_true(rejected_bad_cap)

    var bad_scope_cap = _identity_capacities(UInt32(2))
    bad_scope_cap.scope_payload_bytes = UInt32(IDENTITY_SCOPE_HEADER_BYTES - 1)
    var rejected_bad_scope = False
    try:
        _ = query_identity_demand(bad_scope_cap)
    except err:
        assert_equal(err.code, IdentityError.Invalid)
        rejected_bad_scope = True
    assert_true(rejected_bad_scope)

    var bad_text_cap = _identity_capacities(UInt32(2))
    bad_text_cap.result_text_bytes = UInt32(0)
    var rejected_bad_text = False
    try:
        _ = query_identity_demand(bad_text_cap)
    except err:
        assert_equal(err.code, IdentityError.Invalid)
        rejected_bad_text = True
    assert_true(rejected_bad_text)

    var bad_grants_cap = _identity_capacities(UInt32(2))
    bad_grants_cap.grants_per_admitted_lane = UInt32(0)
    var rejected_bad_grants = False
    try:
        _ = query_identity_demand(bad_grants_cap)
    except err:
        assert_equal(err.code, IdentityError.Invalid)
        rejected_bad_grants = True
    assert_true(rejected_bad_grants)

    var id_cap = _identity_capacities(UInt32(2))
    var id_demand = query_identity_demand(id_cap)
    comptime _CT_ID_CAP = _identity_capacities(UInt32(2))
    comptime _CT_ID_DEMAND = comptime_query_identity_demand[_CT_ID_CAP]()
    assert_equal(
        _CT_ID_DEMAND.min_total_bytes, id_demand.min_total_segment_bytes
    )
    assert_equal(_CT_ID_DEMAND.required_align, id_demand.required_alignment)
    assert_true(id_demand.min_total_segment_bytes > 0)
    assert_true(id_demand.min_crypto_bytes > 0)
    assert_true(id_demand.min_security_records_bytes > 0)
    assert_true(id_demand.min_records_bytes > 0)
    var rejected_neg_headroom = False
    try:
        _ = id_demand.to_budget(-1)
    except err:
        assert_equal(err.code, IdentityError.Configuration)
        rejected_neg_headroom = True
    assert_true(rejected_neg_headroom)
    var exact_budget = id_demand.to_budget(0)
    assert_equal(
        exact_budget.total_segment_bytes, id_demand.min_total_segment_bytes
    )
    var id_budget = _identity_budget(id_demand)

    var sql_cap = _sql_capacities()
    var sql_demand = query_sql_demand(sql_cap)
    var sql_budget = _sql_budget(sql_demand)

    var asgi_tokio_cfg = AsgiTokioConfig(
        worker_threads=UInt32(2),
        max_blocking_threads=UInt32(4),
        task_admission_limit=UInt32(32),
        blocking_admission_limit=UInt32(4),
        prepared_timers=UInt32(32),
        install_os_signal_cancel=False,
        diag_entries=UInt32(64),
        diag_messages=UInt32(64),
        diag_bytes_per_message=UInt32(256),
        diag_snapshots=UInt32(2),
    )
    var asgi_cap = AsgiHostCapacities(
        max_connections=UInt32(16),
        max_concurrent_requests=UInt32(8),
        max_queued_requests=UInt32(8),
        queue_wait_ms=UInt32(1000),
        body_frames_per_request=UInt32(4),
        max_body_chunk_bytes=UInt32(8192),
        native_byte_buffers=UInt32(8),
        native_bytes_per_buffer=UInt32(4096),
        max_response_header_fields=UInt32(32),
        max_response_header_bytes=UInt32(8192),
        max_ws_connections=UInt32(0),
        ws_max_message_bytes=UInt32(0),
        ws_read_buffer_bytes=UInt32(0),
        ws_write_buffer_bytes=UInt32(0),
        ws_max_write_buffer_bytes=UInt32(0),
        ws_max_frame_bytes=UInt32(0),
        max_scope_extensions=UInt32(8),
        drain_timeout_ms=UInt32(2000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(10000),
        protocols=ASGI_PROTOCOL_HTTP1,
        enable_websockets=False,
        enable_lifespan=False,
    )
    var asgi_floor = query_rust_demand(asgi_tokio_cfg, asgi_cap)
    var asgi_align = asgi_floor.required_alignment
    var asgi_host_meta = asgi_floor.min_host_meta_bytes + 256 * 1024
    var asgi_tokio_b = asgi_floor.min_tokio_bytes + 128 * 1024
    var asgi_reqs_b = asgi_floor.min_requests_bytes + 128 * 1024
    var asgi_bodies_b = asgi_floor.min_bodies_bytes + 128 * 1024
    var asgi_ws_b = asgi_floor.min_websocket_bytes
    var asgi_bridge_b = asgi_floor.min_bridge_bytes + 64 * 1024
    var asgi_rust_total = (
        asgi_host_meta
        + asgi_tokio_b
        + asgi_reqs_b
        + asgi_bodies_b
        + asgi_ws_b
        + asgi_bridge_b
        + 512 * 1024
    )
    var asgi_budget = AsgiRustSegmentBudget(
        total_segment_bytes=asgi_rust_total,
        alignment=asgi_align,
        host_meta_bytes=asgi_host_meta,
        tokio_bytes=asgi_tokio_b,
        requests_bytes=asgi_reqs_b,
        bodies_bytes=asgi_bodies_b,
        websocket_bytes=asgi_ws_b,
        bridge_bytes=asgi_bridge_b,
        optional_process_bytes=0,
    )

    # -----------------------------------------------------------------------
    # 3. Single Consumer MemoryPlan Partitioned into 9 Disjoint Regions
    # -----------------------------------------------------------------------
    var asgi_rust_cap = asgi_rust_total + 512 * 1024
    var sql_seg_cap = sql_budget.total_segment_bytes + 256 * 1024
    var id_seg_cap = id_budget.total_segment_bytes + 256 * 1024
    var plan_total = asgi_rust_cap + sql_seg_cap + id_seg_cap + 24 * 1024 * 1024
    var plan_align = max(
        CACHE_LINE_ALIGNMENT,
        max(asgi_align, max(sql_budget.alignment, id_budget.alignment)),
    )
    var plan = MemoryPlan(plan_total, alignment=plan_align)
    var asgi_rust_reg = plan.partition(
        Partition[_AsgiRustSeg](1, asgi_rust_cap, alignment=asgi_align)
    )
    var asgi_driver_reg = plan.partition(
        Partition[_AsgiDriverSeg](1024, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var asgi_payload_reg = plan.partition(
        Partition[_AsgiPayloadSeg](64, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var asgi_cleanup_reg = plan.partition(
        Partition[_AsgiCleanupSeg](128, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sql_reg = plan.partition(
        Partition[_SqlSeg](2, sql_seg_cap, alignment=sql_budget.alignment)
    )
    var id_reg = plan.partition(
        Partition[_IdentitySeg](2, id_seg_cap, alignment=id_budget.alignment)
    )
    var control_reg = plan.partition(
        Partition[_ControlSeg](1024, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var secret_reg = plan.partition(
        Partition[_SecretSeg](8, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sibling_reg = plan.partition(
        Partition[_SiblingSeg](8, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()

    var asgi_rust_mem = asgi_rust_reg.select(
        RegionKey[_AsgiRustSeg]()
    ).try_clone()
    var asgi_driver_mem = asgi_driver_reg.select(
        RegionKey[_AsgiDriverSeg]()
    ).try_clone()
    var asgi_payload_mem = asgi_payload_reg.select(
        RegionKey[_AsgiPayloadSeg]()
    ).try_clone()
    var asgi_cleanup_mem = asgi_cleanup_reg.select(
        RegionKey[_AsgiCleanupSeg]()
    ).try_clone()
    var sql_mem = sql_reg.select(RegionKey[_SqlSeg]()).try_clone()
    var id_mem = id_reg.select(RegionKey[_IdentitySeg]()).try_clone()
    var control_mem = control_reg.select(RegionKey[_ControlSeg]()).try_clone()
    var secret_mem = secret_reg.select(RegionKey[_SecretSeg]()).try_clone()
    var sibling_mem = sibling_reg.select(RegionKey[_SiblingSeg]()).try_clone()

    # -----------------------------------------------------------------------
    # 4. SecretBytes Volatile Zeroing Audit (Survives `-O3` DSE!)
    # -----------------------------------------------------------------------
    var secret_alloc = RegionAllocator(secret_mem)
    var sec = SecretBytes.from_region_static(
        secret_alloc, "TOP_SECRET_MOJO_CREDENTIAL_42!"
    )
    var sec_addr = sec.raw_address()
    var sec_len = sec.byte_len()
    assert_true(sec_addr != c_size_t(0))
    assert_equal(sec_len, 30)
    var slab_ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(sec_addr)
    )
    # Present in backing slab while live & zero-copy borrowed span view matches
    assert_equal(slab_ptr[unsafe_offset=0], UInt8(84))  # 'T'
    assert_equal(slab_ptr[unsafe_offset=29], UInt8(33))  # '!'
    var sec_view = sec.as_span()
    assert_equal(len(sec_view), 30)
    assert_equal(sec_view[0], UInt8(84))
    assert_equal(sec_view[29], UInt8(33))
    assert_equal(String(sec.as_str_span()), "TOP_SECRET_MOJO_CREDENTIAL_42!")
    # Consume and run `__deinit__` -> Rust volatile zeroing + SeqCst fence
    _consume_secret(sec^)
    for i in range(sec_len):
        assert_equal(slab_ptr[unsafe_offset=i], UInt8(0))
    assert_equal(secret_mem.usage().active, 0)

    # Out-of-range prefix length on `SecretBytes(alloc^, length)` refuses without clamping
    var rejected_secret_range = False
    try:
        var small_alloc = secret_alloc.allocate_bytes(4, 1)
        var _bad_sec = SecretBytes(small_alloc^, 8)
        _ = _bad_sec^
    except err:
        assert_equal(err.code, MemoryError.InvalidRange)
        rejected_secret_range = True
    assert_true(rejected_secret_range)
    assert_equal(secret_mem.usage().active, 0)

    # -----------------------------------------------------------------------
    # 5. ONE Shared Tokio Runtime (`AsgiTokioRuntime` -> `SharedTokioRuntime`)
    # -----------------------------------------------------------------------
    var asgi_rust_alloc = RegionAllocator(asgi_rust_mem)
    var asgi_payload_alloc = RegionAllocator(asgi_payload_mem)
    var sql_alloc = RegionAllocator(sql_mem)
    var id_alloc = RegionAllocator(id_mem)

    var asgi_rt = AsgiTokioRuntime.prepare(
        asgi_rust_alloc, asgi_driver_mem, asgi_budget, asgi_tokio_cfg
    )
    var shared_tokio = SharedTokioRuntime.from_owned_raw(
        asgi_rt.shared_tokio_handle(), control_mem
    )

    # -----------------------------------------------------------------------
    # 6. Undersized `Region[IdentitySegment]` Refusal Isolation
    # -----------------------------------------------------------------------
    var tiny_budget = IdentitySegmentBudget(
        total_segment_bytes=id_demand.min_total_segment_bytes,
        alignment=id_demand.required_alignment,
        meta_bytes=id_demand.min_meta_bytes,
        admission_bytes=id_demand.min_admission_bytes,
        crypto_bytes=id_demand.min_crypto_bytes - 16,
        invocations_bytes=id_demand.min_invocations_bytes,
        security_records_bytes=id_demand.min_security_records_bytes,
        records_bytes=id_demand.min_records_bytes,
    )
    var refused_tiny = False
    try:
        var _bad_id = IdentityHandle[CAP_ALL, POL_ALL].open_memory(
            id_alloc,
            control_mem,
            shared_tokio,
            id_cap,
            tiny_budget,
            _identity_service_config(),
        )
        _ = _bad_id^
    except err:
        assert_equal(err.code, IdentityError.MemoryBudget)
        refused_tiny = True
    assert_true(refused_tiny)
    assert_equal(id_mem.usage().active, 0)
    assert_equal(sibling_mem.usage().active, 0)

    # -----------------------------------------------------------------------
    # 7. Shared `SqlClient` (`foreign_keys = True`) + Combined `_sqlx_migrations`
    #    + `open_sqlx_identity_from_client(...)` Sharing `SqlKernel`!
    # -----------------------------------------------------------------------
    var pid = external_call["getpid", Int32]()
    var db_path = (
        String("/tmp/effect-id-mojo-test-") + String(pid) + String(".db")
    )
    _unlink_file(db_path)

    var sql_opts = SqlConnectOptions(
        url_or_path=db_path.copy(),
        statement_cache_capacity=UInt32(64),
        busy_timeout_ms=UInt32(5000),
        foreign_keys=True,
        create_if_missing=True,
        read_only=False,
        experimental_fts=False,
        acknowledge_native_turso_memory=True,
        in_memory=False,
        sync_remote_url=String(""),
        sync_auth_token=String(""),
    )
    var sql_client = SqlClient.open(
        sql_alloc, control_mem, shared_tokio, sql_cap, sql_budget, sql_opts
    )

    var id_mig = identity_migration_step()
    assert_true(id_mig.version > Int64(0))
    var app_mig = MigrationStep(
        id_mig.version + Int64(1),
        String("create_mojo_orders"),
        String(
            "CREATE TABLE mojo_orders (id INTEGER PRIMARY KEY, label TEXT NOT"
            " NULL);"
        ),
    )
    var mig_steps = List[MigrationStep]()
    mig_steps.append(id_mig.copy())
    mig_steps.append(app_mig.copy())

    var migrator = SqlMigrator.create(sql_client, "_sqlx_migrations", mig_steps)
    var sql_c = EffectConstruction[SqlError, _SqlRunEnv](
        control_mem.try_clone(), _on_sql_mem
    )
    var applied = _run_sql_ok(
        migrator.migrate_up(sql_c), control_mem, sql_alloc, shared_tokio
    )
    assert_equal(applied, 2)
    _ = migrator^

    var identity = open_sqlx_identity_from_client[CAP_ALL, POL_ALL](
        sql_client,
        id_alloc,
        control_mem,
        shared_tokio,
        id_cap,
        id_budget,
        _identity_service_config(),
    )
    var id_report = identity.memory_report()
    assert_true(id_report.committed_bytes >= id_demand.min_total_segment_bytes)
    assert_true(id_report.crypto.capacity_bytes >= id_demand.min_crypto_bytes)
    assert_true(
        id_report.security_records.capacity_bytes
        >= id_demand.min_security_records_bytes
    )
    assert_true(id_report.records.capacity_bytes >= id_demand.min_records_bytes)

    # -----------------------------------------------------------------------
    # 8. Full Mojo `Effect` Workflows on Shared `SqlKernel`
    # -----------------------------------------------------------------------
    var id_c = EffectConstruction[IdentityError, _DirectEnv](
        control_mem.try_clone(), _on_id_mem
    )

    # Bootstrap `SuperAdmin` and `Member` roles BEFORE registering users so `default_registration_roles`
    # assigns `Member` on `register()` and `admin_mojo` gets `SuperAdmin` via single-use linear bootstrap!
    var boot_handle = identity.take_bootstrap_handle()
    # Second bootstrap acquisition MUST be rejected!
    var rejected_second_boot = False
    var second_boot_unauthorized = False
    try:
        var _dup_boot = identity.take_bootstrap_handle()
        _dup_boot^.discard()
    except err:
        second_boot_unauthorized = err.kind() == IdentityErrorKind.unauthorized
        rejected_second_boot = True

    var boot_plan = BootstrapPlan()
    boot_plan.add_role(String("SuperAdmin"))
    boot_plan.add_role(String("Member"))
    boot_plan.add_account(
        String("admin_mojo"), String("AdminPass-123!"), String("SuperAdmin")
    )
    _ = _run_id_ok(
        identity.apply_bootstrap(id_c, boot_handle^, boot_plan),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_true(rejected_second_boot)
    assert_true(second_boot_unauthorized)

    # Register `plain_mojo` (must automatically receive `Member` via default_registration_roles!)
    var reg_plain = _run_id_ok(
        identity.register(
            id_c,
            String("plain_mojo"),
            SecretBytes.from_region_static(secret_alloc, "PlainPass-123!"),
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_equal(reg_plain.username, "plain_mojo")

    # Verify `plain_mojo` has `Member` role (via authorize_policy) and CANNOT self-authorize admin ops!
    var l_plain_check = _run_id_ok(
        identity.login(
            id_c,
            String("plain_mojo"),
            SecretBytes.from_region_static(secret_alloc, "PlainPass-123!"),
            persistent=False,
            lockout_on_failure=False,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_equal(l_plain_check.outcome(), AuthOutcome.completed)
    var sp_plain_check = identity.split_completed_login(
        l_plain_check.take_completed()
    )
    var plain_actor, plain_recent = sp_plain_check^.into_parts()
    var req_member = List[AuthRequirement]()
    req_member.append(AuthRequirement.role(String("Member")))
    assert_true(
        _run_id_ok(
            identity.authorize_policy(id_c, plain_actor, req_member^),
            control_mem,
            sql_alloc,
            id_alloc,
            shared_tokio,
            identity,
        )
    )
    var denied_err = _run_id_expect_err(
        identity.authorize_once_permission(
            id_c,
            plain_actor,
            String("roles.create"),
            String("roles"),
            PERM_TARGET_ROLES,
            Uuid16.nil(),
            PERM_OP_ROLE_CREATE,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_equal(denied_err.kind(), IdentityErrorKind.unauthorized)
    _ = plain_recent^
    _ = plain_actor^

    # Login + split `admin_mojo` -> affine RecentSelfGrant change_password!
    var login1 = _run_id_ok(
        identity.login(
            id_c,
            String("admin_mojo"),
            SecretBytes.from_region_static(secret_alloc, "AdminPass-123!"),
            persistent=True,
            lockout_on_failure=True,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_true(login1.is_completed())
    var admin_uid = login1.user_id.copy()
    assert_false(admin_uid.is_nil())
    var split1 = identity.split_completed_login(login1.take_completed())
    var actor1, recent1 = split1^.into_parts()
    var acct1 = _run_id_ok(
        identity.account(id_c, actor1),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_equal(acct1.username, "admin_mojo")
    var chg_uid = _run_id_ok(
        identity.change_password(
            id_c,
            recent1^,
            SecretBytes.from_region_static(secret_alloc, "AdminPass-123!"),
            SecretBytes.from_region_static(secret_alloc, "AdminPass-456!"),
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_equal(chg_uid, admin_uid)
    _ = actor1^

    # Old password fails; new password succeeds
    var bad_l = _run_id_ok(
        identity.login(
            id_c,
            String("admin_mojo"),
            SecretBytes.from_region_static(secret_alloc, "AdminPass-123!"),
            persistent=False,
            lockout_on_failure=False,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_false(bad_l.is_completed())

    # Cookie sign-in + authenticate_cookie + CSRF issue & validate
    var l_cookie = _run_id_ok(
        identity.login(
            id_c,
            String("admin_mojo"),
            SecretBytes.from_region_static(secret_alloc, "AdminPass-456!"),
            persistent=True,
            lockout_on_failure=True,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var c_res = _run_id_ok(
        identity.sign_in_cookie(id_c, l_cookie.take_completed()),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var admin_cookie_pair = _extract_cookie_pair(
        c_res.set_cookie_header.copy_to_string()
    )
    assert_true(".Id.MojoTest=" in admin_cookie_pair)

    var auth_hdrs = List[HttpHeader]()
    auth_hdrs.append(HttpHeader(String("cookie"), admin_cookie_pair.copy()))
    var c_auth = _run_id_ok(
        identity.authenticate_cookie(id_c, auth_hdrs^),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_true(c_auth.is_authenticated())
    _ = c_auth^

    # Admin roles + permission claims via authorize_once
    var p_cr = _run_id_ok(
        identity.authorize_once_permission(
            id_c,
            c_res.actor,
            String("roles.create"),
            String("roles"),
            PERM_TARGET_ROLES,
            Uuid16.nil(),
            PERM_OP_ROLE_CREATE,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var admin_role = _run_id_ok(
        identity.create_role(id_c, p_cr^, String("Admin")),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_equal(admin_role.name, "Admin")

    var rg_cl = _run_id_ok(
        identity.authorize_once_role(
            id_c,
            c_res.actor,
            String("roles.claim"),
            String("roles"),
            admin_role.role_id,
            PERM_OP_ROLE_CLAIM_ADD,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    _ = _run_id_ok(
        identity.add_role_claim(
            id_c, rg_cl^, String("permission"), String("orders.write")
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )

    var p_mem = _run_id_ok(
        identity.authorize_once_permission(
            id_c,
            c_res.actor,
            String("membership.add"),
            String("accounts"),
            PERM_TARGET_ACCOUNT,
            admin_uid,
            PERM_OP_MEMBERSHIP_ADD,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    _ = _run_id_ok(
        identity.admin_assign_role(
            id_c, p_mem^, admin_uid, String("Admin")
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    # Prove `effect_identity_role_claims` (`orders.write` attached ONLY to role `Admin`,
    # NOT as a user claim!) satisfies live DB `authorize_policy`!
    var req_orders = List[AuthRequirement]()
    req_orders.append(AuthRequirement.permission(String("orders.write")))
    assert_true(
        _run_id_ok(
            identity.authorize_policy(id_c, c_res.actor, req_orders^),
            control_mem,
            sql_alloc,
            id_alloc,
            shared_tokio,
            identity,
        )
    )
    # Exercise PermissionGrant-gated `admin_add_user_claim` + `admin_remove_user_claim`
    # and `authorize_once_permission_recent` consuming affine `RecentSelfGrant`!
    var l_rec_authz = _run_id_ok(
        identity.login(
            id_c,
            String("admin_mojo"),
            SecretBytes.from_region_static(secret_alloc, "AdminPass-456!"),
            persistent=False,
            lockout_on_failure=False,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var sp_rec_authz = identity.split_completed_login(
        l_rec_authz.take_completed()
    )
    var rec_actor, rec_grant = sp_rec_authz^.into_parts()
    var p_uc_add = _run_id_ok(
        identity.authorize_once_permission_recent(
            id_c,
            rec_grant^,
            String("accounts.claim.add"),
            String("accounts"),
            PERM_TARGET_ACCOUNT,
            admin_uid,
            PERM_OP_ACCOUNT_MUTATION,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    _ = _run_id_ok(
        identity.admin_add_user_claim(
            id_c,
            p_uc_add^,
            admin_uid,
            String("department"),
            String("roastery"),
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var p_uc_rm = _run_id_ok(
        identity.authorize_once_permission(
            id_c,
            rec_actor,
            String("accounts.claim.remove"),
            String("accounts"),
            PERM_TARGET_ACCOUNT,
            admin_uid,
            PERM_OP_ACCOUNT_MUTATION,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    _ = _run_id_ok(
        identity.admin_remove_user_claim(
            id_c,
            p_uc_rm^,
            admin_uid,
            String("department"),
            String("roastery"),
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    _ = rec_actor^
    _ = c_res^

    # Issue CSRF for admin_mojo + validate
    var csrf_issue_h = List[HttpHeader]()
    csrf_issue_h.append(HttpHeader(String("cookie"), admin_cookie_pair.copy()))
    csrf_issue_h.append(
        HttpHeader(String("origin"), String("http://localhost"))
    )
    var csrf_b = _run_id_ok(
        identity.issue_antiforgery(id_c, csrf_issue_h^),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var admin_csrf_tok = csrf_b.token.copy_to_string()
    var admin_csrf_cookie = _extract_cookie_pair(
        csrf_b.set_cookie_header.copy_to_string()
    )
    _ = csrf_b^

    var csrf_val_h = List[HttpHeader]()
    csrf_val_h.append(
        HttpHeader(
            String("cookie"),
            admin_cookie_pair + String("; ") + admin_csrf_cookie,
        )
    )
    csrf_val_h.append(HttpHeader(String("origin"), String("http://localhost")))
    csrf_val_h.append(HttpHeader(String("x-csrf-token"), admin_csrf_tok.copy()))
    var csrf_valid = _run_id_ok(
        identity.validate_antiforgery(id_c, csrf_val_h^),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_true(csrf_valid)

    # Bearer token issue, authenticate, refresh + keyring rotation (v1 -> v2+v1 -> v2-only)
    var l_b1 = _run_id_ok(
        identity.login(
            id_c,
            String("admin_mojo"),
            SecretBytes.from_region_static(secret_alloc, "AdminPass-456!"),
            persistent=False,
            lockout_on_failure=True,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var b1 = _run_id_ok(
        identity.issue_bearer(id_c, l_b1.take_completed()),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var access1_sec = b1.access_token.try_clone_in_region(secret_alloc)
    var b_auth1 = _run_id_ok(
        identity.authenticate_bearer(id_c, access1_sec^),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_true(Bool(b_auth1))
    _ = b_auth1^

    var b2 = _run_id_ok(
        identity.refresh_bearer(id_c, b1^.into_refresh_token()),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var access_v1 = b2.access_token.try_clone_in_region(secret_alloc)
    _ = b2^

    # Rotate keyring v1 -> v2+v1 + reload from SQLx
    var rot1_rev = _run_id_ok(
        identity.rotate_keyring(id_c, String(_KEYRING_V2_WITH_V1)),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var reload_rev = _run_id_ok(
        identity.reload_keyring(id_c),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_equal(reload_rev, rot1_rev)

    # Old v1 bearer still valid under v2+v1!
    var b_v1_compat = _run_id_ok(
        identity.authenticate_bearer(
            id_c, access_v1.try_clone_in_region(secret_alloc)
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_true(Bool(b_v1_compat))
    _ = b_v1_compat^

    # Mint fresh v2 bearer, rotate to v2-only, verify v1 rejected & v2 accepted!
    var l_b2 = _run_id_ok(
        identity.login(
            id_c,
            String("admin_mojo"),
            SecretBytes.from_region_static(secret_alloc, "AdminPass-456!"),
            persistent=False,
            lockout_on_failure=True,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var b_v2 = _run_id_ok(
        identity.issue_bearer(id_c, l_b2.take_completed()),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var access_v2 = b_v2.access_token.try_clone_in_region(secret_alloc)
    _ = b_v2^

    _ = _run_id_ok(
        identity.rotate_keyring(id_c, String(_KEYRING_V2_ONLY), rot1_rev),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var b_v1_dead = _run_id_ok(
        identity.authenticate_bearer(id_c, access_v1^),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_false(Bool(b_v1_dead))
    var b_v2_ok = _run_id_ok(
        identity.authenticate_bearer(
            id_c, access_v2.try_clone_in_region(secret_alloc)
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_true(Bool(b_v2_ok))
    var stamp_actor = b_v2_ok.take()

    # Security stamp rotation revokes previously valid v2 bearer immediately!
    _ = _run_id_ok(
        identity.update_security_stamp(id_c, stamp_actor),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    _ = stamp_actor^
    var b_v2_revoked = _run_id_ok(
        identity.authenticate_bearer(id_c, access_v2^),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    assert_false(Bool(b_v2_revoked))

    # Logout bearer + logout cookie (CSRF-protected)
    var l_lo = _run_id_ok(
        identity.login(
            id_c,
            String("plain_mojo"),
            SecretBytes.from_region_static(secret_alloc, "PlainPass-123!"),
            persistent=False,
            lockout_on_failure=True,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var sp_lo = identity.split_completed_login(l_lo.take_completed())
    _ = _run_id_ok(
        identity.logout_bearer(id_c, sp_lo.actor),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    _ = sp_lo^

    # -----------------------------------------------------------------------
    # 9. Live ASGI Server (`AsgiServer.with_host`) + `IdentityAsgiHook`
    # -----------------------------------------------------------------------
    # Issue fresh v2 cookies + CSRF for `admin_mojo` and `plain_mojo` (post security_stamp rotation!)
    var l_adm_live = _run_id_ok(
        identity.login(
            id_c,
            String("admin_mojo"),
            SecretBytes.from_region_static(secret_alloc, "AdminPass-456!"),
            persistent=True,
            lockout_on_failure=True,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var c_adm_live = _run_id_ok(
        identity.sign_in_cookie(id_c, l_adm_live.take_completed()),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var live_admin_cookie = _extract_cookie_pair(
        c_adm_live.set_cookie_header.copy_to_string()
    )
    _ = c_adm_live^

    var live_csrf_h = List[HttpHeader]()
    live_csrf_h.append(HttpHeader(String("cookie"), live_admin_cookie.copy()))
    live_csrf_h.append(HttpHeader(String("origin"), String("http://localhost")))
    var live_csrf = _run_id_ok(
        identity.issue_antiforgery(id_c, live_csrf_h^),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var live_csrf_tok = live_csrf.token.copy_to_string()
    var live_csrf_cookie = _extract_cookie_pair(
        live_csrf.set_cookie_header.copy_to_string()
    )
    _ = live_csrf^

    var l_pln_live = _run_id_ok(
        identity.login(
            id_c,
            String("plain_mojo"),
            SecretBytes.from_region_static(secret_alloc, "PlainPass-123!"),
            persistent=True,
            lockout_on_failure=True,
        ),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var c_pln_live = _run_id_ok(
        identity.sign_in_cookie(id_c, l_pln_live.take_completed()),
        control_mem,
        sql_alloc,
        id_alloc,
        shared_tokio,
        identity,
    )
    var live_plain_cookie = _extract_cookie_pair(
        c_pln_live.set_cookie_header.copy_to_string()
    )
    _ = c_pln_live^

    # Install IdentityAsgiHook onto AsgiExtensions
    var hook = IdentityAsgiHook(
        enable_cookie_auth=True,
        enable_bearer_auth=True,
        enforce_global_csrf_on_unsafe=False,
    )
    hook.add_route(
        ProtectedRouteRule(
            String("/admin"),
            require_auth=True,
            require_csrf=False,
            required_role=String("Admin"),
        )
    )
    hook.add_route(
        ProtectedRouteRule(
            String("/protected/mutate"),
            require_auth=True,
            require_csrf=True,
            required_role=String("Admin"),
            required_permission=String("orders.write"),
        )
    )
    var exts = AsgiExtensions.create(asgi_driver_mem)
    install_identity_hook(identity, exts, hook)

    var asgi_state = (
        asgi_driver_mem.reserve[_AsgiState]()
        .initialize(
            _AsgiState(
                live_admin_cookie^,
                live_csrf_cookie^,
                live_csrf_tok^,
                live_plain_cookie^,
            )
        )
        .share()
    )
    var cancel = RunCancellation.prepare(asgi_driver_mem)
    var asgi_c = EffectConstruction[AsgiError, _HostEnv](
        asgi_driver_mem.try_clone(), _on_asgi_mem
    )
    var app = (
        Effect[NoneType, AsgiError, _HostEnv]
        .succeed[_on_asgi_mem](NoneType(), asgi_c.memory())
        .flat_map_with_storage[Int, NoneType, _app_dispatch](asgi_c, 0)
    )
    var policy = AsgiPolicy[AsgiError, _HostEnv](
        HostPolicy(UInt32(2000), False, False),
        _id_asgi_err,
        _on_asgi_err,
        None,
    )
    var server = AsgiServer[AsgiError, _HostEnv](
        "127.0.0.1:0", asgi_cap, policy, app^
    ).with_extensions(exts^)
    var host_prog = server^.with_host[Int32, _use_live_host, _on_asgi_mem](
        asgi_c
    )
    var host_env = _HostEnv(
        asgi_driver_mem.try_clone(),
        asgi_cleanup_mem.try_clone(),
        asgi_rust_alloc.try_clone(),
        asgi_payload_alloc.try_clone(),
        asgi_rt.try_clone(),
        cancel^,
        None,
        identity.try_clone(),
        asgi_state.try_clone(),
    )
    var host_exit = run_effect_exit(host_prog^, host_env^)
    assert_true(host_exit.is_success())
    var probe_rc: Int32
    try:
        probe_rc = host_exit^.take()
    except reason:
        _ = reason^
        raise Error("expected live ASGI host probe success")
    assert_equal(probe_rc, Int32(0))
    assert_equal(Int(asgi_state.value().grant_seen_count.load()), 1)
    assert_equal(Int(asgi_state.value().authz_once_ok_count.load()), 1)
    _ = asgi_state^

    # -----------------------------------------------------------------------
    # 10. Teardown & Zero-Leak Verification Across ALL 9 Disjoint Regions!
    # -----------------------------------------------------------------------
    assert_equal(identity.active_grant_count(), 0)
    _ = identity^
    assert_equal(id_mem.usage().active, 0)

    sql_client.close()
    _ = sql_client^
    assert_equal(sql_mem.usage().active, 0)

    _ = shared_tokio^
    _ = asgi_rt^
    _ = asgi_rust_alloc^
    _ = asgi_payload_alloc^
    _ = sql_alloc^
    _ = id_alloc^
    _ = secret_alloc^
    _ = sql_c^
    _ = id_c^
    _ = asgi_c^

    assert_equal(asgi_rust_mem.usage().active, 0)
    assert_equal(asgi_driver_mem.usage().active, 0)
    assert_equal(asgi_payload_mem.usage().active, 0)
    assert_equal(asgi_cleanup_mem.usage().active, 0)
    assert_equal(sql_mem.usage().active, 0)
    assert_equal(id_mem.usage().active, 0)
    assert_equal(control_mem.usage().active, 0)
    assert_equal(secret_mem.usage().active, 0)
    assert_equal(sibling_mem.usage().active, 0)

    _ = sealed^
    _unlink_file(db_path)
    _unlink_file(db_path + String("-wal"))
    _unlink_file(db_path + String("-shm"))
    print("PASS: test_identity_runtime")
