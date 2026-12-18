# expected-error: ReverseUrlError: route omits one or more required route capture parameters
"""Negative proof #42: `ROUTES.path["order_detail"]()` omitting required `param["id"](...)` MUST fail `assert_valid_route_params` at compile time."""

from mer import Configurator, GET


def main():
    comptime CFG = (
        Configurator().add_route["order_detail", "/orders/{id}", GET]().commit()
    )
    comptime ROUTES = CFG.routes()
    var p = ROUTES.path["order_detail"]()
    _ = p
