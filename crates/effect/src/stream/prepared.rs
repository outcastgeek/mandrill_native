use crate::internal::runtime::prepared_graph::FutureContext;
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SlotLease, SlotPool,
};
use crate::{Exit, PrimaryOutcomeRef};
use futures_util::FutureExt;
use futures_util::future::{Either, select};
use std::alloc::Layout;
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::pin;

/// Reusable storage for a finite number of independently retained stream batches.
///
/// Slots hold inline items. A byte batch uses `PreparedChunkPool<u8>`; items
/// with their own backing retain that backing through their own owners.
pub struct PreparedChunkPool<A: Send + 'static> {
    /// Reusable fixed-capacity batches, each independently checked out by a consumer or stage.
    slots: SlotPool<'static, FixedVector<'static, A>>,
}

impl<A: Send + 'static> PreparedChunkPool<A> {
    /// Slot controls and actual element storage, excluding region allocator
    /// headers and alignment overhead.
    ///
    /// # Errors
    ///
    /// Returns invalid layout or arithmetic overflow if the selected typed batch
    /// and item capacities cannot be represented.
    pub fn storage_bytes(batches: NonZeroUsize, items: NonZeroUsize) -> Result<Bytes, MemoryError> {
        let layout = Layout::array::<A>(items.get()).map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<FixedVector<'static, A>>::storage_bytes(batches.get())?
            .checked_add(Bytes::new(layout.size()).checked_mul(batches.get())?)
    }

    /// Prepare every reusable batch in the supplied region before sealing.
    ///
    /// # Errors
    ///
    /// Propagates selected-region layout, allocation and batch-pool preparation
    /// failures.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        batches: NonZeroUsize,
        items: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(batches, items)?;
        let slots = memory.slots(region, batches.get(), |_| {
            FixedVector::prepare(memory.allocator(region)?, items.get())
        })?;
        Ok(Self { slots })
    }

    /// Retain the same storage without creating new batches.
    ///
    /// # Errors
    ///
    /// Returns the selected regional ownership refusal. The original handle
    /// and its stored recipe or value remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            slots: self.slots.try_clone()?,
        })
    }

    /// Reserve an empty batch. Refusal leaves the upstream source untouched.
    ///
    /// # Errors
    ///
    /// Returns the physical batch checkout refusal before upstream work starts.
    pub fn try_checkout(&self) -> Result<PreparedChunkValues<A>, MemoryError> {
        self.checkout()
    }

    /// Reserve an empty batch using the blocking metadata gate.
    pub(crate) fn checkout(&self) -> Result<PreparedChunkValues<A>, MemoryError> {
        self.slots
            .checkout()
            .map(|values| PreparedChunkValues { values })
    }
}

/// An affine batch owner. The slot and its contents survive the stream and
/// return to the pool when the downstream owner drops this batch.
pub struct PreparedChunkValues<A: Send + 'static> {
    /// Exclusive backing that retains initialized items through consumption and retirement.
    values: SlotLease<'static, FixedVector<'static, A>>,
}

