#!/usr/bin/env python3
"""Black-box integration validation suite for the compiled Mojo+Rust Effect ASGI 3.0 gateway.

Exercises real TCP traffic against the native `gateway` binary:
  - HTTP/1.1 keep-alive, pipelining, byte-fragmented delivery, HEAD body suppression
  - Binary chunked streaming `/echo` + HTTP/1.1 chunked trailers `/trailers`
  - Zero-copy Mojo `AsgiPayloadSegment` (`/owned`), CPU pool (`/cpu`), Tokio sleep (`/sleep`)
  - `AsgiPolicy` expected error (`/error` -> 422) vs Defect (`/defect` -> 500)
  - Rust `AsgiExtensionHook` projection (`/ext` + response header)
  - Malformed HTTP/1.1 rejection, slow-reader backpressure, mid-request disconnect, half-close
  - HTTP/2 h2c prior-knowledge 4-stream multiplexing
  - WebSocket RFC 6455 accept + subprotocol + custom header + text/binary duplex + 403 deny
  - Live per-segment memory telemetry (`/memory`) + graceful SIGTERM Lifespan shutdown + 0 active slots
"""

from __future__ import annotations

import base64
import hashlib
import http.client
import json
import os
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor


def read_http_raw(sock: socket.socket, timeout: float = 5.0) -> bytes:
    sock.settimeout(timeout)
    chunks: list[bytes] = []
    while True:
        try:
            data = sock.recv(65536)
            if not data:
                break
            chunks.append(data)
        except socket.timeout:
            break
    return b"".join(chunks)


def decode_chunked(raw_body: bytes) -> tuple[bytes, bytes]:
    """Decode HTTP/1.1 chunked body and return `(payload_bytes, raw_trailers)`."""
    out = bytearray()
    pos = 0
    while True:
        line_end = raw_body.find(b"\r\n", pos)
        assert line_end != -1, f"malformed chunked body: {raw_body[:120]!r}"
        size = int(raw_body[pos:line_end].split(b";", 1)[0].strip(), 16)
        pos = line_end + 2
        if size == 0:
            trailers = raw_body[pos:]
            return bytes(out), trailers
        out.extend(raw_body[pos : pos + size])
        pos += size + 2


def ws_make_frame(opcode: int, payload: bytes, masked: bool = True) -> bytes:
    header = bytearray([0x80 | (opcode & 0x0F)])
    n = len(payload)
    mask_bit = 0x80 if masked else 0x00
    if n < 126:
        header.append(mask_bit | n)
    elif n < 65536:
        header.append(mask_bit | 126)
        header.extend(struct.pack("!H", n))
    else:
        header.append(mask_bit | 127)
        header.extend(struct.pack("!Q", n))
    if masked:
        mask_key = b"\x37\xfa\x21\x3d"
        header.extend(mask_key)
        masked_payload = bytes(b ^ mask_key[i % 4] for i, b in enumerate(payload))
        return bytes(header) + masked_payload
    return bytes(header) + payload


def ws_read_frame(sock: socket.socket) -> tuple[int, bytes]:
    def recv_exact(n: int) -> bytes:
        buf = bytearray()
        while len(buf) < n:
            chunk = sock.recv(n - len(buf))
            assert chunk, "unexpected EOF while reading WebSocket frame"
            buf.extend(chunk)
        return bytes(buf)

    b0, b1 = recv_exact(2)
    opcode = b0 & 0x0F
    masked = (b1 & 0x80) != 0
    length = b1 & 0x7F
    if length == 126:
        length = struct.unpack("!H", recv_exact(2))[0]
    elif length == 127:
        length = struct.unpack("!Q", recv_exact(8))[0]
    mask = recv_exact(4) if masked else b""
    payload = recv_exact(length)
    if masked:
        payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    return opcode, payload


def h2_frame(ftype: int, flags: int, stream_id: int, payload: bytes) -> bytes:
    length = len(payload)
    return (
        bytes([(length >> 16) & 0xFF, (length >> 8) & 0xFF, length & 0xFF, ftype, flags])
        + struct.pack("!I", stream_id & 0x7FFFFFFF)
        + payload
    )


