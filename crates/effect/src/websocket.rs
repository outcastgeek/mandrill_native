//! Transport-neutral WebSocket frames and scoped connections.
mod metadata;
mod owner;
pub use metadata::{
    WebSocketMetadataCapacity, WebSocketMetadataMemory, WebSocketMetadataText, WebSocketProtocol,
    WebSocketProtocolError, WebSocketProtocols, WebSocketTextStorage,
};
use owner::SocketHandle;

use crate::internal::destruction::MetadataLock;
use crate::{
    Cancellation, Clock, ClockError, Defect, Effect, Exit, HasClock, ResourceValue, TransportFuture,
};
use crate::{effect, effect_try_future, effect_try_sync, effect_uninterruptible};
use futures_util::future::{Either, select};
use std::num::NonZeroUsize;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::time::Duration;

/// Immutable transport bytes whose regional owner survives its connection.
pub struct WebSocketBytes(ByteOwner);
enum ByteOwner {
    Native(Arc<[u8]>),
    Owned(Vec<u8>),
    Transport(bytes::Bytes),
    FrameTransport(crate::memory::SharedFrameValue<bytes::Bytes>),
    Frame(crate::memory::SharedFrameValue<Vec<u8>>),
    Regional(Option<crate::memory::SharedSlot<'static, crate::memory::FixedVector<'static, u8>>>),
}
impl WebSocketBytes {
    /// Move existing native storage when the pinned Bytes conversion needs no
    /// new control. Otherwise return this exact owner for retained adaptation.
    ///
    /// # Errors
    /// Returns this original owner if native conversion would require another retained control or allocation.
    pub fn try_into_native_bytes(mut self) -> Result<bytes::Bytes, Self> {
        let owner = std::mem::replace(&mut self.0, ByteOwner::Regional(None));
        match owner {
            ByteOwner::Transport(bytes) => Ok(bytes),
            ByteOwner::Owned(bytes) if bytes.len() == bytes.capacity() => Ok(bytes.into()),
            owner @ (ByteOwner::Native(_)
            | ByteOwner::Owned(_)
            | ByteOwner::FrameTransport(_)
            | ByteOwner::Frame(_)
            | ByteOwner::Regional(_)) => {
                self.0 = owner;
                Err(self)
            }
        }
    }
    ///
    /// # Errors
    /// Returns missing-runtime-storage refusal for owned or native transport bytes requiring retained adaptation, or actual regional ownership refusal.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self(match &self.0 {
            ByteOwner::Native(bytes) => ByteOwner::Native(Arc::clone(bytes)),
            ByteOwner::Owned(_) | ByteOwner::Transport(_) => {
                return Err(crate::memory::MemoryError::MissingRuntimeStorage);
            }
            ByteOwner::FrameTransport(bytes) => ByteOwner::FrameTransport(bytes.try_clone()?),
            ByteOwner::Frame(bytes) => ByteOwner::Frame(bytes.try_clone()?),
            ByteOwner::Regional(bytes) => ByteOwner::Regional(
                bytes
                    .as_ref()
                    .map(crate::memory::SharedSlot::try_clone)
                    .transpose()?,
            ),
        }))
    }
    /// Adopt an explicitly selected immutable byte cell. The final owner clears
    /// and returns it, including when a native adapter retains the payload.
    #[must_use]
    pub fn from_regional(
        bytes: crate::memory::SlotLease<'static, crate::memory::FixedVector<'static, u8>>,
    ) -> Self {
        Self(ByteOwner::Regional(Some(bytes.share())))
    }
}
impl std::ops::Deref for WebSocketBytes {
    type Target = [u8];
    fn deref(&self) -> &[u8] {
        match &self.0 {
            ByteOwner::Native(bytes) => bytes,
            ByteOwner::Owned(bytes) => bytes,
            ByteOwner::Transport(bytes) => bytes.as_ref(),
            ByteOwner::FrameTransport(bytes) => bytes.value().as_ref(),
            ByteOwner::Frame(bytes) => bytes.value().as_slice(),
            ByteOwner::Regional(Some(bytes)) => bytes.as_slice(),
            ByteOwner::Regional(None) => &[],
        }
    }
}
impl AsRef<[u8]> for WebSocketBytes {
    fn as_ref(&self) -> &[u8] {
        self
    }
}
impl From<Arc<[u8]>> for WebSocketBytes {
    fn from(bytes: Arc<[u8]>) -> Self {
        Self(ByteOwner::Native(bytes))
    }
}
/// Transfer native byte ownership without copying its payload or cloning a
/// potentially promotable native control. Reusable send admission selects R.
impl From<bytes::Bytes> for WebSocketBytes {
    fn from(bytes: bytes::Bytes) -> Self {
        Self(ByteOwner::Transport(bytes))
    }
}
impl From<Vec<u8>> for WebSocketBytes {
    fn from(bytes: Vec<u8>) -> Self {
        Self(ByteOwner::Owned(bytes))
    }
}
impl Drop for WebSocketBytes {
    fn drop(&mut self) {
        if let ByteOwner::Regional(bytes) = &mut self.0
            && let Some(bytes) = bytes.take()
            && let Some(mut last) = bytes.into_last()
        {
            last.clear();
        }
    }
}
/// UTF-8 validated immutable transport text; cloning retains its exact owner.
pub struct WebSocketText(TextOwner);
enum TextOwner {
    Native(Arc<str>),
    Owned(String),
    Frame(crate::memory::SharedFrameValue<String>),
    Regional(WebSocketBytes),
}
impl WebSocketText {
    /// Exact-capacity owned UTF-8 can transfer its allocation directly. Shared
    /// regional/native owners remain intact for the retaining native adapter.
    ///
    /// # Errors
    /// Returns this original owner unless its exact-capacity owned UTF-8 allocation can transfer directly.
    pub fn try_into_native_bytes(self) -> Result<bytes::Bytes, Self> {
        match self.0 {
            TextOwner::Owned(text) if text.len() == text.capacity() => Ok(text.into()),
            owner @ (TextOwner::Native(_)
            | TextOwner::Owned(_)
            | TextOwner::Frame(_)
            | TextOwner::Regional(_)) => Err(Self(owner)),
        }
    }
    ///
    /// # Errors
    /// Returns missing-runtime-storage refusal for an owned string requiring retained adaptation, or actual regional ownership refusal.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self(match &self.0 {
            TextOwner::Native(text) => TextOwner::Native(Arc::clone(text)),
            TextOwner::Owned(_) => return Err(crate::memory::MemoryError::MissingRuntimeStorage),
            TextOwner::Frame(text) => TextOwner::Frame(text.try_clone()?),
            TextOwner::Regional(bytes) => TextOwner::Regional(bytes.try_clone()?),
        }))
    }
    fn regional(bytes: WebSocketBytes) -> Result<Self, WebSocketError> {
        std::str::from_utf8(&bytes)
            .map_err(|_| WebSocketError::InvalidMessage(InvalidWebSocketMessage::InvalidUtf8))?;
        Ok(Self(TextOwner::Regional(bytes)))
    }
}
impl std::ops::Deref for WebSocketText {
    type Target = str;
    fn deref(&self) -> &str {
        match &self.0 {
            TextOwner::Native(text) => text,
            TextOwner::Owned(text) => text,
            TextOwner::Frame(text) => text.value().as_str(),
            TextOwner::Regional(bytes) => {
                // SAFETY: only regional() constructs this variant after UTF-8 validation;
                // shared WebSocketBytes exposes no mutation and retains the same bytes.
                unsafe { std::str::from_utf8_unchecked(bytes) }
            }
        }
    }
}
impl std::fmt::Display for WebSocketText {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Display::fmt(&**self, formatter)
    }
}
impl AsRef<str> for WebSocketText {
    fn as_ref(&self) -> &str {
        self
    }
}
impl From<Arc<str>> for WebSocketText {
    fn from(text: Arc<str>) -> Self {
        Self(TextOwner::Native(text))
    }
}
impl From<String> for WebSocketText {
    fn from(text: String) -> Self {
        Self(TextOwner::Owned(text))
    }
}
/// An assembled, immutable text or binary message.
pub enum WebSocketMessage {
    /// Complete UTF-8 text message with retained immutable backing.
    Text(WebSocketText),
    /// Complete binary message with retained immutable backing.
    Binary(WebSocketBytes),
}
impl WebSocketMessage {
    fn admit(
        self,
        frames: &crate::memory::FramePool<'static>,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(match self {
            Self::Binary(mut bytes) => {
                let owner = std::mem::replace(&mut bytes.0, ByteOwner::Regional(None));
                match owner {
                    ByteOwner::Owned(value) => Self::Binary(WebSocketBytes(ByteOwner::Frame(
                        frames.reserve()?.initialize_shared(value),
                    ))),
                    ByteOwner::Transport(value) => Self::Binary(WebSocketBytes(
                        ByteOwner::FrameTransport(frames.reserve()?.initialize_shared(value)),
                    )),
                    owner @ (ByteOwner::Native(_)
                    | ByteOwner::FrameTransport(_)
                    | ByteOwner::Frame(_)
                    | ByteOwner::Regional(_)) => {
                        bytes.0 = owner;
                        Self::Binary(bytes)
                    }
                }
            }
            Self::Text(WebSocketText(TextOwner::Owned(text))) => Self::Text(WebSocketText(
                TextOwner::Frame(frames.reserve()?.initialize_shared(text)),
            )),
            message @ Self::Text(_) => message,
        })
    }
    ///
    /// # Errors
    /// Returns the selected text or byte ownership refusal without substituting a different backing domain.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        match self {
            Self::Text(text) => text.try_clone().map(Self::Text),
            Self::Binary(bytes) => bytes.try_clone().map(Self::Binary),
        }
    }
}
struct MessageBuffer(
    Option<crate::memory::SlotLease<'static, crate::memory::FixedVector<'static, u8>>>,
);
impl MessageBuffer {
    fn values(
        &mut self,
    ) -> Result<&mut crate::memory::FixedVector<'static, u8>, crate::memory::MemoryError> {
        self.0
            .as_deref_mut()
            .ok_or(crate::memory::MemoryError::UnsupportedRunContract)
    }
    fn finish(mut self) -> Result<WebSocketBytes, crate::memory::MemoryError> {
        self.0
            .take()
            .map(WebSocketBytes::from_regional)
            .ok_or(crate::memory::MemoryError::UnsupportedRunContract)
    }
}
fn append_message_fragment(
    kind: &mut Option<WebSocketFragmentKind>,
    fragment: WebSocketFragmentKind,
    bytes: &mut MessageBuffer,
    data: &WebSocketBytes,
    limit: NonZeroUsize,
) -> Result<(), WebSocketError> {
    match (*kind, fragment) {
        (None, WebSocketFragmentKind::Continuation) => {
            return Err(WebSocketError::InvalidMessage(
                InvalidWebSocketMessage::UnexpectedContinuation,
            ));
        }
        (None, start @ (WebSocketFragmentKind::Text | WebSocketFragmentKind::Binary)) => {
            *kind = Some(start);
        }
        (Some(_), WebSocketFragmentKind::Continuation) => {}
        (Some(_), WebSocketFragmentKind::Text | WebSocketFragmentKind::Binary) => {
            return Err(WebSocketError::InvalidMessage(
                InvalidWebSocketMessage::UnexpectedMessageStart,
            ));
        }
    }
    let target = bytes.values().map_err(WebSocketError::Memory)?;
    if data.len() > limit.get().saturating_sub(target.len()) {
        return Err(WebSocketError::MessageTooLarge { limit });
    }
    // The whole fragment fits both the protocol limit and
    // the startup-admitted buffer before copying any byte.
    for byte in data.iter().copied() {
        target.push_reserved(byte);
    }
    Ok(())
}

