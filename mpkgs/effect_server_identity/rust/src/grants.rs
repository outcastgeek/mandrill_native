//! Unforgeable regional opaque grant handle table preventing Mojo callers from fabricating
//! authority out of raw `user_id` bytes.
//!
//! - Backed strictly by consumer-assigned regional memory (`FixedIndex`, `RegionalOwner`,
//!   `SlotPool<Buffer>`, `SlotPool<ScopeGrantSlot>`) with ZERO unbounded global-heap `HashMap`,
//!   ZERO per-request `Vec`/`join` staging, and ZERO per-request `Arc`.
//! - `SelfGrant`, `ProtectedRequestGrant`, `PermissionGrant`, `ScopeGrant`, `RoleGrant`
//!   retain exact untouched `effect_server_identity::authority::*` values bound to their
//!   issuing `IdentityAuthority`.
//! - Affine grants (`RecentSelfGrant`, `PendingLoginGrant`, `EnrollmentGrant`,
//!   `VerifiedExternalGrant`, `CompletedLogin`) are atomically *removed* from the table on
//!   consumption, enforcing single-use semantics even across raw C-ABI boundaries (in addition
//!   to Mojo's compile-time linear `Movable` / non-`Copyable` enforcement).
//! - Request-scoped `ScopeBundle` entries projected into ASGI `EXT_IDENTITY_GRANT` are tied
//!   to a regional `SharedSlot`-backed `ScopeGrantDropGuard` installed on `effect_server::Request`
//!   so they reclaim automatically when the request completes, even if Mojo never reads the
//!   extension.

use effect::PreparedAdmissionError;
use effect::memory::{
    Buffer, BufferView, Bytes as MemBytes, FixedIndex, MemoryError, MetadataLock, PreparedMemory,
    RegionAllocator, RegionId, RegionalOwner, SharedSlot, SlotPool,
};
use effect_server::native::bytes::Bytes;
use effect_server_identity::IdentityError;
use effect_server_identity::authority::{
    EnrollmentGrant, PendingLoginGrant, PermissionGrant, ProtectedRequestGrant, RecentSelfGrant,
    RoleGrant, ScopeGrant, SelfGrant, VerifiedExternalGrant,
};
use effect_server_identity::definition::LoginOutcome;
use effect_server_identity::native::identity::models::{RoleId, UserId};
use mojo_effect_bridge::allocator::regional_owner_in;
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;
use time::OffsetDateTime;
use uuid::Uuid;

/// Fixed 32-byte binary header size preceding `username || roles_csv || perms_csv`.
pub const SCOPE_HEADER_BYTES: usize = 32;

/// Opaque entry held inside `GrantTable`; never constructible from raw bytes.
pub enum GrantEntry {
    SelfGrant(SelfGrant),
    RecentSelf(RecentSelfGrant),
    ProtectedRequest(ProtectedRequestGrant),
    PendingLogin(PendingLoginGrant),
    Enrollment {
        grant: EnrollmentGrant,
        options_json: String,
    },
    VerifiedExternal(VerifiedExternalGrant),
    Permission {
        grant: PermissionGrant,
        action: Arc<str>,
        resource: Arc<str>,
        revision: Uuid,
        expires_at: OffsetDateTime,
    },
    Scope {
        grant: ScopeGrant,
        action: Arc<str>,
        resource: Arc<str>,
        revision: Uuid,
        expires_at: OffsetDateTime,
    },
    Role {
        grant: RoleGrant,
        role_id: RoleId,
        action: Arc<str>,
        resource: Arc<str>,
        revision: Uuid,
        expires_at: OffsetDateTime,
    },
    CompletedLogin(LoginOutcome),
    Bootstrap,
    ScopeBundle {
        actor: SelfGrant,
        protected: Option<ProtectedRequestGrant>,
        username: String,
        roles: Vec<String>,
        permissions: Vec<String>,
        csrf_verified: bool,
    },
}

struct GrantEntriesState {
    next_id: u64,
    index: FixedIndex<'static, u64, GrantEntry>,
}

/// Allocate the next nonzero opaque grant identifier without clamping on wraparound.
const fn next_grant_id(current: &mut u64) -> u64 {
    let id = *current;
    let next = id.wrapping_add(1);
    *current = if next == 0 { 1 } else { next };
    id
}

type EntriesIndex = MetadataLock<GrantEntriesState>;
type EntriesOwner = RegionalOwner<EntriesIndex, RegionAllocator<'static>>;

