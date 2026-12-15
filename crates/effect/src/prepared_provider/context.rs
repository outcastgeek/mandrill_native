//! Worker-local provider context and concrete synchronous jobs.
use super::PreparedCancellation;
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Installed exactly once on each fixed worker, outside all provider locks.
///
/// The guard never crosses threads. Entry panic is reported by startup before
/// submission becomes available; guard-drop panic is retained by owner join.
/// Clone/entry/guard storage belongs to the named native startup envelope.
pub trait ProviderWorkerContext: Send + 'static {
    /// Worker-local context guard kept on the entering worker until it restores native context.
    type Guard<'a>
    where
        Self: 'a;
    /// Installs worker-local context and returns the guard that restores it when dropped.
    fn enter(&self) -> Self::Guard<'_>;
    /// Retain another worker-local handle for an additional fixed worker thread.
    ///
    /// # Errors
    /// Returns a memory error if a regional context owner cannot retain another handle.
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError>
    where
        Self: Sized;
}
#[derive(Clone, Copy)]
/// Worker context that installs no native runtime and returns the unit guard.
pub struct PlainWorker;
impl ProviderWorkerContext for PlainWorker {
    /// Worker-local context guard kept on the entering worker until it restores native context.
    type Guard<'a> = ();
    /// Installs worker-local context and returns the guard that restores it when dropped.
    fn enter(&self) {}
    /// Copy the unit worker context without allocating.
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(*self)
    }
}

/// A concrete CPU/blocking job.
///
/// The closure is constructed only after physical reservation, then executed on
/// a fixed worker. No erased Box/Arc action or extra completion allocation is
/// introduced. Cancellation stays cooperative; even a callback ignoring a
/// request retains its reservation until return.
pub struct SynchronousJob<C> {
    /// One-shot job callback consumed by the first poll.
    callback: Option<C>,
    /// Cooperative cancellation capability passed to the admitted job.
    cancellation: Option<PreparedCancellation>,
}
impl<C> SynchronousJob<C> {
    /// Creates the value from the supplied owners without starting its deferred business callback.
    pub const fn new(callback: C, cancellation: PreparedCancellation) -> Self {
        Self {
            callback: Some(callback),
            cancellation: Some(cancellation),
        }
    }
}
// No field is structurally pinned or projected as Pin; a callback is consumed
// by value on the first poll, just as an FnOnce job is on its worker.
impl<C> Unpin for SynchronousJob<C> {}
impl<C, T> Future for SynchronousJob<C>
where
    C: FnOnce(PreparedCancellation) -> T,
{
    /// Terminal `T` value produced when this future becomes ready.
    type Output = T;
    /// Consumes the callback and cancellation capability on the first poll, returning its result; subsequent polls remain pending without rerunning the callback.
    fn poll(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<T> {
        let this = self.get_mut();
        match (this.callback.take(), this.cancellation.take()) {
            (Some(callback), Some(cancellation)) => Poll::Ready(callback(cancellation)),
            // Future permits Pending after completion; never execute a consumed
            // FnOnce twice or manufacture a cancellation capability.
            (None | Some(_), None) | (None, Some(_)) => Poll::Pending,
        }
    }
}
