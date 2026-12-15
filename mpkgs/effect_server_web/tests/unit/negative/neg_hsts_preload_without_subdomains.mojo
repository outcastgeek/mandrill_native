"""Compile-fail negative test: HSTS `Preload == True` without `IncludeSubdomains == True`."""

from effect_server_web import StaticHstsPolicy


def main():
    _ = StaticHstsPolicy[31536000, False, True]()
