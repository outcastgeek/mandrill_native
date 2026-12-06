"""Consolidated test suite: tests/http (1/1)."""

from body import main as _run_body
from construction import main as _run_construction
from effects import main as _run_effects
from headers import main as _run_headers
from request import main as _run_request
from response import main as _run_response
from transport import main as _run_transport


def main() raises:
    _run_body()
    _run_construction()
    _run_effects()
    _run_headers()
    _run_request()
    _run_response()
    _run_transport()
