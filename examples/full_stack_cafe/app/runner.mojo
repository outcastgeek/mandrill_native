"""Top-level Full-Stack Cafe runner supporting Pyramid/Alembic CLI subcommands and `MerServer.serve_forever()`."""

from std.collections import Array
from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    PreparedMemory,
    RegionAllocator,
    SealedPlan,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiTokioRuntime
from effect_otel import (
    OTEL_ORDER_SLOTS,
    OTEL_SIGNAL_LOGS,
    OTEL_SIGNAL_METRICS,
    OTEL_SIGNAL_NONE,
    OTEL_SIGNAL_TRACES,
)
from effect_sql import (
    HasSqlClient,
    HasSqlMemory,
    HasSqlTokioRuntime,
    SharedTokioRuntime,
    SqlClient,
    SqlConnectOptions,
    run_sql_effect_exit,
)
from effect_server_identity import (
    CAP_ALL,
    HasIdentity,
    HasIdentityMemory,
    IdentityHandle,
    POL_ALL,
)
from mer import (
    BoundAddress,
    MerCliCommand,
    MerError,
    MerResolvedPlan,
    MerSegments,
    MerTeardownReport,
    carve_mer_segments,
    check_mer_zero_leaks,
    make_asgi_app,
    make_server,
    mer_ensure_migrated_for_serve,
    mer_on_memory_error,
    run_mer_sql_migrate_down,
    run_mer_sql_migrate_recover_decision,
    run_mer_sql_migrate_status,
    run_mer_sql_migrate_verify,
    run_mer_sql_migrations,
)
from mer.includes import (
    prepare_mer_identity_sql,
    prepare_mer_sql_with_shared_tokio,
    verify_mer_identity_zero_active_grants,
)
from ..budget import (
    CAFE_MAX_RESPONSE_HEADERS,
    CAFE_MER_EXTENSIONS,
    MB,
    build_cafe_server_limits,
    verify_cafe_default_limits,
)
from ..database import (
    build_cafe_migration_steps,
    build_cafe_verification_queries,
    seed_cafe_menu_only_effect,
    verify_cafe_sql_comptime,
)
from ..env import (
    CafeEnv,
    build_cafe_availability,
    build_cafe_dashboard_policy,
    build_cafe_identity_config,
    build_cafe_locale_catalog_inputs,
    build_cafe_output_cache_policy,
    build_cafe_rate_limit_policy,
    init_cafe_state,
    seed_cafe_identity_in_env,
)
from ..wiring import (
    CafeAppCfg,
    CafeError,
    build_cafe_web_security_config,
    cafe_fast_sync,
    cafe_shutdown_effect,
    cafe_startup_effect,
    verify_cafe_mer_config,
)
from .cli import CafeCliConfig, parse_cafe_cli, print_cafe_cli_help


comptime _CAFE_JOURNAL_NAME: StaticString = "_sqlx_migrations"


# ---------------------------------------------------------------------------
# 1. OTel & Server Readiness / Teardown Formatters
# ---------------------------------------------------------------------------


def _signal_name(sig: UInt8) -> StaticString:
    if sig == OTEL_SIGNAL_LOGS:
        return "Logs"
    if sig == OTEL_SIGNAL_TRACES:
        return "Traces"
    if sig == OTEL_SIGNAL_METRICS:
        return "Metrics"
    return "None"


def _format_signal_order(order: Array[UInt8, OTEL_ORDER_SLOTS]) -> String:
    var out = String("")
    for i in range(OTEL_ORDER_SLOTS):
        if order[i] == OTEL_SIGNAL_NONE:
            break
        if len(out.as_bytes()) > 0:
            out += "->"
        out += String(_signal_name(order[i]))
    return out^


