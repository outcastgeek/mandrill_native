//! Data ownership seam for prepared transport. Header/trailer and connection
//! settlement ownership are separate and are not established by this adapter.
use crate::{Reply, host::NativeOutput};
use axum::body::{Body, Bytes};
use bytes::Buf;
use effect::{
    LeasedRunResult,
    memory::{MemoryError, MetadataLock, SharedSlot, SlotLease},
};
use http_body::{Body as HttpBody, Frame, SizeHint};
use std::mem::ManuallyDrop;
use std::{
    fmt,
    pin::Pin,
    task::{Context, Poll},
};

/// Lightweight connection/queue retention carried across wire delivery on fast-dispatch responses.
///
/// Field drop order releases retention and quota before the queue permit so a newly
/// admitted queued request never races an in-flight quota drop.
pub struct FastTransportOrigin<E: Send + 'static, R: Send + Sync + 'static> {
    /// Connection request retention released once response frames finish.
    pub(crate) _retention: crate::prepared_connection_retention::RequestRetention<E, R>,
    /// Optional request-control slot quota released before the queue permit.
    pub(crate) _quota: Option<effect::memory::AdmissionBundle<'static, 1>>,
    /// Optional request-queue permit released last once response frames finish.
    pub(crate) _queue_permit: Option<effect::PreparedSemaphorePermit>,
}

/// Shared regional slot storing one fast-dispatch transport origin.
type FastOriginSlot<E, R> = SharedSlot<'static, MetadataLock<Option<FastTransportOrigin<E, R>>>>;

/// Regional counted owner of a fast-dispatch transport origin with ordered retirement:
/// connection retention drops first, then the regional slot returns to its pool, then
/// quota and queue permit release last so newly admitted requests never race slot reuse.
pub struct FastOriginOwner<E: Send + 'static, R: Send + Sync + 'static>(
    ManuallyDrop<FastOriginSlot<E, R>>,
);

impl<E: Send + 'static, R: Send + Sync + 'static> FastOriginOwner<E, R> {
    /// Publish an initialized `FastTransportOrigin` into a pre-reserved regional slot.
    pub(crate) fn publish(
        slot: SlotLease<'static, MetadataLock<Option<FastTransportOrigin<E, R>>>>,
        origin: FastTransportOrigin<E, R>,
    ) -> Self {
        let displaced = slot.with(|cell| cell.replace(origin));
        drop(displaced);
        Self(ManuallyDrop::new(slot.share()))
    }

    /// Fallibly retain another reference to the same regional fast-dispatch origin.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(ManuallyDrop::new(self.0.try_clone()?)))
    }
}

impl<E: Send + 'static, R: Send + Sync + 'static> Drop for FastOriginOwner<E, R> {
    fn drop(&mut self) {
        // SAFETY: `self.0` is initialized once by `publish`/`try_clone` and taken only here.
        let slot = unsafe { ManuallyDrop::take(&mut self.0) };
        if let Some(slot) = slot.into_last() {
            let (retention, quota, queue_permit) = match slot.with(Option::take) {
                Some(FastTransportOrigin {
                    _retention: retention,
                    _quota: quota,
                    _queue_permit: queue_permit,
                }) => (Some(retention), quota, queue_permit),
                None => (None, None, None),
            };
            let mut failures = effect::__private::CleanupUnwinds::new();
            failures.capture(|| drop(retention));
            failures.capture(|| drop(slot));
            failures.capture(|| drop(quota));
            failures.capture(|| drop(queue_permit));
            failures.finish();
        }
    }
}

/// Prepared graph ownership or the selected host's native request reservation.
pub enum TransportOrigin<E: Send + 'static, R: Send + Sync + 'static> {
    /// Graph result origin and optional native queue owner retained with data.
    Graph {
        /// Leased origin that retains the reply and its terminal outcome.
        origin: LeasedRunResult<(), Reply<E, R>, E>,
        /// Optional native queue owner retained with this origin.
        queue: Option<NativeOutput<E, R>>,
    },
    /// Native request reservation retained with data.
    Native(
        /// Owner of the outstanding native response state.
        NativeOutput<E, R>,
    ),
    /// Lightweight fast-dispatch connection/queue retention stored in a regional slot.
    Fast(
        /// Regional shared fast-dispatch retention released when the final frame retires.
        FastOriginOwner<E, R>,
    ),
}

