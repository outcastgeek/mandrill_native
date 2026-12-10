//! Stable typed result with region-framed heterogeneous pending payloads. Used
//! by generated graph descriptors; scheduling remains `PreparedProvider`'s SAME
//! physical queue/worker engine. No Box future or ordinary spawn fallback.
use super::{
    Context, FrameReservation, Future, MemoryError, Pin, Poll, PreparedProviderOutputLease,
    PreparedSubmission, PreparedSubmitError, PreparedSubmitter, ProviderBudget,
    ProviderDiagnostics, ProviderWorkingSet,
};
use crate::{Exit, memory::RuntimeFrame};
use std::marker::PhantomData;

/// Typed result future whose concrete pending payload stays pinned in an exact prepared frame.
pub struct PreparedTaskFuture<A: Send + 'static, E: Send + 'static> {
    /// Exact-layout prepared frame owning the erased typed payload.
    frame: RuntimeFrame,
    /// Type-matched projection shim that polls the future at its stable frame address.
    poll: unsafe fn(&mut RuntimeFrame, &mut Context<'_>) -> Poll<Exit<A, E>>,
    /// Type witness preserving the result types without owning an additional payload.
    marker: PhantomData<fn() -> (A, E)>,
}
impl<A: Send + 'static, E: Send + 'static> PreparedTaskFuture<A, E> {
    /// Installs the concrete future into its exact reserved frame and records its matching poll projection.
    pub(crate) fn place<P: Future<Output = Exit<A, E>> + Send + 'static>(
        reservation: FrameReservation<'static, P>,
        future: P,
    ) -> Self {
        /// Polls the retained future or close observation without replacing its physical reservation.
        unsafe fn poll<P: Future>(
            frame: &mut RuntimeFrame,
            cx: &mut Context<'_>,
        ) -> Poll<P::Output> {
            // SAFETY: exact constructor pairing; frame is stable before any
            // poll. No unpinned projection or extraction is exposed.
            unsafe { Pin::new_unchecked(frame.pointer().cast::<P>().as_mut()).poll(cx) }
        }
        Self {
            frame: reservation.erase(future),
            poll: poll::<P>,
            marker: PhantomData,
        }
    }
}
impl<A: Send + 'static, E: Send + 'static> Future for PreparedTaskFuture<A, E> {
    /// Terminal `Exit<A, E>` value produced when this future becomes ready.
    type Output = Exit<A, E>;
    /// Polls the retained future or close observation without replacing its physical reservation.
    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        // Only the separately stored payload is pinned. Moving this handle
        // never moves it; private shim exclusively projects that stable payload.
        let poll = self.poll;
        unsafe { poll(&mut self.frame, cx) }
    }
}
/// Uninhabited type-level selector for the prepared task scheduling domain.
pub struct TaskProvider(
    /** Uninhabited witness preventing construction of a runtime provider value. */
    pub  std::convert::Infallible,
);
/// Uninhabited type-level selector for the prepared CPU scheduling domain.
pub struct CpuProvider(
    /** Uninhabited witness preventing construction of a runtime provider value. */
    pub  std::convert::Infallible,
);
/// Uninhabited type-level selector for the prepared blocking scheduling domain.
pub struct BlockingProvider(
    /** Uninhabited witness preventing construction of a runtime provider value. */
    pub  std::convert::Infallible,
);
/// Explicit R-selected prepared provider and actual transitive/diagnostic
/// preflight.
///
/// K distinguishes task/CPU/blocking domains without installing a runtime.
/// Implement for each concrete A/E used by the application's graph. Native
/// allocation, worker entry and diagnostic sink contracts remain those of
/// PreparedProvider/ProviderBudget, not pointer-sized envelope inference.
pub trait HasPreparedProvider<A: Send + 'static, E: Send + 'static, K>:
    Send + Sync + 'static
{
    /// Concrete owner covering the selected provider operation's native transitive storage.
    type WorkingSet: ProviderWorkingSet;
    /// Optional typed invocation-site key selecting actual unpublished provider ownership.
    const CONSTRUCTION_KEY: Option<u64> = None;
    /// Borrows the environment-selected physical submitter without installing a runtime or substituting a global provider.
    fn prepared_provider(
        &self,
    ) -> &PreparedSubmitter<PreparedTaskFuture<A, E>, Exit<A, E>, Self::WorkingSet>;
    ///
    /// # Errors
    /// Returns actual provider, prepared-future frame, or selected working-set refusal before accepting captures.
    fn reserve_provider_budget(&self) -> Result<ProviderBudget<Self::WorkingSet>, MemoryError>;
}

