#![allow(
    clippy::print_stdout,
    clippy::print_stderr,
    clippy::too_many_lines,
    clippy::cast_precision_loss,
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss
)]

//! Workspace-native `--release` Rust benchmark harness driving live Mojo ASGI `gateway` binaries
//! across HTTP/1.1 Keep-Alive, HTTP/2 (`h2c`) Multiplexed Streams, and WebSocket Duplex Echo,
//! with optional side-by-side comparison and Markdown report generation (`--report`).
//!
//! Uses only workspace-cached crates (`tokio`, `hyper`, `hyper-util`, `tokio-tungstenite`).
//!
//! ```text
//! cargo run --release --offline --manifest-path mpkgs/asgi/rust/Cargo.toml --example asgi_bench -- \
//!   --binary mpkgs/asgi/zig-out/bin/gateway-debug \
//!   --compare-binary mpkgs/asgi/zig-out/bin/gateway-release \
//!   --reqs 4000 --concurrency 8 --ws-msgs 500 --uncontended-reqs 1000 \
//!   --report mpkgs/asgi/docs/benchmarks/README.md
//! ```

use bytes::Bytes;
use futures_util::{SinkExt, StreamExt};
use http_body_util::{BodyExt, Empty, Full};
use std::fmt::Write as _;
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};
use tungstenite::Message;

struct BenchConfig {
    binary: String,
    label: Option<String>,
    compare_binary: Option<String>,
    compare_label: Option<String>,
    report_path: Option<String>,
    reqs: usize,
    concurrency: usize,
    ws_msgs: usize,
    uncontended_reqs: usize,
    workers: usize,
    max_conns: usize,
    max_reqs: usize,
}

struct SuiteRun {
    label: String,
    binary: String,
    binary_bytes: u64,
    concurrency: usize,
    reqs: usize,
    ws_msgs: usize,
    results: Vec<LatencySummary>,
    peak_rss_kb: usize,
    total_elapsed: f64,
    last_teardown: String,
}

struct LatencySummary {
    name: &'static str,
    completed: usize,
    ok_200: usize,
    busy_503: usize,
    err_500: usize,
    other: usize,
    elapsed_secs: f64,
    rps: f64,
    p50_us: f64,
    p90_us: f64,
    p95_us: f64,
    p99_us: f64,
    p999_us: f64,
}

fn percentile_us(sorted_us: &[u64], p: f64) -> f64 {
    if sorted_us.is_empty() {
        return 0.0;
    }
    let idx = (((sorted_us.len() - 1) as f64) * p).round() as usize;
    sorted_us
        .get(idx)
        .copied()
        .or_else(|| sorted_us.last().copied())
        .unwrap_or(0) as f64
}

fn summarize(
    name: &'static str,
    mut latencies_us: Vec<u64>,
    ok_200: usize,
    busy_503: usize,
    err_500: usize,
    other: usize,
    elapsed: Duration,
) -> LatencySummary {
    latencies_us.sort_unstable();
    let completed = ok_200 + busy_503 + err_500 + other;
    let secs = elapsed.as_secs_f64().max(1e-9);
    LatencySummary {
        name,
        completed,
        ok_200,
        busy_503,
        err_500,
        other,
        elapsed_secs: secs,
        rps: (completed as f64) / secs,
        p50_us: percentile_us(&latencies_us, 0.50),
        p90_us: percentile_us(&latencies_us, 0.90),
        p95_us: percentile_us(&latencies_us, 0.95),
        p99_us: percentile_us(&latencies_us, 0.99),
        p999_us: percentile_us(&latencies_us, 0.999),
    }
}

fn print_summary(s: &LatencySummary) {
    println!(
        "{:<24} | {:>6} reqs | {:>9.1} RPS | p50={:>6.1}us p90={:>6.1}us p95={:>6.1}us p99={:>6.1}us p99.9={:>7.1}us | 200={} 503={} 500={} other={}",
        s.name,
        s.completed,
        s.rps,
        s.p50_us,
        s.p90_us,
        s.p95_us,
        s.p99_us,
        s.p999_us,
        s.ok_200,
        s.busy_503,
        s.err_500,
        s.other,
    );
}

fn read_rss_kb(pid: u32) -> usize {
    let Ok(out) = Command::new("ps")
        .args(["-o", "rss=", "-p", &pid.to_string()])
        .output()
    else {
        return 0;
    };
    String::from_utf8_lossy(&out.stdout)
        .trim()
        .parse::<usize>()
        .unwrap_or(0)
}