/// Insert one grant entry under `entries`, keeping any dropped payload outside `MetadataLock::with`.
#[allow(clippy::result_large_err)]
fn insert_entry(entries: &EntriesOwner, entry: GrantEntry) -> Result<u64, IdentityError> {
    let outcome = entries.with(|state| {
        let id = next_grant_id(&mut state.next_id);
        match state.index.insert(id, entry) {
            Ok(replaced) => Ok((id, replaced)),
            Err((_key, returned)) => Err(returned),
        }
    });
    match outcome {
        Ok((id, replaced)) => {
            drop(replaced);
            Ok(id)
        }
        Err(returned) => {
            drop(returned);
            Err(IdentityError::Admission(PreparedAdmissionError::Memory(
                MemoryError::NoSlot,
            )))
        }
    }
}

/// Remove one grant entry under `entries`, dropping the removed value outside `MetadataLock::with`.
fn remove_entry(entries: &EntriesOwner, id: u64) -> bool {
    if id == 0 {
        return false;
    }
    let removed = entries.with(|state| state.index.remove(&id));
    let existed = removed.is_some();
    drop(removed);
    existed
}

/// Lightweight regional handle into `GrantTable`'s entries (`RegionalOwner`, zero heap `Arc`).
///
/// Captured directly by lazy `Effect` workflow steps so grant validation and insertion compose
/// cleanly inside `Effect<IdentityOpOutcome, IdentityStatusOrError, IdentityEffectEnv>`.
pub struct GrantHandle {
    entries: EntriesOwner,
}

