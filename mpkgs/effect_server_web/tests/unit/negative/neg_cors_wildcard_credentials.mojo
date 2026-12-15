"""Compile-fail negative test: CORS wildcard origin (`*`) combined with `AllowCredentials == True`."""

from effect_server_web import StaticCorsPolicy


def main():
    _ = StaticCorsPolicy[True, True, 600]()