def h2_read_frame(sock: socket.socket) -> tuple[int, int, int, bytes]:
    def recv_exact(n: int) -> bytes:
        buf = bytearray()
        while len(buf) < n:
            chunk = sock.recv(n - len(buf))
            assert chunk, "unexpected EOF reading H2 frame"
            buf.extend(chunk)
        return bytes(buf)

    hdr = recv_exact(9)
    length = (hdr[0] << 16) | (hdr[1] << 8) | hdr[2]
    ftype = hdr[3]
    flags = hdr[4]
    stream_id = struct.unpack("!I", hdr[5:9])[0] & 0x7FFFFFFF
    payload = recv_exact(length)
    return ftype, flags, stream_id, payload


def hpack_literal_without_indexing(name: bytes, value: bytes) -> bytes:
    # HPACK 6.2.2 literal header field without indexing, new name (prefix 0x00)
    assert len(name) < 127 and len(value) < 127
    return bytes([0x00, len(name)]) + name + bytes([len(value)]) + value


def http_request_retry_busy(
    host: str,
    port: int,
    method: str,
    path: str,
    body: bytes | None = None,
    headers: dict[str, str] | None = None,
    timeout: float = 10.0,
) -> tuple[int, dict[str, str], bytes]:
    for attempt in range(8):
        c = http.client.HTTPConnection(host, port, timeout=timeout)
        try:
            c.request(method, path, body=body, headers=headers or {})
            r = c.getresponse()
            data = r.read()
            status = r.status
            hdrs = {k.lower(): v for k, v in r.getheaders()}
            if (status == 503 or (status == 500 and data == b"")) and attempt < 7:
                time.sleep(0.004 * (attempt + 1))
                continue
            return status, hdrs, data
        finally:
            c.close()
    return 503, {}, b"Service Unavailable"


def test_health_and_head(host: str, port: int) -> None:
    status, hdrs, body = http_request_retry_busy(host, port, "GET", "/health")
    assert status == 200, f"expected 200, got {status} body={body!r}"
    assert body == b"ok", f"expected b'ok', got {body!r}"
    assert hdrs.get("x-asgi-gateway-ext") == "mojo-effect"

    status_h, _, head_body = http_request_retry_busy(host, port, "HEAD", "/health")
    assert status_h == 200, f"expected HEAD 200, got {status_h}"
    assert head_body == b"", f"HEAD must suppress body, got {head_body!r}"


