//! Native callbacks retain the admitted socket independently of work delivery.
use super::*;
use crate::Request;
use crate::websocket::handshake;
use axum::body::Body;
use axum::extract::FromRequestParts;
use effect::memory::{Bytes, FramePool, MemoryPlan, Partition, RegionId};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

type TestError = Box<dyn std::error::Error + Send + Sync>;

/// The real Hyper upgrade resolves Axum's callback; no constructed/fake socket is used.
async fn native_upgrade(
    upgrades: WebSocketUpgradeMemory,
    frames: FramePool<'static>,
    discard_receiver: bool,
) -> Result<
    (
        PendingUpgrade,
        tokio::io::DuplexStream,
        tokio::task::JoinHandle<Result<(), hyper::Error>>,
        tokio::sync::oneshot::Sender<()>,
    ),
    TestError,
> {
    let (server, mut client) = tokio::io::duplex(4096);
    let (send, receive) = tokio::sync::oneshot::channel();
    let (publish, publication) = tokio::sync::oneshot::channel();
    let publication = Arc::new(Mutex::new(Some(publication)));
    let send = Arc::new(Mutex::new(Some(send)));
    let service =
        hyper::service::service_fn(move |request: http::Request<hyper::body::Incoming>| {
            let upgrades = upgrades.try_clone();
            let frames = frames.try_clone();
            let send = send.clone();
            let publication = publication.clone();
            async move {
                let upgrades = upgrades.map_err(ServerError::Memory)?;
                let frames = frames.map_err(ServerError::Memory)?;
                let (mut parts, _) = request.into_parts();
                let upgrade = WebSocketUpgrade::from_request_parts(&mut parts, &())
                    .await
                    .map_err(|_| {
                        ServerError::StaticConfiguration("native test upgrade rejected")
                    })?;
                let request = Request::from_native(
                    http::Request::from_parts(parts, Body::empty()),
                    Cancellation::try_new().map_err(ServerError::Memory)?,
                )
                .map_err(ServerError::Memory)?;
                let response = handshake::response_head(&request, &upgrade)?;
                let halves = AxumSocketAdmission::reserve(
                    &frames,
                    upgrades.aborts.reserve().map_err(ServerError::Memory)?,
                )
                .map_err(ServerError::Memory)?;
                let socket = frames
                    .reserve::<AxumSocketSlot>()
                    .map_err(ServerError::Memory)?
                    .initialize_shared(AxumSocketSlot(std::sync::OnceLock::new()));
                let pending = PendingUpgrade::prepare(&upgrades, upgrade, halves, &socket)
                    .map_err(ServerError::Memory)?;
                if discard_receiver {
                    metadata(&pending.0.delivery).take();
                }
                let observer = pending;
                let taken = send
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                if let Some(send) = taken {
                    let _ = send.send(observer);
                }
                let publication = publication
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                if let Some(publication) = publication {
                    let _ = publication.await;
                }
                Ok::<_, ServerError>(response)
            }
        });
    let driver = tokio::spawn(async move {
        hyper::server::conn::http1::Builder::new()
            .serve_connection(hyper_util::rt::TokioIo::new(server), service)
            .with_upgrades()
            .await
    });
    client.write_all(b"GET /socket HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n").await?;
    Ok((receive.await?, client, driver, publish))
}

async fn read_handshake(client: &mut tokio::io::DuplexStream) -> Result<(), TestError> {
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        head.push(client.read_u8().await?);
    }
    assert!(head.starts_with(b"HTTP/1.1 101"));
    Ok(())
}

fn run_async<T>(
    future: impl std::future::Future<Output = Result<T, TestError>>,
) -> Result<T, TestError> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    runtime.block_on(future)
}

#[test]
fn native_callback_terminal_owner_survives_rejected_or_unpolled_delivery() -> Result<(), TestError>
{
    run_async(async {
    for discard_receiver in [true, false] {
        let region = RegionId::named("native-upgrade-owner-test");
        let bytes = Bytes::new(256 * 1024);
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
        let upgrades = WebSocketUpgradeMemory::prepare(&memory, region, 1, 4)?;
        let frames = memory.frames(region, 8, std::alloc::Layout::from_size_align(4096, 64)?)?;
        let _sealed = memory.seal();
        let (pending, mut client, driver, publish) =
            native_upgrade(upgrades.try_clone()?, frames.try_clone()?, discard_receiver).await?;
        pending.try_clone()?.activate()?;
        assert!(
            futures_util::FutureExt::now_or_never(pending.release()).is_none(),
            "release must wait for the native handover"
        );
        assert!(publish.send(()).is_ok());
        read_handshake(&mut client).await?;
        // Neither branch polls acquire: successful delivery can be abandoned too.
        pending.release().await?;
        pending.release().await?;
        assert_eq!(
            pending.0.disposals.load(Ordering::SeqCst),
            1,
            "canonical native disposer count"
        );
        assert!(
            pending
                .0
                .socket
                .value()
                .get()?
                .send
                .value()
                .lock()
                .await
                .is_none()
        );
        assert!(
            pending
                .0
                .socket
                .value()
                .get()?
                .receive
                .value()
                .lock()
                .await
                .is_none()
        );
        assert_eq!(
            frames.active(),
            3,
            "last observer must retain canonical slot and both admitted halves"
        );
        assert!(matches!(
            upgrades.publications.reserve(None),
            Err(effect::memory::MemoryError::NoSlot)
        ));
        let mut byte = [0];
        assert_eq!(
            client.read(&mut byte).await?,
            0,
            "native peer retained after disposal"
        );
        driver.await??;
        drop(pending);
        assert_eq!(
            frames.active(),
            0,
            "last native owner did not refund regional frames"
        );
        drop(upgrades.publications.reserve(None)?);
        let delivery = upgrades.channels.try_channel()?;
        let acknowledgement = upgrades.channels.try_channel()?;
        drop((delivery, acknowledgement));
        drop(upgrades.aborts.reserve()?);
    }
    Ok(())
    })
}

