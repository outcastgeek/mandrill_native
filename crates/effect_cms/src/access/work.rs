//! Selected admission for the management access workflow.

use std::alloc::Layout;
use std::num::NonZeroUsize;

use effect::memory::{
    Bytes, ErasedSharedFrame, FramePool, MemoryError, PreparedMemory, RegionId, SlotLease, SlotPool,
};
use effect_server::Request;

use super::AccessPrincipal;

/// Limits applied before management access callbacks consume request metadata.
#[derive(Clone, Copy)]
pub struct AccessWorkLimits {
    /// Maximum active guard evaluations, including nested response cleanup.
    pub active: NonZeroUsize,
    /// Maximum encoded path and query bytes presented to the principal resolver.
    pub request: Bytes,
    /// Maximum role count presented to an access rule.
    pub roles: NonZeroUsize,
    /// Maximum identity and role bytes presented to an access rule.
    pub principal: Bytes,
}

/// A region-backed guard admission shared by a management access policy.
pub struct PreparedAccessWork<E> {
    /// Active guard evaluation slots reserved from the consumer region.
    slots: SlotPool<'static, ()>,
    /// Configured request, role, and principal byte limits.
    limits: AccessWorkLimits,
    /// Retained regional frame keeping the capacity-error mapper alive.
    _mapper: ErasedSharedFrame,
    /// Stable pointer to the mapper stored in `_mapper`.
    on_capacity: std::ptr::NonNull<dyn Fn(MemoryError) -> E + Send + Sync>,
}

// SAFETY: the immutable callback is Send + Sync, and its retained regional
// owner keeps the stable callback pointer live across moves and shared borrows.
unsafe impl<E> Send for PreparedAccessWork<E> {}
unsafe impl<E> Sync for PreparedAccessWork<E> {}

impl<E> PreparedAccessWork<E> {
    /// Region demand for the active access guards and their shared error mapper.
    ///
    /// # Errors
    /// Returns a memory error if the guard-table layout or combined mapper storage size overflows.
    pub fn storage_bytes<F>(limits: AccessWorkLimits, _mapper: &F) -> Result<Bytes, MemoryError>
    where
        F: Fn(MemoryError) -> E + Send + Sync + 'static,
    {
        SlotPool::<()>::storage_bytes(limits.active.get())?
            .checked_add(FramePool::storage_bytes(1, Layout::new::<F>())?)
    }

    /// Provision guard lifetimes before accepting requests.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot provide the mapper frame, guard slots or retained allocator ownership.
    pub fn prepare<F>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        limits: AccessWorkLimits,
        on_capacity: F,
    ) -> Result<Self, MemoryError>
    where
        F: Fn(MemoryError) -> E + Send + Sync + 'static,
    {
        let frames = memory.frames(region, 1, Layout::new::<F>())?;
        let mapper = frames.reserve()?.initialize_shared(on_capacity);
        let on_capacity =
            std::ptr::NonNull::from(mapper.value() as &(dyn Fn(MemoryError) -> E + Send + Sync));
        Ok(Self {
            slots: memory.slots(region, limits.active.get(), |_| Ok(()))?,
            limits,
            _mapper: mapper.into_erased(),
            on_capacity,
        })
    }

    /// Convert a prepared memory refusal into the caller's typed error family.
    pub(super) fn capacity_error(&self, error: MemoryError) -> E {
        // SAFETY: preparation creates this pointer from the exact typed payload
        // retained by self._mapper. Both fields are private and never replaced;
        // a shared borrow of self retains that stable frame for the entire call.
        let on_capacity = unsafe { self.on_capacity.as_ref() };
        on_capacity(error)
    }

    /// Admit one request under the configured target byte limit and active slot bound.
    pub(super) fn reserve(&self, request: &Request) -> Result<SlotLease<'static, ()>, MemoryError> {
        let target = request
            .uri()
            .path_and_query()
            .map_or(0, |target| target.as_str().len());
        check_bytes(Bytes::new(target), self.limits.request)?;
        self.slots.checkout()
    }

    /// Verify that the resolved principal fits within the configured role and byte bounds.
    pub(super) fn check_principal(&self, principal: &AccessPrincipal) -> Result<(), MemoryError> {
        let roles = principal.roles();
        if roles.len() > self.limits.roles.get() {
            return Err(MemoryError::NoSlot);
        }
        let mut values = [
            principal.user_id(),
            principal.user_name(),
            principal.email(),
            principal.security_stamp(),
            principal.authentication_method(),
        ]
        .into_iter()
        .chain(roles.iter().map(String::as_str));
        let bytes = values.try_fold(Bytes::new(0), |bytes, value| {
            bytes.checked_add(Bytes::new(value.len()))
        })?;
        check_bytes(bytes, self.limits.principal)
    }
}

/// Reject a byte count that exceeds the configured bound.
const fn check_bytes(requested: Bytes, capacity: Bytes) -> Result<(), MemoryError> {
    if requested.get() > capacity.get() {
        return Err(MemoryError::ValueTooLarge {
            requested,
            capacity,
        });
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use effect::memory::{MemoryPlan, Partition};

    #[test]
    fn prepared_access_retains_the_captured_capacity_mapper()
    -> Result<(), Box<dyn std::error::Error>> {
        let region = RegionId::named("cms-access-test");
        let bytes = Bytes::new(64 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let limits = AccessWorkLimits {
            active: NonZeroUsize::MIN,
            request: Bytes::new(16),
            roles: NonZeroUsize::MIN,
            principal: Bytes::new(64),
        };
        let tag = "management guard";
        let mapper = move |error| (tag, error);
        assert!(
            PreparedAccessWork::storage_bytes(limits, &mapper)? > SlotPool::<()>::storage_bytes(1)?
        );
        let work = PreparedAccessWork::prepare(&memory, region, limits, mapper)?;
        let _memory = memory.seal();

        let native = http::Request::builder()
            .uri("/admin")
            .body(effect_server::native::axum::body::Body::empty())?;
        let request = Request::from_native(native, effect::Cancellation::try_new()?)?;
        let held = work.reserve(&request)?;
        assert!(matches!(work.reserve(&request), Err(MemoryError::NoSlot)));
        assert_eq!(
            work.capacity_error(MemoryError::NoSlot),
            (tag, MemoryError::NoSlot)
        );
        drop(held);
        assert!(work.reserve(&request).is_ok());
        Ok(())
    }
}