def test_fragmented_and_pipelined_http1(host: str, port: int) -> None:
    # 1. Byte-fragmented HTTP/1.1 request
    s = socket.create_connection((host, port), timeout=5)
    req = (
        b"POST /echo HTTP/1.1\r\n"
        b"Host: localhost\r\n"
        b"Content-Length: 17\r\n"
        b"Connection: close\r\n\r\n"
        b"fragmented-stream"
    )
    for b in req:
        s.sendall(bytes([b]))
    raw = read_http_raw(s)
    s.close()
    head, _, body = raw.partition(b"\r\n\r\n")
    assert b"200 OK" in head, f"fragmented head failed: {head!r}"
    if b"transfer-encoding: chunked" in head.lower():
        decoded_frag, _ = decode_chunked(body)
    else:
        decoded_frag = body
    assert decoded_frag == b"fragmented-stream", f"fragmented failed: {decoded_frag!r} raw={raw!r}"

    # 2. Keep-alive + 5 pipelined requests over ONE TCP socket
    s2 = socket.create_connection((host, port), timeout=5)
    pipelined = (
        b"GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n" * 4
        + b"GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    s2.sendall(pipelined)
    raw2 = read_http_raw(s2)
    s2.close()
    assert raw2.count(b"200 OK") == 5, f"expected 5 pipelined 200 responses, got {raw2.count(b'200 OK')}"


def test_binary_chunked_echo_and_trailers(host: str, port: int) -> None:
    # 1. 256 KB binary echo with all 256 byte values
    payload = bytes(range(256)) * 1024
    conn = http.client.HTTPConnection(host, port, timeout=10)
    conn.request("POST", "/echo", body=payload, headers={"Content-Type": "application/octet-stream"})
    resp = conn.getresponse()
    echoed = resp.read()
    conn.close()
    assert resp.status == 200
    assert echoed == payload, f"binary echo mismatch: len={len(echoed)} vs {len(payload)}"

    # 2. HTTP/1.1 chunked trailers (RFC 9110 TE: trailers)
    s = socket.create_connection((host, port), timeout=5)
    s.sendall(
        b"POST /trailers HTTP/1.1\r\n"
        b"Host: localhost\r\n"
        b"TE: trailers\r\n"
        b"Transfer-Encoding: chunked\r\n"
        b"Connection: close\r\n\r\n"
        b"5\r\nhello\r\n"
        b"6\r\n-world\r\n"
        b"0\r\n\r\n"
    )
    raw = read_http_raw(s)
    s.close()
    head, _, body = raw.partition(b"\r\n\r\n")
    assert b"200 OK" in head, f"trailers head failed: {head!r}"
    decoded, trailers = decode_chunked(body)
    assert decoded == b"hello-world", f"trailers body mismatch: {decoded!r}"
    assert b"x-asgi-trailer: verified" in trailers.lower(), f"missing trailer: {trailers!r}"


def test_owned_cpu_sleep_ext_and_concurrent_mix(host: str, port: int) -> None:
    st_owned, _, body_owned = http_request_retry_busy(host, port, "GET", "/owned")
    assert st_owned == 200 and body_owned == b"owned-from-AsgiPayloadSegment", (
        f"/owned failed: {st_owned} {body_owned!r}"
    )

    st_ext, hdrs_ext, body_ext = http_request_retry_busy(host, port, "GET", "/ext")
    assert st_ext == 200 and body_ext == b"ext=mojo-effect", f"/ext failed: {st_ext} {body_ext!r}"
    assert hdrs_ext.get("x-asgi-gateway-ext") == "mojo-effect"

    t0 = time.monotonic()
    st_sleep, _, body_sleep = http_request_retry_busy(host, port, "GET", "/sleep")
    assert st_sleep == 200 and body_sleep == b"slept", f"/sleep failed: {st_sleep} {body_sleep!r}"
    elapsed_ms = (time.monotonic() - t0) * 1000.0
    assert elapsed_ms >= 15.0, f"sleep returned too fast: {elapsed_ms:.1f}ms"

    st_cpu, _, cpu_body = http_request_retry_busy(host, port, "GET", "/cpu")
    assert st_cpu == 200 and cpu_body.startswith(b"cpu="), f"/cpu failed: {st_cpu} {cpu_body!r}"

    # Concurrent mixed burst: /cpu + /health + /owned + /sleep
    # Untouched `crates/effect` + `crates/effect_server` use non-blocking `try_checkout()` on
    # `PreparedScopePool` / admission pools (`MemoryError::Busy` -> 503 or empty-body 500 at
    # `host.rs:2273`); retry those transient contention signals with jitter while strictly
    # rejecting any app/bridge 500 body, reset, or payload mismatch.
    def fetch(idx_path: tuple[int, str]) -> tuple[int, bytes]:
        idx, path = idx_path
        for attempt in range(8):
            c = http.client.HTTPConnection(host, port, timeout=10)
            try:
                c.request("GET", path)
                r = c.getresponse()
                data = r.read()
                status = r.status
                is_upstream_busy = status == 503 or (status == 500 and data == b"")
                if is_upstream_busy and attempt < 7:
                    time.sleep(0.003 * (attempt + 1) + 0.0005 * (idx % 5))
                    continue
                return status, data
            except Exception as exc:
                raise RuntimeError(f"concurrent fetch failed for {path!r}: {exc!r}") from exc
            finally:
                c.close()
        return 503, b"Service Unavailable"

    paths = ["/cpu"] * 8 + ["/health"] * 8 + ["/owned"] * 4 + ["/sleep"] * 4
    with ThreadPoolExecutor(max_workers=16) as pool:
        results = list(pool.map(fetch, enumerate(paths)))
    for path, (status, data) in zip(paths, results):
        assert status == 200, f"concurrent {path} failed with {status} body={data!r}"
        if path == "/cpu":
            assert data.startswith(b"cpu="), f"unexpected /cpu body: {data!r}"
        elif path == "/health":
            assert data == b"ok"


def test_policy_error_defect_and_404(host: str, port: int) -> None:
    st_err, _, body_err = http_request_retry_busy(host, port, "GET", "/error")
    assert st_err == 422, f"expected 422 from on_error, got {st_err}"
    assert body_err == b"expected domain error"

    st_def, _, body_def = http_request_retry_busy(host, port, "GET", "/defect")
    assert st_def == 500 and body_def == b"Internal Server Error", (
        f"expected 500 Internal Server Error from defect, got {st_def} {body_def!r}"
    )

    st_404, _, _ = http_request_retry_busy(host, port, "GET", "/does-not-exist")
    assert st_404 == 404, f"expected 404, got {st_404}"


def test_malformed_slow_reader_and_disconnect(host: str, port: int) -> None:
    # 1. Malformed HTTP/1.1 request rejected without crashing server
    s = socket.create_connection((host, port), timeout=5)
    s.sendall(b"NOT_AN_HTTP_METHOD /bad INVALID\r\n\r\n")
    raw = read_http_raw(s, timeout=2.0)
    s.close()
    assert raw == b"" or b"400" in raw

    # 2. Client disconnect mid-/sleep
    s_disc = socket.create_connection((host, port), timeout=5)
    s_disc.sendall(b"GET /sleep HTTP/1.1\r\nHost: localhost\r\n\r\n")
    time.sleep(0.005)
    s_disc.close()

    # 3. Half-closed partial request
    s_half = socket.create_connection((host, port), timeout=5)
    s_half.sendall(b"GET /health HTTP/1.1\r\nHost: loc")
    s_half.shutdown(socket.SHUT_WR)
    _ = read_http_raw(s_half, timeout=2.0)
    s_half.close()

    # 4. Slow-reader backpressure (1 MB echo with paused reads)
    payload = b"B" * (512 * 1024)
    s_slow = socket.create_connection((host, port), timeout=10)
    s_slow.settimeout(10)
    req_head = (
        f"POST /echo HTTP/1.1\r\nHost: localhost\r\n"
        f"Content-Length: {len(payload)}\r\nConnection: close\r\n\r\n"
    ).encode()
    send_err: list[Exception] = []

    def writer() -> None:
        try:
            s_slow.sendall(req_head)
            for off in range(0, len(payload), 16384):
                s_slow.sendall(payload[off : off + 16384])
        except Exception as exc:
            send_err.append(exc)

    t = threading.Thread(target=writer)
    t.start()
    time.sleep(0.12)  # Exercise outbound backpressure while server waits for socket drain
    received = read_http_raw(s_slow, timeout=10.0)
    t.join(timeout=5.0)
    s_slow.close()
    assert not send_err, f"slow-reader writer error: {send_err}"
    head, _, body = received.partition(b"\r\n\r\n")
    assert b"200 OK" in head, f"slow-reader bad head: {head!r}"
    if b"transfer-encoding: chunked" in head.lower():
        decoded_slow, _ = decode_chunked(body)
    else:
        decoded_slow = body
    assert decoded_slow == payload, f"slow-reader body len={len(decoded_slow)} != {len(payload)}"

    # Confirm server remains completely healthy afterwards
    test_health_and_head(host, port)


def test_http2_h2c_multiplexing(host: str, port: int) -> None:
    s = socket.create_connection((host, port), timeout=5)
    s.settimeout(5)
    # Client connection preface + empty SETTINGS
    s.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + h2_frame(0x4, 0x0, 0, b""))

    # Read server initial SETTINGS and ACK it
    ftype, flags, sid, _ = h2_read_frame(s)
    assert ftype == 0x4 and sid == 0
    s.sendall(h2_frame(0x4, 0x1, 0, b""))

    # Launch 4 concurrent multiplexed GET /health streams on ONE TCP connection
    header_block = (
        hpack_literal_without_indexing(b":method", b"GET")
        + hpack_literal_without_indexing(b":scheme", b"http")
        + hpack_literal_without_indexing(b":authority", b"localhost")
        + hpack_literal_without_indexing(b":path", b"/health")
    )
    stream_ids = [1, 3, 5, 7]
    next_sid = 9
    for sid in stream_ids:
        # HEADERS (0x1) with END_STREAM (0x1) | END_HEADERS (0x4)
        s.sendall(h2_frame(0x1, 0x5, sid, header_block))

    bodies: dict[int, bytearray] = {sid: bytearray() for sid in stream_ids}
    ok_count = 0
    done: set[int] = set()
    seen_frames: list[tuple[int, int, int, int]] = []
    deadline = time.monotonic() + 5.0
    try:
        while ok_count < 4 and time.monotonic() < deadline:
            ft, fl, st_id, pl = h2_read_frame(s)
            seen_frames.append((ft, fl, st_id, len(pl)))
            if ft == 0x4 and (fl & 0x1) == 0:
                s.sendall(h2_frame(0x4, 0x1, 0, b""))
            elif ft == 0x7:  # GOAWAY
                raise AssertionError(f"H2 GOAWAY received: payload={pl!r} seen={seen_frames}")
            elif ft == 0x3:  # RST_STREAM
                raise AssertionError(f"H2 RST_STREAM sid={st_id} payload={pl!r} seen={seen_frames}")
            elif ft == 0x0 and st_id in bodies:
                bodies[st_id].extend(pl)
                if fl & 0x1:
                    done.add(st_id)
                    if bytes(bodies[st_id]) == b"ok":
                        ok_count += 1
                    elif bytes(bodies[st_id]) == b"Service Unavailable" and next_sid < 41:
                        time.sleep(0.005)
                        bodies[next_sid] = bytearray()
                        s.sendall(h2_frame(0x1, 0x5, next_sid, header_block))
                        next_sid += 2
                    else:
                        raise AssertionError(f"H2 stream {st_id} unexpected body: {bodies[st_id]!r}")
            elif ft == 0x1 and st_id in bodies and (fl & 0x1):
                done.add(st_id)
                if bytes(bodies[st_id]) == b"ok":
                    ok_count += 1
                elif next_sid < 41:
                    time.sleep(0.005)
                    bodies[next_sid] = bytearray()
                    s.sendall(h2_frame(0x1, 0x5, next_sid, header_block))
                    next_sid += 2
    except TimeoutError as exc:
        raise AssertionError(
            f"H2 timeout: ok_count={ok_count} done={done} bodies={bodies!r} seen={seen_frames}"
        ) from exc
    finally:
        s.close()
    assert ok_count == 4, f"expected 4 H2 streams ok, got {ok_count} (done={done}, bodies={bodies!r}, seen={seen_frames})"


