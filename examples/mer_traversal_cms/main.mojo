"""Turso MVCC SQL-persisted Hybrid Traversal + ACL + MultiView + Vite `@ui-sdk/web`
+ DSD Suspense CMS on `@mpkgs/mer` (`examples/mer_traversal_cms/`).

Usage:
  mer_traversal_cms [serve] [--host 127.0.0.1] [--port 8081] [--db-path :memory:]
                            [--memory-mb 256] [--auto-migrate]
  mer_traversal_cms migrate up [--db-path ./cms.db] [--memory-mb 256]
  mer_traversal_cms migrate down [--steps 1] [--db-path ./cms.db] [--memory-mb 256]
  mer_traversal_cms migrate status [--db-path ./cms.db] [--memory-mb 256]
  mer_traversal_cms migrate recover [--mark-applied | --mark-rolled-back | --abort]
                                    [--db-path ./cms.db] [--memory-mb 256]
  mer_traversal_cms migrate verify [--memory-mb 256]
  mer_traversal_cms seed [--db-path ./cms.db] [--memory-mb 256]
"""

from std.sys import argv
from effect import (
    HasMemory,
    PreparedMemory,
    RegionAllocator,
    SealedPlan,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiTokioRuntime
from effect_sql import (
    HasSqlClient,
    HasSqlMemory,
    HasSqlTokioRuntime,
    SharedTokioRuntime,
    SqlCapacities,
    SqlClient,
    SqlConnectOptions,
    run_sql_effect_exit,
)
from effect_server_identity import (
    AdminPolicyMap,
    CAP_ALL,
    COOKIE_SAMESITE_LAX,
    CookiePolicy,
    HasIdentity,
    HasIdentityMemory,
    IdentityCapacity,
    IdentityHandle,
    IdentityServiceConfig,
    POL_ALL,
    PasswordCryptoConfig,
    StaticGrantPolicy,
)
from effect_server_web import (
    CSP_DIR_CONNECT_SRC,
    CSP_DIR_DEFAULT_SRC,
    CSP_DIR_IMG_SRC,
    CSP_DIR_OBJECT_SRC,
    CSP_DIR_SCRIPT_SRC,
    CSP_DIR_STYLE_SRC,
    CSP_SRC_NATIVE,
    CSP_SRC_NONCE,
    CSP_SRC_NONE,
    CSP_SRC_SELF,
    WebCspSourceConfig,
    WebSecurityConfig,
)
from mer import (
    BoundAddress,
    IdentityLimits,
    MB,
    MerCliArgs,
    MerCliCommand,
    MerError,
    MerResolvedPlan,
    MerSegments,
    ServerLimits,
    SqlLimits,
    WebSecurityLimits,
    carve_mer_segments,
    check_mer_zero_leaks,
    make_asgi_app,
    make_server,
    parse_mer_cli_args,
    run_mer_sql_migrate_down,
    run_mer_sql_migrate_recover_decision,
    run_mer_sql_migrate_status,
    run_mer_sql_migrate_verify,
    run_mer_sql_migrations,
)
from mer.config import ext_active_segment_count
from mer.includes import (
    prepare_mer_identity_sql,
    prepare_mer_sql_with_shared_tokio,
    verify_mer_identity_zero_active_grants,
)
from cms import (
    CMS_CFG,
    CMS_EXTENSIONS,
    CMS_MIGRATION_JOURNAL,
    CmsAppCfg,
    build_cms_migration_steps,
    build_cms_verification_queries,
    cms_seed_only_in_env,
    cms_startup_seed_effect,
    verify_cms_compile_time_config,
)

# RFC 9293 / IANA 16-bit TCP port bounds (0 requests an OS-assigned ephemeral port).
comptime _TCP_PORT_MIN: Int = 0
comptime _TCP_PORT_MAX: Int = 65535

comptime CMS_DEFAULT_HOST: StaticString = StaticString("127.0.0.1")
comptime CMS_DEFAULT_PORT: Int = 8081
comptime CMS_DEFAULT_DB_PATH: StaticString = StaticString(":memory:")
comptime CMS_DEFAULT_MEMORY_MB: Int = 256
comptime CMS_MIN_MEMORY_MB: Int = 64
comptime CMS_MAX_HEADERS: Int = 32
comptime CMS_MAX_BODY_BYTES: Int = 131072
comptime CMS_MAX_HEADER_BYTES: Int = 4096
comptime CMS_MAX_CSP_HEADER_BYTES: Int = 2048
comptime CMS_MAX_RENDER_BYTES: Int = 65536
comptime CMS_MAX_PROBLEM_BYTES: Int = 4096

# Consumer-chosen 8-segment percentage split summing to exactly 100 (verified at comptime).
comptime CMS_SERVER_PCT: Int = 42
comptime CMS_APP_PCT: Int = 18
comptime CMS_SQL_PCT: Int = 16
comptime CMS_IDENTITY_PCT: Int = 14
comptime CMS_WEB_PCT: Int = 10

comptime CMS_GRANT_POLICY = StaticGrantPolicy[3600, 600]
comptime CMS_TRUSTED_ORIGIN: StaticString = StaticString("https://cms.local")
comptime CMS_KEYRING_XML: StaticString = StaticString(
    '<repository><key id="88888888-8888-4888-8888-888888888888"'
    ' version="1"><creationDate>2025-01-01T00:00:00Z</creationDate><activationDate>2025-01-01T00:00:00Z</activationDate><expirationDate>2099-12-31T00:00:00Z</expirationDate><descriptor'
    ' deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer,'
    ' Microsoft.AspNetCore.DataProtection"><descriptor><encryption'
    ' algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey'
    ' xmlns:p4="http://schemas.asp.net/2015/03/dataProtection"'
    ' p4:requiresEncryption="true"><value>MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=</value></masterKey></descriptor></descriptor></key></repository>'
)


# ---------------------------------------------------------------------------
# 1. Pyramid / Alembic CLI Parser (delegating to `parse_mer_cli_args`)
# ---------------------------------------------------------------------------


struct CmsCliConfig(Copyable, Movable):
    var args: MerCliArgs
    var memory_mb: Int

    def __init__(out self, var args: MerCliArgs, memory_mb: Int):
        self.args = args^
        self.memory_mb = memory_mb

    def __init__(out self, *, copy: Self):
        self.args = copy.args.copy()
        self.memory_mb = copy.memory_mb


def _print_cli_help():
    print(
        "Usage:\n"
        "  mer_traversal_cms [serve] [FLAGS]\n"
        "  mer_traversal_cms migrate up [--db-path PATH] [--memory-mb MB]\n"
        "  mer_traversal_cms migrate down [--steps N] [--db-path PATH]"
        " [--memory-mb MB]\n"
        "  mer_traversal_cms migrate status [--db-path PATH] [--memory-mb MB]\n"
        "  mer_traversal_cms migrate recover [--mark-applied |"
        " --mark-rolled-back | --abort] [--db-path PATH] [--memory-mb MB]\n"
        "  mer_traversal_cms migrate verify [--memory-mb MB]\n"
        "  mer_traversal_cms seed [--db-path PATH] [--memory-mb MB]\n"
        "\n"
        "Flags:\n"
        "  --host HOST              HTTP listen host (default: 127.0.0.1)\n"
        "  --port PORT              HTTP listen port 0..=65535 (default: 8081)\n"
        "  --db-path PATH           Turso MVCC database path or :memory:"
        " (default: :memory:)\n"
        "  --memory-mb MB           Root regional MemoryPlan budget in MiB"
        " (default: 256, min: 64)\n"
        "  --steps N                Number of reversible steps for 'migrate"
        " down' (default: 1)\n"
        "  --auto-migrate           Allow 'serve' to auto-apply pending"
        " migrations\n"
        "  --mark-applied           Recovery decision: mark dirty migration"
        " applied\n"
        "  --mark-rolled-back       Recovery decision: mark dirty migration"
        " rolled back\n"
        "  --abort                  Recovery decision: abort without modifying"
        " journal (default)\n"
        "  -h, --help               Show this help message",
        flush=True,
    )


def _parse_cli_args() raises -> CmsCliConfig:
    var raw = argv()
    var n = len(raw)
    var memory_mb = CMS_DEFAULT_MEMORY_MB
    var filtered = List[String](capacity=n)
    if n > 0:
        filtered.append(String(raw[0]))
    var i = 1
    while i < n:
        var tok = String(raw[i])
        if tok == "--memory-mb":
            if i + 1 >= n:
                raise Error("--memory-mb requires an integer value")
            memory_mb = Int(String(raw[i + 1]))
            if memory_mb < CMS_MIN_MEMORY_MB or memory_mb > Int.max // MB:
                raise Error(
                    "--memory-mb must be >= "
                    + String(CMS_MIN_MEMORY_MB)
                    + " and within Int range"
                )
            i += 2
        else:
            filtered.append(tok^)
            i += 1

    var parsed = parse_mer_cli_args(
        filtered,
        default_host=String(CMS_DEFAULT_HOST),
        default_port=CMS_DEFAULT_PORT,
        default_db_path=String(CMS_DEFAULT_DB_PATH),
    )
    if parsed.command != MerCliCommand.help:
        if parsed.host.byte_length() == 0:
            raise Error("--host must be non-empty")
        if parsed.port < _TCP_PORT_MIN or parsed.port > _TCP_PORT_MAX:
            raise Error("--port must be in 0..=65535")
        if parsed.db_path.byte_length() == 0:
            raise Error("--db-path must be non-empty")
    return CmsCliConfig(parsed^, memory_mb)


# ---------------------------------------------------------------------------
# 2. Turso MVCC, Identity, Web Security & Unified `ServerLimits` Builders
# ---------------------------------------------------------------------------


def _build_cms_sql_capacities() -> SqlCapacities:
    return SqlCapacities(
        max_connections=UInt32(8),
        sessions=UInt32(16),
        frames_per_session=UInt32(8),
        row_lanes=UInt32(8),
        rows_per_lane=UInt32(64),
        max_columns_per_row=UInt32(16),
        bytes_per_row=UInt32(4096),
        column_name_bytes=UInt32(256),
        column_type_bytes=UInt32(256),
        prepared_statements=UInt32(16),
        statement_sql_bytes=UInt32(2048),
        statement_bindings=UInt32(16),
        statement_binding_bytes=UInt32(4096),
        prepared_batches=UInt32(4),
        statements_per_batch=UInt32(32),
        result_outputs=UInt32(16),
        rows_per_output=UInt32(64),
        cleanup_buffers=UInt32(16),
        cleanup_retained_entries=UInt32(16),
        panic_slots=UInt32(8),
        panic_bytes_per_message=UInt32(512),
        recipe_frames=UInt32(32),
    )


def _build_cms_sql_options(
    effective_db_path: String,
    is_mem: Bool,
    create_if_missing: Bool,
) -> SqlConnectOptions:
    """Build native Turso MVCC `SqlConnectOptions` (`mvcc=True` unconditionally, including `:memory:`)."""
    return SqlConnectOptions(
        url_or_path=effective_db_path.copy(),
        statement_cache_capacity=UInt32(64),
        busy_timeout_ms=UInt32(5000),
        foreign_keys=True,
        create_if_missing=create_if_missing,
        read_only=False,
        experimental_fts=False,
        acknowledge_native_turso_memory=True,
        in_memory=is_mem,
        sync_remote_url=String(""),
        sync_auth_token=String(""),
        mvcc=True,
    )


def _build_cms_identity_capacities() -> IdentityCapacity:
    return IdentityCapacity(
        workflow_admission=UInt32(16),
        password_workers=UInt32(2),
        password_managers=UInt32(8),
        max_blocking_threads=UInt32(4),
        invocations=UInt32(16),
        security_records_per_invocation=UInt32(4),
        security_record_bytes=UInt32(16384),
        record_operations=UInt32(16),
        record_bytes=UInt32(16384),
        challenge_capacity=UInt32(16),
        scope_payload_bytes=UInt32(4096),
        result_text_bytes=UInt32(4096),
        grants_per_admitted_lane=UInt32(4),
    )


def _build_cms_trusted_origins(host: String, port: Int) -> String:
    """Build same-scheme CSV of trusted origins for `BrowserSecurityPolicy`."""
    if port > 0:
        var p = String(port)
        var out = String("http://127.0.0.1:") + p + ",http://localhost:" + p
        if (
            host != "127.0.0.1"
            and host != "localhost"
            and host.byte_length() > 0
        ):
            out += ",http://" + host + ":" + p
        return out^
    return String(CMS_TRUSTED_ORIGIN)


def _build_cms_admin_policies() -> AdminPolicyMap:
    """Require `role="admin"` across all 10 live DB admin RBAC operations."""
    var policies = AdminPolicyMap()
    policies.require_role_for_all_admin_ops(String("admin"))
    return policies^


def _build_cms_identity_config(
    host: String, port: Int
) -> IdentityServiceConfig:
    var gp = CMS_GRANT_POLICY().to_grant_policy()
    var cp = CookiePolicy(
        cookie_name=String(".MerCms.Auth"),
        cookie_path=String("/"),
        same_site=COOKIE_SAMESITE_LAX,
        secure=False,
        http_only=True,
        allow_refresh=True,
        session_lifetime_secs=UInt64(3600),
        cookie_header_limit_bytes=16384,
    )
    return IdentityServiceConfig(
        grant_policy=gp,
        cookie_policy=cp^,
        password_crypto=PasswordCryptoConfig(UInt32(5000)),
        bearer_lifetime_secs=UInt64(1800),
        bearer_header_limit_bytes=16384,
        auth_scheme=String("MerCms.Auth"),
        trusted_origin=_build_cms_trusted_origins(host, port),
        initial_keyring_xml=String(CMS_KEYRING_XML),
        passkey_rp_id=String("cms.local"),
        passkey_rp_name=String("Mer Traversal CMS"),
        passkey_origin=String(CMS_TRUSTED_ORIGIN),
        external_shared_secret=String("mer-traversal-cms-ext-secret"),
        key_repo_owner=String("mer-traversal-cms-host"),
        default_registration_roles=String("viewer"),
        admin_policies=_build_cms_admin_policies(),
    )


def _build_cms_web_security_config() -> WebSecurityConfig:
    var cfg = WebSecurityConfig()
    cfg.with_body_limit(CMS_MAX_BODY_BYTES)
    cfg.with_nonce(True)
    cfg.with_browser_defaults(
        String("strict-origin-when-cross-origin"), String("DENY")
    )
    var default_srcs = List[WebCspSourceConfig]()
    default_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    cfg.add_csp_directive(CSP_DIR_DEFAULT_SRC, default_srcs^)
    var script_srcs = List[WebCspSourceConfig]()
    script_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    script_srcs.append(WebCspSourceConfig(CSP_SRC_NONCE))
    cfg.add_csp_directive(CSP_DIR_SCRIPT_SRC, script_srcs^)
    var style_srcs = List[WebCspSourceConfig]()
    style_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    style_srcs.append(WebCspSourceConfig(CSP_SRC_NONCE))
    cfg.add_csp_directive(CSP_DIR_STYLE_SRC, style_srcs^)
    var img_srcs = List[WebCspSourceConfig]()
    img_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    img_srcs.append(WebCspSourceConfig(CSP_SRC_NATIVE, String("data:")))
    cfg.add_csp_directive(CSP_DIR_IMG_SRC, img_srcs^)
    var connect_srcs = List[WebCspSourceConfig]()
    connect_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    cfg.add_csp_directive(CSP_DIR_CONNECT_SRC, connect_srcs^)
    var obj_srcs = List[WebCspSourceConfig]()
    obj_srcs.append(WebCspSourceConfig(CSP_SRC_NONE))
    cfg.add_csp_directive(CSP_DIR_OBJECT_SRC, obj_srcs^)
    return cfg^


def _build_cms_limits(
    memory_mb: Int, effective_db_path: String
) -> ServerLimits[
    CmsAppCfg,
    memory=0,
    server_pct=CMS_SERVER_PCT,
    app_pct=CMS_APP_PCT,
    sql_pct=CMS_SQL_PCT,
    identity_pct=CMS_IDENTITY_PCT,
    web_pct=CMS_WEB_PCT,
]:
    return ServerLimits[
        CmsAppCfg,
        memory=0,
        server_pct=CMS_SERVER_PCT,
        app_pct=CMS_APP_PCT,
        sql_pct=CMS_SQL_PCT,
        identity_pct=CMS_IDENTITY_PCT,
        web_pct=CMS_WEB_PCT,
    ](
        max_concurrency=16,
        max_response_headers=24,
        drain_timeout_ms=3000,
        memory_bytes=memory_mb * MB,
        max_request_body_bytes=CMS_MAX_BODY_BYTES,
        max_response_header_bytes=CMS_MAX_HEADER_BYTES,
        max_render_bytes=CMS_MAX_RENDER_BYTES,
        max_problem_bytes=CMS_MAX_PROBLEM_BYTES,
        extra_driver_slots_per_request=48,
        sql=SqlLimits.advanced(
            db_path=effective_db_path,
            capacities=_build_cms_sql_capacities(),
            mvcc=True,
        ),
        identity=IdentityLimits.advanced(_build_cms_identity_capacities()),
        web=WebSecurityLimits(max_csp_header_bytes=CMS_MAX_CSP_HEADER_BYTES),
    )


# ---------------------------------------------------------------------------
# 3. Consumer-Budgeted Regional CLI SQL / Identity Subcommand Runner
# ---------------------------------------------------------------------------


struct _CmsCliSeedEnv(
    HasIdentity,
    HasIdentityMemory,
    HasMemory,
    HasSqlClient,
    HasSqlMemory,
    HasSqlTokioRuntime,
    UnsafeAuditedCapture,
):
    """Minimal consumer-budgeted Effect environment for the explicit `seed` CLI subcommand."""

    comptime IdentityCaps: UInt32 = CAP_ALL
    comptime IdentityPolicies: UInt32 = POL_ALL

    var control_mem: PreparedMemory
    var sql_alloc: RegionAllocator
    var id_alloc: RegionAllocator
    var tokio_rt: SharedTokioRuntime
    var client: SqlClient
    var id_handle: IdentityHandle[CAP_ALL, POL_ALL]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        var sql_alloc: RegionAllocator,
        var id_alloc: RegionAllocator,
        var tokio_rt: SharedTokioRuntime,
        var client: SqlClient,
        var id_handle: IdentityHandle[CAP_ALL, POL_ALL],
    ):
        self.control_mem = control_mem^
        self.sql_alloc = sql_alloc^
        self.id_alloc = id_alloc^
        self.tokio_rt = tokio_rt^
        self.client = client^
        self.id_handle = id_handle^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def sql_control_memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def sql_segment_allocator(ref self) -> ref[self] RegionAllocator:
        return self.sql_alloc

    def sql_tokio_runtime(ref self) -> ref[self] SharedTokioRuntime:
        return self.tokio_rt

    def sql_client(ref self) -> ref[self] SqlClient:
        return self.client

    def identity_control_memory(ref self) -> ref[self] PreparedMemory:
        return self.control_mem

    def identity_segment_allocator(ref self) -> ref[self] RegionAllocator:
        return self.id_alloc

    def identity(
        ref self,
    ) -> ref[self] IdentityHandle[Self.IdentityCaps, Self.IdentityPolicies]:
        return self.id_handle