async fn bench_http1_keepalive(
    port: u16,
    method: &'static str,
    path: &'static str,
    body: Option<Bytes>,
    label: &'static str,
    total_reqs: usize,
    concurrency: usize,
) -> Result<LatencySummary, String> {
    let remaining = Arc::new(AtomicUsize::new(total_reqs));
    let ok_200 = Arc::new(AtomicUsize::new(0));
    let busy_503 = Arc::new(AtomicUsize::new(0));
    let err_500 = Arc::new(AtomicUsize::new(0));
    let other = Arc::new(AtomicUsize::new(0));

    let start = Instant::now();
    let mut handles = Vec::with_capacity(concurrency);
    for _ in 0..concurrency {
        let remaining = Arc::clone(&remaining);
        let ok_200 = Arc::clone(&ok_200);
        let busy_503 = Arc::clone(&busy_503);
        let err_500 = Arc::clone(&err_500);
        let other = Arc::clone(&other);
        let body = body.clone();
        handles.push(tokio::spawn(async move {
            let mut local_lat = Vec::with_capacity(total_reqs / concurrency.max(1) + 16);
            let mut sender_opt: Option<(
                hyper::client::conn::http1::SendRequest<Full<Bytes>>,
                tokio::task::JoinHandle<()>,
            )> = None;

            while remaining
                .try_update(Ordering::AcqRel, Ordering::Acquire, |n| n.checked_sub(1))
                .is_ok()
            {
                if sender_opt.is_none() {
                    let Ok(stream) = tokio::net::TcpStream::connect(("127.0.0.1", port)).await
                    else {
                        other.fetch_add(1, Ordering::AcqRel);
                        continue;
                    };
                    let _ = stream.set_nodelay(true);
                    let Ok((sender, conn)) =
                        hyper::client::conn::http1::handshake(hyper_util::rt::TokioIo::new(stream))
                            .await
                    else {
                        other.fetch_add(1, Ordering::AcqRel);
                        continue;
                    };
                    let task = tokio::spawn(async move {
                        let _ = conn.await;
                    });
                    sender_opt = Some((sender, task));
                }

                let t0 = Instant::now();
                let mut drop_conn = false;
                if let Some((sender, _)) = sender_opt.as_mut() {
                    if sender.ready().await.is_err() {
                        drop_conn = true;
                        other.fetch_add(1, Ordering::AcqRel);
                    } else if let Ok(req) = http::Request::builder()
                        .method(method)
                        .uri(path)
                        .header("host", "localhost")
                        .body(Full::new(body.clone().unwrap_or_default()))
                    {
                        if let Ok(resp) = sender.send_request(req).await {
                            let st = resp.status().as_u16();
                            let _ = resp.into_body().collect().await;
                            let us = t0.elapsed().as_micros() as u64;
                            local_lat.push(us);
                            match st {
                                200 => {
                                    ok_200.fetch_add(1, Ordering::AcqRel);
                                }
                                503 => {
                                    busy_503.fetch_add(1, Ordering::AcqRel);
                                }
                                500 => {
                                    err_500.fetch_add(1, Ordering::AcqRel);
                                }
                                _ => {
                                    other.fetch_add(1, Ordering::AcqRel);
                                }
                            }
                        } else {
                            other.fetch_add(1, Ordering::AcqRel);
                            drop_conn = true;
                        }
                    }
                }
                if drop_conn && let Some((sender, task)) = sender_opt.take() {
                    drop(sender);
                    task.abort();
                }
            }
            if let Some((sender, task)) = sender_opt.take() {
                drop(sender);
                task.abort();
            }
            local_lat
        }));
    }

    let mut all_lat = Vec::with_capacity(total_reqs);
    for h in handles {
        let worker_lat = h.await.map_err(|e| format!("http1 worker join: {e}"))?;
        all_lat.extend(worker_lat);
    }
    Ok(summarize(
        label,
        all_lat,
        ok_200.load(Ordering::Acquire),
        busy_503.load(Ordering::Acquire),
        err_500.load(Ordering::Acquire),
        other.load(Ordering::Acquire),
        start.elapsed(),
    ))
}

