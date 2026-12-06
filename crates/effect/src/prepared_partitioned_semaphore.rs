//! Prepared per-key semaphore storage and bounded snapshot retirement.
use crate::PreparedPanicReservation;
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease, SlotPool,
};
use crate::{
    Exit, PreparedCleanupAccumulator, PreparedCleanupConfig, PreparedPanicPool, PreparedSemaphore,
    PreparedSemaphoreError, SemaphoreError,
};
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Mutex;

struct Entry<K: Ord + Send + 'static> {
    key: K,
    semaphore: SlotLease<'static, PreparedSemaphore>,
}
struct Index<K: Ord + Send + 'static> {
    closed: bool,
    entries: FixedVector<'static, Entry<K>>,
    // A single physically backed batch serializes snapshot retirement.
    retirement: Option<Retirement<K>>,
}
struct Retirement<K: Ord + Send + 'static> {
    entries: FixedVector<'static, Entry<K>>,
    diagnostics: FixedVector<'static, PreparedPanicReservation>,
}
struct State<K: Ord + Send + 'static> {
    index: Mutex<Index<K>>,
    semaphores: SlotPool<'static, PreparedSemaphore>,
}
struct RetirementGuard<'a, K: Ord + Send + 'static> {
    state: &'a State<K>,
    batch: Option<Retirement<K>>,
    close: bool,
}
impl<K: Ord + Send + 'static> RetirementGuard<'_, K> {
    fn drain_and_restore(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        loop {
            let entry = self
                .batch
                .as_mut()
                .and_then(|batch| batch.entries.remove_first());
            let Some(Entry { key, semaphore }) = entry else {
                break;
            };
            if self.close {
                failures.capture(|| {
                    let _ = semaphore.close_now();
                });
            }
            failures.capture(move || drop(key));
            failures.capture(move || drop(semaphore));
        }
        if let Some(mut batch) = self.batch.take() {
            while let Some(token) = batch.diagnostics.pop() {
                failures.capture(move || drop(token));
            }
            {
                let mut index = self
                    .state
                    .index
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                index.retirement = Some(batch);
            }
        }
        // Return the empty scratch batch and release its index gate before any
        // first normal-entry panic is resumed. Existing unwinds retain theirs.
        failures.finish();
    }
}

