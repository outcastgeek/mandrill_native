//! Physical root-entry promises, acquired before native acquisition.
use super::super::{Inner, Phase, PreparedScope, Registered, RegistrationError};
use crate::memory::{MemoryError, SharedSlot};
use std::sync::Arc;

/// Distinguishes a storage admission refusal from a scope that is already closed.
pub(in crate::scope::prepared) enum PreflightError {
    /// Physical capacity refusal preserved in its explicit memory/error channel.
    Capacity(
        /** Owned payload whose lifetime is retained by this variant or adapter. */ MemoryError,
    ),
    /// Scope is no longer open for this prepared acquisition promise.
    Closed,
}
impl From<MemoryError> for PreflightError {
    /// Preserves the supplied error or ownership value in this adapter's corresponding representation.
    fn from(error: MemoryError) -> Self {
        Self::Capacity(error)
    }
}
/// Affine root-entry promise or checkpoint dispatch retaining its pre-admitted cleanup controls.
pub struct Entry<E: Send + 'static> {
    /// Retained scope state preserving this generation through settlement and batch return.
    inner: Option<EntryOwner<E>>,
    /// Whether this entry still holds a root vacancy that must be committed or refunded.
    reserved: bool,
}
/// System or counted-prepared backing retaining the promised root registration entry.
enum EntryOwner<E: Send + 'static> {
    /// Counted prepared backing retaining the selected physical generation.
    Prepared(
        /** Owned payload whose lifetime is retained by this variant or adapter. */
        SharedSlot<'static, Inner<E>>,
    ),
    /// Ordinary scope/context ownership using the same canonical lifecycle protocol.
    Ordinary(
        /** Owned payload whose lifetime is retained by this variant or adapter. */ Arc<Inner<E>>,
    ),
}
impl<E: Send + 'static> std::ops::Deref for EntryOwner<E> {
    /// Borrowed canonical state or fixed registration collection exposed by this ownership adapter.
    type Target = Inner<E>;
    /// Borrows the retained state without changing ownership or storage identity.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Prepared(inner) => inner,
            Self::Ordinary(inner) => inner,
        }
    }
}
impl<E: Send + 'static> Entry<E> {
    /// Acquires the operation's physical entry, frame, and owner promises before invoking its business callback.
    pub(in crate::scope::prepared) fn reserve(
        scope: &PreparedScope<E>,
    ) -> Result<Self, PreflightError> {
        Self::reserve_prepared(scope, false)
    }
    /// Retains scope identity and promises a root entry under the phase gate before acquisition starts.
    fn reserve_prepared(
        scope: &PreparedScope<E>,
        allow_closed: bool,
    ) -> Result<Self, PreflightError> {
        let inner = scope.inner.try_clone()?;
        let mut state = scope.inner.state.lock();
        if state.phase != Phase::Open {
            if allow_closed {
                drop(state);
                return Ok(Self {
                    inner: Some(EntryOwner::Prepared(inner)),
                    reserved: false,
                });
            }
            return Err(PreflightError::Closed);
        }
        if state.finalizers.available().unwrap_or(0) <= state.reserved_entries
            || !state.finalizers.sequence_room(state.reserved_entries)
        {
            return Err(MemoryError::NoSlot.into());
        }
        state.reserved_entries += 1;
        drop(state);
        Ok(Self {
            inner: Some(EntryOwner::Prepared(inner)),
            reserved: true,
        })
    }
    /// Reserve a vacancy under the same gate used by ordinary registration.
    /// A growable ordinary list retains its existing allocation policy; bounded
    /// destinations cannot lose the promised entry to another registration.
    pub(in crate::scope::prepared) fn reserve_ordinary(
        scope: &crate::Scope<E>,
    ) -> Result<Self, PreflightError> {
        if let Some(prepared) = scope.prepared_handle() {
            return Self::reserve_prepared(prepared, true);
        }
        let crate::scope::owner::Owner::System(system) = &scope.inner else {
            return Err(PreflightError::Closed);
        };
        let inner = Arc::clone(system);
        let mut state = inner.state.lock();
        if state.phase != Phase::Open {
            drop(state);
            // Ordinary Scope historically accepts acquisition into a closed
            // owner and immediately releases its success. Preserve that path.
            return Ok(Self {
                inner: Some(EntryOwner::Ordinary(inner)),
                reserved: false,
            });
        }
        if state
            .finalizers
            .available()
            .is_some_and(|available| available <= state.reserved_entries)
            || !state.finalizers.sequence_room(state.reserved_entries)
        {
            return Err(MemoryError::NoSlot.into());
        }
        state.reserved_entries = state
            .reserved_entries
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        drop(state);
        Ok(Self {
            inner: Some(EntryOwner::Ordinary(inner)),
            reserved: true,
        })
    }
    /// Checks that the promise belongs to the same prepared scope slot and generation.
    pub(crate) fn matches(&self, scope: &PreparedScope<E>) -> bool {
        self.inner.as_ref().is_some_and(
            |inner| matches!(inner, EntryOwner::Prepared(inner) if inner.same_slot(&scope.inner)),
        )
    }
    /// Consumes the promised entry and registers the finalizer, returning finalizer ownership on refusal.
    pub(crate) fn commit_prepared(self, finalizer: Registered<E>) -> Result<(), Registered<E>> {
        self.commit(finalizer).map_err(|error| match error {
            RegistrationError::Full(finalizer) | RegistrationError::Closed(finalizer) => finalizer,
        })
    }
    /// Refunds the entry promise under the phase gate, then commits only while the same scope remains open.
    pub(super) fn commit(mut self, finalizer: Registered<E>) -> Result<(), RegistrationError<E>> {
        let Some(inner) = self.inner.take() else {
            return Err(RegistrationError::Closed(finalizer));
        };
        let mut state = inner.state.lock();
        if self.reserved {
            state.reserved_entries -= 1;
            self.reserved = false;
        }
        if state.phase != Phase::Open {
            return Err(RegistrationError::Closed(finalizer));
        }
        // Same gate as normal registration: it cannot steal a promised vacancy.
        // Detaching a suffix only adds vacancies; phase changes reject ownership
        // for awaited immediate cleanup. No new post-acquisition capacity claim.
        state
            .finalizers
            .push(finalizer)
            .map_err(RegistrationError::Full)
    }
}
impl<E: Send + 'static> Drop for Entry<E> {
    /// Refunds an uncommitted root-entry promise under the same scope phase gate.
    fn drop(&mut self) {
        if let Some(inner) = self.inner.take().filter(|_| self.reserved) {
            inner.state.lock().reserved_entries -= 1;
        }
    }
}