struct _CmsCliHolder(Movable):
    """Deterministic reverse-order teardown coordinator for CLI SQL/Identity subcommands."""

    var driver_mem: Optional[PreparedMemory]
    var control_mem: Optional[PreparedMemory]
    var rust_alloc: Optional[RegionAllocator]
    var sql_alloc: Optional[RegionAllocator]
    var id_alloc: Optional[RegionAllocator]
    var asgi_rt: Optional[AsgiTokioRuntime]
    var shared_tokio: Optional[SharedTokioRuntime]
    var sql_client: Optional[SqlClient]
    var id_handle: Optional[IdentityHandle[CAP_ALL, POL_ALL]]

    def __init__(out self):
        self.driver_mem = None
        self.control_mem = None
        self.rust_alloc = None
        self.sql_alloc = None
        self.id_alloc = None
        self.asgi_rt = None
        self.shared_tokio = None
        self.sql_client = None
        self.id_handle = None

    def release_all(deinit self, verify_grants: Bool) -> Optional[String]:
        var err_msg: Optional[String] = None
        if self.id_handle:
            var id_h = self.id_handle.take()
            if verify_grants:
                try:
                    verify_mer_identity_zero_active_grants[CAP_ALL, POL_ALL](
                        id_h
                    )
                except id_err:
                    err_msg = String(
                        "CMS identity CLI teardown detected active grants: "
                    ) + String(id_err)
            _ = id_h^
        if self.sql_client:
            var sc = self.sql_client.take()
            sc.close()
            _ = sc^
        if self.shared_tokio:
            var st = self.shared_tokio.take()
            _ = st^
        if self.asgi_rt:
            var art = self.asgi_rt.take()
            _ = art^
        if self.id_alloc:
            var ia = self.id_alloc.take()
            _ = ia^
        if self.sql_alloc:
            var sa = self.sql_alloc.take()
            _ = sa^
        if self.rust_alloc:
            var ra = self.rust_alloc.take()
            _ = ra^
        if self.control_mem:
            var cm = self.control_mem.take()
            _ = cm^
        if self.driver_mem:
            var dm = self.driver_mem.take()
            _ = dm^
        return err_msg^