impl<A: Send + 'static> PreparedChunkValues<A> {
    #[must_use]
    /// Return the fixed number of values this admitted batch can hold.
    pub fn capacity(&self) -> usize {
        self.values.capacity()
    }

    #[must_use]
    /// Return the number of initialized values retained by this batch.
    pub fn len(&self) -> usize {
        self.values.len()
    }

    #[must_use]
    /// Report whether this batch currently retains no values.
    pub fn is_empty(&self) -> bool {
        self.values.is_empty()
    }

    #[must_use]
    /// Borrow initialized batch values without releasing their physical cell.
    pub fn as_slice(&self) -> &[A] {
        self.values.as_slice()
    }

    /// Borrow initialized items mutably through this batch's exclusive lease.
    pub(crate) fn as_mut_slice(&mut self) -> &mut [A] {
        self.values.as_mut_slice()
    }

    /// Transfer the selected item out and retain the order of the rest.
    pub(crate) fn remove_at(&mut self, index: usize) -> Option<A> {
        self.values.remove_at(index)
    }

    /// Append one value, returning ownership of it if the batch is full.
    ///
    /// # Errors
    ///
    /// Returns the original item if this admitted batch has no remaining
    /// capacity; its initialized contents remain unchanged.
    pub fn try_push(&mut self, value: A) -> Result<(), A> {
        self.values.push(value)
    }

    /// The caller has checked free space for the whole transfer.
    pub(crate) fn push_reserved(&mut self, value: A) {
        self.values.push_reserved(value);
    }

    /// Move the first item out while preserving the order of remaining items.
    pub fn pop_front(&mut self) -> Option<A> {
        self.values.remove_first()
    }

    /// Move all items in order. Dropping the iterator drops unread items. The
    /// empty backing remains checked out until the batch owner is dropped.
    pub fn take_items(&mut self) -> impl Iterator<Item = A> + '_ {
        let count = self.values.len();
        self.values.drain_prefix(count)
    }
}

impl<A: Send + 'static> Drop for PreparedChunkValues<A> {
    /// Destroy initialized items before the slot can be issued to another caller.
    fn drop(&mut self) {
        self.values.clear();
    }
}

/// An owned ordered iterator retaining the same affine output slot. Dropping
/// it retires unread values before returning the physical slot.
pub struct PreparedChunkIntoIter<A: Send + 'static> {
    /// Batch owner that keeps unread items and their backing alive during iteration.
    values: PreparedChunkValues<A>,
}
impl<A: Send + 'static> Iterator for PreparedChunkIntoIter<A> {
    /// Owned value removed from the front of the retained batch.
    type Item = A;
    /// Move the next value out while retaining backing for the remaining values.
    fn next(&mut self) -> Option<A> {
        self.values.values.pop()
    }
    /// Report the exact number of unread items.
    fn size_hint(&self) -> (usize, Option<usize>) {
        let length = self.values.len();
        (length, Some(length))
    }
}
impl<A: Send + 'static> Drop for PreparedChunkIntoIter<A> {
    /// Retire unread values in original batch order before returning the physical slot.
    fn drop(&mut self) {
        if !std::mem::needs_drop::<A>() {
            self.values.values.clear();
            return;
        }
        let mut failures = crate::defect::CleanupUnwinds::new();
        while let Some(value) = self.values.values.pop() {
            failures.capture(|| drop(value));
        }
        failures.finish();
    }
}
impl<A: Send + 'static> ExactSizeIterator for PreparedChunkIntoIter<A> {}
impl<A: Send + 'static> std::iter::FusedIterator for PreparedChunkIntoIter<A> {}
impl<A: Send + 'static> IntoIterator for PreparedChunkValues<A> {
    /// Owned item yielded by consuming a batch.
    type Item = A;
    /// Iterator retaining the batch slot until all values are consumed or dropped.
    type IntoIter = PreparedChunkIntoIter<A>;
    /// Transfer the slot and its unread values to the owned iterator.
    fn into_iter(mut self) -> Self::IntoIter {
        self.values.as_mut_slice().reverse();
        PreparedChunkIntoIter { values: self }
    }
}
impl<A: Send + 'static> std::ops::Deref for PreparedChunkValues<A> {
    /// Initialized slice retained by the batch lease.
    type Target = [A];
    /// Borrow the values without relinquishing the slot.
    fn deref(&self) -> &[A] {
        self.as_slice()
    }
}
impl<A: Send + 'static> AsRef<[A]> for PreparedChunkValues<A> {
    /// Borrow the initialized portion of the batch.
    fn as_ref(&self) -> &[A] {
        self.as_slice()
    }
}

/// A prepared batch or a successful end of input.
pub enum PreparedChunk<A: Send + 'static> {
    /// Owned batch retaining its admitted physical backing.
    Values(
        /** Admitted values whose backing follows the batch into downstream consumers. */
        PreparedChunkValues<A>,
    ),
    /// Successful terminal observation with no further values.
    End,
}