struct Environment {
    cancellation: Cancellation,
}
impl effect::HasCancellation for Environment {
    fn cancellation(&self) -> &Cancellation {
        &self.cancellation
    }
}

/// Register the production release before starting acquisition, then retain both
/// its primary error and a failure injected after the actual native disposal.
#[test]
#[allow(clippy::too_many_lines)]
fn native_registered_release_preserves_primary_and_activation_cancellation() -> Result<(), TestError>
{
    run_async(async {
    use futures_util::FutureExt;
    for (cancel_activation, fail_primary, fail_cleanup) in [
        (false, false, false),
        (false, true, true),
        (true, false, true),
    ] {
        let region = RegionId::named("native-upgrade-terminal-test");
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
        let layout = std::alloc::Layout::from_size_align(4096, 64)?;
        let recipes = memory.frames(region, 64, layout)?;
        let native_frames = memory.frames(region, 8, layout)?;
        let frames = effect::memory::RunFrames::new(
            memory.frames(region, 128, std::alloc::Layout::from_size_align(4864, 64)?)?,
            memory.frames(region, 64, layout)?,
        )?
        .with_cancellation(&memory, region, 16, 16)?;
        let cleanup = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::<ServerError>::prepare(&memory, region, 8, 4)?,
            memory.frames(
                region,
                8,
                effect::PreparedCleanupPool::<ServerError>::frame_layout(),
            )?,
        );
        let scopes = effect::effect_scope! {prepare_pool;memory:memory,metadata:region,scopes:1,
        limits:effect::PreparedScopeLimits {finalizers:1,segments:0},
        callbacks:memory.frames(region,16,layout)?,cleanup:cleanup.try_clone()?,}?;
        let execution = effect::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
        let storage: effect::EffectConstruction<Environment, ServerError> = effect::effect! {
            construction;pool:&recipes,on_capacity:ServerError::Memory,
        }?;
        let authorization = storage.try_clone()?;
        let callbacks = PolicyCallbacks::new(
            &storage,
            move |_| effect::effect_sync! {storage:&authorization,body:||(),},
            |_| ServerError::StaticConfiguration("unexpected socket error"),
            std::convert::identity,
        )?;
        let upgrades = WebSocketUpgradeMemory::prepare(&memory, region, 1, 4)?;
        let run_cancellations = effect::PreparedCancellationPool::prepare(&memory, region, 1, 16)?;
        let run_cancellation = run_cancellations.reserve()?;
        let _sealed = memory.seal();
        let (pending, mut client, driver, publish) =
            native_upgrade(upgrades.try_clone()?, native_frames.try_clone()?, false).await?;
        if fail_cleanup {
            *pending
                .0
                .cleanup_failure
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) =
                Some(Defect::static_message("native release sentinel"));
        }
        let observed = pending.try_clone()?;
        let body_storage = storage.try_clone()?;
        let program = effect::effect_scope! {storage:&storage,execution:&execution,body:move |scope| {
            let retained = match pending.try_clone() {
                Ok(pending) => pending,
                Err(error) => return Effect::construction_refused(&body_storage, error),
            };
            let reply = match UpgradeReply::new(retained, &body_storage, &cleanup, &callbacks) {
                Ok(reply) => reply,
                Err(error) => return Effect::construction_refused(&body_storage, error),
            };
            let (pending, registered) = reply.register(&scope);
            let acquisition_storage = match body_storage.try_clone() {
                Ok(storage) => storage,
                Err(error) => return Effect::construction_refused(&body_storage, error),
            };
            effect::effect! {bind;storage:&body_storage,program:registered,body:move |()| {
                let pending = match pending.try_clone() {
                    Ok(pending) => pending,
                    Err(error) => return Effect::construction_refused(&acquisition_storage, error),
                };
                let activation = match pending.try_clone() {
                    Ok(pending) => pending,
                    Err(error) => return Effect::construction_refused(&acquisition_storage, error),
                };
                if let Err(error) = activation.activate() {
                    return Effect::construction_refused(&acquisition_storage, error);
                }
                effect::effect_try_future! {once;storage:&acquisition_storage,body:move |cancellation|async move {
                    pending.acquire(cancellation).await?;
                    if fail_primary { Err(ServerError::Disconnected) } else { Ok(()) }
                },on_error:std::convert::identity,}
            },}
        }};
        // External run cancellation must remain independent from the native
        // socket abort token; both capabilities are provisioned before work.
        let environment = Arc::new(Environment {
            cancellation: run_cancellation.try_clone()?,
        });
        let exit = {
            let mut running = std::pin::pin!(
                program.run_cancellable_with_frames(environment, frames.try_clone()?)
            );
            for _ in 0..64 {
                let step = running.as_mut().now_or_never();
                assert!(
                    step.is_none(),
                    "activation completed before native handover: {step:?}"
                );
                if metadata(&observed.0.delivery).is_none() {
                    break;
                }
            }
            assert!(
                metadata(&observed.0.delivery).is_none(),
                "acquisition never polled"
            );
            if cancel_activation {
                let _ = run_cancellation.request();
                for _ in 0..64 {
                    assert!(
                        running.as_mut().now_or_never().is_none(),
                        "cleanup retired before callback acknowledgement"
                    );
                    if metadata(&observed.0.state).closed {
                        break;
                    }
                }
                assert!(metadata(&observed.0.state).closed);
            }
            assert!(publish.send(()).is_ok());
            read_handshake(&mut client).await?;
            running.await
        };
        match exit {
            Exit::Success(()) if !fail_cleanup => (),
            Exit::FinalizationFailed(details) if fail_cleanup => {
                if cancel_activation {
                    assert!(matches!(
                        details.primary,
                        effect::PrimaryOutcome::WasInterrupted
                    ));
                } else {
                    assert!(matches!(
                        details.primary,
                        effect::PrimaryOutcome::Failed(ServerError::Disconnected)
                    ));
                }
                assert!(
                    matches!(details.first, effect::CleanupFailure::ReleaseFailure(ServerError::Transport(ref cause)) if cause.message() == "native release sentinel")
                );
                assert!(details.rest.is_empty());
            }
            exit @ (Exit::Success(())
            | Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_)) => {
                return Err(format!("native terminal channels lost: {exit:?}").into());
            }
        }
        assert_eq!(observed.0.disposals.load(Ordering::SeqCst), 1);
        let mut byte = [0];
        assert_eq!(client.read(&mut byte).await?, 0);
        driver.await??;
        drop(program);
        assert_eq!(
            native_frames.active(),
            3,
            "terminal observer must retain native slot"
        );
        drop(observed);
        assert_eq!(native_frames.active(), 0);
        assert_eq!(recipes.active(), 0);
        let usage = frames.usage();
        assert_eq!(usage.work.active, 0);
        assert_eq!(usage.cleanup.active, 0);
        assert_eq!(scopes.active(), 0);
    }
    Ok(())
    })
}