impl GrantHandle {
    /// Retain another regional owner reference (zero allocation, atomic refcount increment).
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the owner reference count cannot grow.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            entries: self.entries.try_clone()?,
        })
    }

    /// Insert a new privately minted grant and return its non-zero opaque handle ID.
    ///
    /// # Errors
    /// Returns `IdentityError::Admission(Memory(NoSlot))` when the regional grant index is full.
    pub fn try_insert(&self, entry: GrantEntry) -> Result<u64, IdentityError> {
        insert_entry(&self.entries, entry)
    }

    /// Remove and drop any grant handle (idempotent).
    #[must_use]
    pub fn release(&self, id: u64) -> bool {
        remove_entry(&self.entries, id)
    }

    /// Clone a `SelfGrant` from either a `SelfGrant` entry OR a live ASGI `ScopeBundle`.
    ///
    /// # Errors
    /// Returns `IdentityError::Unauthorized` if `id` is invalid or wrong grant kind.
    pub fn clone_self_grant(&self, id: u64) -> Result<SelfGrant, IdentityError> {
        self.entries.with(|state| match state.index.get(&id) {
            Some(GrantEntry::SelfGrant(g) | GrantEntry::ScopeBundle { actor: g, .. }) => {
                Ok(g.clone())
            }
            Some(
                GrantEntry::RecentSelf(_)
                | GrantEntry::ProtectedRequest(_)
                | GrantEntry::PendingLogin(_)
                | GrantEntry::Enrollment { .. }
                | GrantEntry::VerifiedExternal(_)
                | GrantEntry::Permission { .. }
                | GrantEntry::Scope { .. }
                | GrantEntry::Role { .. }
                | GrantEntry::CompletedLogin(_)
                | GrantEntry::Bootstrap,
            )
            | None => Err(IdentityError::Unauthorized),
        })
    }

    /// Clone a `ProtectedRequestGrant` from a `ProtectedRequest` entry or live `ScopeBundle`.
    ///
    /// # Errors
    /// Returns `IdentityError::Unauthorized` if absent or wrong kind.
    pub fn clone_protected_grant(&self, id: u64) -> Result<ProtectedRequestGrant, IdentityError> {
        self.entries.with(|state| match state.index.get(&id) {
            Some(
                GrantEntry::ProtectedRequest(g)
                | GrantEntry::ScopeBundle {
                    protected: Some(g), ..
                },
            ) => Ok(g.clone()),
            Some(
                GrantEntry::ScopeBundle {
                    protected: None, ..
                }
                | GrantEntry::SelfGrant(_)
                | GrantEntry::RecentSelf(_)
                | GrantEntry::PendingLogin(_)
                | GrantEntry::Enrollment { .. }
                | GrantEntry::VerifiedExternal(_)
                | GrantEntry::Permission { .. }
                | GrantEntry::Scope { .. }
                | GrantEntry::Role { .. }
                | GrantEntry::CompletedLogin(_)
                | GrantEntry::Bootstrap,
            )
            | None => Err(IdentityError::Unauthorized),
        })
    }

    /// Atomically consume an affine `RecentSelfGrant` (single-use; replay fails `StaleGrant`).
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_recent_self(&self, id: u64) -> Result<RecentSelfGrant, IdentityError> {
        self.entries.with(|state| match state.index.remove(&id) {
            Some((_, GrantEntry::RecentSelf(g))) => Ok(g),
            Some((k, other)) => {
                let _ = state.index.insert(k, other);
                Err(IdentityError::Unauthorized)
            }
            None => Err(IdentityError::StaleGrant),
        })
    }

    /// Atomically consume an affine `PendingLoginGrant`.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_pending_login(&self, id: u64) -> Result<PendingLoginGrant, IdentityError> {
        self.entries.with(|state| match state.index.remove(&id) {
            Some((_, GrantEntry::PendingLogin(g))) => Ok(g),
            Some((k, other)) => {
                let _ = state.index.insert(k, other);
                Err(IdentityError::Unauthorized)
            }
            None => Err(IdentityError::StaleGrant),
        })
    }

    /// Atomically consume an affine `EnrollmentGrant`.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_enrollment(&self, id: u64) -> Result<EnrollmentGrant, IdentityError> {
        let taken = self.entries.with(|state| match state.index.remove(&id) {
            Some((
                _,
                GrantEntry::Enrollment {
                    grant,
                    options_json,
                },
            )) => Ok((grant, options_json)),
            Some((k, other)) => {
                let _ = state.index.insert(k, other);
                Err(IdentityError::Unauthorized)
            }
            None => Err(IdentityError::StaleGrant),
        });
        let (grant, options_json) = taken?;
        drop(options_json);
        Ok(grant)
    }

    /// Atomically consume an affine `VerifiedExternalGrant`.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_verified_external(&self, id: u64) -> Result<VerifiedExternalGrant, IdentityError> {
        self.entries.with(|state| match state.index.remove(&id) {
            Some((_, GrantEntry::VerifiedExternal(g))) => Ok(g),
            Some((k, other)) => {
                let _ = state.index.insert(k, other);
                Err(IdentityError::Unauthorized)
            }
            None => Err(IdentityError::StaleGrant),
        })
    }

    /// Atomically consume a startup-only `Bootstrap` handle (single-use; replay fails `StaleGrant`).
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_bootstrap(&self, id: u64) -> Result<(), IdentityError> {
        self.entries.with(|state| match state.index.remove(&id) {
            Some((_, GrantEntry::Bootstrap)) => Ok(()),
            Some((k, other)) => {
                let _ = state.index.insert(k, other);
                Err(IdentityError::Unauthorized)
            }
            None => Err(IdentityError::StaleGrant),
        })
    }

    /// Atomically consume an affine `CompletedLogin` outcome.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_completed_login(&self, id: u64) -> Result<LoginOutcome, IdentityError> {
        self.entries.with(|state| match state.index.remove(&id) {
            Some((_, GrantEntry::CompletedLogin(outcome))) => Ok(outcome),
            Some((k, other)) => {
                let _ = state.index.insert(k, other);
                Err(IdentityError::Unauthorized)
            }
            None => Err(IdentityError::StaleGrant),
        })
    }

    /// Atomically consume an affine `PermissionGrant` along with its exact bound decision metadata.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    #[allow(clippy::type_complexity)]
    pub fn take_permission(
        &self,
        id: u64,
    ) -> Result<(PermissionGrant, Arc<str>, Arc<str>, Uuid, OffsetDateTime), IdentityError> {
        self.entries.with(|state| match state.index.remove(&id) {
            Some((
                _,
                GrantEntry::Permission {
                    grant,
                    action,
                    resource,
                    revision,
                    expires_at,
                },
            )) => Ok((grant, action, resource, revision, expires_at)),
            Some((k, other)) => {
                let _ = state.index.insert(k, other);
                Err(IdentityError::Unauthorized)
            }
            None => Err(IdentityError::StaleGrant),
        })
    }

    /// Atomically consume an affine `ScopeGrant`.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    #[allow(clippy::type_complexity)]
    pub fn take_scope(
        &self,
        id: u64,
    ) -> Result<(ScopeGrant, Arc<str>, Arc<str>, Uuid, OffsetDateTime), IdentityError> {
        self.entries.with(|state| match state.index.remove(&id) {
            Some((
                _,
                GrantEntry::Scope {
                    grant,
                    action,
                    resource,
                    revision,
                    expires_at,
                },
            )) => Ok((grant, action, resource, revision, expires_at)),
            Some((k, other)) => {
                let _ = state.index.insert(k, other);
                Err(IdentityError::Unauthorized)
            }
            None => Err(IdentityError::StaleGrant),
        })
    }

    /// Atomically consume an affine `RoleGrant`.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    #[allow(clippy::type_complexity)]
    pub fn take_role(
        &self,
        id: u64,
    ) -> Result<(RoleGrant, RoleId, Arc<str>, Arc<str>, Uuid, OffsetDateTime), IdentityError> {
        self.entries.with(|state| match state.index.remove(&id) {
            Some((
                _,
                GrantEntry::Role {
                    grant,
                    role_id,
                    action,
                    resource,
                    revision,
                    expires_at,
                },
            )) => Ok((grant, role_id, action, resource, revision, expires_at)),
            Some((k, other)) => {
                let _ = state.index.insert(k, other);
                Err(IdentityError::Unauthorized)
            }
            None => Err(IdentityError::StaleGrant),
        })
    }
}

