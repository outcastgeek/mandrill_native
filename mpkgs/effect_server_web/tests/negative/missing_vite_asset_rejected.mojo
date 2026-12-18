"""Compile-fail negative test #78: missing Vite manifest asset rejected at comptime via `--interpreter-libs`."""

from effect_server_web import EmbeddedViteAssets


def main():
    _ = EmbeddedViteAssets["tests/fixtures/vite_static"].asset_url[
        "assets/nonexistent.css"
    ]()
