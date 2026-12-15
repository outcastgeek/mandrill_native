//! Finite V05 real transport fixtures reuse the runnable café's provider and DSL assembly.
//! HTTP/2 needs the test-only `hyper/client` feature; no second server or Effect runtime exists.

#![cfg(any(feature = "http1", feature = "http2"))]

use effect::{effect, effect_map_error, effect_sync, effect_try_future, effect_try_sync};
use effect_server::{router, server};
#[path = "../examples/serve_cafe_orders.rs"]
/// Shared café domain and endpoint fixtures used by native HTTP contracts.
pub mod cafe;
use effect::Exit;
#[cfg(feature = "http1")]
use effect_server::RequestCompletion;
use effect_server::{BodyPolicy, HostPolicy, HttpProtocols};
#[cfg(feature = "http1")]
use std::sync::atomic::{AtomicUsize, Ordering};
use std::{num::NonZeroUsize, sync::Arc, time::Duration};

/// Caller-owned fixture policies bound these short responses and the test's graceful shutdown.
const fn policies() -> (BodyPolicy, HostPolicy) {
    (
        BodyPolicy {
            frames: NonZeroUsize::MIN,
            chunk_bytes: NonZeroUsize::MIN.saturating_add(127),
        },
        HostPolicy {
            drain: Duration::from_secs(2),
        },
    )
}
/// Request and upgrade forks retain distinct cancellation groups throughout
/// the native host lifecycle. Cleanup coexists with the upgrade admission.
struct HostFunding {
    execution: effect::PreparedScopedExecution<cafe::CafeError>,
    frames: effect::memory::RunFrames,
    scopes: effect::PreparedScopePool<cafe::CafeError>,
}