/// A real unpublished submission plus its actual working-set/event ownership.
///
/// Construct only in an explicit native pre-business hook; no projected R value
/// or global provider lookup is required to acquire this selected target.
pub struct PreparedProviderConstruction<A: Send + 'static, E: Send + 'static, D: ProviderWorkingSet>
{
    /// Actual unpublished provider-entry reservation acquired before budget construction.
    pub(crate) submission: PreparedSubmission<PreparedTaskFuture<A, E>, Exit<A, E>, D>,
    /// Three pre-admitted provider event leases associated with this submission.
    pub(crate) diagnostics: ProviderDiagnostics,
    /// Non-observing output-origin retention acquired before the budget hook runs.
    pub(crate) retention: PreparedProviderOutputLease<PreparedTaskFuture<A, E>, Exit<A, E>, D>,
}
impl<A: Send + 'static, E: Send + 'static, D: ProviderWorkingSet>
    PreparedProviderConstruction<A, E, D>
{
    ///
    /// # Errors
    /// Returns actual provider, prepared-future frame, or selected working-set refusal before accepting captures.
    pub fn reserve<X>(
        provider: &PreparedSubmitter<PreparedTaskFuture<A, E>, Exit<A, E>, D>,
        budget: impl FnOnce() -> Result<ProviderBudget<D>, X>,
    ) -> Result<Self, PreparedSubmitError<X>> {
        let submission = provider.reserve().map_err(PreparedSubmitError::Refused)?;
        let retention = submission
            .retain_graph_origin_preflight()
            .map_err(|error| PreparedSubmitError::Refused(error.into()))?;
        let budget = budget().map_err(PreparedSubmitError::WorkingSet)?;
        let diagnostics = submission.install_graph_budget(budget);
        Ok(Self {
            submission,
            diagnostics,
            retention,
        })
    }
}
/// Explicit type-level construction site selector. This contains no provider
/// pointer/global: the invocation registry must supply the actual typed owner.
pub struct ConstructionProvider<K, const KEY: u64>(
    /** Type-only scheduling-domain witness; stores no provider pointer. */ PhantomData<fn() -> K>,
);
impl<A, E, R, K, const KEY: u64> HasPreparedProvider<A, E, ConstructionProvider<K, KEY>> for R
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasPreparedProvider<A, E, K>,
    K: 'static,
{
    /// Concrete owner covering the selected provider operation's native transitive storage.
    type WorkingSet = <R as HasPreparedProvider<A, E, K>>::WorkingSet;
    /// Borrows the environment-selected physical submitter without installing a runtime or substituting a global provider.
    fn prepared_provider(
        &self,
    ) -> &PreparedSubmitter<PreparedTaskFuture<A, E>, Exit<A, E>, Self::WorkingSet> {
        <R as HasPreparedProvider<A, E, K>>::prepared_provider(self)
    }
    /// Reserves the selected transitive working-set owner and all three diagnostic event leases before captures are accepted.
    fn reserve_provider_budget(&self) -> Result<ProviderBudget<Self::WorkingSet>, MemoryError> {
        <R as HasPreparedProvider<A, E, K>>::reserve_provider_budget(self)
    }
    /// Optional typed invocation-site key selecting actual unpublished provider ownership.
    const CONSTRUCTION_KEY: Option<u64> = Some(KEY);
}
