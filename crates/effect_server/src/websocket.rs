//! Native axum WebSocket handshakes and core-owned duplex session adaptation.

use crate::{
    HasRequest, HttpMethodSet, Request, Router, ServerError, effect_from_result, effect_socket,
    effect_sync, effect_try_future, endpoint, registered, router, server,
};
use axum::extract::ws::{Message, WebSocket as NativeSocket, WebSocketUpgrade};
use effect::{
    Cancellation, Defect, Effect, ResourceValue, TransportFuture, WebSocket, WebSocketCloseInfo,
    WebSocketConnection, WebSocketFragmentKind, WebSocketFrame, WebSocketLimits, WebSocketMessage,
    effect, service,
};
use futures_util::{SinkExt, StreamExt};
use http::{HeaderValue, Method};
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex};
use tokio::select;

mod callbacks;
mod handshake;
mod native_payload;
mod publication;
use callbacks::PolicyCallbacks;
pub use publication::{PendingUpgrade, UpgradeReply};

/// Explicit native buffer/handshake configuration; axum owns protocol validation.
pub struct WebSocketOptions {
    /// Native receive-buffer allocation, measured in bytes.
    pub read_buffer_bytes: NonZeroUsize,
    /// Native write-buffer allocation, measured in bytes.
    pub write_buffer_bytes: NonZeroUsize,
    /// Maximum native pending write-buffer bytes.
    pub max_write_buffer_bytes: NonZeroUsize,
    /// Maximum native frame bytes.
    pub max_frame_bytes: NonZeroUsize,
    /// Core message/receive/close policy, all explicitly selected.
    pub limits: WebSocketLimits,
    /// Server-preferred subprotocols passed to axum's native negotiation.
    pub protocols: effect::WebSocketProtocols,
    /// Native acceptance of unmasked frames is explicit and normally selected false by the caller.
    pub accept_unmasked_frames: bool,
}
/// Checked native HTTP extension installed by [`crate::Server::websockets`].
///
/// Read `WebSocketOptionsExtension` from request extensions, then call
/// [`Self::get`] before using its configuration. Native extension cloning can
/// refuse a regional alias; the original options and allocator remain intact.
pub struct WebSocketOptionsExtension(
    Result<
        effect::memory::RegionalOwner<WebSocketOptions, effect::memory::RegionAllocator<'static>>,
        effect::memory::MemoryError,
    >,
);
impl Clone for WebSocketOptionsExtension {
    fn clone(&self) -> Self {
        Self(
            self.0
                .as_ref()
                .map_err(|error| *error)
                .and_then(effect::memory::RegionalOwner::try_clone),
        )
    }
}
impl WebSocketOptionsExtension {
    /// Borrow admitted options, preserving an exact native-copy refusal.
    ///
    /// # Errors
    ///
    /// Returns the exact ownership refusal recorded when native metadata copied
    /// this extension; no options are fabricated on refusal.
    pub fn get(&self) -> Result<&WebSocketOptions, effect::memory::MemoryError> {
        self.0
            .as_ref()
            .map(|options| &**options)
            .map_err(|error| *error)
    }
}
impl WebSocketOptions {
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if the selected protocol storage cannot be
    /// retained. The original options remain unchanged.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            read_buffer_bytes: self.read_buffer_bytes,
            write_buffer_bytes: self.write_buffer_bytes,
            max_write_buffer_bytes: self.max_write_buffer_bytes,
            max_frame_bytes: self.max_frame_bytes,
            limits: self.limits,
            protocols: self.protocols.try_clone()?,
            accept_unmasked_frames: self.accept_unmasked_frames,
        })
    }
}
async fn dispose_socket(socket: &AxumSocket) {
    let _ = socket.abort.request();
    socket.send.value().lock().await.take();
    socket.receive.value().lock().await.take();
}
/// Region payload and exact fresh-partition demand for [`WebSocketUpgradeMemory`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WebSocketUpgradeMemoryDemand {
    /// Raw region payload bytes, excluding region allocator headers and padding.
    pub region_bytes: effect::memory::Bytes,
    /// Exact fresh-partition demand (bytes, alignment, and allocation count) inside `RegionAllocator`.
    pub partition: crate::PartitionDemand,
}
/// Exact transport and capture frame layouts required by [`WebSocketPolicy`] and [`Router::websocket`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WebSocketFrameLayouts {
    /// Minimal padded envelope layout covering every transport frame reserved by the Axum WebSocket adapter.
    pub transport_frame: std::alloc::Layout,
    /// Exact layout of the shared native WebSocket slot frame (`AxumSocketSlot`).
    pub socket_slot: std::alloc::Layout,
    /// Exact layout of the split native send-half frame (`NativeSend`).
    pub send_half: std::alloc::Layout,
    /// Exact layout of the split native receive-half frame (`NativeReceive`).
    pub receive_half: std::alloc::Layout,
    /// Exact layout of the prepared session-disposal `PreparedTransportFuture` frame.
    pub disposal_future: std::alloc::Layout,
    /// Exact layout of the `AxumSocket::send` `TransportFuture` frame.
    pub send_future: std::alloc::Layout,
    /// Exact layout of the `AxumSocket::receive` `TransportFuture` frame.
    pub receive_future: std::alloc::Layout,
    /// Exact layout of the `AxumSocket::close` `TransportFuture` frame.
    pub close_future: std::alloc::Layout,
    /// Exact layout of one `WebSocketPolicy<E, R>` captured on `EffectConstruction`.
    pub policy_capture: std::alloc::Layout,
    /// Minimum simultaneous transport frames per concurrent upgrade
    /// (`send_half` + `receive_half` + `socket_slot` + `disposal_future` + active send/close + active receive).
    pub transport_frames_per_upgrade: usize,
}
/// Caller-provisioned native upgrade deliveries, including receiver wake storage.
pub struct WebSocketUpgradeMemory {
    channels: effect::PreparedOneshotPool<()>,
    publications: effect::memory::RegionalOwner<
        crate::prepared_request_storage::Pool<publication::UpgradeState>,
        effect::memory::RegionAllocator<'static>,
    >,
    aborts: effect::PreparedCancellationPool,
}
impl WebSocketUpgradeMemory {
    /// Compute raw region payload bytes (excluding allocator headers/padding) for preparing
    /// `WebSocketUpgradeMemory`.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout if upgrade or abort capacities cannot be represented.
    pub fn storage_bytes(
        upgrades: usize,
        abort_listeners_per_upgrade: usize,
    ) -> Result<effect::memory::Bytes, effect::memory::MemoryError> {
        let channels = upgrades
            .checked_mul(2)
            .ok_or(effect::memory::MemoryError::InvalidLayout)?;
        effect::PreparedOneshotPool::<()>::storage_bytes(channels)?
            .checked_add(crate::prepared_request_storage::Pool::<
                publication::UpgradeState,
            >::storage_bytes(upgrades)?)?
            .checked_add(effect::memory::RegionalOwner::<
                crate::prepared_request_storage::Pool<publication::UpgradeState>,
                effect::memory::RegionAllocator<'static>,
            >::storage_bytes())?
            .checked_add(effect::PreparedCancellationPool::storage_bytes(
                upgrades,
                abort_listeners_per_upgrade,
            )?)
    }
    /// Compute exact fresh-partition demand (bytes, alignment, allocation count) for preparing
    /// `WebSocketUpgradeMemory` inside a `RegionAllocator` partition.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout if upgrade or abort capacities cannot be represented.
    pub fn partition_demand(
        upgrades: usize,
        abort_listeners_per_upgrade: usize,
    ) -> Result<crate::PartitionDemand, effect::memory::MemoryError> {
        use crate::partition_demand::{
            prepared_cancellation_pool_demand, prepared_oneshot_demand, regional_owner_demand,
        };
        let channels = upgrades
            .checked_mul(2)
            .ok_or(effect::memory::MemoryError::InvalidLayout)?;
        prepared_oneshot_demand::<()>(channels)?
            .checked_add(crate::prepared_request_storage::Pool::<
                publication::UpgradeState,
            >::partition_demand(upgrades)?)?
            .checked_add(regional_owner_demand::<
                crate::prepared_request_storage::Pool<publication::UpgradeState>,
            >()?)?
            .checked_add(prepared_cancellation_pool_demand(
                upgrades,
                abort_listeners_per_upgrade,
            )?)
    }
    /// Compute combined raw storage bytes and exact fresh-partition demand for `WebSocketUpgradeMemory`.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout if upgrade or abort capacities cannot be represented.
    pub fn demand(
        upgrades: usize,
        abort_listeners_per_upgrade: usize,
    ) -> Result<WebSocketUpgradeMemoryDemand, effect::memory::MemoryError> {
        Ok(WebSocketUpgradeMemoryDemand {
            region_bytes: Self::storage_bytes(upgrades, abort_listeners_per_upgrade)?,
            partition: Self::partition_demand(upgrades, abort_listeners_per_upgrade)?,
        })
    }
    ///
    /// # Errors
    ///
    /// Propagates selected-region allocation, channel, publication and abort-token
    /// pool failures, or invalid layout when channel demand cannot be represented.
    pub fn prepare(
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        upgrades: usize,
        abort_listeners_per_upgrade: usize,
    ) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            channels: effect::PreparedOneshotPool::prepare(
                memory,
                region,
                upgrades
                    .checked_mul(2)
                    .ok_or(effect::memory::MemoryError::InvalidLayout)?,
            )?,
            publications: effect::memory::RegionalOwner::try_new_in(
                crate::prepared_request_storage::Pool::prepare(memory, region, upgrades)?,
                memory.allocator(region)?,
            )?,
            aborts: effect::PreparedCancellationPool::prepare(
                memory,
                region,
                upgrades,
                abort_listeners_per_upgrade,
            )?,
        })
    }
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if channel, publication or abort-token storage
    /// cannot be retained. The original upgrade storage remains unchanged.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            channels: self.channels.try_clone()?,
            publications: self.publications.try_clone()?,
            aborts: self.aborts.try_clone()?,
        })
    }
}
/// Effect-owned authorization/handshake decision. Construction does not authenticate a request.
pub struct WebSocketPolicy<E: Send + 'static, R: Send + Sync + 'static> {
    storage: effect::EffectConstruction<R, E>,
    cleanup: effect::PreparedCleanupConfig<E>,
    memory: effect::WebSocketMemory,
    execution: effect::PreparedScopedExecution<E>,
    upgrades: WebSocketUpgradeMemory,
    /// Selected native options used after authorization.
    options: WebSocketOptions,
    /// One concrete group in the caller's recipe pool; dynamic dispatch is
    /// plain typed function pointers paired with its exact erased owner.
    callbacks: PolicyCallbacks<E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> WebSocketPolicy<E, R> {
    /// Exact compiler-derived transport and policy-capture frame layouts required for
    /// [`WebSocketPolicy`] and [`Router::websocket`].
    ///
    /// # Errors
    ///
    /// Returns `MemoryError::InvalidLayout` if the combined transport envelope layout cannot be represented.
    pub fn frame_layouts() -> Result<WebSocketFrameLayouts, effect::memory::MemoryError> {
        fn transport_closure_layout<Arg, Factory, P, T, Err>(
            _: impl FnOnce(Arg) -> Factory,
        ) -> std::alloc::Layout
        where
            Factory: FnOnce() -> P + Send + 'static,
            P: std::future::Future<Output = Result<T, Err>> + Send + 'static,
            Err: From<Defect>,
        {
            TransportFuture::<T, Err>::layout::<Factory, P>()
        }
        fn prepared_transport_layout<I, F, P, T, Err>(_: F) -> std::alloc::Layout
        where
            I: Send + 'static,
            F: FnOnce(I) -> P + Send + 'static,
            P: std::future::Future<Output = Result<T, Err>> + Send + 'static,
            Err: From<Defect>,
        {
            effect::PreparedTransportFuture::<I, F, P, T, Err>::layout()
        }
        let socket_slot = std::alloc::Layout::new::<AxumSocketSlot>();
        let send_half = std::alloc::Layout::new::<NativeSend>();
        let receive_half = std::alloc::Layout::new::<NativeReceive>();
        let disposal_future = prepared_transport_layout(publication::session_release);
        let send_future =
            transport_closure_layout(|args: AxumSendArgs| move || axum_send_future(args));
        let receive_future =
            transport_closure_layout(|args: AxumReceiveArgs| move || axum_receive_future(args));
        let close_future =
            transport_closure_layout(|args: AxumCloseArgs| move || axum_close_future(args));
        let transport_frame = crate::partition_demand::layout_envelope(&[
            socket_slot,
            send_half,
            receive_half,
            disposal_future,
            send_future,
            receive_future,
            close_future,
        ])?;
        Ok(WebSocketFrameLayouts {
            transport_frame,
            socket_slot,
            send_half,
            receive_half,
            disposal_future,
            send_future,
            receive_future,
            close_future,
            policy_capture: std::alloc::Layout::new::<Self>(),
            transport_frames_per_upgrade: 6,
        })
    }
    /// Exact compiler-derived recipe-frame capture layout for the three callbacks passed to
    /// [`WebSocketPolicy::new`].
    #[must_use]
    pub const fn callback_capture_layout<A, O, N>() -> std::alloc::Layout
    where
        A: Fn(Request) -> Effect<(), E, R> + Send + Sync + 'static,
        O: Fn(effect::WebSocketError) -> E + Send + Sync + 'static,
        N: Fn(ServerError) -> E + Send + Sync + 'static,
    {
        std::alloc::Layout::new::<(A, O, N)>()
    }
    fn authorize(&self, request: Request) -> Effect<(), E, R> {
        self.callbacks.authorize(&self.storage, request)
    }
    fn map_native(&self, error: ServerError) -> E {
        self.callbacks.native(&self.storage, error)
    }

    /// Select explicit native bounds and real trusted authorization before upgrade.
    ///
    /// # Errors
    ///
    /// Returns a configuration error for incompatible native buffer bounds or
    /// invalid subprotocol text, or a memory refusal while retaining selected
    /// storage and capturing the callback group.
    pub fn new(
        resources: &effect::websocket::WebSocketResources<'_, E, R>,
        upgrades: &WebSocketUpgradeMemory,
        options: WebSocketOptions,
        authorize: impl Fn(Request) -> Effect<(), E, R> + Send + Sync + 'static,
        on_error: impl Fn(effect::WebSocketError) -> E + Send + Sync + 'static,
        native_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
    ) -> Result<Self, ServerError> {
        let &effect::websocket::WebSocketResources {
            storage,
            cleanup,
            memory,
            execution,
        } = resources;
        if options.max_write_buffer_bytes.get() <= options.write_buffer_bytes.get() {
            return Err(ServerError::StaticConfiguration(
                "WebSocket maximum write buffer must exceed write buffer",
            ));
        }
        // Match pinned http::HeaderValue::to_str's visible-ASCII acceptance
        // without allocating a temporary native HeaderValue during admission.
        for protocol in options.protocols.iter() {
            if !protocol
                .bytes()
                .all(|byte| (32..127).contains(&byte) || byte == b'\t')
            {
                return Err(ServerError::StaticConfiguration(
                    "WebSocket subprotocol UTF-8",
                ));
            }
        }
        let callbacks = PolicyCallbacks::new(storage, authorize, on_error, native_error)
            .map_err(ServerError::Memory)?;
        Ok(Self {
            storage: storage.try_clone().map_err(ServerError::Memory)?,
            cleanup: cleanup.try_clone().map_err(ServerError::Memory)?,
            memory: memory.try_clone().map_err(ServerError::Memory)?,
            execution: execution.try_clone().map_err(ServerError::Memory)?,
            upgrades: upgrades.try_clone().map_err(ServerError::Memory)?,
            options,
            callbacks,
        })
    }
}
/// Native registration marker ensures extraction occurs before request parts move into their owner.
#[derive(Clone)]
pub struct WebSocketRoute;
/// Regional or ordinary owner for one extracted native WebSocket upgrade.
pub struct RetiringUpgradeSlot(
    std::mem::ManuallyDrop<effect::memory::SharedSlot<'static, Mutex<Option<WebSocketUpgrade>>>>,
);
impl RetiringUpgradeSlot {
    fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self(std::mem::ManuallyDrop::new(self.0.try_clone()?)))
    }
}
impl Drop for RetiringUpgradeSlot {
    fn drop(&mut self) {
        // SAFETY: `self.0` is initialized once and taken only here.
        let slot = unsafe { std::mem::ManuallyDrop::take(&mut self.0) };
        if let Some(slot) = slot.into_last() {
            let upgrade = slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            drop(upgrade);
            drop(slot);
        }
    }
}
/// Backing representation for an extracted native WebSocket upgrade.
pub enum UpgradeSlotInner {
    /// Ordinary server path using an `Arc<Mutex<...>>`.
    Ordinary(Arc<Mutex<Option<WebSocketUpgrade>>>),
    /// Prepared server path using a pre-allocated regional slot; deferred error on `Clone` saturation.
    Prepared(Result<RetiringUpgradeSlot, effect::memory::MemoryError>),
}
/// One native upgrade owner; shared metadata does not clone the consumed handshake.
pub struct UpgradeSlot(pub(crate) UpgradeSlotInner);
impl Clone for UpgradeSlot {
    fn clone(&self) -> Self {
        Self(match &self.0 {
            UpgradeSlotInner::Ordinary(slot) => UpgradeSlotInner::Ordinary(Arc::clone(slot)),
            UpgradeSlotInner::Prepared(slot) => UpgradeSlotInner::Prepared(
                slot.as_ref()
                    .map_err(|error| *error)
                    .and_then(RetiringUpgradeSlot::try_clone),
            ),
        })
    }
}
impl UpgradeSlot {
    /// Wrap an upgrade on an ordinary non-prepared server.
    pub(crate) fn ordinary(upgrade: WebSocketUpgrade) -> Self {
        Self(UpgradeSlotInner::Ordinary(Arc::new(Mutex::new(Some(
            upgrade,
        )))))
    }
    /// Wrap an upgrade inside a pre-allocated regional slot.
    pub(crate) fn prepared(
        slot: effect::memory::SlotLease<'static, Mutex<Option<WebSocketUpgrade>>>,
        upgrade: WebSocketUpgrade,
    ) -> Self {
        let displaced = slot
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(upgrade);
        drop(displaced);
        Self(UpgradeSlotInner::Prepared(Ok(RetiringUpgradeSlot(
            std::mem::ManuallyDrop::new(slot.share()),
        ))))
    }
    /// Take the upgrade once, propagating any deferred regional clone refusal.
    fn take(&self) -> Result<Option<WebSocketUpgrade>, effect::memory::MemoryError> {
        match &self.0 {
            UpgradeSlotInner::Ordinary(slot) => Ok(slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take()),
            UpgradeSlotInner::Prepared(Ok(slot)) => Ok(slot
                .0
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take()),
            UpgradeSlotInner::Prepared(Err(error)) => Err(*error),
        }
    }
}
type NativeSend =
    tokio::sync::Mutex<Option<futures_util::stream::SplitSink<NativeSocket, Message>>>;