async fn bench_h2c_multiplex(
    port: u16,
    path: &'static str,
    label: &'static str,
    total_reqs: usize,
    conns: usize,
    streams_per_conn: usize,
) -> Result<LatencySummary, String> {
    let remaining = Arc::new(AtomicUsize::new(total_reqs));
    let ok_200 = Arc::new(AtomicUsize::new(0));
    let busy_503 = Arc::new(AtomicUsize::new(0));
    let err_500 = Arc::new(AtomicUsize::new(0));
    let other = Arc::new(AtomicUsize::new(0));

    let start = Instant::now();
    let mut handles = Vec::new();
    for _ in 0..conns {
        let tcp = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| format!("h2 connect: {e}"))?;
        let _ = tcp.set_nodelay(true);
        let (sender, conn) = hyper::client::conn::http2::handshake(
            hyper_util::rt::TokioExecutor::new(),
            hyper_util::rt::TokioIo::new(tcp),
        )
        .await
        .map_err(|e| format!("h2 handshake: {e}"))?;
        let conn_task = tokio::spawn(async move {
            let _ = conn.await;
        });

        let mut stream_handles = Vec::with_capacity(streams_per_conn);
        for _ in 0..streams_per_conn {
            let mut s = sender.clone();
            let remaining = Arc::clone(&remaining);
            let ok_200 = Arc::clone(&ok_200);
            let busy_503 = Arc::clone(&busy_503);
            let err_500 = Arc::clone(&err_500);
            let other = Arc::clone(&other);
            stream_handles.push(tokio::spawn(async move {
                let mut local_lat = Vec::new();
                while remaining
                    .try_update(Ordering::AcqRel, Ordering::Acquire, |n| n.checked_sub(1))
                    .is_ok()
                {
                    let t0 = Instant::now();
                    let Ok(req) = http::Request::builder()
                        .method("GET")
                        .uri(format!("http://localhost{path}"))
                        .body(Empty::<Bytes>::new())
                    else {
                        other.fetch_add(1, Ordering::AcqRel);
                        continue;
                    };
                    if let Ok(resp) = s.send_request(req).await {
                        let st = resp.status().as_u16();
                        let _ = resp.into_body().collect().await;
                        local_lat.push(t0.elapsed().as_micros() as u64);
                        match st {
                            200 => {
                                ok_200.fetch_add(1, Ordering::AcqRel);
                            }
                            503 => {
                                busy_503.fetch_add(1, Ordering::AcqRel);
                            }
                            500 => {
                                err_500.fetch_add(1, Ordering::AcqRel);
                            }
                            _ => {
                                other.fetch_add(1, Ordering::AcqRel);
                            }
                        }
                    } else {
                        other.fetch_add(1, Ordering::AcqRel);
                        break;
                    }
                }
                local_lat
            }));
        }
        handles.push((sender, conn_task, stream_handles));
    }

    let mut all_lat = Vec::with_capacity(total_reqs);
    for (sender, conn_task, stream_handles) in handles {
        for h in stream_handles {
            let stream_lat = h.await.map_err(|e| format!("h2 stream join: {e}"))?;
            all_lat.extend(stream_lat);
        }
        drop(sender);
        conn_task.abort();
    }
    Ok(summarize(
        label,
        all_lat,
        ok_200.load(Ordering::Acquire),
        busy_503.load(Ordering::Acquire),
        err_500.load(Ordering::Acquire),
        other.load(Ordering::Acquire),
        start.elapsed(),
    ))
}

async fn bench_ws_echo(port: u16, total_msgs: usize) -> Result<LatencySummary, String> {
    let mut ws_opt = None;
    let mut last_err = String::new();
    for attempt in 0..8u64 {
        let req = http::Request::builder()
            .uri(format!("ws://127.0.0.1:{port}/ws"))
            .header("host", format!("127.0.0.1:{port}"))
            .header("connection", "Upgrade")
            .header("upgrade", "websocket")
            .header("sec-websocket-version", "13")
            .header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
            .header("sec-websocket-protocol", "chat.v1")
            .body(())
            .map_err(|e| e.to_string())?;
        let tcp = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| format!("ws connect: {e}"))?;
        let _ = tcp.set_nodelay(true);
        match tokio_tungstenite::client_async(req, tcp).await {
            Ok((ws, _)) => {
                ws_opt = Some(ws);
                break;
            }
            Err(tungstenite::Error::Http(resp))
                if resp.status() == http::StatusCode::SERVICE_UNAVAILABLE =>
            {
                last_err = format!("HTTP {}", resp.status());
                tokio::time::sleep(Duration::from_millis(5 * (attempt + 1))).await;
            }
            Err(e) => return Err(format!("ws handshake: {e}")),
        }
    }
    let mut ws = ws_opt.ok_or_else(|| format!("ws handshake failed after retries: {last_err}"))?;

    let mut latencies = Vec::with_capacity(total_msgs);
    let mut ok = 0usize;
    let mut other = 0usize;
    let start = Instant::now();
    for i in 0..total_msgs {
        let t0 = Instant::now();
        let res = if i % 2 == 0 {
            ws.send(Message::Text("bench-ping-utf8-🦀".into())).await
        } else {
            ws.send(Message::Binary(Bytes::from_static(
                b"bench-bin-payload-123456",
            )))
            .await
        };
        if res.is_err() {
            other += 1;
            break;
        }
        if let Some(Ok(Message::Text(_) | Message::Binary(_))) = ws.next().await {
            latencies.push(t0.elapsed().as_micros() as u64);
            ok += 1;
        } else {
            other += 1;
            break;
        }
    }
    let _ = ws.close(None).await;
    Ok(summarize(
        "WS duplex /ws",
        latencies,
        ok,
        0,
        0,
        other,
        start.elapsed(),
    ))
}

