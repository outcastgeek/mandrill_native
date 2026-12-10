//! Handles over the same scope Inner, with caller-selected regional authority.
use super::{Inner, PreparedScope, ScopeLink};
use crate::memory::{FramePool, MemoryError, WeakSlot};
use std::ops::Deref;
use std::sync::{Arc, Weak};

/// Prepared recipe-frame authority paired with the application's capacity mapper.
pub(super) struct Construction<E: Send + 'static> {
    /// Counted frame pool used for concrete callback recipe storage.
    pub(super) recipes: FramePool<'static>,
    /// Explicit mapper from storage refusal into the application error type.
    pub(super) on_capacity: fn(MemoryError) -> E,
}
/// Ownership adapter retaining the scope or checked resource through its lifecycle boundary.
pub(super) enum Owner<E: Send + 'static> {
    /// Ordinary shared backing retaining its existing allocation and ownership behavior.
    System(
        /** Owned payload whose lifetime is retained by this variant or adapter. */ Arc<Inner<E>>,
    ),
    /// Counted prepared backing retaining the selected physical generation.
    Prepared {
        /// Retained identity of the scope whose lifecycle governs this operation.
        scope: PreparedScope<E>,
        /// Prepared callback storage and capacity mapping paired with the scope handle.
        construction: Construction<E>,
    },
}
impl<E: Send + 'static> Owner<E> {
    /// Fallibly retains the same backing owners without creating a new scope or resource generation.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::System(inner) => Self::System(Arc::clone(inner)),
            Self::Prepared {
                scope,
                construction,
            } => Self::Prepared {
                scope: scope.try_clone()?,
                construction: Construction {
                    recipes: construction.recipes.try_clone()?,
                    on_capacity: construction.on_capacity,
                },
            },
        })
    }
    /// Borrows prepared scope authority when present; the ordinary system lane returns `None`.
    pub(super) const fn prepared(&self) -> Option<&PreparedScope<E>> {
        match self {
            Self::Prepared { scope, .. } => Some(scope),
            Self::System(_) => None,
        }
    }
    /// Borrows the prepared recipe pool and capacity mapper without changing scope ownership.
    pub(super) const fn construction(&self) -> Option<&Construction<E>> {
        match self {
            Self::Prepared { construction, .. } => Some(construction),
            Self::System(_) => None,
        }
    }
    /// Creates a weak link to the same scope backing, returning any counted weak-owner refusal.
    pub(super) fn downgrade(&self) -> Result<WeakOwner<E>, MemoryError> {
        Ok(match self {
            Self::System(inner) => WeakOwner::System(Arc::downgrade(inner)),
            Self::Prepared { scope, .. } => WeakOwner::Prepared(scope.inner.downgrade()?),
        })
    }
}
impl<E: Send + 'static> Deref for Owner<E> {
    /// Borrowed canonical state or fixed registration collection exposed by this ownership adapter.
    type Target = Inner<E>;
    /// Borrows the retained state without changing ownership or storage identity.
    fn deref(&self) -> &Inner<E> {
        match self {
            Self::System(inner) => inner,
            Self::Prepared { scope, .. } => &scope.inner,
        }
    }
}
/// Non-owning scope identity that upgrades only while its original backing remains live.
pub(super) enum WeakOwner<E: Send + 'static> {
    /// Ordinary shared backing retaining its existing allocation and ownership behavior.
    System(
        /** Owned payload whose lifetime is retained by this variant or adapter. */ Weak<Inner<E>>,
    ),
    /// Counted prepared backing retaining the selected physical generation.
    Prepared(
        /** Owned payload whose lifetime is retained by this variant or adapter. */
        WeakSlot<'static, Inner<E>>,
    ),
}
impl<E: Send + 'static> WeakOwner<E> {
    /// Retains the original live scope backing or returns `None` after its final strong owner is gone.
    pub(super) fn upgrade(&self) -> Option<ScopeLink<E>> {
        match self {
            Self::System(inner) => inner.upgrade().map(ScopeLink::System),
            Self::Prepared(inner) => inner.upgrade().map(ScopeLink::Prepared),
        }
    }
}
