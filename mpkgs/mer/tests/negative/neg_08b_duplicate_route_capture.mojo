"""Negative proof #8b: Duplicate route capture name (`/{id}/{id}`) MUST fail to compile."""

from mer.config import MerConfig


def main():
    var cfg = (
        MerConfig().add_route["dup_capture", "/orgs/{id}/items/{id}"]().commit()
    )
    _ = cfg
