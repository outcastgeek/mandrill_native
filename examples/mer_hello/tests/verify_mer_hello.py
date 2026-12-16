#!/usr/bin/env python3
"""Black-box end-to-end HTTP + 0-leak teardown verifier for `examples/mer_hello`."""

from __future__ import annotations

import argparse
import os
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path


def _pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _http_request(
    url: str,
    method: str = "GET",
    headers: dict[str, str] | None = None,
) -> tuple[int, dict[str, str], bytes]:
    req = urllib.request.Request(url, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            hdrs = {k.lower(): v for k, v in resp.headers.items()}
            return resp.status, hdrs, resp.read()
    except urllib.error.HTTPError as err:
        hdrs = {k.lower(): v for k, v in err.headers.items()}
        body = err.read()
        err.close()
        return err.code, hdrs, body


def _stream_lines(proc: subprocess.Popen[str], lines: list[str], ready_ev: threading.Event) -> None:
    assert proc.stdout is not None
    for raw in proc.stdout:
        line = raw.rstrip("\r\n")
        lines.append(line)
        if "MER_HELLO_READY" in line:
            ready_ev.set()


def verify_mer_hello(binary: Path) -> None:
    if not binary.is_file():
        raise FileNotFoundError(f"mer_hello binary not found: {binary}")

    port = _pick_free_port()
    base_url = f"http://127.0.0.1:{port}"
    output_lines: list[str] = []
    ready_event = threading.Event()

    proc = subprocess.Popen(
        [str(binary), "--host", "127.0.0.1", "--port", str(port)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
        env={**os.environ},
    )
    reader = threading.Thread(
        target=_stream_lines, args=(proc, output_lines, ready_event), daemon=True
    )
    reader.start()

    try:
        if not ready_event.wait(timeout=15.0):
            raise RuntimeError(
                "Timed out waiting for MER_HELLO_READY. Output:\n"
                + "\n".join(output_lines)
            )
        if proc.poll() is not None:
            raise RuntimeError(
                f"mer_hello exited prematurely with code {proc.returncode}. Output:\n"
                + "\n".join(output_lines)
            )

        # 1. GET / -> 200 text/plain
        status, headers, body = _http_request(f"{base_url}/")
        assert status == 200, f"GET / expected 200, got {status}: {body!r}"
        assert "text/plain" in headers.get("content-type", ""), headers
        assert body.decode("utf-8") == "Hello from @mpkgs/mer!", body

        # 2. GET /hello/World -> 200 text/plain
        status, headers, body = _http_request(f"{base_url}/hello/World")
        assert status == 200, f"GET /hello/World expected 200, got {status}: {body!r}"
        assert "text/plain" in headers.get("content-type", ""), headers
        assert body.decode("utf-8") == "Hello, World!", body

        # 3. Percent-decoded capture: GET /hello/Mojo%201.3
        status, headers, body = _http_request(f"{base_url}/hello/Mojo%201.3")
        assert status == 200, f"GET /hello/Mojo%201.3 expected 200, got {status}: {body!r}"
        assert body.decode("utf-8") == "Hello, Mojo 1.3!", body

        # 4. Unknown route -> 404 via built-in excview_tween
        status, headers, body = _http_request(f"{base_url}/missing")
        assert status == 404, f"GET /missing expected 404, got {status}: {body!r}"

        # 5. Wrong HTTP method on matched route -> native Axum 405 + Allow
        status, headers, body = _http_request(f"{base_url}/", method="POST")
        assert status == 405, f"POST / expected 405, got {status}: {body!r}"
        allow_hdr = headers.get("allow", "")
        assert "GET" in allow_hdr, f"Expected GET in Allow header, got {allow_hdr!r}"

        # 6. Graceful SIGTERM shutdown + strict 0-leak proof
        proc.send_signal(signal.SIGTERM)
        exit_code = proc.wait(timeout=10.0)
        reader.join(timeout=5.0)

        joined = "\n".join(output_lines)
        assert exit_code == 0, f"Expected exit code 0, got {exit_code}. Output:\n{joined}"
        assert "MER_HELLO_READY" in joined, f"Missing MER_HELLO_READY:\n{joined}"
        assert "segments=5" in joined, f"Expected 5 core segments:\n{joined}"
        assert "MER_HELLO_SHUTDOWN_OK active_bytes=0" in joined, (
            f"Missing 0-leak shutdown confirmation:\n{joined}"
        )
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5.0)
            time.sleep(0.05)


def main() -> int:
    parser = argparse.ArgumentParser(description="E2E black-box verifier for mer_hello")
    parser.add_argument(
        "--binary",
        type=Path,
        default=Path(__file__).resolve().parent.parent / "zig-out" / "bin" / "mer_hello",
        help="Path to compiled mer_hello executable",
    )
    args = parser.parse_args()
    verify_mer_hello(args.binary)
    print("verify_mer_hello: ALL E2E CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