impl<E: Send + 'static, R: Send + Sync + 'static> TransportOrigin<E, R> {
    /// Retain the original execution or native reservation for a yielded data owner.
    /// Graph ownership refusal propagates before polling the underlying body.
    fn try_retain(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Graph { origin, queue } => Ok(Self::Graph {
                origin: origin.try_retain()?,
                queue: queue.as_ref().map(NativeOutput::try_clone).transpose()?,
            }),
            Self::Native(owner) => Ok(Self::Native(owner.try_clone()?)),
            Self::Fast(owner) => Ok(Self::Fast(owner.try_clone()?)),
        }
    }
}

/// Original data is dropped before its prepared origin guard.
pub struct RetainedData<E: Send + 'static, R: Send + Sync + 'static> {
    /// Native frame bytes, dropped before the origin guard.
    bytes: Bytes,
    /// Independent ownership of the response origin while these bytes remain live.
    _origin: TransportOrigin<E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Buf for RetainedData<E, R> {
    /// Reports how many bytes remain in this frame.
    fn remaining(&self) -> usize {
        self.bytes.remaining()
    }
    /// Borrows the unconsumed contiguous bytes of this frame.
    fn chunk(&self) -> &[u8] {
        self.bytes.chunk()
    }
    /// Consumes bytes from the frame without releasing its origin.
    fn advance(&mut self, count: usize) {
        self.bytes.advance(count);
    }
}

#[derive(Debug)]
/// Underlying body failure or refusal to retain the prepared response origin.
pub enum PreparedBodyError {
    /// Original error from the underlying native body.
    Body(
        /// Native error from polling the response body.
        axum::Error,
    ),
    /// Prepared origin could not be retained for a data frame.
    Retain(
        /// Error from retaining prepared body state.
        MemoryError,
    ),
}
impl fmt::Display for PreparedBodyError {
    /// Formats the failure with its transport operation.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Body(error) => write!(f, "response body: {error}"),
            Self::Retain(error) => write!(f, "response origin retention: {error}"),
        }
    }
}
impl std::error::Error for PreparedBodyError {
    /// Returns the originating body or retention error.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Body(error) => Some(error),
            Self::Retain(error) => Some(error),
        }
    }
}

