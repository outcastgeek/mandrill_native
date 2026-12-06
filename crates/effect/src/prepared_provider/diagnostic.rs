//! Explicit, physically reserved, separately budgeted diagnostic delivery.
use super::ProviderRefusal;
use crate::memory::{FrameReservation, RuntimeFrame};
use std::any::Any;

/// Side-channel failures never replace a published application outcome.
#[derive(Clone, Copy, Debug)]
pub enum ProviderDiagnosticSite {
    /// Panic caught while waking or dropping the completion waiter.
    Notification,
    /// Panic caught while retiring worker-side final payload ownership.
    WorkerRetirement,
    /// Panic caught while retiring the execution-owner lease.
    ExecutionRetirement,
}
/// One raw provider-side panic payload paired with the boundary that caught it.
pub struct ProviderDiagnostic {
    /// Provider boundary at which the raw panic payload was caught.
    pub site: ProviderDiagnosticSite,
    /// Original owned panic payload transferred without string formatting.
    pub payload: Box<dyn Any + Send>,
}

/// One already-admitted event owner in a caller-selected diagnostic domain.
///
/// Dropping unused ownership returns its reserved event/control capacity.
/// Delivery transfers that capacity with the raw payload until the selected
/// sink acknowledges/releases its LAST retained event owner. The lease must
/// own actual backing, not merely a quota around an allocating callback.
///
/// # Safety
/// `deliver` must run without panicking and without allocation beyond the
/// lease's explicit named storage contract. It must consume the event exactly
/// once using the caller-selected retention/overflow policy, never an implicit
/// default loss policy. Any native storage reachable from the payload/sink,
/// including payload destruction, must have a separately budgeted contract.
/// Refusal/saturation must be resolved when obtaining the lease, before work;
/// `deliver` cannot fail after admission. Unused-lease Drop must also be
/// nonpanicking, return its actual event/control ownership without late
/// allocation, and preserve the selected native domain owner until that return.
/// The sink must retain payload backing AND its budget until final acknowledgment
/// even if the provider, receiver, or an intermediate sink handle disappears;
/// owner-loss behavior is part of the caller's explicit contract, not a default
/// policy chosen here. Send transfers this unique lease; it grants no shared
/// mutation or Sync assumption about the payload/sink. No string copying/Defect
/// formatting or pointer-sized pointee proof is authorized by this trait.
pub unsafe trait ProviderDiagnosticSinkLease: Send + 'static {
    /// Nonempty identity describing the caller-selected sink's delivery and backing contract.
    const CONTRACT: &'static str;
    /// Consumes the pre-admitted sink lease with the raw diagnostic and its event ownership.
    fn deliver(self, event: ProviderDiagnostic);
}

/// Erased control is placed in an exact-layout prepared frame, not a Box/Arc.
/// The selected sink owns the actual separately budgeted event backing.
pub struct PreparedDiagnosticLease {
    /// Exact-layout prepared frame owning the erased typed payload.
    frame: RuntimeFrame,
    /// Typed dispatch shim paired with the sink stored in `frame`.
    deliver: unsafe fn(&mut RuntimeFrame, ProviderDiagnostic),
}
impl PreparedDiagnosticLease {
    ///
    /// # Errors
    /// Returns `ProviderRefusal::InvalidEnvelope` if the selected diagnostic sink has no contract identity.
    pub fn new<S: ProviderDiagnosticSinkLease>(
        reservation: FrameReservation<'static, S>,
        lease: S,
    ) -> Result<Self, ProviderRefusal> {
        /// Consumes the pre-admitted sink lease with the raw diagnostic and its event ownership.
        unsafe fn deliver<S: ProviderDiagnosticSinkLease>(
            frame: &mut RuntimeFrame,
            event: ProviderDiagnostic,
        ) {
            // SAFETY: constructor selected this shim for exactly S. The lease
            // was never pinned or exposed, and this consumed owner delivers once.
            let lease = unsafe { frame.take::<S>() };
            lease.deliver(event);
        }
        if S::CONTRACT.is_empty() {
            return Err(ProviderRefusal::InvalidEnvelope);
        }
        Ok(Self {
            frame: reservation.erase(lease),
            deliver: deliver::<S>,
        })
    }
    /// Transfers the raw payload and its reserved event owner to the selected sink exactly once.
    pub(super) fn report(mut self, site: ProviderDiagnosticSite, payload: Box<dyn Any + Send>) {
        // SAFETY: matching typed constructor owns initialized S until this call.
        unsafe { (self.deliver)(&mut self.frame, ProviderDiagnostic { site, payload }) };
    }
}

/// Each operation pre-admits exactly three provider-owned side-channel events.
///
/// These cover one completion waiter wake, one worker-side release of its entry
/// owner, and one execution-owner retirement. The worker executes/catches each
/// site once, after the future has returned/dropped, never once per poll.
/// Future/poll panic is instead the retained `ProviderSettlement::Panicked`
/// result. Context startup/guard failures are retained by startup errors/owner
/// join. Caller-side Waker cloning, user output Drop, sink delivery and double-
/// panic behavior keep their explicit external/Rust contracts; they are not
/// certified by this bound.
///
/// The selected sink domain is prepared/budgeted by the caller; this bundle
/// checks out real event/backing leases before capture construction. It does not
/// select saturation/overflow behavior: failure to acquire any selected lease
/// rejects preparation, and accepted events cannot be implicitly discarded.
pub struct ProviderBudget<D> {
    /// Actual transitive working-set owner installed before constructing operation captures.
    pub working_set: D,
    /// Pre-admitted diagnostic ownership for the completion-waiter notification.
    pub notification: PreparedDiagnosticLease,
    /// Pre-admitted diagnostic ownership for worker-side payload retirement.
    pub worker_retirement: PreparedDiagnosticLease,
    /// Pre-admitted diagnostic ownership for execution-owner retirement.
    pub execution_retirement: PreparedDiagnosticLease,
}
