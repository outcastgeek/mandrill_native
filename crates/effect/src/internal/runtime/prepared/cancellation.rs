//! Standalone prepared cancellation using the existing context domain.
use super::{Domain, Id, Kind, ListenerId, PreparedCancellationObservation};
use crate::memory::{Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool};
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

/// A fallibly shared cancellation node backed by a finite prepared context domain.
pub struct PreparedCancellation {
    /// Domain owning the corresponding context or listener records.
    domain: SharedSlot<'static, Domain>,
    /// Identity of the context or listener retained by this state.
    id: Id,
}
/// A physically admitted cancellation listener retaining its actual node.
pub struct PreparedCancellationSignalWait {
    /// Authority retained for the corresponding cancellation or storage operation.
    token: PreparedCancellation,
    /// Cancellation listener retained until notification or removal.
    listener: Option<ListenerId>,
    /// Admitted state handed off when the operation becomes ready.
    ready: bool,
}
impl PreparedCancellation {
    /// Domain and vector payload layouts excluding allocator headers and padding.
    /// Zero clock ticks are provisioned: no clock operations are exposed here.
    ///
    /// # Errors
    ///
    /// Returns `NoSlot` for zero nodes, or a layout/arithmetic error for
    /// unrepresentable node and listener capacities.
    pub fn storage_bytes(nodes: usize, listeners: usize) -> Result<Bytes, MemoryError> {
        if nodes == 0 {
            return Err(MemoryError::NoSlot);
        }
        SlotPool::<Domain>::storage_bytes(1)?.checked_add(Domain::payload(nodes, listeners, 0)?)
    }
    /// Prepare explicitly bounded cancellation nodes and simultaneous listeners.
    ///
    /// # Errors
    ///
    /// Propagates selected-region layout, allocation, domain checkout and root
    /// node reservation failures.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        nodes: usize,
        listeners: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(nodes, listeners)?;
        let mut domain = Some(Domain::prepare(memory, region, nodes, listeners, 0)?);
        let pool = memory.slots(region, 1, |_| domain.take().ok_or(MemoryError::NoSlot))?;
        let domain = pool.checkout()?.share();
        let id = domain.create(Kind::Root, None, None, None)?;
        Ok(Self { domain, id })
    }
    /// Retain the exact node and its prepared domain without allocating.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if the domain owner or exact node cannot be
    /// retained. The original token remains unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let domain = self.domain.try_clone()?;
        domain.retain(self.id)?;
        Ok(Self {
            domain,
            id: self.id,
        })
    }
    /// Reserve a child whose cancellation inherits this node's actual parent link.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if domain retention or child-node admission
    /// fails. No child token is returned on refusal.
    pub fn child(&self) -> Result<Self, MemoryError> {
        let domain = self.domain.try_clone()?;
        let id = domain.create(Kind::Child, Some(self.id), Some(self.id), None)?;
        Ok(Self { domain, id })
    }
    /// Request this node once, notifying its registered descendants.
    #[must_use]
    pub fn request(&self) -> bool {
        self.domain.request(self.id)
    }
    /// Check this node and its retained inherited parent chain.
    #[must_use]
    pub fn is_requested(&self) -> bool {
        self.domain.cancelled(self.id)
    }
    /// Reserve one physical cancellation listener before starting a wait.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if the token cannot be retained or a physical
    /// listener cannot be reserved. No wait starts on refusal.
    pub fn cancelled(&self) -> Result<PreparedCancellationSignalWait, MemoryError> {
        let token = self.try_clone()?;
        let listener = token.domain.listener(token.id)?;
        Ok(PreparedCancellationSignalWait {
            token,
            listener: Some(listener),
            ready: false,
        })
    }
}
impl Drop for PreparedCancellation {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        self.domain.release(self.id);
    }
}
impl Future for PreparedCancellationSignalWait {
    /// Value returned when the operation completes.
    type Output = ();
    /// Poll the active state, retaining unfinished work for the next wake.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        let this = self.get_mut();
        if this.ready {
            return Poll::Ready(());
        }
        let Some(listener) = this.listener else {
            return Poll::Pending;
        };
        match this
            .token
            .domain
            .observe(this.token.id, listener, cx.waker())
        {
            Some(PreparedCancellationObservation::Requested) => {
                this.token.domain.unlink(listener);
                this.listener = None;
                this.ready = true;
                Poll::Ready(())
            }
            Some(PreparedCancellationObservation::Closed) | None => Poll::Pending,
        }
    }
}
impl Drop for PreparedCancellationSignalWait {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if let Some(listener) = self.listener.take() {
            self.token.domain.unlink(listener);
        }
    }
}
