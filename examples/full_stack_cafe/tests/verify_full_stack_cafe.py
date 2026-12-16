#!/usr/bin/env python3
"""End-to-end black-box wire verification for the Full-Stack Cafe Reference Application.

Launches the compiled `full_stack_cafe` binary on ephemeral loopback ports and verifies
all 8 integration gates over real TCP sockets (HTTP/1.1, HTTP/2 h2c, zstd, CORS, CSP
nonce, HSTS, multi-Set-Cookie auth, CSRF, SQL, progressive streaming SSR, Datastar SSE,
RFC 6455 WebSocket, loopback Prometheus /metrics, and SIGTERM 11-segment 0-leak teardown).
"""

from __future__ import annotations

import base64
import hashlib
import http.client
import json
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path
from typing import Dict, List, Optional, Tuple


CAFE_ORIGIN = "https://cafe.local"
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def decompress_zstd(data: bytes) -> bytes:
    assert data[:4] == ZSTD_MAGIC, (
        f"Expected zstd magic bytes {ZSTD_MAGIC!r}, got {data[:8]!r}"
    )
    # 1. Python 3.14+ stdlib compression.zstd
    try:
        from compression import zstd as py_zstd  # type: ignore

        return py_zstd.decompress(data)
    except Exception:
        pass
    # 2. Third-party zstandard package
    try:
        import zstandard  # type: ignore

        return zstandard.ZstdDecompressor().decompress(data)
    except Exception:
        pass
    # 3. CLI `zstd -d`
    zstd_bin = shutil.which("zstd")
    if zstd_bin:
        proc = subprocess.run(
            [zstd_bin, "-d", "--stdout"],
            input=data,
            capture_output=True,
            check=True,
        )
        return proc.stdout
    raise RuntimeError(
        "Response has valid zstd magic bytes, but no zstd decompressor "
        "(compression.zstd / zstandard / zstd CLI) is available to inspect HTML body."
    )


def http_request(
    host: str,
    port: int,
    method: str,
    path: str,
    headers: Optional[Dict[str, str]] = None,
    body: Optional[bytes] = None,
    timeout: float = 10.0,
) -> Tuple[int, List[Tuple[str, str]], bytes]:
    conn = http.client.HTTPConnection(host, port, timeout=timeout)
    try:
        req_headers = dict(headers or {})
        conn.request(method, path, body=body, headers=req_headers)
        resp = conn.getresponse()
        raw_headers = list(resp.getheaders())
        payload = resp.read()
        return resp.status, raw_headers, payload
    finally:
        conn.close()


def header_values(headers: List[Tuple[str, str]], name: str) -> List[str]:
    target = name.lower()
    return [v for k, v in headers if k.lower() == target]


def header_first(headers: List[Tuple[str, str]], name: str) -> Optional[str]:
    vals = header_values(headers, name)
    return vals[0] if vals else None


def extract_csp_nonce(csp_header: str) -> str:
    m = re.search(r"'nonce-([^']+)'", csp_header)
    assert m is not None, f"Missing 'nonce-...' token in CSP header: {csp_header!r}"
    return m.group(1)


def extract_script_nonce(html_text: str) -> str:
    m = re.search(r'<script[^>]*\snonce="([^"]+)"', html_text)
    assert m is not None, (
        f'Missing <script nonce="..."> in HTML body: {html_text[:400]!r}'
    )
    return m.group(1)


def extract_vite_css_href(html_text: str) -> str:
    m = re.search(
        r'<link[^>]*rel="stylesheet"[^>]*href="(/static/css/styles\.[^"]+\.css)"',
        html_text,
    )
    assert m is not None, (
        f'Missing Vite-hashed stylesheet <link rel="stylesheet" href="/static/css/styles.<hash>.css"> '
        f"in HTML: {html_text[:500]!r}"
    )
    return m.group(1)


def extract_vite_script_src(html_text: str, entry_name: str) -> str:
    m = re.search(
        rf'<script[^>]*src="(/static/js/{re.escape(entry_name)}\.[^"]+\.js)"[^>]*>',
        html_text,
    )
    assert m is not None, (
        f'Missing Vite-hashed script <script src="/static/js/{entry_name}.<hash>.js"> '
        f"in HTML: {html_text[:600]!r}"
    )
    return m.group(1)


def assert_strict_csp_nonces(
    headers: List[Tuple[str, str]],
    html_text: str,
    label: str,
    expected_js_entry: Optional[str] = None,
) -> str:
    csp = header_first(headers, "content-security-policy") or ""
    csp_nonce = extract_csp_nonce(csp)
    script_nonce = extract_script_nonce(html_text)
    assert csp_nonce == script_nonce, (
        f"{label}: CSP nonce {csp_nonce!r} != <script nonce={script_nonce!r}>"
    )
    assert "style-src" in csp and "connect-src" in csp and "img-src" in csp, (
        f"{label}: expected style-src, img-src, and connect-src in CSP header: {csp!r}"
    )
    _ = extract_vite_css_href(html_text)
    if expected_js_entry is not None:
        _ = extract_vite_script_src(html_text, expected_js_entry)
    return csp_nonce


def cookie_pair(set_cookie_value: str) -> str:
    return set_cookie_value.split(";", 1)[0].strip()


# ---------------------------------------------------------------------------
# Check 1: Raw RFC 7540 HTTP/2 Prior-Knowledge (`h2c`) Client
# ---------------------------------------------------------------------------


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"Socket closed after {len(buf)}/{n} bytes")
        buf.extend(chunk)
    return bytes(buf)


def _h2_encode_int_str(raw: bytes) -> bytes:
    assert len(raw) < 127
    return bytes([len(raw)]) + raw


