"""Negative proof #10: `route_url['missing']` referencing an unregistered route MUST fail to compile."""

from mer.config import EmptyPath, MerConfig


def main():
    comptime CFG = (MerConfig().add_route["home", "/"]().commit())
    CFG.assert_route_url["missing", EmptyPath]()
