"""Negative proof #11: `route_url['order_detail']` omitting required `{id}` capture MUST fail to compile."""

from mer.config import EmptyPath, MerConfig


def main():
    comptime CFG = (
        MerConfig().add_route["order_detail", "/orders/{id}"]().commit()
    )
    CFG.assert_route_url["order_detail", EmptyPath]()