def check_http2_h2c(host: str, port: int) -> None:
    authority = f"{host}:{port}".encode("ascii")
    path = b"/health"
    # HPACK block:
    #   0x82 = :method: GET (indexed 2)
    #   0x86 = :scheme: http (indexed 6)
    #   0x04 + len + "/health" = :path (literal without indexing, index 4)
    #   0x01 + len + authority = :authority (literal without indexing, index 1)
    hpack = (
        bytes([0x82, 0x86, 0x04])
        + _h2_encode_int_str(path)
        + bytes([0x01])
        + _h2_encode_int_str(authority)
    )
    client_preface = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
    client_settings = struct.pack("!I", 0)[1:] + bytes([0x04, 0x00]) + struct.pack("!I", 0)
    headers_frame = (
        struct.pack("!I", len(hpack))[1:]
        + bytes([0x01, 0x05])  # HEADERS | END_STREAM | END_HEADERS
        + struct.pack("!I", 1)  # Stream ID 1
        + hpack
    )

    with socket.create_connection((host, port), timeout=10.0) as sock:
        sock.settimeout(10.0)
        sock.sendall(client_preface + client_settings + headers_frame)

        got_headers = False
        got_status_200 = False
        body_chunks = bytearray()
        stream_ended = False

        while not stream_ended:
            fhdr = _recv_exact(sock, 9)
            length = (fhdr[0] << 16) | (fhdr[1] << 8) | fhdr[2]
            ftype = fhdr[3]
            flags = fhdr[4]
            stream_id = struct.unpack("!I", fhdr[5:9])[0] & 0x7FFFFFFF
            payload = _recv_exact(sock, length) if length > 0 else b""

            if ftype == 0x04:  # SETTINGS
                if not (flags & 0x01):  # Not ACK -> send SETTINGS ACK
                    ack = (
                        struct.pack("!I", 0)[1:]
                        + bytes([0x04, 0x01])
                        + struct.pack("!I", 0)
                    )
                    sock.sendall(ack)
            elif ftype == 0x06:  # PING
                if not (flags & 0x01):
                    pong = (
                        struct.pack("!I", len(payload))[1:]
                        + bytes([0x06, 0x01])
                        + struct.pack("!I", 0)
                        + payload
                    )
                    sock.sendall(pong)
            elif ftype == 0x01 and stream_id == 1:  # HEADERS
                got_headers = True
                # In HPACK static table, index 8 (0x88) is `:status: 200`.
                if (len(payload) > 0 and payload[0] == 0x88) or b"200" in payload:
                    got_status_200 = True
                if flags & 0x01:
                    stream_ended = True
            elif ftype == 0x00 and stream_id == 1:  # DATA
                body_chunks.extend(payload)
                if flags & 0x01:
                    stream_ended = True
            elif ftype == 0x03 and stream_id == 1:  # RST_STREAM
                raise AssertionError(f"HTTP/2 RST_STREAM received: {payload!r}")

        # Clean GOAWAY (NO_ERROR = 0)
        goaway_payload = struct.pack("!II", 0, 0)
        goaway = (
            struct.pack("!I", len(goaway_payload))[1:]
            + bytes([0x07, 0x00])
            + struct.pack("!I", 0)
            + goaway_payload
        )
        try:
            sock.sendall(goaway)
        except OSError:
            pass

    assert got_headers and got_status_200, "HTTP/2 h2c response did not return :status 200"
    parsed = json.loads(body_chunks.decode("utf-8"))
    assert parsed.get("status") == "ok" and parsed.get("accepting_traffic") is True, (
        f"Unexpected h2c /health body: {parsed!r}"
    )


# ---------------------------------------------------------------------------
# Check 6: Raw RFC 6455 WebSocket Client (`/ws/orders`)
# ---------------------------------------------------------------------------


def _ws_send_frame(sock: socket.socket, opcode: int, payload: bytes) -> None:
    mask_key = os.urandom(4)
    header = bytearray([0x80 | (opcode & 0x0F)])
    n = len(payload)
    if n < 126:
        header.append(0x80 | n)
    elif n < 65536:
        header.append(0x80 | 126)
        header.extend(struct.pack("!H", n))
    else:
        header.append(0x80 | 127)
        header.extend(struct.pack("!Q", n))
    masked = bytes(b ^ mask_key[i % 4] for i, b in enumerate(payload))
    sock.sendall(bytes(header) + mask_key + masked)