def _format_version_list(versions: List[Int64]) -> String:
    var out = String("")
    for i in range(len(versions)):
        if i > 0:
            out += ","
        out += String(versions[i])
    return out^


def _prepare_cli_identity_handle(
    res: _CmsCliHolder,
    plan: MerResolvedPlan,
    cli: CmsCliConfig,
) raises -> IdentityHandle[CAP_ALL, POL_ALL]:
    guard case .some(ref id_cap) = plan.identity_cap else:
        raise Error("Missing resolved IdentityCapacity")
    guard case .some(ref id_budget) = plan.identity_budget else:
        raise Error("Missing resolved IdentitySegmentBudget")
    guard case .some(ref sc) = res.sql_client else:
        raise Error("Internal error: SqlClient missing")
    guard case .some(ref ia) = res.id_alloc else:
        raise Error("Internal error: IdentityAllocator missing")
    guard case .some(ref cm) = res.control_mem else:
        raise Error("Internal error: ControlMemory missing")
    guard case .some(ref st) = res.shared_tokio else:
        raise Error("Internal error: SharedTokioRuntime missing")
    return prepare_mer_identity_sql[CAP_ALL, POL_ALL](
        sc,
        ia,
        cm,
        st,
        id_cap,
        id_budget,
        _build_cms_identity_config(cli.args.host, cli.args.port),
    )


