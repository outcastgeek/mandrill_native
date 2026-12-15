//! Native callback and HTTP compression coverage under one bounded process allocator.
use effect::memory::{
    Bytes, Memory, MemoryPlan, MemoryPolicy, Partition, ProgramAllocator, RegionId, StaticBootstrap,
};
use std::mem::MaybeUninit;
static BOOTSTRAP: StaticBootstrap<65536> = StaticBootstrap::new();
#[global_allocator]
static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
const BACKING_BYTES: usize = 24 * 1024 * 1024;
static mut BACKING: [MaybeUninit<u8>; BACKING_BYTES] = [MaybeUninit::uninit(); BACKING_BYTES];
const REGION: RegionId = RegionId(0);
struct Environment {
    /// Prepared program allocator memory retained by the fixture environment.
    memory: Memory<'static>,
}
fn baseline(environment: &Environment, expected: Bytes) -> Result<(), &'static str> {
    if environment
        .memory
        .usage(REGION)
        .map_err(|_| "usage unavailable")?
        .active_backing
        == expected
    {
        Ok(())
    } else {
        Err("native owners did not restore region baseline")
    }
}
#[allow(clippy::too_many_lines, clippy::large_stack_arrays)]
fn main() -> Result<(), &'static str> {
    // Full reservation includes BACKING_BYTES plus entire bootstrap and adapter
    // objects. Fixed arrays below use the separately attributed thread stack.
    let partitions = [Partition {
        id: REGION,
        capacity: Bytes::new(BACKING_BYTES),
    }];
    let plan = MemoryPlan::new(Bytes::new(BACKING_BYTES), &partitions)
        .map_err(|_| "invalid plan")?
        .policy(MemoryPolicy::BoundedAllocation)
        .metadata(REGION)
        .map_err(|_| "invalid metadata")?
        .alignment(4096)
        .map_err(|_| "invalid alignment")?;
    // SAFETY: main exclusively borrows static bytes once; backing is never reused.
    let backing = unsafe {
        std::slice::from_raw_parts_mut(
            std::ptr::addr_of_mut!(BACKING).cast::<MaybeUninit<u8>>(),
            BACKING_BYTES,
        )
    };
    let environment = Environment {
        memory: plan
            .prepare_borrowed(backing)
            .map_err(|_| "preparation refused")?
            .seal(),
    };
    GLOBAL
        .activate(&environment.memory, REGION)
        .map_err(|_| "activation refused")?;
    let initial = environment
        .memory
        .usage(REGION)
        .map_err(|_| "usage unavailable")?
        .active_backing;
    // Safe context constructors call the advanced native callback entry points.
    // No Rust output allocation occurs between each counter snapshot and create.
    let before = GLOBAL.usage().allocation_calls;
    let compression = zstd::zstd_safe::CCtx::try_create().ok_or("CCtx refused")?;
    if GLOBAL.usage().allocation_calls <= before {
        return Err("CCtx bypassed adapter");
    }
    let before = GLOBAL.usage().allocation_calls;
    let decompression = zstd::zstd_safe::DCtx::try_create().ok_or("DCtx refused")?;
    if GLOBAL.usage().allocation_calls <= before {
        return Err("DCtx bypassed adapter");
    }
    if environment
        .memory
        .usage(REGION)
        .map_err(|_| "usage unavailable")?
        .active_payload
        .get()
        < compression.sizeof() + decompression.sizeof()
    {
        return Err("native context sizes not charged");
    }
    drop((compression, decompression));
    baseline(&environment, initial)?;
    let input = [b'k'; 16384];
    let mut compressed = [0_u8; 17408];
    let mut restored = [0_u8; 16384];
    let before = GLOBAL.usage().allocation_calls;
    {
        let mut compressor =
            zstd::bulk::Compressor::new(1).map_err(|_| "compressor setup failed")?;
        let written = compressor
            .compress_to_buffer(&input, compressed.as_mut_slice())
            .map_err(|_| "compression failed")?;
        let mut decompressor =
            zstd::bulk::Decompressor::new().map_err(|_| "decompressor setup failed")?;
        let compressed_slice = compressed
            .get(..written)
            .ok_or("compressed output length out of bounds")?;
        let recovered = decompressor
            .decompress_to_buffer(compressed_slice, restored.as_mut_slice())
            .map_err(|_| "decompression failed")?;
        if recovered != input.len() || restored != input {
            return Err("roundtrip changed input");
        }
    }
    if GLOBAL.usage().allocation_calls <= before {
        return Err("roundtrip bypassed adapter");
    }
    baseline(&environment, initial)?;
    // Admit compressor before pressure. The wrapper maps native errors into a
    // heap-backed io::Error/String, so preadmit 8 KiB for that interface.
    let mut compressor = zstd::bulk::Compressor::new(1).map_err(|_| "refusal setup failed")?;
    let usage = environment
        .memory
        .usage(REGION)
        .map_err(|_| "usage unavailable")?;
    let bytes = usage
        .committed
        .get()
        .checked_sub(usage.active_backing.get())
        .and_then(|bytes| bytes.checked_sub(8192 + 256))
        .ok_or("no error headroom")?;
    let pressure = environment
        .memory
        .buffer(REGION, Bytes::new(bytes))
        .map_err(|_| "pressure refused")?;
    let before = GLOBAL.usage().refused_calls;
    let error = compressor
        .compress_to_buffer(&input, compressed.as_mut_slice())
        .err()
        .ok_or("compressor escaped pressure")?;
    if GLOBAL.usage().refused_calls <= before {
        return Err("native refusal not counted");
    }
    if error.kind() != std::io::ErrorKind::Other {
        return Err("unexpected compressor error");
    }
    drop(error);
    drop(compressor);
    drop(pressure);
    baseline(&environment, initial)?;
    // try_create exposes a fallible path unlike infallible Default constructors.
    let usage = environment
        .memory
        .usage(REGION)
        .map_err(|_| "usage unavailable")?;
    let bytes = usage
        .committed
        .get()
        .checked_sub(usage.active_backing.get())
        .and_then(|bytes| bytes.checked_sub(256))
        .ok_or("no creation pressure")?;
    let pressure = environment
        .memory
        .buffer(REGION, Bytes::new(bytes))
        .map_err(|_| "creation pressure refused")?;
    let before = GLOBAL.usage().refused_calls;
    if zstd::zstd_safe::CCtx::try_create().is_some() {
        return Err("CCtx escaped pressure");
    }
    if zstd::zstd_safe::DCtx::try_create().is_some() {
        return Err("DCtx escaped pressure");
    }
    if GLOBAL.usage().refused_calls < before + 2 {
        return Err("creation refusals not counted");
    }
    drop(pressure);
    baseline(&environment, initial)?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|_| "HTTP runtime setup failed")?;
    runtime.block_on(http_compression())?;
    #[cfg(feature = "prometheus")]
    prometheus_scrape()?;
    Ok(())
}

