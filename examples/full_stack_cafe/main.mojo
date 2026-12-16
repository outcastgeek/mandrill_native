"""Entrypoint for the Full-Stack Cafe Reference Application (all 9 Mojo Effect packages via `@mpkgs/mer`).

Usage:
  full_stack_cafe [--host 127.0.0.1] [--port 8080] [--metrics-port 9091]
                  [--memory-mb 512] [--db-path :memory:] [--static-dir ""]
"""

from full_stack_cafe.app import run_cafe_app


def main() raises:
    run_cafe_app()
