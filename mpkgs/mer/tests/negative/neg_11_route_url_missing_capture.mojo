# expected-error: ReverseUrlError: route_url omits one or more required route capture parameters
"""Negative proof #11: `route_url['order_detail']` omitting required `{id}` capture MUST fail to compile."""

from mer import Configurator, EmptyPath


def main():
    comptime CFG = (
        Configurator().add_route["order_detail", "/orders/{id}"]().commit()
    )
    CFG.assert_route_url["order_detail", EmptyPath]()