#[test]
fn native_failed_callback_retains_cause_after_rejected_delivery() -> Result<(), TestError> {
    run_async(async {
    let region = RegionId::named("native-upgrade-rejection-test");
    let bytes = Bytes::new(256 * 1024);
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
    let upgrades = WebSocketUpgradeMemory::prepare(&memory, region, 1, 4)?;
    let frames = memory.frames(region, 8, std::alloc::Layout::from_size_align(4096, 64)?)?;
    let _sealed = memory.seal();
    let (pending, client, driver, publish) =
        native_upgrade(upgrades.try_clone()?, frames.try_clone()?, true).await?;
    pending.try_clone()?.activate()?;
    // Cancel and join this test-owned connection before it can publish a
    // response. Dropping Hyper's actual upgrade sender makes Axum invoke its
    // real on_failed_upgrade callback with the native Hyper cause.
    drop(client);
    driver.abort();
    let driver_exit = driver.await;
    assert!(matches!(driver_exit, Err(error) if error.is_cancelled()));
    drop(publish);
    match pending.release().await {
        Err(ServerError::WebSocketUpgrade(error)) => assert!(
            error.into_inner().is::<hyper::Error>(),
            "typed cleanup lost the original Hyper upgrade cause"
        ),
        result => {
            return Err(format!(
                "native failure was lost after rejected error delivery: {result:?}"
            )
            .into());
        }
    }
    assert!(
        pending.0.release_acknowledgement.lock().await.is_none(),
        "cleanup did not join the native failure acknowledgement"
    );
    assert_eq!(
        pending.0.disposals.load(Ordering::SeqCst),
        0,
        "failure acquired a native socket"
    );
    assert!(pending.0.socket.value().0.get().is_none());
    assert_eq!(
        frames.active(),
        1,
        "only the observer's unbound canonical slot may remain"
    );
    drop(pending);
    assert_eq!(frames.active(), 0);
    drop(upgrades.publications.reserve(None)?);
    let delivery = upgrades.channels.try_channel()?;
    let acknowledgement = upgrades.channels.try_channel()?;
    drop((delivery, acknowledgement));
    drop(upgrades.aborts.reserve()?);
    Ok(())
    })
}