fn parse_args() -> BenchConfig {
    let mut cfg = BenchConfig {
        binary: "mpkgs/asgi/zig-out/bin/gateway".into(),
        label: None,
        compare_binary: None,
        compare_label: None,
        report_path: None,
        reqs: 4000,
        concurrency: 8,
        ws_msgs: 500,
        uncontended_reqs: 0,
        workers: 2,
        max_conns: 32,
        max_reqs: 16,
    };
    let args: Vec<String> = std::env::args().collect();
    let mut i = 1;
    while i < args.len() {
        let flag = args.get(i).map_or("", String::as_str);
        let next = args.get(i + 1).map(String::as_str);
        match (flag, next) {
            ("--binary", Some(v)) => {
                v.clone_into(&mut cfg.binary);
                i += 2;
            }
            ("--label", Some(v)) => {
                cfg.label = Some(v.to_owned());
                i += 2;
            }
            ("--compare-binary", Some(v)) => {
                cfg.compare_binary = Some(v.to_owned());
                i += 2;
            }
            ("--compare-label", Some(v)) => {
                cfg.compare_label = Some(v.to_owned());
                i += 2;
            }
            ("--report", Some(v)) => {
                cfg.report_path = Some(v.to_owned());
                i += 2;
            }
            ("--reqs", Some(v)) => {
                if let Ok(n) = v.parse() {
                    cfg.reqs = n;
                }
                i += 2;
            }
            ("--concurrency", Some(v)) => {
                if let Ok(n) = v.parse() {
                    cfg.concurrency = n;
                }
                i += 2;
            }
            ("--ws-msgs", Some(v)) => {
                if let Ok(n) = v.parse() {
                    cfg.ws_msgs = n;
                }
                i += 2;
            }
            ("--uncontended-reqs", Some(v)) => {
                if let Ok(n) = v.parse() {
                    cfg.uncontended_reqs = n;
                }
                i += 2;
            }
            ("--workers", Some(v)) => {
                if let Ok(n) = v.parse() {
                    cfg.workers = n;
                }
                i += 2;
            }
            ("--max-conns", Some(v)) => {
                if let Ok(n) = v.parse() {
                    cfg.max_conns = n;
                }
                i += 2;
            }
            ("--max-reqs", Some(v)) => {
                if let Ok(n) = v.parse() {
                    cfg.max_reqs = n;
                }
                i += 2;
            }
            _ => i += 1,
        }
    }
    cfg
}

fn infer_label(binary: &str) -> String {
    let lower = binary.to_ascii_lowercase();
    if lower.contains("release") {
        "ReleaseFast (`-O3` / `--release`)".to_owned()
    } else if lower.contains("debug") {
        "Debug (`-O0` / `dev`)".to_owned()
    } else {
        Path::new(binary)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(binary)
            .to_owned()
    }
}

fn file_size_bytes(path: &str) -> u64 {
    std::fs::metadata(path).map_or(0, |m| m.len())
}

fn utc_timestamp() -> String {
    Command::new("date")
        .args(["-u", "+%Y-%m-%d %H:%M:%S UTC"])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map_or_else(
            || "unknown".to_owned(),
            |o| String::from_utf8_lossy(&o.stdout).trim().to_owned(),
        )
}

