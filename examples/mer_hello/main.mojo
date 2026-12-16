"""Minimal Pyramid Hello World on `@mpkgs/mer` (`examples/mer_hello/`)."""

from std.sys import argv
from mer import (
    BoundAddress,
    Configurator,
    GET,
    MB,
    MerError,
    Method,
    Request,
    Response,
    make_server,
    param,
)

comptime APP_ROUTES_CFG = (
    Configurator()
    .add_route["home", "/", GET]()
    .add_route["hello", "/hello/{name}", Method.GET]()
)

comptime HELLO_ROUTES = APP_ROUTES_CFG.routes()


def home(mut req: Request) raises MerError[NoneType] -> Response:
    comptime assert HELLO_ROUTES.path["home"]() == StaticString(
        "/"
    ), "home route must resolve to / at comptime"
    var greet_path = HELLO_ROUTES.route_path["hello"](
        req, param["name"]("world")
    )
    return Response("Hello from @mpkgs/mer!").set_header(
        String("X-Greet-Link"), greet_path
    )


def hello(req: Request) -> String:
    return (
        String("Hello, ")
        + req.matchdict_or("name", String("world"))
        + String("!")
    )


comptime APP_CFG = (
    APP_ROUTES_CFG.add_view[home, route="home"]()
    .add_view[hello, route="hello", renderer="string"]()
    .commit()
)


@fieldwise_init
struct _Cli(Copyable, Movable):
    var host: String
    var port: Int


def _parse_cli() raises -> _Cli:
    var host = String("127.0.0.1")
    var port = 8080
    var args = argv()
    var i = 1
    while i < len(args):
        var flag = String(args[i])
        if flag == "--host":
            if i + 1 >= len(args):
                raise Error("--host requires a value")
            host = String(args[i + 1])
            if host.byte_length() == 0:
                raise Error("--host must be non-empty")
            i += 2
        elif flag == "--port":
            if i + 1 >= len(args):
                raise Error("--port requires a value")
            var parsed = Int(String(args[i + 1]))
            if parsed < 0 or parsed > 65535:
                raise Error("--port must be in 0..=65535")
            port = parsed
            i += 2
        else:
            raise Error("Unknown CLI flag: " + flag)
    return _Cli(host^, port)


def _on_ready(addr: BoundAddress):
    print(
        "MER_HELLO_READY http="
        + addr.address_string()
        + " segments="
        + String(APP_CFG.introspector().active_segment_count())
        + " extensions=0",
        flush=True,
    )


def main() raises:
    var cli = _parse_cli()
    var app = APP_CFG.make_asgi_app()
    var limits = APP_CFG.limits[
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    make_server[OnReady=_on_ready](
        cli.host, cli.port, app^, limits^
    ).serve_forever()
    print(
        "MER_HELLO_SHUTDOWN_OK active_bytes=0 segments="
        + String(APP_CFG.introspector().active_segment_count()),
        flush=True,
    )
