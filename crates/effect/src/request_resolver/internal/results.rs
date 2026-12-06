use super::SharedResult;
use crate::memory::{FixedVector, MemoryError, SlotLease, SlotPool};

/// Fixed regional vector of independently owned request outcomes.
type ResultVector<A, E> = FixedVector<'static, SharedResult<A, E>>;
/// Reusable regional pool supporting prepared ordered result collection.
pub(in crate::request_resolver) type ResultPool<A, E> = SlotPool<'static, ResultVector<A, E>>;

/// Storage and publication policy for a resolver invocation's returned outcomes.
pub(in crate::request_resolver) trait ResultCollector<A: Send + 'static, E: Send + 'static>:
    Sized + Send + 'static
{
    /// Admit output storage before the invocation publishes any requests.
    fn reserve(pool: Option<&ResultPool<A, E>>, count: usize) -> Result<Self, MemoryError>;
    /// Allow a collector to observe the final result count once admission succeeds.
    fn ready(&mut self, _count: usize) {}
    /// Append one outcome in the invocation's result order.
    fn push(&mut self, result: SharedResult<A, E>);
    /// Release or arrange the collected backing before handing it to the caller.
    fn finish(self) -> Self {
        self
    }
}

impl<A: Send + 'static, E: Send + 'static> ResultCollector<A, E> for Vec<SharedResult<A, E>> {
    /// Reserve exact ordinary vector capacity before publishing requests.
    fn reserve(_: Option<&ResultPool<A, E>>, count: usize) -> Result<Self, MemoryError> {
        let mut results = Self::new();
        results
            .try_reserve_exact(count)
            .map_err(|_| MemoryError::CollectionReservationFailed)?;
        Ok(results)
    }

    /// Append one result to the admitted vector.
    fn push(&mut self, result: SharedResult<A, E>) {
        self.push(result);
    }
}

impl<A: Send + 'static, E: Send + 'static> ResultCollector<A, E> for Option<SharedResult<A, E>> {
    /// Initialize an empty single-result destination without reserving a vector.
    fn reserve(_: Option<&ResultPool<A, E>>, _: usize) -> Result<Self, MemoryError> {
        Ok(None)
    }

    /// Store the single outcome in this collector.
    fn push(&mut self, result: SharedResult<A, E>) {
        *self = Some(result);
    }
}

/// The owned ordered results of a prepared resolve-many call. Its backing slot
/// returns to the resolver when this iterator is dropped.
pub struct PreparedResolvedBatch<A: Send + 'static, E: Send + 'static> {
    /// Exclusive result slot, absent for an empty result set.
    slot: Option<SlotLease<'static, ResultVector<A, E>>>,
}

impl<A: Send + 'static, E: Send + 'static> ResultCollector<A, E> for PreparedResolvedBatch<A, E> {
    /// Check out a prepared result vector when there are results to publish.
    fn reserve(pool: Option<&ResultPool<A, E>>, count: usize) -> Result<Self, MemoryError> {
        let pool = pool.ok_or(MemoryError::MissingRuntimeStorage)?;
        if count == 0 {
            return Ok(Self { slot: None });
        }
        let slot = pool.try_checkout()?;
        Ok(Self { slot: Some(slot) })
    }

    /// Append a result to the admitted regional slot.
    fn push(&mut self, result: SharedResult<A, E>) {
        if let Some(slot) = &mut self.slot {
            slot.push_reserved(result);
        }
    }

    /// Reverse the stored order so the iterator yields results in invocation order.
    fn finish(mut self) -> Self {
        if let Some(slot) = &mut self.slot {
            slot.as_mut_slice().reverse();
        }
        self
    }
}

impl<A: Send + 'static, E: Send + 'static> Iterator for PreparedResolvedBatch<A, E> {
    /// One shared request outcome moved out of the retained vector.
    type Item = SharedResult<A, E>;

    /// Remove the next outcome while retaining the backing for unread results.
    fn next(&mut self) -> Option<Self::Item> {
        self.slot.as_mut()?.pop()
    }

    /// Report the exact number of unread outcomes.
    fn size_hint(&self) -> (usize, Option<usize>) {
        let count = self.slot.as_ref().map_or(0, |slot| slot.len());
        (count, Some(count))
    }
}

impl<A: Send + 'static, E: Send + 'static> ExactSizeIterator for PreparedResolvedBatch<A, E> {}
impl<A: Send + 'static, E: Send + 'static> std::iter::FusedIterator
    for PreparedResolvedBatch<A, E>
{
}

impl<A: Send + 'static, E: Send + 'static> Drop for PreparedResolvedBatch<A, E> {
    /// Destroy unread outcomes before returning the backing slot.
    fn drop(&mut self) {
        if let Some(slot) = &mut self.slot {
            slot.clear();
        }
    }
}