fn with_fresh_gateway<F, Fut>(
    binary: &str,
    cfg: &BenchConfig,
    rt: &tokio::runtime::Runtime,
    run: F,
) -> Result<(LatencySummary, usize, String), String>
where
    F: FnOnce(u16) -> Fut,
    Fut: std::future::Future<Output = Result<LatencySummary, String>>,
{
    let mut child = Command::new(binary)
        .args([
            "--bind",
            "127.0.0.1:0",
            "--max-conns",
            &cfg.max_conns.to_string(),
            "--max-reqs",
            &cfg.max_reqs.to_string(),
            "--workers",
            &cfg.workers.to_string(),
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .map_err(|e| format!("failed to spawn {binary}: {e}"))?;

    let pid = child.id();
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| "missing child stdout".to_owned())?;
    let mut reader = BufReader::new(stdout);
    let mut ready_line = String::new();
    reader
        .read_line(&mut ready_line)
        .map_err(|e| format!("read READY: {e}"))?;
    let addr_str = ready_line
        .trim()
        .strip_prefix("READY ")
        .ok_or_else(|| format!("expected READY line, got: {ready_line:?}"))?;
    let port: u16 = addr_str
        .rsplit(':')
        .next()
        .and_then(|p| p.parse().ok())
        .ok_or_else(|| format!("invalid READY port in {addr_str:?}"))?;

    let bench_res = rt.block_on(async {
        let _ = bench_http1_keepalive(port, "GET", "/health", None, "warmup", 100, 2).await?;
        let summary = run(port).await?;
        let rss_kb = read_rss_kb(pid);
        Ok::<_, String>((summary, rss_kb))
    });

    #[cfg(unix)]
    {
        let _ = Command::new("kill")
            .args(["-TERM", &pid.to_string()])
            .status();
    }
    let mut shut_line = String::new();
    let _ = reader.read_line(&mut shut_line);
    let _ = child.wait().map_err(|e| format!("wait child: {e}"))?;

    let (summary, rss_kb) = bench_res?;
    if !shut_line.contains("SHUTDOWN_OK")
        || !shut_line.contains("rust_active=0")
        || !shut_line.contains("driver_active=0")
        || !shut_line.contains("payload_active=0")
        || !shut_line.contains("cleanup_active=0")
    {
        return Err(format!(
            "teardown leak or missing SHUTDOWN_OK for {}: {shut_line:?}",
            summary.name
        ));
    }
    Ok((summary, rss_kb, shut_line.trim().to_owned()))
}

fn run_suite(
    binary: &str,
    label: String,
    cfg: &BenchConfig,
    reqs: usize,
    concurrency: usize,
    ws_msgs: usize,
    rt: &tokio::runtime::Runtime,
) -> Result<SuiteRun, String> {
    println!(
        "=== ASGI Benchmark: binary={binary} workers={} conc={concurrency} reqs={reqs} ws_msgs={ws_msgs} ===",
        cfg.workers
    );

    let mut peak_rss_kb = 0usize;
    let mut total_elapsed = 0.0f64;
    let mut results = Vec::with_capacity(7);

    let (s1, rss, _) = with_fresh_gateway(binary, cfg, rt, |port| {
        bench_http1_keepalive(
            port,
            "GET",
            "/health",
            None,
            "HTTP/1.1 KA /health",
            reqs,
            concurrency,
        )
    })?;
    print_summary(&s1);
    peak_rss_kb = peak_rss_kb.max(rss);
    total_elapsed += s1.elapsed_secs;
    results.push(s1);

    let (s2, rss, _) = with_fresh_gateway(binary, cfg, rt, |port| {
        bench_http1_keepalive(
            port,
            "GET",
            "/owned",
            None,
            "HTTP/1.1 KA /owned",
            reqs,
            concurrency,
        )
    })?;
    print_summary(&s2);
    peak_rss_kb = peak_rss_kb.max(rss);
    total_elapsed += s2.elapsed_secs;
    results.push(s2);

    let (s3, rss, _) = with_fresh_gateway(binary, cfg, rt, |port| {
        bench_http1_keepalive(
            port,
            "GET",
            "/ext",
            None,
            "HTTP/1.1 KA /ext",
            reqs,
            concurrency,
        )
    })?;
    print_summary(&s3);
    peak_rss_kb = peak_rss_kb.max(rss);
    total_elapsed += s3.elapsed_secs;
    results.push(s3);

    let echo_body = Bytes::from(vec![b'x'; 1024]);
    let (s_echo, rss, _) = with_fresh_gateway(binary, cfg, rt, |port| {
        bench_http1_keepalive(
            port,
            "POST",
            "/echo",
            Some(echo_body),
            "HTTP/1.1 KA /echo 1KB",
            (reqs / 4).max(200),
            concurrency,
        )
    })?;
    print_summary(&s_echo);
    peak_rss_kb = peak_rss_kb.max(rss);
    total_elapsed += s_echo.elapsed_secs;
    results.push(s_echo);

    let (s_cpu, rss, _) = with_fresh_gateway(binary, cfg, rt, |port| {
        bench_http1_keepalive(
            port,
            "GET",
            "/cpu",
            None,
            "HTTP/1.1 KA /cpu",
            (reqs / 16).max(64),
            concurrency.min(8),
        )
    })?;
    print_summary(&s_cpu);
    peak_rss_kb = peak_rss_kb.max(rss);
    total_elapsed += s_cpu.elapsed_secs;
    results.push(s_cpu);

    let (s4, rss, _) = with_fresh_gateway(binary, cfg, rt, |port| {
        bench_h2c_multiplex(
            port,
            "/health",
            "HTTP/2 h2c /health",
            reqs,
            4,
            (concurrency / 4).max(1),
        )
    })?;
    print_summary(&s4);
    peak_rss_kb = peak_rss_kb.max(rss);
    total_elapsed += s4.elapsed_secs;
    results.push(s4);

    let (s5, rss, last_teardown) =
        with_fresh_gateway(binary, cfg, rt, |port| bench_ws_echo(port, ws_msgs))?;
    print_summary(&s5);
    peak_rss_kb = peak_rss_kb.max(rss);
    total_elapsed += s5.elapsed_secs;
    results.push(s5);

    println!(
        "Peak RSS={:.1} MB | total_elapsed={total_elapsed:.2}s | all 7 workloads verified 0-leak teardown (last: {last_teardown})",
        (peak_rss_kb as f64) / 1024.0
    );

    Ok(SuiteRun {
        label,
        binary: binary.to_owned(),
        binary_bytes: file_size_bytes(binary),
        concurrency,
        reqs,
        ws_msgs,
        results,
        peak_rss_kb,
        total_elapsed,
        last_teardown,
    })
}

fn format_mb(bytes: u64) -> String {
    format!("{:.1} MB", (bytes as f64) / (1024.0 * 1024.0))
}

fn append_single_table(md: &mut String, run: &SuiteRun) {
    let _ = writeln!(
        md,
        "### {} — Concurrency `{}`, `{}` reqs/HTTP workload, `{}` WS frames\n",
        run.label, run.concurrency, run.reqs, run.ws_msgs
    );
    let _ = writeln!(
        md,
        "| Workload | Reqs | RPS | p50 (µs) | p90 (µs) | p95 (µs) | p99 (µs) | p99.9 (µs) | 200 | 503 | 500 | Other |"
    );
    let _ = writeln!(
        md,
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|"
    );
    for s in &run.results {
        let _ = writeln!(
            md,
            "| `{}` | {} | {:.1} | {:.1} | {:.1} | {:.1} | {:.1} | {:.1} | {} | {} | {} | {} |",
            s.name,
            s.completed,
            s.rps,
            s.p50_us,
            s.p90_us,
            s.p95_us,
            s.p99_us,
            s.p999_us,
            s.ok_200,
            s.busy_503,
            s.err_500,
            s.other
        );
    }
    let _ = writeln!(
        md,
        "\n- **Peak RSS:** `{:.1} MB` | **Total elapsed:** `{:.2}s` | **Binary size:** `{}`",
        (run.peak_rss_kb as f64) / 1024.0,
        run.total_elapsed,
        format_mb(run.binary_bytes)
    );
    let _ = writeln!(
        md,
        "- **Teardown verification:** All 7 isolated workloads exited cleanly with `0` active slots across every segment (last: `{}`).\n",
        run.last_teardown
    );
}

fn append_comparison_table(md: &mut String, base: &SuiteRun, opt: &SuiteRun, heading: &str) {
    let _ = writeln!(md, "### {heading}\n");
    let _ = writeln!(
        md,
        "| Workload | {} RPS | {} RPS | Speedup | {} p50 (µs) | {} p50 (µs) | {} p99 (µs) | {} p99 (µs) | 200 / 503 / 500 (opt) |",
        base.label, opt.label, base.label, opt.label, base.label, opt.label
    );
    let _ = writeln!(md, "|---|---:|---:|---:|---:|---:|---:|---:|---:|");
    for (b, o) in base.results.iter().zip(opt.results.iter()) {
        let speedup = if b.rps > 0.0 { o.rps / b.rps } else { 0.0 };
        let _ = writeln!(
            md,
            "| `{}` | {:.1} | **{:.1}** | **{:.2}x** | {:.1} | **{:.1}** | {:.1} | {:.1} | {} / {} / {} |",
            o.name,
            b.rps,
            o.rps,
            speedup,
            b.p50_us,
            o.p50_us,
            b.p99_us,
            o.p99_us,
            o.ok_200,
            o.busy_503,
            o.err_500
        );
    }
    let total_speedup = if opt.total_elapsed > 0.0 {
        base.total_elapsed / opt.total_elapsed
    } else {
        0.0
    };
    let _ = writeln!(
        md,
        "| **Suite Total / Peak RSS** | `{:.2}s` / `{:.1} MB` | **`{:.2}s` / `{:.1} MB`** | **{:.2}x** | — | — | — | — | 7/7 0-leak `SIGTERM` |\n",
        base.total_elapsed,
        (base.peak_rss_kb as f64) / 1024.0,
        opt.total_elapsed,
        (opt.peak_rss_kb as f64) / 1024.0,
        total_speedup
    );
}

fn write_markdown_report(
    report_path: &str,
    cfg: &BenchConfig,
    primary: &SuiteRun,
    compare: Option<&SuiteRun>,
    uncontended_primary: Option<&SuiteRun>,
    uncontended_compare: Option<&SuiteRun>,
) -> Result<(), String> {
    let mut md = String::with_capacity(8192);
    let cores = std::thread::available_parallelism().map_or(0, std::num::NonZeroUsize::get);
    let ts = utc_timestamp();

    let _ = writeln!(md, "# `mpkgs/asgi` Benchmark Report\n");
    let _ = writeln!(
        md,
        "> Generated automatically by `mpkgs/asgi/rust/examples/asgi_bench.rs` via `pixi run bench-report`.\n"
    );
    let _ = writeln!(md, "## Run Environment & Configuration\n");
    let _ = writeln!(md, "| Parameter | Value |");
    let _ = writeln!(md, "|---|---|");
    let _ = writeln!(md, "| Timestamp | `{ts}` |");
    let _ = writeln!(
        md,
        "| Platform / CPUs | `{}-{}` ({cores} logical CPUs) |",
        std::env::consts::OS,
        std::env::consts::ARCH
    );
    let _ = writeln!(
        md,
        "| Gateway flags | `--workers {} --max-conns {} --max-reqs {}` |",
        cfg.workers, cfg.max_conns, cfg.max_reqs
    );
    let _ = writeln!(
        md,
        "| Primary binary | `{}` ({}) |",
        primary.binary,
        format_mb(primary.binary_bytes)
    );
    if let Some(cmp) = compare {
        let _ = writeln!(
            md,
            "| Comparison binary | `{}` ({}) |",
            cmp.binary,
            format_mb(cmp.binary_bytes)
        );
    }
    let debug_archive = [
        "rust/target/debug/libasgi_server.a",
        "mpkgs/asgi/rust/target/debug/libasgi_server.a",
    ]
    .iter()
    .map(|p| file_size_bytes(p))
    .find(|&sz| sz > 0)
    .unwrap_or(0);
    let release_archive = [
        "rust/target/release/libasgi_server.a",
        "mpkgs/asgi/rust/target/release/libasgi_server.a",
    ]
    .iter()
    .map(|p| file_size_bytes(p))
    .find(|&sz| sz > 0)
    .unwrap_or(0);
    if debug_archive > 0 && release_archive > 0 {
        let _ = writeln!(
            md,
            "| Static archive `libasgi_server.a` | Debug `{}` -> ReleaseFast `{}` ({:.2}x smaller) |",
            format_mb(debug_archive),
            format_mb(release_archive),
            (debug_archive as f64) / (release_archive as f64)
        );
    }
    let _ = writeln!(
        md,
        "| Isolation & Teardown | Fresh `gateway` instance per workload; 100-req warmup; `SIGTERM` 0-leak `SHUTDOWN_OK` verified after every workload |\n"
    );

    let _ = writeln!(md, "## Benchmark Results\n");
    if let Some(cmp) = compare {
        append_comparison_table(
            &mut md,
            primary,
            cmp,
            &format!(
                "Side-by-Side Concurrent Throughput (`--concurrency {}`, `--reqs {}`, `--ws-msgs {}`)",
                cfg.concurrency, cfg.reqs, cfg.ws_msgs
            ),
        );
        if let (Some(u_base), Some(u_opt)) = (uncontended_primary, uncontended_compare) {
            append_comparison_table(
                &mut md,
                u_base,
                u_opt,
                &format!(
                    "Side-by-Side Uncontended Latency (`--concurrency 1`, `--reqs {}`, `--ws-msgs {}`)",
                    u_base.reqs, u_base.ws_msgs
                ),
            );
        }
        let _ = writeln!(md, "## Detailed Percentile Breakdowns\n");
        append_single_table(&mut md, primary);
        append_single_table(&mut md, cmp);
        if let Some(u_opt) = uncontended_compare {
            append_single_table(&mut md, u_opt);
        }
    } else {
        append_single_table(&mut md, primary);
        if let Some(u_base) = uncontended_primary {
            append_single_table(&mut md, u_base);
        }
    }

    let _ = writeln!(md, "## Methodology & Architecture Notes\n");
    let _ = writeln!(
        md,
        "- **Workloads:** `/health` (1-FFI `fast_sync` static reply), `/owned` (1-FFI `fast_sync` zero-copy Mojo `AsgiPayloadSegment` -> `Bytes::from_owner`), `/ext` (1-FFI `fast_sync` reading Rust `AsgiExtensionHook` scope projection), `/echo` (async full-duplex streaming 1 KB POST via `Effect` + `AsgiForeignBytes`), `/cpu` (off-loop `asgi_tokio_blocking` 250k-iteration FNV-1a workload), `HTTP/2 h2c /health` (4 multiplexed HTTP/2 connections), and `WS duplex /ws` (RFC 6455 alternating UTF-8 text & binary echo)."
    );
    let _ = writeln!(
        md,
        "- **Architecture Notes:** HTTP workloads execute through `crates/effect_server::PreparedServer`'s hookless direct fast-dispatch path (zero per-request bridge fibers/watch channels), O(1) rotating-cursor per-slot nonblocking prepared registries (zero global registry locks), and `crates/effect`'s O(1) ping-pong scope drain and thread-local destruction queues, bridged into Mojo via 1-FFI `fast_sync` (`BorrowedScope` + `AsgiQuickReply`) for synchronous routes and full `Effect[A, E, R]` streaming/off-loop primitives for `/echo`, `/cpu`, and WebSocket `/ws`."
    );
    let _ = writeln!(
        md,
        "- **Regenerating this report:** Run `pixi run bench-report` from `mpkgs/asgi/` (or `pixi run --manifest-path mpkgs/asgi/pixi.toml bench-report` from the repository root).\n"
    );

    let path = Path::new(report_path);
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("create report dir {}: {e}", parent.display()))?;
    }
    std::fs::write(path, md).map_err(|e| format!("write report {}: {e}", path.display()))?;
    println!("Wrote benchmark Markdown report to {report_path}");
    Ok(())
}