impl HostFunding {
    fn prepare() -> Result<Self, Box<dyn std::error::Error>> {
        use effect::memory::{Bytes, MemoryPlan, Partition, RegionId, RunFrames};
        let region = RegionId::named("http-contract-host");
        let capacity = Bytes::new(16 * 1024 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = std::alloc::Layout::from_size_align(16384, 64)?;
        let frames = RunFrames::new(
            memory.frames(region, 128, layout)?,
            memory.frames(region, 384, layout)?,
        )?
        .with_cancellation(&memory, region, 16, 16)?
        .with_child_cancellation_groups(
            &memory,
            region,
            16,
            16,
            NonZeroUsize::MIN.saturating_add(7),
            NonZeroUsize::MIN.saturating_add(3),
        )?;
        let cleanup = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::prepare(&memory, region, 32, 16)?,
            memory.frames(
                region,
                32,
                effect::PreparedCleanupPool::<cafe::CafeError>::frame_layout(),
            )?,
        );
        let panics = effect::PreparedPanicPool::prepare(
            &memory,
            region,
            effect::PreparedPanicConfig {
                slots: 16,
                bytes_per_message: Bytes::new(256),
                overflow: effect::PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let callbacks = memory.frames(region, 32, layout)?;
        let scopes = effect::effect_scope! {
            prepare_pool; memory: memory, metadata: region, scopes: 4,
            limits: effect::PreparedScopeLimits { finalizers: 8, segments: 0 },
            callbacks: callbacks.try_clone()?, cleanup: cleanup, panic_diagnostics: panics,
        }?;
        let execution =
            effect::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
        let _sealed = memory.seal();
        Ok(Self {
            execution,
            frames,
            scopes,
        })
    }
}

/// Each fixture owns one native runtime and SDK originals, reusing the café's existing providers.
/// All scheduled/blocking work drains before those caller-owned native providers shut down.
fn with_cafe<F: std::future::Future<Output = Result<(), Box<dyn std::error::Error>>>>(
    test: impl FnOnce(Arc<cafe::Cafe>, HostFunding) -> F,
) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?,
    );
    let traces = opentelemetry_sdk::trace::SdkTracerProvider::builder().build();
    let metrics = opentelemetry_sdk::metrics::SdkMeterProvider::builder().build();
    let logs = opentelemetry_sdk::logs::SdkLoggerProvider::builder().build();
    let providers = effect_otel::BorrowedProviders::new(&traces, &metrics, &logs);
    // Request/load spans can overlap during cleanup; these fixtures register no metrics.
    let capacity = cafe::cafe_telemetry::TelemetryCapacity {
        active_spans: NonZeroUsize::MIN.saturating_add(7),
        metric_descriptors: NonZeroUsize::MIN,
        series_per_descriptor: NonZeroUsize::MIN,
    };
    let root = cafe::environment(
        runtime.clone(),
        providers?,
        cafe::order_policy(NonZeroUsize::MIN.saturating_add(127)),
        capacity,
    )?;
    let outcome = runtime.block_on(test(root.clone(), HostFunding::prepare()?));
    let drained = runtime.block_on(cafe::drain_providers(&root));
    let logs_closed = logs.shutdown();
    let metrics_closed = metrics.shutdown();
    let traces_closed = traces.shutdown();
    outcome?;
    drained?;
    logs_closed?;
    metrics_closed?;
    traces_closed?;
    Ok(())
}
/// Actual HTTP/1 requests cover authorization/error scope, HEAD/ETag, native 404/405 and wrappers.
#[cfg(feature = "http1")]
#[test]
fn http1_policy_and_native_completion() -> Result<(), Box<dyn std::error::Error>> {
    with_cafe(|root, funding| async move {
        let (body, host) = policies();
        let completion_timeout = host.drain;
        let mut server = cafe::describe(root.recipes.as_ref(), HttpProtocols::Http1, body, host)?;
        let completed = Arc::new(AtomicUsize::new(0));
        let observe = completed.clone();
        let completion_signal = Arc::new(tokio::sync::Notify::new());
        let observe_signal = Arc::clone(&completion_signal);
        server.policy = server! { policy; source: server.policy.clone(), on_exit(
            move |_, _, completion: &RequestCompletion<cafe::CafeError>| {
                assert!(completion.committed);
                assert_eq!(completion.body, effect_server::BodyOutcome::Completed);
                let observe = observe.clone();
                let observe_signal = Arc::clone(&observe_signal);
                effect_sync! { once; body: move || {
                    observe.fetch_add(1, Ordering::SeqCst);
                    observe_signal.notify_one();
                }, }
            },
        ), };
        server = server! { source: server, after_response: |_, mut response| {
            response.headers_mut().insert("x-outer", http::HeaderValue::from_static("owned"));
            effect_try_sync! { once; body: move || Ok(response), on_error: ::core::convert::identity, }
        }, };
        server = server! { source: server, before_routing: |mut routing, _| {
            if routing.parts().headers.contains_key("x-demo-get") {
                routing.parts_mut().method = http::Method::GET;
            }
            effect_try_sync! { once; body: move || Ok(routing), on_error: ::core::convert::identity, }
        }, };
        let usage_frames = Arc::new(funding.frames.try_clone()?);
        let usage_scopes = Arc::new(funding.scopes.try_clone()?);
        let execution = server! { with_host; source: server,
                storage: &effect! { construction; pool: root.recipes.as_ref(), on_capacity: |error| cafe::CafeError::Http(effect_server::ServerError::Memory(error)), }?,
                execution: &funding.execution, body: move |host| {let completion_signal=Arc::clone(&completion_signal);let usage_frames=Arc::clone(&usage_frames);let usage_scopes=Arc::clone(&usage_scopes);effect_try_future! { once; body: move |_|async move {
            let cases=[
                ("GET /orders/42","", "401"),
                ("GET /orders/42","Authorization: Bearer cafe-demo-customer-7\r\nAccept: text/html\r\n","200"),
                ("HEAD /orders/42","Authorization: Bearer cafe-demo-customer-7\r\n","200"),
                ("GET /orders/42","Authorization: Bearer cafe-demo-customer-7\r\nIf-None-Match: W/\"order-42\"\r\n","304"),
                ("GET /missing","","404"),
                ("POST /health","","405"),
                ("POST /health","x-demo-get: yes\r\n","200"),
            ];
            for (line,fields,status) in cases {
                let received=cafe::exchange(host.address,&format!("{line} HTTP/1.1\r\nHost: localhost\r\n{fields}Connection: close\r\n\r\n")).await?;
                assert!(received.starts_with(&format!("HTTP/1.1 {status}")),"{line} {fields}: {received}; frames {:?}, scopes {}", usage_frames.usage(), usage_scopes.active());
                assert!(received.to_ascii_lowercase().contains("x-outer: owned"));
                if line.starts_with("HEAD") {assert!(received.ends_with("\r\n\r\n"));}
                // Socket EOF precedes managed producer and request-scope cleanup.
                // This sequential fixture waits for its actual native completion observer.
                tokio::time::timeout(completion_timeout, completion_signal.notified())
                    .await.map_err(|error| effect_server::ServerError::Io(std::io::Error::other(error)))?;
            }
            Ok::<_,effect_server::ServerError>(())
        }, on_error: cafe::CafeError::Http, }}, };
        let exit = execution
            .run_with_frames(root.clone(), funding.frames.try_clone()?)
            .await;
        assert!(
            matches!(&exit, Exit::Success(())),
            "retained host exit: {exit:?}"
        );
        assert_eq!(completed.load(Ordering::SeqCst), 7);
        assert_eq!(
            funding.scopes.active(),
            0,
            "request scopes must retire after host drain"
        );
        let usage = funding.frames.usage();
        assert_eq!(usage.work.active, 0, "host work must retire after drain");
        assert_eq!(
            usage.cleanup.active, 0,
            "host cleanup must retire after drain"
        );
        Ok(())
    })
}
/// The official native HTTP/2 client exercises the selected HTTP/2-only serving stack.
#[cfg(feature = "http2")]
#[test]
fn http2_request_and_drain() -> Result<(), Box<dyn std::error::Error>> {
    with_cafe(|root, funding| async move {
        let (body, host) = policies();
        let server = cafe::describe(root.recipes.as_ref(), HttpProtocols::Http2, body, host)?;
        let execution = server! { with_host; source: server,
            storage: &effect! { construction; pool: root.recipes.as_ref(), on_capacity: |error| cafe::CafeError::Http(effect_server::ServerError::Memory(error)), }?,
            execution: &funding.execution, body: |host| {
            effect_try_future! { once; body: move |_| async move {
                let socket = tokio::net::TcpStream::connect(host.address)
                    .await
                    .map_err(effect_server::ServerError::Io)?;
                let (mut client, connection) = hyper::client::conn::http2::handshake(
                    hyper_util::rt::TokioExecutor::new(),
                    hyper_util::rt::TokioIo::new(socket),
                )
                .await
                .map_err(|error| {
                    effect_server::ServerError::Transport(effect::Defect::new(
                        error.to_string(),
                    ))
                })?;
                let driver = tokio::spawn(connection);
                let request = http::Request::builder()
                    .uri(format!("http://{}/health", host.address))
                    .body(http_body_util::Empty::<bytes::Bytes>::new())
                    .map_err(|error| effect_server::ServerError::Invalid(error.to_string()))?;
                let response = client.send_request(request).await.map_err(|error| {
                    effect_server::ServerError::Transport(effect::Defect::new(
                        error.to_string(),
                    ))
                })?;
                assert_eq!(response.version(), http::Version::HTTP_2);
                assert_eq!(response.status(), http::StatusCode::OK);
                let bytes = http_body_util::BodyExt::collect(response.into_body())
                    .await
                    .map_err(|error| {
                        effect_server::ServerError::Transport(effect::Defect::new(
                            error.to_string(),
                        ))
                    })?
                    .to_bytes();
                assert_eq!(&bytes[..], b"ready");
                drop(client);
                let _ = driver.await.map_err(|error| {
                    effect_server::ServerError::Transport(effect::Defect::new(
                        error.to_string(),
                    ))
                })?;
                Ok::<_, effect_server::ServerError>(())
            }, on_error: cafe::CafeError::Http, }
        }, };
        let exit = execution
            .run_with_frames(root.clone(), funding.frames.try_clone()?)
            .await;
        assert!(
            matches!(&exit, Exit::Success(())),
            "retained host exit: {exit:?}"
        );
        Ok(())
    })
}