/// Outer data adapter. A yielded data buffer independently retains the origin.
pub struct PreparedTransportBody<E: Send + 'static, R: Send + Sync + 'static> {
    /// Uncollected native response body polled by the transport.
    body: Body,
    /// Origin from which individual data frames acquire ownership.
    origin: TransportOrigin<E, R>,
    /// Whether an origin-retention failure has ended frame production.
    failed: bool,
}
// Body is Unpin and the origin is an indirect lease, not a pinned payload.
impl<E: Send + 'static, R: Send + Sync + 'static> Unpin for PreparedTransportBody<E, R> {}
impl<E: Send + 'static, R: Send + Sync + 'static> PreparedTransportBody<E, R> {
    /// Wrap an existing body and its origin without polling or collecting data.
    pub(crate) const fn new(body: Body, origin: TransportOrigin<E, R>) -> Self {
        Self {
            body,
            origin,
            failed: false,
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> HttpBody for PreparedTransportBody<E, R> {
    /// Data frame carrying its own origin guard.
    type Data = RetainedData<E, R>;
    /// Underlying body error or refusal to retain a data origin.
    type Error = PreparedBodyError;
    /// Acquires origin ownership before polling for the next frame.
    fn poll_frame(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        let this = self.get_mut();
        if this.failed {
            return Poll::Ready(None);
        }
        let guard = match this.origin.try_retain() {
            Ok(guard) => guard,
            Err(error) => {
                this.failed = true;
                return Poll::Ready(Some(Err(PreparedBodyError::Retain(error))));
            }
        };
        match Pin::new(&mut this.body).poll_frame(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(None) => Poll::Ready(None),
            Poll::Ready(Some(Err(error))) => Poll::Ready(Some(Err(PreparedBodyError::Body(error)))),
            Poll::Ready(Some(Ok(frame))) => {
                if frame.data_ref().is_some_and(Bytes::is_empty) {
                    // Empty DATA carries no bytes. Poll the actual body again on a
                    // later turn so EOF, trailers, errors and completion observers
                    // still follow its own contract without an unbounded ready loop.
                    drop(frame);
                    drop(guard);
                    cx.waker().wake_by_ref();
                    return Poll::Pending;
                }
                Poll::Ready(Some(Ok(frame.map_data(|bytes| RetainedData {
                    bytes,
                    _origin: guard,
                }))))
            }
        }
    }
    /// Reports whether retention failed or the underlying body ended.
    fn is_end_stream(&self) -> bool {
        self.failed || self.body.is_end_stream()
    }
    /// Returns the underlying body's byte size estimate.
    fn size_hint(&self) -> SizeHint {
        self.body.size_hint()
    }
}

/// Outermost response body, selected only after native response transforms.
pub enum TransportBody<E: Send + 'static, R: Send + Sync + 'static> {
    /// Ordinary native body or bytes without prepared origin retention.
    Ordinary(
        /// Owned native response body.
        Body,
    ),
    /// Body or bytes retaining their selected prepared origin.
    Prepared(
        /// Prepared transport body retaining its selected origin.
        PreparedTransportBody<E, R>,
    ),
}
/// Native bytes or bytes retaining their independent prepared execution origin.
pub enum TransportData<E: Send + 'static, R: Send + Sync + 'static> {
    /// Ordinary native body or bytes without prepared origin retention.
    Ordinary(
        /// Owned native frame bytes.
        Bytes,
    ),
    /// Body or bytes retaining their selected prepared origin.
    Prepared(
        /// Frame bytes retaining their prepared transport owner.
        RetainedData<E, R>,
    ),
}
impl<E: Send + 'static, R: Send + Sync + 'static> Buf for TransportData<E, R> {
    /// Returns the unread byte count for the selected data variant.
    fn remaining(&self) -> usize {
        match self {
            Self::Ordinary(data) => data.remaining(),
            Self::Prepared(data) => data.remaining(),
        }
    }
    /// Borrows the next contiguous bytes of the selected data variant.
    fn chunk(&self) -> &[u8] {
        match self {
            Self::Ordinary(data) => data.chunk(),
            Self::Prepared(data) => data.chunk(),
        }
    }
    /// Advances the cursor of the selected data variant.
    fn advance(&mut self, count: usize) {
        match self {
            Self::Ordinary(data) => data.advance(count),
            Self::Prepared(data) => data.advance(count),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Unpin for TransportBody<E, R> {}
impl<E: Send + 'static, R: Send + Sync + 'static> HttpBody for TransportBody<E, R> {
    /// Native frame bytes with optional prepared-origin ownership.
    type Data = TransportData<E, R>;
    /// Errors from native bodies and prepared origin retention.
    type Error = PreparedBodyError;
    /// Polls the selected body and preserves any prepared ownership through frame conversion.
    fn poll_frame(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        match self.get_mut() {
            Self::Ordinary(body) => Pin::new(body).poll_frame(cx).map(|frame| {
                frame.map(|result| {
                    result
                        .map(|frame| frame.map_data(TransportData::Ordinary))
                        .map_err(PreparedBodyError::Body)
                })
            }),
            Self::Prepared(body) => Pin::new(body).poll_frame(cx).map(|frame| {
                frame.map(|result| result.map(|frame| frame.map_data(TransportData::Prepared)))
            }),
        }
    }
    /// Reports stream completion for the selected body.
    fn is_end_stream(&self) -> bool {
        match self {
            Self::Ordinary(body) => body.is_end_stream(),
            Self::Prepared(body) => body.is_end_stream(),
        }
    }
    /// Returns the byte size estimate for the selected body.
    fn size_hint(&self) -> SizeHint {
        match self {
            Self::Ordinary(body) => body.size_hint(),
            Self::Prepared(body) => body.size_hint(),
        }
    }
}
