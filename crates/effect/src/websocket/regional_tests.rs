//! Actual scoped receive retires connection ownership before escaped bytes.
use super::*;
use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
use std::alloc::Layout;
use std::future::Future;
use std::pin::pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context, Poll, Waker};
/// Transport fixture that records reads and disposal and can reject finalization.
struct Socket {
    /// Subprotocol exposed as the provider's negotiated metadata.
    protocol: Option<&'static str>,
    /// Whether the shared-owner disposal callback reports a provider defect.
    fail_dispose: bool,
    /// Counts fixture receives or opening attempts, depending on the test path.
    reads: AtomicUsize,
    /// Counts invocations of the fixture's underlying disposal callback.
    disposed: AtomicUsize,
}
impl WebSocket for Socket {
    /// Prepares an immediately successful send for the fixture.
    fn send(
        &self,
        _: WebSocketMessage,
        _: Cancellation,
        frames: &crate::memory::FramePool<'static>,
    ) -> Result<TransportFuture<()>, MemoryError> {
        TransportFuture::prepare(frames, || std::future::ready(Ok(())))
    }
    /// Reserves the receive future, records the read, and returns one complete text frame.
    fn receive(
        &self,
        _: NonZeroUsize,
        _: Cancellation,
        frames: &crate::memory::FramePool<'static>,
        _: WebSocketTextStorage,
    ) -> Result<TransportFuture<WebSocketFrame, WebSocketTransportError>, MemoryError> {
        let admitted = crate::PreparedTransportFuture::reserve(frames, std::future::ready)?;
        self.reads.fetch_add(1, Ordering::SeqCst);
        Ok(admitted.bind(Ok(WebSocketFrame::Data {
            kind: WebSocketFragmentKind::Text,
            bytes: b"hello".to_vec().into(),
            end: true,
        })))
    }
    /// Prepares an immediately successful close for the fixture.
    fn close(
        &self,
        _: Cancellation,
        frames: &crate::memory::FramePool<'static>,
    ) -> Result<TransportFuture<()>, MemoryError> {
        TransportFuture::prepare(frames, || std::future::ready(Ok(())))
    }
    /// Accepts fixture abort without affecting its disposal count.
    fn abort(&self) -> Result<(), Defect> {
        Ok(())
    }
    /// Returns the configured negotiated subprotocol.
    fn subprotocol(&self) -> Option<&str> {
        self.protocol
    }
}
/// Records shared-owner disposal and returns the configured provider defect.
async fn dispose_test_socket(socket: Arc<Socket>) -> Result<(), Defect> {
    socket.disposed.fetch_add(1, Ordering::SeqCst);
    if socket.fail_dispose {
        Err(crate::LibraryDefect::ProviderClosed.into())
    } else {
        Ok(())
    }
}
/// Records disposal through a retained regional socket handle.
async fn dispose_regional_test_socket(
    socket: crate::memory::SharedFrameValue<Socket>,
) -> Result<(), Defect> {
    socket.value().disposed.fetch_add(1, Ordering::SeqCst);
    Ok(())
}
#[test]
/// Checks that regional ownership transfer retains preadmitted disposal and allocates no global memory.
fn regional_socket_transfer_keeps_preheld_disposal_without_global_allocation()
-> Result<(), Box<dyn std::error::Error>> {
    use futures_util::FutureExt;
    let region = RegionId::named("regional-websocket-transfer");
    let bytes = Bytes::new(1024 * 1024);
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
    let frames = memory.frames(region, 4, Layout::from_size_align(4096, 64)?)?;
    let reservation = frames.reserve::<Socket>()?;
    let disposal = crate::PreparedTransportFuture::reserve(&frames, dispose_regional_test_socket)?;
    let _sealed = memory.seal();
    let (result, allocations) = crate::telemetry::counted_test_allocations(|| {
        let socket = reservation.initialize_shared(Socket {
            protocol: None,
            fail_dispose: false,
            reads: AtomicUsize::new(0),
            disposed: AtomicUsize::new(0),
        });
        let disposal_owner = socket.try_clone()?;
        let observed = socket.try_clone()?;
        let owned = OwnedWebSocket::from_regional(socket, disposal.bind(disposal_owner));
        assert!(owned.socket.subprotocol().is_none());
        owned
            .socket
            .abort()
            .map_err(|_| MemoryError::UnsupportedRunContract)?;
        let OwnedWebSocket {
            socket, disposing, ..
        } = owned;
        assert!(matches!(disposing.now_or_never(), Some(Ok(()))));
        drop(socket);
        assert_eq!(observed.value().disposed.load(Ordering::SeqCst), 1);
        drop(observed);
        assert_eq!(frames.active(), 0);
        Ok::<_, MemoryError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    Ok(())
}
/// Polls a socket effect with the selected run frames and reports stalled fixture progress.
fn drive<A: Send + 'static>(
    program: &Effect<A, WebSocketError>,
    frames: &RunFrames,
) -> Result<Exit<A, WebSocketError>, MemoryError> {
    let mut future = pin!(program.run_with_frames(Arc::new(()), frames.try_clone()?));
    for _ in 0..4096 {
        if let Poll::Ready(exit) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Ok(exit);
        }
    }
    Err(MemoryError::Busy)
}
/// Acquires a prepared owner, runs scoped receive, and preserves disposal for every exit.
fn receive(
    storage: &crate::EffectConstruction<(), WebSocketError>,
    cleanup: &crate::PreparedCleanupConfig<WebSocketError>,
    memory: &WebSocketMemory,
    execution: &crate::PreparedScopedExecution<WebSocketError>,
    socket: Arc<Socket>,
) -> Effect<WebSocketReceive, WebSocketError> {
    let frames = match memory.transport_frames() {
        Ok(frames) => frames,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let disposing = match crate::PreparedTransportFuture::reserve(&frames, dispose_test_socket) {
        Ok(disposing) => disposing,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let owned = OwnedWebSocket::new(socket.clone(), disposing.bind(socket));
    crate::effect_socket! {storage:storage,cleanup:cleanup,memory:memory,execution:execution,
        limits:WebSocketLimits {max_message_bytes:NonZeroUsize::MIN.saturating_add(7),receive_buffer_bytes:NonZeroUsize::MIN.saturating_add(7),close_timeout:Duration::from_secs(1)},
        acquire:crate::effect! {from_exit_once;storage:storage,exit:Exit::Success(owned),},
        body:|connection|match connection.with(super::WebSocketConnection::receive) {Ok(program)=>program,Err(defect)=>crate::effect_die! {defect:defect,}},
    }
}
struct EscapedTextFixture {
    _memory: crate::memory::Memory<'static>,
    recipes: crate::memory::FramePool<'static>,
    frames: RunFrames,
    cleanup: crate::PreparedCleanupConfig<WebSocketError>,
    metadata: WebSocketMetadataMemory,
    memory: WebSocketMemory,
    execution: crate::PreparedScopedExecution<WebSocketError>,
    storage: crate::EffectConstruction<(), WebSocketError>,
}
fn prepare_escaped_text_fixture() -> Result<EscapedTextFixture, Box<dyn std::error::Error>> {
    let region = RegionId(0);
    let bytes = Bytes::new(8 * 1024 * 1024);
    let prepared = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let layout = Layout::from_size_align(16384, 64)?;
    let recipes = prepared.frames(region, 64, layout)?;
    let frames = RunFrames::new(
        prepared.frames(region, 128, layout)?,
        prepared.frames(region, 64, layout)?,
    )?
    .with_cancellation(&prepared, region, 8, 8)?;
    let cleanup = crate::PreparedCleanupConfig::new(
        crate::PreparedCleanupPool::prepare(&prepared, region, 16, 4)?,
        prepared.frames(
            region,
            16,
            crate::PreparedCleanupPool::<WebSocketError>::frame_layout(),
        )?,
    );
    let metadata = WebSocketMetadataMemory::prepare(
        &prepared,
        region,
        WebSocketMetadataCapacity {
            uris: 1,
            uri_bytes: 128,
            protocol_sets: 2,
            protocols_per_set: 2,
            protocol_bytes: 32,
            close_descriptions: 1,
            close_description_bytes: 128,
        },
    )?;
    let memory = WebSocketMemory::prepare(
        &prepared,
        region,
        WebSocketMemoryCapacity {
            connections: 1,
            operations: NonZeroUsize::MIN,
            send_waiters: 1,
            receive_waiters: 1,
            close_waiters: 1,
            drain_listeners: 1,
            retained_messages: 1,
            message_bytes: 8,
        },
        &recipes,
        &cleanup,
        &metadata,
    )?;
    let scopes = crate::effect_scope! {prepare_pool;memory:prepared,metadata:region,scopes:1,limits:crate::PreparedScopeLimits {finalizers:1,segments:0},callbacks:prepared.frames(region,16,layout)?,cleanup:cleanup.try_clone()?,}?;
    let execution = crate::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
    let storage = crate::effect! {construction;pool:&recipes,on_capacity:WebSocketError::Memory,}?;
    let sealed = prepared.seal();
    Ok(EscapedTextFixture {
        _memory: sealed,
        recipes,
        frames,
        cleanup,
        metadata,
        memory,
        execution,
        storage,
    })
}
fn verify_late_acquired_socket_disposal(
    f: &EscapedTextFixture,
) -> Result<(), Box<dyn std::error::Error>> {
    let late = Arc::new(Socket {
        protocol: None,
        fail_dispose: false,
        reads: AtomicUsize::new(0),
        disposed: AtomicUsize::new(0),
    });
    let source = late.clone();
    let disposing = MetadataLock::new(Some(crate::PreparedTransportFuture::reserve(
        &f.recipes,
        dispose_test_socket,
    )?));
    let acquire = Effect::new_in(&f.storage, move |_, context, finish| {
        let _ = context.cancellation.request();
        let Some(disposing) = disposing.lock().take() else {
            return finish
                .call(Exit::Die(
                    crate::LibraryDefect::FutureFactoryConsumed.into(),
                ))
                .unwrap_or(crate::internal::runtime::Step::Done);
        };
        let owned = OwnedWebSocket::new(source.clone(), disposing.bind(source.clone()));
        finish
            .call(Exit::Success(owned))
            .unwrap_or(crate::internal::runtime::Step::Done)
    })
    .with_empty_cleanup();
    let body_calls = Arc::new(AtomicUsize::new(0));
    let called = body_calls.clone();
    let body_storage = f.storage.try_clone()?;
    let late_program = crate::effect_socket! {storage:&f.storage,cleanup:&f.cleanup,memory:&f.memory,execution:&f.execution,
    limits:WebSocketLimits {max_message_bytes:NonZeroUsize::MIN.saturating_add(7),receive_buffer_bytes:NonZeroUsize::MIN.saturating_add(7),close_timeout:Duration::from_secs(1)},
    acquire:acquire,body:move |_| {
        let called=called.clone();crate::effect_sync! {storage:&body_storage,body:move ||{called.fetch_add(1,Ordering::SeqCst);},}
    },};
    assert!(matches!(drive(&late_program, &f.frames)?, Exit::Interrupted));
    assert_eq!(body_calls.load(Ordering::SeqCst), 0);
    assert_eq!(
        late.disposed.load(Ordering::SeqCst),
        1,
        "late acquired socket lost disposal ownership"
    );
    assert_eq!(f.memory.owners.active(), 0);
    Ok(())
}
fn verify_blocked_dispose_refusal(
    f: &EscapedTextFixture,
) -> Result<(), Box<dyn std::error::Error>> {
    let occupied = f.metadata.reserve_close_description()?;
    let blocked = Arc::new(Socket {
        protocol: None,
        fail_dispose: true,
        reads: AtomicUsize::new(0),
        disposed: AtomicUsize::new(0),
    });
    match drive(
        &receive(&f.storage, &f.cleanup, &f.memory, &f.execution, blocked.clone()),
        &f.frames,
    )? {
        Exit::FinalizationFailed(details) => {
            assert!(matches!(
                details.primary,
                crate::PrimaryOutcome::Failed(WebSocketError::Memory(MemoryError::NoSlot))
            ));
            assert!(
                matches!(details.first,crate::CleanupFailure::ReleaseFailure(WebSocketError::Transport {operation:WebSocketOperation::Dispose,cause}) if cause.kind()==crate::DefectKind::Library(crate::LibraryDefect::ProviderClosed))
            );
            assert!(details.rest.is_empty());
        }
        Exit::Success(_) | Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted => {
            return Err("description quota lost typed refusal or disposal failure".into());
        }
    }
    assert_eq!(blocked.reads.load(Ordering::SeqCst), 0);
    assert_eq!(blocked.disposed.load(Ordering::SeqCst), 1);
    drop(occupied);
    Ok(())
}
#[test]
/// Checks that an escaped text payload outlives connection disposal until its last regional share retires.
fn escaped_text_owns_payload_until_final_clone_after_connection_disposal()
-> Result<(), Box<dyn std::error::Error>> {
    let f = prepare_escaped_text_fixture()?;
    verify_blocked_dispose_refusal(&f)?;
    let first = Arc::new(Socket {
        protocol: None,
        fail_dispose: false,
        reads: AtomicUsize::new(0),
        disposed: AtomicUsize::new(0),
    });
    let escaped = match drive(
        &receive(&f.storage, &f.cleanup, &f.memory, &f.execution, first.clone()),
        &f.frames,
    )? {
        Exit::Success(WebSocketReceive::Message(WebSocketMessage::Text(text))) => text,
        other @ (Exit::Success(_)
        | Exit::Fail(_)
        | Exit::Die(_)
        | Exit::Interrupted
        | Exit::FinalizationFailed(_)) => {
            return Err(format!(
                "initial scoped receive: {}",
                match other {
                    Exit::Fail(error) => format!("{error:?}"),
                    Exit::Success(_)
                    | Exit::Die(_)
                    | Exit::Interrupted
                    | Exit::FinalizationFailed(_) => "unexpected exit".to_owned(),
                }
            )
            .into());
        }
    };
    assert_eq!(first.disposed.load(Ordering::SeqCst), 1);
    assert_eq!(f.memory.owners.active(), 0);
    assert_eq!(escaped.as_ref(), "hello");
    let alias = escaped.try_clone()?;
    {
        let next = Arc::new(Socket {
            protocol: None,
            fail_dispose: false,
            reads: AtomicUsize::new(0),
            disposed: AtomicUsize::new(0),
        });
        assert!(matches!(
            drive(
                &receive(&f.storage, &f.cleanup, &f.memory, &f.execution, next.clone()),
                &f.frames
            )?,
            Exit::Fail(WebSocketError::Memory(MemoryError::NoSlot))
        ));
        assert_eq!(
            next.reads.load(Ordering::SeqCst),
            0,
            "payload refusal reached provider"
        );
        assert_eq!(next.disposed.load(Ordering::SeqCst), 1);
    }
    drop(escaped);
    assert_eq!(alias.as_ref(), "hello");
    let next = Arc::new(Socket {
        protocol: None,
        fail_dispose: false,
        reads: AtomicUsize::new(0),
        disposed: AtomicUsize::new(0),
    });
    assert!(matches!(
        drive(
            &receive(&f.storage, &f.cleanup, &f.memory, &f.execution, next.clone()),
            &f.frames
        )?,
        Exit::Fail(WebSocketError::Memory(MemoryError::NoSlot))
    ));
    assert_eq!(next.reads.load(Ordering::SeqCst), 0);
    drop(alias);
    assert!(
        matches!(drive(&receive(&f.storage,&f.cleanup,&f.memory,&f.execution,next.clone()),&f.frames)?,Exit::Success(WebSocketReceive::Message(WebSocketMessage::Text(text))) if text.as_ref()=="hello")
    );
    assert_eq!(next.reads.load(Ordering::SeqCst), 1);
    verify_late_acquired_socket_disposal(&f)
}

/// Transport fixture that can request cancellation immediately after forming an owned connection.
struct LateConnect {
    /// Whether to request the admitted token after the socket has disposal authority.
    cancel: bool,
    /// Socket whose opening and disposal are observed by the fixture.
    socket: Arc<Socket>,
}
impl WebSocketTransport for LateConnect {
    /// Admits both connecting and disposal before opening and optionally signals cancellation after ownership transfers.
    fn connect(
        &self,
        _: WebSocketConnectOptions,
        cancellation: Cancellation,
        frames: &crate::memory::FramePool<'static>,
    ) -> Result<TransportFuture<OwnedWebSocket>, MemoryError> {
        let disposing = crate::PreparedTransportFuture::reserve(frames, dispose_test_socket)?;
        let socket = self.socket.clone();
        let cancel = self.cancel;
        TransportFuture::prepare(frames, move || async move {
            // Both provider-work and disposal frames are admitted before this
            // fake native opening begins. Request its exact passed token only
            // after the acquired owner carries its immutable disposal authority.
            socket.reads.fetch_add(1, Ordering::SeqCst);
            let owned = OwnedWebSocket::new(socket.clone(), disposing.bind(socket));
            if cancel {
                let _ = cancellation.request();
            }
            Ok(owned)
        })
    }
}
impl HasWebSocketTransport for LateConnect {
    /// Uses the environment itself as the fixture transport.
    type Transport = Self;
    /// Exposes this fixture as the configured transport.
    fn websocket_transport(&self) -> &Self {
        self
    }
}
#[test]
/// Checks that cancellation after successful connect disposes the late socket before publishing interruption.
fn normal_connect_late_success_is_disposed_before_interruption_publication()
-> Result<(), Box<dyn std::error::Error>> {
    run_connect_case(None, false, true, false)
}
#[test]
/// Checks that invalid negotiation skips the body and retains cleanup failure alongside metadata rejection.
fn negotiated_metadata_rejection_finalizes_before_body_and_preserves_failure()
-> Result<(), Box<dyn std::error::Error>> {
    for (protocol, fail, cancel) in [
        (Some("unoffered"), false, false),
        (Some("unoffered"), true, false),
        (Some("unoffered"), true, true),
        (Some("ok"), false, false),
        (None, false, false),
    ] {
        run_connect_case(protocol, fail, cancel, false)?;
    }
    Ok(())
}
#[test]
/// Checks that failed socket admission retains the original typed capacity mapper.
fn socket_acquisition_refusal_preserves_its_original_mapper()
-> Result<(), Box<dyn std::error::Error>> {
    run_connect_case(None, false, false, true)
}
struct ConnectFixture {
    _memory: crate::memory::Memory<'static>,
    recipes: crate::memory::FramePool<'static>,
    frames: RunFrames,
    cleanup: crate::PreparedCleanupConfig<WebSocketError>,
    metadata: WebSocketMetadataMemory,
    memory: WebSocketMemory,
    scopes: crate::PreparedScopePool<WebSocketError>,
    execution: crate::PreparedScopedExecution<WebSocketError>,
    storage: crate::EffectConstruction<LateConnect, WebSocketError>,
}
fn prepare_connect_fixture() -> Result<ConnectFixture, Box<dyn std::error::Error>> {
    let region = RegionId(0);
    let bytes = Bytes::new(8 * 1024 * 1024);
    let prepared = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let layout = Layout::from_size_align(16384, 64)?;
    let recipes = prepared.frames(region, 64, layout)?;
    let frames = RunFrames::new(
        prepared.frames(region, 128, layout)?,
        prepared.frames(region, 64, layout)?,
    )?
    .with_cancellation(&prepared, region, 8, 8)?;
    let cleanup = crate::PreparedCleanupConfig::new(
        crate::PreparedCleanupPool::prepare(&prepared, region, 16, 4)?,
        prepared.frames(
            region,
            16,
            crate::PreparedCleanupPool::<WebSocketError>::frame_layout(),
        )?,
    );
    let metadata = WebSocketMetadataMemory::prepare(
        &prepared,
        region,
        WebSocketMetadataCapacity {
            uris: 1,
            uri_bytes: 128,
            protocol_sets: 2,
            protocols_per_set: 2,
            protocol_bytes: 32,
            close_descriptions: 1,
            close_description_bytes: 128,
        },
    )?;
    let memory = WebSocketMemory::prepare(
        &prepared,
        region,
        WebSocketMemoryCapacity {
            connections: 1,
            operations: NonZeroUsize::MIN,
            send_waiters: 1,
            receive_waiters: 1,
            close_waiters: 1,
            drain_listeners: 1,
            retained_messages: 1,
            message_bytes: 8,
        },
        &recipes,
        &cleanup,
        &metadata,
    )?;
    let scopes = crate::effect_scope! {prepare_pool;memory:prepared,metadata:region,scopes:1,limits:crate::PreparedScopeLimits {finalizers:1,segments:0},callbacks:prepared.frames(region,16,layout)?,cleanup:cleanup.try_clone()?,}?;
    let execution = crate::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
    let storage: crate::EffectConstruction<LateConnect, WebSocketError> =
        crate::effect! {construction;pool:&recipes,on_capacity:WebSocketError::Memory,}?;
    let sealed = prepared.seal();
    Ok(ConnectFixture {
        _memory: sealed,
        recipes,
        frames,
        cleanup,
        metadata,
        memory,
        scopes,
        execution,
        storage,
    })
}
fn assert_connect_outcome(
    cancel: bool,
    protocol: Option<&'static str>,
    fail_dispose: bool,
    outcome: Exit<(), WebSocketError>,
) -> Result<(), Box<dyn std::error::Error>> {
    match (cancel, protocol, fail_dispose, outcome) {
        (true, _, false, Exit::Interrupted)
        | (
            false,
            Some("unoffered"),
            false,
            Exit::Fail(WebSocketError::InvalidProtocol(WebSocketProtocolError::Unoffered)),
        )
        | (false, _, false, Exit::Success(())) => (),
        (cancel, Some("unoffered"), true, Exit::FinalizationFailed(details)) => {
            if cancel {
                assert!(matches!(
                    details.primary,
                    crate::PrimaryOutcome::WasInterrupted
                ));
            } else {
                assert!(matches!(
                    details.primary,
                    crate::PrimaryOutcome::Failed(WebSocketError::InvalidProtocol(
                        WebSocketProtocolError::Unoffered
                    ))
                ));
            }
            assert!(
                matches!(details.first,crate::CleanupFailure::ReleaseFailure(WebSocketError::Transport {operation:WebSocketOperation::Dispose,cause}) if cause.kind()==crate::DefectKind::Library(crate::LibraryDefect::ProviderClosed))
            );
            assert!(details.rest.is_empty());
        }
        (_, _, _, outcome) => {
            return Err(format!("negotiation handoff lost outcome: {outcome:?}").into());
        }
    }
    Ok(())
}
/// Runs a scoped connect case with controlled negotiation, cancellation, disposal, or acquisition refusal.
fn run_connect_case(
    protocol: Option<&'static str>,
    fail_dispose: bool,
    cancel: bool,
    refused: bool,
) -> Result<(), Box<dyn std::error::Error>> {
    let f = prepare_connect_fixture()?;
    let socket = Arc::new(Socket {
        protocol,
        fail_dispose,
        reads: AtomicUsize::new(0),
        disposed: AtomicUsize::new(0),
    });
    let environment = Arc::new(LateConnect {
        cancel,
        socket: socket.clone(),
    });
    let body_calls = Arc::new(AtomicUsize::new(0));
    let called = body_calls.clone();
    let body_storage = f.storage.try_clone()?;
    let program = if refused {
        let inner = crate::effect! {construction;pool:&f.recipes,on_capacity:|_|WebSocketError::InvalidMessage(InvalidWebSocketMessage::UnexpectedMessageStart),}?;
        let acquire = Effect::construction_refused(&inner, MemoryError::NoSlot);
        crate::effect_socket! {storage:&f.storage,cleanup:&f.cleanup,memory:&f.memory,execution:&f.execution,
            limits:WebSocketLimits {max_message_bytes:NonZeroUsize::MIN.saturating_add(7),receive_buffer_bytes:NonZeroUsize::MIN.saturating_add(7),close_timeout:Duration::from_secs(1)},acquire:acquire,
            body:move |_| {called.fetch_add(1,Ordering::SeqCst);crate::effect_sync! {storage:&body_storage,body:||(),}},
        }
    } else {
        crate::effect_socket! {connection;storage:&f.storage,cleanup:&f.cleanup,memory:&f.memory,execution:&f.execution,
            options:WebSocketConnectOptions {uri:f.metadata.uri("ws://fixture.invalid/late")?,headers:crate::http::HttpHeaders::default(),subprotocols:f.metadata.protocols(["ok","ok"])?,
                limits:WebSocketLimits {max_message_bytes:NonZeroUsize::MIN.saturating_add(7),receive_buffer_bytes:NonZeroUsize::MIN.saturating_add(7),close_timeout:Duration::from_secs(1)}},
            body:move |_| {called.fetch_add(1,Ordering::SeqCst);crate::effect_sync! {storage:&body_storage,body:||(),}},
        }
    };
    let outcome = {
        let mut future = pin!(program.run_with_frames(environment, f.frames.try_clone()?));
        let mut outcome = None;
        for _ in 0..4096 {
            if let Poll::Ready(exit) = future
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
            {
                outcome = Some(exit);
                break;
            }
        }
        outcome.ok_or(MemoryError::Busy)?
    };
    drop(program);
    if refused {
        assert!(matches!(
            outcome,
            Exit::Fail(WebSocketError::InvalidMessage(
                InvalidWebSocketMessage::UnexpectedMessageStart
            ))
        ));
        assert_eq!(body_calls.load(Ordering::SeqCst), 0);
        assert_eq!(socket.reads.load(Ordering::SeqCst), 0);
        assert_eq!(socket.disposed.load(Ordering::SeqCst), 0);
    } else {
        assert_connect_outcome(cancel, protocol, fail_dispose, outcome)?;
        assert_eq!(
            body_calls.load(Ordering::SeqCst),
            usize::from(!cancel && protocol != Some("unoffered"))
        );
        assert_eq!(socket.reads.load(Ordering::SeqCst), 1);
        assert_eq!(
            socket.disposed.load(Ordering::SeqCst),
            1,
            "normal connect lost prepared native disposal"
        );
    }
    assert_eq!(f.memory.owners.active(), 0);
    assert_eq!(f.scopes.active(), 0);
    assert_eq!(f.frames.work.active(), 0);
    assert_eq!(f.frames.cleanup.active(), 0);
    assert_eq!(f.recipes.active(), 0);
    Ok(())
}

#[test]
/// Checks borrowed native byte addresses survive regional transfer and sharing requires capacity admission.
fn native_bytes_move_without_copy_and_share_only_after_regional_admission()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::telemetry::counted_test_allocations;
    let region = RegionId(0);
    let bytes = Bytes::new(1024 * 1024);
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
    let layout = Layout::from_size_align(512, 64)?;
    let frames = memory.frames(region, 1, layout)?;
    let empty = memory.frames(region, 0, layout)?;
    // Deliberately retain native Vec-backed Bytes that could allocate a shared
    // native control on its first clone; this path must never clone it.
    let native = bytes::Bytes::from(vec![1u8, 2, 3, 4]);
    let address = native.as_ptr();
    let refused = bytes::Bytes::from_static(b"refused");
    let _sealed = memory.seal();
    let (_, positive) = counted_test_allocations(|| std::hint::black_box(Box::new(5usize)));
    assert!(positive > 0);
    let (result, allocations) = counted_test_allocations(|| {
        assert!(matches!(
            WebSocketMessage::Binary(refused.into()).admit(&empty),
            Err(MemoryError::NoSlot)
        ));
        let native = WebSocketBytes::from(native);
        assert_eq!(native.as_ptr(), address);
        assert!(matches!(
            native.try_clone(),
            Err(MemoryError::MissingRuntimeStorage)
        ));
        let message = WebSocketMessage::Binary(native).admit(&frames)?;
        let alias = message.try_clone()?;
        drop(message);
        match &alias {
            WebSocketMessage::Binary(bytes) => {
                assert_eq!(bytes.as_ptr(), address);
                assert_eq!(&**bytes, &[1, 2, 3, 4]);
            }
            WebSocketMessage::Text(_) => return Err(MemoryError::UnsupportedRunContract),
        }
        assert_eq!(frames.active(), 1);
        Ok::<_, MemoryError>(alias)
    });
    let alias = result?;
    assert_eq!(
        allocations, 0,
        "native byte adaptation copied or cloned native storage"
    );
    let allocations = std::thread::spawn(move || counted_test_allocations(|| drop(alias)).1)
        .join()
        .map_err(|_| "native owner retirement panicked")?;
    assert_eq!(allocations, 0);
    assert_eq!(frames.active(), 0);
    let message =
        WebSocketMessage::Binary(bytes::Bytes::from_static(b"reuse").into()).admit(&frames)?;
    drop(message);
    assert_eq!(frames.active(), 0);
    Ok(())
}