struct ScopeGrantLease {
    entries: EntriesOwner,
    grant_id: u64,
}

/// Regional slot cell backing a request-scoped `ScopeGrantDropGuard` (zero global-heap `Arc`).
pub struct ScopeGrantSlot {
    lease: MetadataLock<Option<ScopeGrantLease>>,
}

impl ScopeGrantSlot {
    const fn empty() -> Self {
        Self {
            lease: MetadataLock::new(None),
        }
    }
}

/// Regional synchronized opaque handle table owned by a single `IdentityBridgeInner`.
///
/// Field drop order drops `scope_leases` and `scope_payloads` before `entries`.
pub struct GrantTable {
    scope_leases: SlotPool<'static, ScopeGrantSlot>,
    scope_payloads: SlotPool<'static, Buffer<'static>>,
    entries: EntriesOwner,
}

impl GrantTable {
    /// Exact `RegionalOwner` layout for the `FixedIndex` owner header (for demand planning).
    #[must_use]
    pub const fn entries_owner_layout() -> Layout {
        EntriesOwner::layout()
    }

    /// Exact backing array layout for `FixedIndex<'static, u64, GrantEntry>` (for demand planning).
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if `capacity` overflows layout arithmetic.
    pub fn entries_array_layout(capacity: usize) -> Result<Layout, MemoryError> {
        Layout::array::<(u64, GrantEntry)>(capacity).map_err(|_| MemoryError::InvalidLayout)
    }

    /// Exact `SlotPool<ScopeGrantSlot>` storage bytes (excluding allocator headers).
    ///
    /// # Errors
    /// Propagates `MemoryError` on overflow.
    pub fn scope_lease_pool_bytes(slots: usize) -> Result<MemBytes, MemoryError> {
        SlotPool::<ScopeGrantSlot>::storage_bytes(slots)
    }

    /// Exact `SlotPool<Buffer>` + payload storage bytes for scope projections (excluding allocator headers).
    ///
    /// # Errors
    /// Propagates `MemoryError` on invalid payload size or overflow.
    pub fn scope_payload_pool_bytes(
        slots: usize,
        scope_payload_bytes: NonZeroUsize,
    ) -> Result<MemBytes, MemoryError> {
        if scope_payload_bytes.get() < SCOPE_HEADER_BYTES {
            return Err(MemoryError::InvalidLayout);
        }
        let payload = MemBytes::new(scope_payload_bytes.get()).checked_mul(slots)?;
        SlotPool::<Buffer<'static>>::storage_bytes(slots)?.checked_add(payload)
    }

