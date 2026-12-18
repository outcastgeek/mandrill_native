"""Pyramid/Alembic-style CLI subcommand and flag parser for Full-Stack Cafe."""

from std.sys import argv
from effect_sql import RecoveryDecision
from mer import MerCliCommand
from ..budget import DEFAULT_MEMORY_MB

# RFC 9293 / IANA 16-bit TCP port bounds (0 requests an OS-assigned ephemeral port).
comptime _TCP_PORT_MIN: Int = 0
comptime _TCP_PORT_MAX: Int = 65535


struct CafeCliConfig(Copyable, Movable):
    """Parsed subcommand and runtime flags for the Full-Stack Cafe executable."""

    var command: MerCliCommand
    var host: String
    var port: Int
    var metrics_port: Int
    var memory_mb: Int
    var db_path: String
    var static_dir: String
    var otel_console: Bool
    var auto_migrate: Bool
    var steps: Int
    var recovery_decision: RecoveryDecision

    def __init__(
        out self,
        command: MerCliCommand,
        var host: String,
        port: Int,
        metrics_port: Int,
        memory_mb: Int,
        var db_path: String,
        var static_dir: String,
        otel_console: Bool = True,
        auto_migrate: Bool = False,
        steps: Int = 1,
        recovery_decision: RecoveryDecision = RecoveryDecision.abort,
    ):
        self.command = command
        self.host = host^
        self.port = port
        self.metrics_port = metrics_port
        self.memory_mb = memory_mb
        self.db_path = db_path^
        self.static_dir = static_dir^
        self.otel_console = otel_console
        self.auto_migrate = auto_migrate
        self.steps = steps
        self.recovery_decision = recovery_decision

    def __init__(out self, *, copy: Self):
        self.command = copy.command
        self.host = copy.host.copy()
        self.port = copy.port
        self.metrics_port = copy.metrics_port
        self.memory_mb = copy.memory_mb
        self.db_path = copy.db_path.copy()
        self.static_dir = copy.static_dir.copy()
        self.otel_console = copy.otel_console
        self.auto_migrate = copy.auto_migrate
        self.steps = copy.steps
        self.recovery_decision = copy.recovery_decision


def print_cafe_cli_help():
    """Print supported Pyramid/Alembic subcommands and flags for Full-Stack Cafe."""
    print(
        "Usage:\n"
        "  full_stack_cafe [serve] [FLAGS]\n"
        "  full_stack_cafe migrate up [--db-path PATH] [--memory-mb MB]\n"
        "  full_stack_cafe migrate down [--steps N] [--db-path PATH] [--memory-mb MB]\n"
        "  full_stack_cafe migrate status [--db-path PATH] [--memory-mb MB]\n"
        "  full_stack_cafe migrate recover [--mark-applied | --mark-rolled-back | --abort] [--db-path PATH]\n"
        "  full_stack_cafe migrate verify [--memory-mb MB]\n"
        "  full_stack_cafe seed [--db-path PATH] [--memory-mb MB]\n"
        "\n"
        "Flags:\n"
        "  --host HOST              HTTP listen host (default: 127.0.0.1)\n"
        "  --port PORT              HTTP listen port 0..=65535 (default: 8080)\n"
        "  --metrics-port PORT      Loopback Prometheus port 0..=65535 (default: 9091)\n"
        "  --memory-mb MB           Root regional MemoryPlan budget in MiB (default: 512)\n"
        "  --db-path PATH           Turso database path or :memory: (default: :memory:)\n"
        "  --static-dir DIR         Optional static directory override\n"
        "  --auto-migrate           Allow 'serve' to apply pending migrations on file-backed DBs\n"
        "  --steps N                Number of reversible migrations for 'migrate down' (default: 1)\n"
        "  --mark-applied           Recovery decision: mark dirty migration step applied\n"
        "  --mark-rolled-back       Recovery decision: mark dirty migration step rolled back\n"
        "  --abort                  Recovery decision: abort without modifying journal (default)\n"
        "  --otel-console           Enable console OTel exporter (default)\n"
        "  --no-otel-console        Disable console OTel exporter\n"
        "  -h, --help               Show this help message",
        flush=True,
    )


def _parse_flag_int(flag: String, raw: String) raises -> Int:
    try:
        return Int(raw)
    except err:
        raise Error(
            "Invalid integer for " + flag + " (" + raw + "): " + String(err)
        )