def _run_cli_sql_body(
    cli: CmsCliConfig,
    effective_db_path: String,
    is_mem: Bool,
    plan: MerResolvedPlan,
    segs: MerSegments[CMS_EXTENSIONS],
    mut res: _CmsCliHolder,
) raises:
    guard case .some(ref sq_cap) = plan.sql_cap else:
        raise Error("Missing resolved SqlCapacities")
    guard case .some(ref sq_budget) = plan.sql_budget else:
        raise Error("Missing resolved SqlSegmentBudget")

    var driver_mem = segs.asgi_driver_mem.try_clone()
    var control_mem = segs.control_mem.try_clone()
    var rust_alloc = RegionAllocator(segs.asgi_rust_mem)
    var sql_alloc = RegionAllocator(segs.sql_memory())

    var asgi_rt = AsgiTokioRuntime.prepare(
        rust_alloc,
        driver_mem,
        plan.asgi_rust_budget,
        plan.tokio_config,
    )
    var shared_tokio = SharedTokioRuntime.from_owned_raw(
        asgi_rt.shared_tokio_handle(), control_mem
    )

    var target_is_mem = is_mem
    var target_path = effective_db_path.copy()
    var create_if_missing = target_is_mem
    if cli.args.command == MerCliCommand.migrate_verify:
        target_is_mem = True
        target_path = String(":memory:")
        create_if_missing = True
    elif (
        cli.args.command == MerCliCommand.migrate_up
        or cli.args.command == MerCliCommand.seed
    ):
        create_if_missing = True

    var sql_opts = _build_cms_sql_options(
        target_path, target_is_mem, create_if_missing
    )
    var sql_client = prepare_mer_sql_with_shared_tokio(
        shared_tokio,
        sql_alloc,
        control_mem,
        sq_budget,
        sq_cap,
        sql_opts,
    )

    res.driver_mem = driver_mem^
    res.control_mem = control_mem^
    res.rust_alloc = rust_alloc^
    res.sql_alloc = sql_alloc^
    res.asgi_rt = asgi_rt^
    res.shared_tokio = shared_tokio^
    res.sql_client = sql_client^

    if cli.args.command == MerCliCommand.seed:
        res.id_alloc = RegionAllocator(segs.identity_memory())
        res.id_handle = _prepare_cli_identity_handle(res, plan, cli)

    # All mutations to `res` are complete above; borrow immutably below.
    guard case .some(ref sc) = res.sql_client else:
        raise Error("Internal error: SqlClient missing")
    guard case .some(ref st) = res.shared_tokio else:
        raise Error("Internal error: SharedTokioRuntime missing")
    guard case .some(ref sa) = res.sql_alloc else:
        raise Error("Internal error: SqlAllocator missing")
    guard case .some(ref cm) = res.control_mem else:
        raise Error("Internal error: ControlMemory missing")

    if cli.args.command == MerCliCommand.migrate_up:
        var applied = run_mer_sql_migrations(
            sc, st, sa, cm, CMS_MIGRATION_JOURNAL, build_cms_migration_steps()
        )
        print(
            "MER_CMS_MIGRATE_UP_OK applied="
            + String(applied)
            + " db="
            + effective_db_path,
            flush=True,
        )
        return

    if cli.args.command == MerCliCommand.migrate_down:
        var versions, rolled_back = run_mer_sql_migrate_down(
            sc,
            st,
            sa,
            cm,
            CMS_MIGRATION_JOURNAL,
            build_cms_migration_steps(),
            cli.args.steps,
        )
        print(
            "MER_CMS_MIGRATE_DOWN_OK rolled_back="
            + String(rolled_back)
            + " versions=["
            + _format_version_list(versions)
            + "] db="
            + effective_db_path,
            flush=True,
        )
        return

    if cli.args.command == MerCliCommand.migrate_status:
        var status = run_mer_sql_migrate_status(
            sc, st, sa, cm, CMS_MIGRATION_JOURNAL, build_cms_migration_steps()
        )
        if status.dirty.present:
            print(
                "MER_CMS_MIGRATE_STATUS dirty=true version="
                + String(status.dirty.version)
                + " name="
                + String(status.dirty.name())
                + " db="
                + effective_db_path,
                flush=True,
            )
        else:
            print(
                "MER_CMS_MIGRATE_STATUS dirty=false pending="
                + String(len(status.pending_versions))
                + " versions=["
                + _format_version_list(status.pending_versions)
                + "] current="
                + ("true" if status.is_clean_and_current() else "false")
                + " db="
                + effective_db_path,
                flush=True,
            )
        return

    if cli.args.command == MerCliCommand.migrate_recover:
        run_mer_sql_migrate_recover_decision(
            sc,
            st,
            sa,
            cm,
            CMS_MIGRATION_JOURNAL,
            build_cms_migration_steps(),
            cli.args.recovery_decision,
        )
        print(
            "MER_CMS_MIGRATE_RECOVER_OK decision="
            + String(cli.args.recovery_decision)
            + " db="
            + effective_db_path,
            flush=True,
        )
        return

    if cli.args.command == MerCliCommand.migrate_verify:
        var steps = build_cms_migration_steps()
        var queries = build_cms_verification_queries()
        var report = run_mer_sql_migrate_verify(
            sc,
            st,
            sa,
            cm,
            String(CMS_MIGRATION_JOURNAL),
            steps^,
            queries^,
            verify_reversibility=True,
        )
        print(
            "MER_CMS_MIGRATE_VERIFY_OK migrations_applied="
            + String(report.migrations_applied)
            + " queries_verified="
            + String(report.queries_verified)
            + " reversibility_verified="
            + ("true" if report.reversibility_verified else "false"),
            flush=True,
        )
        return

    if cli.args.command == MerCliCommand.seed:
        guard case .some(ref dm) = res.driver_mem else:
            raise Error("Internal error: DriverMemory missing")
        guard case .some(ref ia) = res.id_alloc else:
            raise Error("Internal error: IdentityAllocator missing")
        guard case .some(ref ih) = res.id_handle else:
            raise Error("Internal error: IdentityHandle missing")

        var applied = run_mer_sql_migrations(
            sc, st, sa, cm, CMS_MIGRATION_JOURNAL, build_cms_migration_steps()
        )
        var seed_env = _CmsCliSeedEnv(
            dm.try_clone(),
            sa.try_clone(),
            ia.try_clone(),
            st.try_clone(),
            sc.try_clone(),
            ih.try_clone(),
        )
        var seed_eff = cms_seed_only_in_env[_CmsCliSeedEnv](seed_env)
        var exit = run_sql_effect_exit(seed_eff^, seed_env^)
        if not exit.is_success():
            try:
                _ = exit^.take()
            except reason:
                if reason.is_expected():
                    var mer_err: MerError[NoneType]
                    try:
                        mer_err = reason^.take_expected()
                    except unexpected:
                        _ = unexpected^
                        raise Error(
                            "CMS seed failed with unexpected exit reason"
                        )
                    raise Error(String("CMS seed failed: ") + String(mer_err))
                _ = reason^
                raise Error("CMS seed failed with non-expected exit reason")
        else:
            _ = exit^
        print(
            "MER_CMS_SEED_OK migrations_applied="
            + String(applied)
            + " db="
            + effective_db_path,
            flush=True,
        )