    /// Prepare a bounded regional `GrantTable` strictly inside `region` (zero global-heap `HashMap`).
    ///
    /// # Errors
    /// Propagates `MemoryError` if `scope_payload_bytes < SCOPE_HEADER_BYTES` or `region` cannot
    /// accommodate the index or scope pools.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        grant_capacity: usize,
        scope_slots: usize,
        scope_payload_bytes: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        if scope_payload_bytes.get() < SCOPE_HEADER_BYTES {
            return Err(MemoryError::InvalidLayout);
        }
        let index = FixedIndex::prepare(memory.allocator(region)?, grant_capacity)?;
        let entries = regional_owner_in(
            MetadataLock::new(GrantEntriesState { next_id: 1, index }),
            memory.allocator(region)?,
        )?;
        let scope_payloads = memory.buffers(
            region,
            scope_slots,
            MemBytes::new(scope_payload_bytes.get()),
        )?;
        let scope_leases = memory.slots(region, scope_slots, |_| Ok(ScopeGrantSlot::empty()))?;
        Ok(Self {
            scope_leases,
            scope_payloads,
            entries,
        })
    }

    /// Obtain a lightweight regional `GrantHandle` (`RegionalOwner` refcount bump, zero heap).
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the owner reference count cannot grow.
    pub fn handle(&self) -> Result<GrantHandle, MemoryError> {
        Ok(GrantHandle {
            entries: self.entries.try_clone()?,
        })
    }

    /// Insert a new privately minted grant and return its non-zero opaque handle ID.
    ///
    /// # Errors
    /// Returns `IdentityError::Admission(Memory(NoSlot))` when the regional grant index is full.
    pub fn try_insert(&self, entry: GrantEntry) -> Result<u64, IdentityError> {
        insert_entry(&self.entries, entry)
    }

    /// Remove and drop any grant handle (idempotent).
    #[must_use]
    pub fn release(&self, id: u64) -> bool {
        remove_entry(&self.entries, id)
    }

    /// Return the current number of active grant entries held in the regional index.
    #[must_use]
    pub fn active_count(&self) -> usize {
        self.entries.with(|state| state.index.len())
    }

    /// Checkout a regional `ScopeGrantDropGuard` backed by `SlotPool<ScopeGrantSlot>` (zero `Arc`).
    ///
    /// # Errors
    /// Propagates `MemoryError` if no scope-lease slot is available or owner limit is hit.
    pub fn acquire_scope_guard(&self, grant_id: u64) -> Result<ScopeGrantDropGuard, MemoryError> {
        let slot = self.scope_leases.checkout()?;
        let entries = self.entries.try_clone()?;
        let previous = slot
            .lease
            .with(|cell| cell.replace(ScopeGrantLease { entries, grant_id }));
        drop(previous);
        Ok(ScopeGrantDropGuard {
            slot: Some(slot.share()),
        })
    }

    /// Encode read-only `EXT_IDENTITY_GRANT` wire bytes directly into a regional `BufferLease`
    /// and transfer zero-copy ownership into `bytes::Bytes` via `Bytes::from_owner(BufferView)`.
    ///
    /// Layout (32-byte fixed header + UTF-8 payloads):
    /// - `[0..16]`: `user_id` raw 16 UUID bytes
    /// - `[16]`: `flags` (`bit 0 = authenticated`, `bit 1 = csrf_verified`, `bit 2 = has_protected_grant`)
    /// - `[17]`: `0` (reserved)
    /// - `[18..20]`: `roles_csv_len: u16` LE
    /// - `[20..22]`: `perms_csv_len: u16` LE
    /// - `[22..24]`: `username_len: u16` LE
    /// - `[24..32]`: `grant_id: u64` LE
    /// - `[32..]`: `username_bytes` || `roles_csv_bytes` || `perms_csv_bytes`
    ///
    /// # Errors
    /// Propagates `MemoryError::NoSlot` if the regional scope payload pool is exhausted, or
    /// `MemoryError::ValueTooLarge` if the encoded claims exceed consumer's `scope_payload_bytes` or
    /// any component length exceeds `u16::MAX` (NEVER silently truncates authorization claims).
    #[allow(clippy::too_many_arguments)]
    pub fn encode_scope_payload(
        &self,
        user_id: UserId,
        authenticated: bool,
        csrf_verified: bool,
        has_protected: bool,
        grant_id: u64,
        username: &str,
        roles: &[String],
        permissions: &[String],
    ) -> Result<Bytes, MemoryError> {
        let mut lease = self.scope_payloads.checkout()?;
        lease.clear();

        let capacity = lease.capacity().get();
        let u_bytes = username.as_bytes();
        let u_len_usize = u_bytes.len();
        let r_len_usize = csv_byte_len(roles)?;
        let p_len_usize = csv_byte_len(permissions)?;

        let u_len = u16::try_from(u_len_usize).map_err(|_| MemoryError::ValueTooLarge {
            requested: MemBytes::new(u_len_usize),
            capacity: MemBytes::new(usize::from(u16::MAX)),
        })?;
        let r_len = u16::try_from(r_len_usize).map_err(|_| MemoryError::ValueTooLarge {
            requested: MemBytes::new(r_len_usize),
            capacity: MemBytes::new(usize::from(u16::MAX)),
        })?;
        let p_len = u16::try_from(p_len_usize).map_err(|_| MemoryError::ValueTooLarge {
            requested: MemBytes::new(p_len_usize),
            capacity: MemBytes::new(usize::from(u16::MAX)),
        })?;

        let total_bytes = SCOPE_HEADER_BYTES
            .checked_add(u_len_usize)
            .and_then(|v| v.checked_add(r_len_usize))
            .and_then(|v| v.checked_add(p_len_usize))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        if total_bytes > capacity {
            return Err(MemoryError::ValueTooLarge {
                requested: MemBytes::new(total_bytes),
                capacity: MemBytes::new(capacity),
            });
        }

        let mut flags = 0u8;
        if authenticated {
            flags |= 1 << 0;
        }
        if csrf_verified {
            flags |= 1 << 1;
        }
        if has_protected {
            flags |= 1 << 2;
        }

        lease.extend_from_slice(user_id.as_uuid().as_bytes())?;
        lease.extend_from_slice(&[flags, 0u8])?;
        lease.extend_from_slice(&r_len.to_le_bytes())?;
        lease.extend_from_slice(&p_len.to_le_bytes())?;
        lease.extend_from_slice(&u_len.to_le_bytes())?;
        lease.extend_from_slice(&grant_id.to_le_bytes())?;
        lease.extend_from_slice(u_bytes)?;
        write_csv_exact(&mut lease, roles)?;
        write_csv_exact(&mut lease, permissions)?;

        let view = BufferView::new(lease.share());
        Ok(Bytes::from_owner(view))
    }

    /// Clone a `SelfGrant` from either a `SelfGrant` entry OR a live ASGI `ScopeBundle`.
    ///
    /// # Errors
    /// Returns `IdentityError::Unauthorized` if `id` is invalid or wrong grant kind.
    pub fn clone_self_grant(&self, id: u64) -> Result<SelfGrant, IdentityError> {
        self.handle()
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?
            .clone_self_grant(id)
    }

    /// Clone a `ProtectedRequestGrant` from a `ProtectedRequest` entry or live `ScopeBundle`.
    ///
    /// # Errors
    /// Returns `IdentityError::Unauthorized` if absent or wrong kind.
    pub fn clone_protected_grant(&self, id: u64) -> Result<ProtectedRequestGrant, IdentityError> {
        self.handle()
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?
            .clone_protected_grant(id)
    }

    /// Atomically consume an affine `RecentSelfGrant` (single-use; replay fails `StaleGrant`).
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_recent_self(&self, id: u64) -> Result<RecentSelfGrant, IdentityError> {
        self.handle()
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?
            .take_recent_self(id)
    }

    /// Atomically consume an affine `PendingLoginGrant`.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_pending_login(&self, id: u64) -> Result<PendingLoginGrant, IdentityError> {
        self.handle()
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?
            .take_pending_login(id)
    }

    /// Atomically consume an affine `EnrollmentGrant`.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_enrollment(&self, id: u64) -> Result<EnrollmentGrant, IdentityError> {
        self.handle()
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?
            .take_enrollment(id)
    }

    /// Atomically consume an affine `VerifiedExternalGrant`.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_verified_external(&self, id: u64) -> Result<VerifiedExternalGrant, IdentityError> {
        self.handle()
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?
            .take_verified_external(id)
    }

    /// Atomically consume a startup-only `Bootstrap` handle (single-use; replay fails `StaleGrant`).
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_bootstrap(&self, id: u64) -> Result<(), IdentityError> {
        self.entries.with(|state| match state.index.remove(&id) {
            Some((_, GrantEntry::Bootstrap)) => Ok(()),
            Some((k, other)) => {
                let _ = state.index.insert(k, other);
                Err(IdentityError::Unauthorized)
            }
            None => Err(IdentityError::StaleGrant),
        })
    }

    /// Atomically consume an affine `CompletedLogin` outcome.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    pub fn take_completed_login(&self, id: u64) -> Result<LoginOutcome, IdentityError> {
        self.handle()
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?
            .take_completed_login(id)
    }

    /// Atomically consume an affine `PermissionGrant` along with its exact bound decision metadata.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    #[allow(clippy::type_complexity)]
    pub fn take_permission(
        &self,
        id: u64,
    ) -> Result<(PermissionGrant, Arc<str>, Arc<str>, Uuid, OffsetDateTime), IdentityError> {
        self.handle()
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?
            .take_permission(id)
    }

    /// Atomically consume an affine `ScopeGrant`.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    #[allow(clippy::type_complexity)]
    pub fn take_scope(
        &self,
        id: u64,
    ) -> Result<(ScopeGrant, Arc<str>, Arc<str>, Uuid, OffsetDateTime), IdentityError> {
        self.handle()
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?
            .take_scope(id)
    }

    /// Atomically consume an affine `RoleGrant`.
    ///
    /// # Errors
    /// Returns `IdentityError::StaleGrant` if already consumed or `Unauthorized` if wrong kind.
    #[allow(clippy::type_complexity)]
    pub fn take_role(
        &self,
        id: u64,
    ) -> Result<(RoleGrant, RoleId, Arc<str>, Arc<str>, Uuid, OffsetDateTime), IdentityError> {
        self.handle()
            .map_err(|err| IdentityError::Admission(PreparedAdmissionError::Memory(err)))?
            .take_role(id)
    }

    /// Inspect read-only metadata for a live `SelfGrant` or `ScopeBundle`.
    #[must_use]
    pub fn inspect_user_id(&self, id: u64) -> Option<UserId> {
        self.entries.with(|state| match state.index.get(&id) {
            Some(GrantEntry::SelfGrant(g) | GrantEntry::ScopeBundle { actor: g, .. }) => {
                Some(g.user_id())
            }
            Some(GrantEntry::CompletedLogin(LoginOutcome::Completed { actor, .. })) => {
                Some(actor.user_id())
            }
            Some(
                GrantEntry::CompletedLogin(LoginOutcome::Pending(_) | LoginOutcome::Rejected(_))
                | GrantEntry::RecentSelf(_)
                | GrantEntry::ProtectedRequest(_)
                | GrantEntry::PendingLogin(_)
                | GrantEntry::Enrollment { .. }
                | GrantEntry::VerifiedExternal(_)
                | GrantEntry::Permission { .. }
                | GrantEntry::Scope { .. }
                | GrantEntry::Role { .. }
                | GrantEntry::Bootstrap,
            )
            | None => None,
        })
    }
}