def parse_cafe_cli() raises -> CafeCliConfig:
    """Parse and strictly validate Pyramid/Alembic subcommands and runtime flags."""
    var command = MerCliCommand.serve
    var host = String("127.0.0.1")
    var port = 8080
    var metrics_port = 9091
    var memory_mb = DEFAULT_MEMORY_MB
    var db_path = String(":memory:")
    var static_dir = String("")
    var otel_console = True
    var auto_migrate = False
    var steps = 1
    var recovery_decision = RecoveryDecision.abort

    var args = argv()
    var n = len(args)
    var idx = 1

    if idx < n:
        var first = String(args[idx])
        if first == "help" or first == "--help" or first == "-h":
            return CafeCliConfig(
                MerCliCommand.help,
                host^,
                port,
                metrics_port,
                memory_mb,
                db_path^,
                static_dir^,
                otel_console,
                auto_migrate,
                steps,
                recovery_decision,
            )
        elif first == "serve":
            command = MerCliCommand.serve
            idx += 1
        elif first == "seed":
            command = MerCliCommand.seed
            idx += 1
        elif first == "migrate":
            idx += 1
            if idx >= n:
                raise Error(
                    "Subcommand 'migrate' requires one of: up | down | status |"
                    " recover | verify"
                )
            var sub = String(args[idx])
            idx += 1
            if sub == "up":
                command = MerCliCommand.migrate_up
            elif sub == "down":
                command = MerCliCommand.migrate_down
            elif sub == "status":
                command = MerCliCommand.migrate_status
            elif sub == "recover":
                command = MerCliCommand.migrate_recover
            elif sub == "verify":
                command = MerCliCommand.migrate_verify
            else:
                raise Error(
                    "Unknown 'migrate' subcommand '"
                    + sub
                    + "' (expected: up | down | status | recover | verify)"
                )

    while idx < n:
        var a = String(args[idx])
        if a == "--help" or a == "-h":
            return CafeCliConfig(
                MerCliCommand.help,
                host^,
                port,
                metrics_port,
                memory_mb,
                db_path^,
                static_dir^,
                otel_console,
                auto_migrate,
                steps,
                recovery_decision,
            )
        elif a == "--host" and idx + 1 < n:
            host = String(args[idx + 1])
            if len(host.as_bytes()) == 0:
                raise Error("--host must be non-empty")
            idx += 2
        elif a == "--port" and idx + 1 < n:
            port = _parse_flag_int(a, String(args[idx + 1]))
            if port < _TCP_PORT_MIN or port > _TCP_PORT_MAX:
                raise Error("--port must be in 0..=65535")
            idx += 2
        elif a == "--metrics-port" and idx + 1 < n:
            metrics_port = _parse_flag_int(a, String(args[idx + 1]))
            if metrics_port < _TCP_PORT_MIN or metrics_port > _TCP_PORT_MAX:
                raise Error("--metrics-port must be in 0..=65535")
            idx += 2
        elif a == "--memory-mb" and idx + 1 < n:
            memory_mb = _parse_flag_int(a, String(args[idx + 1]))
            if memory_mb <= 0:
                raise Error("--memory-mb must be strictly positive")
            idx += 2
        elif a == "--db-path" and idx + 1 < n:
            db_path = String(args[idx + 1])
            if len(db_path.as_bytes()) == 0:
                raise Error("--db-path must be non-empty")
            idx += 2
        elif a == "--static-dir" and idx + 1 < n:
            static_dir = String(args[idx + 1])
            idx += 2
        elif a == "--steps" and idx + 1 < n:
            steps = _parse_flag_int(a, String(args[idx + 1]))
            if steps < 0:
                raise Error("--steps must be non-negative")
            idx += 2
        elif a == "--auto-migrate":
            auto_migrate = True
            idx += 1
        elif a == "--mark-applied":
            recovery_decision = RecoveryDecision.step_applied
            idx += 1
        elif a == "--mark-rolled-back":
            recovery_decision = RecoveryDecision.step_not_applied
            idx += 1
        elif a == "--abort":
            recovery_decision = RecoveryDecision.abort
            idx += 1
        elif a == "--otel-console":
            otel_console = True
            idx += 1
        elif a == "--no-otel-console":
            otel_console = False
            idx += 1
        else:
            raise Error("Unknown or incomplete CLI flag: " + a)

    return CafeCliConfig(
        command,
        host^,
        port,
        metrics_port,
        memory_mb,
        db_path^,
        static_dir^,
        otel_console,
        auto_migrate,
        steps,
        recovery_decision,
    )