type NativeReceive = tokio::sync::Mutex<Option<futures_util::stream::SplitStream<NativeSocket>>>;

/// Affine half ownership reserved before installing native upgrade callbacks.
struct AxumSocketAdmission {
    send: effect::memory::FrameReservation<'static, NativeSend>,
    receive: effect::memory::FrameReservation<'static, NativeReceive>,
    abort: Cancellation,
}
impl AxumSocketAdmission {
    fn reserve(
        frames: &effect::memory::FramePool<'static>,
        abort: Cancellation,
    ) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            send: frames.reserve()?,
            receive: frames.reserve()?,
            abort,
        })
    }
    fn bind(self, socket: NativeSocket) -> AxumSocket {
        let protocol = socket.protocol().cloned();
        let (send, receive) = socket.split();
        AxumSocket {
            send: self
                .send
                .initialize_shared(tokio::sync::Mutex::new(Some(send))),
            receive: self
                .receive
                .initialize_shared(tokio::sync::Mutex::new(Some(receive))),
            abort: self.abort,
            protocol,
        }
    }
}
/// Concurrent native send/receive owners; core retains assembly/close/finalization semantics.
struct AxumSocket {
    /// Independent sink lock permits duplex operation while a receive is pending.
    send: effect::memory::SharedFrameValue<NativeSend>,
    /// Independent stream lock owns native receive ordering.
    receive: effect::memory::SharedFrameValue<NativeReceive>,
    /// Cooperative abort releases pending native I/O through selection, never task abortion.
    abort: Cancellation,
    /// Selected native subprotocol retained as immutable metadata.
    protocol: Option<HeaderValue>,
}
/// The empty immutable owner and its disposal alias are admitted before open.
/// Once initialized, borrowing the socket never needs another counted alias.
struct AxumSocketSlot(std::sync::OnceLock<AxumSocket>);
impl AxumSocketSlot {
    fn get(&self) -> Result<&AxumSocket, effect::memory::MemoryError> {
        self.0
            .get()
            .ok_or(effect::memory::MemoryError::UnsupportedRunContract)
    }
}
impl WebSocket for AxumSocketSlot {
    fn send(
        &self,
        message: WebSocketMessage,
        cancellation: Cancellation,
        frames: &effect::memory::FramePool<'static>,
    ) -> Result<TransportFuture<()>, effect::memory::MemoryError> {
        self.get()?.send(message, cancellation, frames)
    }
    fn receive(
        &self,
        buffer: NonZeroUsize,
        cancellation: Cancellation,
        frames: &effect::memory::FramePool<'static>,
        description: effect::WebSocketTextStorage,
    ) -> Result<
        TransportFuture<WebSocketFrame, effect::WebSocketTransportError>,
        effect::memory::MemoryError,
    > {
        self.get()?
            .receive(buffer, cancellation, frames, description)
    }
    fn close(
        &self,
        cancellation: Cancellation,
        frames: &effect::memory::FramePool<'static>,
    ) -> Result<TransportFuture<()>, effect::memory::MemoryError> {
        self.get()?.close(cancellation, frames)
    }
    fn abort(&self) -> Result<(), Defect> {
        self.get()
            .map_err(|_| Defect::library(effect::LibraryDefect::PreparedConstructionUnbound))?
            .abort()
    }
    fn subprotocol(&self) -> Option<&str> {
        self.0.get()?.subprotocol()
    }
}
struct AxumSendArgs {
    send: effect::memory::SharedFrameValue<NativeSend>,
    message: WebSocketMessage,
    cancelled: effect::OwnedCancellationWait,
    aborted: effect::OwnedCancellationWait,
}
async fn axum_send_future(args: AxumSendArgs) -> Result<(), Defect> {
    let AxumSendArgs {
        send,
        message,
        cancelled,
        aborted,
    } = args;
    let message = native_payload::message(message)?;
    select! {
        () = cancelled.wait() => Err(Defect::static_message("WebSocket send cancelled")),
        () = aborted.wait() => Err(Defect::static_message("WebSocket aborted")),
        result = async {
            let mut send = send.value().lock().await;
            let sender = send.as_mut().ok_or_else(|| Defect::static_message("WebSocket send owner closed"))?;
            let result = sender.send(message).await;
            drop(send);
            result.map_err(|error| Defect::new(error.to_string()))
        } => result,
    }
}
struct AxumReceiveArgs {
    receive: effect::memory::SharedFrameValue<NativeReceive>,
    send: effect::memory::SharedFrameValue<NativeSend>,
    cancelled: effect::OwnedCancellationWait,
    aborted: effect::OwnedCancellationWait,
    description: effect::WebSocketTextStorage,
}
async fn axum_receive_future(
    args: AxumReceiveArgs,
) -> Result<WebSocketFrame, effect::WebSocketTransportError> {
    let AxumReceiveArgs {
        receive,
        send,
        cancelled,
        aborted,
        description,
    } = args;
    let mut cancelled = std::pin::pin!(cancelled.wait());
    let mut aborted = std::pin::pin!(aborted.wait());
    loop {
        let next = select! {
            () = &mut cancelled => return Err(Defect::static_message("WebSocket receive cancelled").into()),
            () = &mut aborted => return Err(Defect::static_message("WebSocket aborted").into()),
            result = async {
                let mut receive = receive.value().lock().await;
                match receive.as_mut() { Some(stream) => stream.next().await, None => None }
            } => result,
        };
        match next {
            Some(Ok(Message::Text(text))) => {
                return Ok(WebSocketFrame::Data {
                    kind: WebSocketFragmentKind::Text,
                    bytes: bytes::Bytes::from(text).into(),
                    end: true,
                });
            }
            Some(Ok(Message::Binary(bytes))) => {
                return Ok(WebSocketFrame::Data {
                    kind: WebSocketFragmentKind::Binary,
                    bytes: bytes.into(),
                    end: true,
                });
            }
            Some(Ok(Message::Close(frame))) => {
                select! {
                    ()=&mut cancelled=>return Err(Defect::static_message("WebSocket receive cancelled").into()),
                    ()=&mut aborted=>return Err(Defect::static_message("WebSocket aborted").into()),
                    result=async {let mut send=send.value().lock().await;let sender=send.as_mut().ok_or_else(||Defect::static_message("WebSocket send owner closed"))?;let result=sender.flush().await;drop(send);result.map_err(|error|Defect::new(error.to_string()))}=>result?,
                }
                return Ok(WebSocketFrame::Close(WebSocketCloseInfo {
                    status: frame.as_ref().map(|frame| frame.code),
                    description: match frame {
                        Some(frame) => Some(description.finish(frame.reason.as_str())?),
                        None => None,
                    },
                }));
            }
            Some(Ok(Message::Ping(_) | Message::Pong(_))) => {}
            Some(Err(error)) => return Err(Defect::new(error.to_string()).into()),
            None => {
                return Ok(WebSocketFrame::Close(WebSocketCloseInfo {
                    status: None,
                    description: None,
                }));
            }
        }
    }
}
struct AxumCloseArgs {
    send: effect::memory::SharedFrameValue<NativeSend>,
    cancelled: effect::OwnedCancellationWait,
    aborted: effect::OwnedCancellationWait,
}
async fn axum_close_future(args: AxumCloseArgs) -> Result<(), Defect> {
    let AxumCloseArgs {
        send,
        cancelled,
        aborted,
    } = args;
    select! {
        () = cancelled.wait() => Err(Defect::static_message("WebSocket close cancelled")),
        () = aborted.wait() => Err(Defect::static_message("WebSocket aborted")),
        result = async {
            let mut send = send.value().lock().await;
            match send.as_mut() {
                Some(send) => send.send(Message::Close(None)).await.map_err(|error| Defect::new(error.to_string())),
                None => Ok(()),
            }
        } => result,
    }
}
impl WebSocket for AxumSocket {
    /// Move one native message under send ownership and cooperative cancellation.
    fn send(
        &self,
        message: WebSocketMessage,
        cancellation: Cancellation,
        frames: &effect::memory::FramePool<'static>,
    ) -> Result<TransportFuture<()>, effect::memory::MemoryError> {
        let send = self.send.try_clone()?;
        let cancelled = cancellation.reserve_prepared_wait_owned()?;
        let aborted = self.abort.reserve_prepared_wait_owned()?;
        let args = AxumSendArgs {
            send,
            message,
            cancelled,
            aborted,
        };
        TransportFuture::prepare(frames, move || axum_send_future(args))
    }
    /// Pull native complete frames; axum handles control frames and core handles message limits.
    /// Flush the native peer-close acknowledgment before core disposal can drop either half.
    fn receive(
        &self,
        _buffer: NonZeroUsize,
        cancellation: Cancellation,
        frames: &effect::memory::FramePool<'static>,
        description: effect::WebSocketTextStorage,
    ) -> Result<
        TransportFuture<WebSocketFrame, effect::WebSocketTransportError>,
        effect::memory::MemoryError,
    > {
        let receive = self.receive.try_clone()?;
        let send = self.send.try_clone()?;
        let cancelled = cancellation.reserve_prepared_wait_owned()?;
        let aborted = self.abort.reserve_prepared_wait_owned()?;
        let args = AxumReceiveArgs {
            receive,
            send,
            cancelled,
            aborted,
            description,
        };
        TransportFuture::prepare(frames, move || axum_receive_future(args))
    }
    /// Start native close transmission; core joins peer close under its selected deadline.
    fn close(
        &self,
        cancellation: Cancellation,
        frames: &effect::memory::FramePool<'static>,
    ) -> Result<TransportFuture<()>, effect::memory::MemoryError> {
        let send = self.send.try_clone()?;
        let cancelled = cancellation.reserve_prepared_wait_owned()?;
        let aborted = self.abort.reserve_prepared_wait_owned()?;
        let args = AxumCloseArgs {
            send,
            cancelled,
            aborted,
        };
        TransportFuture::prepare(frames, move || axum_close_future(args))
    }
    /// Signal pending I/O cancellation; disposal below awaits ownership before dropping halves.
    fn abort(&self) -> Result<(), Defect> {
        let _ = self.abort.request();
        Ok(())
    }
    /// Borrow immutable subprotocol selection, using a shared native metadata handle.
    fn subprotocol(&self) -> Option<&str> {
        self.protocol.as_ref().and_then(|value| value.to_str().ok())
    }
}
fn websocket_registration<E: Send + 'static, R: Send + Sync + 'static>(
    effect: Effect<crate::Reply<E, R>, E, R>,
) -> Result<crate::Registered<E, R>, ServerError> {
    if let Some(error) = effect.construction_error() {
        return Err(ServerError::Memory(error));
    }
    Ok(registered! { endpoint: endpoint! { effect(effect) }, metadata(WebSocketRoute); })
}