fn finish_message(
    bytes: MessageBuffer,
    kind: Option<WebSocketFragmentKind>,
) -> Exit<WebSocketReceive, WebSocketError> {
    let bytes = match bytes.finish() {
        Ok(bytes) => bytes,
        Err(error) => return Exit::Fail(WebSocketError::Memory(error)),
    };
    match kind {
        Some(WebSocketFragmentKind::Text) => match WebSocketText::regional(bytes) {
            Ok(text) => Exit::Success(WebSocketReceive::Message(WebSocketMessage::Text(text))),
            Err(error) => Exit::Fail(error),
        },
        Some(WebSocketFragmentKind::Binary) => {
            Exit::Success(WebSocketReceive::Message(WebSocketMessage::Binary(bytes)))
        }
        Some(WebSocketFragmentKind::Continuation) | None => Exit::Fail(
            WebSocketError::InvalidMessage(InvalidWebSocketMessage::UnexpectedContinuation),
        ),
    }
}

impl Drop for MessageBuffer {
    fn drop(&mut self) {
        if let Some(bytes) = self.0.as_mut() {
            bytes.clear();
        }
    }
}
/// The close code and reason observed or sent during a WebSocket close handshake.
pub struct WebSocketCloseInfo {
    /// The current status of this operation. Type: `Option<u16>`.
    pub status: Option<u16>,
    /// Optional human-readable description of the close event. Type: `Option<WebSocketMetadataText>`.
    pub description: Option<WebSocketMetadataText>,
}
impl WebSocketCloseInfo {
    ///
    /// # Errors
    /// Returns the actual memory refusal if close-description ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            status: self.status,
            description: self
                .description
                .as_ref()
                .map(WebSocketMetadataText::try_clone)
                .transpose()?,
        })
    }
}
#[derive(Debug)]
/// Native WebSocket failure or physical operation-storage admission refusal.
pub enum WebSocketTransportError {
    /// Native connection or protocol operation failed.
    Defect(Defect),
    /// Prepared storage could not admit the operation.
    Memory(crate::memory::MemoryError),
}
impl From<Defect> for WebSocketTransportError {
    fn from(defect: Defect) -> Self {
        Self::Defect(defect)
    }
}
impl From<crate::memory::MemoryError> for WebSocketTransportError {
    fn from(error: crate::memory::MemoryError) -> Self {
        Self::Memory(error)
    }
}
/// The next message or close event returned by a WebSocket receive operation.
pub enum WebSocketReceive {
    /// Deliver an assembled application message. Contains `WebSocketMessage`.
    Message(WebSocketMessage),
    /// The provider or stream has closed admission. Contains `WebSocketCloseInfo`.
    Closed(WebSocketCloseInfo),
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The operation phase associated with a WebSocket failure.
pub enum WebSocketOperation {
    /// Establish a transport connection.
    Connect,
    /// Write a message through the transport.
    Send,
    /// Read the next transport message.
    Receive,
    /// Close the resource or stream to further work.
    Close,
    /// Abort the in-flight operation and join its owned work.
    Abort,
    /// Release the owned native resource.
    Dispose,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// A typed reason a frame sequence cannot form a valid message.
pub enum InvalidWebSocketMessage {
    /// A continuation fragment arrived before a message start.
    UnexpectedContinuation,
    /// A new message began before the previous fragments ended.
    UnexpectedMessageStart,
    /// The utf8 failed validation.
    InvalidUtf8,
    /// A message fragment arrived after the close frame.
    FragmentAfterClose,
}
#[derive(Debug)]
/// A transport, protocol, capacity, or lifecycle failure in a WebSocket operation.
pub enum WebSocketError {
    /// Caller-funded construction or cleanup admission was refused.
    Memory(crate::memory::MemoryError),
    /// The provider has closed admission for new work.
    Closed,
    /// The peer subprotocol selection failed validation.
    InvalidProtocol(WebSocketProtocolError),
    /// The message exceeds the caller’s size bound.
    MessageTooLarge {
        /// The caller-supplied bound. Type: `NonZeroUsize`.
        limit: NonZeroUsize,
    },
    /// The message failed validation. Carries `InvalidWebSocketMessage`.
    InvalidMessage(InvalidWebSocketMessage),
    /// The selected transport provider failed.
    Transport {
        /// Registered operation associated with this value. Type: `WebSocketOperation`.
        operation: WebSocketOperation,
        /// Underlying defect retained with this failure. Type: `Defect`.
        cause: Defect,
    },
    /// The close handshake did not settle before its deadline.
    CloseTimeout,
}
#[derive(Clone, Copy)]
/// Explicit resource bounds for websocket.
pub struct WebSocketLimits {
    /// The encoded bytes for max message. Type: `NonZeroUsize`.
    pub max_message_bytes: NonZeroUsize,
    /// The encoded bytes for receive buffer. Type: `NonZeroUsize`.
    pub receive_buffer_bytes: NonZeroUsize,
    /// The timeout for close. Type: `Duration`.
    pub close_timeout: Duration,
}
/// Caller-supplied bounds and policies for opening a WebSocket connection.
pub struct WebSocketConnectOptions {
    /// WebSocket URI supplied to the transport. Type: `WebSocketMetadataText`.
    pub uri: WebSocketMetadataText,
    /// HTTP fields retained in caller regional storage.
    pub headers: crate::HttpHeaders,
    /// Ordered offered subprotocols retained in caller regional storage.
    pub subprotocols: WebSocketProtocols,
    /// Explicit resource bounds applied to this operation. Type: `WebSocketLimits`.
    pub limits: WebSocketLimits,
}
impl WebSocketConnectOptions {
    ///
    /// # Errors
    /// Returns the actual memory refusal if URI, headers, or offered-protocol ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            uri: self.uri.try_clone()?,
            headers: self.headers.try_clone()?,
            subprotocols: self.subprotocols.try_clone()?,
            limits: self.limits,
        })
    }
}
#[derive(Clone, Copy, PartialEq, Eq)]
/// The continuation or terminal role of a WebSocket frame fragment.
pub enum WebSocketFragmentKind {
    /// The message contains UTF-8 text.
    Text,
    /// The message contains binary data.
    Binary,
    /// More items remain after this response.
    Continuation,
}
/// One protocol frame consumed while assembling a WebSocket message.
pub enum WebSocketFrame {
    /// Deliver application data rather than a terminal control message.
    Data {
        /// Typed discriminator for this state. Type: `WebSocketFragmentKind`.
        kind: WebSocketFragmentKind,
        /// The owned encoded bytes. Type: `Vec<u8>`.
        bytes: WebSocketBytes,
        /// Whether this fragment terminates the current message. Type: `bool`.
        end: bool,
    },
    /// Close the resource or stream to further work. Contains `WebSocketCloseInfo`.
    Close(WebSocketCloseInfo),
}
/// Native transport owns its reactor.
///
/// abort must make admitted I/O settle;
/// dispose joins native ownership and is never substituted with future dropping.
/// A returned `Arc<dyn WebSocket>` uses Rust vtable dispatch; its concrete
/// implementation and vtable are never serialized or reused across processes.
pub trait WebSocket: Send + Sync + 'static {
    /// # Parameters
    /// - `message` (`WebSocketMessage`): Text or payload transferred to the selected consumer.
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `TransportFuture<()>`.
    ///
    /// # Errors
    /// Returns the selected transport frame or ownership admission refusal before native send is accepted; native completion failures belong to the returned future.
    fn send(
        &self,
        message: WebSocketMessage,
        cancellation: Cancellation,
        frames: &crate::memory::FramePool<'static>,
    ) -> Result<TransportFuture<()>, crate::memory::MemoryError>;
    /// # Parameters
    /// - `buffer` (`NonZeroUsize`): The buffer supplied to this operation.
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `TransportFuture<WebSocketFrame>`.
    ///
    /// # Errors
    /// Returns the selected transport frame or ownership admission refusal before native receive is accepted; native completion failures belong to the returned future.
    fn receive(
        &self,
        buffer: NonZeroUsize,
        cancellation: Cancellation,
        frames: &crate::memory::FramePool<'static>,
        description: WebSocketTextStorage,
    ) -> Result<TransportFuture<WebSocketFrame, WebSocketTransportError>, crate::memory::MemoryError>;
    /// # Parameters
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `TransportFuture<()>`.
    ///
    /// # Errors
    /// Returns the selected transport frame or ownership admission refusal before native close is accepted; native completion failures belong to the returned future.
    fn close(
        &self,
        cancellation: Cancellation,
        frames: &crate::memory::FramePool<'static>,
    ) -> Result<TransportFuture<()>, crate::memory::MemoryError>;
    /// # Returns
    /// Type: `Result<(), Defect>`.
    ///
    /// # Errors
    /// Returns the selected native abort failure.
    fn abort(&self) -> Result<(), Defect>;
    /// # Returns
    /// Type: `TransportFuture<()>`.
    /// # Returns
    /// Type: `Option<&str>`.
    /// Returns the value when present, or `None`.
    fn subprotocol(&self) -> Option<&str>;
}
/// Native socket ownership and its already-admitted lazy disposal future.
///
/// Providers reserve a concrete `PreparedTransportFuture` before opening, then
/// bind the native owner after acquisition; transfer cannot refuse capacity.
pub struct OwnedWebSocket {
    socket: SocketHandle,
    disposing: TransportFuture<()>,
    negotiation: Result<Option<WebSocketProtocol>, WebSocketProtocolError>,
}
impl OwnedWebSocket {
    /// Pair an acquired native socket with its already-admitted disposal operation.
    pub fn new(socket: Arc<dyn WebSocket>, disposing: TransportFuture<()>) -> Self {
        let negotiation = match socket.subprotocol() {
            None => Ok(None),
            Some(_) => Err(WebSocketProtocolError::Unoffered),
        };
        Self {
            socket: SocketHandle::Native(socket),
            disposing,
            negotiation,
        }
    }
    /// Transfer an already-admitted immutable socket owner without allocating
    /// or retaining another alias after the provider has opened it.
    #[must_use]
    pub fn from_regional<S: WebSocket>(
        socket: crate::memory::SharedFrameValue<S>,
        disposing: TransportFuture<()>,
    ) -> Self {
        let negotiation = match socket.value().subprotocol() {
            None => Ok(None),
            Some(_) => Err(WebSocketProtocolError::Unoffered),
        };
        Self {
            socket: SocketHandle::regional(socket),
            disposing,
            negotiation,
        }
    }
    #[must_use]
    /// Validate the peer-selected subprotocol against the caller-offered protocols.
    pub fn negotiate(mut self, protocols: WebSocketProtocols) -> Self {
        self.negotiation = self
            .socket
            .subprotocol()
            .map_or_else(|| Ok(None), |value| protocols.select(value).map(Some));
        self
    }
}
/// Connects to WebSocket peers through a provider-owned transport.
///
/// The returned trait object dispatches through a Rust vtable while the
/// session lifetime and cancellation remain governed by this trait's methods.
pub trait WebSocketTransport: Send + Sync + 'static {
    /// # Parameters
    /// - `options` (`WebSocketConnectOptions`): Caller-selected bounds and behavior for this operation.
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `Result<TransportFuture<OwnedWebSocket>, MemoryError>`.
    ///
    /// # Errors
    /// Returns the selected transport frame or ownership admission refusal before native connect is accepted; native completion failures belong to the returned future.
    fn connect(
        &self,
        options: WebSocketConnectOptions,
        cancellation: Cancellation,
        frames: &crate::memory::FramePool<'static>,
    ) -> Result<TransportFuture<OwnedWebSocket>, crate::memory::MemoryError>;
}
/// Selects the WebSocket transport in an application environment.
pub trait HasWebSocketTransport {
    /// Transport selected by this environment; an unsized trait object is permitted.
    type Transport: WebSocketTransport + ?Sized;
    /// # Returns
    /// Type: `&Self::Transport`.
    fn websocket_transport(&self) -> &Self::Transport;
}
/// Physical connection and independent protocol-gate capacities.
#[derive(Clone, Copy, Debug)]
pub struct WebSocketMemoryCapacity {
    /// Maximum simultaneously live connection owners.
    pub connections: usize,
    /// Concurrent operation admission capacity for a connection.
    pub operations: NonZeroUsize,
    /// Waiting send operations admitted at the send protocol gate.
    pub send_waiters: usize,
    /// Waiting receive operations admitted at the receive protocol gate.
    pub receive_waiters: usize,
    /// Waiting close operations admitted at the close protocol gate.
    pub close_waiters: usize,
    /// Observers waiting for accepted operations to settle.
    pub drain_listeners: usize,
    /// Message owners whose payload backing may remain retained.
    pub retained_messages: usize,
    /// Physical bytes available for each retained message payload.
    pub message_bytes: usize,
}
struct SocketGate(crate::PreparedSemaphore);
enum GateError {
    Closed,
    Interrupted,
    Memory(crate::memory::MemoryError),
}
impl SocketGate {
    fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        waiters: usize,
    ) -> Result<Self, crate::memory::MemoryError> {
        crate::PreparedSemaphore::prepare(memory, region, NonZeroUsize::MIN, 1, waiters)
            .map(Self)
            .map_err(|error| match error {
                crate::PreparedSemaphoreError::Memory(error) => error,
                crate::PreparedSemaphoreError::Semaphore(_) => {
                    crate::memory::MemoryError::UnsupportedRunContract
                }
            })
    }
    fn reset(&self) -> Result<(), crate::memory::MemoryError> {
        self.0.reset_instance(1)
    }
    fn close(&self) {
        let _ = self.0.close_now();
    }
    async fn enter(
        &self,
        cancellation: Cancellation,
        masked: bool,
    ) -> Result<crate::PreparedSemaphorePermit, GateError> {
        if !masked && cancellation.is_requested() {
            return Err(GateError::Interrupted);
        }
        let cancelled = if masked {
            None
        } else {
            Some(
                cancellation
                    .reserve_prepared_wait_owned()
                    .map_err(GateError::Memory)?,
            )
        };
        let acquisition = self
            .0
            .acquire(NonZeroUsize::MIN)
            .map_err(|error| match error {
                crate::PreparedSemaphoreError::Memory(error) => GateError::Memory(error),
                crate::PreparedSemaphoreError::Semaphore(crate::SemaphoreError::Closed) => {
                    GateError::Closed
                }
                crate::PreparedSemaphoreError::Semaphore(_) => {
                    GateError::Memory(crate::memory::MemoryError::UnsupportedRunContract)
                }
            })?;
        let Some(cancelled) = cancelled else {
            return acquisition.await.map_err(|error| match error {
                crate::SemaphoreError::Closed => GateError::Closed,
                crate::SemaphoreError::Memory(error) => GateError::Memory(error),
                crate::SemaphoreError::InvalidInitialPermits
                | crate::SemaphoreError::CapacityExceeded
                | crate::SemaphoreError::RequestExceedsCapacity
                | crate::SemaphoreError::WaiterIdExhausted
                | crate::SemaphoreError::PermitAccountingViolation
                | crate::SemaphoreError::PartitionKeyConsumed => {
                    GateError::Memory(crate::memory::MemoryError::UnsupportedRunContract)
                }
            });
        };
        match select(
            std::pin::pin!(acquisition),
            std::pin::pin!(cancelled.wait()),
        )
        .await
        {
            Either::Right(_) => Err(GateError::Interrupted),
            Either::Left((Ok(permit), _)) => {
                if cancellation.is_requested() {
                    drop(permit);
                    Err(GateError::Interrupted)
                } else {
                    Ok(permit)
                }
            }
            Either::Left((Err(crate::SemaphoreError::Closed), _)) => Err(GateError::Closed),
            Either::Left((Err(crate::SemaphoreError::Memory(error)), _)) => {
                Err(GateError::Memory(error))
            }
            Either::Left((Err(_), _)) => Err(GateError::Memory(
                crate::memory::MemoryError::UnsupportedRunContract,
            )),
        }
    }
}
struct SocketControls {
    sending: SocketGate,
    receiving: SocketGate,
    closing: SocketGate,
    operations: crate::PreparedProviderAdmission,
}
/// Caller-prepared connection ownership, FIFO controls and operation recipes.
pub struct WebSocketMemory {
    metadata: WebSocketMetadataMemory,
    controls: crate::memory::SlotPool<'static, SocketControls>,
    owners: crate::memory::FramePool<'static>,
    recipes: crate::memory::FramePool<'static>,
    cleanup: crate::PreparedCleanupConfig<WebSocketError>,
    messages: crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, u8>>,
    message_bytes: usize,
}
impl WebSocketMemory {
    /// Checked regional storage demand for `WebSocketMemory::prepare`, excluding allocator
    /// headers, alignment padding, and caller-supplied recipe, cleanup, and metadata pools.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if any control, gate, admission, owner, or message pool cannot be sized.
    pub fn storage_bytes(
        capacity: WebSocketMemoryCapacity,
    ) -> Result<crate::memory::Bytes, crate::memory::MemoryError> {
        let per_connection = crate::PreparedSemaphore::storage_bytes(capacity.send_waiters)?
            .checked_add(crate::PreparedSemaphore::storage_bytes(
                capacity.receive_waiters,
            )?)?
            .checked_add(crate::PreparedSemaphore::storage_bytes(
                capacity.close_waiters,
            )?)?
            .checked_add(crate::PreparedProviderAdmission::storage_bytes(
                capacity.drain_listeners,
            )?)?;
        crate::memory::SlotPool::<SocketControls>::storage_bytes(capacity.connections)?
            .checked_add(per_connection.checked_mul(capacity.connections)?)?
            .checked_add(crate::memory::FramePool::storage_bytes(
                capacity.connections,
                std::alloc::Layout::new::<Inner>(),
            )?)?
            .checked_add(crate::memory::SlotPool::<
                crate::memory::FixedVector<'static, u8>,
            >::storage_bytes(capacity.retained_messages)?)?
            .checked_add(
                crate::memory::FixedVector::<'_, u8>::storage_bytes(capacity.message_bytes)?
                    .checked_mul(capacity.retained_messages)?,
            )
    }
    ///
    /// # Errors
    /// Returns actual regional control, message, owner, recipe, metadata, or cleanup admission refusal while preparing the descriptor.
    pub fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: WebSocketMemoryCapacity,
        recipes: &crate::memory::FramePool<'static>,
        cleanup: &crate::PreparedCleanupConfig<WebSocketError>,
        metadata: &WebSocketMetadataMemory,
    ) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            metadata: metadata.try_clone()?,
            controls: memory.slots(region, capacity.connections, |_| {
                Ok(SocketControls {
                    sending: SocketGate::prepare(memory, region, capacity.send_waiters)?,
                    receiving: SocketGate::prepare(memory, region, capacity.receive_waiters)?,
                    closing: SocketGate::prepare(memory, region, capacity.close_waiters)?,
                    operations: crate::PreparedProviderAdmission::prepare(
                        memory,
                        region,
                        capacity.operations,
                        capacity.drain_listeners,
                    )?,
                })
            })?,
            owners: memory.frames(
                region,
                capacity.connections,
                std::alloc::Layout::new::<Inner>(),
            )?,
            recipes: recipes.try_clone()?,
            cleanup: cleanup.try_clone()?,
            messages: memory.slots(region, capacity.retained_messages, |_| {
                crate::memory::FixedVector::prepare(
                    memory.allocator(region)?,
                    capacity.message_bytes,
                )
            })?,
            message_bytes: capacity.message_bytes,
        })
    }
    /// Retain precisely the transport frame pool selected by this descriptor.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the selected transport frame pool cannot be retained.
    pub fn transport_frames(
        &self,
    ) -> Result<crate::memory::FramePool<'static>, crate::memory::MemoryError> {
        self.recipes.try_clone()
    }
    ///
    /// # Errors
    /// Returns the actual memory refusal if existing regional ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            metadata: self.metadata.try_clone()?,
            controls: self.controls.try_clone()?,
            owners: self.owners.try_clone()?,
            recipes: self.recipes.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
            messages: self.messages.try_clone()?,
            message_bytes: self.message_bytes,
        })
    }
    fn reserve(
        &self,
        limits: WebSocketLimits,
    ) -> Result<SocketReservation, crate::memory::MemoryError> {
        if limits.max_message_bytes.get() > self.message_bytes {
            return Err(crate::memory::MemoryError::ValueTooLarge {
                requested: crate::memory::Bytes::new(limits.max_message_bytes.get()),
                capacity: crate::memory::Bytes::new(self.message_bytes),
            });
        }
        let frame = self.owners.reserve::<Inner>()?;
        let controls = self.controls.checkout()?;
        controls.sending.reset()?;
        controls.receiving.reset()?;
        controls.closing.reset()?;
        controls.operations.reset_idle()?;
        let draining = controls.operations.admit_drain()?;
        Ok(SocketReservation {
            metadata: self.metadata.try_clone()?,
            frame,
            controls: controls.share(),
            draining,
            recipes: self.recipes.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
            messages: self.messages.try_clone()?,
        })
    }
}
struct SocketReservation {
    metadata: WebSocketMetadataMemory,
    frame: crate::memory::FrameReservation<'static, Inner>,
    controls: crate::memory::SharedSlot<'static, SocketControls>,
    draining: crate::PreparedProviderDrain,
    recipes: crate::memory::FramePool<'static>,
    cleanup: crate::PreparedCleanupConfig<WebSocketError>,
    messages: crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, u8>>,
}
struct Inner {
    metadata: WebSocketMetadataMemory,
    negotiation: Result<Option<WebSocketProtocol>, WebSocketProtocolError>,
    socket: SocketHandle,
    disposing: MetadataLock<Option<TransportFuture<()>>>,
    limits: WebSocketLimits,
    draining: MetadataLock<Option<crate::PreparedProviderDrain>>,
    controls: crate::memory::SharedSlot<'static, SocketControls>,
    recipes: crate::memory::FramePool<'static>,
    cleanup: crate::PreparedCleanupConfig<WebSocketError>,
    messages: crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, u8>>,
    ended: AtomicBool,
}
impl std::ops::Deref for Inner {
    type Target = SocketControls;
    fn deref(&self) -> &SocketControls {
        &self.controls
    }
}
struct SocketOwner(crate::memory::SharedFrameValue<Inner>);
impl std::ops::Deref for SocketOwner {
    type Target = Inner;
    fn deref(&self) -> &Inner {
        self.0.value()
    }
}
/// A scoped connection retains the caller's region through every operation.
pub struct WebSocketConnection {
    inner: SocketOwner,
}
impl WebSocketConnection {
    ///
    /// # Errors
    /// Returns the actual memory refusal if this connection owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            inner: SocketOwner(self.inner.0.try_clone()?),
        })
    }
    fn construction<R: Send + Sync + 'static>(
        &self,
    ) -> Result<crate::EffectConstruction<R, WebSocketError>, crate::memory::MemoryError> {
        crate::effect! {construction;pool:&self.inner.recipes,on_capacity:WebSocketError::Memory,}
    }
    fn new(
        socket: OwnedWebSocket,
        limits: WebSocketLimits,
        reservation: SocketReservation,
    ) -> Self {
        Self {
            inner: SocketOwner(reservation.frame.initialize_shared(Inner {
                metadata: reservation.metadata,
                negotiation: socket.negotiation,
                socket: socket.socket,
                disposing: MetadataLock::new(Some(socket.disposing)),
                limits,
                draining: MetadataLock::new(Some(reservation.draining)),
                controls: reservation.controls,
                recipes: reservation.recipes,
                cleanup: reservation.cleanup,
                messages: reservation.messages,
                ended: AtomicBool::new(false),
            })),
        }
    }
    #[must_use]
    /// Borrow the negotiated WebSocket subprotocol when one was selected.
    ///
    /// # Returns
    /// Type: `Option<&str>`.
    /// Returns the value when present, or `None`.
    pub fn subprotocol(&self) -> Option<&str> {
        self.inner
            .negotiation
            .as_ref()
            .ok()
            .and_then(|value| value.as_ref())
            .map(|value| &**value)
    }
    ///
    /// # Parameters
    /// - `operation` (`WebSocketOperation`): Typed operation definition or callback selected for execution.
    /// - `cause` (`Defect`): The cause supplied to this operation.
    ///
    /// # Returns
    /// Type: `WebSocketError`.
    /// Returns `WebSocketError`.
    const fn transport(operation: WebSocketOperation, cause: Defect) -> WebSocketError {
        WebSocketError::Transport { operation, cause }
    }
    ///
    /// # Returns
    /// Type: `Result<(), WebSocketError>`.
    fn abort_now(&self) -> Result<(), WebSocketError> {
        self.inner.ended.store(true, Ordering::Release);
        self.inner.sending.close();
        self.inner.receiving.close();
        self.inner
            .socket
            .abort()
            .map_err(|cause| Self::transport(WebSocketOperation::Abort, cause))
    }
    ///
    /// # Returns
    /// Type: `Exit<(), WebSocketError>`.
    /// Returns `Exit<(), WebSocketError>`.
    async fn release<E: Send + 'static>(
        self,
        rest: crate::CleanupFailures<E>,
        mut map_error: impl FnMut(WebSocketError) -> E + Send,
    ) -> Exit<(), E> {
        let Some(draining) = self.inner.draining.lock().take() else {
            return Exit::Die(crate::LibraryDefect::ResourceReleasedTwice.into());
        };
        let Some(disposing) = self.inner.disposing.lock().take() else {
            return Exit::Die(crate::LibraryDefect::ResourceReleasedTwice.into());
        };
        let aborted = self.abort_now();
        self.inner.closing.close();
        self.inner.operations.stop_now();
        draining.await;
        let disposed = disposing
            .await
            .map_err(|cause| Self::transport(WebSocketOperation::Dispose, cause));
        let mut cleanup = crate::PreparedCleanupAccumulator::from_reserved(Exit::Success(()), rest);
        for error in aborted.err().into_iter().chain(disposed.err()) {
            cleanup.append_cleanup(Exit::Fail(map_error(error)));
        }
        cleanup.finish()
    }
    /// Request cancellation of the in-flight WebSocket operation.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Effect<(), WebSocketError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn abort<R: Send + Sync + 'static>(&self) -> Effect<(), WebSocketError, R> {
        let storage = match self.construction() {
            Ok(storage) => storage,
            Err(error) => return Effect::capacity_refused(error, WebSocketError::Memory),
        };
        let connection = match self.try_clone() {
            Ok(connection) => connection,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        effect_uninterruptible! {storage:&storage, program: effect_try_sync! { storage:&storage,body: move || connection.abort_now(), on_error: |error| error, }, }
    }
    /// Send one message through the connection’s serialized send path.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `message` (`WebSocketMessage`): Text or payload transferred to the selected consumer.
    ///
    /// # Returns
    /// Type: `Effect<(), WebSocketError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn send<R: Send + Sync + 'static>(
        &self,
        message: WebSocketMessage,
    ) -> Effect<(), WebSocketError, R> {
        let message = match message.admit(&self.inner.recipes) {
            Ok(message) => message,
            Err(error) => return Effect::capacity_refused(error, WebSocketError::Memory),
        };
        let storage = match self.construction() {
            Ok(storage) => storage,
            Err(error) => return Effect::capacity_refused(error, WebSocketError::Memory),
        };
        let connection = match self.try_clone() {
            Ok(connection) => connection,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        operation(&storage, move |cancellation, cancellation_masked| {
            let connection = connection.try_clone();
            let message = message.try_clone();
            async move {
                let message = match message {
                    Ok(message) => message,
                    Err(error) => return Exit::Fail(WebSocketError::Memory(error)),
                };
                let connection = match connection {
                    Ok(connection) => connection,
                    Err(error) => return Exit::Fail(WebSocketError::Memory(error)),
                };
                let size = match &message {
                    WebSocketMessage::Text(text) => text.len(),
                    WebSocketMessage::Binary(bytes) => bytes.len(),
                };
                if size > connection.inner.limits.max_message_bytes.get() {
                    return Exit::Fail(WebSocketError::MessageTooLarge {
                        limit: connection.inner.limits.max_message_bytes,
                    });
                }
                let _admission = match connection.inner.operations.admit() {
                    Ok(permit) => permit,
                    Err(crate::PreparedAdmissionError::Memory(error)) => {
                        return Exit::Fail(WebSocketError::Memory(error));
                    }
                    Err(crate::PreparedAdmissionError::Admission(
                        crate::AdmissionError::Closed,
                    )) => return Exit::Fail(WebSocketError::Closed),
                    Err(crate::PreparedAdmissionError::Admission(_)) => {
                        return Exit::Fail(WebSocketError::Memory(
                            crate::memory::MemoryError::NoSlot,
                        ));
                    }
                };
                let _sending = match connection
                    .inner
                    .sending
                    .enter(
                        match cancellation.try_clone() {
                            Ok(cancellation) => cancellation,
                            Err(error) => return Exit::Fail(WebSocketError::Memory(error)),
                        },
                        cancellation_masked,
                    )
                    .await
                {
                    Ok(permit) => permit,
                    Err(GateError::Interrupted) => return Exit::Interrupted,
                    Err(GateError::Closed) => return Exit::Fail(WebSocketError::Closed),
                    Err(GateError::Memory(error)) => {
                        return Exit::Fail(WebSocketError::Memory(error));
                    }
                };
                if connection.inner.ended.load(Ordering::Acquire) {
                    return Exit::Fail(WebSocketError::Closed);
                }
                let sending = match connection.inner.socket.send(
                    message,
                    cancellation,
                    &connection.inner.recipes,
                ) {
                    Ok(sending) => sending,
                    Err(error) => return Exit::Fail(WebSocketError::Memory(error)),
                };
                match sending.await {
                    Ok(()) => Exit::Success(()),
                    Err(cause) => Exit::Fail(Self::transport(WebSocketOperation::Send, cause)),
                }
            }
        })
        .with_empty_cleanup()
    }
    async fn receive_transport_frame(
        &self,
        cancellation: &Cancellation,
    ) -> Result<WebSocketFrame, WebSocketError> {
        let description = self
            .inner
            .metadata
            .reserve_close_description()
            .map_err(WebSocketError::Memory)?;
        let frame = self
            .inner
            .socket
            .receive(
                self.inner.limits.receive_buffer_bytes,
                cancellation.try_clone().map_err(WebSocketError::Memory)?,
                &self.inner.recipes,
                description,
            )
            .map_err(WebSocketError::Memory)?;
        frame.await.map_err(|error| match error {
            WebSocketTransportError::Defect(cause) => {
                Self::transport(WebSocketOperation::Receive, cause)
            }
            WebSocketTransportError::Memory(error) => WebSocketError::Memory(error),
        })
    }

    /// Read the next assembled message or close event within the caller’s bound.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Effect<WebSocketReceive, WebSocketError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn receive<R: Send + Sync + 'static>(&self) -> Effect<WebSocketReceive, WebSocketError, R> {
        let storage = match self.construction() {
            Ok(storage) => storage,
            Err(error) => return Effect::capacity_refused(error, WebSocketError::Memory),
        };
        let connection = match self.try_clone() {
            Ok(connection) => connection,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        operation(&storage, move |cancellation, cancellation_masked| {
            let connection = connection.try_clone();
            async move {
                let connection = match connection {
                    Ok(connection) => connection,
                    Err(error) => return Exit::Fail(WebSocketError::Memory(error)),
                };
                let _admission = match connection.inner.operations.admit() {
                    Ok(permit) => permit,
                    Err(crate::PreparedAdmissionError::Memory(error)) => {
                        return Exit::Fail(WebSocketError::Memory(error));
                    }
                    Err(crate::PreparedAdmissionError::Admission(
                        crate::AdmissionError::Closed,
                    )) => return Exit::Fail(WebSocketError::Closed),
                    Err(crate::PreparedAdmissionError::Admission(_)) => {
                        return Exit::Fail(WebSocketError::Memory(
                            crate::memory::MemoryError::NoSlot,
                        ));
                    }
                };
                let mut bytes = match connection.inner.messages.checkout() {
                    Ok(bytes) => MessageBuffer(Some(bytes)),
                    Err(error) => return Exit::Fail(WebSocketError::Memory(error)),
                };
                let _receiving = match connection
                    .inner
                    .receiving
                    .enter(
                        match cancellation.try_clone() {
                            Ok(cancellation) => cancellation,
                            Err(error) => return Exit::Fail(WebSocketError::Memory(error)),
                        },
                        cancellation_masked,
                    )
                    .await
                {
                    Ok(permit) => permit,
                    Err(GateError::Interrupted) => return Exit::Interrupted,
                    Err(GateError::Closed) => return Exit::Fail(WebSocketError::Closed),
                    Err(GateError::Memory(error)) => {
                        return Exit::Fail(WebSocketError::Memory(error));
                    }
                };
                if connection.inner.ended.load(Ordering::Acquire) {
                    return Exit::Fail(WebSocketError::Closed);
                }
                let mut kind = None;
                loop {
                    let frame = match connection.receive_transport_frame(&cancellation).await {
                        Ok(frame) => frame,
                        Err(error) => return Exit::Fail(error),
                    };
                    match frame {
                        WebSocketFrame::Close(info) => {
                            return Exit::Success(WebSocketReceive::Closed(info));
                        }
                        WebSocketFrame::Data {
                            kind: fragment,
                            bytes: data,
                            end,
                        } => {
                            if let Err(error) = append_message_fragment(
                                &mut kind,
                                fragment,
                                &mut bytes,
                                &data,
                                connection.inner.limits.max_message_bytes,
                            ) {
                                return Exit::Fail(error);
                            }
                            if end {
                                return finish_message(bytes, kind);
                            }
                        }
                    }
                }
            }
        })
        .with_empty_cleanup()
    }
    /// Close admission and settle owned operations before returning.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `HasClock + Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Effect<(), WebSocketError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn close<R: HasClock + Send + Sync + 'static>(&self) -> Effect<(), WebSocketError, R> {
        let storage = match self.construction() {
            Ok(storage) => storage,
            Err(error) => return Effect::capacity_refused(error, WebSocketError::Memory),
        };
        let connection = match self.try_clone() {
            Ok(connection) => connection,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        crate::effect_future! {exit_with_context;storage:&storage,body:move |environment:Arc<R>,native| {
            let admitted=(|| {
                let connection=connection.try_clone()?;
                let failures=connection.inner.cleanup.reserve_failures()?;
                let gate=native.cancellation()?.try_clone()?;
                let provider=native.cancellation()?.try_clone()?;
                let timer=native.cancellation()?.try_clone()?;
                let masked = native.cancellation_is_masked()?;
                Ok::<_,crate::memory::MemoryError>((connection,failures,gate,provider,timer,masked))
            })();
            async move {
                let (connection,failures,gate,provider,timer,masked)=match admitted {Ok(value)=>value,Err(error)=>return Exit::Fail(WebSocketError::Memory(error))};
                let origin = match native.admitted() { Ok(context) => context, Err(error) => return Exit::Fail(WebSocketError::Memory(error)) };
                let _admission=match connection.inner.operations.admit() {
                    Ok(permit)=>permit,
                    Err(crate::PreparedAdmissionError::Memory(error))=>return Exit::Fail(WebSocketError::Memory(error)),
                    Err(crate::PreparedAdmissionError::Admission(crate::AdmissionError::Closed))=>return Exit::Fail(WebSocketError::Closed),
                    Err(crate::PreparedAdmissionError::Admission(_))=>return Exit::Fail(WebSocketError::Memory(crate::memory::MemoryError::NoSlot)),
                };
                let _closing=match connection.inner.closing.enter(gate,masked).await {
                    Ok(permit)=>permit,Err(GateError::Closed)=>return Exit::Fail(WebSocketError::Closed),Err(GateError::Interrupted)=>return Exit::Interrupted,Err(GateError::Memory(error))=>return Exit::Fail(WebSocketError::Memory(error)),
                };
                let timeout=match environment.clock().sleep(connection.inner.limits.close_timeout,timer,origin.frames()) {
                    Ok(timeout)=>timeout,Err(error)=>return Exit::Fail(WebSocketError::Memory(error)),
                };
                let closing=match connection.inner.socket.close(provider,&connection.inner.recipes){Ok(closing)=>closing,Err(error)=>return Exit::Fail(WebSocketError::Memory(error))};
                if connection.inner.ended.swap(true,Ordering::AcqRel){return Exit::Fail(WebSocketError::Closed);}
                connection.inner.sending.close();
                match select(closing,timeout).await {
                    Either::Left((Ok(()),_))=>Exit::Success(()),
                    Either::Left((Err(cause),_))=>Exit::Fail(Self::transport(WebSocketOperation::Close,cause)),
                    Either::Right((timer,closing))=>{
                        let aborted=connection.abort_now();
                        let settled=closing.await;
                        let primary=match timer {Ok(tick)=>{drop(tick);Exit::Fail(WebSocketError::CloseTimeout)},Err(ClockError::Interrupted)=>Exit::Interrupted,Err(ClockError::Overflow)=>Exit::Die(Defect::from(crate::LibraryDefect::ClockDeadlineOverflow)),Err(ClockError::Defect(defect))=>Exit::Die(defect)};
                        let mut outcome=crate::PreparedCleanupAccumulator::from_reserved(primary,failures);
                        for error in aborted.err().into_iter().chain(settled.err().map(|cause|Self::transport(WebSocketOperation::Close,cause))) {outcome.append_cleanup(Exit::Fail(error));}
                        outcome.finish()
                    }
                }
            }
        },}.with_cleanup_bound(Some(2))
    }
}
///
/// # Type parameters
/// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
/// - `R`: Environment type supplying required capabilities. Additional bound: `Send + Sync + 'static`.
/// - `F`: Callback or field-definition type. Additional bound: `std::future::Future<Output = Exit<A, WebSocketError>> + Send + 'static`.
/// - `Make`: Dependency-construction callback type. Additional bound: `Fn(Cancellation) -> F + Send + Sync + 'static`.
///
/// # Parameters
/// - `make` (`Make`): The make supplied to this operation.
///
/// # Returns
/// Type: `Effect<A, WebSocketError, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn operation<A, R, F, Make>(
    storage: &crate::EffectConstruction<R, WebSocketError>,
    make: Make,
) -> Effect<A, WebSocketError, R>
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: std::future::Future<Output = Exit<A, WebSocketError>> + Send + 'static,
    Make: Fn(Cancellation, bool) -> F + Send + Sync + 'static,
{
    crate::effect_future! {exit_with_context;storage:storage,body:move |_,native| {
        let future = (|| {
            let cancellation = native.cancellation()?.try_clone()?;
            let masked = native.cancellation_is_masked()?;
            Ok::<_, crate::memory::MemoryError>(make(cancellation, masked))
        })();
        async move {match future {Ok(future)=>future.await,Err(error)=>Exit::Fail(WebSocketError::Memory(error))}}
    },}
}

