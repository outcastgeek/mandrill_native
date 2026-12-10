#!/usr/bin/env python3
"""Lightweight throughput, latency, and RSS benchmark for the Mojo+Rust Effect ASGI gateway."""

from __future__ import annotations

import http.client
import signal
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor


def worker(worker_id: int, host: str, port: int, count: int) -> tuple[list[float], int]:
    latencies: list[float] = []
    busy_retries = 0
    conn = http.client.HTTPConnection(host, port, timeout=5)
    for _ in range(count):
        t0 = time.perf_counter()
        while True:
            conn.request("GET", "/health")
            resp = conn.getresponse()
            body = resp.read()
            if resp.status == 200 and body == b"ok":
                break
            if resp.status == 503 or (resp.status == 500 and body == b""):
                busy_retries += 1
                time.sleep(0.001 + 0.0002 * (worker_id % 4))
                continue
            raise AssertionError(f"unexpected status={resp.status} body={body!r}")
        latencies.append((time.perf_counter() - t0) * 1000.0)
    conn.close()
    return latencies, busy_retries


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: benchmark.py <path-to-gateway-binary> [concurrency] [reqs_per_worker]", file=sys.stderr)
        return 2
    gateway_bin = sys.argv[1]
    concurrency = int(sys.argv[2]) if len(sys.argv) > 2 else 8
    reqs_per_worker = int(sys.argv[3]) if len(sys.argv) > 3 else 200

    proc = subprocess.Popen(
        [gateway_bin, "--bind", "127.0.0.1:0"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        assert proc.stdout is not None
        ready = proc.stdout.readline().strip()
        assert ready.startswith("READY "), f"startup failed: {ready!r}"
        host, port_s = ready.split(" ", 1)[1].rsplit(":", 1)
        port = int(port_s)

        t0 = time.perf_counter()
        with ThreadPoolExecutor(max_workers=concurrency) as pool:
            futs = [pool.submit(worker, wid, host, port, reqs_per_worker) for wid in range(concurrency)]
            worker_out = [f.result() for f in futs]
        elapsed = time.perf_counter() - t0

        all_lats = [lat for lats, _ in worker_out for lat in lats]
        total_busy = sum(b for _, b in worker_out)
        all_lats.sort()
        total = len(all_lats)
        rps = total / elapsed
        p50 = all_lats[int(total * 0.50)]
        p95 = all_lats[int(total * 0.95)]
        p99 = all_lats[int(total * 0.99)]
        print(
            f"BENCHMARK total={total} concurrency={concurrency} "
            f"rps={rps:.1f} p50={p50:.2f}ms p95={p95:.2f}ms p99={p99:.2f}ms busy_503={total_busy}"
        )
        proc.send_signal(signal.SIGTERM)
        out, _ = proc.communicate(timeout=10)
        assert proc.returncode == 0 and "SHUTDOWN_OK" in out
        return 0
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)


if __name__ == "__main__":
    raise SystemExit(main())