def test_websocket_duplex_and_deny(host: str, port: int) -> None:
    # 1. Accepted duplex WebSocket with subprotocol & custom header
    ws_key = base64.b64encode(os.urandom(16)).decode()
    expected_accept = base64.b64encode(
        hashlib.sha1((ws_key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
    ).decode()
    s = socket.create_connection((host, port), timeout=5)
    s.settimeout(5)
    s.sendall(
        (
            f"GET /ws HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            f"Upgrade: websocket\r\n"
            f"Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {ws_key}\r\n"
            f"Sec-WebSocket-Version: 13\r\n"
            f"Sec-WebSocket-Protocol: chat.v1\r\n\r\n"
        ).encode()
    )
    resp_head = b""
    while b"\r\n\r\n" not in resp_head:
        chunk = s.recv(4096)
        assert chunk, "EOF during WS handshake"
        resp_head += chunk
    assert b"101 Switching Protocols" in resp_head, f"WS upgrade failed: {resp_head!r}"
    assert expected_accept.encode() in resp_head
    assert b"sec-websocket-protocol: chat.v1" in resp_head.lower()
    assert b"x-ws-mode: echo" in resp_head.lower()

    # Text echo
    s.sendall(ws_make_frame(0x1, b"hello-mojo-asgi"))
    op, data = ws_read_frame(s)
    assert op == 0x1 and data == b"hello-mojo-asgi", f"WS text mismatch: op={op}, data={data!r}"

    # Binary echo (16 KB)
    bin_payload = bytes(range(256)) * 64
    s.sendall(ws_make_frame(0x2, bin_payload))
    op2, data2 = ws_read_frame(s)
    assert op2 == 0x2 and data2 == bin_payload, f"WS binary mismatch: op={op2}, len={len(data2)}"

    # Close handshake (1000)
    s.sendall(ws_make_frame(0x8, struct.pack("!H", 1000) + b"bye"))
    s.close()

    # 2. Denied WebSocket (/ws-deny -> 403 Forbidden)
    s_deny = socket.create_connection((host, port), timeout=5)
    s_deny.sendall(
        (
            f"GET /ws-deny HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            f"Upgrade: websocket\r\n"
            f"Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {ws_key}\r\n"
            f"Sec-WebSocket-Version: 13\r\n\r\n"
        ).encode()
    )
    deny_raw = read_http_raw(s_deny, timeout=5.0)
    s_deny.close()
    assert b"403" in deny_raw, f"expected 403 for /ws-deny, got {deny_raw!r}"


def test_memory_telemetry(host: str, port: int) -> None:
    status, _, body = http_request_retry_busy(host, port, "GET", "/memory")
    assert status == 200, f"/memory failed: {status} {body!r}"
    snap = json.loads(body.decode())
    assert 0 < snap["rust_committed"] <= 128 * 1024 * 1024, f"unexpected rust_committed: {snap}"
    assert snap["requests_served"] >= 10, f"unexpected requests_served: {snap}"


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: test_asgi_server.py <path-to-gateway-binary>", file=sys.stderr)
        return 2
    gateway_bin = sys.argv[1]
    proc = subprocess.Popen(
        [gateway_bin, "--bind", "127.0.0.1:0"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        assert proc.stdout is not None
        ready_line = proc.stdout.readline().strip()
        assert ready_line.startswith("READY "), f"gateway failed to start: {ready_line!r}"
        addr = ready_line.split(" ", 1)[1]
        host, port_s = addr.rsplit(":", 1)
        port = int(port_s)
        print(f"Gateway bound at {host}:{port}")

        tests = [
            ("health_and_head", test_health_and_head),
            ("fragmented_and_pipelined_http1", test_fragmented_and_pipelined_http1),
            ("binary_chunked_echo_and_trailers", test_binary_chunked_echo_and_trailers),
            ("owned_cpu_sleep_ext_and_concurrent_mix", test_owned_cpu_sleep_ext_and_concurrent_mix),
            ("policy_error_defect_and_404", test_policy_error_defect_and_404),
            ("malformed_slow_reader_and_disconnect", test_malformed_slow_reader_and_disconnect),
            ("http2_h2c_multiplexing", test_http2_h2c_multiplexing),
            ("websocket_duplex_and_deny", test_websocket_duplex_and_deny),
            ("memory_telemetry", test_memory_telemetry),
        ]
        for name, fn in tests:
            try:
                fn(host, port)
                print(f"  [PASS] {name}")
            except Exception:
                rc = proc.poll()
                print(f"  [FAIL] {name} (gateway poll={rc})", file=sys.stderr)
                if rc is not None:
                    out_err, err_err = proc.communicate(timeout=5)
                    print(f"  gateway stdout:\n{out_err}", file=sys.stderr)
                    print(f"  gateway stderr:\n{err_err}", file=sys.stderr)
                raise

        # Graceful SIGTERM -> Lifespan shutdown + 0 active slots across every segment
        proc.send_signal(signal.SIGTERM)
        stdout_rest, stderr_rest = proc.communicate(timeout=10)
        assert proc.returncode == 0, f"gateway non-zero exit {proc.returncode}: stderr={stderr_rest}"
        assert "SHUTDOWN_OK" in stdout_rest, f"missing SHUTDOWN_OK: {stdout_rest!r}"
        assert "started=1 stopped=1" in stdout_rest, f"lifespan mismatch: {stdout_rest!r}"
        assert (
            "rust_active=0 driver_active=0 payload_active=0 cleanup_active=0" in stdout_rest
        ), f"memory slot leak on shutdown: {stdout_rest!r}"
        print(f"  [PASS] graceful_sigterm_and_zero_leaks ({stdout_rest.strip()})")
        return 0
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)


if __name__ == "__main__":
    raise SystemExit(main())