/// A native HTTP/1 upgrade retains the core duplex session through message and peer-close settlement.
/// This fixture does not claim support for an ingress's HTTP/2 extended-CONNECT configuration.
#[cfg(all(feature = "http1", feature = "websocket"))]
#[test]
#[allow(clippy::too_many_lines)]
fn websocket_native_session_lifecycle() -> Result<(), Box<dyn std::error::Error>> {
    with_cafe(|root, funding| async move {
        fn memory_error(error: effect::memory::MemoryError) -> cafe::CafeError {
            cafe::CafeError::Http(effect_server::ServerError::Memory(error))
        }
        use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (body, host) = policies();
        let mut server = cafe::describe(root.recipes.as_ref(), HttpProtocols::Http1, body, host)?;
        let limits = effect::WebSocketLimits {
            max_message_bytes: NonZeroUsize::MIN.saturating_add(63),
            receive_buffer_bytes: NonZeroUsize::MIN.saturating_add(63),
            close_timeout: Duration::from_secs(1),
        };
        let storage: effect::EffectConstruction<cafe::Cafe, cafe::CafeError> = effect! {
            construction; environment: &*root, select: |env: &cafe::Cafe| env.recipes.as_ref(), on_capacity: memory_error,
        }?;
        let region = RegionId::named("websocket-native-fixture-cleanup");
        let bytes = Bytes::new(2 * 1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let cleanup_frames = memory.frames(
            region,
            32,
            effect::PreparedCleanupPool::<cafe::CafeError>::frame_layout(),
        )?;
        let cleanup = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::prepare(&memory, region, 32, 16)?,
            cleanup_frames,
        );
        let socket_cleanup = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::<effect::WebSocketError>::prepare(&memory, region, 8, 4)?,
            memory.frames(
                region,
                8,
                effect::PreparedCleanupPool::<effect::WebSocketError>::frame_layout(),
            )?,
        );
        let socket_recipes =
            memory.frames(region, 64, std::alloc::Layout::from_size_align(4096, 64)?)?;
        let socket_metadata = effect::WebSocketMetadataMemory::prepare(
            &memory,
            region,
            effect::WebSocketMetadataCapacity {
                uris: 1,
                uri_bytes: 128,
                protocol_sets: 2,
                protocols_per_set: 2,
                protocol_bytes: 32,
                close_descriptions: 4,
                close_description_bytes: 128,
            },
        )?;
        let options = effect_server::WebSocketOptions {
            read_buffer_bytes: NonZeroUsize::MIN.saturating_add(63),
            write_buffer_bytes: NonZeroUsize::MIN.saturating_add(63),
            max_write_buffer_bytes: NonZeroUsize::MIN.saturating_add(127),
            max_frame_bytes: NonZeroUsize::MIN.saturating_add(63),
            limits,
            protocols: socket_metadata.protocols(std::iter::empty::<&str>())?,
            accept_unmasked_frames: false,
        };
        let socket_memory = effect::WebSocketMemory::prepare(
            &memory,
            region,
            effect::WebSocketMemoryCapacity {
                connections: 1,
                operations: NonZeroUsize::MIN.saturating_add(3),
                send_waiters: 4,
                receive_waiters: 4,
                close_waiters: 2,
                drain_listeners: 2,
                retained_messages: 4,
                message_bytes: 64,
            },
            &socket_recipes,
            &socket_cleanup,
            &socket_metadata,
        )?;
        // The admitted native handoff requests 4848 bytes. Round its work frame to 64-byte alignment.
        let socket_frames = effect::memory::RunFrames::new(
            memory.frames(region, 128, std::alloc::Layout::from_size_align(4864, 64)?)?,
            memory.frames(region, 64, std::alloc::Layout::from_size_align(5504, 64)?)?,
        )?
        .with_cancellation(&memory, region, 16, 16)?
        .with_child_cancellation_groups(
            &memory,
            region,
            8,
            16,
            NonZeroUsize::MIN.saturating_add(3),
            NonZeroUsize::MIN.saturating_add(3),
        )?;
        let socket_scopes = effect::effect_scope! {prepare_pool;memory:memory,metadata:region,scopes:1,limits:effect::PreparedScopeLimits {finalizers:1,segments:0},callbacks:memory.frames(region,16,std::alloc::Layout::from_size_align(4096,64)?)?,cleanup:cleanup.try_clone()?,}?;
        let socket_execution =
            effect::effect_scope! {prepare_execution;scopes:&socket_scopes,frames:&socket_frames,}?;
        let upgrades = effect_server::WebSocketUpgradeMemory::prepare(&memory, region, 1, 4)?;
        let policy = effect_server::WebSocketPolicy::new(
            &effect::websocket::WebSocketResources {
                storage: &storage,
                cleanup: &cleanup,
                memory: &socket_memory,
                execution: &socket_execution,
            },
            &upgrades,
            options,
            |_| effect_sync! { body: || (), },
            |error| {
                cafe::CafeError::Http(effect_server::ServerError::Invalid(format!("{error:?}")))
            },
            cafe::CafeError::Http,
        )?;
        let sessions = Arc::new(AtomicUsize::new(0));
        let echoes = Arc::new(AtomicUsize::new(0));
        let peer_closes = Arc::new(AtomicUsize::new(0));
        let session_calls = sessions.clone();
        let echo_calls = echoes.clone();
        let close_calls = peer_closes.clone();
        server.routes = router! { source: server.routes, websocket("/socket", policy, move |socket| {
            session_calls.fetch_add(1, Ordering::SeqCst);
            let echo_calls = echo_calls.clone();
            let close_calls = close_calls.clone();
            let socket = match socket.try_clone() {
                Ok(socket) => socket,
                Err(error) => return effect::effect_from_result! { once; result: Err(memory_error(error)), },
            };
            effect! {
            let echo_calls = echo_calls.clone();
            let close_calls = close_calls.clone();
            let socket=socket.try_clone();
            let socket=effect::effect_from_result! { once; result: socket.map_err(memory_error), }?;
            let receiving=effect_try_sync! { once; body: { let __dsl_result = socket.with(effect::WebSocketConnection::receive::<cafe::Cafe>).map_err(|error|cafe::CafeError::Http(effect_server::ServerError::Invalid(format!("live owner: {error:?}")))); move || __dsl_result }, on_error: ::core::convert::identity, }?;
            let received=effect_map_error! { program: receiving, map: |error|cafe::CafeError::Http(effect_server::ServerError::Invalid(format!("{error:?}"))), }?;
            if let effect::WebSocketReceive::Message(message)=received {
                let sending=effect_try_sync! { once; body: { let __dsl_result = socket.with(|connection|connection.send::<cafe::Cafe>(message)).map_err(|error|cafe::CafeError::Http(effect_server::ServerError::Invalid(format!("live owner: {error:?}")))); move || __dsl_result }, on_error: ::core::convert::identity, }?;
                effect_map_error! { program: sending, map: |error|cafe::CafeError::Http(effect_server::ServerError::Invalid(format!("{error:?}"))), }?;
                echo_calls.fetch_add(1, Ordering::SeqCst);
            }
            let receiving=effect_try_sync! { once; body: { let __dsl_result = socket.with(effect::WebSocketConnection::receive::<cafe::Cafe>).map_err(|error|cafe::CafeError::Http(effect_server::ServerError::Invalid(format!("live owner: {error:?}")))); move || __dsl_result }, on_error: ::core::convert::identity, }?;
            let closed=effect_map_error! { program: receiving, map: |error|cafe::CafeError::Http(effect_server::ServerError::Invalid(format!("{error:?}"))), }?;
            assert!(matches!(closed,effect::WebSocketReceive::Closed(_)));
            close_calls.fetch_add(1, Ordering::SeqCst);
        } }); }?;
        let execution = server! { with_host; source: server,
                storage: &effect! { construction; pool: root.recipes.as_ref(), on_capacity: memory_error, }?,
                execution: &funding.execution, body: |host|effect_try_future! { once; body: move |_|async move {
            let mut socket=tokio::net::TcpStream::connect(host.address).await.map_err(effect_server::ServerError::Io)?;
            socket.write_all(b"GET /socket HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n").await.map_err(effect_server::ServerError::Io)?;
            let mut headers=Vec::new();while !headers.ends_with(b"\r\n\r\n") {headers.push(socket.read_u8().await.map_err(effect_server::ServerError::Io)?);}assert!(headers.starts_with(b"HTTP/1.1 101"),"native upgrade response: {}",String::from_utf8_lossy(&headers));
            socket.write_all(&[0x81,0x85,1,2,3,4,b'r'^1,b'e'^2,b'a'^3,b'd'^4,b'y'^1]).await.map_err(effect_server::ServerError::Io)?;
            let mut frame=[0;7];socket.read_exact(&mut frame).await.map_err(effect_server::ServerError::Io)?;assert_eq!(&frame[..],b"\x81\x05ready");
            socket.write_all(&[0x88,0x82,1,2,3,4,0x03^1,0xe8^2]).await.map_err(effect_server::ServerError::Io)?;
            let mut closed=Vec::new();socket.read_to_end(&mut closed).await.map_err(effect_server::ServerError::Io)?;assert!(closed.starts_with(b"\x88"));Ok::<_,effect_server::ServerError>(())
        }, on_error: cafe::CafeError::Http, }, };
        let host_recipes = Arc::clone(&root.recipes);
        let host_frames = funding.frames.try_clone()?;
        let exit = execution
            .run_with_frames(root, socket_frames.try_clone()?)
            .await;
        assert!(
            matches!(&exit, Exit::Success(())),
            "retained host exit: {exit:?}; socket recipes: {:?}; run frames: {:?}; host frames: {:?}; host recipes: {:?}",
            socket_recipes.usage(),
            socket_frames.usage(),
            host_frames.usage(),
            host_recipes.usage()
        );
        assert_eq!(
            sessions.load(Ordering::SeqCst),
            1,
            "native session activation count"
        );
        assert_eq!(
            echoes.load(Ordering::SeqCst),
            1,
            "native session echo count"
        );
        assert_eq!(
            peer_closes.load(Ordering::SeqCst),
            1,
            "native peer-close settlement count"
        );
        assert_eq!(
            socket_recipes.active(),
            0,
            "native socket owners retained transport frames"
        );
        let usage = socket_frames.usage();
        assert_eq!(
            usage.work.active, 0,
            "native work retained execution frames"
        );
        assert_eq!(
            usage.cleanup.active, 0,
            "native release retained cleanup frames"
        );
        let host_cancellations = host_frames
            .usage()
            .child_cancellations
            .ok_or("the host has a selected child-cancellation bank")?;
        assert!(
            host_cancellations.high_water_active > 0,
            "native request did not use its supplied cancellation storage"
        );
        assert_eq!(
            host_cancellations.active, 0,
            "the host retained child cancellation state"
        );
        assert_eq!(
            usage.child_cancellations.map(|pool| pool.active),
            Some(0),
            "native request retained its cancellation state"
        );
        assert_eq!(
            socket_scopes.active(),
            0,
            "native session retained its scope"
        );
        Ok(())
    })
}
