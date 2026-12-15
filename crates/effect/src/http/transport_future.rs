//! Pinned provider futures and affine preadmitted cleanup ownership.
use crate::Defect;
use crate::memory::{ErasedFrame, FramePool, FrameReservation, MemoryError};
use std::future::Future;
use std::marker::PhantomData;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Owned HTTP/WebSocket provider work in caller-selected physical storage.
/// The concrete provider factory remains inert until its first poll.
pub struct TransportFuture<T, E = Defect> {
    owner: ErasedFrame<'static>,
    poll: fn(&mut ErasedFrame<'static>, &mut Context<'_>) -> Poll<Result<T, E>>,
}
/// Pinned frame state that invokes its provider factory once on first poll.
struct Pending<I, F, P> {
    /// Acquired input consumed when the provider future is first initialized.
    input: Option<I>,
    /// Inert provider factory consumed on the first poll.
    factory: Option<F>,
    /// Provider future initialized and subsequently polled at this stable address.
    future: Option<P>,
}
/// An affine future reservation admitted before opening its native input.
/// Binding an acquired handle cannot allocate or refuse capacity.
pub struct PreparedTransportFuture<
    I: Send + 'static,
    F: Send + 'static,
    P: Send + 'static,
    T,
    E = Defect,
> {
    frame: FrameReservation<'static, Pending<I, F, P>>,
    factory: F,
    output: PhantomData<fn() -> (T, E)>,
}
impl<I, F, P, T, E> PreparedTransportFuture<I, F, P, T, E>
where
    I: Send + 'static,
    F: FnOnce(I) -> P + Send + 'static,
    P: Future<Output = Result<T, E>> + Send + 'static,
    E: From<Defect>,
{
    /// Exact frame layout reserved by `PreparedTransportFuture::reserve` for `(I, F, P)`.
    #[must_use]
    pub const fn layout() -> std::alloc::Layout {
        std::alloc::Layout::new::<Pending<I, F, P>>()
    }
    /// # Errors
    /// Returns frame admission or layout refusal before invoking the provider factory.
    pub fn reserve(frames: &FramePool<'static>, factory: F) -> Result<Self, MemoryError> {
        Ok(Self {
            frame: frames.reserve()?,
            factory,
            output: PhantomData,
        })
    }
    /// Bind the acquired input to the admitted frame without invoking its factory yet.
    pub fn bind(self, input: I) -> TransportFuture<T, E> {
        TransportFuture {
            owner: self
                .frame
                .initialize(Pending {
                    input: Some(input),
                    factory: Some(self.factory),
                    future: None,
                })
                .into_erased(),
            poll: poll::<I, F, P, T, E>,
        }
    }
}
impl<I, F, P, T, E> Future for Pending<I, F, P>
where
    F: FnOnce(I) -> P,
    P: Future<Output = Result<T, E>>,
    E: From<Defect>,
{
    type Output = Result<T, E>;
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: only future is structurally pinned. Input and factory are
        // consumed before future is initialized. The initialized future field
        // is never moved or taken and is destroyed at this exact address.
        let value = unsafe { self.get_unchecked_mut() };
        if value.future.is_none() {
            let (Some(factory), Some(input)) = (value.factory.take(), value.input.take()) else {
                return Poll::Ready(Err(E::from(Defect::from(
                    crate::LibraryDefect::FutureFactoryConsumed,
                ))));
            };
            value.future = Some(factory(input));
        }
        value.future.as_mut().map_or_else(
            || {
                Poll::Ready(Err(E::from(Defect::from(
                    crate::LibraryDefect::FutureFactoryConsumed,
                ))))
            },
            |future| {
                // SAFETY: future has its stable frame address through every poll
                // and in-place destruction. No unpinned projection is exposed.
                unsafe { Pin::new_unchecked(future) }.poll(context)
            },
        )
    }
}
/// Recover and poll the concrete provider state stored in an erased frame.
fn poll<I, F, P, T, E>(
    owner: &mut ErasedFrame<'static>,
    context: &mut Context<'_>,
) -> Poll<Result<T, E>>
where
    F: FnOnce(I) -> P,
    P: Future<Output = Result<T, E>>,
    E: From<Defect>,
{
    // SAFETY: bind stamps Pending<I,F,P> into exactly this retained frame and
    // pairs it with this thunk. Unique ownership keeps the pin projection valid.
    unsafe { Pin::new_unchecked(owner.pointer().cast::<Pending<I, F, P>>().as_mut()) }.poll(context)
}
/// Pinned frame state for nullary `TransportFuture::prepare` without a closure wrapper.
struct PendingNullary<F, P> {
    /// Inert provider factory consumed on the first poll.
    factory: Option<F>,
    /// Provider future initialized and subsequently polled at this stable address.
    future: Option<P>,
}
impl<F, P, T, E> Future for PendingNullary<F, P>
where
    F: FnOnce() -> P,
    P: Future<Output = Result<T, E>>,
    E: From<Defect>,
{
    type Output = Result<T, E>;
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: only future is structurally pinned. Factory is consumed before
        // future is initialized; future is never moved and drops in place.
        let value = unsafe { self.get_unchecked_mut() };
        if value.future.is_none() {
            let Some(factory) = value.factory.take() else {
                return Poll::Ready(Err(E::from(Defect::from(
                    crate::LibraryDefect::FutureFactoryConsumed,
                ))));
            };
            value.future = Some(factory());
        }
        value.future.as_mut().map_or_else(
            || {
                Poll::Ready(Err(E::from(Defect::from(
                    crate::LibraryDefect::FutureFactoryConsumed,
                ))))
            },
            |future| {
                // SAFETY: future has its stable frame address through every poll and drop.
                unsafe { Pin::new_unchecked(future) }.poll(context)
            },
        )
    }
}
/// Recover and poll the concrete nullary provider state stored in an erased frame.
fn poll_nullary<F, P, T, E>(
    owner: &mut ErasedFrame<'static>,
    context: &mut Context<'_>,
) -> Poll<Result<T, E>>
where
    F: FnOnce() -> P,
    P: Future<Output = Result<T, E>>,
    E: From<Defect>,
{
    // SAFETY: prepare stamps PendingNullary<F, P> into this frame paired with this thunk.
    unsafe { Pin::new_unchecked(owner.pointer().cast::<PendingNullary<F, P>>().as_mut()) }
        .poll(context)
}
impl<T, E: From<Defect>> TransportFuture<T, E> {
    /// Exact frame layout reserved by `TransportFuture::prepare` for `(F, P)`.
    #[must_use]
    pub const fn layout<F, P>() -> std::alloc::Layout
    where
        F: FnOnce() -> P + Send + 'static,
        P: Future<Output = Result<T, E>> + Send + 'static,
    {
        std::alloc::Layout::new::<PendingNullary<F, P>>()
    }
    /// # Errors
    /// Returns frame admission or layout refusal before invoking the provider factory.
    pub fn prepare<F, P>(frames: &FramePool<'static>, factory: F) -> Result<Self, MemoryError>
    where
        F: FnOnce() -> P + Send + 'static,
        P: Future<Output = Result<T, E>> + Send + 'static,
        E: From<Defect>,
    {
        let frame = frames.reserve::<PendingNullary<F, P>>()?;
        Ok(Self {
            owner: frame
                .initialize(PendingNullary {
                    factory: Some(factory),
                    future: None,
                })
                .into_erased(),
            poll: poll_nullary::<F, P, T, E>,
        })
    }
}
impl<T, E> Unpin for TransportFuture<T, E> {}
impl<T, E: From<Defect>> Future for TransportFuture<T, E> {
    type Output = Result<T, E>;
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        let value = self.get_mut();
        (value.poll)(&mut value.owner, context)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};
    use crate::telemetry::counted_test_allocations;
    use std::marker::PhantomPinned;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    use std::task::Waker;
    struct Native {
        address: Arc<AtomicUsize>,
        drops: Arc<AtomicUsize>,
        polls: usize,
        _pin: PhantomPinned,
    }
    impl Future for Native {
        type Output = Result<usize, Defect>;
        fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
            let address = std::ptr::from_ref(&*self).addr();
            // SAFETY: only the unpinned poll counter changes; no pinned field
            // or reference to it moves through this projection.
            let value = unsafe { self.get_unchecked_mut() };
            let initial = value.address.load(Ordering::SeqCst);
            if initial == 0 {
                value.address.store(address, Ordering::SeqCst);
            } else {
                assert_eq!(initial, address);
            }
            value.polls += 1;
            if value.polls == 1 {
                context.waker().wake_by_ref();
                Poll::Pending
            } else {
                Poll::Ready(Ok(7))
            }
        }
    }
    impl Drop for Native {
        fn drop(&mut self) {
            assert_eq!(
                self.address.load(Ordering::SeqCst),
                std::ptr::from_ref(self).addr()
            );
            self.drops.fetch_add(1, Ordering::SeqCst);
        }
    }
    fn moved<T>(future: TransportFuture<T>) -> TransportFuture<T> {
        future
    }
    #[test]
    fn pinned_provider_factory_admission_move_poll_drop_and_reuse() -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(1024 * 1024);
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
        let frames = prepared.frames(
            region,
            1,
            std::alloc::Layout::from_size_align(4096, 64)
                .map_err(|_| MemoryError::InvalidLayout)?,
        )?;
        let calls = Arc::new(AtomicUsize::new(0));
        let drops = Arc::new(AtomicUsize::new(0));
        let address = Arc::new(AtomicUsize::new(0));
        let factory_calls = calls.clone();
        let native_drops = drops.clone();
        let native_address = address.clone();
        let _sealed = prepared.seal();
        let (result, allocations) = counted_test_allocations(|| {
            let reservation = PreparedTransportFuture::reserve(&frames, move |()| {
                factory_calls.fetch_add(1, Ordering::SeqCst);
                Native {
                    address: native_address,
                    drops: native_drops,
                    polls: 0,
                    _pin: PhantomPinned,
                }
            })?;
            assert_eq!(calls.load(Ordering::SeqCst), 0);
            let refused_calls = calls.clone();
            let refused = TransportFuture::prepare(&frames, move || {
                refused_calls.fetch_add(1, Ordering::SeqCst);
                std::future::ready(Ok::<_, Defect>(0))
            });
            assert!(matches!(refused, Err(MemoryError::NoSlot)));
            assert_eq!(
                calls.load(Ordering::SeqCst),
                0,
                "refused provider factory started native work"
            );
            let mut future = moved(reservation.bind(()));
            assert_eq!(
                calls.load(Ordering::SeqCst),
                0,
                "bind invoked provider factory"
            );
            let mut context = Context::from_waker(Waker::noop());
            assert!(Pin::new(&mut future).poll(&mut context).is_pending());
            let mut relocated = moved(future);
            assert!(matches!(
                Pin::new(&mut relocated).poll(&mut context),
                Poll::Ready(Ok(7))
            ));
            assert_eq!(calls.load(Ordering::SeqCst), 1);
            drop(relocated);
            assert_eq!(drops.load(Ordering::SeqCst), 1);
            assert_eq!(frames.active(), 0);
            let never = PreparedTransportFuture::reserve(&frames, |()| {
                std::future::ready(Ok::<_, Defect>(()))
            })?;
            drop(never);
            assert_eq!(frames.active(), 0);
            let cold_calls = calls.clone();
            let cold = TransportFuture::prepare(&frames, move || {
                cold_calls.fetch_add(1, Ordering::SeqCst);
                std::future::ready(Ok::<_, Defect>(()))
            })?;
            drop(cold);
            assert_eq!(frames.active(), 0);
            assert_eq!(calls.load(Ordering::SeqCst), 1);
            Ok::<_, MemoryError>(())
        });
        result?;
        assert_eq!(allocations, 0);
        Ok(())
    }
}
