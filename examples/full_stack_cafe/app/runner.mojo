"""Top-level Full-Stack Cafe runner powered directly by `@mpkgs/mer` `make_server(...).serve_forever()`."""

from std.collections import Array
from std.collections.string import StringSpan
from effect_otel import (
    OTEL_ORDER_SLOTS,
    OTEL_SIGNAL_LOGS,
    OTEL_SIGNAL_METRICS,
    OTEL_SIGNAL_NONE,
    OTEL_SIGNAL_TRACES,
)
from effect_sql import SqlConnectOptions
from mer import BoundAddress, MerTeardownReport, make_asgi_app, make_server
from ..budget import (
    CAFE_MAX_RESPONSE_HEADERS,
    MB,
    build_cafe_server_limits,
    verify_cafe_default_limits,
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
)
from ..wiring import (
    CafeAppCfg,
    CafeError,
    build_cafe_identity_hook,
    build_cafe_web_security_config,
    cafe_fast_sync,
    cafe_shutdown_effect,
    cafe_startup_effect,
    verify_cafe_mer_config,
)
from .cli import parse_cafe_cli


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
    """Record bound HTTP/metrics ports, publish memory gauge, and emit readiness banner.
    """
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
        " /en-US/login | Pickup: /en-US/pickup | Dashboard: /en-US/dashboard)",
        flush=True,
    )


def _on_cafe_teardown(report: MerTeardownReport):
    """Print ordered OTel drain, 11-segment 0-leak audit, and ProgramAllocator telemetry.
    """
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


def run_cafe_app() raises:
    """Verify compile-time proofs, build `MerServer` over all 11+1 segments, and serve until OS signal.
    """
    verify_cafe_mer_config()
    verify_cafe_default_limits[CafeAppCfg(), CafeError]()

    var cli = parse_cafe_cli()
    if cli.memory_mb <= 0 or cli.memory_mb > Int.max // MB:
        raise Error(
            "--memory-mb must be a strictly positive MiB budget within Int"
            " range"
        )

    var is_mem = cli.db_path == ":memory:" or len(cli.db_path.as_bytes()) == 0
    var effective_db_path = String(":memory:") if is_mem else cli.db_path.copy()
    var sql_opts = SqlConnectOptions(
        url_or_path=effective_db_path.copy(),
        statement_cache_capacity=UInt32(64),
        busy_timeout_ms=UInt32(5000),
        foreign_keys=True,
        create_if_missing=True,
        read_only=False,
        experimental_fts=False,
        acknowledge_native_turso_memory=True,
        in_memory=is_mem,
        sync_remote_url=String(""),
        sync_auth_token=String(""),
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
        .with_identity_hook(build_cafe_identity_hook())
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