def _run_cli_with_budget(
    cli: CmsCliConfig,
    effective_db_path: String,
    is_mem: Bool,
) raises:
    """Execute one CLI migration/seed command inside consumer-budgeted regions with 0-leak verification."""
    var limits = _build_cms_limits(cli.memory_mb, effective_db_path)
    var plan = limits.resolve_plan[CMS_MAX_HEADERS]()
    var segs: MerSegments[CMS_EXTENSIONS]
    var sealed: SealedPlan
    segs, sealed = carve_mer_segments[CMS_EXTENSIONS](plan.segment_plan)

    var holder = _CmsCliHolder()
    var run_err_msg: Optional[String] = None
    try:
        _run_cli_sql_body(
            cli,
            effective_db_path,
            is_mem,
            plan,
            segs,
            holder,
        )
    except err:
        run_err_msg = String(err)

    var teardown_err = holder^.release_all(
        verify_grants=(not Bool(run_err_msg))
    )
    var leaked = check_mer_zero_leaks[CMS_EXTENSIONS](segs)
    _ = segs^
    _ = sealed^

    if case .some(ref msg) = run_err_msg:
        raise Error(msg.copy())
    if case .some(ref td_msg) = teardown_err:
        raise Error(td_msg.copy())
    if leaked != 0:
        raise Error(
            "CMS CLI teardown detected regional memory leak ("
            + String(leaked)
            + " active bytes)"
        )