/// A serial, typed pull interface for admitted native futures.
///
/// The mutable borrow permits one outstanding pull. Concrete pull futures can compose inside
/// the caller's existing prepared future frame without boxing.
pub trait PreparedStreamPull: Send {
    /// Value type transferred in each admitted batch.
    type Item: Send + 'static;
    /// Expected source or transformation error type.
    type Error: Send + 'static;

    /// Pull one batch or terminal outcome while exclusively borrowing the source.
    fn pull(&mut self)
    -> impl Future<Output = Exit<PreparedChunk<Self::Item>, Self::Error>> + Send;
}

/// A prepared pull pipeline with its source and pending batch state owned by
/// the enclosing invocation. Dropping it releases any upstream batch it holds.
pub struct PreparedStream<P> {
    /// Pull source, including the state retained by any composed pipeline stages.
    source: P,
}

impl<P> PreparedStream<P> {
    #[must_use]
    /// Wrap an already owned pull source without allocating adapter storage.
    pub const fn new(source: P) -> Self {
        Self { source }
    }
}

impl PreparedStream<()> {
    /// Pull batches from an owned iterator. Checkout precedes the first call
    /// to `next` for each batch, so a refused pull can be retried unchanged.
    #[must_use]
    pub fn from_iterable<I, E, M>(
        iterator: I,
        memory: PreparedChunkPool<I::Item>,
        on_capacity: M,
    ) -> PreparedStream<impl PreparedStreamPull<Item = I::Item, Error = E>>
    where
        I: Iterator + Send,
        I::Item: Send + 'static,
        E: Send + 'static,
        M: Fn(MemoryError) -> E + Send,
    {
        PreparedStream::new(PreparedIterator {
            iterator,
            memory,
            on_capacity,
            ended: false,
        })
    }
}

impl<P: PreparedStreamPull> PreparedStream<P> {
    /// Await the next admitted batch or terminal outcome from the source.
    pub async fn pull(&mut self) -> Exit<PreparedChunk<P::Item>, P::Error> {
        self.source.pull().await
    }

    /// Use the enclosing prepared native operation's existing cancellation
    /// listener for every pull. Apply to the outermost stage to interrupt
    /// pending asynchronous transformations as well as source reads.
    /// Interruption drops the pending pull future. A native source that needs
    /// asynchronous settlement must keep that work owned by its scope or
    /// provider and settle it cooperatively.
    #[must_use]
    pub fn with_context(
        self,
        context: FutureContext<P::Error>,
    ) -> PreparedStream<impl PreparedStreamPull<Item = P::Item, Error = P::Error>> {
        crate::stream! {
            pull_prepared;
            pull: ContextualPull { active: Some((self.source, context)) },
        }
    }

    /// Transform a batch in source order. The output slot is acquired before
    /// requesting input. Input remains admitted through each asynchronous
    /// transformation and the output is published only when all items succeed.
    /// A batch larger than the destination remains staged, with no callbacks
    /// run. Use `rechunk` first when the source may produce larger batches.
    #[must_use]
    pub fn map<B, F, Fut, M>(
        self,
        memory: PreparedChunkPool<B>,
        transform: F,
        on_capacity: M,
    ) -> PreparedStream<impl PreparedStreamPull<Item = B, Error = P::Error>>
    where
        B: Send + 'static,
        F: FnMut(P::Item) -> Fut + Send,
        Fut: Future<Output = Exit<B, P::Error>> + Send,
        M: Fn(MemoryError) -> P::Error + Send,
    {
        PreparedStream::new(PreparedMap {
            source: self.source,
            memory,
            transform,
            on_capacity,
            pending: None,
            ended: false,
        })
    }

