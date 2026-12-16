"""SQL-persisted Hybrid Traversal + ACL + MultiView + Vite `@ui-sdk/web` + DSD Suspense CMS
on `@mpkgs/mer` (`examples/mer_traversal_cms/`).
"""

from std.sys import argv
from effect_sql import SqlCapacities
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
    MB,
    ServerLimits,
    SqlLimits,
    WebSecurityLimits,
    make_asgi_app,
    make_server,
)
from mer.config import ext_active_segment_count
from cms import (
    CMS_CFG,
    CmsAppCfg,
    cms_startup_seed_effect,
    verify_cms_compile_time_config,
)

comptime CMS_DEFAULT_HOST: StaticString = StaticString("127.0.0.1")
comptime CMS_DEFAULT_PORT: Int = 8081
comptime CMS_DEFAULT_DB_PATH: StaticString = StaticString(":memory:")
comptime CMS_DEFAULT_MEMORY_MB: Int = 160
comptime CMS_MIN_MEMORY_MB: Int = 32
comptime CMS_MAX_BODY_BYTES: Int = 131072
comptime CMS_MAX_HEADER_BYTES: Int = 4096
comptime CMS_MAX_CSP_HEADER_BYTES: Int = 2048
comptime CMS_MAX_RENDER_BYTES: Int = 65536
comptime CMS_MAX_PROBLEM_BYTES: Int = 4096


@fieldwise_init
struct CmsCliConfig(Copyable, Movable):
    var host: String
    var port: Int
    var db_path: String
    var memory_mb: Int


def _parse_cli_args() raises -> CmsCliConfig:
    var host = String(CMS_DEFAULT_HOST)
    var port = CMS_DEFAULT_PORT
    var db_path = String(CMS_DEFAULT_DB_PATH)
    var memory_mb = CMS_DEFAULT_MEMORY_MB
    var args = argv()
    var i = 1
    while i < len(args):
        var flag = String(args[i])
        if flag == "--host" and i + 1 < len(args):
            host = String(args[i + 1])
            if host.byte_length() == 0:
                raise Error("--host must be non-empty")
            i += 2
        elif flag == "--port" and i + 1 < len(args):
            port = Int(String(args[i + 1]))
            if port < 0 or port > 65535:
                raise Error("--port must be in 0..=65535")
            i += 2
        elif flag == "--db-path" and i + 1 < len(args):
            db_path = String(args[i + 1])
            if db_path.byte_length() == 0:
                raise Error("--db-path must be non-empty")
            i += 2
        elif flag == "--memory-mb" and i + 1 < len(args):
            memory_mb = Int(String(args[i + 1]))
            if memory_mb < CMS_MIN_MEMORY_MB:
                raise Error("--memory-mb must be >= 32")
            i += 2
        else:
            raise Error("Unknown or incomplete CLI flag: " + flag)
    return CmsCliConfig(host^, port, db_path^, memory_mb)


def _build_cms_sql_capacities() -> SqlCapacities:
    return SqlCapacities(
        max_connections=UInt32(4),
        sessions=UInt32(8),
        frames_per_session=UInt32(4),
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
        result_outputs=UInt32(8),
        rows_per_output=UInt32(64),
        cleanup_buffers=UInt32(8),
        cleanup_retained_entries=UInt32(8),
        panic_slots=UInt32(4),
        panic_bytes_per_message=UInt32(512),
        recipe_frames=UInt32(32),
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


def _on_cms_ready(addr: BoundAddress):
    print(
        "MER_CMS_READY http="
        + addr.address_string()
        + " segments="
        + String(ext_active_segment_count(CMS_CFG.ExtensionsMask))
        + " extensions=2",
        flush=True,
    )


def main() raises:
    verify_cms_compile_time_config()
    var cli = _parse_cli_args()
    var app = make_asgi_app(CmsAppCfg())
    var limits = ServerLimits[
        CmsAppCfg, memory=0, server_pct=50, app_pct=20, sql_pct=20, web_pct=10
    ](
        max_concurrency=16,
        max_response_headers=24,
        drain_timeout_ms=3000,
        memory_bytes=cli.memory_mb * MB,
        max_request_body_bytes=CMS_MAX_BODY_BYTES,
        max_response_header_bytes=CMS_MAX_HEADER_BYTES,
        max_render_bytes=CMS_MAX_RENDER_BYTES,
        max_problem_bytes=CMS_MAX_PROBLEM_BYTES,
        extra_driver_slots_per_request=48,
        sql=SqlLimits.advanced(
            db_path=cli.db_path, capacities=_build_cms_sql_capacities()
        ),
        web=WebSecurityLimits(max_csp_header_bytes=CMS_MAX_CSP_HEADER_BYTES),
    )
    (
        make_server[
            MaxHeaders=32,
            OnReady=_on_cms_ready,
            OnStartupEffect=cms_startup_seed_effect,
        ](cli.host, cli.port, app^, limits^)
        .with_native_turso_memory_acknowledged(True)
        .with_web_security_config(_build_cms_web_security_config())
        .serve_forever()
    )
    print(
        "MER_CMS_SHUTDOWN_OK active_bytes=0 segments="
        + String(ext_active_segment_count(CMS_CFG.ExtensionsMask)),
        flush=True,
    )
