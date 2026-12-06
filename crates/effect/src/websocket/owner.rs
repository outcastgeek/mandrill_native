//! Socket dispatch retains the provider's exact ordinary or regional owner.
use super::{
    Cancellation, Defect, TransportFuture, WebSocket, WebSocketFrame, WebSocketMessage,
    WebSocketTextStorage, WebSocketTransportError,
};
use crate::memory::{ErasedSharedFrame, FramePool, MemoryError, SharedFrameValue};
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Socket owner selected by transport admission, with a common borrowed interface for I/O.
pub(super) enum SocketHandle {
    /// Ordinary socket retained by a shared native owner.
    Native(/** Shared reference to the live native socket. */ Arc<dyn WebSocket>),
    /// Concrete socket admitted into a regional frame and exposed through a typed projection.
    Regional {
        /// Erased frame retaining the concrete socket.
        owner: ErasedSharedFrame,
        /// Downcast callback selected when the concrete frame is transferred.
        view: fn(&ErasedSharedFrame) -> Option<&dyn WebSocket>,
    },
}
impl SocketHandle {
    /// Retain the admitted concrete socket and install its interface projection.
    pub(super) fn regional<S: WebSocket>(socket: SharedFrameValue<S>) -> Self {
        /// Recover the socket trait view from the matching concrete frame type.
        fn view<S: WebSocket>(owner: &ErasedSharedFrame) -> Option<&dyn WebSocket> {
            owner
                .downcast_ref::<S>()
                .map(|socket| socket as &dyn WebSocket)
        }
        Self::Regional {
            owner: socket.into_erased(),
            view: view::<S>,
        }
    }
    /// Borrow the transport interface, reporting an incompatible erased owner as a memory error.
    fn get(&self) -> Result<&dyn WebSocket, MemoryError> {
        match self {
            Self::Native(socket) => Ok(socket.as_ref()),
            Self::Regional { owner, view } => {
                view(owner).ok_or(MemoryError::UnsupportedRunContract)
            }
        }
    }
}
impl WebSocket for SocketHandle {
    /// Forward send to the retained transport interface.
    fn send(
        &self,
        message: WebSocketMessage,
        cancellation: Cancellation,
        frames: &FramePool<'static>,
    ) -> Result<TransportFuture<()>, MemoryError> {
        self.get()?.send(message, cancellation, frames)
    }
    /// Forward receive with the supplied cancellation and destination reservation.
    fn receive(
        &self,
        buffer: NonZeroUsize,
        cancellation: Cancellation,
        frames: &FramePool<'static>,
        description: WebSocketTextStorage,
    ) -> Result<TransportFuture<WebSocketFrame, WebSocketTransportError>, MemoryError> {
        self.get()?
            .receive(buffer, cancellation, frames, description)
    }
    /// Forward graceful close and preserve any transport defect.
    fn close(
        &self,
        cancellation: Cancellation,
        frames: &FramePool<'static>,
    ) -> Result<TransportFuture<()>, MemoryError> {
        self.get()?.close(cancellation, frames)
    }
    /// Request immediate abort through the retained socket interface.
    fn abort(&self) -> Result<(), Defect> {
        self.get()
            .map_err(|_| Defect::library(crate::LibraryDefect::PreparedConstructionUnbound))?
            .abort()
    }
    /// Read the negotiated protocol when a valid socket interface is available.
    fn subprotocol(&self) -> Option<&str> {
        self.get().ok()?.subprotocol()
    }
}
