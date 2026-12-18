# expected-error: ReverseUrlError: route supplied a capture parameter not declared by the route
"""Negative proof #43: `ROUTES.path["order_detail"](param["id"]("1"), param["bogus"]("2"))` supplying an undeclared capture MUST fail `assert_valid_route_params` at compile time."""

from mer import Configurator, GET, param


def main():
    comptime CFG = (
        Configurator().add_route["order_detail", "/orders/{id}", GET]().commit()
    )
    comptime ROUTES = CFG.routes()
    var p = ROUTES.path["order_detail"](param["id"]("1"), param["bogus"]("2"))
    _ = p