impl<K: Ord + Send + 'static> Drop for RetirementGuard<'_, K> {
    fn drop(&mut self) {
        self.drain_and_restore();
    }
}
/// Per-key semaphore index with caller-provisioned partition and waiter storage.
/// Prune and close require caller-provided diagnostic and cleanup capacity.
pub struct PreparedPartitionedSemaphore<K: Ord + Send + 'static> {
    state: SharedSlot<'static, State<K>>,
}
impl<K: Ord + Send + 'static> PreparedPartitionedSemaphore<K> {
    /// Payload/layout bytes excluding allocator headers and alignment padding.
    ///
    /// # Errors
    /// Returns a memory error if partition, waiter or diagnostic counts, layouts or combined storage demand overflow.
    pub fn storage_bytes(
        partitions: usize,
        waiters_per_partition: usize,
    ) -> Result<Bytes, MemoryError> {
        let entries = std::alloc::Layout::array::<Entry<K>>(partitions)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let tokens = partitions
            .checked_mul(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let diagnostics = std::alloc::Layout::array::<PreparedPanicReservation>(tokens)
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<State<K>>::storage_bytes(1)?
            .checked_add(SlotPool::<PreparedSemaphore>::storage_bytes(partitions)?)?
            .checked_add(Bytes::new(entries.size()).checked_mul(2)?)?
            .checked_add(Bytes::new(diagnostics.size()))?
            .checked_add(
                PreparedSemaphore::storage_bytes(waiters_per_partition)?.checked_mul(partitions)?,
            )
    }
    /// Prepare all partition semaphores and the index/retirement backing.
    ///
    /// # Errors
    /// Returns a memory error if layout computation or provisioning the selected region's semaphores, index, retirement and diagnostic backing fails.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity_per_partition: NonZeroUsize,
        partitions: usize,
        waiters_per_partition: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(partitions, waiters_per_partition)?;
        let entries = FixedVector::prepare(memory.allocator(region)?, partitions)?;
        let retirement = Retirement {
            entries: FixedVector::prepare(memory.allocator(region)?, partitions)?,
            diagnostics: FixedVector::prepare(
                memory.allocator(region)?,
                partitions
                    .checked_mul(2)
                    .ok_or(MemoryError::ArithmeticOverflow)?,
            )?,
        };
        let semaphores = memory.slots(region, partitions, |_| {
            PreparedSemaphore::prepare(
                memory,
                region,
                capacity_per_partition,
                capacity_per_partition.get(),
                waiters_per_partition,
            )
            .map_err(|error| match error {
                PreparedSemaphoreError::Memory(error) => error,
                PreparedSemaphoreError::Semaphore(_) => MemoryError::UnsupportedRunContract,
            })
        })?;
        let mut entries = Some(entries);
        let mut retirement = Some(retirement);
        let mut semaphores = Some(semaphores);
        let pool = memory.slots(region, 1, |_| {
            Ok(State {
                index: Mutex::new(Index {
                    closed: false,
                    entries: entries.take().ok_or(MemoryError::NoSlot)?,
                    retirement: retirement.take(),
                }),
                semaphores: semaphores.take().ok_or(MemoryError::NoSlot)?,
            })
        })?;
        Ok(Self {
            state: pool.checkout()?.share(),
        })
    }
    /// Fallibly retain the same prepared index.
    ///
    /// # Errors
    /// Returns a memory error if retaining the shared partition index fails.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            state: self.state.try_clone()?,
        })
    }
    fn retirement(
        &self,
        panic_pool: &PreparedPanicPool,
        cleanup: &PreparedCleanupConfig<SemaphoreError>,
        tokens_per_entry: usize,
    ) -> Result<
        (
            RetirementGuard<'_, K>,
            crate::CleanupFailures<SemaphoreError>,
        ),
        MemoryError,
    > {
        let batch = self
            .state
            .index
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .retirement
            .take()
            .ok_or(MemoryError::Busy)?;
        let mut guard = RetirementGuard {
            state: &self.state,
            batch: Some(batch),
            close: tokens_per_entry == 2,
        };
        let failures = cleanup.reserve_failures()?;
        let batch = guard
            .batch
            .as_mut()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let count = batch
            .entries
            .capacity()
            .checked_mul(tokens_per_entry)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        for _ in 0..count {
            batch.diagnostics.push_reserved(panic_pool.try_reserve()?);
        }
        Ok((guard, failures))
    }
    /// Remove the current sorted snapshot of idle partitions. All failure
    /// storage is admitted before the index changes; Busy denotes another drain.
    ///
    /// # Errors
    /// Returns `Busy` during another retirement, or a memory error if cleanup/diagnostic preadmission fails or retirement storage is invalid. Cleanup failures remain in the returned `Exit`.
    pub fn prune_idle(
        &self,
        panic_pool: &PreparedPanicPool,
        cleanup: &PreparedCleanupConfig<SemaphoreError>,
    ) -> Result<Exit<usize, SemaphoreError>, MemoryError> {
        if self
            .state
            .index
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .entries
            .is_empty()
        {
            return Ok(Exit::Success(0));
        }
        let (mut guard, failures) = self.retirement(panic_pool, cleanup, 1)?;
        let batch = guard
            .batch
            .as_mut()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        {
            let mut index = self
                .state
                .index
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let mut position = 0;
            while position < index.entries.len() {
                if index
                    .entries
                    .as_slice()
                    .get(position)
                    .is_some_and(|entry| entry.semaphore.is_idle_indexed())
                {
                    for current in position + 1..index.entries.len() {
                        index.entries.as_mut_slice().swap(current - 1, current);
                    }
                    if let Some(entry) = index.entries.pop() {
                        batch.entries.push_reserved(entry);
                    }
                } else {
                    position += 1;
                }
            }
        }
        let mut result =
            PreparedCleanupAccumulator::from_reserved(Exit::Success(batch.entries.len()), failures);
        while !batch.entries.is_empty() {
            let token = batch
                .diagnostics
                .pop()
                .ok_or(MemoryError::UnsupportedRunContract)?;
            let Entry { key, semaphore } = batch
                .entries
                .remove_first()
                .ok_or(MemoryError::UnsupportedRunContract)?;
            if let Err(panic) = catch_unwind(AssertUnwindSafe(|| {
                let mut retirement = crate::defect::CleanupUnwinds::new();
                retirement.capture(move || drop(key));
                retirement.capture(move || drop(semaphore));
                retirement.finish();
            })) {
                result.append_cleanup(Exit::Die(token.capture(panic)));
            }
        }
        Ok(result.finish())
    }
    /// Close the index and retire its sorted snapshot with preadmitted cleanup.
    ///
    /// # Errors
    /// Returns `Busy` during another retirement, or a memory error if cleanup/diagnostic preadmission fails or retirement storage is invalid. Cleanup failures remain in the returned `Exit`.
    pub fn close_now(
        &self,
        panic_pool: &PreparedPanicPool,
        cleanup: &PreparedCleanupConfig<SemaphoreError>,
    ) -> Result<Exit<bool, SemaphoreError>, MemoryError> {
        if self
            .state
            .index
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .closed
        {
            return Ok(Exit::Success(false));
        }
        let (mut guard, failures) = self.retirement(panic_pool, cleanup, 2)?;
        let batch = guard
            .batch
            .as_mut()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let first = {
            let mut index = self
                .state
                .index
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if index.closed {
                false
            } else {
                index.closed = true;
                while let Some(entry) = index.entries.remove_first() {
                    batch.entries.push_reserved(entry);
                }
                true
            }
        };
        let mut result = PreparedCleanupAccumulator::from_reserved(Exit::Success(first), failures);
        while !batch.entries.is_empty() {
            // Validate the complete pair before consuming either token or entry.
            // The exclusive retirement batch cannot change between these checks.
            if batch.diagnostics.len() < 2 {
                return Err(MemoryError::UnsupportedRunContract);
            }
            let close = batch
                .diagnostics
                .pop()
                .ok_or(MemoryError::UnsupportedRunContract)?;
            let key_drop = batch
                .diagnostics
                .pop()
                .ok_or(MemoryError::UnsupportedRunContract)?;
            let Entry { key, semaphore } = batch
                .entries
                .remove_first()
                .ok_or(MemoryError::UnsupportedRunContract)?;
            if let Err(panic) = catch_unwind(AssertUnwindSafe(|| {
                let _ = semaphore.close_now();
            })) {
                result.append_cleanup(Exit::Die(close.capture(panic)));
            }
            if let Err(panic) = catch_unwind(AssertUnwindSafe(|| drop(key))) {
                result.append_cleanup(Exit::Die(key_drop.capture(panic)));
            }
            drop(semaphore);
        }
        Ok(result.finish())
    }
    /// Find or admit a partition. On refusal the original key is returned.
    /// Key comparisons execute under the index gate, as in the ordinary index.
    ///
    /// # Errors
    /// Returns the memory refusal together with the original key if the index is closed, partition capacity is exhausted, or semaphore admission/retention fails.
    pub fn partition(&self, key: K) -> Result<PreparedSemaphore, (MemoryError, K)> {
        let mut index = self
            .state
            .index
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if index.closed {
            return Err((MemoryError::Closed, key));
        }
        let position = match index
            .entries
            .as_slice()
            .binary_search_by(|entry| entry.key.cmp(&key))
        {
            Ok(position) => {
                let result = index.entries.as_slice().get(position).map_or_else(
                    || Err(MemoryError::UnsupportedRunContract),
                    |entry| entry.semaphore.try_clone(),
                );
                drop(index);
                return match result {
                    Ok(semaphore) => {
                        drop(key);
                        Ok(semaphore)
                    }
                    Err(error) => Err((error, key)),
                };
            }
            Err(position) => position,
        };
        if index.entries.len() == index.entries.capacity() {
            return Err((MemoryError::NoSlot, key));
        }
        let lease = match self.state.semaphores.checkout() {
            Ok(lease) => lease,
            Err(error) => return Err((error, key)),
        };
        if let Err(error) = lease.reset_idle_partition() {
            drop(index);
            drop(lease);
            return Err((error, key));
        }
        let semaphore = match lease.try_clone() {
            Ok(semaphore) => semaphore,
            Err(error) => {
                drop(index);
                drop(lease);
                return Err((error, key));
            }
        };
        index.entries.push_reserved(Entry {
            key,
            semaphore: lease,
        });
        let entries = index.entries.as_mut_slice();
        for current in (position + 1..entries.len()).rev() {
            entries.swap(current - 1, current);
        }
        drop(index);
        Ok(semaphore)
    }
}