/// Regional RAII request-extension guard releasing a projected `ScopeBundle` on request drop.
///
/// Backed by `SharedSlot<ScopeGrantSlot>` so `effect_server::Request` teardown always reclaims
/// grant table entries with zero global-heap `Arc` allocations per request.
pub struct ScopeGrantDropGuard {
    slot: Option<SharedSlot<'static, ScopeGrantSlot>>,
}

impl Clone for ScopeGrantDropGuard {
    fn clone(&self) -> Self {
        Self {
            slot: self.slot.as_ref().and_then(|s| s.try_clone().ok()),
        }
    }
}

impl Drop for ScopeGrantDropGuard {
    fn drop(&mut self) {
        if let Some(slot) = self.slot.take()
            && let Some(lease_slot) = slot.into_last()
        {
            let taken = lease_slot.lease.with(Option::take);
            if let Some(lease) = taken {
                let removed = lease
                    .entries
                    .with(|state| state.index.remove(&lease.grant_id));
                drop(removed);
            }
        }
    }
}

fn csv_byte_len(items: &[String]) -> Result<usize, MemoryError> {
    let mut total = 0usize;
    for (idx, item) in items.iter().enumerate() {
        if idx > 0 {
            total = total
                .checked_add(1)
                .ok_or(MemoryError::ArithmeticOverflow)?;
        }
        total = total
            .checked_add(item.len())
            .ok_or(MemoryError::ArithmeticOverflow)?;
    }
    Ok(total)
}

fn write_csv_exact(buf: &mut Buffer<'_>, items: &[String]) -> Result<(), MemoryError> {
    for (idx, item) in items.iter().enumerate() {
        if idx > 0 {
            buf.extend_from_slice(b",")?;
        }
        buf.extend_from_slice(item.as_bytes())?;
    }
    Ok(())
}