def _on_cafe_ready(addr: BoundAddress, mut env: CafeEnv):
    """Record bound HTTP/metrics ports, publish memory gauge, and emit readiness banner."""
    var actual_metrics_port = env.prom_host().port()
    ref st = env.app_state().stats
    st.set_bound_ports(Int(addr.port()), actual_metrics_port)
    try:
        env.prom_host().set_gauge(
            StringSpan("cafe_memory_budget_mb"),
            StringSpan("Configured root MemoryPlan size in MiB"),
            Float64(st.memory_mb),
        )
    except web_err:
        _ = web_err^
    var addr_str = addr.address_string()
    var otel_mode: StaticString = "console" if st.otel_console else "export"
    print(
        "FULL_STACK_CAFE_READY http="
        + addr_str
        + " metrics=127.0.0.1:"
        + String(actual_metrics_port)
        + " memory_mb="
        + String(st.memory_mb)
        + " segments=11 otel="
        + String(otel_mode),
        flush=True,
    )
    print(
        "Open in browser: http://"
        + addr_str
        + "/ -> /en-US  (Menu: /en-US/menu | French: /fr-CA/menu | Sign In:"
        " /en-US/login | Pickup: /en-US/pickup | Dashboard: /en-US/dashboard |"
        " Admin Roles: /en-US/admin/roles | Admin Accounts:"
        " /en-US/admin/accounts)",
        flush=True,
    )


def _on_cafe_teardown(report: MerTeardownReport):
    """Print ordered OTel drain, 11-segment 0-leak audit, and ProgramAllocator telemetry."""
    if case .some(ref drain) = report.otel_report:
        var clean = drain.is_clean()
        var exp_stats = drain.export_stats
        var flush_label = _format_signal_order(drain.lifecycle.flush_order)
        if len(flush_label.as_bytes()) == 0:
            flush_label = String("drained")
        var total_batches = (
            exp_stats.trace_batches_sent
            + exp_stats.log_batches_sent
            + exp_stats.metric_batches_sent
        )
        var total_bytes = (
            exp_stats.trace_bytes_sent
            + exp_stats.log_bytes_sent
            + exp_stats.metric_bytes_sent
        )
        var discarded_records = (
            exp_stats.discarded_trace_records
            + exp_stats.discarded_log_records
            + exp_stats.discarded_metric_records
        )
        print(
            "OTEL_SHUTDOWN_OK order=Logs->Traces->Metrics flush_observed="
            + flush_label
            + " clean="
            + ("true" if clean else "false")
            + " export_batches="
            + String(total_batches)
            + " export_items="
            + String(total_batches)
            + " export_bytes="
            + String(total_bytes)
            + " trace_batches="
            + String(exp_stats.trace_batches_sent)
            + " log_batches="
            + String(exp_stats.log_batches_sent)
            + " metric_batches="
            + String(exp_stats.metric_batches_sent)
            + " discarded_records="
            + String(discarded_records),
            flush=True,
        )

    for i in range(len(report.segment_leaks)):
        ref entry = report.segment_leaks[i]
        print(
            "SEGMENT_LEAK_CHECK name="
            + String(entry.name)
            + " active_slots="
            + String(entry.active_slots)
            + " active_bytes="
            + String(entry.active_bytes)
            + " refusals="
            + String(entry.refusals),
            flush=True,
        )

    print(
        "FULL_STACK_CAFE_SHUTDOWN_OK active_bytes="
        + String(report.leaked_bytes)
        + " segments="
        + String(report.active_segments),
        flush=True,
    )
    print(
        "PROGRAM_ALLOCATOR_USAGE allocation_calls="
        + String(report.allocation_calls)
        + " refused_calls="
        + String(report.refused_calls)
        + " deallocation_calls="
        + String(report.deallocation_calls)
        + " live_payload_bytes="
        + String(report.live_payload_bytes)
        + " high_water_payload_bytes="
        + String(report.high_water_payload_bytes)
        + " bootstrap_reserved_bytes="
        + String(report.bootstrap_reserved_bytes)
        + " process_reserved_bytes="
        + String(report.process_reserved_bytes)
        + " native_aws_lc_allocation_calls="
        + String(report.native_aws_lc_allocation_calls)
        + " aws_lc_status="
        + String(report.aws_lc_status),
        flush=True,
    )


# ---------------------------------------------------------------------------
# 2. Shared Turso MVCC Connection Options & Regional CLI Runtime Holder
# ---------------------------------------------------------------------------