fn main() -> Result<(), String> {
    let cfg = parse_args();
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;

    let primary_label = cfg
        .label
        .clone()
        .unwrap_or_else(|| infer_label(&cfg.binary));
    let primary = run_suite(
        &cfg.binary,
        primary_label.clone(),
        &cfg,
        cfg.reqs,
        cfg.concurrency,
        cfg.ws_msgs,
        &rt,
    )?;

    let compare = if let Some(ref cmp_bin) = cfg.compare_binary {
        let cmp_label = cfg
            .compare_label
            .clone()
            .unwrap_or_else(|| infer_label(cmp_bin));
        Some(run_suite(
            cmp_bin,
            cmp_label,
            &cfg,
            cfg.reqs,
            cfg.concurrency,
            cfg.ws_msgs,
            &rt,
        )?)
    } else {
        None
    };

    let (uncontended_primary, uncontended_compare) = if cfg.uncontended_reqs > 0 {
        let u1 = run_suite(
            &cfg.binary,
            primary_label,
            &cfg,
            cfg.uncontended_reqs,
            1,
            cfg.ws_msgs,
            &rt,
        )?;
        let u2 = if let Some(ref cmp_bin) = cfg.compare_binary {
            let cmp_label = cfg
                .compare_label
                .clone()
                .unwrap_or_else(|| infer_label(cmp_bin));
            Some(run_suite(
                cmp_bin,
                cmp_label,
                &cfg,
                cfg.uncontended_reqs,
                1,
                cfg.ws_msgs,
                &rt,
            )?)
        } else {
            None
        };
        (Some(u1), u2)
    } else {
        (None, None)
    };

    if let Some(ref report_path) = cfg.report_path {
        write_markdown_report(
            report_path,
            &cfg,
            &primary,
            compare.as_ref(),
            uncontended_primary.as_ref(),
            uncontended_compare.as_ref(),
        )?;
    }

    Ok(())
}