/// Acquire a socket, run scoped work, and close the connection afterward.
///
/// # Type parameters
/// - `A`: Application value type. Bounds: `Send + 'static`.
/// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
///
/// # Parameters
/// - `limits` (`WebSocketLimits`): Explicit resource bounds enforced while processing this input.
/// - `acquire` (`Effect<OwnedWebSocket, WebSocketError, R>`): Description that obtains the resource before its body runs.
/// - `use_connection` (`impl Fn(ResourceValue<WebSocketConnection>) -> Effect<A, WebSocketError, R> + Send + Sync + 'static`): The use connection supplied to this operation.
///
/// # Returns
/// Type: `Effect<A, WebSocketError, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
pub fn with_socket<A: Send + 'static, R: Send + Sync + 'static>(
    storage: &crate::EffectConstruction<R, WebSocketError>,
    cleanup: &crate::PreparedCleanupConfig<WebSocketError>,
    memory: &WebSocketMemory,
    execution: &crate::PreparedScopedExecution<WebSocketError>,
    limits: WebSocketLimits,
    acquire: Effect<OwnedWebSocket, WebSocketError, R>,
    use_connection: impl Fn(ResourceValue<WebSocketConnection>) -> Effect<A, WebSocketError, R>
    + Send
    + Sync
    + 'static,
) -> Effect<A, WebSocketError, R> {
    crate::effect_socket! {
        storage: storage, cleanup: cleanup, memory:memory,execution:execution,limits: limits, acquire: acquire,
        on_error: |error| error,
        body: move |connection| use_connection(connection),
    }
}
/// Run scoped work using an already established connection.
///
/// # Type parameters
/// - `A`: Application value type. Bounds: `Send + 'static`.
/// - `R`: Environment type. Bounds: `HasWebSocketTransport + Send + Sync + 'static`.
///
/// # Parameters
/// - `options` (`WebSocketConnectOptions`): Caller-selected bounds and behavior for this operation.
/// - `use_connection` (`impl Fn(ResourceValue<WebSocketConnection>) -> Effect<A, WebSocketError, R> + Send + Sync + 'static`): The use connection supplied to this operation.
///
/// # Returns
/// Type: `Effect<A, WebSocketError, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
pub fn with_connection<A: Send + 'static, R: HasWebSocketTransport + Send + Sync + 'static>(
    storage: &crate::EffectConstruction<R, WebSocketError>,
    cleanup: &crate::PreparedCleanupConfig<WebSocketError>,
    memory: &WebSocketMemory,
    execution: &crate::PreparedScopedExecution<WebSocketError>,
    options: WebSocketConnectOptions,
    use_connection: impl Fn(ResourceValue<WebSocketConnection>) -> Effect<A, WebSocketError, R>
    + Send
    + Sync
    + 'static,
) -> Effect<A, WebSocketError, R> {
    crate::effect_socket! {
        storage: storage, cleanup: cleanup,memory:memory,execution:execution, options: options,
        on_error: |error| error,
        body: move |connection| use_connection(connection),
    }
}
/// Borrowed construction and execution resources for a scoped socket.
pub struct WebSocketResources<'a, E: Send + 'static, R: Send + Sync + 'static> {
    /// Effect construction storage.
    pub storage: &'a crate::EffectConstruction<R, E>,
    /// Prepared socket cleanup storage.
    pub cleanup: &'a crate::PreparedCleanupConfig<E>,
    /// Socket transport memory.
    pub memory: &'a WebSocketMemory,
    /// Prepared scoped execution storage.
    pub execution: &'a crate::PreparedScopedExecution<E>,
}