def _ws_recv_frame(sock: socket.socket) -> Tuple[int, bytes]:
    b0, b1 = _recv_exact(sock, 2)
    opcode = b0 & 0x0F
    is_masked = (b1 & 0x80) != 0
    length = b1 & 0x7F
    if length == 126:
        length = struct.unpack("!H", _recv_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", _recv_exact(sock, 8))[0]
    mask_key = _recv_exact(sock, 4) if is_masked else b""
    data = _recv_exact(sock, length) if length > 0 else b""
    if is_masked:
        data = bytes(b ^ mask_key[i % 4] for i, b in enumerate(data))
    return opcode, data


def check_websocket_orders(host: str, port: int) -> None:
    ws_key = base64.b64encode(os.urandom(16)).decode("ascii")
    expected_accept = base64.b64encode(
        hashlib.sha1(
            (ws_key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")
        ).digest()
    ).decode("ascii")
    req = (
        f"GET /ws/orders HTTP/1.1\r\n"
        f"Host: {host}:{port}\r\n"
        f"Upgrade: websocket\r\n"
        f"Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {ws_key}\r\n"
        f"Sec-WebSocket-Version: 13\r\n"
        f"\r\n"
    ).encode("ascii")

    with socket.create_connection((host, port), timeout=10.0) as sock:
        sock.settimeout(10.0)
        sock.sendall(req)
        raw = bytearray()
        while b"\r\n\r\n" not in raw:
            chunk = sock.recv(4096)
            if not chunk:
                raise EOFError("WebSocket handshake closed prematurely")
            raw.extend(chunk)
        head, leftover = raw.split(b"\r\n\r\n", 1)
        lines = head.decode("iso-8859-1").split("\r\n")
        assert lines[0].startswith("HTTP/1.1 101"), f"Bad WS handshake status: {lines[0]!r}"
        ws_headers: Dict[str, str] = {}
        for line in lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                ws_headers[k.strip().lower()] = v.strip()
        assert ws_headers.get("sec-websocket-accept") == expected_accept, (
            f"Bad Sec-WebSocket-Accept: {ws_headers!r}"
        )
        assert ws_headers.get("x-cafe-ws") == "orders", f"Missing x-cafe-ws header: {ws_headers!r}"
        assert not leftover, f"Unexpected leftover handshake bytes: {leftover!r}"

        _ws_send_frame(sock, 0x1, b"ping-order-42")
        opcode, payload = _ws_recv_frame(sock)
        assert opcode == 0x1, f"Expected WS text frame (0x1), got opcode {opcode}"
        msg = json.loads(payload.decode("utf-8"))
        assert msg.get("type") == "order_status", f"Unexpected WS JSON: {msg!r}"
        assert msg.get("echo") == "ping-order-42", f"Unexpected WS echo: {msg!r}"
        assert msg.get("orders_collected", 0) >= 1, f"Expected orders_collected >= 1: {msg!r}"
        assert msg.get("ws_messages", 0) >= 1, f"Expected ws_messages >= 1: {msg!r}"

        # Clean RFC 6455 close frame (1000 Normal Closure)
        _ws_send_frame(sock, 0x8, struct.pack("!H", 1000))
        try:
            _ws_recv_frame(sock)
        except (EOFError, OSError):
            pass


# ---------------------------------------------------------------------------
# Main Verification Runner
# ---------------------------------------------------------------------------


def main() -> int:
    repo_root = Path(__file__).resolve().parents[3]
    default_bin = repo_root / "examples" / "full_stack_cafe" / "zig-out" / "bin" / "full_stack_cafe"
    if len(sys.argv) >= 3 and sys.argv[1] == "--binary":
        bin_path = Path(sys.argv[2])
    elif len(sys.argv) >= 2 and not sys.argv[1].startswith("-"):
        bin_path = Path(sys.argv[1])
    else:
        bin_path = default_bin
    assert bin_path.exists(), f"Binary not found: {bin_path}"

    http_port = find_free_port()
    metrics_port = find_free_port()

    cmd = [
        str(bin_path),
        "--host",
        "127.0.0.1",
        "--port",
        str(http_port),
        "--metrics-port",
        str(metrics_port),
        "--memory-mb",
        "512",
        "--db-path",
        ":memory:",
    ]
    print(f"[LAUNCH] {' '.join(cmd)}", flush=True)
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )
    captured_lines: List[str] = []

    try:
        # Wait deterministically for readiness banner
        ready_line = ""
        deadline = time.monotonic() + 20.0
        assert proc.stdout is not None
        while time.monotonic() < deadline:
            line = proc.stdout.readline()
            if not line:
                rc = proc.poll()
                raise RuntimeError(
                    f"Server exited early (rc={rc}) before readiness banner.\n"
                    f"Output:\n{''.join(captured_lines)}"
                )
            captured_lines.append(line)
            if line.startswith("FULL_STACK_CAFE_READY "):
                ready_line = line.strip()
                break
        assert ready_line, "Timed out waiting for FULL_STACK_CAFE_READY banner"
        print(f"[READY] {ready_line}", flush=True)

        m_http = re.search(r"http=127\.0\.0\.1:(\d+)", ready_line)
        m_met = re.search(r"metrics=127\.0\.0\.1:(\d+)", ready_line)
        assert m_http and m_met, f"Malformed readiness banner: {ready_line!r}"
        assert "otel=console" in ready_line or "otel=export" in ready_line, (
            f"Missing otel= mode in readiness banner: {ready_line!r}"
        )
        actual_http_port = int(m_http.group(1))
        actual_metrics_port = int(m_met.group(1))
        host = "127.0.0.1"
        local_origin = f"http://{host}:{actual_http_port}"

        # -------------------------------------------------------------------
        # CHECK 1: HTTP/1.1 & HTTP/2 (`h2c` prior-knowledge)
        # -------------------------------------------------------------------
        st1, hdr1, body1 = http_request(host, actual_http_port, "GET", "/health")
        assert st1 == 200, f"HTTP/1.1 GET /health failed: {st1} {body1!r}"
        check_http2_h2c(host, actual_http_port)
        print("[PASS 1/8] HTTP/1.1 and HTTP/2 (h2c prior-knowledge) verified", flush=True)

        # -------------------------------------------------------------------
        # CHECK 2: All 6 Availability Probes (`/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez`)
        # -------------------------------------------------------------------
        for probe_path in ("/health", "/healthz", "/ready", "/readyz", "/live", "/livez"):
            st, hdrs, raw = http_request(host, actual_http_port, "GET", probe_path)
            assert st == 200, f"{probe_path} returned {st}: {raw!r}"
            ct = header_first(hdrs, "content-type") or ""
            assert "application/json" in ct, f"{probe_path} content-type={ct!r}"
            data = json.loads(raw.decode("utf-8"))
            assert data.get("status") == "ok", f"{probe_path} payload={data!r}"
            if probe_path in ("/health", "/healthz", "/ready", "/readyz"):
                assert data.get("accepting_traffic") is True, f"{probe_path} payload={data!r}"
                signals = {s.get("name"): s.get("state") for s in data.get("signals", [])}
                assert signals.get("orders-database") == "available", (
                    f"{probe_path} missing available orders-database signal: {data!r}"
                )
        print("[PASS 2/8] All 6 availability probes (/health*, /ready*, /live*) verified", flush=True)

        # -------------------------------------------------------------------
        # CHECK 3: SEO `/{lang}` Pages (`/` -> 302 `/en-US`, `/en-US/login`, `/{lang}/menu`) + Vite Embedded Assets + Localization + OutputCache + zstd + CORS + CSP + HSTS
        # -------------------------------------------------------------------
        st_root, h_root, _ = http_request(
            host, actual_http_port, "GET", "/", headers={"Accept-Language": "fr-CA"}
        )
        assert st_root == 302, f"GET / expected 302 locale redirect, got {st_root}"
        assert header_first(h_root, "location") == "/fr-CA", f"h_root={h_root}"
        assert "accept-language" in (header_first(h_root, "vary") or "").lower(), f"h_root={h_root}"

        st_home, h_home, b_home = http_request(host, actual_http_port, "GET", "/en-US")
        assert st_home == 200, f"GET /en-US failed: {st_home} {b_home!r}"
        html_home = b_home.decode("utf-8")
        assert_strict_csp_nonces(h_home, html_home, "GET /en-US", expected_js_entry="home")
        assert (header_first(h_home, "content-language") or "").lower() == "en-us", f"h_home={h_home}"
        css_href = extract_vite_css_href(html_home)
        home_js_src = extract_vite_script_src(html_home, "home")
        for expected in (
            "Mandrill",
            "/en-US/menu",
            "/en-US/login",
            "/en-US/pickup",
            "/en-US/dashboard",
            "/ws/orders",
            "Espresso",
            'rel="canonical"',
            'hreflang="fr-CA"',
            'hreflang="x-default"',
        ):
            assert expected in html_home, f"GET /en-US missing expected UI token {expected!r}"

        # Verify Vite-hashed CSS served from .rodata (zstd, ETag, immutable, HEAD, 304)
        st_css, h_css, b_css = http_request(
            host, actual_http_port, "GET", css_href, headers={"Accept-Encoding": "zstd"}
        )
        assert st_css == 200, f"GET {css_href} failed: {st_css} {b_css!r}"
        assert "text/css" in (header_first(h_css, "content-type") or "").lower(), f"h_css={h_css}"
        assert (header_first(h_css, "content-encoding") or "").lower() == "zstd", f"h_css={h_css}"
        assert (header_first(h_css, "x-content-type-options") or "").lower() == "nosniff", f"h_css={h_css}"
        css_cc = (header_first(h_css, "cache-control") or "").lower()
        assert "max-age=31536000" in css_cc and "immutable" in css_cc, f"Expected immutable Cache-Control: {h_css}"
        css_etag = header_first(h_css, "etag") or ""
        assert len(css_etag) >= 4, f"Missing ETag on {css_href}: {h_css}"
        css_text = decompress_zstd(b_css).decode("utf-8")
        assert "--espresso" in css_text and ".cafe-nav" in css_text, (
            f"Unexpected embedded CSS body: {css_text[:200]!r}"
        )

        # HEAD on hashed CSS returns 200 with empty body and matching ETag
        st_head, h_head, b_head = http_request(host, actual_http_port, "HEAD", css_href)
        assert st_head == 200 and b_head == b"", f"HEAD {css_href} failed: {st_head} len={len(b_head)}"
        assert header_first(h_head, "etag") == css_etag, f"HEAD ETag mismatch: {h_head}"

        # Conditional If-None-Match returns 304 Not Modified with empty body
        st_304, h_304, b_304 = http_request(
            host, actual_http_port, "GET", css_href, headers={"If-None-Match": css_etag}
        )
        assert st_304 == 304 and b_304 == b"", f"Expected 304 Not Modified, got {st_304} len={len(b_304)}"
        assert header_first(h_304, "etag") == css_etag, f"304 ETag mismatch: {h_304}"

        # Hashed JS served from .rodata with immutable caching & zstd
        st_js, h_js, b_js = http_request(
            host, actual_http_port, "GET", home_js_src, headers={"Accept-Encoding": "zstd"}
        )
        assert st_js == 200, f"GET {home_js_src} failed: {st_js}"
        assert "javascript" in (header_first(h_js, "content-type") or "").lower(), f"h_js={h_js}"
        assert "immutable" in (header_first(h_js, "cache-control") or "").lower(), f"h_js={h_js}"
        js_text = decompress_zstd(b_js).decode("utf-8")
        assert "__cafeHomeReady" in js_text, f"Unexpected embedded home.js body: {js_text[:200]!r}"

        # Logical Vite manifest source URL (`/static/assets/styles/cafe.css`) resolves with max-age=3600
        st_log, h_log, b_log = http_request(
            host, actual_http_port, "GET", "/static/assets/styles/cafe.css"
        )
        assert st_log == 200, f"Logical Vite asset URL failed: {st_log}"
        log_cc = (header_first(h_log, "cache-control") or "").lower()
        assert "max-age=3600" in log_cc and "immutable" not in log_cc, f"h_log={h_log}"
        assert b_log.decode("utf-8") == css_text, "Logical Vite asset body differed from hashed output"

        # Path traversal, directory listing, missing asset -> 404; POST -> 405
        for bad_static in ("/static/../main.mojo", "/static/", "/static/does-not-exist.js"):
            st_bad, _, _ = http_request(host, actual_http_port, "GET", bad_static)
            assert st_bad == 404, f"Expected 404 for {bad_static}, got {st_bad}"
        st_405, h_405, _ = http_request(
            host, actual_http_port, "POST", "/static/assets/styles/cafe.css"
        )
        assert st_405 == 405, f"Expected 405 for POST /static/..., got {st_405}"
        assert "GET" in (header_first(h_405, "allow") or ""), f"405 missing Allow header: {h_405}"

        st_login_pg, h_login_pg, b_login_pg = http_request(host, actual_http_port, "GET", "/en-US/login")
        assert st_login_pg == 200, f"GET /en-US/login failed: {st_login_pg} {b_login_pg!r}"
        html_login_pg = b_login_pg.decode("utf-8")
        assert_strict_csp_nonces(h_login_pg, html_login_pg, "GET /en-US/login", expected_js_entry="auth")
        for expected in ("login-form", "register-form", "cafe_operator"):
            assert expected in html_login_pg, f"GET /en-US/login missing expected UI token {expected!r}"

        # Unknown locale segment MUST return 404 cleanly
        st_bad_loc, _, _ = http_request(host, actual_http_port, "GET", "/xx-ZZ/menu")
        assert st_bad_loc == 404, f"Expected 404 for unknown locale /xx-ZZ/menu, got {st_bad_loc}"

        menu_hdrs = {
            "Accept-Language": "en-US",
            "Accept-Encoding": "zstd",
            "Origin": CAFE_ORIGIN,
            "X-Forwarded-Proto": "https",
        }
        st_m1, h_m1, b_m1 = http_request(host, actual_http_port, "GET", "/fr-CA/menu", headers=menu_hdrs)
        assert st_m1 == 200, f"GET /fr-CA/menu (1st) failed: {st_m1} {b_m1!r}"
        assert (header_first(h_m1, "content-language") or "").lower() == "fr-ca", f"h_m1={h_m1}"
        assert "accept-language" in (header_first(h_m1, "vary") or "").lower(), f"h_m1={h_m1}"
        assert (header_first(h_m1, "content-encoding") or "").lower() == "zstd", f"h_m1={h_m1}"
        assert header_first(h_m1, "access-control-allow-origin") == CAFE_ORIGIN, f"h_m1={h_m1}"
        assert header_first(h_m1, "strict-transport-security") is not None, f"Missing HSTS: {h_m1}"
        assert (header_first(h_m1, "x-content-type-options") or "").lower() == "nosniff", f"h_m1={h_m1}"
        html_m1 = decompress_zstd(b_m1).decode("utf-8")
        csp1 = header_first(h_m1, "content-security-policy") or ""
        nonce1 = extract_csp_nonce(csp1)
        assert 'nonce="' not in html_m1, (
            f"Cached /fr-CA/menu HTML must NOT bake a per-request CSP nonce: {html_m1[:500]!r}"
        )
        _ = extract_vite_css_href(html_m1)
        assert "Expresso" in html_m1 and "Cortado" in html_m1, (
            f"Expected French menu content in HTML: {html_m1[:400]!r}"
        )
        assert "Roast 2026" in html_m1, (
            f"Expected live ReadThrough badge on /fr-CA/menu: {html_m1[:600]!r}"
        )
        assert header_first(h_m1, "x-cafe-cache") == "miss", f"Expected cache miss on 1st /fr-CA/menu: {h_m1}"

        # 2nd GET /fr-CA/menu hits Tier-1 fast_sync OutputCache with fresh per-request CSP nonce header
        # and ZERO baked-in stale nonce in the cached HTML!
        st_m2, h_m2, b_m2 = http_request(host, actual_http_port, "GET", "/fr-CA/menu", headers=menu_hdrs)
        assert st_m2 == 200, f"GET /fr-CA/menu (2nd) failed: {st_m2}"
        assert header_first(h_m2, "x-cafe-cache") == "hit", f"Expected OutputCache hit on 2nd /fr-CA/menu: {h_m2}"
        assert (header_first(h_m2, "content-language") or "").lower() == "fr-ca", f"h_m2={h_m2}"
        assert "accept-language" in (header_first(h_m2, "vary") or "").lower(), f"h_m2={h_m2}"
        assert (header_first(h_m2, "content-encoding") or "").lower() == "zstd", f"h_m2={h_m2}"
        assert header_first(h_m2, "access-control-allow-origin") == CAFE_ORIGIN, f"h_m2={h_m2}"
        assert header_first(h_m2, "strict-transport-security") is not None, f"h_m2={h_m2}"
        csp2 = header_first(h_m2, "content-security-policy") or ""
        nonce2 = extract_csp_nonce(csp2)
        assert nonce2 != nonce1, f"Expected fresh per-request CSP nonce on cached hit, got {nonce2!r}"
        html_m2 = decompress_zstd(b_m2).decode("utf-8")
        assert html_m2 == html_m1, "Cached /fr-CA/menu body differed from 1st render"
        assert 'nonce="' not in html_m2, "Cached /fr-CA/menu hit must not contain stale nonce attribute"

        # Metropolitan French `/fr/menu` inherits shared `fr` copy while Quebec `/fr-CA/menu` applies regional overrides
        st_fr, h_fr, b_fr = http_request(
            host,
            actual_http_port,
            "GET",
            "/fr/menu",
            headers={"Accept-Language": "en-US"},
        )
        assert st_fr == 200, f"GET /fr/menu failed: {st_fr}"
        html_fr = b_fr.decode("utf-8")
        assert (header_first(h_fr, "content-language") or "").lower() == "fr", f"h_fr={h_fr}"
        assert "Expresso" in html_fr and "Cortado" in html_fr, f"Expected French /fr/menu: {html_fr[:400]!r}"

        # Pure-Mojo StaticLocaleBundle i18n JSON endpoints (`/i18n/en-US.json`, `/i18n/fr-CA.json`, ETag/304, traversal 404)
        st_ien, h_ien, b_ien = http_request(host, actual_http_port, "GET", "/i18n/en-US.json")
        assert st_ien == 200, f"GET /i18n/en-US.json failed: {st_ien} {b_ien!r}"
        assert "application/json" in (header_first(h_ien, "content-type") or "").lower(), f"h_ien={h_ien}"
        assert "max-age=3600" in (header_first(h_ien, "cache-control") or "").lower(), f"h_ien={h_ien}"
        en_dict = json.loads(b_ien.decode("utf-8"))
        assert en_dict.get("menu_title") == "Full-Stack Cafe Menu", f"Unexpected en-US.json: {en_dict!r}"

        st_ifr, h_ifr, b_ifr = http_request(host, actual_http_port, "GET", "/i18n/fr-CA.json")
        assert st_ifr == 200, f"GET /i18n/fr-CA.json failed: {st_ifr} {b_ifr!r}"
        assert "application/json" in (header_first(h_ifr, "content-type") or "").lower(), f"h_ifr={h_ifr}"
        ifr_etag = header_first(h_ifr, "etag") or ""
        assert len(ifr_etag) >= 4, f"Missing ETag on /i18n/fr-CA.json: {h_ifr}"
        frca_dict = json.loads(b_ifr.decode("utf-8"))
        assert "Québec" in frca_dict.get("menu_tagline", ""), f"Unexpected fr-CA.json: {frca_dict!r}"

        st_i304, h_i304, b_i304 = http_request(
            host,
            actual_http_port,
            "GET",
            "/i18n/fr-CA.json",
            headers={"If-None-Match": ifr_etag},
        )
        assert st_i304 == 304 and b_i304 == b"", f"Expected 304 on /i18n/fr-CA.json, got {st_i304}"
        assert header_first(h_i304, "etag") == ifr_etag, f"304 /i18n ETag mismatch: {h_i304}"

        for bad_i18n in ("/i18n/../../secret.json", "/i18n/xx.json", "/i18n/"):
            st_bi, _, _ = http_request(host, actual_http_port, "GET", bad_i18n)
            assert st_bi == 404, f"Expected 404 for {bad_i18n}, got {st_bi}"

        # Plain HTTP GET /en-US/menu (NO X-Forwarded-Proto: https) MUST NOT emit HSTS!
        st_plain, h_plain, b_plain = http_request(
            host,
            actual_http_port,
            "GET",
            "/en-US/menu",
            headers={"Accept-Language": "fr-CA", "Origin": CAFE_ORIGIN},
        )
        assert st_plain == 200, f"Plain GET /en-US/menu failed: {st_plain}"
        assert header_first(h_plain, "strict-transport-security") is None, (
            f"Plain HTTP MUST NOT emit HSTS: {h_plain}"
        )
        assert (header_first(h_plain, "content-language") or "").lower() == "en-us", f"h_plain={h_plain}"
        html_plain = b_plain.decode("utf-8")
        assert 'nonce="' not in html_plain, "Cached plain GET /en-US/menu must not bake per-request nonce"
        assert "Espresso" in html_plain, f"Expected English menu: {html_plain[:300]!r}"
        print(
            "[PASS 3/8] SEO /{lang} pages (/ -> 302, /en-US, /en-US/login, /{lang}/menu), Vite embedded .rodata assets + pure-Mojo i18n JSON "
            "(/i18n/*.json, ETag/304, traversal 404), MatchdictLocaleNegotiator, "
            "Tier-1 OutputCache hit, zstd, CORS, strict CSP nonces, and HTTPS-only HSTS verified",
            flush=True,
        )

        # -------------------------------------------------------------------
        # CHECK 4: Auth + Multi-Set-Cookie + CSRF + Role + SQL + effect_html + Progressive Streaming SSR
        # -------------------------------------------------------------------
        st_unauth, _, _ = http_request(host, actual_http_port, "GET", "/en-US/pickup")
        assert st_unauth == 401, f"Unauthenticated GET /en-US/pickup expected 401, got {st_unauth}"

        # Register fresh customer user (even if caller attempts `"role": "operator"`, MUST lock to `"customer"`!)
        reg_payload = json.dumps(
            {
                "username": "alice_barista",
                "password": "BaristaSecret-2026!",
                "role": "operator",
            }
        ).encode("utf-8")
        st_reg, _, b_reg = http_request(
            host,
            actual_http_port,
            "POST",
            "/identity/register",
            headers={"Content-Type": "application/json", "Origin": local_origin},
            body=reg_payload,
        )
        assert st_reg == 201, f"POST /identity/register failed: {st_reg} {b_reg!r}"
        reg_json = json.loads(b_reg.decode("utf-8"))
        assert reg_json.get("registered") is True, f"reg_json={reg_json!r}"
        assert reg_json.get("role") == "customer", (
            f"Public registration MUST lock role to 'customer', got {reg_json!r}"
        )

        # Wrong password MUST return 401 valid JSON (never plain-text 500)
        st_badpw, h_badpw, b_badpw = http_request(
            host,
            actual_http_port,
            "POST",
            "/identity/login",
            headers={"Content-Type": "application/json", "Origin": local_origin},
            body=json.dumps({"username": "alice_barista", "password": "wrong"}).encode("utf-8"),
        )
        assert st_badpw == 401, f"Expected 401 on wrong password, got {st_badpw} {b_badpw!r}"
        assert "application/json" in (header_first(h_badpw, "content-type") or "").lower()
        assert json.loads(b_badpw.decode("utf-8")).get("error") == "invalid_credentials"

        # Unsupported Content-Type MUST return 415 valid JSON
        st_415, h_415, b_415 = http_request(
            host,
            actual_http_port,
            "POST",
            "/identity/login",
            headers={"Content-Type": "text/plain", "Origin": local_origin},
            body=b"username=alice_barista",
        )
        assert st_415 == 415, f"Expected 415 on text/plain login, got {st_415} {b_415!r}"
        assert json.loads(b_415.decode("utf-8")).get("error") == "unsupported_media_type"

        # Login -> MUST preserve BOTH Session AND Antiforgery Set-Cookie headers!
        login_payload = json.dumps(
            {"username": "alice_barista", "password": "BaristaSecret-2026!"}
        ).encode("utf-8")
        st_login, h_login, b_login = http_request(
            host,
            actual_http_port,
            "POST",
            "/identity/login",
            headers={"Content-Type": "application/json", "Origin": local_origin},
            body=login_payload,
        )
        assert st_login == 200, f"POST /identity/login failed: {st_login} {b_login!r}"
        set_cookies = header_values(h_login, "set-cookie")
        assert len(set_cookies) >= 2, (
            f"Expected >= 2 preserved Set-Cookie headers (session + antiforgery), got {set_cookies!r}"
        )
        assert any(".Identity.BrowserContext=" in sc and "; Path=/;" in sc for sc in set_cookies), (
            f"Antiforgery cookie must be scoped to Path=/ for browser app routes, got {set_cookies!r}"
        )
        login_json = json.loads(b_login.decode("utf-8"))
        csrf_token = login_json.get("csrf_token", "")
        assert len(csrf_token) > 8, f"Missing csrf_token in login response: {login_json!r}"
        cookie_header = "; ".join(cookie_pair(sc) for sc in set_cookies)

        # POST /pickup/collect WITHOUT X-CSRF-Token -> MUST be rejected with 403!
        collect_body = json.dumps(
            {"item": "maple-cold-brew", "note": "extra oat foam"}
        ).encode("utf-8")
        st_nocsrf, _, b_nocsrf = http_request(
            host,
            actual_http_port,
            "POST",
            "/pickup/collect",
            headers={
                "Content-Type": "application/json",
                "Cookie": cookie_header,
                "Origin": local_origin,
            },
            body=collect_body,
        )
        assert st_nocsrf == 403, (
            f"POST /pickup/collect without CSRF expected 403, got {st_nocsrf} {b_nocsrf!r}"
        )

        # POST /pickup/collect WITH Cookie + Origin + X-CSRF-Token -> 200 OK persisted in SQL!
        st_col, _, b_col = http_request(
            host,
            actual_http_port,
            "POST",
            "/pickup/collect",
            headers={
                "Content-Type": "application/json",
                "Cookie": cookie_header,
                "Origin": local_origin,
                "X-CSRF-Token": csrf_token,
            },
            body=collect_body,
        )
        assert st_col == 200, f"POST /pickup/collect failed: {st_col} {b_col!r}"
        col_json = json.loads(b_col.decode("utf-8"))
        assert col_json.get("status") == "collected" and col_json.get("order_id", 0) >= 1, (
            f"Unexpected collect JSON: {col_json!r}"
        )

        # GET /en-US/pickup WITH Cookie -> 200 OK nonced HTML containing persisted SQL order!
        st_pk, h_pk, b_pk = http_request(
            host,
            actual_http_port,
            "GET",
            "/en-US/pickup",
            headers={"Cookie": cookie_header, "Accept-Language": "en-US"},
        )
        assert st_pk == 200, f"GET /en-US/pickup failed: {st_pk} {b_pk!r}"
        html_pk = b_pk.decode("utf-8")
        assert_strict_csp_nonces(h_pk, html_pk, "GET /en-US/pickup", expected_js_entry="pickup")
        assert "maple-cold-brew" in html_pk and "extra oat foam" in html_pk, (
            f"Persisted SQL order missing from GET /en-US/pickup: {html_pk!r}"
        )

        # GET /en-US/pickup/stream WITH Cookie -> 200 OK zero-JS Declarative Shadow DOM Suspense SSR!
        st_ps, h_ps, b_ps = http_request(
            host,
            actual_http_port,
            "GET",
            "/en-US/pickup/stream",
            headers={"Cookie": cookie_header, "Accept-Language": "en-US"},
        )
        assert st_ps == 200, f"GET /en-US/pickup/stream failed: {st_ps} {b_ps!r}"
        assert (header_first(h_ps, "content-language") or "").lower() == "en-us", f"h_ps={h_ps}"
        assert "accept-language" in (header_first(h_ps, "vary") or "").lower(), f"h_ps={h_ps}"
        html_ps = b_ps.decode("utf-8")
        assert_strict_csp_nonces(
            h_ps, html_ps, "GET /en-US/pickup/stream", expected_js_entry="pickup_stream"
        )
        assert 'id="pickup-stream-shell"' in html_ps, f"Missing stream shell: {html_ps!r}"
        assert '<template shadowrootmode="open">' in html_ps, (
            f"Missing Declarative Shadow DOM template in /pickup/stream: {html_ps[:600]!r}"
        )
        assert 'slot="active-orders"' in html_ps and 'id="pickup-stream-orders"' in html_ps, (
            f"Missing active-orders DSD slot: {html_ps!r}"
        )
        assert 'slot="menu-specials"' in html_ps and 'id="pickup-stream-specials"' in html_ps, (
            f"Missing menu-specials DSD slot: {html_ps!r}"
        )
        assert 'slot="barista-queue"' in html_ps and 'id="pickup-stream-barista"' in html_ps, (
            f"Missing barista-queue DSD slot: {html_ps!r}"
        )
        assert "maple-cold-brew" in html_ps, f"Missing SQL order in stream: {html_ps!r}"
        assert 'id="pickup-stream-tail"' in html_ps, f"Missing stream tail: {html_ps!r}"
        assert '<meta property="csp-nonce"' in html_pk and "<ui-tabs" in html_pk, (
            "GET /pickup missing @ui-sdk/web csp-nonce meta or custom elements"
        )
        assert "<ui-dialog" in html_home and "<ui-drawer" in html_home, (
            "GET / missing @ui-sdk/web Drink Customizer dialog or Order Bag drawer"
        )
        assert "<ui-toast-region data-agent-hidden" in html_home, (
            "GET / missing agent-hidden toast region"
        )

        # Also verify GET /identity/csrf works cleanly WITHOUT fabricating Origin (same-origin GET)
        st_csrf, h_csrf, b_csrf = http_request(
            host,
            actual_http_port,
            "GET",
            "/identity/csrf",
            headers={"Cookie": cookie_header},
        )
        assert st_csrf == 200, f"GET /identity/csrf failed: {st_csrf} {b_csrf!r}"
        assert len(header_values(h_csrf, "set-cookie")) >= 1, "GET /identity/csrf missing Set-Cookie"
        assert 'name="_csrf" value=""' not in html_pk, (
            "GET /pickup must not emit an empty _csrf hidden input"
        )
        print(
            "[PASS 4/8] Auth, multi-Set-Cookie preservation, CSRF 403/200, role authz, "
            "SQL transaction, effect_html nonce, @ui-sdk/web markup, and DSD Suspense SSR verified",
            flush=True,
        )

        # -------------------------------------------------------------------
        # CHECK 4b: Full Customer Coffee Ordering & Barista Lifecycle
        # -------------------------------------------------------------------
        # 1. Missing CSRF on POST /orders -> 403
        order_req_body = json.dumps(
            {
                "item": "oat-cortado",
                "size": "large",
                "temperature": "iced",
                "milk": "oat",
                "extra_shot": True,
                "quantity": 2,
                "note": "light ice please",
            }
        ).encode("utf-8")
        st_ord_nocsrf, _, _ = http_request(
            host,
            actual_http_port,
            "POST",
            "/orders",
            headers={
                "Content-Type": "application/json",
                "Cookie": cookie_header,
                "Origin": local_origin,
            },
            body=order_req_body,
        )
        assert st_ord_nocsrf == 403, f"POST /orders without CSRF expected 403, got {st_ord_nocsrf}"

        # 2. Invalid customization / zero silent clamps -> 400/404
        for bad_payload, expected_st in (
            ({"item": "oat-cortado", "quantity": 0}, 400),
            ({"item": "oat-cortado", "size": "giant"}, 400),
            ({"item": "unicorn-latte", "size": "medium"}, 404),
        ):
            st_bad_ord, _, b_bad_ord = http_request(
                host,
                actual_http_port,
                "POST",
                "/orders",
                headers={
                    "Content-Type": "application/json",
                    "Cookie": cookie_header,
                    "Origin": local_origin,
                    "X-CSRF-Token": csrf_token,
                },
                body=json.dumps(bad_payload).encode("utf-8"),
            )
            assert st_bad_ord == expected_st, (
                f"Expected {expected_st} for {bad_payload!r}, got {st_bad_ord} {b_bad_ord!r}"
            )

        # 3. Valid POST /orders -> 201 with exact server-authoritative pricing
        # oat-cortado (475) + large (150) + oat (75) + extra_shot (125) = 825 * 2 = 1650
        st_ord, _, b_ord = http_request(
            host,
            actual_http_port,
            "POST",
            "/orders",
            headers={
                "Content-Type": "application/json",
                "Cookie": cookie_header,
                "Origin": local_origin,
                "X-CSRF-Token": csrf_token,
            },
            body=order_req_body,
        )
        assert st_ord == 201, f"POST /orders failed: {st_ord} {b_ord!r}"
        ord_json = json.loads(b_ord.decode("utf-8"))
        placed_id = ord_json["order_id"]
        assert ord_json["status"] == "placed", f"ord_json={ord_json!r}"
        assert ord_json["unit_price_cents"] == 825, f"Expected unit 825c, got {ord_json!r}"
        assert ord_json["total_price_cents"] == 1650, f"Expected total 1650c, got {ord_json!r}"
        assert ord_json["formatted_total"] == "$16.50", f"ord_json={ord_json!r}"

        # 4. GET /orders returns customer's persisted orders
        st_list, _, b_list = http_request(
            host,
            actual_http_port,
            "GET",
            "/orders",
            headers={"Cookie": cookie_header},
        )
        assert st_list == 200, f"GET /orders failed: {st_list} {b_list!r}"
        list_json = json.loads(b_list.decode("utf-8"))
        assert any(o["order_id"] == placed_id for o in list_json.get("orders", [])), (
            f"Placed order #{placed_id} missing from GET /orders: {list_json!r}"
        )

        # 5. Customer cannot advance barista queue (403) and cannot collect while still 'placed' (409)
        st_cust_adv, _, _ = http_request(
            host,
            actual_http_port,
            "POST",
            "/dashboard/orders/advance",
            headers={
                "Content-Type": "application/json",
                "Cookie": cookie_header,
                "Origin": local_origin,
                "X-CSRF-Token": csrf_token,
            },
            body=json.dumps({"order_id": placed_id}).encode("utf-8"),
        )
        assert st_cust_adv == 403, f"Customer advance expected 403, got {st_cust_adv}"

        st_early_col, _, b_early_col = http_request(
            host,
            actual_http_port,
            "POST",
            "/pickup/collect",
            headers={
                "Content-Type": "application/json",
                "Cookie": cookie_header,
                "Origin": local_origin,
                "X-CSRF-Token": csrf_token,
            },
            body=json.dumps({"order_id": placed_id}).encode("utf-8"),
        )
        assert st_early_col == 409, (
            f"Collect before ready expected 409, got {st_early_col} {b_early_col!r}"
        )

        # 6. Place a second order and cancel it via POST /orders/cancel -> 200, repeat -> 409
        st_ord2, _, b_ord2 = http_request(
            host,
            actual_http_port,
            "POST",
            "/orders",
            headers={
                "Content-Type": "application/json",
                "Cookie": cookie_header,
                "Origin": local_origin,
                "X-CSRF-Token": csrf_token,
            },
            body=json.dumps({"item": "espresso", "size": "small", "quantity": 1}).encode("utf-8"),
        )
        assert st_ord2 == 201, f"Second POST /orders failed: {st_ord2} {b_ord2!r}"
        cancel_id = json.loads(b_ord2.decode("utf-8"))["order_id"]

        st_can1, _, b_can1 = http_request(
            host,
            actual_http_port,
            "POST",
            "/orders/cancel",
            headers={
                "Content-Type": "application/json",
                "Cookie": cookie_header,
                "Origin": local_origin,
                "X-CSRF-Token": csrf_token,
            },
            body=json.dumps({"order_id": cancel_id}).encode("utf-8"),
        )
        assert st_can1 == 200 and json.loads(b_can1.decode("utf-8"))["status"] == "cancelled", (
            f"POST /orders/cancel failed: {st_can1} {b_can1!r}"
        )
        st_can2, _, _ = http_request(
            host,
            actual_http_port,
            "POST",
            "/orders/cancel",
            headers={
                "Content-Type": "application/json",
                "Cookie": cookie_header,
                "Origin": local_origin,
                "X-CSRF-Token": csrf_token,
            },
            body=json.dumps({"order_id": cancel_id}).encode("utf-8"),
        )
        assert st_can2 == 409, f"Duplicate cancel expected 409, got {st_can2}"
        print(
            "[PASS 4b/8] Customer coffee order pricing, validation, listing, and cancellation verified",
            flush=True,
        )

        # -------------------------------------------------------------------
        # CHECK 5: Operator Dashboard + Datastar SSE (`getrusage` live telemetry)
        # -------------------------------------------------------------------
        st_dash_unauth, _, _ = http_request(host, actual_http_port, "GET", "/en-US/dashboard")
        assert st_dash_unauth == 401, f"Unauth /en-US/dashboard expected 401, got {st_dash_unauth}"

        # Newly registered customer MUST be denied operator /en-US/dashboard with 403!
        st_dash_cust, _, _ = http_request(
            host,
            actual_http_port,
            "GET",
            "/en-US/dashboard",
            headers={"Cookie": cookie_header},
        )
        assert st_dash_cust == 403, (
            f"Publicly registered customer MUST get 403 on /en-US/dashboard, got {st_dash_cust}"
        )

        # Sign in as seeded Demo Operator (`cafe_operator`) for Operator Dashboard & SSE
        op_login_body = json.dumps(
            {"username": "cafe_operator", "password": "CafeOperator-2026!"}
        ).encode("utf-8")
        st_op, h_op, b_op = http_request(
            host,
            actual_http_port,
            "POST",
            "/identity/login",
            headers={"Content-Type": "application/json", "Origin": local_origin},
            body=op_login_body,
        )
        assert st_op == 200, f"Operator login failed: {st_op} {b_op!r}"
        op_csrf_token = json.loads(b_op.decode("utf-8")).get("csrf_token", "")
        assert len(op_csrf_token) > 8, "Operator login missing csrf_token"
        op_cookie_header = "; ".join(
            cookie_pair(sc) for sc in header_values(h_op, "set-cookie")
        )

        # Operator fetches barista queue & advances placed_id: placed -> preparing -> ready
        st_bq, _, b_bq = http_request(
            host,
            actual_http_port,
            "GET",
            "/orders?scope=barista",
            headers={"Cookie": op_cookie_header},
        )
        assert st_bq == 200, f"GET /orders?scope=barista failed: {st_bq} {b_bq!r}"
        assert any(o["order_id"] == placed_id for o in json.loads(b_bq.decode("utf-8")).get("orders", [])), (
            f"Order #{placed_id} missing from barista queue"
        )
        for expected_next in ("preparing", "ready"):
            st_adv, _, b_adv = http_request(
                host,
                actual_http_port,
                "POST",
                "/dashboard/orders/advance",
                headers={
                    "Content-Type": "application/json",
                    "Cookie": op_cookie_header,
                    "Origin": local_origin,
                    "X-CSRF-Token": op_csrf_token,
                },
                body=json.dumps({"order_id": placed_id}).encode("utf-8"),
            )
            assert st_adv == 200 and json.loads(b_adv.decode("utf-8"))["status"] == expected_next, (
                f"Expected advance to {expected_next!r}, got {st_adv} {b_adv!r}"
            )

        # Customer now collects ready order via POST /pickup/collect {order_id}
        st_fin_col, _, b_fin_col = http_request(
            host,
            actual_http_port,
            "POST",
            "/pickup/collect",
            headers={
                "Content-Type": "application/json",
                "Cookie": cookie_header,
                "Origin": local_origin,
                "X-CSRF-Token": csrf_token,
            },
            body=json.dumps({"order_id": placed_id}).encode("utf-8"),
        )
        assert st_fin_col == 200 and json.loads(b_fin_col.decode("utf-8"))["status"] == "collected", (
            f"Collect ready order failed: {st_fin_col} {b_fin_col!r}"
        )

        st_dash, h_dash, b_dash = http_request(
            host,
            actual_http_port,
            "GET",
            "/en-US/dashboard",
            headers={"Cookie": op_cookie_header},
        )
        assert st_dash == 200, f"GET /en-US/dashboard failed: {st_dash} {b_dash!r}"
        html_dash = b_dash.decode("utf-8")
        assert_strict_csp_nonces(h_dash, html_dash, "GET /en-US/dashboard", expected_js_entry="dashboard")
        assert "/dashboard/stream" in html_dash and 'id="runtime-snapshot"' in html_dash, (
            f"Unexpected dashboard HTML: {html_dash[:500]!r}"
        )

        st_sse, h_sse, b_sse = http_request(
            host,
            actual_http_port,
            "GET",
            "/dashboard/stream",
            headers={"Cookie": op_cookie_header},
        )
        assert st_sse == 200, f"GET /dashboard/stream failed: {st_sse} {b_sse!r}"
        ct_sse = (header_first(h_sse, "content-type") or "").lower()
        assert "text/event-stream" in ct_sse, f"Expected text/event-stream, got {ct_sse!r}"
        sse_text = b_sse.decode("utf-8")
        assert "event: datastar-patch-elements" in sse_text, f"Missing patch-elements: {sse_text!r}"
        assert "event: datastar-patch-signals" in sse_text, f"Missing patch-signals: {sse_text!r}"
        assert "rssBytes" in sse_text or "rss_bytes" in sse_text or "pid" in sse_text, (
            f"Missing live getrusage telemetry in SSE: {sse_text!r}"
        )
        print("[PASS 5/8] Operator Dashboard and Datastar SSE live telemetry verified", flush=True)

        # -------------------------------------------------------------------
        # CHECK 6: WebSocket `/ws/orders` + Logout verification
        # -------------------------------------------------------------------
        check_websocket_orders(host, actual_http_port)

        # Verify POST /identity/logout revokes cookie and emits cleared Set-Cookie
        st_out, h_out, b_out = http_request(
            host,
            actual_http_port,
            "POST",
            "/identity/logout",
            headers={
                "Cookie": cookie_header,
                "Origin": local_origin,
                "X-CSRF-Token": csrf_token,
            },
        )
        assert st_out == 200, f"POST /identity/logout failed: {st_out} {b_out!r}"
        assert len(header_values(h_out, "set-cookie")) >= 1, "Logout missing cleared Set-Cookie"
        print("[PASS 6/8] WebSocket /ws/orders full-duplex frame exchange and logout verified", flush=True)

        # -------------------------------------------------------------------
        # CHECK 7: Loopback Prometheus `/metrics`
        # -------------------------------------------------------------------
        st_met, h_met, b_met = http_request(host, actual_metrics_port, "GET", "/metrics")
        assert st_met == 200, f"GET /metrics failed: {st_met} {b_met!r}"
        metrics_text = b_met.decode("utf-8")
        for metric_name in (
            "cafe_http_requests_total",
            "cafe_menu_renders_total",
            "cafe_menu_cache_hits_total",
            "cafe_pickup_orders_total",
            "cafe_orders_placed_total",
            "cafe_orders_advanced_total",
            "cafe_orders_cancelled_total",
            "cafe_ws_messages_total",
            "cafe_memory_budget_mb",
        ):
            m = re.search(rf"^{metric_name}\s+([0-9]+(?:\.[0-9]+)?)$", metrics_text, re.M)
            assert m is not None, f"Metric {metric_name} missing from /metrics:\n{metrics_text}"
            val = float(m.group(1))
            assert val >= 1.0, f"Metric {metric_name} expected >= 1, got {val}"
        print("[PASS 7/8] Isolated loopback Prometheus /metrics verified with non-zero counters", flush=True)

        # -------------------------------------------------------------------
        # CHECK 8: Graceful SIGTERM + Ordered OTel Teardown + 11-Segment 0-Leak Verification
        # -------------------------------------------------------------------
        proc.send_signal(signal.SIGTERM)
        rest_out, _ = proc.communicate(timeout=20.0)
        captured_lines.append(rest_out)
        full_output = "".join(captured_lines)
        assert proc.returncode == 0, (
            f"Expected clean exit code 0 on SIGTERM, got {proc.returncode}\nOutput:\n{full_output}"
        )
        assert "OTEL_SHUTDOWN_OK order=Logs->Traces->Metrics " in full_output and "clean=true" in full_output, (
            f"Missing ordered OTel shutdown confirmation:\n{full_output}"
        )
        assert "export_batches=" in full_output and "export_bytes=" in full_output, (
            f"Missing PreparedExport stats in OTEL_SHUTDOWN_OK:\n{full_output}"
        )
        assert "[otel.span]" in full_output and "[otel.log]" in full_output and "[otel.metric]" in full_output, (
            f"Missing live OTel console spans/logs/metrics output:\n{full_output}"
        )
        for field in ("trace_batches", "log_batches", "metric_batches", "export_bytes"):
            m = re.search(rf"\b{field}=(\d+)\b", full_output)
            assert m is not None and int(m.group(1)) >= 1, (
                f"Expected {field} >= 1 in OTEL_SHUTDOWN_OK:\n{full_output}"
            )
        leak_lines = re.findall(
            r"^SEGMENT_LEAK_CHECK name=(\S+) active_slots=0 active_bytes=0\b",
            full_output,
            re.M,
        )
        assert len(leak_lines) == 11, (
            f"Expected 11 zero-leak segment lines, found {len(leak_lines)} ({leak_lines}):\n{full_output}"
        )
        assert "FULL_STACK_CAFE_SHUTDOWN_OK active_bytes=0 segments=11" in full_output, (
            f"Missing final 0-leak shutdown confirmation:\n{full_output}"
        )
        m_alloc = re.search(
            r"^PROGRAM_ALLOCATOR_USAGE allocation_calls=(\d+) refused_calls=(\d+)\b",
            full_output,
            re.M,
        )
        assert m_alloc is not None, (
            f"Missing PROGRAM_ALLOCATOR_USAGE telemetry line:\n{full_output}"
        )
        assert int(m_alloc.group(1)) >= 1, (
            f"Expected ProgramAllocator allocation_calls >= 1, got {m_alloc.group(0)}"
        )
        assert int(m_alloc.group(2)) == 0, (
            f"Expected ProgramAllocator refused_calls == 0, got {m_alloc.group(0)}"
        )
        print(
            "[PASS 8/8] Graceful SIGTERM drain, Logs->Traces->Metrics OTel teardown, "
            "11-segment 0-leak verification, and R-funded ProgramAllocator routing PASSED!",
            flush=True,
        )
        print("\n--- Server Shutdown Summary ---")
        for ln in full_output.splitlines():
            if ln.startswith(
                (
                    "FULL_STACK_CAFE_",
                    "CAFE_DRAINED",
                    "OTEL_SHUTDOWN_OK",
                    "SEGMENT_LEAK_CHECK",
                    "PROGRAM_ALLOCATOR_USAGE",
                )
            ):
                print(ln)
        return 0
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5.0)


if __name__ == "__main__":
    raise SystemExit(main())