#[allow(clippy::too_many_lines)]
async fn http_compression() -> Result<(), &'static str> {
    use axum::{
        Router,
        body::{Body, to_bytes},
        routing::get,
    };
    use http::{HeaderValue, Request, header};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tower::ServiceExt;
    use tower_http::compression::CompressionLayer;

    const INPUT: &[u8] = &[b'k'; 16384];
    let router = Router::new()
        .route("/", get(|| async { INPUT }))
        .layer(CompressionLayer::new());
    for encoding in ["zstd", "br", "deflate"] {
        let before = GLOBAL.usage().allocation_calls;
        let response = router
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/")
                    .header(header::ACCEPT_ENCODING, HeaderValue::from_static(encoding))
                    .body(Body::empty())
                    .map_err(|_| "invalid compression request")?,
            )
            .await
            .map_err(|_| "compression router refused")?;
        if response.headers().get(header::CONTENT_ENCODING)
            != Some(&HeaderValue::from_static(encoding))
        {
            return Err("the requested compression codec was not selected");
        }
        let encoded = to_bytes(response.into_body(), INPUT.len())
            .await
            .map_err(|_| "compressed body exceeds the fixture bound")?;
        if encoded.is_empty() || encoded.len() >= INPUT.len() {
            return Err("body did not compress");
        }
        if GLOBAL.usage().allocation_calls <= before {
            return Err("HTTP compression bypassed the process allocator");
        }
        if encoding == "zstd" {
            let mut decoded = [0; INPUT.len()];
            let size = zstd::bulk::decompress_to_buffer(&encoded, decoded.as_mut_slice())
                .map_err(|_| "HTTP zstd response did not decode")?;
            if size != INPUT.len() || decoded.as_slice() != INPUT {
                return Err("HTTP zstd response changed the source bytes");
            }
        }
    }

    let listener = tokio::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0))
        .await
        .map_err(|_| "HTTP listener bind failed")?;
    let address = listener
        .local_addr()
        .map_err(|_| "HTTP listener address unavailable")?;
    let (stop, stopped) = tokio::sync::oneshot::channel();
    let before = GLOBAL.usage().allocation_calls;
    let serve = async {
        axum::serve(listener, router)
            .with_graceful_shutdown(async {
                let _ = stopped.await;
            })
            .await
            .map_err(|_| "HTTP server failed")
    };
    let request = async {
        let exchange = async {
            let mut stream = tokio::net::TcpStream::connect(address)
                .await
                .map_err(|_| "HTTP client connect failed")?;
            stream.write_all(b"GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nAccept-Encoding: zstd\r\n\r\n")
                .await.map_err(|_| "HTTP request write failed")?;
            let mut response = [0; 4096];
            let mut used = 0;
            while used < response.len() {
                let tail = response
                    .get_mut(used..)
                    .ok_or("HTTP response slice out of bounds")?;
                let read = stream
                    .read(tail)
                    .await
                    .map_err(|_| "HTTP response read failed")?;
                if read == 0 {
                    break;
                }
                used += read;
            }
            let response = response
                .get(..used)
                .ok_or("HTTP response slice out of bounds")?;
            if !response.starts_with(b"HTTP/1.1 200")
                || !response
                    .windows(b"content-encoding: zstd".len())
                    .any(|header| header == b"content-encoding: zstd")
            {
                return Err("HTTP response lost the negotiated codec");
            }
            Ok(())
        };
        let outcome = tokio::time::timeout(std::time::Duration::from_secs(5), exchange).await;
        let _ = stop.send(());
        outcome.map_err(|_| "HTTP exchange did not settle")?
    };
    let (server, response) = tokio::join!(serve, request);
    server?;
    response?;
    if GLOBAL.usage().allocation_calls <= before {
        return Err("HTTP listener and connection bypassed the process allocator");
    }
    Ok(())
}