fn take_native_upgrade(
    request: &Request,
) -> Result<Option<WebSocketUpgrade>, effect::memory::MemoryError> {
    request
        .with_extensions(|extensions| extensions.get::<UpgradeSlot>().cloned())
        .map_or_else(|| Ok(None), |slot| slot.take())
}

fn validate_websocket_options(request: &Request) -> Result<(), effect::memory::MemoryError> {
    request.with_extensions(|extensions| {
        extensions
            .get::<WebSocketOptionsExtension>()
            .map(WebSocketOptionsExtension::get)
            .transpose()
            .map(|_| ())
    })
}

fn configure_native_upgrade(
    upgrade: WebSocketUpgrade,
    options: &WebSocketOptions,
) -> WebSocketUpgrade {
    upgrade
        .read_buffer_size(options.read_buffer_bytes.get())
        .write_buffer_size(options.write_buffer_bytes.get())
        .max_write_buffer_size(options.max_write_buffer_bytes.get())
        .max_frame_size(options.max_frame_bytes.get())
        .max_message_size(options.limits.max_message_bytes.get())
        .accept_unmasked_frames(options.accept_unmasked_frames)
}

impl<E, R> Router<E, R>
where
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
{
    /// Register native GET/CONNECT upgrade methods with core-owned session execution.
    /// HTTP/2 extended CONNECT depends on the native serving/deployment support; this
    /// adapter does not certify an ingress proxy or invent another protocol stack.
    ///
    /// # Errors
    ///
    /// Propagates selected-storage ownership or callback-capture refusal and
    /// route registration errors. Session callbacks are deferred until execution.
    #[allow(clippy::too_many_lines)]
    pub fn websocket(
        self,
        path: &str,
        policy: WebSocketPolicy<E, R>,
        session: impl Fn(ResourceValue<WebSocketConnection>) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Result<Self, ServerError> {
        let storage = policy.storage.try_clone().map_err(ServerError::Memory)?;
        let policy = storage.capture(policy).map_err(ServerError::Memory)?;
        let session = storage.capture(session).map_err(ServerError::Memory)?;
        let effect = effect! {
            bind; storage: &storage,
            program: service! { storage: &storage, env: |env: &R| env.request().try_clone(), },
            body: move |request: Result<Request, effect::memory::MemoryError>| {
                let request = match request { Ok(request) => request, Err(error) => return Effect::construction_refused(&policy.value().storage, error) };
                if let Err(error) = validate_websocket_options(&request) {
                    return Effect::construction_refused(&policy.value().storage, error);
                }
                let upgrade_policy = match policy.try_clone() {
                    Ok(policy) => policy,
                    Err(error) => return Effect::construction_refused(&policy.value().storage, error),
                };
                let session = match session.try_clone() {
                    Ok(session) => session,
                    Err(error) => return Effect::construction_refused(&policy.value().storage, error),
                };
                let request_for_upgrade = match request.try_clone() { Ok(request) => request, Err(error) => return Effect::construction_refused(&policy.value().storage, error) };
                effect! {
                    bind; storage: &policy.value().storage,
                    program: policy.value().authorize(request),
                    body: move |()| {
                        let policy = &upgrade_policy;
                        let upgrade = match take_native_upgrade(&request_for_upgrade) {
                            Ok(upgrade) => upgrade,
                            Err(error) => {
                                return Effect::construction_refused(&policy.value().storage, error);
                            }
                        };
                        let Some(upgrade) = upgrade else {
                            return effect_from_result! { once; storage:&policy.value().storage,result: Err(policy.value().map_native(
                                ServerError::Invalid("native WebSocket upgrade unavailable".into()),
                            )), };
                        };
                        let options = &policy.value().options;
                        let upgrade = configure_native_upgrade(upgrade, options);
                        let handshake_protocols=match options.protocols.try_clone(){Ok(protocols)=>protocols,Err(error)=>return effect_from_result! {once;storage:&policy.value().storage,result:Err(policy.value().map_native(ServerError::Memory(error))),}};
                        let upgrade=match handshake::select(upgrade,handshake_protocols) {Ok(upgrade)=>upgrade,Err(error)=>return effect_from_result! {once;storage:&policy.value().storage,result:Err(policy.value().map_native(error)),}};
                        let protocols=match options.protocols.try_clone(){Ok(protocols)=>protocols,Err(error)=>return effect_from_result! {once;storage:&policy.value().storage,result:Err(policy.value().map_native(ServerError::Memory(error))),}};
                        let frames=match policy.value().memory.transport_frames(){Ok(frames)=>frames,Err(error)=>return effect_from_result! {once;storage:&policy.value().storage,result:Err(policy.value().map_native(ServerError::Memory(error))),}};
                        let abort = match policy.value().upgrades.aborts.reserve() {
                            Ok(abort) => abort,
                            Err(error) => return Effect::construction_refused(&policy.value().storage, error),
                        };
                        let halves = match AxumSocketAdmission::reserve(&frames, abort) {
                            Ok(halves) => halves,
                            Err(error) => return Effect::construction_refused(&policy.value().storage, error),
                        };
                        let socket = match frames.reserve::<AxumSocketSlot>() {
                            Ok(frame) => frame.initialize_shared(AxumSocketSlot(std::sync::OnceLock::new())),
                            Err(error) => return Effect::construction_refused(&policy.value().storage, error),
                        };
                        let disposal=match effect::PreparedTransportFuture::reserve(&frames,publication::session_release){Ok(disposal)=>disposal,Err(error)=>return Effect::construction_refused(&policy.value().storage,error)};
                        let disposing = disposal.bind(());
                        let response = match handshake::response_head(&request_for_upgrade, &upgrade) {
                            Ok(response) => response,
                            Err(error) => return effect_from_result! {once;storage:&policy.value().storage,result:Err(policy.value().map_native(error)),},
                        };
                        let pending = match publication::PendingUpgrade::prepare(&policy.value().upgrades, upgrade, halves, &socket) {
                            Ok(pending) => pending,
                            Err(error) => return Effect::construction_refused(&policy.value().storage,error),
                        };
                        let acquire_pending = match pending.try_clone() { Ok(pending) => pending, Err(error) => return Effect::construction_refused(&policy.value().storage, error) };
                        let native_callbacks=match policy.value().callbacks.try_clone(){Ok(callbacks)=>callbacks,Err(error)=>return Effect::construction_refused(&policy.value().storage,error)};
                        let socket_callbacks=match policy.value().callbacks.try_clone(){Ok(callbacks)=>callbacks,Err(error)=>return Effect::construction_refused(&policy.value().storage,error)};
                        let native_storage=match policy.value().storage.try_clone(){Ok(storage)=>storage,Err(error)=>return Effect::construction_refused(&policy.value().storage,error)};
                        let socket_storage=match policy.value().storage.try_clone(){Ok(storage)=>storage,Err(error)=>return Effect::construction_refused(&policy.value().storage,error)};
                        let acquire = effect_try_future! {
                            once;storage:&policy.value().storage, body: move |cancellation| async move {
                                acquire_pending.acquire(cancellation).await?;
                                Ok(effect::OwnedWebSocket::from_regional(socket, disposing).negotiate(protocols))
                            },
                            on_error: move |error| native_callbacks.native(&native_storage,error),
                        };
                        // This local source uses the policy's selected storage;
                        // its inline capacity mapper is exactly that capability.
                        if let Some(error)=acquire.construction_error() {return Effect::construction_refused(&policy.value().storage,error);}
                        let session = match session.try_clone() {
                            Ok(session) => session,
                            Err(error) => return Effect::construction_refused(&policy.value().storage, error),
                        };
                        let work = effect_socket! {
                            storage: &policy.value().storage, cleanup: &policy.value().cleanup,memory:&policy.value().memory,execution:&policy.value().execution,
                            limits: options.limits, acquire: acquire,
                            on_error: move |error| socket_callbacks.socket(&socket_storage,error),
                            body: move |socket| (session.value())(socket),
                        };
                        // Reject only the known local construction refusal;
                        // this is not a proof of later runtime admission.
                        if let Some(error)=work.construction_error() {return Effect::construction_refused(&policy.value().storage,error);}
                        let publication = match UpgradeReply::new(pending, &policy.value().storage, &policy.value().cleanup, &policy.value().callbacks) {
                            Ok(publication) => publication,
                            Err(error) => return Effect::construction_refused(&policy.value().storage,error),
                        };
                        effect_from_result! {
                            once;
                            storage: &policy.value().storage,
                            result: Ok(crate::Reply::native_upgrade(response, work, publication)),
                        }
                    },
                }
            },
        };
        let endpoint = websocket_registration(effect)?;
        router! { source: self, methods(HttpMethodSet::new(vec![Method::GET, Method::CONNECT])?, path, endpoint); }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> crate::Server<E, R> {
    /// Retain server-selected native WebSocket configuration in request metadata before resolution.
    /// Individual route policies remain responsible for trusted authorization and core session bounds.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if the selected construction storage cannot be
    /// retained for request metadata publication.
    pub fn websockets(
        self,
        storage: &effect::EffectConstruction<R, E>,
        options: effect::memory::RegionalOwner<
            WebSocketOptions,
            effect::memory::RegionAllocator<'static>,
        >,
    ) -> Result<Self, effect::memory::MemoryError> {
        // Native HTTP copies use an explicit checked extension handle rather
        // than an infallible regional owner. Each reader uses its fallible get().
        let stored = storage.try_clone()?;
        Ok(server! {
            source: self,
            before_environment(move |request: Request| {
                let storage = match stored.try_clone() { Ok(storage) => storage, Err(error) => return Effect::construction_refused(&stored,error) };
                let refusal = match stored.try_clone() { Ok(storage) => storage, Err(error) => return Effect::construction_refused(&stored,error) };
                let options = match options.try_clone() { Ok(options) => options, Err(error) => return Effect::construction_refused(&stored,error) };
                effect! {
                    bind; storage: &storage,
                    program: effect_sync! {storage:&storage,body:move || {
                        Ok::<_, effect::memory::MemoryError>((request.try_clone()?, options.try_clone()?))
                    },},
                    body: move |prepared| match prepared {
                        Ok((request, options)) => effect_sync! {once;storage:&refusal,body:move || request.insert_extension(WebSocketOptionsExtension(Ok(options))),},
                        Err(error) => Effect::construction_refused(&refusal, error),
                    },
                }
            }),
        })
    }
}

#[cfg(test)]
mod callback_tests;