# ---------------------------------------------------------------------------
# 4. Readiness Callback & Main Entrypoint
# ---------------------------------------------------------------------------


def _on_cms_ready(addr: BoundAddress):
    print(
        "MER_CMS_READY http="
        + addr.address_string()
        + " segments="
        + String(ext_active_segment_count(CMS_CFG.ExtensionsMask))
        + " extensions=3",
        flush=True,
    )


def main() raises:
    verify_cms_compile_time_config()
    var cli = _parse_cli_args()
    if cli.args.command == MerCliCommand.help:
        _print_cli_help()
        return

    var is_mem = (
        cli.args.db_path == ":memory:" or cli.args.db_path.byte_length() == 0
    )
    var effective_db_path = (
        String(":memory:") if is_mem else cli.args.db_path.copy()
    )

    if cli.args.command != MerCliCommand.serve:
        _run_cli_with_budget(cli, effective_db_path, is_mem)
        return

    var sql_opts = _build_cms_sql_options(
        effective_db_path, is_mem, create_if_missing=True
    )
    var app = make_asgi_app(CmsAppCfg())
    var limits = _build_cms_limits(cli.memory_mb, effective_db_path)
    (
        make_server[
            MaxHeaders=CMS_MAX_HEADERS,
            OnReady=_on_cms_ready,
            OnStartupEffect=cms_startup_seed_effect,
        ](cli.args.host, cli.args.port, app^, limits^)
        .with_native_turso_memory_acknowledged(True)
        .with_sql_options(sql_opts^)
        .with_identity_config(
            _build_cms_identity_config(cli.args.host, cli.args.port)
        )
        .with_identity_auth_modes(
            cookie_auth=True, bearer_auth=False, edge_authz=False
        )
        .with_web_security_config(_build_cms_web_security_config())
        .serve_forever()
    )
    print(
        "MER_CMS_SHUTDOWN_OK active_bytes=0 segments="
        + String(ext_active_segment_count(CMS_CFG.ExtensionsMask)),
        flush=True,
    )