    /// Split upstream batches into bounded downstream batches. While the
    /// remainder is held, this stage does not pull another upstream batch.
    /// This is a demand-driven stage and does not start a background producer.
    #[must_use]
    pub fn rechunk<M>(
        self,
        memory: PreparedChunkPool<P::Item>,
        on_capacity: M,
    ) -> PreparedStream<impl PreparedStreamPull<Item = P::Item, Error = P::Error>>
    where
        M: Fn(MemoryError) -> P::Error + Send,
    {
        PreparedStream::new(Rechunk {
            source: self.source,
            memory,
            on_capacity,
            pending: None,
            ended: false,
        })
    }
}

/// Pull stage that uses its enclosing invocation's existing cancellation observer.
struct ContextualPull<P: PreparedStreamPull> {
    /// Source and admitted context while pulls are active; interruption clears both.
    active: Option<(P, FutureContext<P::Error>)>,
}

impl<P: PreparedStreamPull> PreparedStreamPull for ContextualPull<P> {
    /// Item passed through from the context-bound source.
    type Item = P::Item;
    /// Error produced by the underlying source.
    type Error = P::Error;

    /// Race the pull against the retained cancellation listener and preserve an observed failure.
    async fn pull(&mut self) -> Exit<PreparedChunk<P::Item>, P::Error> {
        let Some((source, context)) = &mut self.active else {
            return Exit::Interrupted;
        };
        let outcome = {
            let cancelled = pin!(context.cancelled());
            let pulled = pin!(async { source.pull().await });
            match select(cancelled, pulled).await {
                Either::Left(_) => Exit::Interrupted,
                Either::Right((outcome, _)) => outcome,
            }
        };
        // Preserve a source failure even if cancellation raced with the pull.
        let outcome = if matches!(&outcome, Exit::Success(_)) && context.is_requested() {
            Exit::Interrupted
        } else {
            outcome
        };
        if matches!(outcome.primary(), PrimaryOutcomeRef::WasInterrupted) {
            self.active = None;
        }
        outcome
    }
}

/// Adapter that fills prepared batches directly from an owned iterator.
struct PreparedIterator<I: Iterator, M>
where
    I::Item: Send + 'static,
{
    /// Iterator advanced only after a destination batch has been admitted.
    iterator: I,
    /// Physical batch pool selected for every pull.
    memory: PreparedChunkPool<I::Item>,
    /// Maps destination admission refusal to the stream's expected error.
    on_capacity: M,
    /// Remembers iterator exhaustion so subsequent pulls complete without checkout.
    ended: bool,
}

impl<I, M, E> PreparedStreamPull for PreparedIterator<I, M>
where
    I: Iterator + Send,
    I::Item: Send + 'static,
    M: Fn(MemoryError) -> E + Send,
    E: Send + 'static,
{
    /// Item moved directly out of the iterator.
    type Item = I::Item;
    /// Error type selected by the caller's capacity mapper.
    type Error = E;

    /// Reserve destination storage before advancing the iterator for this batch.
    fn pull(&mut self) -> impl Future<Output = Exit<PreparedChunk<Self::Item>, E>> + Send {
        std::future::ready(self).map(|this| {
            if this.ended {
                return Exit::Success(PreparedChunk::End);
            }
            let mut output = match this.memory.checkout() {
                Ok(output) => output,
                Err(error) => return Exit::Fail((this.on_capacity)(error)),
            };
            for _ in 0..output.capacity() {
                let Some(value) = this.iterator.next() else {
                    this.ended = true;
                    break;
                };
                output.push_reserved(value);
            }
            if output.is_empty() {
                Exit::Success(PreparedChunk::End)
            } else {
                Exit::Success(PreparedChunk::Values(output))
            }
        })
    }
}

