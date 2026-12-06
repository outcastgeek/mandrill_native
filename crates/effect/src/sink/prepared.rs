//! Bounded consumers over the selected native pull contract.
use crate::memory::{Bytes, MemoryError, PreparedMemory, RegionId, SlotLease, SlotPool};
use crate::{
    Exit, PreparedChunk, PreparedChunkPool, PreparedChunkValues, PreparedStream, PreparedStreamPull,
};
use std::mem::{ManuallyDrop, MaybeUninit};

/// Startup storage for the actual mutable accumulator of each admitted fold.
pub struct PreparedFoldPool<S: Send + 'static> {
    /// Reusable slots whose values are initialized only by an admitted sink.
    slots: SlotPool<'static, MaybeUninit<S>>,
}

impl<S: Send + 'static> PreparedFoldPool<S> {
    /// Regional payload and slot bookkeeping. Captured pointees are separate.
    ///
    /// # Errors
    /// Returns a memory error if the accumulator-slot layout or storage demand overflows.
    pub fn storage_bytes(folds: usize) -> Result<Bytes, MemoryError> {
        SlotPool::<MaybeUninit<S>>::storage_bytes(folds)
    }

    /// Prepare empty accumulator slots before running a fold.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot provide the accumulator slots.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        folds: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            slots: memory.slots(region, folds, |_| Ok(MaybeUninit::uninit()))?,
        })
    }
}

/// The completed accumulator and the regional slot that backs it.
pub struct PreparedFoldValue<S: Send + 'static> {
    /// Checked-out slot that must be returned after destroying its initialized state.
    state: ManuallyDrop<SlotLease<'static, MaybeUninit<S>>>,
}

impl<S: Send + 'static> PreparedFoldValue<S> {
    /// Initialize the exclusive slot and install its retirement guard.
    fn new(mut state: SlotLease<'static, MaybeUninit<S>>, value: S) -> Self {
        state.write(value);
        Self {
            state: ManuallyDrop::new(state),
        }
    }

    /// Borrow the accumulator while retaining its actual fold slot.
    #[must_use]
    pub fn value(&self) -> &S {
        // SAFETY: new initializes the unique lease before constructing this
        // value, and only its destructor consumes the initialized accumulator.
        unsafe { self.state.assume_init_ref() }
    }

    /// Borrow the initialized state under the slot's exclusive lease.
    fn value_mut(&mut self) -> &mut S {
        // SAFETY: the accumulator is initialized by new; this exclusive owner
        // borrow prevents any overlapping access or retirement.
        unsafe { self.state.assume_init_mut() }
    }
}

impl<S: Send + 'static> Drop for PreparedFoldValue<S> {
    /// Drop initialized sink state and return backing even when its destructor unwinds.
    fn drop(&mut self) {
        // SAFETY: this destructor takes the one live lease exactly once;
        // ManuallyDrop prevents a second field destructor.
        let state = unsafe { ManuallyDrop::take(&mut self.state) };
        // SAFETY: new initialized S, and no prior consuming read is exposed.
        let value = unsafe { state.assume_init_read() };
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(value));
        failures.capture(|| drop(state));
        failures.finish();
    }
}

impl<P: PreparedStreamPull> PreparedStream<P> {
    /// Retain an output lease before the first upstream pull. Each batch is
    /// checked in full before transferring items into that output. A completed
    /// collection holds the slot until dropped.
    pub async fn collect(
        &mut self,
        memory: &PreparedChunkPool<P::Item>,
        on_capacity: impl FnOnce(MemoryError) -> P::Error + Send,
    ) -> Exit<PreparedChunkValues<P::Item>, P::Error> {
        let mut output = match memory.try_checkout() {
            Ok(output) => output,
            Err(error) => return Exit::Fail(on_capacity(error)),
        };
        loop {
            let chunk = match self.pull().await.into_failure() {
                Ok(chunk) => chunk,
                Err(failure) => return failure,
            };
            let PreparedChunk::Values(mut values) = chunk else {
                return Exit::Success(output);
            };
            let requested = values.len();
            let available = output.capacity() - output.len();
            if requested > available {
                drop(values);
                drop(output);
                return Exit::Fail(on_capacity(MemoryError::CollectionReservationFailed));
            }
            for value in values.take_items() {
                output.push_reserved(value);
            }
        }
    }

    /// Admit the actual accumulator before calling its initializer or pulling
    /// the source. A synchronous step mutates that same slot for each item in
    /// order. The enclosing run selects the cancellation and panic policy.
    pub async fn fold<S: Send + 'static>(
        &mut self,
        memory: &PreparedFoldPool<S>,
        initial: impl FnOnce() -> S + Send,
        mut step: impl FnMut(&mut S, P::Item) -> Result<(), P::Error> + Send,
        on_capacity: impl FnOnce(MemoryError) -> P::Error + Send,
    ) -> Exit<PreparedFoldValue<S>, P::Error> {
        let state = match memory.slots.try_checkout() {
            Ok(state) => state,
            Err(error) => return Exit::Fail(on_capacity(error)),
        };
        let mut output = PreparedFoldValue::new(state, initial());
        let accumulator = output.value_mut();
        loop {
            let chunk = match self.pull().await.into_failure() {
                Ok(chunk) => chunk,
                Err(failure) => return failure,
            };
            let PreparedChunk::Values(mut values) = chunk else {
                return Exit::Success(output);
            };
            for value in values.take_items() {
                if let Err(error) = step(accumulator, value) {
                    return Exit::Fail(error);
                }
            }
        }
    }
}
