"""Entrypoint for the Full-Stack Cafe Reference Application (all 9 Mojo Effect packages via `@mpkgs/mer`).

Usage:
  full_stack_cafe [serve] [--host 127.0.0.1] [--port 8080] [--metrics-port 9091]
                          [--memory-mb 512] [--db-path :memory:] [--static-dir ""]
                          [--auto-migrate] [--otel-console | --no-otel-console]
  full_stack_cafe migrate up [--db-path ./cafe.db]
  full_stack_cafe migrate down [--steps 1] [--db-path ./cafe.db]
  full_stack_cafe migrate status [--db-path ./cafe.db]
  full_stack_cafe migrate recover [--mark-applied | --mark-rolled-back | --abort] [--db-path ./cafe.db]
  full_stack_cafe migrate verify
  full_stack_cafe seed [--db-path ./cafe.db]
"""

from full_stack_cafe.app import run_cafe_app


def main() raises:
    run_cafe_app()