/// Acquire and use a scoped socket while mapping transport errors into the caller’s domain.
///
/// # Type parameters
/// - `A`: Application value type. Bounds: `Send + 'static`.
/// - `E`: Domain-error type. Bounds: `Send + 'static`.
/// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
///
/// # Parameters
/// - `resources`: Borrowed construction, cleanup, transport and scoped execution storage.
/// - `limits` (`WebSocketLimits`): Explicit resource bounds enforced while processing this input.
/// - `acquire` (`Effect<OwnedWebSocket, E, R>`): Description that obtains the resource before its body runs.
/// - `map_error` (`impl Fn(WebSocketError) -> E + Send + Sync + 'static`): The map error supplied to this operation.
/// - `use_connection` (`impl Fn(ResourceValue<WebSocketConnection>) -> Effect<A, E, R> + Send + Sync + 'static`): The use connection supplied to this operation.
///
/// # Returns
/// Type: `Effect<A, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
pub fn with_socket_map_error<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    resources: &WebSocketResources<'_, E, R>,
    limits: WebSocketLimits,
    acquire: Effect<OwnedWebSocket, E, R>,
    map_error: impl Fn(WebSocketError) -> E + Send + Sync + 'static,
    use_connection: impl Fn(ResourceValue<WebSocketConnection>) -> Effect<A, E, R>
    + Send
    + Sync
    + 'static,
) -> Effect<A, E, R> {
    let &WebSocketResources {
        storage,
        cleanup,
        memory,
        execution,
    } = resources;
    let selected = match storage.try_clone() {
        Ok(storage) => storage,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let cleanup = match cleanup.try_clone() {
        Ok(cleanup) => cleanup,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let close_cleanup = match cleanup.try_clone() {
        Ok(cleanup) => cleanup,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let memory = match memory.try_clone() {
        Ok(memory) => memory,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let execution = match execution.try_clone() {
        Ok(execution) => execution,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let callbacks = match storage.recipes.reserve() {
        Ok(frame) => frame.initialize_shared((
            map_error,
            use_connection,
            selected,
            cleanup,
            memory,
            execution,
        )),
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let close_buffer = effect_try_sync! {storage:storage,body:move ||close_cleanup.reserve_failures(),on_error:storage.on_capacity,};
    effect! {bind;storage:storage,program:close_buffer,body:move |rest| {
        let mapping=match callbacks.try_clone(){Ok(mapping)=>mapping,Err(error)=>return Effect::construction_refused(&callbacks.value().2,error)};
        let body=match callbacks.try_clone(){Ok(body)=>body,Err(error)=>return Effect::construction_refused(&callbacks.value().2,error)};
        let acquire=match acquire.try_clone_preserving_refusal(){Ok(acquire)=>acquire,Err(error)=>return Effect::construction_refused(&callbacks.value().2,error)};
        let settlement=MetadataLock::new(Some((mapping,rest)));
        let selected=&callbacks.value().2;
        let binding=crate::effect_resource! {binding_future;storage:selected,
            acquire:own_socket(selected,&callbacks.value().4,acquire,limits),
            release:move |connection,_,_,_| {
                let settlement=settlement.lock().take();
                async move {match settlement {
                    Some((mapping,rest))=>connection.release(rest,move |error|(mapping.value().0)(error)).await,
                    None=>Exit::Die(crate::LibraryDefect::ResourceReleasedTwice.into()),
                }}
            },
        };
        crate::effect_resource! {use;storage:selected,execution:&callbacks.value().5,binding:binding,
            body:move |connection| {
                let guard=match connection.try_clone(){Ok(guard)=>guard,Err(error)=>return Effect::construction_refused(&body.value().2,error)};
                let checked=match body.try_clone(){Ok(checked)=>checked,Err(error)=>return Effect::construction_refused(&body.value().2,error)};
                let invoke=match body.try_clone(){Ok(invoke)=>invoke,Err(error)=>return Effect::construction_refused(&body.value().2,error)};
                let validation=crate::effect_future! {exit_with_context;storage:&body.value().2,body:move |_,_|std::future::ready(match guard.with(|connection|connection.inner.negotiation.as_ref().map(|_|()).map_err(|error|*error)) {
                    Ok(Ok(()))=>Exit::Success(()),Ok(Err(error))=>Exit::Fail((checked.value().0)(WebSocketError::InvalidProtocol(error))),Err(defect)=>Exit::Die(defect),
                }),}.with_empty_cleanup();
                effect! {bind;storage:&body.value().2,program:validation,body:move |()| {
                    let connection=match connection.try_clone(){Ok(connection)=>connection,Err(error)=>return Effect::construction_refused(&invoke.value().2,error)};
                    (invoke.value().1)(connection)
                },}
            },
        }
    },}
}

/// Use an existing scoped connection while mapping transport errors.
///
/// # Type parameters
/// - `A`: Application value type. Bounds: `Send + 'static`.
/// - `E`: Domain-error type. Bounds: `Send + 'static`.
/// - `R`: Environment type. Bounds: `HasWebSocketTransport + Send + Sync + 'static`.
///
/// # Parameters
/// - `options` (`WebSocketConnectOptions`): Caller-selected bounds and behavior for this operation.
/// - `map_error` (`impl Fn(WebSocketError) -> E + Send + Sync + 'static`): The map error supplied to this operation.
/// - `use_connection` (`impl Fn(ResourceValue<WebSocketConnection>) -> Effect<A, E, R> + Send + Sync + 'static`): The use connection supplied to this operation.
///
/// # Returns
/// Type: `Effect<A, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
pub fn with_connection_map_error<
    A: Send + 'static,
    E: Send + 'static,
    R: HasWebSocketTransport + Send + Sync + 'static,
>(
    storage: &crate::EffectConstruction<R, E>,
    cleanup: &crate::PreparedCleanupConfig<E>,
    memory: &WebSocketMemory,
    execution: &crate::PreparedScopedExecution<E>,
    options: WebSocketConnectOptions,
    map_error: impl Fn(WebSocketError) -> E + Send + Sync + 'static,
    use_connection: impl Fn(ResourceValue<WebSocketConnection>) -> Effect<A, E, R>
    + Send
    + Sync
    + 'static,
) -> Effect<A, E, R> {
    let mapper = match storage.recipes.reserve() {
        Ok(frame) => frame.initialize_shared(map_error),
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let connect_error = match mapper.try_clone() {
        Ok(mapper) => mapper,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let limits = options.limits;
    let provider_frames = match storage.recipes.try_clone() {
        Ok(frames) => frames,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let acquire = effect_try_future! {
        with_env; storage: storage,
        body: move |env: Arc<R>, cancellation| {
            let options=options.try_clone();let frames=provider_frames.try_clone();
            async move {
                let frames=frames.map_err(WebSocketError::Memory)?;
                let options=options.map_err(WebSocketError::Memory)?;
                let protocols=options.subprotocols.try_clone().map_err(WebSocketError::Memory)?;
                env.websocket_transport().connect(options,cancellation,&frames).map_err(WebSocketError::Memory)?.await.map(|socket|socket.negotiate(protocols)).map_err(|cause|WebSocketConnection::transport(WebSocketOperation::Connect,cause))
            }
        },
        on_error: move |error| (connect_error.value())(error),
    };
    crate::effect_socket! {
        storage: storage, cleanup: cleanup, memory:memory,execution:execution,limits: limits, acquire: acquire,
        on_error: move |error| (mapper.value())(error),
        body: move |connection| use_connection(connection),
    }
}

///
/// # Type parameters
/// - `E`: Bounds: `Send + 'static`.
/// - `R`: Bounds: `Send + Sync + 'static`.
///
/// # Parameters
/// - `acquire` (`Effect<OwnedWebSocket, E, R>`): Description that obtains the resource before its body runs.
/// - `limits` (`WebSocketLimits`): Explicit resource bounds enforced while processing this input.
///
/// # Returns
/// Type: `Effect<WebSocketConnection, E, R>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn own_socket<E: Send + 'static, R: Send + Sync + 'static>(
    storage: &crate::EffectConstruction<R, E>,
    memory: &WebSocketMemory,
    acquire: Effect<OwnedWebSocket, E, R>,
    limits: WebSocketLimits,
) -> Effect<WebSocketConnection, E, R> {
    let memory = match memory.try_clone() {
        Ok(memory) => memory,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let on_capacity = storage.on_capacity;
    crate::effect_future! {exit_with_context;storage:storage,body:move |environment,native| {
        let admitted=(|| {
            let context = native.admitted()?.try_capture()?;
            let reservation=memory.reserve(limits)?;
            let program=acquire.try_clone_preserving_refusal()?;
            let frames=native.admitted()?.frames().ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
            let completion=crate::internal::runtime::PreparedNestedReservation::<OwnedWebSocket,E>::reserve(frames)?;
            Ok::<_,crate::memory::MemoryError>((context,reservation,program,completion))
        })();
        async move {
            let (context,reservation,program,completion)=match admitted {Ok(value)=>value,Err(error)=>return crate::internal::runtime::capacity_failure(on_capacity,error)};
            let origin = match native.admitted() { Ok(context) => context, Err(error) => return crate::internal::runtime::capacity_failure(on_capacity,error) };
            // Preserve the source's raw success until it has a connection owner;
            // an additional cancellation publication here would lose disposal.
            match crate::internal::runtime::evaluate_raw_reserved(origin,completion,move |finish|program.execute(environment,context,finish)).await.into_failure::<WebSocketConnection>() {
                Ok(socket)=>Exit::Success(WebSocketConnection::new(socket,limits,reservation)),
                Err(failure)=>failure,
            }
        }
    },}
}

#[cfg(test)]
mod regional_tests;