def _build_cafe_sql_options(
    effective_db_path: String,
    is_mem: Bool,
    create_if_missing: Bool,
) -> SqlConnectOptions:
    """Build native Turso MVCC `SqlConnectOptions` with optimistic concurrent writer support."""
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


struct _CafeCliSeedEnv(
    HasIdentity,
    HasIdentityMemory,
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


def _seed_identity_after_menu(
    var cap: NoneType, var ignored: NoneType, mut env: _CafeCliSeedEnv
) -> Effect[NoneType, MerError[CafeError], _CafeCliSeedEnv]:
    _ = cap
    _ = ignored
    return seed_cafe_identity_in_env[CafeError, _CafeCliSeedEnv](env)


struct _CafeCliHolder(Movable):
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
                        "Identity CLI teardown detected active grants: "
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
    res: _CafeCliHolder,
    plan: MerResolvedPlan,
    cli: CafeCliConfig,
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
        build_cafe_identity_config(cli.host, cli.port),
    )


def _run_cli_sql_body(
    cli: CafeCliConfig,
    effective_db_path: String,
    is_mem: Bool,
    is_serve_preflight: Bool,
    plan: MerResolvedPlan,
    segs: MerSegments[CAFE_MER_EXTENSIONS],
    mut res: _CafeCliHolder,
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
    var create_if_missing: Bool
    if not is_serve_preflight:
        if cli.command == MerCliCommand.migrate_verify:
            target_is_mem = True
            target_path = String(":memory:")
            create_if_missing = True
        elif cli.command == MerCliCommand.migrate_up:
            create_if_missing = True
        else:
            create_if_missing = target_is_mem
    else:
        create_if_missing = cli.auto_migrate

    var sql_opts = _build_cafe_sql_options(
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

    if not is_serve_preflight and cli.command == MerCliCommand.seed:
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

    if is_serve_preflight:
        try:
            var applied = mer_ensure_migrated_for_serve(
                sc,
                st,
                sa,
                cm,
                _CAFE_JOURNAL_NAME,
                build_cafe_migration_steps(),
                auto_migrate=cli.auto_migrate,
            )
            if applied > UInt64(0):
                print(
                    "CAFE_AUTO_MIGRATE_OK applied="
                    + String(applied)
                    + " db="
                    + effective_db_path,
                    flush=True,
                )
        except err:
            raise Error(
                "Database '"
                + effective_db_path
                + "' is not ready for 'serve' (pending migrations or dirty"
                " journal). Run 'migrate up --db-path "
                + effective_db_path
                + "' (or 'migrate recover') first, or pass '--auto-migrate': "
                + String(err)
            )
        return

    if cli.command == MerCliCommand.migrate_up:
        var applied = run_mer_sql_migrations(
            sc, st, sa, cm, _CAFE_JOURNAL_NAME, build_cafe_migration_steps()
        )
        print(
            "CAFE_MIGRATE_UP_OK applied="
            + String(applied)
            + " db="
            + effective_db_path,
            flush=True,
        )
        return

    if cli.command == MerCliCommand.migrate_down:
        var versions, rolled_back = run_mer_sql_migrate_down(
            sc,
            st,
            sa,
            cm,
            _CAFE_JOURNAL_NAME,
            build_cafe_migration_steps(),
            cli.steps,
        )
        print(
            "CAFE_MIGRATE_DOWN_OK rolled_back="
            + String(rolled_back)
            + " versions=["
            + _format_version_list(versions)
            + "] db="
            + effective_db_path,
            flush=True,
        )
        return

    if cli.command == MerCliCommand.migrate_status:
        var status = run_mer_sql_migrate_status(
            sc, st, sa, cm, _CAFE_JOURNAL_NAME, build_cafe_migration_steps()
        )
        if status.dirty.present:
            print(
                "CAFE_MIGRATE_STATUS dirty=true version="
                + String(status.dirty.version)
                + " name="
                + String(status.dirty.name())
                + " db="
                + effective_db_path,
                flush=True,
            )
        else:
            print(
                "CAFE_MIGRATE_STATUS dirty=false pending="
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

    if cli.command == MerCliCommand.migrate_recover:
        run_mer_sql_migrate_recover_decision(
            sc,
            st,
            sa,
            cm,
            _CAFE_JOURNAL_NAME,
            build_cafe_migration_steps(),
            cli.recovery_decision,
        )
        print(
            "CAFE_MIGRATE_RECOVER_OK decision="
            + String(cli.recovery_decision)
            + " db="
            + effective_db_path,
            flush=True,
        )
        return

    if cli.command == MerCliCommand.migrate_verify:
        var steps = build_cafe_migration_steps()
        var queries = build_cafe_verification_queries()
        var report = run_mer_sql_migrate_verify(
            sc,
            st,
            sa,
            cm,
            String(_CAFE_JOURNAL_NAME),
            steps^,
            queries^,
            verify_reversibility=True,
        )
        print(
            "CAFE_MIGRATE_VERIFY_OK migrations_applied="
            + String(report.migrations_applied)
            + " queries_verified="
            + String(report.queries_verified)
            + " reversibility_verified="
            + ("true" if report.reversibility_verified else "false"),
            flush=True,
        )
        return

    if cli.command == MerCliCommand.seed:
        guard case .some(ref dm) = res.driver_mem else:
            raise Error("Internal error: DriverMemory missing")
        guard case .some(ref ia) = res.id_alloc else:
            raise Error("Internal error: IdentityAllocator missing")
        guard case .some(ref ih) = res.id_handle else:
            raise Error("Internal error: IdentityHandle missing")

        var seed_env = _CafeCliSeedEnv(
            dm.try_clone(),
            sa.try_clone(),
            ia.try_clone(),
            st.try_clone(),
            sc.try_clone(),
            ih.try_clone(),
        )
        var mer_c = EffectConstruction[MerError[CafeError], _CafeCliSeedEnv](
            dm.try_clone(), mer_on_memory_error[CafeError]
        )
        var seed_eff = seed_cafe_menu_only_effect[CafeError, _CafeCliSeedEnv](
            seed_env
        ).flat_map_once_with_storage[
            NoneType, NoneType, _seed_identity_after_menu
        ](
            mer_c, NoneType()
        )
        var exit = run_sql_effect_exit(seed_eff^, seed_env^)
        _ = mer_c^
        if not exit.is_success():
            try:
                _ = exit^.take()
            except reason:
                if reason.is_expected():
                    var mer_err: MerError[CafeError]
                    try:
                        mer_err = reason^.take_expected()
                    except unexpected:
                        _ = unexpected^
                        raise Error(
                            "Cafe seed failed with unexpected exit reason"
                        )
                    raise Error(String("Cafe seed failed: ") + String(mer_err))
                _ = reason^
                raise Error("Cafe seed failed with non-expected exit reason")
        else:
            _ = exit^
        print("CAFE_SEED_OK db=" + effective_db_path, flush=True)


def _run_cafe_cli_with_budget(
    cli: CafeCliConfig,
    effective_db_path: String,
    is_mem: Bool,
    is_serve_preflight: Bool,
) raises:
    """Execute one CLI migration/seed/preflight action inside consumer-budgeted regions with 0-leak verification."""
    var limits = build_cafe_server_limits[CafeAppCfg(), CafeError](
        cli.memory_mb * MB,
        effective_db_path,
        cli.metrics_port,
        cli.otel_console,
    )
    var plan = limits.resolve_plan()
    var segs: MerSegments[CAFE_MER_EXTENSIONS]
    var sealed: SealedPlan
    segs, sealed = carve_mer_segments[CAFE_MER_EXTENSIONS](plan.segment_plan)

    var holder = _CafeCliHolder()
    var run_err_msg: Optional[String] = None
    try:
        _run_cli_sql_body(
            cli,
            effective_db_path,
            is_mem,
            is_serve_preflight,
            plan,
            segs,
            holder,
        )
    except err:
        run_err_msg = String(err)

    var teardown_err = holder^.release_all(
        verify_grants=(not Bool(run_err_msg))
    )
    var leaked = check_mer_zero_leaks[CAFE_MER_EXTENSIONS](segs)
    _ = segs^
    _ = sealed^

    if case .some(ref msg) = run_err_msg:
        raise Error(msg.copy())
    if case .some(ref td_msg) = teardown_err:
        raise Error(td_msg.copy())
    if leaked != 0:
        raise Error(
            "Cafe CLI teardown detected regional memory leak ("
            + String(leaked)
            + " active bytes)"
        )


# ---------------------------------------------------------------------------
# 3. Main Executable Entrypoint (`run_cafe_app`)
# ---------------------------------------------------------------------------


def run_cafe_app() raises:
    """Verify compile-time proofs, dispatch Pyramid/Alembic CLI subcommands, or serve until OS signal."""
    verify_cafe_sql_comptime()
    verify_cafe_mer_config()
    verify_cafe_default_limits[CafeAppCfg(), CafeError]()

    var cli = parse_cafe_cli()
    if cli.command == MerCliCommand.help:
        print_cafe_cli_help()
        return

    if cli.memory_mb <= 0 or cli.memory_mb > Int.max // MB:
        raise Error(
            "--memory-mb must be a strictly positive MiB budget within Int"
            " range"
        )

    var is_mem = cli.db_path == ":memory:" or len(cli.db_path.as_bytes()) == 0
    var effective_db_path = (
        String(":memory:") if is_mem else cli.db_path.copy()
    )

    if cli.command != MerCliCommand.serve:
        _run_cafe_cli_with_budget(
            cli, effective_db_path, is_mem, is_serve_preflight=False
        )
        return

    # Pyramid/Alembic startup safety for file-backed Turso databases:
    # reject pending migrations or dirty journal unless `--auto-migrate` is passed.
    if not is_mem:
        _run_cafe_cli_with_budget(
            cli, effective_db_path, is_mem=False, is_serve_preflight=True
        )

    var sql_opts = _build_cafe_sql_options(
        effective_db_path, is_mem, create_if_missing=True
    )

    var app = make_asgi_app[CafeError](CafeAppCfg())
    var limits = build_cafe_server_limits[CafeAppCfg(), CafeError](
        cli.memory_mb * MB,
        effective_db_path,
        cli.metrics_port,
        cli.otel_console,
    )
    var cultures, cat_limits, contracts, raw_messages = (
        build_cafe_locale_catalog_inputs()
    )
    (
        make_server[
            MaxHeaders=CAFE_MAX_RESPONSE_HEADERS,
            OnReadyWithEnv=_on_cafe_ready,
            InitAppState=init_cafe_state[CafeError],
            OnStartupEffect=cafe_startup_effect,
            OnShutdownEffect=cafe_shutdown_effect,
            OnTeardownReport=_on_cafe_teardown,
        ](cli.host, cli.port, app^, limits^)
        .with_fast_sync[cafe_fast_sync]()
        .with_otel_hook(String("cafe.http"), emit_completion_logs=True)
        .with_otel_teardown(flush_before_close=True, fail_if_active_spans=True)
        .with_native_turso_memory_acknowledged(True)
        .with_sql_options(sql_opts^)
        .with_identity_config(build_cafe_identity_config(cli.host, cli.port))
        .with_identity_auth_modes(
            cookie_auth=True, bearer_auth=True, edge_authz=False
        )
        .with_web_security_config(
            build_cafe_web_security_config(cli.static_dir, cli.host, cli.port)
        )
        .with_output_cache(
            build_cafe_output_cache_policy(),
            retained_versions=8,
            write_waiters=4,
        )
        .with_locale_catalog(
            cultures^,
            cat_limits,
            contracts^,
            raw_messages^,
            retained_versions=4,
            reload_waiters=4,
        )
        .with_availability(build_cafe_availability())
        .with_rate_limit(
            max_buckets=64,
            policy=build_cafe_rate_limit_policy(),
            namespace=String("cafe"),
        )
        .with_dashboard_policy(
            build_cafe_dashboard_policy(), sample_interval_ms=1000
        )
        .serve_forever()
    )
