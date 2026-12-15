"""Negative proof #14: `add_view(permission='admin')` with no `SecurityPolicy` configured MUST fail to compile."""

from mer.config import MerConfig


struct AdminView:
    pass


def main():
    var cfg = (
        MerConfig()
        .add_route["admin", "/admin"]()
        .add_view[
            AdminView, route="admin", renderer="html", permission="admin"
        ]()
        .commit()
    )
    _ = cfg