/// Maps admitted input batches into independently owned output batches.
struct PreparedMap<P: PreparedStreamPull, B: Send + 'static, F, M> {
    /// Upstream source pulled when no input is already pending.
    source: P,
    /// Destination checked out before pulling input or invoking a transformation.
    memory: PreparedChunkPool<B>,
    /// Asynchronous transformation invoked serially in source order.
    transform: F,
    /// Maps physical checkout and batch-width refusals.
    on_capacity: M,
    /// Oversized input retained without invoking the transformation.
    pending: Option<PreparedChunkValues<P::Item>>,
    /// Remembers successful end of upstream input.
    ended: bool,
}

impl<P, B, F, Fut, M> PreparedStreamPull for PreparedMap<P, B, F, M>
where
    P: PreparedStreamPull,
    B: Send + 'static,
    F: FnMut(P::Item) -> Fut + Send,
    Fut: Future<Output = Exit<B, P::Error>> + Send,
    M: Fn(MemoryError) -> P::Error + Send,
{
    /// Value produced by the asynchronous transformation.
    type Item = B;
    /// Expected upstream and transformation error.
    type Error = P::Error;

    /// Map each item in one retained input batch and publish only a complete result.
    async fn pull(&mut self) -> Exit<PreparedChunk<B>, P::Error> {
        if self.ended {
            return Exit::Success(PreparedChunk::End);
        }
        let mut output = match self.memory.checkout() {
            Ok(output) => output,
            Err(error) => return Exit::Fail((self.on_capacity)(error)),
        };
        let mut input = match self.pending.take() {
            Some(input) => input,
            None => match self.source.pull().await.into_failure() {
                Ok(PreparedChunk::Values(input)) => input,
                Ok(PreparedChunk::End) => {
                    self.ended = true;
                    return Exit::Success(PreparedChunk::End);
                }
                Err(failure) => return failure,
            },
        };
        if input.len() > output.capacity() {
            self.pending = Some(input);
            drop(output);
            return Exit::Fail((self.on_capacity)(MemoryError::CollectionReservationFailed));
        }
        for value in input.take_items() {
            match (self.transform)(value).await.into_failure() {
                Ok(mapped) => output.push_reserved(mapped),
                Err(failure) => return failure,
            }
        }
        Exit::Success(PreparedChunk::Values(output))
    }
}

/// Demand-driven adapter that splits source batches to fit the destination pool.
struct Rechunk<P: PreparedStreamPull, M> {
    /// Source pulled only once the retained remainder has drained.
    source: P,
    /// Pool whose batch capacity determines each downstream chunk size.
    memory: PreparedChunkPool<P::Item>,
    /// Maps physical output checkout refusal into the expected stream error.
    on_capacity: M,
    /// Remainder of the last source batch, still in source order.
    pending: Option<PreparedChunkValues<P::Item>>,
    /// Remembers terminal upstream completion.
    ended: bool,
}

impl<P, M> PreparedStreamPull for Rechunk<P, M>
where
    P: PreparedStreamPull,
    M: Fn(MemoryError) -> P::Error + Send,
{
    /// Source item moved into the smaller downstream batch.
    type Item = P::Item;
    /// Expected source or mapped capacity error.
    type Error = P::Error;

    /// Move the longest available prefix that fits into the next admitted batch.
    async fn pull(&mut self) -> Exit<PreparedChunk<P::Item>, P::Error> {
        if self.ended {
            return Exit::Success(PreparedChunk::End);
        }
        let mut output = match self.memory.checkout() {
            Ok(output) => output,
            Err(error) => return Exit::Fail((self.on_capacity)(error)),
        };
        let mut input = match self.pending.take() {
            Some(input) => input,
            None => match self.source.pull().await.into_failure() {
                Ok(PreparedChunk::Values(input)) => input,
                Ok(PreparedChunk::End) => {
                    self.ended = true;
                    return Exit::Success(PreparedChunk::End);
                }
                Err(failure) => return failure,
            },
        };
        for value in input.values.drain_prefix(output.capacity()) {
            output.push_reserved(value);
        }
        if !input.is_empty() {
            self.pending = Some(input);
        }
        Exit::Success(PreparedChunk::Values(output))
    }
}