#[cfg(feature = "prometheus")]
fn prometheus_scrape() -> Result<(), &'static str> {
    use prometheus::{Encoder, IntCounter, Registry, TextEncoder};

    let registry = Registry::new();
    let counter = IntCounter::new("fixture_requests_total", "Requests handled")
        .map_err(|_| "Prometheus counter setup failed")?;
    registry
        .register(Box::new(counter.clone()))
        .map_err(|_| "Prometheus registration failed")?;
    counter.inc();

    let before = GLOBAL.usage().allocation_calls;
    let mut buffer = [0; 4096];
    let mut output = std::io::Cursor::new(buffer.as_mut_slice());
    TextEncoder::new()
        .encode(&registry.gather(), &mut output)
        .map_err(|_| "Prometheus encoding exceeded the output bound")?;
    let written = usize::try_from(output.position()).map_err(|_| "Prometheus length overflow")?;
    let marker = b"fixture_requests_total 1";
    let written_slice = buffer
        .get(..written)
        .ok_or("Prometheus output slice out of bounds")?;
    if !written_slice
        .windows(marker.len())
        .any(|window| window == marker)
    {
        return Err("Prometheus output lost the registered count");
    }
    if GLOBAL.usage().allocation_calls <= before {
        return Err("Prometheus gather and encoding bypassed the process allocator");
    }
    Ok(())
}
