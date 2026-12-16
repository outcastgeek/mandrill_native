"""CLI argument parser and runtime configuration for Full-Stack Cafe."""

from std.sys import argv
from ..budget import DEFAULT_MEMORY_MB

# RFC 9293 / IANA 16-bit TCP port bounds (0 requests an OS-assigned ephemeral port).
comptime _TCP_PORT_MIN: Int = 0
comptime _TCP_PORT_MAX: Int = 65535


struct CafeCliConfig(Copyable, Movable):
    """Parsed command-line options for the Full-Stack Cafe server."""

    var host: String
    var port: Int
    var metrics_port: Int
    var memory_mb: Int
    var db_path: String
    var static_dir: String
    var otel_console: Bool

    def __init__(
        out self,
        var host: String,
        port: Int,
        metrics_port: Int,
        memory_mb: Int,
        var db_path: String,
        var static_dir: String,
        otel_console: Bool = True,
    ):
        self.host = host^
        self.port = port
        self.metrics_port = metrics_port
        self.memory_mb = memory_mb
        self.db_path = db_path^
        self.static_dir = static_dir^
        self.otel_console = otel_console

    def __init__(out self, *, copy: Self):
        self.host = copy.host.copy()
        self.port = copy.port
        self.metrics_port = copy.metrics_port
        self.memory_mb = copy.memory_mb
        self.db_path = copy.db_path.copy()
        self.static_dir = copy.static_dir.copy()
        self.otel_console = copy.otel_console


def _parse_flag_int(flag: String, raw: String) raises -> Int:
    try:
        return Int(raw)
    except err:
        raise Error(
            "Invalid integer for " + flag + " (" + raw + "): " + String(err)
        )


def parse_cafe_cli() raises -> CafeCliConfig:
    """Parse and strictly validate CLI flags (`--host`, `--port`, `--metrics-port`, `--memory-mb`, `--db-path`, `--static-dir`).
    """
    var host = String("127.0.0.1")
    var port = 8080
    var metrics_port = 9091
    var memory_mb = DEFAULT_MEMORY_MB
    var db_path = String(":memory:")
    var static_dir = String("")
    var otel_console = True

    var args = argv()
    var idx = 1
    while idx < len(args):
        var a = String(args[idx])
        if a == "--host" and idx + 1 < len(args):
            host = String(args[idx + 1])
            if len(host.as_bytes()) == 0:
                raise Error("--host must be non-empty")
            idx += 2
        elif a == "--port" and idx + 1 < len(args):
            port = _parse_flag_int(a, String(args[idx + 1]))
            if port < _TCP_PORT_MIN or port > _TCP_PORT_MAX:
                raise Error("--port must be in 0..=65535")
            idx += 2
        elif a == "--metrics-port" and idx + 1 < len(args):
            metrics_port = _parse_flag_int(a, String(args[idx + 1]))
            if metrics_port < _TCP_PORT_MIN or metrics_port > _TCP_PORT_MAX:
                raise Error("--metrics-port must be in 0..=65535")
            idx += 2
        elif a == "--memory-mb" and idx + 1 < len(args):
            memory_mb = _parse_flag_int(a, String(args[idx + 1]))
            if memory_mb <= 0:
                raise Error("--memory-mb must be strictly positive")
            idx += 2
        elif a == "--db-path" and idx + 1 < len(args):
            db_path = String(args[idx + 1])
            if len(db_path.as_bytes()) == 0:
                raise Error("--db-path must be non-empty")
            idx += 2
        elif a == "--static-dir" and idx + 1 < len(args):
            static_dir = String(args[idx + 1])
            idx += 2
        elif a == "--otel-console":
            otel_console = True
            idx += 1
        elif a == "--no-otel-console":
            otel_console = False
            idx += 1
        else:
            raise Error("Unknown or incomplete CLI flag: " + a)

    return CafeCliConfig(
        host^,
        port,
        metrics_port,
        memory_mb,
        db_path^,
        static_dir^,
        otel_console,
    )
